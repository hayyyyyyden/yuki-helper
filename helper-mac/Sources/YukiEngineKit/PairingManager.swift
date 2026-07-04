import Foundation
import CryptoKit

// Device pairing for the Helper. 1:1 port of the legacy Node engine's src/pairing.ts.
// The Mac shows a short-lived 6-digit code; a LAN client redeems it for a
// long-lived device token. The raw token is returned once and never persisted —
// only its sha-256 hash is stored. Every LAN handshake presents the token,
// verified in constant time.

/// A paired device. Persisted to disk (`~/.yuki/devices.json`).
public struct PairedDevice: Codable, Equatable {
    public let id: String
    public var name: String
    public var platform: String
    public let tokenHash: String       // sha-256 hex; the raw token is never stored
    public let createdAt: String
    public var lastSeenAt: String?
}

/// Device record safe to expose to UIs / clients — no secret material.
public struct PublicDevice: Codable, Equatable {
    public let id: String
    public let name: String
    public let platform: String
    public let createdAt: String
    public let lastSeenAt: String?
}

/// A short-lived pairing code shown on the Helper, redeemed once by a client.
public struct PairingCode: Equatable {
    public let code: String
    public let expiresAt: Date
}

public final class PairingManager {
    private let storePath: String
    private let codeTTL: TimeInterval
    private let maxAttempts: Int
    private let now: () -> Date

    private var devices: [PairedDevice] = []
    private var pending: PairingCode?
    // Wrong-attempt counts per client (keyed by source address) — per-client so one
    // LAN attacker only locks themselves out, not everyone.
    private var attemptsByClient: [String: Int] = [:]
    // Shared between the app (menu creates codes) and the server queue (verifies
    // tokens); recursive because redeemCode() calls currentCode().
    private let lock = NSRecursiveLock()

    public init(storePath: String = PairingManager.defaultStorePath,
                codeTTL: TimeInterval = 5 * 60,
                maxAttempts: Int = 5,
                now: @escaping () -> Date = { Date() }) {
        self.storePath = storePath
        self.codeTTL = codeTTL
        self.maxAttempts = maxAttempts
        self.now = now
        load()
    }

    public static var defaultStorePath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".yuki/devices.json").path
    }

    // ── pairing codes ─────────────────────────────────────────────────────────

    /// Generate a fresh 6-digit code, replacing any previous one.
    @discardableResult
    public func createCode() -> PairingCode {
        lock.lock(); defer { lock.unlock() }
        let code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        let c = PairingCode(code: code, expiresAt: now().addingTimeInterval(codeTTL))
        pending = c
        attemptsByClient.removeAll()
        return c
    }

    /// The active code if one exists and hasn't expired, else nil.
    public func currentCode() -> PairingCode? {
        lock.lock(); defer { lock.unlock() }
        if let p = pending, p.expiresAt <= now() { pending = nil }
        return pending
    }

    /// Redeem a pairing code for a new device token. Single-use; a client that
    /// exceeds `maxAttempts` wrong guesses is locked out while the code stays
    /// valid for everyone else. Returns nil if missing/expired/wrong/locked-out.
    @discardableResult
    public func redeemCode(_ code: String,
                           info: (name: String?, platform: String?) = (nil, nil),
                           clientId: String = "local") -> (device: PublicDevice, token: String)? {
        lock.lock(); defer { lock.unlock() }
        guard let pending = currentCode() else { return nil }
        if (attemptsByClient[clientId] ?? 0) >= maxAttempts { return nil } // locked out

        if code != pending.code {
            attemptsByClient[clientId, default: 0] += 1
            return nil
        }

        // Correct code: issue a token and consume the code.
        self.pending = nil
        attemptsByClient.removeAll()

        let token = Self.randomHex(byteCount: 32)
        let trimmedName = (info.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let device = PairedDevice(
            id: UUID().uuidString,
            name: trimmedName.isEmpty ? "Unknown device" : trimmedName,
            platform: info.platform ?? "unknown",
            tokenHash: Self.sha256Hex(token),
            createdAt: ISO8601.now(),
            lastSeenAt: nil)
        devices.append(device)
        persist()
        return (toPublic(device), token)
    }

    // ── iCloud auto-pairing (zero-input LAN) ────────────────────────────────────

    /// Reserved identity for the single auto-provisioned "same iCloud account"
    /// credential. One logical device regardless of how many phones/iPads use it —
    /// the trust anchor is the Apple ID, not the individual handset.
    public static let autoPairDeviceName = "iCloud devices"
    public static let autoPairPlatform = "icloud-auto"

    /// (Re)issue the credential the Helper publishes into the user's private
    /// CloudKit database, so same-Apple-ID devices authenticate on the LAN pipe
    /// with ZERO user input — no 6-digit code, no visible token. Rotates on every
    /// call (the Helper calls it once per launch), so a credential that leaks from
    /// an old backup dies at the next Helper start. Returns the raw token; as with
    /// code-redeemed devices, only its hash is stored here — the raw value lives
    /// solely in the private DB, whose readers already receive the full state
    /// stream (no trust boundary change).
    public func rotateAutoPairToken() -> String {
        lock.lock(); defer { lock.unlock() }
        let token = Self.randomHex(byteCount: 32)
        devices.removeAll { $0.platform == Self.autoPairPlatform }
        devices.append(PairedDevice(
            id: UUID().uuidString,
            name: Self.autoPairDeviceName,
            platform: Self.autoPairPlatform,
            tokenHash: Self.sha256Hex(token),
            createdAt: ISO8601.now(),
            lastSeenAt: nil))
        persist()
        return token
    }

    // ── token verification ────────────────────────────────────────────────────

    /// Verify a device token; on success stamps lastSeen and returns the public
    /// device. Hashes even an empty token and scans every device (no early break)
    /// so timing doesn't leak whether/where a token matched.
    @discardableResult
    public func verifyToken(_ token: String) -> PublicDevice? {
        lock.lock(); defer { lock.unlock() }
        let hash = Self.sha256Hex(token)
        var matchedIndex: Int?
        for (i, d) in devices.enumerated() where Self.constantTimeEquals(d.tokenHash, hash) {
            matchedIndex = i
        }
        guard let idx = matchedIndex else { return nil }
        devices[idx].lastSeenAt = ISO8601.now()
        persist()
        return toPublic(devices[idx])
    }

    // ── management ──────────────────────────────────────────────────────────────

    public func listDevices() -> [PublicDevice] {
        lock.lock(); defer { lock.unlock() }
        return devices.map(toPublic)
    }

    @discardableResult
    public func revokeDevice(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let before = devices.count
        devices.removeAll { $0.id == id }
        let removed = devices.count < before
        if removed { persist() }
        return removed
    }

    public func revokeAll() {
        lock.lock(); defer { lock.unlock() }
        if devices.isEmpty { return }
        devices = []
        persist()
    }

    // ── crypto helpers ──────────────────────────────────────────────────────────

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomHex(byteCount: Int) -> String {
        (0..<byteCount).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Constant-time compare of two equal-length hex digests (length is allowed
    /// to leak, exactly like the Node `hashesEqual`).
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        if ab.count != bb.count { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private func toPublic(_ d: PairedDevice) -> PublicDevice {
        PublicDevice(id: d.id, name: d.name, platform: d.platform,
                     createdAt: d.createdAt, lastSeenAt: d.lastSeenAt)
    }

    // ── persistence ─────────────────────────────────────────────────────────────

    private struct Store: Codable { var devices: [PairedDevice] }

    private func load() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: storePath)),
              let parsed = try? JSONDecoder().decode(Store.self, from: data) else {
            devices = []   // missing or malformed — start empty
            return
        }
        devices = parsed.devices
    }

    private func persist() {
        let url = URL(fileURLWithPath: storePath)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(Store(devices: devices)) else { return }
        // Atomic write (tmp + rename) so a reader never sees a half-written file.
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
