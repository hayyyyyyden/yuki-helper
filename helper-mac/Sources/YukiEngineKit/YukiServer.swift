import Foundation
import Network
import HelperKit

// The Helper's LAN base station. Port of the legacy Node engine's src/server.ts onto
// Network.framework (no third-party HTTP/WS package). Ties together
// SessionManager + PairingManager + JournalWatcher + mDNS, serves HTTP endpoints
// (/health /version /hook /pair /pairings) and a WebSocket stream, authorizing
// the WS handshake BEFORE upgrade. Same wire protocol as the Node engine, so the
// existing Swift client connects unchanged.
public final class YukiServer: @unchecked Sendable {
    public enum AuthMode { case lan, all }

    public struct Options {
        public var inject: Bool
        public var watch: Bool
        public var lan: Bool
        public var requireAuth: AuthMode
        public var advertise: Bool
        public var pairing: PairingManager?
        /// Journal dirs to watch; nil = the real ~/.claude + ~/.codex sources.
        /// Injectable so the corpus E2E tests can replay transcripts through the
        /// full watcher → manager → WebSocket pipeline from a temp dir.
        public var sources: [WatchSource]?
        public init(inject: Bool = true, watch: Bool = true, lan: Bool = false,
                    requireAuth: AuthMode = .lan, advertise: Bool? = nil,
                    pairing: PairingManager? = nil, sources: [WatchSource]? = nil) {
            self.inject = inject; self.watch = watch; self.lan = lan
            self.requireAuth = requireAuth
            self.advertise = advertise ?? lan
            self.pairing = pairing
            self.sources = sources
        }
    }

    static let version = "0.1.0"
    static let name = "yuki-helper"
    static let bodyCap = 1_000_000      // 413 threshold for request bodies
    static let hardCap = 4_000_000      // abort an incomplete request past this

    public let manager: SessionManager
    public let pairing: PairingManager
    public let port: UInt16
    /// The port actually bound — differs from `port` only when constructed with
    /// port 0 (ephemeral bind: tests use it so parallel runs and stale processes
    /// can never collide on a fixed number).
    public private(set) var boundPort: UInt16 = 0
    private let opts: Options
    private let startedAt = Date()
    private let queue = DispatchQueue(label: "com.yuki.server")

    private var listener: NWListener?
    private var watcher: JournalWatcher?
    private var advertisement: HelperAdvertisement?
    private var wsClients: [ObjectIdentifier: ClientConnection] = [:]

    public init(port: UInt16 = 37420, options: Options = Options()) {
        self.port = port
        self.opts = options
        self.manager = SessionManager()
        self.pairing = options.pairing ?? PairingManager()
    }

    /// True if a Yuki Helper is already answering /health on the port.
    public static func isHelperRunning(port: UInt16) async -> Bool {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        req.timeoutInterval = 0.5
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    public func start() async throws {
        if opts.inject { HookInjector.injectClaudeCodeHooks() }

        if opts.watch {
            let w = JournalWatcher(cb: { [weak self] event in self?.manager.update(event, source: .journal) },
                                   sources: opts.sources ?? JournalWatcher.defaultSources())
            w.start()
            watcher = w
        }

        // Broadcast every state change to all WS clients (serialized on `queue`).
        // A nil event is the reaper evicting stale sessions — no triggering
        // event exists, but the snapshot (possibly now empty ⇒ idle) must still
        // go out or every connected client freezes on the last state.
        manager.onChange { [weak self] event, snap in
            guard let self else { return }
            self.queue.async {
                let eventFrame = event.map { WebSocketProtocol.encode(opcode: .text, payload: self.encodeEvent($0)) }
                let snapFrame  = WebSocketProtocol.encode(opcode: .text, payload: self.encodeSnapshot(snap))
                for client in self.wsClients.values {
                    if let eventFrame { self.sendRaw(client, eventFrame) }
                    self.sendRaw(client, snapFrame)
                }
            }
        }

        let nwPort = NWEndpoint.Port(rawValue: port)!
        let listener: NWListener
        if opts.lan {
            listener = try NWListener(using: .tcp, on: nwPort)
        } else {
            // loopback-only bind: LAN devices can't even reach the port.
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            listener = try NWListener(using: params)
        }
        self.listener = listener

        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(cont)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let self { self.boundPort = listener.port?.rawValue ?? self.port }
                    once.resume(returning: ())
                case .failed(let err): once.resume(throwing: err)
                default:               break
                }
            }
            listener.start(queue: queue)
        }

        if opts.advertise {
            let ad = HelperAdvertisement(AdvertiseOpts(port: Int(port), version: Self.version))
            ad.start()
            advertisement = ad
        }
    }

    public func stop() async {
        advertisement?.stop()
        watcher?.stop()
        manager.destroy()
        queue.sync {
            for client in wsClients.values { client.nw.cancel() }
            wsClients.removeAll()
        }
        listener?.cancel()
        listener = nil
    }

    // ── connection lifecycle ──────────────────────────────────────────────────
    private func accept(_ nw: NWConnection) {
        let client = ClientConnection(nw)
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.close(client)
            default: break
            }
        }
        nw.start(queue: queue)
        receive(client)
    }

    private func receive(_ client: ClientConnection) {
        client.nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var keepReading = true
            if let data, !data.isEmpty {
                client.buffer.append(data)
                keepReading = self.process(client)
            }
            if isComplete || error != nil { self.close(client); return }
            if keepReading { self.receive(client) }
        }
    }

    /// Returns whether to keep reading (WS / incomplete request) vs. connection is
    /// being closed after an HTTP response.
    private func process(_ client: ClientConnection) -> Bool {
        if client.isWebSocket {
            for frame in WebSocketProtocol.decodeFrames(&client.buffer) {
                switch frame.opcode {
                case .close: close(client); return false
                case .ping:  sendRaw(client, WebSocketProtocol.encode(opcode: .pong, payload: frame.payload))
                default:     break   // clients don't send app data
                }
            }
            return true
        }

        guard let req = HTTPRequest.parse(client.buffer) else {
            if client.buffer.count > Self.hardCap { close(client); return false } // abusive upload
            return true                                                            // need more bytes
        }
        if req.isWebSocketUpgrade { return handleUpgrade(client, req) }
        handleHTTP(client, req)
        return false
    }

    // ── HTTP routing ──────────────────────────────────────────────────────────
    private func handleHTTP(_ client: ClientConnection, _ req: HTTPRequest) {
        let loopback = client.isLoopback

        if req.method == "GET", req.path == "/health" {
            return send(client, HTTPResponse.json(200, "OK",
                ["status": "ok", "uptime": Date().timeIntervalSince(startedAt)]))
        }
        if req.method == "GET", req.path == "/version" {
            return send(client, HTTPResponse.json(200, "OK", ["name": Self.name, "version": Self.version]))
        }
        if req.method == "POST", req.path == "/pair" {
            return send(client, handlePair(req, clientId: client.remoteAddress ?? "unknown"))
        }
        if req.path == "/pairings" || req.path.hasPrefix("/pairings/") {
            if !loopback { return send(client, HTTPResponse.json(403, "Forbidden", ["error": "forbidden"])) }
            if req.method == "POST", req.path == "/pairings/code" {
                let c = pairing.createCode()
                return send(client, HTTPResponse.json(200, "OK",
                    ["code": c.code, "expiresAt": Int(c.expiresAt.timeIntervalSince1970 * 1000)]))
            }
            if req.method == "GET", req.path == "/pairings" {
                return send(client, HTTPResponse.json(200, "OK", ["devices": pairing.listDevices().map(deviceDict)]))
            }
            if req.method == "DELETE", req.path.hasPrefix("/pairings/") {
                let id = String(req.path.dropFirst("/pairings/".count)).removingPercentEncoding ?? ""
                return send(client, HTTPResponse.json(200, "OK", ["revoked": pairing.revokeDevice(id)]))
            }
            return send(client, HTTPResponse.json(404, "Not Found", ["error": "not_found"]))
        }
        if req.method == "POST", req.path == "/hook" {
            if !loopback { return send(client, HTTPResponse.json(403, "Forbidden", ["error": "forbidden"])) }
            return send(client, handleHook(req))
        }
        send(client, HTTPResponse.build(status: 404, reason: "Not Found"))
    }

    private func handlePair(_ req: HTTPRequest, clientId: String) -> Data {
        if req.body.count > Self.bodyCap { return HTTPResponse.json(413, "Payload Too Large", ["error": "payload_too_large"]) }
        let raw = req.body.isEmpty ? Data("{}".utf8) : req.body
        guard let obj = try? JSONSerialization.jsonObject(with: raw), let body = obj as? [String: Any] else {
            return HTTPResponse.json(400, "Bad Request", ["error": "invalid_json"])
        }
        let code: String = (body["code"] as? String) ?? (body["code"] as? NSNumber)?.stringValue ?? ""
        let result = pairing.redeemCode(code,
            info: (name: body["name"] as? String, platform: body["platform"] as? String),
            clientId: clientId)
        guard let result else {
            return HTTPResponse.json(401, "Unauthorized", ["error": "invalid_or_expired_code"])
        }
        return HTTPResponse.json(200, "OK", ["device": deviceDict(result.device), "token": result.token])
    }

    private func handleHook(_ req: HTTPRequest) -> Data {
        if req.body.count > Self.bodyCap { return HTTPResponse.json(413, "Payload Too Large", ["error": "payload_too_large"]) }
        let raw = req.body.isEmpty ? Data("{}".utf8) : req.body
        guard let obj = try? JSONSerialization.jsonObject(with: raw), let parsed = obj as? [String: Any] else {
            return HTTPResponse.json(400, "Bad Request", ["error": "invalid_json"])
        }
        let payload = HookPayload(
            hook: req.query["type"] ?? (parsed["hook"] as? String) ?? "",
            sessionId: (parsed["session_id"] as? String) ?? "unknown",
            toolName: parsed["tool_name"] as? String,
            toolInput: parsed["tool_input"] as? [String: Any])
        if let event = ClaudeCodeHookAdapter.fromHook(payload) { manager.update(event, source: .hook) }
        return HTTPResponse.json(200, "OK", ["ok": true])
    }

    // ── WebSocket upgrade ─────────────────────────────────────────────────────
    private func handleUpgrade(_ client: ClientConnection, _ req: HTTPRequest) -> Bool {
        guard authorize(client, req), let key = req.secWebSocketKey else {
            send(client, Data("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n".utf8))
            return false
        }
        let handshake = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(WebSocketProtocol.acceptKey(key))\r\n\r\n"
        client.isWebSocket = true
        client.buffer.removeAll()                       // drop the consumed HTTP request
        wsClients[ObjectIdentifier(client)] = client
        sendRaw(client, Data(handshake.utf8))
        sendRaw(client, WebSocketProtocol.encode(opcode: .text, payload: encodeSnapshot(manager.snapshot())))
        return true
    }

    private func authorize(_ client: ClientConnection, _ req: HTTPRequest) -> Bool {
        if opts.requireAuth == .lan && client.isLoopback { return true }
        guard let token = req.token() else { return false }
        return pairing.verifyToken(token) != nil
    }

    // ── helpers ───────────────────────────────────────────────────────────────
    private func send(_ client: ClientConnection, _ data: Data) {
        client.nw.send(content: data, completion: .contentProcessed { [weak self] _ in self?.close(client) })
    }
    private func sendRaw(_ client: ClientConnection, _ data: Data) {
        client.nw.send(content: data, completion: .contentProcessed { _ in })
    }
    private func close(_ client: ClientConnection) {
        wsClients.removeValue(forKey: ObjectIdentifier(client))
        client.nw.cancel()
    }

    private func deviceDict(_ d: PublicDevice) -> [String: Any] {
        ["id": d.id, "name": d.name, "platform": d.platform,
         "createdAt": d.createdAt, "lastSeenAt": d.lastSeenAt ?? NSNull()]
    }

    private struct EventEnvelope: Encodable { let type = "event"; let payload: YukiEvent }
    private struct SnapshotEnvelope: Encodable { let type = "snapshot"; let payload: SnapshotPayload }
    private func encodeEvent(_ e: YukiEvent) -> Data { (try? JSONEncoder().encode(EventEnvelope(payload: e))) ?? Data() }
    private func encodeSnapshot(_ s: SnapshotPayload) -> Data { (try? JSONEncoder().encode(SnapshotEnvelope(payload: s))) ?? Data() }
}

/// Per-connection state. All access is serialized on the server queue.
final class ClientConnection {
    let nw: NWConnection
    var buffer = Data()
    var isWebSocket = false
    let isLoopback: Bool
    let remoteAddress: String?

    init(_ nw: NWConnection) {
        self.nw = nw
        (self.isLoopback, self.remoteAddress) = ClientConnection.remote(nw)
    }

    private static func remote(_ nw: NWConnection) -> (Bool, String?) {
        let endpoint = nw.currentPath?.remoteEndpoint ?? nw.endpoint
        guard case let .hostPort(host, _) = endpoint else { return (false, nil) }
        switch host {
        case .ipv4(let a): return (a.isLoopback, "\(a)")
        case .ipv6(let a): return (a.isLoopback, "\(a)")
        case .name(let n, _): return (false, n)
        @unknown default: return (false, nil)
        }
    }
}

/// One-shot, thread-safe continuation resumer — an NWListener's state handler can
/// fire `.ready` then later `.failed`; a CheckedContinuation must resume once.
private final class OnceResumer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let cont: CheckedContinuation<Void, Error>
    init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }
    func resume(returning value: Void) {
        lock.lock(); defer { lock.unlock() }
        if !done { done = true; cont.resume(returning: ()) }
    }
    func resume(throwing error: Error) {
        lock.lock(); defer { lock.unlock() }
        if !done { done = true; cont.resume(throwing: error) }
    }
}
