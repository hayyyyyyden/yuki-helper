import XCTest
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/inject.test.ts.
final class HookInjectorTests: XCTestCase {
    private var settingsPath = ""

    override func setUp() {
        super.setUp()
        settingsPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("yuki-settings-\(UUID().uuidString).json")
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: settingsPath)
        super.tearDown()
    }

    private func read() -> [String: Any] {
        let data = try! Data(contentsOf: URL(fileURLWithPath: settingsPath))
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    private func write(_ obj: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        try! data.write(to: URL(fileURLWithPath: settingsPath))
    }

    // ── injectClaudeCodeHooks ─────────────────────────────────────────────────
    func testCreatesFourYukiHookEventsInAFreshFile() {
        HookInjector.injectClaudeCodeHooks(settingsPath)
        let hooks = read()["hooks"] as! [String: Any]
        XCTAssertEqual(Set(hooks.keys), ["Notification", "PostToolUse", "PreToolUse", "Stop"])
        let pre = hooks["PreToolUse"] as! [[String: Any]]
        let cmd = (pre[0]["hooks"] as! [[String: Any]])[0]["command"] as! String
        XCTAssertTrue(cmd.contains(":37420/hook"))
    }

    func testIsIdempotentNoRewriteWhenCurrent() {
        HookInjector.injectClaudeCodeHooks(settingsPath)
        let first = try! String(contentsOfFile: settingsPath, encoding: .utf8)
        HookInjector.injectClaudeCodeHooks(settingsPath)
        XCTAssertEqual(try! String(contentsOfFile: settingsPath, encoding: .utf8), first)
    }

    func testMergesPreservingUnrelatedSettingsAndUserHooks() {
        write([
            "model": "opus",
            "hooks": [
                "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "my-own-audit.sh"]]]],
                "UserPromptSubmit": [["hooks": [["type": "command", "command": "mine.sh"]]]],
            ],
        ])
        HookInjector.injectClaudeCodeHooks(settingsPath)
        let s = read()
        XCTAssertEqual(s["model"] as? String, "opus")                       // unrelated kept
        let hooks = s["hooks"] as! [String: Any]
        let ups = hooks["UserPromptSubmit"] as! [[String: Any]]
        XCTAssertEqual((ups[0]["hooks"] as! [[String: Any]])[0]["command"] as? String, "mine.sh")
        let cmds = (hooks["PreToolUse"] as! [[String: Any]]).map {
            ($0["hooks"] as! [[String: Any]])[0]["command"] as! String
        }
        XCTAssertTrue(cmds.contains("my-own-audit.sh"))                     // foreign same-event kept
        XCTAssertTrue(cmds.contains { $0.contains(":37420/hook") })         // Yuki added
    }

    func testReplacesLegacySessionIdYukiGroup() {
        write(["hooks": ["Stop": [["hooks": [["type": "command",
                "command": "curl localhost:37420/hook?id=$SESSION_ID"]]]]]])
        HookInjector.injectClaudeCodeHooks(settingsPath)
        let stop = (read()["hooks"] as! [String: Any])["Stop"]!
        let joined = String(data: try! JSONSerialization.data(withJSONObject: stop), encoding: .utf8)!
        XCTAssertFalse(joined.contains("$SESSION_ID"))
        XCTAssertTrue(joined.contains("--data-binary"))
    }

    // ── removeClaudeCodeHooks ─────────────────────────────────────────────────
    func testRemovesOnlyYukiHooksLeavingOthers() {
        write(["model": "opus",
               "hooks": ["PreToolUse": [["matcher": "Bash",
                    "hooks": [["type": "command", "command": "my-own-audit.sh"]]]]]])
        HookInjector.injectClaudeCodeHooks(settingsPath)
        HookInjector.removeClaudeCodeHooks(settingsPath)
        let s = read()
        XCTAssertEqual(s["model"] as? String, "opus")
        let hooks = s["hooks"] as! [String: Any]
        let pre = hooks["PreToolUse"] as! [[String: Any]]
        XCTAssertEqual(pre.count, 1)
        XCTAssertEqual((pre[0]["hooks"] as! [[String: Any]])[0]["command"] as? String, "my-own-audit.sh")
        XCTAssertNil(hooks["Notification"])
        XCTAssertNil(hooks["Stop"])
    }

    func testRoundTripsInjectThenRemoveBackToNoHooks() {
        HookInjector.injectClaudeCodeHooks(settingsPath)
        HookInjector.removeClaudeCodeHooks(settingsPath)
        XCTAssertNil(read()["hooks"])
    }

    func testRemoveIsNoOpOnMissingFile() {
        HookInjector.removeClaudeCodeHooks(settingsPath)   // must not throw/crash
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsPath))
    }
}
