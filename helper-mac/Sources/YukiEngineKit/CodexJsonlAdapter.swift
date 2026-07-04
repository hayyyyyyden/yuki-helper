import Foundation
import HelperKit

// Parses one line of a Codex rollout file
// (~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<uuid>.jsonl) into a YukiEvent.
// Ported from the legacy Node engine's src/adapters/codex-jsonl.ts and then
// recalibrated against real rollouts. Each line is { timestamp, type, payload };
// only type:'event_msg' (turn lifecycle + *_end tool completions) and
// type:'response_item' (reasoning + tool calls as they start) matter. Verified
// noise (real rollouts, 2026-07): token_count fires at message boundaries and
// right before task_complete (no liveness value, and mapping it to working
// would wedge a working in front of every done); user_message needs no mapping
// because task_started precedes it at every turn start.
public enum CodexJsonlAdapter {
    public static func parseLine(_ raw: String, sessionId: String) -> YukiEvent? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let line = obj as? [String: Any] else { return nil }
        guard let payload = line["payload"] as? [String: Any] else { return nil }

        // Rollout lines carry their own `timestamp` — stamp it so replays of
        // stale content are recognizable downstream (see ClaudeCodeJsonlAdapter).
        let lineTimestamp = (line["timestamp"] as? String)
            .flatMap { ISO8601.date($0) != nil ? $0 : nil }
        func event(_ state: SessionState, _ activity: ActivityKind?) -> YukiEvent {
            YukiEvent(id: UUID().uuidString, sessionId: sessionId,
                      agentKind: "codex", state: state, activity: activity,
                      timestamp: lineTimestamp ?? ISO8601.now())
        }

        let type = line["type"] as? String

        if type == "event_msg" {
            let t = payload["type"] as? String ?? ""
            switch t {
            case "task_started":
                return event(.working, nil)
            case "task_complete":
                return event(.done, nil)
            case "turn_aborted":
                // reason:'interrupted' (or none/empty) = user Ctrl-C → idle, to
                // match Claude's interrupt handling: a user-driven stop is a
                // pause, not a finished turn (mapping it to `done` made the
                // character briefly "celebrate" a turn the user just killed).
                // Any other reason (e.g. 'error') surfaces as error.
                let reason = payload["reason"] as? String
                let isError = reason.map { !$0.isEmpty && $0 != "interrupted" } ?? false
                return event(isError ? .error : .idle, nil)
            default:
                if let activity = endEventActivity(t) {
                    return event(.working, activity)
                }
                return nil
            }
        }

        if type == "response_item" {
            switch payload["type"] as? String ?? "" {
            case "local_shell_call":      return event(.working, .running)
            case "web_search_call":       return event(.working, .reading)
            case "tool_search_call":      return event(.working, .reading)
            case "image_generation_call": return event(.working, .writing)
            // The model's completed reasoning block — the Codex analog of a
            // Claude `thinking` block, mapped the same way. Always lands
            // mid-turn (before agent_message/task_complete), so it can't
            // clobber a done.
            case "reasoning":             return event(.working, .thinking)
            case "function_call", "custom_tool_call":
                let name = payload["name"] as? String ?? ""
                // The one call whose entire purpose is to wait for the user —
                // no execution phase exists to confuse it with, so it maps to
                // waiting the instant it is written (PixelHQ-bridge does the
                // same). Local rollouts show codex defines this tool but asks
                // via agent_message instead (0 calls / 39 sessions, 2026-07);
                // if a build starts calling it, detection is instant and
                // false-positive-free. The wait detector then keeps the state
                // alive past the TTL for as long as codex holds the journal.
                if name == "request_user_input" { return event(.waiting, nil) }
                return event(.working, CodexToolActivity.activity(for: name))
            default:
                return nil
            }
        }

        return nil
    }

    /// `*_end` event_msgs re-assert the just-finished tool's activity.
    /// Outer nil = not a tool-end event (caller returns overall nil). Inner nil =
    /// "working" with no specific kind. Mirrors `endEventActivity`'s
    /// `ActivityKind | undefined` (where the value itself can be null).
    private static func endEventActivity(_ type: String) -> ActivityKind?? {
        switch type {
        case "web_search_end":       return .some(.reading)
        case "patch_apply_end":      return .some(.writing)
        case "image_generation_end": return .some(.writing)
        case "mcp_tool_call_end":    return .some(nil)
        default:                     return nil
        }
    }
}
