import Foundation

// Engine-input + small utilities for the native Swift engine.
// Wire/output types (YukiEvent, SessionSummary, SnapshotPayload, WsMessage,
// SessionState, ActivityKind) are reused from HelperKit so the Swift engine's
// emitted JSON stayed byte-identical to the legacy Node engine's (now removed).

/// Claude Code hook POST body (loopback `/hook`). Mirrors `HookPayload` in
/// the legacy Node engine's src/types.ts. `hook` is a plain String so unknown hook
/// names flow to the adapter's default (→ nil) exactly like the Node switch.
public struct HookPayload {
    public let hook: String
    public let sessionId: String
    public let toolName: String?
    public let toolInput: [String: Any]?   // non-Sendable Any → struct is intentionally not Sendable

    public init(hook: String, sessionId: String,
                toolName: String? = nil, toolInput: [String: Any]? = nil) {
        self.hook = hook
        self.sessionId = sessionId
        self.toolName = toolName
        self.toolInput = toolInput
    }
}

/// ISO-8601 timestamp with millisecond precision, matching JS
/// `new Date().toISOString()` (e.g. "2026-07-01T01:23:45.678Z").
enum ISO8601 {
    private static func formatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return f
    }
    static func now(_ date: Date = Date()) -> String {
        formatter(fractional: true).string(from: date)
    }
    /// Journal lines carry their own timestamps in both precisions — Claude Code
    /// writes milliseconds, Codex has emitted second-precision too — so accept
    /// either (ISO8601DateFormatter treats fractional seconds as all-or-nothing).
    static func date(_ string: String) -> Date? {
        formatter(fractional: true).date(from: string)
            ?? formatter(fractional: false).date(from: string)
    }
}
