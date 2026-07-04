import Foundation

// ── Engine wire types (the Helper WS protocol; emitted by YukiEngineKit) ─────

public enum SessionState: String, Codable, Sendable {
    case working, waiting, idle, done, error
}

public enum ActivityKind: String, Codable, Sendable {
    case writing, reading, running, planning, thinking
}

public struct YukiEvent: Codable, Sendable {
    public let id: String
    public let sessionId: String
    public let agentKind: String
    public let state: SessionState
    public let activity: ActivityKind?
    public let timestamp: String

    public init(id: String, sessionId: String, agentKind: String,
                state: SessionState, activity: ActivityKind?, timestamp: String) {
        self.id = id
        self.sessionId = sessionId
        self.agentKind = agentKind
        self.state = state
        self.activity = activity
        self.timestamp = timestamp
    }
}

public struct SessionSummary: Codable, Sendable, Equatable {
    public let sessionId: String
    public let agentKind: String
    public let state: SessionState
    public let activity: ActivityKind?
    public let updatedAt: String

    public init(sessionId: String, agentKind: String, state: SessionState,
                activity: ActivityKind?, updatedAt: String) {
        self.sessionId = sessionId
        self.agentKind = agentKind
        self.state = state
        self.activity = activity
        self.updatedAt = updatedAt
    }
}

public struct SnapshotPayload: Codable, Sendable {
    public let sessions: [SessionSummary]
    public let dominant: YukiEvent?

    public init(sessions: [SessionSummary], dominant: YukiEvent?) {
        self.sessions = sessions
        self.dominant = dominant
    }
}

/// One message off the Helper WebSocket: `{ type: 'event' | 'snapshot', payload }`.
public enum WsMessage: Sendable {
    case event(YukiEvent)
    case snapshot(SnapshotPayload)
}

/// Decode a raw WS frame. Returns nil for anything we don't recognize.
public func decodeWsMessage(_ data: Data) -> WsMessage? {
    struct Envelope: Codable { let type: String }
    guard let env = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
    switch env.type {
    case "event":
        struct M: Codable { let payload: YukiEvent }
        return (try? JSONDecoder().decode(M.self, from: data)).map { .event($0.payload) }
    case "snapshot":
        struct M: Codable { let payload: SnapshotPayload }
        return (try? JSONDecoder().decode(M.self, from: data)).map { .snapshot($0.payload) }
    default:
        return nil
    }
}

// ── Derived UI status ────────────────────────────────────────────────────────

/// Everything the menu bar needs to render, derived from the engine stream.
public struct HelperStatus: Equatable, Sendable {
    public var connected: Bool          // is the Helper WS reachable?
    public var agentCount: Int          // active sessions
    public var dominant: SessionState?  // the state the character should show
    public var activity: ActivityKind?  // activity for the dominant working state

    /// Per-session live state. `dominant` is recomputed from this by PRIORITY
    /// (waiting > error > working > done > idle), exactly like the engine's
    /// `priority.ts` — NOT last-event-wins. So a `waiting` agent (one that needs
    /// the user) stays dominant even when ANOTHER agent emits `working` right
    /// after: the whole point of `waiting` is that it must be held until that
    /// agent itself resolves it, never drowned out by a busier sibling.
    private var liveSessions: [String: SessionSummary] = [:]

    public init(connected: Bool = false, agentCount: Int = 0,
                dominant: SessionState? = nil, activity: ActivityKind? = nil) {
        self.connected = connected
        self.agentCount = agentCount
        self.dominant = dominant
        self.activity = activity
    }

    public static let offline = HelperStatus()

    /// Fold a snapshot into a status (connected, since a snapshot just arrived).
    public static func from(_ snap: SnapshotPayload) -> HelperStatus {
        var status = HelperStatus()
        status.apply(.snapshot(snap))
        return status
    }

    /// Fold one WebSocket message into the current status. Both snapshots and
    /// event frames update the per-session map and recompute the PRIORITY
    /// dominant — so the menu bar still reacts immediately to a live event (no
    /// wait for the follow-up snapshot) AND a lower-priority agent can never
    /// override a higher-priority state like `waiting`.
    public mutating func apply(_ message: WsMessage) {
        connected = true
        switch message {
        case .snapshot(let snap):
            liveSessions = Dictionary(uniqueKeysWithValues: snap.sessions.map { ($0.sessionId, $0) })
        case .event(let event):
            liveSessions[event.sessionId] = SessionSummary(
                sessionId: event.sessionId,
                agentKind:  event.agentKind,
                state:      event.state,
                activity:   event.activity,
                updatedAt:  event.timestamp)
        }
        agentCount = liveSessions.count
        recomputeDominant()
    }

    public func applying(_ message: WsMessage) -> HelperStatus {
        var next = self
        next.apply(message)
        return next
    }

    /// Highest-priority session wins (ties resolve arbitrarily — all equal-priority
    /// states render the same anyway). Mirrors `dominant()` in priority.ts.
    private mutating func recomputeDominant() {
        let top = liveSessions.values.max {
            (Self.statePriority[$0.state] ?? 0) < (Self.statePriority[$1.state] ?? 0)
        }
        dominant = top?.state
        activity = Self.normalizedActivity(state: top?.state, activity: top?.activity)
    }

    /// State priority — must mirror YukiEngineKit's Priority.swift.
    private static let statePriority: [SessionState: Int] =
        [.waiting: 5, .error: 4, .working: 3, .done: 2, .idle: 1]

    private static func normalizedActivity(state: SessionState?,
                                           activity: ActivityKind?) -> ActivityKind? {
        state == .working ? activity : nil
    }
}

// ── CloudKit publish payload (pure, testable) ────────────────────────────────
//
// The off-LAN writer (CloudKitPublisher, in the app target) turns the Helper's
// dominant state into a private-DB `CompanionState` record. The *mapping* lives
// here — AppKit/CloudKit-free — so `swift test` can verify it without iCloud:
// state/activity strings, activity-clearing on non-working states, and the
// coalescing signature that stops repeated hold-snapshots from rewriting CloudKit.

/// The `CompanionState` fields written to the private DB. Must match the reader
/// (swift-client `CloudKitConfig` / `CompanionStateField`) and the Helper writer.
public struct CompanionStatePayload: Equatable, Sendable {
    public let state: String      // SessionState rawValue, e.g. "working"
    public let activity: String   // ActivityKind rawValue, or "" when cleared

    public init(state: String, activity: String) {
        self.state = state
        self.activity = activity
    }

    /// Derive the payload from a Helper status.
    /// - No agents / unknown dominant ⇒ `idle` (the character rests).
    /// - Activity is meaningful ONLY for `working`; for waiting/idle/done/error it
    ///   is cleared. So a `working/writing → done` transition publishes `done` with
    ///   an EMPTY activity and never leaves remote state stuck on "writing".
    public init(from status: HelperStatus) {
        let state = status.dominant ?? .idle
        let activity = (state == .working) ? status.activity : nil
        self.state = state.rawValue
        self.activity = activity?.rawValue ?? ""
    }

    /// Coalescing key: two equal signatures are the same semantic state and must
    /// NOT trigger a rewrite (repeated hold snapshots stay quiet).
    public var signature: String { "\(state)|\(activity)" }
}

// ── Renderer seam ────────────────────────────────────────────────────────────
//
// The status item is driven through this protocol so the visual can evolve
// without touching the client/supervisor wiring — exactly the CharacterController
// → CharacterRenderer split the Cocos client uses. v0 ships `SymbolStatusRenderer`
// (one SF Symbol per state). A future `SpriteStatusRenderer` will animate a small
// character (idle = stands, working = runs, waiting = looks up) off the SAME
// HelperStatus, with no other code changes.

@MainActor
public protocol StatusItemRenderer: AnyObject {
    func render(_ status: HelperStatus)
}

/// Pure mapping of status → SF Symbol + tooltip. Kept out of the renderer so it's
/// unit-testable and so the future sprite renderer can reuse the same semantics.
public enum HelperIcon {
    /// SF Symbol name for the current status (v0 menu-bar glyph).
    public static func symbolName(for status: HelperStatus) -> String {
        guard status.connected else { return "powersleep" }     // Helper offline
        switch status.dominant {
        case .waiting: return "eye"                              // looks up at you — the moment
        case .error:   return "exclamationmark.triangle"
        case .done:    return "checkmark.circle"
        case .working: return symbol(for: status.activity)
        case .idle, .none: return "moon.zzz"
        }
    }

    private static func symbol(for activity: ActivityKind?) -> String {
        switch activity {
        case .writing:  return "pencil"
        case .reading:  return "book"
        case .running:  return "terminal"
        case .planning: return "list.bullet"
        case .thinking: return "brain"
        case .none:     return "gearshape"
        }
    }

    /// Human-readable menu-bar tooltip / status line.
    public static func tooltip(for status: HelperStatus) -> String {
        guard status.connected else { return "Yuki Helper — offline" }
        let n = status.agentCount
        let agents = n == 0 ? "no active agents" : "\(n) agent\(n == 1 ? "" : "s") active"
        switch status.dominant {
        case .waiting: return "Waiting for you — \(agents)"
        case .error:   return "Error — \(agents)"
        case .working:
            let act = status.activity.map { " (\($0.rawValue))" } ?? ""
            return "Working\(act) — \(agents)"
        case .done:    return "Done — \(agents)"
        case .idle, .none: return "Idle — \(agents)"
        }
    }
}
