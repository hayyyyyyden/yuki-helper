import Foundation
import HelperKit

// Maps a Claude Code hook POST into a YukiEvent. 1:1 port of
// the legacy Node engine's src/adapters/claude-code-hook.ts.
public enum ClaudeCodeHookAdapter {
    /// Returns nil for hook types we don't map (the Node switch's `default`).
    public static func fromHook(_ payload: HookPayload) -> YukiEvent? {
        let state: SessionState
        var activity: ActivityKind? = nil

        switch payload.hook {
        case "Notification":
            state = .waiting
        case "PreToolUse":
            // Tools that hand control back to the user → waiting.
            if payload.toolName == "AskUserQuestion" || payload.toolName == "ExitPlanMode" {
                state = .waiting
            } else {
                state = .working
                activity = ClaudeToolActivity.activity(for: payload.toolName ?? "")
            }
        case "PostToolUse":
            state = .working
            activity = ClaudeToolActivity.activity(for: payload.toolName ?? "")
        case "Stop":
            // Only session Stop → done. SubagentStop is intentionally unmapped:
            // a subagent finishing is not the session finishing, and the injector
            // never registers it — mapping it would falsely flash done mid-turn
            // each time a delegated subagent returns.
            state = .done
        default:
            return nil
        }

        return YukiEvent(
            id: UUID().uuidString,
            sessionId: payload.sessionId,
            agentKind: "claude-code",
            state: state,
            activity: activity,
            timestamp: ISO8601.now())
    }
}
