import Foundation
import CloudKit
import HelperKit

/// Publishes the Helper's dominant agent state into the user's PRIVATE CloudKit
/// database so off-LAN devices (iPhone/iPad) can read it via the same private DB.
///
/// This is the writer the locked architecture always intended to live on the
/// Helper side (see doc/comms-latency.md: "Mac (Helper/写端) writes the dominant
/// state to the private DB"). The Swift character client used to double as the
/// writer for round-trip testing; now the Helper owns it, so the client is a pure
/// read-only consumer and does not need to run for off-LAN sync to work.
///
/// Single-user / same-Apple-ID model: the private DB is implicitly scoped to the
/// signed-in iCloud user, so the container id is all that's required — no token,
/// no public DB, no Node bridge. Native `CKContainer`.
///
/// ── Build-safety ──────────────────────────────────────────────────────────────
/// Instantiating `CKContainer(identifier:)` in a binary NOT signed with the iCloud
/// entitlement crashes inside CloudKit. `start()` gates on `isEntitled` (reads this
/// process's own signed entitlements) and only then touches CloudKit. An unsigned
/// dev build (ad-hoc `swift build`) reports disabled and never constructs a
/// container — exactly like the client's `CloudKitAvailability`.
@MainActor
final class CloudKitPublisher {
    /// MUST match the swift-client's `CloudKitConfig` so both ends hit one record.
    nonisolated static let containerID = "iCloud.com.yuki.companion"
    nonisolated static let recordType  = "CompanionState"
    nonisolated static let recordName  = "dominant"

    private var database: CKDatabase?
    private var container: CKContainer?
    private var accountAvailable = false

    /// Signature of the last SUCCESSFULLY written state. We dedup on this AFTER a
    /// write lands — so a failed write is NOT marked done and gets retried, unlike
    /// the old client mirror which set its dedup key before confirming success.
    private var lastWrittenSignature: String?
    /// The record instance from the last successful save — it carries the server
    /// change tag, so steady-state publishes are save-only (no fetch per write).
    /// Cleared on any failure so the next attempt refetches instead of looping on
    /// a stale tag.
    private var lastRecord: CKRecord?
    /// Latest desired payload, coalesced while a write is in flight.
    private var pending: CompanionStatePayload?
    private var draining = false

    /// Menu-facing one-liner for the account state — the friend-debugging
    /// lesson (2026-07): a same-Apple-ID product must SHOW whether iCloud is
    /// usable, or "it doesn't connect" is undebuggable remotely. Safe on any
    /// build: unsigned dev builds never touch CKContainer (same gate as
    /// start()).
    func accountStatusText() async -> String {
        guard Self.isEntitled else { return "iCloud: off (unsigned dev build)" }
        guard let container else { return "iCloud: starting…" }
        switch try? await container.accountStatus() {
        case .available:              return "iCloud: connected"
        case .noAccount:              return "iCloud: not signed in on this Mac"
        case .restricted:             return "iCloud: restricted"
        case .temporarilyUnavailable: return "iCloud: temporarily unavailable"
        case .couldNotDetermine, .none: return "iCloud: status unknown"
        @unknown default:             return "iCloud: status unknown"
        }
    }

    func start() {
        guard Self.isEntitled else {
            log("disabled — unsigned build (no iCloud entitlement); off-LAN sync unavailable")
            return
        }
        let container = CKContainer(identifier: Self.containerID)
        self.container = container
        database = container.privateCloudDatabase
        Task { [weak self] in
            let status = try? await container.accountStatus()
            await MainActor.run {
                self?.accountAvailable = (status == .available)
                if status != .available {
                    self?.log("iCloud account not available (\(String(describing: status))) — will write once signed in")
                }
            }
        }
    }

    /// Called on every Helper status change. Writes the dominant state to the
    /// private DB when (and only when) it actually changed. Coalesces rapid changes
    /// and retries failed writes on the next tick.
    func publish(_ status: HelperStatus) {
        guard database != nil, status.connected else { return }
        // Pure mapping (HelperKit): no agents ⇒ idle; activity cleared off `working`
        // so done/idle/waiting never carry stale "writing". Tested in HelperKitTests.
        let payload = CompanionStatePayload(from: status)
        guard payload.signature != lastWrittenSignature else { return }

        pending = payload
        guard !draining else { return }
        Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        guard let db = database else { return }
        draining = true
        defer { draining = false }

        var attempts = 0
        while let payload = pending {
            do {
                try await write(payload, to: db)
                lastWrittenSignature = payload.signature   // dedup ONLY after success
                // A newer publish() during the await replaces `pending`; only clear
                // it when it still equals what we just wrote, else loop and send it.
                if pending == payload { pending = nil }
                attempts = 0
            } catch {
                attempts += 1
                log("write failed (\(Self.shortError(error))) — retry \(attempts)")
                guard attempts < 5 else {
                    log("giving up after \(attempts) retries; next state change will try again")
                    pending = nil
                    return
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    /// Write the payload onto the cached record when we have one (save-only fast
    /// path), refetching only when we don't. A `serverRecordChanged` conflict is
    /// resolved in place from the error's `serverRecord` — the same pattern as the
    /// client's CloudKitTransport.save — instead of failing into the retry backoff,
    /// which used to cost every second publish a conflict round-trip.
    private func write(_ payload: CompanionStatePayload, to db: CKDatabase) async throws {
        let record: CKRecord
        if let cached = lastRecord {
            record = cached
        } else {
            let id = CKRecord.ID(recordName: Self.recordName)
            record = (try? await db.record(for: id))
                ?? CKRecord(recordType: Self.recordType, recordID: id)
        }
        fill(record, with: payload)
        do {
            lastRecord = try await db.save(record)
        } catch {
            lastRecord = nil   // stale/unknown tag — refetch on the next attempt
            guard let ck = error as? CKError, ck.code == .serverRecordChanged,
                  let server = ck.serverRecord else { throw error }
            fill(server, with: payload)
            lastRecord = try await db.save(server)
        }
        log("published \(payload.state)\(payload.activity.isEmpty ? "" : "/\(payload.activity)")")
    }

    private func fill(_ record: CKRecord, with payload: CompanionStatePayload) {
        record["state"]     = payload.state as CKRecordValue
        record["activity"]  = payload.activity as CKRecordValue
        record["timestamp"] = Date() as CKRecordValue        // latency t0, like the client
        record["sessionId"] = "helper" as CKRecordValue
    }

    // MARK: - Zero-input LAN pairing credential

    /// MUST match the swift-client's `LANCredentialSync` so both ends hit one record.
    nonisolated static let lanCredentialRecordType = "LANCredential"
    nonisolated static let lanCredentialRecordName = "lan-credential"

    /// Publish the rotated auto-pair LAN credential into the private DB, so any
    /// device on the same Apple ID can authenticate the LAN WebSocket with zero
    /// user input. Same trust boundary as CompanionState itself: whoever can read
    /// this record already receives the full state stream.
    ///
    /// If the publish fails, the freshly rotated hash is already live locally, so
    /// remote devices keep their (now stale) token and simply stay on the CloudKit
    /// pipe until the next Helper launch rotates + publishes again — a graceful
    /// degradation, never a lockout of the product.
    func publishLANCredential(token: String, port: Int) {
        guard database != nil else { return }   // unsigned build — LAN stays code-paired only
        Task { [weak self] in
            guard let self, let db = self.database else { return }
            func fill(_ r: CKRecord) {
                r["token"]     = token as CKRecordValue
                r["port"]      = port as CKRecordValue
                r["rotatedAt"] = Date() as CKRecordValue
            }
            let id = CKRecord.ID(recordName: Self.lanCredentialRecordName)
            let record = (try? await db.record(for: id))
                ?? CKRecord(recordType: Self.lanCredentialRecordType, recordID: id)
            fill(record)
            do {
                do {
                    _ = try await db.save(record)
                } catch let ck as CKError where ck.code == .serverRecordChanged {
                    guard let server = ck.serverRecord else { throw ck }
                    fill(server)
                    _ = try await db.save(server)
                }
                self.log("published LAN credential (rotated)")
            } catch {
                self.log("LAN credential publish failed (\(Self.shortError(error))) — remote devices stay on CloudKit until next launch")
            }
        }
    }

    // MARK: - Entitlement gate (same approach as swift-client CloudKitAvailability)

    /// `true` iff this running binary is code-signed with the iCloud-container
    /// entitlement for our container — only then is `CKContainer` safe to create.
    nonisolated static let isEntitled: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let key = "com.apple.developer.icloud-container-identifiers" as CFString
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(task, key, &error)
        error?.release()
        guard let ids = value as? [String] else { return false }
        return ids.contains(containerID)
    }()

    private func log(_ message: String) { print("[ck-pub] \(message)") }

    private static func shortError(_ err: Error) -> String {
        if let ck = err as? CKError {
            switch ck.code {
            case .networkUnavailable, .networkFailure: return "no internet"
            case .notAuthenticated:                    return "not signed into iCloud"
            case .serverRecordChanged:                 return "conflict"
            default:                                   return ck.localizedDescription
            }
        }
        return (err as NSError).localizedDescription
    }
}

private extension CKError {
    /// The server's current copy on a `serverRecordChanged` conflict — carries the
    /// fresh change tag, so saving onto it resolves the conflict without a refetch.
    var serverRecord: CKRecord? {
        userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord
    }
}
