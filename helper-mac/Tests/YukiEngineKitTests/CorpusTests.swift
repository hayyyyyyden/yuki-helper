import XCTest
import HelperKit
@testable import YukiEngineKit

// Golden-corpus tests: Fixtures/*.jsonl are SANITIZED REAL transcript lines
// sampled from ~/.claude/projects and ~/.codex/sessions (see doc/helper-corpus.md
// for provenance and the resampling flow). Hand-written fixtures drifted from the
// real format four separate times (silent reap, ignored user lines, the
// userType=="tool_result"-vs-"external" mismatch, interrupt-line shape) — these
// tests exist so format drift turns RED instead of silently parsing to nil:
//
//  * per-fixture STATE-SEQUENCE assertions (not single lines), and
//  * a completeness sweep: every corpus line must either produce an event or
//    match the explicit known-noise tables below. An unknown/renamed shape
//    fails; it can never again be swallowed as an unremarkable nil.
final class CorpusTests: XCTestCase {
    private typealias Step = (state: SessionState, activity: ActivityKind?)

    /// Every fixture in Tests/YukiEngineKitTests/Fixtures. The claude-/codex-
    /// prefix selects the adapter under test. Discovery is cross-checked in
    /// testFixtureDiscoveryMatchesKnownList so a new file can't dodge coverage.
    private static let allFixtures = [
        "claude-turn-basic",
        "claude-tool-error",
        "claude-interrupt",
        "claude-ask-user-question",
        "claude-headless-stream-json",
        "claude-tools-variety",
        "claude-noise",
        "codex-turn-basic",
        "codex-interrupt-compact",
        "codex-tools-variety",
    ]

    // MARK: - fixture harness

    private func lines(_ fixture: String) throws -> [String] {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: fixture, withExtension: "jsonl", subdirectory: "Fixtures"),
            "missing \(fixture).jsonl — Fixtures/ must be a .copy resource of YukiEngineKitTests")
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private func parsed(_ fixture: String) throws -> [(raw: String, event: YukiEvent?)] {
        let codex = fixture.hasPrefix("codex")
        return try lines(fixture).map { raw in
            (raw, codex ? CodexJsonlAdapter.parseLine(raw, sessionId: "corpus")
                        : ClaudeCodeJsonlAdapter.parseLine(raw, sessionId: "corpus"))
        }
    }

    private func assertSequence(_ fixture: String, _ expected: [Step],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let events = try parsed(fixture).compactMap(\.event)
        XCTAssertEqual(events.count, expected.count,
                       "\(fixture): got \(events.map { "\($0.state)/\($0.activity.map(\.rawValue) ?? "nil")" })",
                       file: file, line: line)
        for (i, pair) in zip(events, expected).enumerated() {
            XCTAssertEqual(pair.0.state, pair.1.state, "\(fixture) event #\(i)", file: file, line: line)
            XCTAssertEqual(pair.0.activity, pair.1.activity, "\(fixture) event #\(i)", file: file, line: line)
        }
    }

    // MARK: - state sequences (Claude Code)

    func testClaudeTurnBasicSequence() throws {
        // Real session opening: ai-title/mode/queue-operation noise, the human
        // prompt, then thinking/Bash/Read round-trips with attachments between.
        try assertSequence("claude-turn-basic", [
            (.working, .thinking),   // human prompt starts the turn
            (.working, .thinking),   // first thinking block
            (.working, .running),    // Bash
            (.working, .running),    // Bash
            (.working, .thinking),
            (.working, .reading),    // Read
            (.working, .thinking),
            (.working, .running),    // Bash
        ])
    }

    func testClaudeToolErrorSequence() throws {
        // Bash → tool_result is_error (userType "external", the current format) →
        // interrupt marker → fresh human message → thinking.
        try assertSequence("claude-tool-error", [
            (.working, .running),
            (.error, nil),
            (.idle, nil),
            (.working, .thinking),
            (.working, .thinking),
        ])
    }

    func testClaudeInterruptSequence() throws {
        // Read → (success tool_result stays silent) → human message →
        // "[Request interrupted by user]" → next human message.
        try assertSequence("claude-interrupt", [
            (.working, .reading),
            (.working, .thinking),
            (.idle, nil),
            (.working, .thinking),
        ])
    }

    func testClaudeAskUserQuestionSequence() throws {
        // AskUserQuestion must surface as waiting; the answer round-trip stays
        // silent; the image+text user message counts as a fresh human message.
        try assertSequence("claude-ask-user-question", [
            (.working, .thinking),
            (.waiting, nil),
            (.working, .thinking),
            (.working, .thinking),
            (.working, .thinking),
        ])
    }

    func testClaudeHeadlessStreamJSONSequence() throws {
        // `claude -p --output-format stream-json` stdout: system init/api_retry
        // and a text-only assistant line are silent; result+success is done.
        // (Journal transcripts never contain result lines — stream-json only.)
        try assertSequence("claude-headless-stream-json", [
            (.done, nil),
        ])
    }

    func testClaudeToolsVarietySequence() throws {
        // Write/Edit map to writing. Agent (spawn-subagent, successor of the
        // retired Task tool) and the TaskCreate/TaskUpdate task tools map to
        // planning; MCP tools stay outside the activity tables → working/nil.
        try assertSequence("claude-tools-variety", [
            (.working, .writing),    // Write
            (.working, nil),         // mcp__ccd_session__mark_chapter
            (.working, .planning),   // Agent
            (.working, .writing),    // Edit
            (.working, .planning),   // TaskCreate
            (.working, .planning),   // TaskUpdate
        ])
    }

    func testClaudeNoiseProducesNoEvents() throws {
        // mode / pr-link / system (compact_boundary, stop_hook_summary,
        // local_command) / workflow-orchestrator journal lines: all silent.
        try assertSequence("claude-noise", [])
    }

    // MARK: - state sequences (Codex)

    func testCodexTurnBasicSequence() throws {
        // Rollout opening: session_meta/messages/turn_context/user_message noise,
        // task_started, reasoning, one exec_command call + output + token_count.
        // `reasoning` surfaces as working/thinking since the ported-test audit
        // (parity with Claude thinking) — the corpus mirrors that behaviour.
        try assertSequence("codex-turn-basic", [
            (.working, nil),         // task_started
            (.working, .thinking),   // reasoning
            (.working, .running),    // function_call exec_command
        ])
    }

    func testCodexInterruptCompactSequence() throws {
        // task_complete → next turn task_started → Ctrl-C turn_aborted
        // (reason "interrupted" — the only reason in real data) → task_started;
        // then write_stdin and compaction lines (compacted/context_compacted).
        try assertSequence("codex-interrupt-compact", [
            (.done, nil),            // task_complete
            (.working, nil),         // task_started
            (.idle, nil),            // turn_aborted, reason interrupted
            (.working, nil),         // task_started
            (.working, .running),    // function_call write_stdin
        ])
    }

    func testCodexToolsVarietySequence() throws {
        try assertSequence("codex-tools-variety", [
            (.working, .reading),    // tool_search_call
            (.working, .writing),    // custom_tool_call apply_patch
            (.working, .writing),    // patch_apply_end
            (.working, nil),         // mcp_tool_call_end
            (.working, .reading),    // web_search_end
            (.working, .reading),    // web_search_call
            (.working, .writing),    // image_generation_end
            (.working, .writing),    // image_generation_call
            (.working, .reading),    // function_call view_image
            (.working, nil),         // function_call _update_issue (MCP)
            (.working, .planning),   // function_call update_plan
        ])
    }

    // MARK: - completeness

    /// Line types that are pure metadata in real Claude Code journals. "started"
    /// is a workflow-orchestrator journal line (subagents/workflows/*/journal.jsonl
    /// lives inside the watched tree, so the adapter does see it).
    private static let claudeNoiseTypes: Set<String> = [
        "ai-title", "attachment", "last-prompt", "mode", "pr-link",
        "queue-operation", "system", "started",
    ]

    private static let codexNoiseTypes: Set<String> = [
        "session_meta", "turn_context", "compacted",
    ]
    private static let codexNoiseEventMsgs: Set<String> = [
        "agent_message", "context_compacted", "thread_rolled_back",
        "token_count", "user_message",
    ]
    private static let codexNoiseResponseItems: Set<String> = [
        "custom_tool_call_output", "function_call_output", "message",
        "tool_search_output",
    ]

    /// Is this line's silence a DOCUMENTED decision? Structural check only —
    /// mirrors what the adapters deliberately skip. Anything outside these
    /// tables that parses to nil is treated as an unknown format and fails.
    private static func isKnownNoise(_ raw: String, codex: Bool) -> Bool {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let line = obj as? [String: Any] else { return false }
        let type = line["type"] as? String ?? ""

        if codex {
            if codexNoiseTypes.contains(type) { return true }
            let payloadType = ((line["payload"] as? [String: Any])?["type"] as? String) ?? ""
            if type == "event_msg" { return codexNoiseEventMsgs.contains(payloadType) }
            if type == "response_item" { return codexNoiseResponseItems.contains(payloadType) }
            return false
        }

        if claudeNoiseTypes.contains(type) { return true }
        // Only subtype=="success" is an event; workflow journals also write
        // "result" lines with a different shape (no subtype) — those are noise.
        if type == "result" { return (line["subtype"] as? String) != "success" }
        let content = (line["message"] as? [String: Any])?["content"]
        let blocks = ((content as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
        if type == "user" {
            // Success tool_result round-trips stay silent by design: the hook
            // path and the imminent assistant line already cover them.
            let results = blocks.filter { ($0["type"] as? String) == "tool_result" }
            return !results.isEmpty && !results.contains { ($0["is_error"] as? Bool) == true }
        }
        if type == "assistant" {
            // Text-only replies (no thinking/tool_use block) carry no state.
            return !blocks.contains { block in
                let t = block["type"] as? String
                return t == "thinking" || t == "tool_use"
            }
        }
        return false
    }

    private func structuralSummary(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let line = obj as? [String: Any] else { return "unparseable: \(raw.prefix(120))" }
        var bits = ["type", "subtype", "userType"].compactMap { key in
            (line[key] as? String).map { "\(key)=\($0)" }
        }
        if let payloadType = (line["payload"] as? [String: Any])?["type"] as? String {
            bits.append("payload.type=\(payloadType)")
        }
        return bits.joined(separator: " ")
    }

    func testEveryCorpusLineIsEventOrExplicitlyIgnored() throws {
        for fixture in Self.allFixtures {
            let codex = fixture.hasPrefix("codex")
            for (raw, event) in try parsed(fixture) {
                let noise = Self.isKnownNoise(raw, codex: codex)
                if let event {
                    XCTAssertFalse(noise,
                        "\(fixture): line parses to \(event.state) AND sits on the known-noise "
                        + "list — fix one side. \(structuralSummary(raw))")
                } else {
                    XCTAssertTrue(noise,
                        "\(fixture): line parsed to nothing and is not on the known-noise list — "
                        + "new or renamed transcript shape? Teach the adapter or the noise tables. "
                        + "\(structuralSummary(raw))")
                }
            }
        }
    }

    // MARK: - corpus self-checks

    func testFixtureDiscoveryMatchesKnownList() throws {
        let urls = Bundle.module.urls(forResourcesWithExtension: "jsonl", subdirectory: "Fixtures") ?? []
        let found = Set(urls.map { $0.deletingPathExtension().lastPathComponent })
        XCTAssertEqual(found, Set(Self.allFixtures),
                       "Fixtures/ and CorpusTests.allFixtures disagree — every fixture needs "
                       + "a sequence assertion and completeness coverage")
    }

    /// A resample that silently loses a scenario (say, no AskUserQuestion line)
    /// must fail here, not just shrink coverage.
    func testCorpusCoversAllStatesAndActivities() throws {
        var states = Set<SessionState>()
        var activities = Set<ActivityKind>()
        for fixture in Self.allFixtures {
            for (_, event) in try parsed(fixture) {
                guard let event else { continue }
                states.insert(event.state)
                if let activity = event.activity { activities.insert(activity) }
            }
        }
        XCTAssertEqual(states, [.working, .waiting, .idle, .done, .error])
        XCTAssertEqual(activities, [.thinking, .reading, .running, .writing, .planning])
    }

    func testEventsCarrySessionIdAndAgentKind() throws {
        for fixture in Self.allFixtures {
            let kind = fixture.hasPrefix("codex") ? "codex" : "claude-code"
            for (_, event) in try parsed(fixture) {
                guard let event else { continue }
                XCTAssertEqual(event.sessionId, "corpus", fixture)
                XCTAssertEqual(event.agentKind, kind, fixture)
            }
        }
    }
}
