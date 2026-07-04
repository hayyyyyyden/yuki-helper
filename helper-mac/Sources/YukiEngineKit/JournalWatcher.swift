import Foundation
import CoreServices
import HelperKit

// Tails agent JSONL journals in real time. Port of
// the legacy Node engine's src/watcher.ts (chokidar's initial scan became an
// explicit catch-up scan in start(); replays are bounded by a stale-line
// guard). The byte-offset tail + partial-line buffering + old-file skip +
// scan + stale guard are unit-tested deterministically (drive
// handleAdd/handleChange/scanExisting directly); the FSEvents directory watch
// that calls them is integration glue verified in Mac 对拍.

/// One place to watch: a base dir of `*.jsonl` journals + how to parse a line
/// and derive a session id from a file path.
public struct WatchSource {
    public let name: String
    public let dir: String
    public let parse: (String, String) -> YukiEvent?
    public let sessionId: (String) -> String

    public init(name: String, dir: String,
                parse: @escaping (String, String) -> YukiEvent?,
                sessionId: @escaping (String) -> String) {
        self.name = name
        self.dir = dir
        self.parse = parse
        self.sessionId = sessionId
    }
}

public final class JournalWatcher {
    /// Ignore files whose last write is older than this on first sight.
    public static let recentThreshold: TimeInterval = 10 * 60  // 10 minutes

    /// Drop parsed events whose line timestamp is older than this. Replaying a
    /// file (startup catch-up, or a session resume that copies hours of history
    /// into a fresh file) must not re-fire history: a stale line would install a
    /// phantom state (an old `waiting`/`working`) that lingers a full session
    /// TTL. Same window as the TTL — anything older couldn't outlive a reap
    /// anyway. Lines without a parseable timestamp pass (hand-rolled journals).
    public static let staleLineThreshold: TimeInterval = SessionManager.sessionTTL

    /// Reconcile cadence: how stale a dropped FSEvents delivery can go before
    /// the stat-based sweep heals it. Also drives the wait detector, so with
    /// the detector's 5s prompt threshold a blocked approval surfaces within
    /// 5–10s and a resolved one clears within one interval. Codex has no push
    /// channel (its `notify` is single-value and owned by the desktop app;
    /// hooks.json has no approval events), so unlike Claude's instant hook
    /// push this is inference-from-silence — the threshold IS the floor.
    public static let reconcileInterval: TimeInterval = 5

    private var positions: [String: Int] = [:]        // byte offset per file
    private var remainders: [String: String] = [:]    // incomplete trailing line per file
    private var sourceOf: [String: WatchSource] = [:] // owning source per tracked file
    private let cb: (YukiEvent) -> Void
    private let sources: [WatchSource]
    /// Surfaces Codex blocked-on-approval sessions the journal alone can't
    /// express. Fed by handleAdd/forget; driven by the reconcile timer.
    let waitDetector: CodexWaitDetector

    private var streams: [FSEventStreamRef] = []
    private var boxes: [SourceBox] = []
    private var reconcileTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.yuki.journal-watcher")

    public init(cb: @escaping (YukiEvent) -> Void,
                sources: [WatchSource] = JournalWatcher.defaultSources(),
                isCodexFileOpen: ((String) -> Bool)? = nil) {
        self.cb = cb
        // FSEvents silently delivers NOTHING for a registration whose path
        // crosses a symlink (chokidar realpath'ed for the same reason) — and
        // the events it does deliver carry canonical paths. Resolve up front so
        // the stream fires and `positions` keys stay consistent between the
        // stream and the catch-up scan. The real ~/.claude + ~/.codex dirs are
        // already canonical; NSTemporaryDirectory (tests) is /var → /private/var.
        self.sources = sources.map {
            WatchSource(name: $0.name,
                        dir: URL(fileURLWithPath: $0.dir).resolvingSymlinksInPath().path,
                        parse: $0.parse, sessionId: $0.sessionId)
        }
        self.waitDetector = CodexWaitDetector(cb: cb, isFileOpen: isCodexFileOpen)
    }

    // ── live directory watch (FSEvents; 对拍-verified) ─────────────────────────
    public func start() {
        startStreams()
        // Catch-up scan for journals that exist BEFORE the watch begins. FSEvents
        // (SinceNow) never reports pre-existing files, so without this a Helper
        // started mid-session is blind until the agent's next write. chokidar's
        // initial scan did this in the Node engine; the port had lost it. Runs on
        // the watcher queue AFTER the streams are live so it serializes with
        // FSEvents callbacks and no write can fall between scan and watch;
        // already-tracked paths are skipped (the stream may have won the race).
        queue.async { [weak self] in self?.scanExisting() }
        // FSEvents is best-effort: under pressure (a busy callback queue, too
        // many changes inside one latency window) the daemon coalesces file
        // events into a bare directory notification — and a dropped append is
        // then invisible until the file's NEXT write, which for an agent
        // sitting at its prompt can be minutes away (observed live: two
        // turn_aborted appends lost → sessions stuck on `waiting`, 2026-07-03).
        // The sweep stats every tracked file and tails growth, so ANY missed
        // delivery heals within one interval. It also drives the wait detector
        // (one timer, same queue, bounded work).
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.reconcileInterval, repeating: Self.reconcileInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.reconcile()
            self.waitDetector.tick(now: Date())
        }
        timer.resume()
        reconcileTimer = timer
    }

    private func startStreams() {
        for source in sources where FileManager.default.fileExists(atPath: source.dir) {
            let box = SourceBox(watcher: self, source: source)
            boxes.append(box)
            var ctx = FSEventStreamContext(version: 0,
                                           info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
            // UseCFTypes: eventPaths is delivered as a CFArray<CFString> (bridged
            // to [String] below). WITHOUT this flag it's a C char** and the bridge
            // dereferences garbage → EXC_BAD_ACCESS.
            let flags = UInt32(kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes)
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, info, count, paths, _, _ in
                    guard let info = info,
                          let list = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
                    let box = Unmanaged<SourceBox>.fromOpaque(info).takeUnretainedValue()
                    for p in list.prefix(count) { box.watcher?.handleFsEvent(p, box.source) }
                },
                &ctx, [source.dir] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags
            ) else { continue }
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
            streams.append(stream)
        }
    }

    public func stop() {
        reconcileTimer?.cancel()
        reconcileTimer = nil
        for s in streams { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
        streams = []
        boxes = []
    }

    func handleFsEvent(_ path: String, _ source: WatchSource) {
        guard path.hasSuffix(".jsonl") else {
            // A non-.jsonl path here is usually a DIRECTORY: FSEvents sends one
            // (kFSEventStreamEventFlagMustScanSubDirs) instead of per-file
            // events when it had to coalesce/drop. Rescan that subtree NOW —
            // otherwise everything in the dropped batch stays invisible until
            // the next write or the reconcile sweep.
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                rescan(dir: path, source)
            }
            return
        }
        if FileManager.default.fileExists(atPath: path) {
            if positions[path] == nil { handleAdd(path, source) } else { handleChange(path, source) }
        } else {
            forget(path)
        }
    }

    /// Walk one directory subtree: pick up untracked journals, tail grown ones.
    private func rescan(dir: String, _ source: WatchSource) {
        guard let walker = FileManager.default.enumerator(atPath: dir) else { return }
        for case let rel as String in walker where rel.hasSuffix(".jsonl") {
            let path = (dir as NSString).appendingPathComponent(rel)
            if positions[path] == nil { handleAdd(path, source) }
            else { tail(path, source, guardStale: false) }
        }
    }

    /// The stat-based self-heal pass (see start()). Tracked file grew → tail
    /// it; tracked file vanished → forget it. Runs on the watcher queue.
    func reconcile() {
        for (path, pos) in positions {
            guard let source = sourceOf[path] else { continue }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.intValue else {
                forget(path)
                continue
            }
            if size != pos {
                // Reaching here means FSEvents did NOT deliver this change —
                // the exact failure that wedged `waiting` on 2026-07-03. Worth
                // a trace every time.
                CodexWaitDetector.log("reconcile recovered \((path as NSString).lastPathComponent) (\(pos)→\(size) bytes)")
                tail(path, source, guardStale: false)
            }
        }
    }

    // ── tail logic (unit-tested) ───────────────────────────────────────────────

    /// Walk each source dir (they nest: codex uses YYYY/MM/DD, claude-code one
    /// project level) and hand every untracked `*.jsonl` to handleAdd — the
    /// old-file guard there keeps history quiet, the stale-line filter in
    /// `tail` bounds what a recent file may replay.
    func scanExisting() {
        for source in sources {
            guard let walker = FileManager.default.enumerator(atPath: source.dir) else { continue }
            for case let rel as String in walker where rel.hasSuffix(".jsonl") {
                let path = (source.dir as NSString).appendingPathComponent(rel)
                if positions[path] == nil { handleAdd(path, source) }
            }
        }
    }

    /// First sight of a file: skip old files (but note EOF so future writes are
    /// caught), tail recent ones from the start.
    func handleAdd(_ path: String, _ source: WatchSource) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return }
        sourceOf[path] = source
        // Every codex journal registers with the wait detector — including old
        // files skipped below, so a Helper (re)started while a session is
        // already blocked on an approval still surfaces it. The detector
        // self-prunes anything whose fd is no longer held.
        if source.name == "codex" {
            waitDetector.note(path: path, sessionId: source.sessionId(path))
        }
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        if Date().timeIntervalSince(mtime) > Self.recentThreshold {
            positions[path] = size   // skip old content, track position for future changes
            return
        }
        positions[path] = 0
        tail(path, source)
    }

    func handleChange(_ path: String, _ source: WatchSource) {
        // No stale guard on appends to a file we already track: new bytes past
        // our recorded offset are new events by construction, however late the
        // delivery reached us (a recovered FSEvents drop must not have its
        // lines re-dropped for being "old").
        tail(path, source, guardStale: false)
    }

    func forget(_ path: String) {
        positions[path] = nil
        remainders[path] = nil
        sourceOf[path] = nil
        waitDetector.drop(path: path)
    }

    /// `guardStale` applies the stale-line filter — wanted ONLY on a first
    /// catch-up read (handleAdd from 0: a resumed session copies hours of
    /// history into a fresh-mtime file, and replaying that must stay quiet).
    /// Appends to an already-tracked offset are genuinely new events.
    private func tail(_ path: String, _ source: WatchSource, guardStale: Bool = true) {
        var pos = positions[path] ?? 0
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return }
        // Truncation/rotation: the file shrank below our offset. Reset to the
        // start and drop the carried partial line — otherwise `size <= pos`
        // would make us stop reading this path forever (a silent wedge).
        if size < pos {
            pos = 0
            remainders[path] = nil
            positions[path] = 0
        }
        if size <= pos { return }

        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(pos))
        let data = (try? fh.read(upToCount: size - pos)) ?? Data()
        positions[path] = size

        // Prepend the carried partial line, then hold back the new trailing
        // fragment (after the final newline) — it may still be being written.
        // Lenient UTF-8 decode (like Node's buf.toString) so a split multibyte
        // char degrades rather than dropping the whole read.
        let text = (remainders[path] ?? "") + String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\n")
        remainders[path] = lines.popLast() ?? ""

        let sid = source.sessionId(path)
        let staleCutoff = Date().addingTimeInterval(-Self.staleLineThreshold)
        for line in lines where !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let event = source.parse(line, sid) else { continue }
            // Stale-line guard (first read only, see `guardStale`): replays of
            // catch-up scans / resumed-session history must not re-fire old
            // states.
            if guardStale, let lineDate = ISO8601.date(event.timestamp), lineDate < staleCutoff { continue }
            cb(event)
        }
    }

    // ── sources ─────────────────────────────────────────────────────────────────

    private static let codexIdRegex = try! NSRegularExpression(
        pattern: "([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$",
        options: [.caseInsensitive])

    /// Codex journals are `rollout-<ISO-ts>-<uuid>.jsonl`; the clean id is the
    /// trailing uuid, else the bare basename.
    public static func codexSessionId(_ filePath: String) -> String {
        let name = stripJsonl((filePath as NSString).lastPathComponent)
        let range = NSRange(name.startIndex..., in: name)
        if let m = codexIdRegex.firstMatch(in: name, range: range),
           let r = Range(m.range(at: 1), in: name) {
            return String(name[r])
        }
        return name
    }

    private static func stripJsonl(_ base: String) -> String {
        base.hasSuffix(".jsonl") ? String(base.dropLast(".jsonl".count)) : base
    }

    public static func defaultSources() -> [WatchSource] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            WatchSource(name: "claude-code",
                        dir: home.appendingPathComponent(".claude/projects").path,
                        parse: ClaudeCodeJsonlAdapter.parseLine,
                        sessionId: { stripJsonl(($0 as NSString).lastPathComponent) }),
            WatchSource(name: "codex",
                        dir: home.appendingPathComponent(".codex/sessions").path,
                        parse: CodexJsonlAdapter.parseLine,
                        sessionId: codexSessionId),
        ]
    }
}

/// Boxes (watcher, source) for the FSEvents C callback's `info` pointer. Kept
/// alive by JournalWatcher.boxes; weak watcher avoids a retain cycle.
final class SourceBox {
    weak var watcher: JournalWatcher?
    let source: WatchSource
    init(watcher: JournalWatcher, source: WatchSource) {
        self.watcher = watcher
        self.source = source
    }
}
