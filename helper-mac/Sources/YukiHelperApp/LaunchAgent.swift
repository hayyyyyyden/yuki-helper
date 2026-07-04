import Foundation

/// The login item (LaunchAgent) for the menu-bar app. The agent launches the
/// SWIFT app — which runs the engine in-process — so login → menu bar + engine,
/// all in one. (Originally the engine registered itself; now the menu-bar app owns
/// the login item and the engine never self-registers.)
enum LaunchAgent {
    static let label = "com.yuki.helper"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Register `programPath` (the Swift app's executable) as a login item,
    /// using the atomic bootout→bootstrap pair. Returns true if the agent loaded.
    ///
    /// KeepAlive semantics are deliberate — `SuccessfulExit: false` restarts the
    /// Helper ONLY after an unsuccessful exit (crash/signal). A user choosing
    /// Quit exits cleanly (0) and STAYS quit; the app must never feel impossible
    /// to close. (The original unconditional `KeepAlive: true` resurrected the
    /// Helper right after Quit — an accident inherited from the original
    /// auto-start setup, not a product
    /// decision.)
    @discardableResult
    static func install(programPath: String) -> Bool {
        guard writePlist(programPath: programPath) else { return false }
        let domain = "gui/\(getuid())"
        _ = launchctl(["bootout", "\(domain)/\(label)"])          // ignore if not loaded
        let status = launchctl(["bootstrap", domain, plistURL.path])
        if status != 0 {
            NSLog("[yuki] launchctl bootstrap failed (status \(status)) — auto-start may not work")
            return false
        }
        return true
    }

    static func uninstall() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }

    // ── menu-toggle variants: never touch the RUNNING process ────────────────────
    //
    // `install`/`uninstall` bootstrap/bootout the live service — fine for the CLI,
    // fatal for a menu toggle (bootout would kill the Helper the user is clicking
    // in). These variants only write/remove the plist: the choice takes effect at
    // next login, while the current session keeps running untouched.

    /// Turn on start-at-login without spawning a second instance now.
    static func enableAutoStart(programPath: String) {
        writePlist(programPath: programPath)
    }

    /// Turn off start-at-login without killing the running Helper.
    static func disableAutoStart() {
        try? FileManager.default.removeItem(at: plistURL)
    }

    /// User-initiated quit: unload the service so launchd does not resurrect us
    /// (regardless of the KeepAlive semantics of an OLDER installed plist), then
    /// exit. The plist stays, so start-at-login still applies at next login.
    /// Never returns when the process is launchd-managed (bootout kills us).
    static func quitRespectingUser() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
    }

    @discardableResult
    private static func writePlist(programPath: String) -> Bool {
        let log = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/yuki-helper.log").path
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>\(label)</string>
          <key>ProgramArguments</key><array><string>\(xmlEscaped(programPath))</string></array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
          <key>StandardOutPath</key><string>\(xmlEscaped(log))</string>
          <key>StandardErrorPath</key><string>\(xmlEscaped(log))</string>
        </dict>
        </plist>
        """
        try? FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try plist.write(to: plistURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            NSLog("[yuki] could not write LaunchAgent plist: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLToPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus }
        catch { return -1 }
    }

    private static func xmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private extension URL {
    init(fileURLToPath path: String) { self.init(fileURLWithPath: path) }
}
