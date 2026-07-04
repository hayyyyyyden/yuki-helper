import XCTest
import HelperKit
@testable import YukiEngineKit

// codexSessionId + defaultSources ported from watcher.test.ts. The tail behavior
// (byte offset, split-line recovery, old-file skip) is characterized here by
// driving handleAdd/handleChange directly — deterministic, no FSEvents latency.
// (watcher.integration.test.ts uses live chokidar; the FSEvents equivalent is
// verified in Mac 对拍.)
final class JournalWatcherTests: XCTestCase {
    private var tmp = ""

    override func setUp() {
        super.setUp()
        tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("yuki-wtest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
        super.tearDown()
    }

    // ── codexSessionId ────────────────────────────────────────────────────────
    func testCodexSessionIdExtractsTrailingUuid() {
        XCTAssertEqual(
            JournalWatcher.codexSessionId("/Users/x/.codex/sessions/2026/06/15/rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl"),
            "019ec9ab-023b-7143-81cc-4f2bf77f2f68")
    }
    func testCodexSessionIdDistinctSessions() {
        let a = JournalWatcher.codexSessionId("/p/rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        let b = JournalWatcher.codexSessionId("/p/rollout-2026-06-15T13-59-22-019ec9a6-0852-7803-8b59-8128706a7ac6.jsonl")
        XCTAssertNotEqual(a, b)
    }
    func testCodexSessionIdFallsBackToBasename() {
        XCTAssertEqual(JournalWatcher.codexSessionId("/p/weird-name.jsonl"), "weird-name")
    }

    // ── defaultSources ────────────────────────────────────────────────────────
    func testDefaultSourcesWatchBoth() {
        let names = JournalWatcher.defaultSources().map { $0.name }
        XCTAssertTrue(names.contains("claude-code"))
        XCTAssertTrue(names.contains("codex"))
    }
    func testClaudeSourceSessionIdFromBasename() {
        let claude = JournalWatcher.defaultSources().first { $0.name == "claude-code" }!
        XCTAssertEqual(claude.sessionId("/p/0d910c09-3a93-41be-bec7-f10e55c9c537.jsonl"),
                       "0d910c09-3a93-41be-bec7-f10e55c9c537")
    }

    // ── tail behavior ─────────────────────────────────────────────────────────
    func testTailsAppendedLinesEndToEnd() {
        let file = makeFile("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.handleAdd(file, src)   // fresh file, empty → position 0

        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))
        append(file, line(["type": "response_item", "payload": ["type": "function_call", "name": "exec_command"]]))
        append(file, line(["type": "event_msg", "payload": ["type": "task_complete"]]))
        w.handleChange(file, src)

        XCTAssertTrue(events.allSatisfy { $0.agentKind == "codex" })
        XCTAssertTrue(events.allSatisfy { $0.sessionId == "019ec9ab-023b-7143-81cc-4f2bf77f2f68" })
        let sig = events.map { "\($0.state.rawValue)/\($0.activity?.rawValue ?? "-")" }
        XCTAssertTrue(sig.contains("working/running"))
        XCTAssertTrue(sig.contains("done/-"))
    }

    func testRecoversWhenFileIsTruncatedBelowOffset() {
        let file = makeFile("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.handleAdd(file, src)

        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))
        w.handleChange(file, src)
        XCTAssertEqual(events.filter { $0.state == .working }.count, 1)

        // Truncate below our offset. The watcher observes the shrink (FSEvents
        // fires on truncation) and resets its offset — without that reset the
        // `size <= pos` guard would wedge this path silently forever.
        try? "".write(toFile: file, atomically: true, encoding: .utf8)
        w.handleChange(file, src)   // sees size < pos → reset to 0

        append(file, line(["type": "event_msg", "payload": ["type": "task_complete"]]))
        w.handleChange(file, src)
        XCTAssertEqual(events.filter { $0.state == .done }.count, 1)  // read past truncation
    }

    func testRecoversLineSplitAcrossTwoWrites() {
        let file = makeFile("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.handleAdd(file, src)

        let full = line(["type": "event_msg", "payload": ["type": "task_complete"]])
        let cut = full.count / 2
        append(file, String(full.prefix(cut)))          // first half — invalid JSON alone
        w.handleChange(file, src)
        XCTAssertEqual(events.filter { $0.state == .done }.count, 0)  // held in remainder

        append(file, String(full.dropFirst(cut)))        // second half completes the line
        w.handleChange(file, src)
        XCTAssertEqual(events.filter { $0.state == .done }.count, 1)  // no partial-line loss
    }

    // ── startup catch-up scan ─────────────────────────────────────────────────
    func testScanExistingReplaysRecentFilesIncludingNestedDirs() throws {
        // Codex nests rollouts under YYYY/MM/DD — the scan must recurse.
        let nested = (tmp as NSString).appendingPathComponent("2026/07/02")
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let file = (nested as NSString).appendingPathComponent("rollout-2026-07-02T10-00-00-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        FileManager.default.createFile(atPath: file, contents: nil)
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))

        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.scanExisting()   // what start() dispatches for pre-existing journals
        XCTAssertEqual(events.map { $0.state }, [.working],
                       "a Helper started mid-session must see the in-flight turn")
        XCTAssertEqual(events.first?.sessionId, "019ec9ab-023b-7143-81cc-4f2bf77f2f68")
    }

    func testScanExistingSkipsOldFilesButStillTracksThem() throws {
        let file = makeFile("rollout-old-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-11 * 60)], ofItemAtPath: file)

        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.scanExisting()
        XCTAssertEqual(events.count, 0, "history must stay quiet")

        append(file, line(["type": "event_msg", "payload": ["type": "task_complete"]]))
        w.handleChange(file, src)
        XCTAssertEqual(events.map { $0.state }, [.done], "but new writes are live")
    }

    // ── stale-line guard ──────────────────────────────────────────────────────
    func testReplayDropsStaleLinesKeepsFreshOnes() {
        // A resumed session copies its whole history into a fresh file (fresh
        // mtime!). Replaying it must not re-fire old states — a stale `waiting`
        // would beg the user for two phantom minutes.
        let file = makeFile("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]],
                          at: Date().addingTimeInterval(-30 * 60)))          // yesterday's turn
        append(file, line(["type": "response_item", "payload": ["type": "function_call", "name": "exec_command"]],
                          at: Date().addingTimeInterval(-10 * 60)))          // still stale
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]],
                          at: Date().addingTimeInterval(-5)))                // in-flight turn

        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.handleAdd(file, src)
        XCTAssertEqual(events.count, 1, "only the fresh line may fire")
        XCTAssertEqual(events.first?.state, .working)
    }

    func testSkipsOldFilesButTracksPositionForNewWrites() throws {
        let file = makeFile("rollout-old-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))  // pre-existing content
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-11 * 60)], ofItemAtPath: file)  // > 10 min old

        var events: [YukiEvent] = []
        let src = codexSource()
        let w = JournalWatcher(cb: { events.append($0) }, sources: [src])
        w.handleAdd(file, src)                            // old file → skip existing, track EOF
        XCTAssertEqual(events.count, 0)

        append(file, line(["type": "event_msg", "payload": ["type": "task_complete"]]))  // new write
        w.handleChange(file, src)
        XCTAssertEqual(events.filter { $0.state == .done }.count, 1)  // picked up
    }

    // ── start(): pre-existing journal catch-up (the async scan wiring) ─────────
    func testStartPicksUpJournalThatExistedBeforeLaunch() {
        let file = makeFile("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        append(file, line(["type": "event_msg", "payload": ["type": "task_started"]]))

        let lock = NSLock()
        var events: [YukiEvent] = []
        let w = JournalWatcher(cb: { e in lock.lock(); events.append(e); lock.unlock() },
                               sources: [codexSource()])
        w.start()
        defer { w.stop() }

        let deadline = Date().addingTimeInterval(5)
        var sawWorking = false
        while Date() < deadline {
            lock.lock(); sawWorking = events.contains { $0.state == .working }; lock.unlock()
            if sawWorking { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(sawWorking, "start() must replay a recent pre-existing journal without waiting for its next write")
    }

    // ── live FSEvents watch (exercises start() → FSEventStream → callback) ──────
    // Guards the C-interop that a compile-only check can't: a wrong flag makes
    // eventPaths a char** and the [String] bridge segfaults. This test would crash
    // the run if that regressed.
    func testStartWatchesLiveFilesystemAndEmitsEvent() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("yuki-fsev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let lock = NSLock()
        var events: [YukiEvent] = []
        let w = JournalWatcher(cb: { e in lock.lock(); events.append(e); lock.unlock() },
                               sources: [WatchSource(name: "codex", dir: dir,
                                                     parse: CodexJsonlAdapter.parseLine,
                                                     sessionId: JournalWatcher.codexSessionId)])
        w.start()
        defer { w.stop() }
        Thread.sleep(forTimeInterval: 0.5)   // let FSEvents register the dir

        let file = (dir as NSString).appendingPathComponent("rollout-2026-06-15T14-04-48-019ec9ab-023b-7143-81cc-4f2bf77f2f68.jsonl")
        FileManager.default.createFile(atPath: file, contents: nil)
        if let fh = FileHandle(forWritingAtPath: file) {
            fh.write(Data("{\"timestamp\":\"t\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n".utf8))
            try? fh.close()
        }

        let deadline = Date().addingTimeInterval(5)
        var sawDone = false
        while Date() < deadline {
            lock.lock(); sawDone = events.contains { $0.state == .done }; lock.unlock()
            if sawDone { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(sawDone, "live FSEvents watch should deliver a done event")
    }

    // ── helpers ───────────────────────────────────────────────────────────────
    private func codexSource() -> WatchSource {
        WatchSource(name: "codex", dir: tmp,
                    parse: CodexJsonlAdapter.parseLine,
                    sessionId: JournalWatcher.codexSessionId)
    }
    private func makeFile(_ name: String) -> String {
        let path = (tmp as NSString).appendingPathComponent(name)
        FileManager.default.createFile(atPath: path, contents: Data())
        return path
    }
    /// Journal lines carry real timestamps; events parsed from lines older than
    /// the stale threshold are dropped by design, so fixtures default to "now"
    /// and tests date lines explicitly when staleness is the point.
    private func line(_ obj: [String: Any], at date: Date = Date()) -> String {
        var full = obj
        full["timestamp"] = ISO8601.now(date)
        let data = try! JSONSerialization.data(withJSONObject: full)
        return String(data: data, encoding: .utf8)! + "\n"
    }
    private func append(_ path: String, _ text: String) {
        let fh = FileHandle(forWritingAtPath: path)!
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        fh.write(Data(text.utf8))
    }
}
