import XCTest
import HelperKit
@testable import YukiEngineKit

// The blocked-on-approval detector: a codex rollout whose LAST line is a
// pending tool call, silent past a threshold, with the fd still held by codex,
// is a session waiting on the user — not "working", and never reap-fodder.
final class CodexWaitDetectorTests: XCTestCase {
    private var tempFiles: [URL] = []

    override func tearDown() {
        for f in tempFiles { try? FileManager.default.removeItem(at: f) }
        tempFiles = []
    }

    // ── line fixtures (shapes lifted from real 2026-07 rollouts) ───────────────
    private let escalatedExec = #"{"timestamp":"2026-07-03T10:34:44.289Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"date\",\"sandbox_permissions\":\"require_escalated\",\"justification\":\"…\"}","call_id":"fc_1"}}"#
    private let plainExec = #"{"timestamp":"2026-07-03T10:34:44.289Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"ls\",\"yield_time_ms\":1000}","call_id":"fc_2"}}"#
    private let userInputCall = #"{"timestamp":"2026-07-03T10:34:44.289Z","type":"response_item","payload":{"type":"custom_tool_call","name":"request_user_input","input":"pick one","call_id":"fc_3"}}"#
    private let taskComplete = #"{"timestamp":"2026-07-03T10:34:50.000Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"done"}}"#
    private let taskStarted = #"{"timestamp":"2026-07-03T10:34:34.000Z","type":"event_msg","payload":{"type":"task_started"}}"#
    private let reasoning = #"{"timestamp":"2026-07-03T10:34:43.222Z","type":"response_item","payload":{"type":"reasoning","summary":[]}}"#
    private let approvalMsg = #"{"timestamp":"2026-07-03T10:34:44.289Z","type":"event_msg","payload":{"type":"exec_approval_request"}}"#

    // ── classification ─────────────────────────────────────────────────────────
    func testPendingKindClassification() {
        XCTAssertEqual(CodexWaitDetector.pendingKind(line: escalatedExec), .prompt)
        XCTAssertEqual(CodexWaitDetector.pendingKind(line: userInputCall), .prompt)
        XCTAssertEqual(CodexWaitDetector.pendingKind(line: approvalMsg), .prompt)
        XCTAssertEqual(CodexWaitDetector.pendingKind(line: plainExec), .call)
        XCTAssertNil(CodexWaitDetector.pendingKind(line: taskComplete))
        XCTAssertNil(CodexWaitDetector.pendingKind(line: taskStarted))
        XCTAssertNil(CodexWaitDetector.pendingKind(line: reasoning))
        XCTAssertNil(CodexWaitDetector.pendingKind(line: "not json"))
        XCTAssertNil(CodexWaitDetector.pendingKind(line: "{}"))
    }

    func testLastLineOfReadsTailOnly() throws {
        let path = try write(lines: [taskStarted, reasoning, escalatedExec])
        XCTAssertEqual(CodexWaitDetector.pendingKind(lastLineOf: path), .prompt)
        let done = try write(lines: [taskStarted, escalatedExec, taskComplete])
        XCTAssertNil(CodexWaitDetector.pendingKind(lastLineOf: done))
    }

    // ── liveness via real lsof ─────────────────────────────────────────────────
    func testLsofSeesHolderCommandsAndRequiresCodex() throws {
        let path = try write(lines: [escalatedExec])
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        let holders = CodexWaitDetector.holderCommands(path)
        XCTAssertFalse(holders.isEmpty, "xctest holds the fd — lsof must see it")
        XCTAssertFalse(CodexWaitDetector.lsofHoldsOpen(path),
                       "held by xctest, not codex — must NOT count as a live session")
        try fh.close()
        XCTAssertTrue(CodexWaitDetector.holderCommands(path).isEmpty, "closed — nobody holds it")
    }

    // ── the PixelHQ path: request_user_input is waiting the instant it appears ─
    func testAdapterMapsRequestUserInputToWaitingInstantly() {
        let e = CodexJsonlAdapter.parseLine(userInputCall, sessionId: "s")
        XCTAssertEqual(e?.state, .waiting)
        XCTAssertNil(e?.activity)
    }

    // ── tick behavior (synthetic clock, stubbed liveness) ──────────────────────
    private func makeDetector(open: @escaping (String) -> Bool)
        -> (detector: CodexWaitDetector, events: () -> [YukiEvent]) {
        // Test-only convenience: events append on the caller's thread because
        // tick(now:) is driven synchronously here (no timer, no queue hops).
        var received: [YukiEvent] = []
        let d = CodexWaitDetector(cb: { received.append($0) }, isFileOpen: open)
        return (d, { received })
    }

    func testPromptSurfacesAsWaitingAndReasserts() throws {
        let path = try write(lines: [taskStarted, escalatedExec])
        let mtime = try modificationDate(path)
        let (d, events) = makeDetector(open: { _ in true })
        d.note(path: path, sessionId: "sid-1")

        d.tick(now: mtime.addingTimeInterval(CodexWaitDetector.promptThreshold - 5))  // too fresh
        XCTAssertEqual(events().count, 0)

        d.tick(now: mtime.addingTimeInterval(CodexWaitDetector.promptThreshold + 1))
        XCTAssertEqual(events().count, 1)
        XCTAssertEqual(events().first?.state, .waiting)
        XCTAssertEqual(events().first?.sessionId, "sid-1")
        XCTAssertEqual(events().first?.agentKind, "codex")

        d.tick(now: mtime.addingTimeInterval(CodexWaitDetector.promptThreshold + 30)) // re-assert keeps TTL fresh
        XCTAssertEqual(events().count, 2)
    }

    func testPlainCallWaitsForStuckThreshold() throws {
        let path = try write(lines: [taskStarted, plainExec])
        let mtime = try modificationDate(path)
        let (d, events) = makeDetector(open: { _ in true })
        d.note(path: path, sessionId: "sid-2")

        d.tick(now: mtime.addingTimeInterval(60))       // slow tool — not waiting yet
        XCTAssertEqual(events().count, 0)
        d.tick(now: mtime.addingTimeInterval(121))      // silent past any healthy round-trip
        XCTAssertEqual(events().count, 1)
        XCTAssertEqual(events().first?.state, .waiting)
    }

    func testCompletedTurnNeverWaits() throws {
        let path = try write(lines: [taskStarted, escalatedExec, taskComplete])
        let mtime = try modificationDate(path)
        let (d, events) = makeDetector(open: { _ in true })
        d.note(path: path, sessionId: "sid-3")
        d.tick(now: mtime.addingTimeInterval(9_999))
        XCTAssertEqual(events().count, 0, "task_complete last = normal done→idle flow")
    }

    func testClosedFileDropsSilently() throws {
        let path = try write(lines: [taskStarted, escalatedExec])
        let mtime = try modificationDate(path)
        var open = false
        let (d, events) = makeDetector(open: { _ in open })
        d.note(path: path, sessionId: "sid-4")

        d.tick(now: mtime.addingTimeInterval(31))       // codex gone → drop, no event
        XCTAssertEqual(events().count, 0)
        open = true                                      // even if a pid reappears,
        d.tick(now: mtime.addingTimeInterval(62))        // the path was dropped
        XCTAssertEqual(events().count, 0)
    }

    func testResumedJournalStopsWaiting() throws {
        let path = try write(lines: [taskStarted, escalatedExec])
        let mtime = try modificationDate(path)
        let (d, events) = makeDetector(open: { _ in true })
        d.note(path: path, sessionId: "sid-5")
        d.tick(now: mtime.addingTimeInterval(31))
        XCTAssertEqual(events().count, 1)

        // User approved: codex writes again and the turn completes.
        try append(line: taskComplete, to: path)
        let newMtime = try modificationDate(path)
        d.tick(now: newMtime.addingTimeInterval(9_999))  // memo must re-read on mtime change
        XCTAssertEqual(events().count, 1, "no further waiting after task_complete")
    }

    // ── keep-alive through the reaper ──────────────────────────────────────────
    func testReassertedWaitingSurvivesReaperUntilProcessDies() throws {
        let path = try write(lines: [taskStarted, escalatedExec])
        let mtime = try modificationDate(path)
        let manager = SessionManager(startReaper: false)
        var open = true
        let d = CodexWaitDetector(cb: { manager.update($0, source: .journal) },
                                  isFileOpen: { _ in open })
        d.note(path: path, sessionId: "sid-6")

        let t1 = mtime.addingTimeInterval(31)
        d.tick(now: t1)
        XCTAssertEqual(manager.snapshot().sessions.first?.state, .waiting)

        // Ticks keep updatedAt fresh: a reap AFTER the original TTL horizon
        // (the old bug's eviction point) leaves the session alone.
        let t2 = t1.addingTimeInterval(SessionManager.sessionTTL)
        d.tick(now: t2)
        manager.reap(now: t2.addingTimeInterval(1))
        XCTAssertEqual(manager.snapshot().sessions.count, 1, "blocked session must outlive the TTL")

        // Codex quits: re-asserts stop, the normal TTL clears the entry.
        open = false
        d.tick(now: t2.addingTimeInterval(60))
        manager.reap(now: t2.addingTimeInterval(SessionManager.sessionTTL + 61))
        XCTAssertEqual(manager.snapshot().sessions.count, 0)
    }

    // ── watcher wiring: a Helper started AFTER the block still finds it ────────
    func testWatcherRegistersOldBlockedJournal() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuki-wait-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sid = "00000000-0000-4000-8000-0000000000aa"
        let file = dir.appendingPathComponent("rollout-2026-07-03T20-34-03-\(sid).jsonl")
        try Data((taskStarted + "\n" + escalatedExec + "\n").utf8).write(to: file)
        // Older than recentThreshold: the tail path skips it — the detector must not.
        let past = Date().addingTimeInterval(-20 * 60)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)

        var received: [YukiEvent] = []
        let source = WatchSource(name: "codex", dir: dir.path,
                                 parse: CodexJsonlAdapter.parseLine,
                                 sessionId: JournalWatcher.codexSessionId)
        let watcher = JournalWatcher(cb: { received.append($0) },
                                     sources: [source],
                                     isCodexFileOpen: { _ in true })
        watcher.handleAdd(file.path, source)
        XCTAssertEqual(received.count, 0, "old file: no replayed events")

        watcher.waitDetector.tick(now: Date())
        XCTAssertEqual(received.map(\.state), [.waiting])
        XCTAssertEqual(received.first?.sessionId, sid)
    }

    func testRelicJournalIsDroppedWithoutClassification() throws {
        let path = try write(lines: [taskStarted, escalatedExec])
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-25 * 3600)], ofItemAtPath: path)
        let (d, events) = makeDetector(open: { _ in true })
        d.note(path: path, sessionId: "sid-7")
        d.tick(now: Date())
        XCTAssertEqual(events().count, 0, "days-old relics never surface")

        // …and it was dropped, not merely skipped: a fresh-looking mtime later
        // (impossible for a real relic, but proves the drop) emits nothing.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-31)], ofItemAtPath: path)
        d.tick(now: Date())
        XCTAssertEqual(events().count, 0)
    }

    // ── the 2026-07-03 reverse bug: waiting must HEAL when the block resolves ──
    //
    // Live repro: two codex sessions blocked on approvals showed `waiting`
    // (correct); the user cancelled both; codex appended turn_aborted to the
    // journals — but FSEvents delivered no per-file events for those appends
    // (coalesced under load), so the idle never landed and the menu sat on
    // "Waiting for you" with nobody waiting. The reconcile sweep must pick the
    // appends up by stat, and the stale-line guard must NOT re-drop them for
    // arriving late.
    func testBlockedThenAbortedHealsViaReconcile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuki-heal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sid = "00000000-0000-4000-8000-0000000000bb"
        let file = dir.appendingPathComponent("rollout-2026-07-03T20-34-03-\(sid).jsonl")
        try Data((taskStarted + "\n" + escalatedExec + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-20 * 60)], ofItemAtPath: file.path)

        let manager = SessionManager(startReaper: false)
        let source = WatchSource(name: "codex", dir: dir.path,
                                 parse: CodexJsonlAdapter.parseLine,
                                 sessionId: JournalWatcher.codexSessionId)
        let watcher = JournalWatcher(cb: { manager.update($0, source: .journal) },
                                     sources: [source],
                                     isCodexFileOpen: { _ in true })
        watcher.handleAdd(file.path, source)          // old file: tracked at EOF, no replay
        watcher.waitDetector.tick(now: Date())
        XCTAssertEqual(manager.snapshot().sessions.first?.state, .waiting)

        // User cancels; codex appends — but the FSEvents delivery is LOST, and
        // by the time anything looks again the lines are past the stale window.
        let abortTs = ISO8601.now(Date().addingTimeInterval(-300))
        try append(line: #"{"timestamp":"\#(abortTs)","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#,
                   to: file.path)

        watcher.reconcile()                            // stat sweep, no FSEvents needed
        XCTAssertEqual(manager.snapshot().sessions.first?.state, .idle,
                       "recovered append must land despite its old line timestamp")

        // And the detector stays quiet afterwards — the turn is over.
        watcher.waitDetector.tick(now: Date().addingTimeInterval(31))
        XCTAssertEqual(manager.snapshot().sessions.first?.state, .idle)
    }

    func testDirectoryEventRescansSubtree() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuki-dirscan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var received: [YukiEvent] = []
        let source = WatchSource(name: "codex", dir: dir.path,
                                 parse: CodexJsonlAdapter.parseLine,
                                 sessionId: JournalWatcher.codexSessionId)
        let watcher = JournalWatcher(cb: { received.append($0) },
                                     sources: [source],
                                     isCodexFileOpen: { _ in true })

        // FSEvents hands us the DIRECTORY (coalesced batch) instead of files.
        let sid = "00000000-0000-4000-8000-0000000000cc"
        let file = dir.appendingPathComponent("rollout-2026-07-03T22-00-00-\(sid).jsonl")
        let started = #"{"timestamp":"\#(ISO8601.now())","type":"event_msg","payload":{"type":"task_started"}}"#
        try Data((started + "\n").utf8).write(to: file)
        watcher.handleFsEvent(dir.path, source)
        XCTAssertEqual(received.map(\.state), [.working], "dir event must discover the new journal")

        let complete = #"{"timestamp":"\#(ISO8601.now())","type":"event_msg","payload":{"type":"task_complete"}}"#
        try append(line: complete, to: file.path)
        watcher.handleFsEvent(dir.path, source)
        XCTAssertEqual(received.map(\.state), [.working, .done], "dir event must tail grown journals")
    }

    // ── helpers ────────────────────────────────────────────────────────────────
    private func write(lines: [String]) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yuki-detector-\(UUID().uuidString).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        tempFiles.append(url)
        return url.path
    }

    private func append(line: String, to path: String) throws {
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((line + "\n").utf8))
    }

    private func modificationDate(_ path: String) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
    }
}
