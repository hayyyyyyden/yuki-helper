import XCTest
import HelperKit
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/adapters/claude-code-hook.test.ts.
final class ClaudeCodeHookAdapterTests: XCTestCase {
    private func hook(_ hook: String = "PreToolUse",
                      sessionId: String = "test-session",
                      toolName: String? = nil) -> HookPayload {
        HookPayload(hook: hook, sessionId: sessionId, toolName: toolName)
    }

    func testPreToolUseMapsToWorkingWithCorrectActivity() {
        let cases: [(String, ActivityKind?)] = [
            ("Edit", .writing), ("Write", .writing), ("MultiEdit", .writing), ("NotebookEdit", .writing),
            ("Read", .reading), ("Glob", .reading), ("Grep", .reading), ("WebFetch", .reading), ("WebSearch", .reading),
            ("Bash", .running),
            ("Agent", .planning), ("TaskCreate", .planning), ("TaskUpdate", .planning), ("TaskList", .planning),
            // Retired pre-2.x names (zero corpus occurrences) and background-job
            // tools are deliberately unmapped — generic working, no activity.
            ("TodoWrite", nil), ("Task", nil), ("TaskOutput", nil), ("TaskStop", nil),
            ("UnknownTool", nil),
        ]
        for (tool, activity) in cases {
            let event = ClaudeCodeHookAdapter.fromHook(hook(toolName: tool))
            XCTAssertEqual(event?.state, .working, "\(tool) → working")
            XCTAssertEqual(event?.activity, activity, "\(tool) → \(activity.map { $0.rawValue } ?? "null")")
        }
    }

    func testPreToolUseAskUserQuestionIsWaiting() {
        let event = ClaudeCodeHookAdapter.fromHook(hook(toolName: "AskUserQuestion"))
        XCTAssertEqual(event?.state, .waiting)
        XCTAssertNil(event?.activity)
    }

    func testNotificationIsWaiting() {
        XCTAssertEqual(ClaudeCodeHookAdapter.fromHook(hook("Notification"))?.state, .waiting)
    }

    func testStopIsDone() {
        XCTAssertEqual(ClaudeCodeHookAdapter.fromHook(hook("Stop"))?.state, .done)
    }

    func testSubagentStopIsUnmapped() {
        // A subagent finishing ≠ the session finishing; mapping it to done would
        // flash done mid-turn each time a delegated subagent returns. Unmapped.
        XCTAssertNil(ClaudeCodeHookAdapter.fromHook(hook("SubagentStop")))
    }

    func testExitPlanModeIsWaiting() {
        // Plan approval hands control back to the user, like AskUserQuestion.
        XCTAssertEqual(ClaudeCodeHookAdapter.fromHook(hook(toolName: "ExitPlanMode"))?.state, .waiting)
    }

    func testPreservesSessionId() {
        XCTAssertEqual(ClaudeCodeHookAdapter.fromHook(hook(sessionId: "my-real-session"))?.sessionId,
                       "my-real-session")
    }

    func testAgentKindIsClaudeCode() {
        XCTAssertEqual(ClaudeCodeHookAdapter.fromHook(hook())?.agentKind, "claude-code")
    }

    func testUnknownHookTypeReturnsNil() {
        XCTAssertNil(ClaudeCodeHookAdapter.fromHook(hook("SomeUnknownHook")))
    }

    func testPostToolUseWorkingSameActivityAsPre() {
        let event = ClaudeCodeHookAdapter.fromHook(hook("PostToolUse", toolName: "Bash"))
        XCTAssertEqual(event?.state, .working)
        XCTAssertEqual(event?.activity, .running)
    }
}
