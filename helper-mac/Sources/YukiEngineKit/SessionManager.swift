import Foundation
import HelperKit

// Fuses the two async state sources for a session — the hook stream (instant,
// authoritative) and the journal watcher (chokidar-lagged) — dedupes concurrent
// sessions, and evicts stale ones. 1:1 port of
// the legacy Node engine's src/session.ts.
//
// Thread-safe (NSLock): unlike the single-threaded Node original, the Swift
// Helper touches this from several queues (hook ingestion, the FSEvents watcher,
// the reaper timer, and callers of `snapshot()`). Listeners are invoked OUTSIDE
// the lock to avoid re-entrancy/deadlock.
public final class SessionManager {
    public enum EventSource: Equatable { case hook, journal }
    /// `event` is nil when the change came from the reaper (a session expired;
    /// there is no triggering event) — consumers should broadcast the snapshot.
    public typealias ChangeListener = (YukiEvent?, SnapshotPayload) -> Void

    /// 2 minutes — mirrors SESSION_TTL_MS in session.ts.
    public static let sessionTTL: TimeInterval = 2 * 60

    private struct Entry {
        let sessionId: String
        let agentKind: String
        let state: SessionState
        let activity: ActivityKind?
        var updatedAt: Date
        let source: EventSource
    }

    private var sessions: [String: Entry] = [:]
    private var order: [String] = []            // insertion order (Node Map semantics)
    private var listeners: [ChangeListener] = []
    private var reaper: DispatchSourceTimer?
    private let lock = NSLock()

    /// Pass `startReaper: false` in tests and drive `reap(now:)` with a synthetic
    /// clock — the wall-clock timer isn't unit-testable.
    public init(startReaper: Bool = true) {
        guard startReaper else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in self?.reap(now: Date()) }
        timer.resume()
        reaper = timer
    }

    public func onChange(_ fn: @escaping ChangeListener) {
        lock.lock(); listeners.append(fn); lock.unlock()
    }

    public func update(_ event: YukiEvent, source: EventSource = .hook) {
        lock.lock()
        let prev = sessions[event.sessionId]

        // Hold a live hook `waiting` against a lagging journal ECHO: the tool_use
        // line a permission prompt is about is written just before the
        // Notification hook fires, so the watcher delivers it as `working` right
        // after the hook set `waiting`. Echoes are recognizable by time — the
        // journal event carries its line's own timestamp, which predates the
        // waiting mark. A journal `working` NEWER than the mark is not an echo:
        // the turn genuinely moved on (the user typed a reply to an idle
        // notification, or an approval's PreToolUse hook got lost) and must
        // surface, otherwise the session sticks on `waiting` through the whole
        // next turn. Suppressed echoes fire no listener and never extend the
        // entry's TTL (their line time is older by definition).
        if let prev, prev.state == .waiting, prev.source == .hook,
           source == .journal, event.state == .working,
           (ISO8601.date(event.timestamp) ?? Date()) <= prev.updatedAt {
            lock.unlock()
            return
        }

        if sessions[event.sessionId] == nil { order.append(event.sessionId) }
        sessions[event.sessionId] = Entry(
            sessionId: event.sessionId, agentKind: event.agentKind,
            state: event.state, activity: event.activity,
            updatedAt: ISO8601.date(event.timestamp) ?? Date(), source: source)

        let snap = snapshotLocked()
        let fns = listeners
        lock.unlock()
        for fn in fns { fn(event, snap) }
    }

    public func snapshot() -> SnapshotPayload {
        lock.lock(); defer { lock.unlock() }
        return snapshotLocked()
    }

    private func snapshotLocked() -> SnapshotPayload {
        let summaries = order.compactMap { sessions[$0] }.map { s in
            SessionSummary(sessionId: s.sessionId, agentKind: s.agentKind,
                           state: s.state, activity: s.activity,
                           updatedAt: ISO8601.now(s.updatedAt))
        }
        return SnapshotPayload(sessions: summaries, dominant: Priority.dominant(summaries))
    }

    /// Evict sessions idle longer than the TTL, and — when anything was actually
    /// evicted — notify listeners with the post-reap snapshot. Reaping IS a state
    /// change whenever the evicted session was the dominant one (the only working
    /// agent finishing): without the notification every push consumer (menu bar,
    /// LAN clients, the CloudKit record) stays frozen on the last event forever.
    /// A reap that evicts nothing stays silent, so the 30s timer never spams.
    /// Internal so tests can drive it with a synthetic `now`.
    func reap(now: Date) {
        lock.lock()
        let stale = order.filter { id in
            guard let s = sessions[id] else { return true }
            return now.timeIntervalSince(s.updatedAt) > Self.sessionTTL
        }
        for id in stale { sessions[id] = nil }
        order.removeAll { sessions[$0] == nil }

        guard !stale.isEmpty else { lock.unlock(); return }
        let snap = snapshotLocked()
        let fns = listeners
        lock.unlock()
        for fn in fns { fn(nil, snap) }
    }

    public func destroy() {
        reaper?.cancel()
        reaper = nil
    }
}
