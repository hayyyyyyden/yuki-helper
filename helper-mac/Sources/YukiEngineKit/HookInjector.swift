import Foundation

// Injects/removes Yuki's Claude Code hooks in ~/.claude/settings.json. Port of
// the legacy Node engine's src/inject.ts. Merges into existing hooks (user hooks are
// preserved), idempotent, cleans up legacy ($SESSION_ID) Yuki groups. Uses
// JSONSerialization ([String: Any]) to mirror the JS object manipulation and
// preserve unknown settings keys verbatim.
//
// ── Why the Helper touches a user file at all (product-owner decision) ──────
// The Helper's principle is read-only sensing. Hooks are the ONE deliberate
// exception, because the state that matters most cannot be sensed any other
// way: an agent waiting on a permission prompt ("she looks up at you") exists
// only as a hook Notification — the transcript's tool_use line lands BEFORE
// the prompt and reads as `working`, and nothing else is ever written while
// the prompt is pending. Trade-off management: ON by default for the product
// moment, one-click OFF in the menu bar (strips our hooks on the spot, user
// hooks untouched). Never add further writes to user tool configuration
// without an owner decision.
public enum HookInjector {
    static let hookURL = "http://localhost:37420/hook"

    public static var defaultSettingsPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json").path
    }

    // Claude Code pipes hook context via stdin; we forward it, hook type as a
    // query param. Privacy stripping happens server-side.
    static func cmd(_ type: String) -> String {
        "curl -sf -X POST '\(hookURL)?type=\(type)' -H 'Content-Type: application/json' --data-binary @- || true"
    }

    // Ordered so output is deterministic.
    static let yukiEvents = ["PreToolUse", "PostToolUse", "Notification", "Stop"]

    static func yukiHooks() -> [String: [[String: Any]]] {
        [
            "PreToolUse":   [["matcher": ".*", "hooks": [["type": "command", "command": cmd("PreToolUse")]]]],
            "PostToolUse":  [["matcher": ".*", "hooks": [["type": "command", "command": cmd("PostToolUse")]]]],
            "Notification": [["hooks": [["type": "command", "command": cmd("Notification")]]]],
            "Stop":         [["hooks": [["type": "command", "command": cmd("Stop")]]]],
        ]
    }

    /// A hook group is Yuki's if any command targets the Helper port — an
    /// unmistakable signature that also catches legacy groups for cleanup.
    static func isYukiHookGroup(_ group: Any) -> Bool {
        guard let g = group as? [String: Any], let hooks = g["hooks"] as? [Any] else { return false }
        return hooks.contains { ($0 as? [String: Any])?["command"] as? String != nil
            && (($0 as? [String: Any])?["command"] as? String)?.contains(":37420/") == true }
    }

    static func readSettings(_ path: String) -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return [:] }
        return dict
    }

    /// Inject Yuki's hooks, merging into any existing hooks. Idempotent; also
    /// replaces stale/legacy Yuki groups.
    public static func injectClaudeCodeHooks(_ settingsPath: String = defaultSettingsPath) {
        var settings = readSettings(settingsPath)
        var hooks = (settings["hooks"] as? [String: Any]) ?? [:]
        let yuki = yukiHooks()

        let hasCurrent = yukiEvents.allSatisfy { ev in
            guard let arr = hooks[ev] as? [Any] else { return false }
            return arr.contains { isYukiHookGroup($0) }
        }
        let hasLegacy = jsonString(hooks).contains("$SESSION_ID")
        if hasCurrent && !hasLegacy { return } // already up to date

        for ev in yukiEvents {
            let existing = (hooks[ev] as? [Any]) ?? []
            let foreign = existing.filter { !isYukiHookGroup($0) } // drop any prior Yuki group
            hooks[ev] = foreign + (yuki[ev] ?? []).map { $0 as Any }
        }
        settings["hooks"] = hooks

        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: settingsPath).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        writeJSON(settings, to: settingsPath)
    }

    /// Remove ONLY Yuki's hooks. No-op if the file is missing/malformed or has no
    /// Yuki hooks.
    public static func removeClaudeCodeHooks(_ settingsPath: String = defaultSettingsPath) {
        guard FileManager.default.fileExists(atPath: settingsPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
              let obj = try? JSONSerialization.jsonObject(with: data),
              var settings = obj as? [String: Any] else { return } // malformed → leave alone
        guard var hooks = settings["hooks"] as? [String: Any] else { return }

        var changed = false
        for event in Array(hooks.keys) {
            guard let arr = hooks[event] as? [Any] else { continue }
            let kept = arr.filter { !isYukiHookGroup($0) }
            if kept.count == arr.count { continue }
            changed = true
            if kept.isEmpty { hooks[event] = nil } else { hooks[event] = kept }
        }
        if !changed { return }

        if hooks.isEmpty { settings["hooks"] = nil } else { settings["hooks"] = hooks }
        writeJSON(settings, to: settingsPath)
    }

    // ── helpers ─────────────────────────────────────────────────────────────────
    private static func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func writeJSON(_ obj: [String: Any], to path: String) {
        guard let data = try? JSONSerialization.data(
            withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
