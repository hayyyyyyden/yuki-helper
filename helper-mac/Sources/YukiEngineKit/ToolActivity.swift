import HelperKit

// Tool→activity mapping for Claude Code, shared by the hook adapter and the
// JSONL journal adapter (they must agree). Started as a port of the `*_TOOLS`
// sets in the legacy Node engine's claude-code-hook.ts / claude-code-jsonl.ts;
// the planning set has since been re-based on corpus reality
// (doc/helper-corpus.md): TodoWrite/TodoRead/Task are extinct in real
// transcripts, replaced by the TaskCreate/TaskUpdate/TaskList task tools and
// Agent (subagent spawn — which keeps the planning animation the legacy Task
// tool had, since delegating is orchestration, not generic work). TaskOutput/
// TaskStop manage background jobs, not the plan, and TaskGet has never been
// sampled — all three deliberately unmapped → working/nil.
enum ClaudeToolActivity {
    static let writing: Set<String>  = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
    static let reading: Set<String>  = ["Read", "Glob", "Grep", "WebFetch", "WebSearch"]
    static let running: Set<String>  = ["Bash"]
    static let planning: Set<String> = ["Agent", "TaskCreate", "TaskUpdate", "TaskList"]

    /// Unknown tool → nil (no activity), exactly like `toolActivity()` in the TS.
    static func activity(for toolName: String) -> ActivityKind? {
        if writing.contains(toolName)  { return .writing }
        if reading.contains(toolName)  { return .reading }
        if running.contains(toolName)  { return .running }
        if planning.contains(toolName) { return .planning }
        return nil
    }
}

// Codex tool names differ from Claude's; mirrors `toolActivity()` in
// the legacy Node engine's src/adapters/codex-jsonl.ts. Names are lowercased before
// lookup. Unknown (incl. MCP) tools → nil, but the call site still counts the
// call as "working".
enum CodexToolActivity {
    static func activity(for name: String) -> ActivityKind? {
        switch name.lowercased() {
        case "exec_command", "write_stdin", "kill_command", "shell",
             "local_shell", "bash", "run", "js":
            return .running
        case "apply_patch", "write_file", "create_file", "edit", "str_replace":
            return .writing
        case "read_file", "view_image", "cat", "read", "list_dir", "grep",
             "find", "web_search", "web_fetch", "load_workspace_dependencies":
            return .reading
        case "update_plan", "todo", "plan":
            return .planning
        default:
            return nil
        }
    }
}
