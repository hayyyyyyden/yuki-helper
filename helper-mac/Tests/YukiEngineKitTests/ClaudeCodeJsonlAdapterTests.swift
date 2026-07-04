import XCTest
import HelperKit
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/adapters/claude-code-jsonl.test.ts.
final class ClaudeCodeJsonlAdapterTests: XCTestCase {
    private let SID = "test-session"

    private func line(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }
    private func parse(_ obj: [String: Any], _ sid: String? = nil) -> YukiEvent? {
        ClaudeCodeJsonlAdapter.parseLine(line(obj), sessionId: sid ?? SID)
    }

    func testThinkingBlockWorkingThinking() {
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "thinking", "thinking": "hmm..."]]]])
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .thinking)
    }

    func testToolUseEditWorkingWriting() {
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "tool_use", "name": "Edit", "input": [:]]]]])
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .writing)
    }

    func testToolUseBashWorkingRunning() {
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "tool_use", "name": "Bash", "input": [:]]]]])
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .running)
    }

    func testToolUseReadWorkingReading() {
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "tool_use", "name": "Read", "input": [:]]]]])
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .reading)
    }

    func testToolUseAskUserQuestionWaiting() {
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "tool_use", "name": "AskUserQuestion", "input": [:]]]]])
        XCTAssertEqual(e?.state, .waiting)
        XCTAssertNil(e?.activity)
    }

    func testToolUseExitPlanModeWaiting() {
        // Plan approval hands control back to the user, like AskUserQuestion.
        let e = parse(["type": "assistant",
                       "message": ["content": [["type": "tool_use", "name": "ExitPlanMode", "input": [:]]]]])
        XCTAssertEqual(e?.state, .waiting)
        XCTAssertNil(e?.activity)
    }

    func testAutoModeClassifierDenialIsNotError() {
        // The auto-mode classifier declining a tool: the agent adjusts and
        // continues on its own — not an error, so emit nothing (stay working).
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": true,
                                                 "content": "Permission to run this command was denied by the Claude Code auto mode classifier. Reason: ..."]]]])
        XCTAssertNil(e)
    }

    func testToolResultIsErrorError() {
        let e = parse(["type": "user", "userType": "tool_result",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": true]]]])
        XCTAssertEqual(e?.state, .error)
    }

    func testResultSuccessDone() {
        let e = parse(["type": "result", "subtype": "success"])
        XCTAssertEqual(e?.state, .done)
        XCTAssertNil(e?.activity)
    }

    func testNonErrorToolResultNil() {
        let e = parse(["type": "user", "userType": "tool_result",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": false]]]])
        XCTAssertNil(e)
    }

    func testInterruptMarkerForToolUseIdle() {
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "text", "text": "[Request interrupted by user for tool use]"]]]])
        XCTAssertEqual(e?.state, .idle)
        XCTAssertNil(e?.activity)
    }

    func testInterruptMarkerNoToolIdle() {
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "text", "text": "[Request interrupted by user]"]]]])
        XCTAssertEqual(e?.state, .idle)
    }

    func testOrdinaryUserTextStartsTheTurnWorking() {
        // The human typing is the start of a turn: without this signal every
        // consumer sits on the previous state (e.g. Done) through the first —
        // possibly very long — thinking stretch of the new turn.
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "text", "text": "please continue"]]]])
        XCTAssertEqual(e?.state, .working)
        XCTAssertEqual(e?.activity, .thinking)
    }

    func testCurrentFormatToolResultErrorSurfaces() {
        // Current Claude Code marks round-trips `external` (not `tool_result`).
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": true]]]])
        XCTAssertEqual(e?.state, .error)
    }

    func testCurrentFormatToolResultSuccessStaysSilent() {
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": false]]]])
        XCTAssertNil(e)
    }

    func testUserRejectionToolResultIsIdleNotError() {
        // Real denial line (verified against live transcripts): clicking "No" on
        // a permission prompt writes is_error:true with this exact content — a
        // user-driven stop, not the agent erring. It must not flash `error`.
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": true,
                                                "content": "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed."]]]])
        XCTAssertEqual(e?.state, .idle)
        XCTAssertNil(e?.activity)
    }

    func testUserRejectionInBlockArrayContentIsIdle() {
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [["type": "tool_result", "tool_use_id": "x", "is_error": true,
                                                "content": [["type": "text", "text": "The user doesn't want to proceed with this tool use."]]]]]])
        XCTAssertEqual(e?.state, .idle)
    }

    func testRejectionMixedWithRealErrorStaysError() {
        let e = parse(["type": "user", "userType": "external",
                       "message": ["content": [
                           ["type": "tool_result", "tool_use_id": "x", "is_error": true,
                            "content": "The user doesn't want to proceed with this tool use."],
                           ["type": "tool_result", "tool_use_id": "y", "is_error": true,
                            "content": "Exit code 1\nerror: failed to push some refs"]]]])
        XCTAssertEqual(e?.state, .error)
    }

    func testApiErrorSystemLineSurfacesAsError() {
        // Real shape: {"type":"system","subtype":"api_error","level":"error",…} —
        // the only signal while the agent is stuck retrying the API.
        let e = parse(["type": "system", "subtype": "api_error", "level": "error"])
        XCTAssertEqual(e?.state, .error)
        XCTAssertNil(e?.activity)
    }

    func testLineTimestampPropagatesToEvent() {
        let e = parse(["type": "result", "subtype": "success",
                       "timestamp": "2026-07-02T07:37:09.192Z"])
        XCTAssertEqual(e?.timestamp, "2026-07-02T07:37:09.192Z")
    }

    func testMissingLineTimestampFallsBackToParseTime() throws {
        let e = try XCTUnwrap(parse(["type": "result", "subtype": "success"]))
        let date = try XCTUnwrap(ISO8601.date(e.timestamp))
        XCTAssertLessThan(abs(date.timeIntervalSinceNow), 5)
    }

    func testInvalidJSONNil() {
        XCTAssertNil(ClaudeCodeJsonlAdapter.parseLine("not json", sessionId: SID))
    }

    func testEmptyLineNil() {
        XCTAssertNil(ClaudeCodeJsonlAdapter.parseLine("", sessionId: SID))
    }

    func testSystemMessageNil() {
        XCTAssertNil(parse(["type": "system", "subtype": "init"]))
    }

    func testPreservesSessionId() {
        let e = parse(["type": "result", "subtype": "success"], "my-session-xyz")
        XCTAssertEqual(e?.sessionId, "my-session-xyz")
    }
}
