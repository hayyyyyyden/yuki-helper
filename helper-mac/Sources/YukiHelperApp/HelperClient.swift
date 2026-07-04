import Foundation
import HelperKit

/// Thin WebSocket client of the Helper engine. Connects to ws://127.0.0.1:port,
/// derives a `HelperStatus` from snapshots and live event frames, and calls
/// `onStatus` on the main queue. Auto-reconnects (the engine may start after us,
/// or restart), reporting `.offline` whenever the connection drops.
final class HelperClient: NSObject {
    private let url: URL
    private let onStatus: (HelperStatus) -> Void
    private let session = URLSession(configuration: .default)
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private let retryDelay: TimeInterval = 2
    private var status = HelperStatus.offline

    init(port: Int = 37420, onStatus: @escaping (HelperStatus) -> Void) {
        self.url = URL(string: "ws://127.0.0.1:\(port)")!
        self.onStatus = onStatus
    }

    func start() { stopped = false; connect() }

    func stop() {
        stopped = true
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func connect() {
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        receive()   // first success = a snapshot = connected; first failure = engine down
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.emit(.offline)
                self.scheduleReconnect()
            case .success(let message):
                switch message {
                case .data(let d):   self.handle(d)
                case .string(let s): if let d = s.data(using: .utf8) { self.handle(d) }
                @unknown default:    break
                }
                self.receive()
            }
        }
    }

    private func handle(_ data: Data) {
        guard let message = decodeWsMessage(data) else { return }
        status.apply(message)
        emit(status)
    }

    private func scheduleReconnect() {
        task = nil
        guard !stopped else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, !self.stopped else { return }
            self.connect()
        }
    }

    private func emit(_ status: HelperStatus) {
        self.status = status
        DispatchQueue.main.async { [weak self] in self?.onStatus(status) }
    }
}
