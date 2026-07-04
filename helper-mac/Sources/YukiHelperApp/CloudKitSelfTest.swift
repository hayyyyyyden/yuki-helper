import CloudKit
import Foundation

/// Headless CloudKit private-database probe for the SIGNED Helper app.
///
/// `YukiHelper --selftest-cloudkit` — verifies the Helper binary is entitled for
/// iCloud, the account is available, and the private DB round-trips (save/fetch/
/// delete). Prints `CKSELFTEST PASS/FAIL` and exits. Mirrors the swift-client's
/// probe so the writer side can be verified independently of the reader.
///
/// Intentionally NOT `@MainActor`: it runs on a detached background task so the
/// CloudKit `await`s resume on the cooperative pool, not the main run loop (a
/// headless CLI has no NSApplication driving main-actor continuations).
enum CloudKitSelfTest {

    static func run() async -> Never {
        var failures: [String] = []
        func ok(_ cond: Bool, _ msg: String) {
            print("[ck-selftest] \(cond ? "ok  " : "FAIL") - \(msg)")
            if !cond { failures.append(msg) }
        }

        let container = CloudKitPublisher.containerID
        print("[ck-selftest] container  = \(container)")
        print("[ck-selftest] isEntitled = \(CloudKitPublisher.isEntitled)")
        ok(CloudKitPublisher.isEntitled, "Helper binary signed with iCloud-container entitlement")

        guard CloudKitPublisher.isEntitled else {
            print("CKSELFTEST FAIL - not entitled; refusing to touch CKContainer")
            exit(1)
        }

        let ck = CKContainer(identifier: container)
        let db = ck.privateCloudDatabase

        do {
            let status = try await ck.accountStatus()
            print("[ck-selftest] accountStatus = \(status.rawValue)")
            ok(status == .available, "iCloud account available")

            let uid = try await ck.userRecordID()
            print("[ck-selftest] userRecordID = \(uid.recordName)")
            ok(!uid.recordName.isEmpty, "fetched user record id (authenticated private scope)")

            let recID = CKRecord.ID(recordName: "helper-selftest-probe")
            let rec = CKRecord(recordType: "CompanionSelfTest", recordID: recID)
            rec["stamp"] = Date() as CKRecordValue
            rec["note"] = "helper signed-build verification" as CKRecordValue
            let saved = try await db.save(rec)
            print("[ck-selftest] saved probe record: \(saved.recordID.recordName)")

            let back = try await db.record(for: recID)
            ok(back.recordID.recordName == recID.recordName, "private-DB save+fetch round-trip")

            _ = try? await db.deleteRecord(withID: recID)
            print("[ck-selftest] cleaned up probe record")
        } catch {
            let ns = error as NSError
            print("[ck-selftest] ERROR \(ns.domain) code=\(ns.code): \(ns.localizedDescription)")
            failures.append("cloudkit op threw: \(ns.localizedDescription)")
        }

        if failures.isEmpty {
            print("CKSELFTEST PASS - Helper entitled, account available, private DB read+write OK")
            exit(0)
        } else {
            print("CKSELFTEST FAIL - \(failures.count) check(s): \(failures.joined(separator: "; "))")
            exit(1)
        }
    }
}
