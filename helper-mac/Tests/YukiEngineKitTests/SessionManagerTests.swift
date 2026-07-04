import XCTest
import HelperKit
@testable import YukiEngineKit

// Fusion cases ported from the legacy Node engine's src/__tests__/session.test.ts.
// TTL reaping is characterized directly here via the injectable `reap(now:)` —
// the Node reaper (setInterval + Date.now()) was untested and awkward to drive
// through vitest fake timers; the Swift seam makes the behavior deterministic.
final class SessionManagerTests: XCTestCase {
    // ── builders ─────────────────────────────────────────────────────────────
    private func hookEvent(_ h: String, _ tool: String? = nil) -> YukiEvent {
        ClaudeCodeHookAdapter.fromHook(HookPayload(hook: h, sessionId: "sess", toolName: tool))!
    }
    /// Journal tool_use with an explicit line timestamp: echoes (the real thing
    /// the suppression exists for) are lines written BEFORE the hook fired, so
    /// tests date them explicitly rather than leaning on parse order.
    private func toolUse(_ name: String, at date: Date? = nil) -> YukiEvent {
        let ts = date.map { ",\"timestamp\":\"\(ISO8601.now($0))\"" } ?? ""
        return ClaudeCodeJsonlAdapter.parseLine(
            "{\"type\":\"assistant\"\(ts),\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"\(name)\",\"input\":{}}]}}",
            sessionId: "sess")!
    }
    private func userTextEvent(_ text: String, at date: Date? = nil) -> YukiEvent {
        let ts = date.map { ",\"timestamp\":\"\(ISO8601.now($0))\"" } ?? ""
        return ClaudeCodeJsonlAdapter.parseLine(
            "{\"type\":\"user\",\"userType\":\"external\"\(ts),\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"\(text)\"}]}}",
            sessionId: "sess")!
    }
    private func toolResultError() -> YukiEvent {
        ClaudeCodeJsonlAdapter.parseLine(
            "{\"type\":\"user\",\"userType\":\"tool_result\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"x\",\"is_error\":true}]}}",
            sessionId: "sess")!
    }
    private func interruptEvent() -> YukiEvent {
        ClaudeCodeJsonlAdapter.parseLine(
            "{\"type\":\"user\",\"userType\":\"external\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"[Request interrupted by user for tool use]\"}]}}",
            sessionId: "sess")!
    }
    private func eventAt(_ date: Date, state: SessionState = .working, sessionId: String = "sess") -> YukiEvent {
        YukiEvent(id: UUID().uuidString, sessionId: sessionId, agentKind: "claude-code",
                  state: state, activity: nil, timestamp: ISO8601.now(date))
    }
    private func stateOf(_ mgr: SessionManager) -> SessionState? {
        mgr.snapshot().sessions.first?.state
    }

    // ── hook/journal fusion ──────────────────────────────────────────────────
    func testLaggingJournalEchoDoesNotClobberHookWaiting() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(hookEvent("Notification"), source: .hook)   // permission prompt → waiting
        // The tool_use line the prompt is about was WRITTEN before the hook
        // fired; the watcher just delivers it late.
        mgr.update(toolUse("Bash", at: Date().addingTimeInterval(-5)), source: .journal)
        XCTAssertEqual(stateOf(mgr), .waiting)
    }

    func testFreshJournalTurnStartClearsHookWaiting() {
        // An idle-timeout Notification marks the session `waiting`; then the
        // user actually types. That user line postdates the waiting mark — it
        // is the turn starting, not an echo — and must surface as working, or
        // every consumer shows "needs you" through the whole first thinking
        // stretch of the new turn.
        let mgr = SessionManager(startReaper: false)
        mgr.update(hookEvent("Notification"), source: .hook)
        mgr.update(userTextEvent("please continue", at: Date().addingTimeInterval(1)),
                   source: .journal)
        XCTAssertEqual(stateOf(mgr), .working)
    }

    func testSuppressedEchoDoesNotExtendWaitingTTL() {
        let mgr = SessionManager(startReaper: false)
        let hookArrival = Date()
        mgr.update(hookEvent("Notification"), source: .hook)
        mgr.update(toolUse("Bash", at: hookArrival.addingTimeInterval(-5)), source: .journal)
        mgr.reap(now: hookArrival.addingTimeInterval(119))
        XCTAssertEqual(mgr.snapshot().sessions.count, 1)   // within TTL of the hook mark
        mgr.reap(now: hookArrival.addingTimeInterval(122))
        XCTAssertEqual(mgr.snapshot().sessions.count, 0)   // echoes bought no extra life
    }

    func testOrderIndependentJournalFirstThenHook() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(toolUse("Bash"), source: .journal)
        mgr.update(hookEvent("Notification"), source: .hook)
        XCTAssertEqual(stateOf(mgr), .waiting)
    }

    func testLaterHookMovesWaitingToWorking() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(hookEvent("Notification"), source: .hook)
        mgr.update(hookEvent("PostToolUse", "Bash"), source: .hook)  // approved → working
        XCTAssertEqual(stateOf(mgr), .working)
    }

    func testOnlyHookWaitingProtectedJournalWaitingYields() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(toolUse("AskUserQuestion"), source: .journal)  // journal waiting (Codex-style)
        mgr.update(toolUse("Bash"), source: .journal)             // journal working
        XCTAssertEqual(stateOf(mgr), .working)
    }

    func testJournalErrorSurfacesOverHookWaiting() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(hookEvent("Notification"), source: .hook)
        mgr.update(toolResultError(), source: .journal)
        XCTAssertEqual(stateOf(mgr), .error)
    }

    func testUserInterruptFreesStuckHookWaiting() {
        let mgr = SessionManager(startReaper: false)
        mgr.update(hookEvent("Notification"), source: .hook)  // waiting
        mgr.update(interruptEvent(), source: .journal)        // interrupt → idle
        XCTAssertEqual(stateOf(mgr), .idle)
    }

    // ── TTL reaping ──────────────────────────────────────────────────────────
    func testReapNotifiesListenersWithPostReapSnapshot() {
        let mgr = SessionManager(startReaper: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var notifications: [(YukiEvent?, SnapshotPayload)] = []
        mgr.onChange { notifications.append(($0, $1)) }
        mgr.update(eventAt(t0), source: .hook)
        XCTAssertEqual(stateOf(mgr), .working)
        XCTAssertEqual(notifications.count, 1)

        mgr.reap(now: t0.addingTimeInterval(121))          // > 120s TTL
        XCTAssertEqual(mgr.snapshot().sessions.count, 0)
        // Evicting the dominant session IS a state change (working → nothing):
        // without this notification the menu bar, LAN clients and the CloudKit
        // record all freeze on `working` forever.
        XCTAssertEqual(notifications.count, 2)
        XCTAssertNil(notifications.last?.0)                 // reap has no triggering event
        XCTAssertEqual(notifications.last?.1.sessions.count, 0)
        XCTAssertNil(notifications.last?.1.dominant)        // consumers resolve this to idle
    }

    func testReapThatEvictsNothingStaysSilent() {
        let mgr = SessionManager(startReaper: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var events = 0
        mgr.onChange { _, _ in events += 1 }
        mgr.update(eventAt(t0), source: .hook)
        mgr.reap(now: t0.addingTimeInterval(60))           // nothing stale yet
        XCTAssertEqual(events, 1)                          // the 30s timer must not spam
    }

    func testDoesNotReapWithinTTL() {
        let mgr = SessionManager(startReaper: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        mgr.update(eventAt(t0), source: .hook)
        mgr.reap(now: t0.addingTimeInterval(119))          // < 120s → kept
        XCTAssertEqual(mgr.snapshot().sessions.count, 1)
    }

    func testReapEvictsOnlyStaleSessions() {
        let mgr = SessionManager(startReaper: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        mgr.update(eventAt(t0, sessionId: "old"), source: .hook)
        mgr.update(eventAt(t0.addingTimeInterval(100), sessionId: "fresh"), source: .hook)
        mgr.reap(now: t0.addingTimeInterval(150))          // old: 150s evict · fresh: 50s keep
        XCTAssertEqual(mgr.snapshot().sessions.map { $0.sessionId }, ["fresh"])
    }
}
