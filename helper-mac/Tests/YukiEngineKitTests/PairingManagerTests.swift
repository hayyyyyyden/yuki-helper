import XCTest
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/pairing.test.ts. Expiry is
// driven by an injectable clock instead of real sleeps (deterministic).
final class PairingManagerTests: XCTestCase {
    private var storePath = ""

    override func setUp() {
        super.setUp()
        storePath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("yuki-pairing-\(UUID().uuidString).json")
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: storePath)
        super.tearDown()
    }

    // ── iCloud auto-pairing ──────────────────────────────────────────────────
    func testRotateAutoPairTokenIssuesVerifiableCredentialAndKillsThePreviousOne() {
        let pm = PairingManager(storePath: storePath)
        let first = pm.rotateAutoPairToken()
        XCTAssertNotNil(pm.verifyToken(first))

        let second = pm.rotateAutoPairToken()
        XCTAssertNil(pm.verifyToken(first), "rotation must invalidate the previous credential")
        XCTAssertNotNil(pm.verifyToken(second))

        // One logical auto-pair device, no matter how many rotations…
        let autos = pm.listDevices().filter { $0.platform == PairingManager.autoPairPlatform }
        XCTAssertEqual(autos.count, 1)
        XCTAssertEqual(autos.first?.name, PairingManager.autoPairDeviceName)
    }

    func testRotateAutoPairTokenLeavesCodePairedDevicesAlone() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let paired = pm.redeemCode(code, info: (name: "iPad", platform: "ios"))
        XCTAssertNotNil(paired)

        _ = pm.rotateAutoPairToken()
        _ = pm.rotateAutoPairToken()
        XCTAssertNotNil(pm.verifyToken(paired!.token), "manual pairings must survive rotation")
        XCTAssertEqual(pm.listDevices().count, 2)
    }

    // ── pairing codes ────────────────────────────────────────────────────────
    func testCreateCodeIs6DigitsWithFutureExpiry() {
        let pm = PairingManager(storePath: storePath)
        let c = pm.createCode()
        XCTAssertEqual(c.code.count, 6)
        XCTAssertTrue(c.code.allSatisfy(\.isNumber))
        XCTAssertGreaterThan(c.expiresAt, Date())
    }

    func testCurrentCodeActiveThenNullAfterExpiry() {
        var clock = Date(timeIntervalSince1970: 1000)
        let pm = PairingManager(storePath: storePath, codeTTL: 300, now: { clock })
        let code = pm.createCode().code
        XCTAssertEqual(pm.currentCode()?.code, code)
        clock = clock.addingTimeInterval(301)
        XCTAssertNil(pm.currentCode())
    }

    func testCreateCodeReplacesPrevious() {
        let pm = PairingManager(storePath: storePath)
        _ = pm.createCode().code
        let b = pm.createCode().code
        XCTAssertEqual(pm.currentCode()?.code, b)
    }

    // ── redeemCode ───────────────────────────────────────────────────────────
    func testValidCodeIssuesTokenAndPublicDevice() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let res = pm.redeemCode(code, info: (name: "Test iPad", platform: "ipados"))
        XCTAssertNotNil(res)
        XCTAssertEqual(res?.token.count, 64)
        XCTAssertTrue(res?.token.allSatisfy { $0.isHexDigit && !$0.isUppercase } ?? false)
        XCTAssertEqual(res?.device.name, "Test iPad")
        XCTAssertEqual(res?.device.platform, "ipados")
    }

    func testWrongCodeReturnsNull() {
        let pm = PairingManager(storePath: storePath)
        pm.createCode()
        XCTAssertNil(pm.redeemCode("000000-wrong"))
    }

    func testExpiredCodeReturnsNull() {
        var clock = Date(timeIntervalSince1970: 1000)
        let pm = PairingManager(storePath: storePath, codeTTL: 300, now: { clock })
        let code = pm.createCode().code
        clock = clock.addingTimeInterval(301)
        XCTAssertNil(pm.redeemCode(code))
    }

    func testCodeIsSingleUse() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        XCTAssertNotNil(pm.redeemCode(code))
        XCTAssertNil(pm.redeemCode(code))
    }

    func testLocksOutClientAfterTooManyWrongAttempts() {
        let pm = PairingManager(storePath: storePath, maxAttempts: 3)
        let code = pm.createCode().code
        XCTAssertNil(pm.redeemCode("111111", clientId: "attacker"))
        XCTAssertNil(pm.redeemCode("222222", clientId: "attacker"))
        XCTAssertNil(pm.redeemCode("333333", clientId: "attacker")) // 3rd wrong → locked
        XCTAssertNil(pm.redeemCode(code, clientId: "attacker"))     // even correct now fails
        XCTAssertEqual(pm.currentCode()?.code, code)                // code still valid…
        XCTAssertNotNil(pm.redeemCode(code, info: (name: "legit", platform: nil), clientId: "legit"))
    }

    func testDefaultsMissingNameToPlaceholder() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let res = pm.redeemCode(code)
        XCTAssertEqual(res?.device.name, "Unknown device")
        XCTAssertEqual(res?.device.platform, "unknown")
    }

    // ── verifyToken ──────────────────────────────────────────────────────────
    func testAcceptsValidTokenAndStampsLastSeen() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let redeemed = pm.redeemCode(code)!
        let verified = pm.verifyToken(redeemed.token)
        XCTAssertEqual(verified?.id, redeemed.device.id)
        XCTAssertNotNil(verified?.lastSeenAt)
    }

    func testRejectsInvalidToken() {
        let pm = PairingManager(storePath: storePath)
        pm.createCode()
        XCTAssertNil(pm.verifyToken("deadbeef"))
        XCTAssertNil(pm.verifyToken(""))
    }

    func testRejectsRevokedDeviceToken() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let redeemed = pm.redeemCode(code)!
        XCTAssertTrue(pm.revokeDevice(redeemed.device.id))
        XCTAssertNil(pm.verifyToken(redeemed.token))
    }

    // ── management ───────────────────────────────────────────────────────────
    func testListDevicesReturnsPublicRecords() {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        pm.redeemCode(code, info: (name: "A", platform: nil))
        XCTAssertEqual(pm.listDevices().count, 1)
    }

    func testRevokeDeviceUnknownIdReturnsFalse() {
        let pm = PairingManager(storePath: storePath)
        XCTAssertFalse(pm.revokeDevice("nope"))
    }

    func testRevokeAllClearsEveryDevice() {
        let pm = PairingManager(storePath: storePath)
        pm.redeemCode(pm.createCode().code)
        pm.redeemCode(pm.createCode().code)
        XCTAssertEqual(pm.listDevices().count, 2)
        pm.revokeAll()
        XCTAssertEqual(pm.listDevices().count, 0)
    }

    // ── persistence ──────────────────────────────────────────────────────────
    func testSurvivesRestartAndNeverWritesRawToken() throws {
        let pm = PairingManager(storePath: storePath)
        let code = pm.createCode().code
        let redeemed = pm.redeemCode(code, info: (name: "persist-test", platform: nil))!

        let onDisk = try String(contentsOfFile: storePath, encoding: .utf8)
        XCTAssertFalse(onDisk.contains(redeemed.token))   // raw token never persisted
        XCTAssertTrue(onDisk.contains("tokenHash"))       // only the hash is stored

        let reloaded = PairingManager(storePath: storePath)
        XCTAssertTrue(reloaded.listDevices().map { $0.id }.contains(redeemed.device.id))
        XCTAssertEqual(reloaded.verifyToken(redeemed.token)?.id, redeemed.device.id)
    }

    func testStartsEmptyOnMalformedStore() throws {
        try "not json{".write(toFile: storePath, atomically: true, encoding: .utf8)
        let pm = PairingManager(storePath: storePath)
        XCTAssertTrue(pm.listDevices().isEmpty)
    }
}
