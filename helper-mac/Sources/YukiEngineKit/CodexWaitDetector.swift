import Foundation
import HelperKit

// Surfaces Codex's blocked-on-user state, which the rollout journal cannot
// express: when the CLI stops for an exec approval, the LAST journal
// line is the pending tool call itself — and then the file goes silent while
// codex keeps it open. Nothing more is written until the user acts, so a
// journal-only pipeline shows the session as `working` (the pending call) and
// the TTL reaper evicts it two minutes later: the one moment the agent needs
// the user renders as "working", then as nothing at all.
//
// Codex's `notify` channel does report approvals first-hand, but it is a
// single-value config the desktop Codex app already owns on real machines —
// claiming it breaks the app, wrapping it loses to the app rewriting
// config.toml. So the Helper derives the state purely from what it can observe
// without touching Codex's config:
//
//   last journal line is a pending tool call
//     + the file has been silent past a threshold
//     + codex still holds the rollout open (the CLI keeps an O_WRONLY fd on
//       the live rollout for the whole session; verified against a real
//       blocked CLI, 2026-07)
//   ⇒ the session is waiting on the user.
//
// The detector re-emits `waiting` every tick while that holds, which also
// keeps `updatedAt` fresh so SessionManager's TTL reaper leaves the session
// alone exactly as long as the codex process is really there. Once the fd is
// gone the re-asserts stop and the normal TTL takes the entry out. A turn that
// ends normally (task_complete as the last line) never matches, so the
// done → idle flow is unchanged.
public final class CodexWaitDetector {
    /// Silence before a pending call that explicitly asks for the user
    /// (escalated exec / request_user_input / an approval event) surfaces as
    /// waiting. Short — such a line means a prompt is already on screen, and
    /// the cost of a rare false positive (a pre-approved escalated command
    /// running >5s, which self-corrects the moment it writes output) is far
    /// smaller than the user staring at "Working" while codex waits on them.
    public static let promptThreshold: TimeInterval = 5
    /// Fallback for any other pending tool call left as the last line. Long
    /// tools (MCP calls, non-yielding execs) legitimately freeze the journal
    /// while they run, so this fires only after a silence no healthy tool
    /// round-trip shows — about when the old behavior would have evicted the
    /// session and shown nothing. Also catches approval prompts that carry no
    /// escalation marker (e.g. `approval_policy: untrusted`).
    public static let stuckThreshold: TimeInterval = 120
    /// Silence beyond this means the session predates today's work entirely —
    /// a restart should still recover an hours-old block (66 min observed
    /// live), but journals frozen for days are relics: drop them instead of
    /// classifying/lsof-ing an unbounded backlog on the first pass.
    static let recoveryWindow: TimeInterval = 24 * 3600

    private var tracked: [String: String] = [:]   // journal path → session id
    /// Last-line classification memo keyed by mtime — a blocked (or idle)
    /// journal is re-checked every tick, but its bytes only change when mtime
    /// does.
    private var memo: [String: (mtime: Date, kind: PendingKind?)] = [:]
    /// Paths currently asserted as waiting — for transition logs only.
    private var announced: Set<String> = []
    private let cb: (YukiEvent) -> Void
    private let isFileOpen: (String) -> Bool
    // All state is confined to the watcher queue: note/drop arrive from
    // FSEvents callbacks / the catch-up scan, and JournalWatcher's reconcile
    // timer drives tick(now:) on the same queue.

    init(cb: @escaping (YukiEvent) -> Void,
         isFileOpen: ((String) -> Bool)? = nil) {
        self.cb = cb
        self.isFileOpen = isFileOpen ?? Self.lsofHoldsOpen
    }

    /// Called (on the watcher queue) for every codex journal the watcher sees —
    /// fresh tails AND old files skipped by the recent-file guard, so a Helper
    /// (re)started while a session is already blocked still finds it.
    func note(path: String, sessionId: String) {
        tracked[path] = sessionId
    }

    func drop(path: String) {
        clearAnnounce(path, reason: "journal gone")
        tracked[path] = nil
        memo[path] = nil
    }

    /// One scan pass. Internal + injected clock so tests drive it directly
    /// (mirrors SessionManager.reap(now:)).
    func tick(now: Date) {
        for (path, sessionId) in tracked {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date else {
                drop(path: path)     // journal deleted
                continue
            }
            let silence = now.timeIntervalSince(mtime)
            guard silence >= Self.promptThreshold else {
                clearAnnounce(path, reason: "journal resumed")
                continue
            }
            guard silence <= Self.recoveryWindow else {
                drop(path: path)     // days-old relic, nobody is waiting on it
                continue
            }

            let kind: PendingKind?
            if let m = memo[path], m.mtime == mtime {
                kind = m.kind
            } else {
                kind = Self.pendingKind(lastLineOf: path)
                memo[path] = (mtime, kind)
            }
            guard let kind else {                // turn ended normally — not blocked
                clearAnnounce(path, reason: "turn ended")
                continue
            }
            guard silence >= (kind == .prompt ? Self.promptThreshold : Self.stuckThreshold) else { continue }
            guard isFileOpen(path) else {
                clearAnnounce(path, reason: "codex exited")
                tracked[path] = nil
                memo[path] = nil
                continue
            }
            if announced.insert(path).inserted {
                Self.log("codex \(sessionId.suffix(8)) → waiting (\(kind == .prompt ? "prompt" : "stuck call"), frozen \(Int(silence))s)")
            }
            cb(YukiEvent(id: UUID().uuidString, sessionId: sessionId,
                         agentKind: "codex", state: .waiting, activity: nil,
                         timestamp: ISO8601.now(now)))
        }
    }

    private func clearAnnounce(_ path: String, reason: String) {
        guard announced.remove(path) != nil else { return }
        let sid = tracked[path]?.suffix(8) ?? "?"
        Self.log("codex \(sid) waiting cleared (\(reason))")
    }

    /// Timestamped stdout line — reaches the terminal under `swift run` and
    /// ~/Library/Logs/yuki-helper.log in the packaged app. The one debugging
    /// lesson of 2026-07-03: state transitions nobody can reconstruct later
    /// cost hours; a line here costs nothing.
    static func log(_ message: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        print("[wait \(f.string(from: Date()))] \(message)")
    }

    // ── last-line classification ───────────────────────────────────────────────

    enum PendingKind: Equatable {
        case prompt   // the call itself asks for the user
        case call     // a tool call with no output yet — could just be slow
    }

    /// Classify one journal line. `.prompt` / `.call` = a tool call is still
    /// open; nil = not a pending call (task_complete, agent_message,
    /// token_count, reasoning, …).
    static func pendingKind(line raw: String) -> PendingKind? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let line = obj as? [String: Any],
              let payload = line["payload"] as? [String: Any] else { return nil }
        let ptype = payload["type"] as? String ?? ""

        if line["type"] as? String == "event_msg" {
            // Our CLI writes no approval event_msgs (2026-07 rollouts), but
            // builds that do would mark a prompt unambiguously.
            return ptype.contains("approval") ? .prompt : nil
        }
        guard line["type"] as? String == "response_item" else { return nil }
        switch ptype {
        case "function_call", "custom_tool_call", "local_shell_call":
            let name = payload["name"] as? String ?? ""
            if name == "request_user_input" { return .prompt }
            // exec_command carries the sandbox ask inside its JSON-encoded
            // `arguments`; `require_escalated` under an asking policy is
            // exactly the "Would you like to run…?" prompt.
            let args = payload["arguments"] as? String ?? ""
            if args.contains("require_escalated") { return .prompt }
            return .call
        default:
            return nil
        }
    }

    /// Read the journal's last complete line without loading the whole file
    /// (rollouts grow to many MB; reasoning lines alone can be tens of KB).
    static func pendingKind(lastLineOf path: String) -> PendingKind? {
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? fh.close() }
        guard let end = try? fh.seekToEnd(), end > 0 else { return nil }
        let window = min(Int(end), 256 * 1024)
        try? fh.seek(toOffset: end - UInt64(window))
        guard let data = try? fh.read(upToCount: window) else { return nil }
        // A partial trailing line would mean codex is mid-write — but the
        // mtime silence gate already filtered that out, so the bytes end in a
        // complete line (+ trailing newline).
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        guard let last = lines.last else { return nil }
        return pendingKind(line: String(last))
    }

    // ── liveness ───────────────────────────────────────────────────────────────

    /// True when a CODEX process still holds `path` open. Requiring the
    /// holder's command name keeps Spotlight/backup/editor fds from
    /// impersonating a live session after codex exits — a PERMANENT false
    /// `waiting` is the one failure that must never exist (transient false
    /// positives self-heal; a lying eye trains the user to ignore it).
    /// Spawned at most once per tracked-and-frozen journal per tick, so the
    /// cost is bounded by how many sessions are actually blocked.
    static func lsofHoldsOpen(_ path: String) -> Bool {
        holderCommands(path).contains { $0.lowercased().contains("codex") }
    }

    /// Command names of the processes holding `path` open (empty = nobody).
    /// `lsof -Fc` emits machine-readable records: `p<pid>` then `c<command>`.
    static func holderCommands(_ path: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-Fc", "--", path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return [] }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.hasPrefix("c") }
            .map { String($0.dropFirst()) }
    }
}
