import Foundation

// Privacy masking: reduces a tool invocation to a coarse, non-sensitive context
// string (a basename, a description, a count) — never paths, commands, prompts,
// or file contents. 1:1 port of the legacy Node engine's src/privacy.ts.
public enum Privacy {
    /// Last path component of a unix/windows path. Non-strings and empty results
    /// return nil (mirrors `basename(filePath: unknown)`).
    public static func basename(_ filePath: Any?) -> String? {
        guard let s = filePath as? String else { return nil }
        let parts = s.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
        guard let last = parts.last, !last.isEmpty else { return nil }
        return String(last)
    }

    /// A safe, human-readable context for a tool — deliberately narrow per tool
    /// so nothing sensitive (command text, prompts, file bodies) can leak.
    /// Unknown tools and missing input return nil (safe default).
    public static func safeContext(_ toolName: String, _ input: [String: Any]?) -> String? {
        guard let input = input else { return nil }
        switch toolName {
        case "Read", "Write", "Edit", "MultiEdit":
            return basename(input["file_path"])
        case "Bash":
            return input["description"] as? String
        case "Grep", "Glob":
            return input["pattern"] as? String
        case "Task", "Agent": // Agent is the current name of the subagent-spawn tool
            return input["subagent_type"] as? String
        case "TodoWrite":
            if let todos = input["todos"] as? [Any] { return "\(todos.count) items" }
            return nil
        case "NotebookEdit":
            return basename(input["notebook_path"])
        default:
            return nil
        }
    }
}
