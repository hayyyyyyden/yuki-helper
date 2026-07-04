import XCTest
import HelperKit
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/adapters/codex-jsonl.test.ts.
final class CodexJsonlAdapterTests: XCTestCase {
    private let SID = "test-session"

    private func line(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }
    private func evt(_ payloadType: String, _ extra: [String: Any] = [:]) -> String {
        var payload: [String: Any] = ["type": payloadType]
        payload.merge(extra) { _, new in new }
        return line(["timestamp": "2026-06-15T05:00:00Z", "type": "event_msg", "payload": payload])
    }
    private func item(_ payloadType: String, _ extra: [String: Any] = [:]) -> String {
        var payload: [String: Any] = ["type": payloadType]
        payload.merge(extra) { _, new in new }
        return line(["timestamp": "2026-06-15T05:00:00Z", "type": "response_item", "payload": payload])
    }
    private func parse(_ raw: String, _ sid: String? = nil) -> YukiEvent? {
        CodexJsonlAdapter.parseLine(raw, sessionId: sid ?? SID)
    }

    func testTaskStartedWorking() {
        let e = parse(evt("task_started", ["turn_id": "t1"]))
        XCTAssertEqual(e?.state, .working)
        XCTAssertNil(e?.activity)
        XCTAssertEqual(e?.agentKind, "codex")
    }

    func testTaskCompleteDone() {
        XCTAssertEqual(parse(evt("task_complete", ["turn_id": "t1"]))?.state, .done)
    }

    func testTurnAbortedInterruptedIsIdle() {
        // User Ctrl-C is a pause, not a finished turn (parity with Claude's
        // interrupt marker → idle); `done` used to make the character celebrate.
        XCTAssertEqual(parse(evt("turn_aborted", ["reason": "interrupted"]))?.state, .idle)
        XCTAssertEqual(parse(evt("turn_aborted"))?.state, .idle)  // no reason → user stop
    }

    func testTurnAbortedErrorError() {
        XCTAssertEqual(parse(evt("turn_aborted", ["reason": "error"]))?.state, .error)
    }

    func testFunctionCallExecCommandRunning() {
        let e = parse(item("function_call", ["name": "exec_command"]))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .running)
    }

    func testCustomToolCallApplyPatchWriting() {
        let e = parse(item("custom_tool_call", ["name": "apply_patch"]))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .writing)
    }

    func testFunctionCallViewImageReading() {
        XCTAssertEqual(parse(item("function_call", ["name": "view_image"]))?.activity, .reading)
    }

    func testFunctionCallUpdatePlanPlanning() {
        XCTAssertEqual(parse(item("function_call", ["name": "update_plan"]))?.activity, .planning)
    }

    func testLocalShellCallRunning() {
        let e = parse(item("local_shell_call"))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .running)
    }

    func testUnknownMCPToolWorkingNullActivity() {
        let e = parse(item("function_call", ["name": "_add_review_to_pr"]))
        XCTAssertEqual(e?.state, .working)
        XCTAssertNil(e?.activity)
    }

    func testPatchApplyEndWorkingWriting() {
        let e = parse(evt("patch_apply_end"))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .writing)
    }

    func testWebSearchEndWorkingReading() {
        XCTAssertEqual(parse(evt("web_search_end"))?.activity, .reading)
    }

    func testMcpToolCallEndWorkingNull() {
        let e = parse(evt("mcp_tool_call_end"))
        XCTAssertEqual(e?.state, .working)
        XCTAssertNil(e?.activity)
    }

    func testTokenCountNoise() {
        XCTAssertNil(parse(evt("token_count")))
    }

    func testAgentMessageNil() {
        XCTAssertNil(parse(evt("agent_message")))
    }

    func testSessionMetaNil() {
        XCTAssertNil(parse(line(["type": "session_meta", "payload": ["id": "x", "cwd": "/tmp"]])))
    }

    func testResponseItemMessageNil() {
        // message items need no mapping: task_started already opened the turn
        // (user role) and task_complete closes it (assistant role) — verified
        // ordering in real rollouts.
        XCTAssertNil(parse(item("message")))
    }

    func testReasoningWorkingThinking() {
        // The Codex analog of a Claude `thinking` block. The Node engine dropped
        // these (1000+ per few weeks of real rollouts); mapping them keeps the
        // activity truthful through long reasoning stretches.
        let e = parse(item("reasoning"))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .thinking)
    }

    func testLineTimestampPropagatesToEvent() {
        // evt() stamps second-precision timestamps — both precisions must ride
        // through to the event (Claude writes milliseconds, Codex has both).
        XCTAssertEqual(parse(evt("task_started"))?.timestamp, "2026-06-15T05:00:00Z")
    }

    func testWebSearchCallReading() {
        XCTAssertEqual(parse(item("web_search_call"))?.activity, .reading)
    }

    func testToolSearchCallReading() {
        let e = parse(item("tool_search_call"))
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .reading)
    }

    func testImageGenerationCallWriting() {
        XCTAssertEqual(parse(item("image_generation_call"))?.activity, .writing)
    }

    func testInvalidJSONNil() {
        XCTAssertNil(parse("not json"))
    }

    func testMissingPayloadNil() {
        XCTAssertNil(parse(line(["type": "event_msg"])))
    }

    func testPreservesSessionId() {
        XCTAssertEqual(parse(evt("task_started"), "codex-xyz")?.sessionId, "codex-xyz")
    }
}
