import Foundation
import HelperKit

// Collapses concurrent sessions into a single dominant YukiEvent by state
// priority. 1:1 port of the legacy Node engine's src/priority.ts.
public enum Priority {
    /// waiting > error > working > done > idle. Must mirror the Node table.
    static let statePriority: [SessionState: Int] =
        [.waiting: 5, .error: 4, .working: 3, .done: 2, .idle: 1]

    /// Highest-priority session wins. Ties keep the earlier session (the Node
    /// `reduce` only replaces on strictly-greater). Returns a fresh YukiEvent
    /// (new id + timestamp), or nil for an empty list.
    public static func dominant(_ sessions: [SessionSummary]) -> YukiEvent? {
        guard var top = sessions.first else { return nil }
        for s in sessions.dropFirst() where (statePriority[s.state] ?? 0) > (statePriority[top.state] ?? 0) {
            top = s
        }
        return YukiEvent(id: UUID().uuidString, sessionId: top.sessionId,
                         agentKind: top.agentKind, state: top.state,
                         activity: top.activity, timestamp: ISO8601.now())
    }
}
