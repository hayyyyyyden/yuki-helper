import XCTest
import HelperKit
@testable import YukiEngineKit

// End-to-end state machine over the golden corpus: a live YukiServer watches a
// TEMP journal dir, corpus fixtures are replayed into it as real file writes,
// and the assertions run against what a WebSocket client actually receives —
// FSEvents → tail → adapter → SessionManager → WS broadcast, the whole pipe.
// Also pins the reap broadcast: evicting the last session must push an
// EMPTY snapshot, driven here through the synthetic-clock `reap(now:)` seam.
final class CorpusE2ETests: XCTestCase {
    private var servers: [YukiServer] = []
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for s in servers { await s.stop() }
        servers = []
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs = []
    }

    // ── harness ────────────────────────────────────────────────────────────────
    private func makeTempDir() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("yuki-corpus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    private func start(_ port: UInt16, sources: [WatchSource]? = nil) async throws -> YukiServer {
        let s = YukiServer(port: port, options: .init(
            inject: false, watch: sources != nil, sources: sources))
        try await s.start()
        servers.append(s)
        return s
    }

    private func fixtureData(_ name: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"))
        return freshened(try Data(contentsOf: url))
    }

    /// Corpus fixtures carry their REAL (sanitized) absolute timestamps, but
    /// the watcher's stale-line guard drops any line older than the session
    /// TTL (2 min) — replayed as-is they emit NOTHING, and the test then waits
    /// on a socket that stays silent forever. Restamp every line to
    /// "just now", keeping relative order, so the replay is what it claims to
    /// be: a live session writing these lines right now.
    private func freshened(_ data: Data) -> Data {
        let base = Date().addingTimeInterval(-1)
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        let restamped = lines.enumerated().map { i, line in
            String(line).replacingOccurrences(
                of: #""timestamp":"[^"]+""#,
                with: #""timestamp":"\#(ISO8601.now(base.addingTimeInterval(Double(i) * 0.01)))""#,
                options: .regularExpression)
        }
        return Data((restamped.joined(separator: "\n") + "\n").utf8)
    }

    private struct TimeoutError: Error {}
    /// Times out an op that may be stuck on an UNCANCELLABLE await.
    /// `withThrowingTaskGroup` does not return until every child task has
    /// finished — even after `next()` rethrows — and `task.receive()`'s
    /// continuation ignores Task cancellation. Without `onTimeout` forcing the
    /// pending receive to complete (by cancelling the WS task), a silent socket
    /// turned the 5s "timeout" into an XCTWaiter park until the CI 15-minute
    /// kill. `onTimeout` MUST make the op's await resume.
    private func timeout<T: Sendable>(_ seconds: Double,
                                      onTimeout: @escaping @Sendable () -> Void = {},
                                      _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                onTimeout()
                throw TimeoutError()
            }
            let r = try await group.next()!
            group.cancelAll()
            return r
        }
    }

    private func connectWS(_ port: UInt16) -> URLSessionWebSocketTask {
        let task = URLSession.shared.webSocketTask(with: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/")!))
        task.resume()
        return task
    }

    private func nextMessage(_ task: URLSessionWebSocketTask, _ seconds: Double = 5) async throws -> WsMessage {
        try await timeout(seconds, onTimeout: { task.cancel(with: .abnormalClosure, reason: nil) }) {
            let msg = try await task.receive()
            switch msg {
            case .data(let d): return try XCTUnwrap(decodeWsMessage(d))
            case .string(let s): return try XCTUnwrap(decodeWsMessage(Data(s.utf8)))
            @unknown default: throw TimeoutError()
            }
        }
    }

    /// Read frames until `n` event frames arrived, then drain the snapshot that
    /// the server pairs with the last event.
    private func collect(_ ws: URLSessionWebSocketTask, untilEvents n: Int) async throws -> [WsMessage] {
        var frames: [WsMessage] = []
        var events = 0
        while events < n {
            let m = try await nextMessage(ws)
            frames.append(m)
            if case .event = m { events += 1 }
        }
        if let tail = try? await nextMessage(ws, 2) { frames.append(tail) }
        return frames
    }

    private func eventSteps(_ frames: [WsMessage], sessionId: String) -> [(state: SessionState, activity: ActivityKind?)] {
        frames.compactMap {
            guard case .event(let e) = $0, e.sessionId == sessionId else { return nil }
            return (e.state, e.activity)
        }
    }

    /// The wire contract clients rely on: every event frame is immediately
    /// followed by a snapshot frame that already reflects that event.
    private func assertEventThenSnapshot(_ frames: [WsMessage],
                                         file: StaticString = #filePath, line: UInt = #line) {
        for (i, frame) in frames.enumerated() {
            guard case .event(let e) = frame else { continue }
            guard i + 1 < frames.count, case .snapshot(let snap) = frames[i + 1] else {
                XCTFail("event #\(i) (\(e.state)) not followed by a snapshot", file: file, line: line)
                continue
            }
            XCTAssertEqual(snap.sessions.first { $0.sessionId == e.sessionId }?.state, e.state,
                           "snapshot after event #\(i) does not reflect it", file: file, line: line)
        }
    }

    private func assertSteps(_ got: [(state: SessionState, activity: ActivityKind?)],
                             _ want: [(SessionState, ActivityKind?)],
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, want.count,
                       "got \(got.map { "\($0.state)/\($0.activity.map(\.rawValue) ?? "nil")" })",
                       file: file, line: line)
        for (i, pair) in zip(got, want).enumerated() {
            XCTAssertEqual(pair.0.state, pair.1.0, "event #\(i)", file: file, line: line)
            XCTAssertEqual(pair.0.activity, pair.1.1, "event #\(i)", file: file, line: line)
        }
    }

    // ── journal replay through the live server ────────────────────────────────
    func testClaudeJournalReplayBroadcastsCorpusSequence() async throws {
        let dir = try makeTempDir()
        let source = WatchSource(
            name: "claude-code", dir: dir.path,
            parse: ClaudeCodeJsonlAdapter.parseLine,
            sessionId: { path in
                let base = (path as NSString).lastPathComponent
                return base.hasSuffix(".jsonl") ? String(base.dropLast(6)) : base
            })
        let server = try await start(0, sources: [source])

        let ws = connectWS(server.boundPort)
        defer { ws.cancel() }
        guard case .snapshot(let initial) = try await nextMessage(ws) else { return XCTFail("expected snapshot") }
        XCTAssertEqual(initial.sessions.count, 0)

        // Replay the real (sanitized) tool-error turn as a journal file write.
        try fixtureData("claude-tool-error")
            .write(to: dir.appendingPathComponent("corpus-e2e.jsonl"))

        let frames = try await collect(ws, untilEvents: 5)
        assertSteps(eventSteps(frames, sessionId: "corpus-e2e"), [
            (.working, .running),    // Bash tool_use
            (.error, nil),           // tool_result is_error (external format)
            (.idle, nil),            // "[Request interrupted by user for tool use]"
            (.working, .thinking),   // fresh human message
            (.working, .thinking),   // thinking block
        ])
        assertEventThenSnapshot(frames)
    }

    func testCodexJournalReplayBroadcastsCorpusSequence() async throws {
        let dir = try makeTempDir()
        let source = WatchSource(
            name: "codex", dir: dir.path,
            parse: CodexJsonlAdapter.parseLine,
            sessionId: JournalWatcher.codexSessionId)
        let server = try await start(0, sources: [source])

        let ws = connectWS(server.boundPort)
        defer { ws.cancel() }
        _ = try await nextMessage(ws)   // initial snapshot

        let sid = "00000000-0000-4000-8000-000000000042"
        try fixtureData("codex-interrupt-compact")
            .write(to: dir.appendingPathComponent("rollout-2026-07-02T10-00-00-\(sid).jsonl"))

        let frames = try await collect(ws, untilEvents: 5)
        assertSteps(eventSteps(frames, sessionId: sid), [
            (.done, nil),            // task_complete
            (.working, nil),         // task_started
            (.idle, nil),            // turn_aborted (interrupted)
            (.working, nil),         // task_started
            (.working, .running),    // write_stdin
        ])
        assertEventThenSnapshot(frames)
    }

    // ── reap broadcast ────────────────────────────────────────────────────────
    func testReapBroadcastsEmptySnapshotOverWS() async throws {
        let server = try await start(0)
        let ws = connectWS(server.boundPort)
        defer { ws.cancel() }
        _ = try await nextMessage(ws)   // initial snapshot

        server.manager.update(YukiEvent(
            id: UUID().uuidString, sessionId: "reap-me", agentKind: "claude-code",
            state: .working, activity: .running, timestamp: ISO8601.now()), source: .journal)

        guard case .event(let e) = try await nextMessage(ws) else { return XCTFail("expected event") }
        XCTAssertEqual(e.state, .working)
        guard case .snapshot(let live) = try await nextMessage(ws) else { return XCTFail("expected snapshot") }
        XCTAssertEqual(live.sessions.count, 1)

        // Synthetic clock: jump past the TTL. The eviction has no triggering
        // event, so the ONLY correct broadcast is a snapshot — and it must
        // arrive (a silent reap freezes every consumer on "working").
        server.manager.reap(now: Date().addingTimeInterval(SessionManager.sessionTTL + 1))

        guard case .snapshot(let after) = try await nextMessage(ws) else {
            return XCTFail("reap must broadcast a snapshot frame, nothing else")
        }
        XCTAssertEqual(after.sessions.count, 0)
        XCTAssertNil(after.dominant)
    }
}
