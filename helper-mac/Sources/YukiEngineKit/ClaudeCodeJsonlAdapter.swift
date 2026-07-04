import Foundation
import HelperKit

// Parses one line of a Claude Code JSONL transcript
// (~/.claude/projects/<sessionId>.jsonl) into a YukiEvent. Started as a port of
// the legacy Node engine's src/adapters/claude-code-jsonl.ts, then recalibrated
// against real transcripts (userType is always "external" now; denials and
// api_error lines have shapes the Node adapter never saw). Uses JSONSerialization
// (not Codable) to mirror JS's dynamic parsing — `content` is a union
// (array of blocks | string), and unknown shapes must fall through to nil.
public enum ClaudeCodeJsonlAdapter {
    public static func parseLine(_ raw: String, sessionId: String) -> YukiEvent? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let line = obj as? [String: Any] else { return nil }

        // Journal lines carry their own `timestamp`. Stamping it (instead of
        // parse time) is what lets the watcher drop stale lines during replays
        // (session resume copies the whole history into a fresh file) and lets
        // SessionManager tell a lagging pre-prompt echo from fresh activity.
        let lineTimestamp = (line["timestamp"] as? String)
            .flatMap { ISO8601.date($0) != nil ? $0 : nil }
        func event(_ state: SessionState, _ activity: ActivityKind?) -> YukiEvent {
            YukiEvent(id: UUID().uuidString, sessionId: sessionId,
                      agentKind: "claude-code", state: state, activity: activity,
                      timestamp: lineTimestamp ?? ISO8601.now())
        }

        let type = line["type"] as? String
        let content = (line["message"] as? [String: Any])?["content"]

        // user-side lines: an interrupt, a tool_result round-trip, or the human
        // actually typing — the latter is the START of a turn.
        if type == "user" {
            // Interrupt marker (Esc/Stop) — Claude Code fires no hook, only a
            // "[Request interrupted by user…]" transcript line. Treat as idle so a
            // session that was `waiting` on a prompt doesn't stick until TTL.
            if userText(content).hasPrefix("[Request interrupted by user") {
                return event(.idle, nil)
            }
            // tool_result round-trips: legacy lines say `userType == "tool_result"`;
            // current Claude Code marks them `external` with tool_result blocks in
            // the content array (so the legacy check alone had stopped matching).
            // An error surfaces; success stays silent — the hook path and the
            // imminent assistant line already cover it.
            let resultBlocks = ((content as? [Any]) ?? [])
                .compactMap { $0 as? [String: Any] }
                .filter { ($0["type"] as? String) == "tool_result" }
            if (line["userType"] as? String) == "tool_result" || !resultBlocks.isEmpty {
                let errorBlocks = resultBlocks.filter { ($0["is_error"] as? Bool) == true }
                if !errorBlocks.isEmpty {
                    // A permission denial arrives as is_error:true, but the user
                    // clicking "No" is not the agent erring — it is a user-driven
                    // stop, written alongside an interrupt marker. Same treatment
                    // as the marker (idle), so the character doesn't flash error
                    // at the user for saying no.
                    if errorBlocks.allSatisfy({ isUserRejection($0["content"]) }) {
                        return event(.idle, nil)
                    }
                    // The auto-mode classifier declining a tool is also not an
                    // agent error: the agent adjusts and continues on its own
                    // within seconds. Emit nothing so the session stays on its
                    // current (working) state rather than flashing error.
                    if errorBlocks.allSatisfy({ isAutoDenied($0["content"]) }) {
                        return nil
                    }
                    return event(.error, nil)
                }
                return nil
            }
            // A human message hitting the transcript starts a turn — and the first
            // thinking block of a long turn can take tens of seconds to land.
            // Without this signal every consumer sits on the PREVIOUS state (e.g.
            // Done) while the agent is already visibly working.
            return event(.working, .thinking)
        }

        // result line → done
        if type == "result", (line["subtype"] as? String) == "success" {
            return event(.done, nil)
        }

        // API failures (rate limits, 5xx) land as system lines while the agent
        // retries — the only signal during a stall, so surface it. The next
        // assistant line flips the session back to working once a retry lands.
        if type == "system", (line["subtype"] as? String) == "api_error" {
            return event(.error, nil)
        }

        // assistant message → first thinking/tool_use block wins
        if type == "assistant" {
            guard let arr = content as? [Any] else { return nil }
            for element in arr {
                guard let block = element as? [String: Any] else { continue }
                switch block["type"] as? String {
                case "thinking":
                    return event(.working, .thinking)
                case "tool_use":
                    let name = block["name"] as? String
                    // Tools that hand control back to the user → waiting:
                    // AskUserQuestion (a question) and ExitPlanMode (plan approval).
                    if name == "AskUserQuestion" || name == "ExitPlanMode" { return event(.waiting, nil) }
                    return event(.working, ClaudeToolActivity.activity(for: name ?? ""))
                default:
                    continue
                }
            }
        }

        return nil
    }

    /// Claude Code's marker for "the user declined this tool use" — the exact
    /// prefix of the tool_result content it writes on a denial. Anything else
    /// with is_error stays a real error.
    private static let userRejectionPrefix = "The user doesn't want to proceed with this tool use"
    private static let autoDenialMarker = "denied by the Claude Code auto mode classifier"

    private static func isUserRejection(_ content: Any?) -> Bool {
        matchesText(content) { $0.hasPrefix(userRejectionPrefix) }
    }

    /// The auto-mode permission classifier declining a tool. Substring (not
    /// prefix): the phrase is embedded in a longer explanatory message.
    private static func isAutoDenied(_ content: Any?) -> Bool {
        matchesText(content) { $0.contains(autoDenialMarker) }
    }

    /// Run `pred` over a tool_result content (string form or text-block array).
    private static func matchesText(_ content: Any?, _ pred: (String) -> Bool) -> Bool {
        if let s = content as? String { return pred(s) }
        if let arr = content as? [Any] {
            return arr.compactMap { $0 as? [String: Any] }
                .filter { ($0["type"] as? String) == "text" }
                .contains { pred(($0["text"] as? String) ?? "") }
        }
        return false
    }

    /// Concatenate the text blocks of a user message (or its raw string form),
    /// trimmed — mirrors `userText()` in the TS.
    private static func userText(_ content: Any?) -> String {
        if let s = content as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let arr = content as? [Any] {
            let texts = arr.compactMap { $0 as? [String: Any] }
                .filter { ($0["type"] as? String) == "text" }
                .map { ($0["text"] as? String) ?? "" }
            return texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }
}
