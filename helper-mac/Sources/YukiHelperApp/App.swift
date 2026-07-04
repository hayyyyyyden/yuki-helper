import AppKit
import Darwin
import HelperKit
import YukiEngineKit

/// Process-lifetime single-instance lock (atomic via flock — no check-then-act
/// race). The fd is intentionally held until the process exits; the OS releases
/// the lock on termination.
enum SingleInstance {
    private static var lockFD: Int32 = -1

    static func acquire() -> Bool {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Yuki", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("helper-ui.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return true }        // can't create the lock — don't block startup
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {    // EWOULDBLOCK → another instance holds it
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }
}

/// User preference for Claude Code hook injection. Default ON: the
/// permission-prompt `waiting` ("she looks up at you") exists only as a hook
/// Notification — journals carry no trace of a pending prompt. The menu
/// toggle flips it instantly.
enum HooksPreference {
    static let key = "yuki.hooks.enabled"
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) == nil
            ? true
            : UserDefaults.standard.bool(forKey: key)
    }
    static func set(_ on: Bool) { UserDefaults.standard.set(on, forKey: key) }
}

/// Manual-first update path: a menu action (and a silent launch check that only
/// retitles the menu item — no popups in a lofi product). The DMG is the
/// installer, so "update" = open the download page and drag the new build.
enum UpdateCheck {
    static let downloadPage = URL(string: "https://meetyuki.app")!
    /// Version probe: the site can redirect /latest to the current release-tag
    /// URL (…/tag/vX.Y.Z). Until that redirect exists this resolves to nil and
    /// the menu shows "Couldn't Check" — never a wrong answer.
    static let latestURL = URL(string: "https://meetyuki.app/latest")!

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Latest published version ("1.0.2"), or nil when offline or when the
    /// /latest redirect isn't set up yet. Nil never claims "up to date".
    static func latestVersion() async -> String? {
        var req = URLRequest(url: latestURL)
        req.timeoutInterval = 10
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let final = (resp as? HTTPURLResponse)?.url else { return nil }
        return version(fromTagURL: final)
    }

    /// "…/releases/tag/v1.0.2" → "1.0.2". Nil for anything that isn't a tag
    /// URL (e.g. no releases yet → no redirect → still on …/releases).
    static func version(fromTagURL url: URL) -> String? {
        guard url.pathComponents.dropLast().last == "tag" else { return nil }
        let tag = url.lastPathComponent
        let v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return v.first?.isNumber == true ? v : nil
    }

    /// Numeric segment compare; missing segments count as 0 (1.0.2 > 1.0).
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

/// Yuki Helper menu-bar app: an LSUIElement (accessory) app that runs the native
/// Swift engine in-process and reflects the dominant agent state in the menu bar.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var renderer: SymbolStatusRenderer!
    private var client: HelperClient!
    private var swiftEngine: YukiServer?
    private let publisher = CloudKitPublisher()
    private let statusLine = NSMenuItem(title: "Yuki Helper — starting…", action: nil, keyEquivalent: "")
    private let versionLine = NSMenuItem(title: "Version \(UpdateCheck.currentVersion)", action: nil, keyEquivalent: "")
    private let iCloudLine = NSMenuItem(title: "iCloud: checking…", action: nil, keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "Check for Updates…",
                                        action: #selector(checkForUpdates),
                                        keyEquivalent: "")

    func applicationDidFinishLaunching(_ note: Notification) {
        // One menu bar only (a login-item instance + a hand-launched one would
        // otherwise both show an icon). Atomic — no check-then-act race.
        guard SingleInstance.acquire() else { NSApp.terminate(nil); return }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        renderer = SymbolStatusRenderer(statusItem)
        buildMenu()
        renderer.render(.offline)

        // First launch of the packaged app: register the login item (auto-start).
        // Opt out with YUKI_NO_LAUNCHAGENT=1 (smoke tests); never in dev.
        if Self.isPackaged,
           ProcessInfo.processInfo.environment["YUKI_NO_LAUNCHAGENT"] == nil,
           !LaunchAgent.isInstalled,
           let exe = Bundle.main.executableURL?.path {
            LaunchAgent.install(programPath: exe)
        }

        // Engine: the native Swift engine (YukiServer — Apple frameworks only,
        // zero third-party deps), in-process on 37420. Replaced the bundled Node
        // SEA engine. Hook injection follows the user preference (default ON —
        // rationale in HookInjector.swift; menu toggle below). When opted out
        // we also strip any previously injected hooks so the opt-out is total.
        let hooksOn = HooksPreference.enabled
        if !hooksOn { HookInjector.removeClaudeCodeHooks() }
        let engine = YukiServer(port: 37420, options: .init(inject: hooksOn, watch: true, lan: true))
        swiftEngine = engine
        Task { try? await engine.start() }

        // Off-LAN sync: publish the dominant state to the user's private CloudKit DB
        // so iPhone/iPad can read it without a Mac character client running. Gated on
        // the iCloud entitlement — a no-op in unsigned dev builds.
        publisher.start()

        // Zero-input LAN pairing: rotate the iCloud auto-pair credential and push
        // it into the same private DB, so same-Apple-ID devices use the LAN pipe
        // without ever seeing a code or token.
        publisher.publishLANCredential(token: engine.pairing.rotateAutoPairToken(), port: 37420)

        client = HelperClient { [weak self] status in self?.apply(status) }
        client.start()

        Task { @MainActor in iCloudLine.title = await publisher.accountStatusText() }
        scheduleLaunchUpdateCheck()
    }

    /// Packaged = launched from the .app bundle (Info.plist present), not `swift run`.
    static var isPackaged: Bool { Bundle.main.bundleIdentifier == "com.yuki.helper" }

    func applicationWillTerminate(_ note: Notification) {
        client?.stop()
        if let engine = swiftEngine { Task { await engine.stop() } }
    }

    private func apply(_ status: HelperStatus) {
        renderer.render(status)
        statusLine.title = HelperIcon.tooltip(for: status)
        publisher.publish(status)
    }

    private let startAtLoginItem = NSMenuItem(title: "Start at Login",
                                              action: #selector(toggleStartAtLogin),
                                              keyEquivalent: "")

    private let hooksItem = NSMenuItem(title: "Claude Code Hooks",
                                       action: #selector(toggleHooks),
                                       keyEquivalent: "")

    private func buildMenu() {
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        versionLine.isEnabled = false
        menu.addItem(versionLine)
        iCloudLine.isEnabled = false
        menu.addItem(iCloudLine)
        menu.addItem(.separator())
        startAtLoginItem.state = LaunchAgent.isInstalled ? .on : .off
        menu.addItem(startAtLoginItem)
        hooksItem.state = HooksPreference.enabled ? .on : .off
        menu.addItem(hooksItem)
        menu.addItem(updateItem)
        menu.addItem(withTitle: "Open Helper Log", action: #selector(openLog), keyEquivalent: "")
        menu.addItem(withTitle: "Quit Yuki Helper", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items where item.action != nil { item.target = self }
        menu.delegate = self   // refresh the iCloud line each open
        statusItem.menu = menu
    }

    /// Re-query the account state every time the menu opens — it's the first
    /// thing to check when "the phone shows nothing", so it must never be stale.
    nonisolated func menuWillOpen(_ menu: NSMenu) {
        Task { @MainActor in
            iCloudLine.title = await publisher.accountStatusText()
        }
    }

    /// Manual check: newer → open the download page (the DMG is the installer);
    /// current → say so inline, no popup; can't tell → open the download page
    /// anyway. The user asked — the click must never visibly do nothing.
    @objc private func checkForUpdates() {
        updateItem.title = "Checking…"
        Task { @MainActor in
            let current = UpdateCheck.currentVersion
            if let latest = await UpdateCheck.latestVersion() {
                if UpdateCheck.isNewer(latest, than: current) {
                    updateItem.title = "Update Available: v\(latest)…"
                    NSWorkspace.shared.open(UpdateCheck.downloadPage)
                } else {
                    updateItem.title = "Up to Date (v\(current))"
                }
            } else {
                updateItem.title = "Couldn't Check — Opened Download Page"
                NSWorkspace.shared.open(UpdateCheck.downloadPage)
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if updateItem.title.hasPrefix("Up to Date") || updateItem.title.hasPrefix("Couldn't") {
                updateItem.title = "Check for Updates…"
            }
        }
    }

    /// Silent launch check (packaged builds only): success just retitles the
    /// menu item — a lofi product doesn't pop update dialogs.
    private func scheduleLaunchUpdateCheck() {
        guard Self.isPackaged else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if let latest = await UpdateCheck.latestVersion(),
               UpdateCheck.isNewer(latest, than: UpdateCheck.currentVersion) {
                updateItem.title = "Update Available: v\(latest)…"
            }
        }
    }

    /// Instant either way: enabling injects now; disabling strips Yuki's hooks
    /// now (the injector's merge logic never touches user-authored hooks).
    @objc private func toggleHooks() {
        let next = !HooksPreference.enabled
        HooksPreference.set(next)
        if next { HookInjector.injectClaudeCodeHooks() } else { HookInjector.removeClaudeCodeHooks() }
        hooksItem.state = next ? .on : .off
    }

    /// User-visible control over the auto-start default. Toggles only the plist
    /// (effective at next login) — never bootstraps/boots out the live session,
    /// so flipping it can't spawn a second instance or kill the one in use.
    @objc private func toggleStartAtLogin() {
        if LaunchAgent.isInstalled {
            LaunchAgent.disableAutoStart()
        } else if let exe = Bundle.main.executableURL?.path {
            LaunchAgent.enableAutoStart(programPath: exe)
        }
        startAtLoginItem.state = LaunchAgent.isInstalled ? .on : .off
    }

    @objc private func openLog() {
        let log = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/yuki-helper.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: Data())
        }
        NSWorkspace.shared.open(log)
    }

    /// Quit must mean quit. Unloading the launchd service first guarantees no
    /// resurrection even under an OLDER installed plist's `KeepAlive: true`
    /// (bootout terminates a launchd-managed process — the call never returns
    /// then). The plain terminate covers the hand-launched case.
    @objc private func quit() {
        LaunchAgent.quitRespectingUser()
        NSApp.terminate(nil)
    }
}

/// Headless diagnostic: connect to the engine, print the first status, exit.
/// `YukiHelper --probe` — verifies the WS client ↔ engine path without the GUI.
@MainActor
enum Probe {
    static func run() -> Never {
        let client = HelperClient { status in
            if status.connected {
                let dom = status.dominant.map { String(describing: $0) } ?? "nil"
                let act = status.activity.map { String(describing: $0) } ?? "nil"
                print("PROBE connected agents=\(status.agentCount) dominant=\(dom) activity=\(act)")
                exit(0)
            }
        }
        client.start()
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        print("PROBE timeout — no engine on ws://127.0.0.1:37420")
        exit(1)
    }
}

/// CLI install/uninstall (the menu-bar app owns the login item now). Hooks are
/// injected by the engine when it runs; uninstall strips them directly.
@MainActor
enum Installer {
    static func install() -> Never {
        guard let exe = Bundle.main.executableURL?.path else {
            FileHandle.standardError.write(Data("[yuki] no executable path\n".utf8)); exit(1)
        }
        LaunchAgent.install(programPath: exe)
        print("[yuki] Installed — login item registered (auto-start). Hooks inject when the engine runs.")
        exit(0)
    }

    static func uninstall() -> Never {
        LaunchAgent.uninstall()
        HookInjector.removeClaudeCodeHooks()   // strips Yuki's Claude Code hooks (keeps others)
        print("[yuki] Uninstalled — login item removed; Yuki hooks stripped.")
        exit(0)
    }
}

@main
@MainActor
enum YukiHelperMain {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)   // line-buffer so logs flush when piped (selftest)
        let args = CommandLine.arguments
        if args.contains("--probe")     { Probe.run() }
        if args.contains("--install")   { Installer.install() }
        if args.contains("--uninstall") { Installer.uninstall() }
        if args.contains("--selftest-cloudkit") {
            Task.detached { await CloudKitSelfTest.run() }   // background; calls exit()
            dispatchMain()                                   // keep process alive until it does
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menu-bar only, no Dock icon
        app.run()
    }
}
