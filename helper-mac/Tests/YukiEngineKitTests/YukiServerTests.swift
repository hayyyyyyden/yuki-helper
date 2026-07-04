import XCTest
import HelperKit
@testable import YukiEngineKit

// End-to-end integration for the Network.framework server: real HTTP (URLSession)
// and real WebSocket (URLSessionWebSocketTask) against a live YukiServer on a
// throwaway high port. Mirrors integration.test.ts + lan-auth.integration.test.ts.
final class YukiServerTests: XCTestCase {
    private var servers: [YukiServer] = []

    override func tearDown() async throws {
        for s in servers { await s.stop() }
        servers = []
    }

    // ── harness ────────────────────────────────────────────────────────────────
    private func start(_ port: UInt16,
                       _ options: YukiServer.Options = .init(inject: false, watch: false)) async throws -> YukiServer {
        let s = YukiServer(port: port, options: options)
        try await s.start()
        servers.append(s)
        return s
    }
    private func tempStore() -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("yuki-srv-\(UUID().uuidString).json")
    }

    private struct TimeoutError: Error {}
    private func timeout<T: Sendable>(_ seconds: Double = 3, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); throw TimeoutError() }
            let r = try await group.next()!
            group.cancelAll()
            return r
        }
    }

    private func get(_ port: UInt16, _ path: String) async throws -> (Int, [String: Any]) {
        let (data, resp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((resp as! HTTPURLResponse).statusCode, json)
    }
    private func post(_ port: UInt16, _ path: String, _ body: String) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((resp as! HTTPURLResponse).statusCode, json)
    }
    private func connectWS(_ port: UInt16, token: String? = nil, header: Bool = false) -> URLSessionWebSocketTask {
        var urlStr = "ws://127.0.0.1:\(port)/"
        if let token, !header { urlStr += "?token=\(token)" }
        var req = URLRequest(url: URL(string: urlStr)!)
        if let token, header { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        return task
    }
    private func nextMessage(_ task: URLSessionWebSocketTask) async throws -> WsMessage {
        try await timeout(3) {
            let msg = try await task.receive()
            switch msg {
            case .data(let d): return decodeWsMessage(d)!
            case .string(let s): return decodeWsMessage(Data(s.utf8))!
            @unknown default: throw TimeoutError()
            }
        }
    }

    // ── HTTP endpoints ──────────────────────────────────────────────────────────
    func testHealthEndpoint() async throws {
        _ = try await start(38501)
        let (code, json) = try await get(38501, "/health")
        XCTAssertEqual(code, 200)
        XCTAssertEqual(json["status"] as? String, "ok")
        XCTAssertNotNil(json["uptime"] as? Double)
    }

    func testVersionEndpoint() async throws {
        _ = try await start(38502)
        let (code, json) = try await get(38502, "/version")
        XCTAssertEqual(code, 200)
        XCTAssertEqual(json["name"] as? String, "yuki-helper")
        XCTAssertNotNil(json["version"] as? String)
    }

    func testUnknownPathReturns404() async throws {
        _ = try await start(38503)
        let (code, _) = try await get(38503, "/nope")
        XCTAssertEqual(code, 404)
    }

    // ── single-instance ─────────────────────────────────────────────────────────
    func testSecondServerOnSamePortThrows() async throws {
        _ = try await start(38504)
        let second = YukiServer(port: 38504, options: .init(inject: false, watch: false))
        do { try await second.start(); await second.stop(); XCTFail("expected bind failure") }
        catch { /* expected */ }
    }

    func testIsHelperRunning() async throws {
        _ = try await start(38505)
        let running = await YukiServer.isHelperRunning(port: 38505)
        XCTAssertTrue(running)
        let notRunning = await YukiServer.isHelperRunning(port: 38599)
        XCTAssertFalse(notRunning)
    }

    // ── WebSocket ────────────────────────────────────────────────────────────────
    func testWSDeliversSnapshotOnConnect() async throws {
        _ = try await start(38506)
        let ws = connectWS(38506)
        defer { ws.cancel() }
        guard case .snapshot(let snap) = try await nextMessage(ws) else { return XCTFail("expected snapshot") }
        XCTAssertEqual(snap.sessions.count, 0)
        XCTAssertNil(snap.dominant)
    }

    func testHookProducesWSEvent() async throws {
        _ = try await start(38507)
        let ws = connectWS(38507)
        defer { ws.cancel() }
        _ = try await nextMessage(ws)   // initial snapshot
        let (code, _) = try await post(38507, "/hook?type=PreToolUse",
            "{\"hook\":\"PreToolUse\",\"session_id\":\"s1\",\"tool_name\":\"Edit\"}")
        XCTAssertEqual(code, 200)
        var event: YukiEvent?
        for _ in 0..<4 {
            if case .event(let e) = try await nextMessage(ws) { event = e; break }
        }
        XCTAssertEqual(event?.state, .working)
        XCTAssertEqual(event?.activity, .writing)
    }

    // ── /pair ─────────────────────────────────────────────────────────────────────
    func testPairRedeemsValidCode() async throws {
        let pairing = PairingManager(storePath: tempStore())
        _ = try await start(38508, .init(inject: false, watch: false, requireAuth: .all, pairing: pairing))
        let code = pairing.createCode().code
        let (c, json) = try await post(38508, "/pair", "{\"code\":\"\(code)\",\"name\":\"ipad\",\"platform\":\"ios\"}")
        XCTAssertEqual(c, 200)
        XCTAssertEqual((json["token"] as? String)?.count, 64)
        XCTAssertEqual((json["device"] as? [String: Any])?["name"] as? String, "ipad")
    }

    func testPairInvalidCodeReturns401() async throws {
        let pairing = PairingManager(storePath: tempStore())
        _ = try await start(38509, .init(inject: false, watch: false, requireAuth: .all, pairing: pairing))
        pairing.createCode()
        let (c, _) = try await post(38509, "/pair", "{\"code\":\"bad\"}")
        XCTAssertEqual(c, 401)
    }

    func testPairMalformedJSONReturns400() async throws {
        _ = try await start(38510, .init(inject: false, watch: false, requireAuth: .all, pairing: PairingManager(storePath: tempStore())))
        let (c, _) = try await post(38510, "/pair", "{ not json")
        XCTAssertEqual(c, 400)
    }

    func testPairOversizedBodyReturns413() async throws {
        _ = try await start(38511, .init(inject: false, watch: false, requireAuth: .all, pairing: PairingManager(storePath: tempStore())))
        let (c, _) = try await post(38511, "/pair", "{\"code\":\"123456\",\"pad\":\"\(String(repeating: "x", count: 1_100_000))\"}")
        XCTAssertEqual(c, 413)
    }

    // ── auth modes ─────────────────────────────────────────────────────────────────
    func testAuthAllRejectsNoToken() async throws {
        _ = try await start(38512, .init(inject: false, watch: false, requireAuth: .all, pairing: PairingManager(storePath: tempStore())))
        let ws = connectWS(38512)
        defer { ws.cancel() }
        do { _ = try await nextMessage(ws); XCTFail("handshake should be rejected") }
        catch { /* expected: 401 → receive throws */ }
    }

    func testAuthAllAcceptsValidToken() async throws {
        let pairing = PairingManager(storePath: tempStore())
        _ = try await start(38513, .init(inject: false, watch: false, requireAuth: .all, pairing: pairing))
        let token = pairing.redeemCode(pairing.createCode().code)!.token
        let ws = connectWS(38513, token: token, header: true)
        defer { ws.cancel() }
        guard case .snapshot = try await nextMessage(ws) else { return XCTFail("expected snapshot") }
    }

    func testLanModeTrustsLoopbackWithoutToken() async throws {
        _ = try await start(38514)   // default requireAuth: .lan
        let ws = connectWS(38514)
        defer { ws.cancel() }
        guard case .snapshot = try await nextMessage(ws) else { return XCTFail("expected snapshot") }
    }
}
