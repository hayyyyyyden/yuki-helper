import XCTest
@testable import HelperKit

final class HelperKitTests: XCTestCase {
    // ── WS decoding ──────────────────────────────────────────────────────────

    func testDecodeSnapshot() throws {
        let json = """
        {"type":"snapshot","payload":{"sessions":[
          {"sessionId":"a","agentKind":"claude-code","state":"working","activity":"writing","updatedAt":"t"}
        ],"dominant":{"id":"1","sessionId":"a","agentKind":"claude-code","state":"working","activity":"writing","timestamp":"t"}}}
        """
        guard case let .snapshot(snap)? = decodeWsMessage(Data(json.utf8)) else {
            return XCTFail("expected snapshot")
        }
        XCTAssertEqual(snap.sessions.count, 1)
        XCTAssertEqual(snap.dominant?.state, .working)
        XCTAssertEqual(snap.dominant?.activity, .writing)
    }

    func testDecodeSnapshotNullDominant() throws {
        let json = #"{"type":"snapshot","payload":{"sessions":[],"dominant":null}}"#
        guard case let .snapshot(snap)? = decodeWsMessage(Data(json.utf8)) else {
            return XCTFail("expected snapshot")
        }
        XCTAssertEqual(snap.sessions.count, 0)
        XCTAssertNil(snap.dominant)
    }

    func testDecodeEvent() throws {
        let json = #"{"type":"event","payload":{"id":"1","sessionId":"a","agentKind":"codex","state":"waiting","activity":null,"timestamp":"t"}}"#
        guard case let .event(e)? = decodeWsMessage(Data(json.utf8)) else {
            return XCTFail("expected event")
        }
        XCTAssertEqual(e.state, .waiting)
        XCTAssertNil(e.activity)
    }

    func testDecodeGarbageIsNil() {
        XCTAssertNil(decodeWsMessage(Data("not json".utf8)))
        XCTAssertNil(decodeWsMessage(Data(#"{"type":"bogus"}"#.utf8)))
    }

    // ── derived status ───────────────────────────────────────────────────────

    func testStatusFromSnapshot() throws {
        let json = """
        {"type":"snapshot","payload":{"sessions":[
          {"sessionId":"a","agentKind":"claude-code","state":"working","activity":"running","updatedAt":"t"},
          {"sessionId":"b","agentKind":"codex","state":"idle","activity":null,"updatedAt":"t"}
        ],"dominant":{"id":"1","sessionId":"a","agentKind":"claude-code","state":"working","activity":"running","timestamp":"t"}}}
        """
        guard case let .snapshot(snap)? = decodeWsMessage(Data(json.utf8)) else { return XCTFail() }
        let s = HelperStatus.from(snap)
        XCTAssertTrue(s.connected)
        XCTAssertEqual(s.agentCount, 2)
        XCTAssertEqual(s.dominant, .working)
        XCTAssertEqual(s.activity, .running)
    }

    func testStatusAppliesEventFramesWithoutWaitingForSnapshot() throws {
        var status = HelperStatus(connected: true,
                                  agentCount: 1,
                                  dominant: .working,
                                  activity: .writing)

        status.apply(.event(event(state: .done)))

        XCTAssertEqual(status.dominant, .done)
        XCTAssertNil(status.activity)
        XCTAssertEqual(HelperIcon.tooltip(for: status), "Done — 1 agent active")
    }

    func testLocalStatusSemanticMatrix() throws {
        struct Step {
            let state: SessionState
            let activity: ActivityKind?
            let menuPrefix: String
            let companionClip: String
        }

        let steps: [Step] = [
            .init(state: .idle, activity: nil, menuPrefix: "Idle", companionClip: "idle"),
            .init(state: .working, activity: .thinking, menuPrefix: "Working (thinking)", companionClip: "typing_pp"),
            .init(state: .working, activity: .reading, menuPrefix: "Working (reading)", companionClip: "typing_pp"),
            .init(state: .working, activity: .writing, menuPrefix: "Working (writing)", companionClip: "typing_pp"),
            .init(state: .working, activity: .running, menuPrefix: "Working (running)", companionClip: "typing_pp"),
            .init(state: .waiting, activity: nil, menuPrefix: "Waiting for you", companionClip: "needs_you"),
            .init(state: .working, activity: .writing, menuPrefix: "Working (writing)", companionClip: "typing_pp"),
            .init(state: .done, activity: nil, menuPrefix: "Done", companionClip: "idle"),
            .init(state: .idle, activity: nil, menuPrefix: "Idle", companionClip: "idle"),
            .init(state: .working, activity: .planning, menuPrefix: "Working (planning)", companionClip: "typing_pp"),
            .init(state: .error, activity: nil, menuPrefix: "Error", companionClip: "idle"),
        ]

        var status = HelperStatus.offline

        for step in steps {
            status.apply(.event(event(state: step.state, activity: step.activity)))

            XCTAssertTrue(HelperIcon.tooltip(for: status).hasPrefix(step.menuPrefix),
                          "\(step.state.rawValue)/\(step.activity?.rawValue ?? "null")")
            XCTAssertEqual(companionClip(for: status.dominant), step.companionClip,
                           "\(step.state.rawValue)/\(step.activity?.rawValue ?? "null")")
            if step.state != .working {
                XCTAssertNil(status.activity, "non-working states must clear stale activity")
            }
        }
    }

    func testRepeatedHoldEventsAreSemanticallyStable() throws {
        var status = HelperStatus.offline
        let hold = event(state: .working, activity: .writing)

        status.apply(.event(hold))
        let first = status
        status.apply(.event(hold))
        status.apply(.event(hold))

        XCTAssertEqual(status, first)
        XCTAssertEqual(HelperIcon.tooltip(for: status), "Working (writing) — 1 agent active")
        XCTAssertEqual(companionClip(for: status.dominant), "typing_pp")
    }

    // ── Sticky waiting across agents (priority, not last-event-wins) ─────────

    func testWaitingStaysDominantOverLaterWorkingAgents() {
        var status = HelperStatus.offline

        // Agent A signals it needs the user.
        status.apply(.event(event(state: .waiting, sessionId: "A")))
        XCTAssertEqual(status.dominant, .waiting)

        // Agent B starts working right after — must NOT drown out A's waiting.
        status.apply(.event(event(state: .working, activity: .running, sessionId: "B")))
        XCTAssertEqual(status.dominant, .waiting, "a later working agent must not override a waiting one")

        // More working churn from other agents — still waiting.
        status.apply(.event(event(state: .working, activity: .writing, sessionId: "B")))
        status.apply(.event(event(state: .working, activity: .reading, sessionId: "C")))
        XCTAssertEqual(status.dominant, .waiting)
        XCTAssertTrue(HelperIcon.tooltip(for: status).hasPrefix("Waiting for you"))

        // Only when A itself resolves does the dominant fall back to the workers.
        status.apply(.event(event(state: .working, activity: .writing, sessionId: "A")))
        XCTAssertEqual(status.dominant, .working)

        // And a fresh snapshot (post-reap) is honored by the same priority rule.
        status.apply(.snapshot(SnapshotPayload(
            sessions: [SessionSummary(sessionId: "B", agentKind: "codex", state: .working, activity: .reading, updatedAt: "t"),
                       SessionSummary(sessionId: "A", agentKind: "claude-code", state: .waiting, activity: nil, updatedAt: "t")],
            dominant: nil)))
        XCTAssertEqual(status.dominant, .waiting)
    }

    // ── CloudKit publish payload (off-LAN writer mapping) ────────────────────

    func testCompanionPayloadMapsWorkingActivity() {
        var status = HelperStatus.offline
        status.apply(.event(event(state: .working, activity: .writing)))
        let p = CompanionStatePayload(from: status)
        XCTAssertEqual(p.state, "working")
        XCTAssertEqual(p.activity, "writing")
        XCTAssertEqual(p.signature, "working|writing")
    }

    func testCompanionPayloadClearsActivityOnDone() {
        // working/writing → done must publish `done` with NO stale "writing".
        var status = HelperStatus.offline
        status.apply(.event(event(state: .working, activity: .writing)))
        XCTAssertEqual(CompanionStatePayload(from: status).activity, "writing")

        status.apply(.event(event(state: .done)))
        let p = CompanionStatePayload(from: status)
        XCTAssertEqual(p.state, "done")
        XCTAssertEqual(p.activity, "", "done must clear activity before write")
        XCTAssertEqual(p.signature, "done|")
    }

    func testCompanionPayloadWaitingClearsActivity() {
        var status = HelperStatus(connected: true, agentCount: 1, dominant: .working, activity: .running)
        status.apply(.event(event(state: .waiting)))
        let p = CompanionStatePayload(from: status)
        XCTAssertEqual(p.state, "waiting")
        XCTAssertEqual(p.activity, "")
    }

    func testCompanionPayloadNoAgentsIsIdle() {
        let status = HelperStatus(connected: true, agentCount: 0, dominant: nil, activity: nil)
        let p = CompanionStatePayload(from: status)
        XCTAssertEqual(p.state, "idle")
        XCTAssertEqual(p.activity, "")
    }

    func testCompanionPayloadCoalescesDuplicatesAndDistinguishesActivity() {
        let writing1 = CompanionStatePayload(from: .init(connected: true, dominant: .working, activity: .writing))
        let writing2 = CompanionStatePayload(from: .init(connected: true, dominant: .working, activity: .writing))
        let reading  = CompanionStatePayload(from: .init(connected: true, dominant: .working, activity: .reading))
        XCTAssertEqual(writing1, writing2)                       // identical ⇒ coalesced (no rewrite)
        XCTAssertEqual(writing1.signature, writing2.signature)
        XCTAssertNotEqual(writing1.signature, reading.signature) // activity change ⇒ rewrite
    }

    // ── icon mapping ─────────────────────────────────────────────────────────

    func testSymbolNames() {
        XCTAssertEqual(HelperIcon.symbolName(for: .offline), "powersleep")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .waiting)), "eye")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .error)), "exclamationmark.triangle")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .done)), "checkmark.circle")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .idle)), "moon.zzz")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .working, activity: .writing)), "pencil")
        XCTAssertEqual(HelperIcon.symbolName(for: .init(connected: true, dominant: .working, activity: nil)), "gearshape")
    }

    func testTooltips() {
        XCTAssertEqual(HelperIcon.tooltip(for: .offline), "Yuki Helper — offline")
        XCTAssertEqual(HelperIcon.tooltip(for: .init(connected: true, agentCount: 1, dominant: .idle)), "Idle — 1 agent active")
        XCTAssertEqual(HelperIcon.tooltip(for: .init(connected: true, agentCount: 2, dominant: .waiting)), "Waiting for you — 2 agents active")
        XCTAssertEqual(HelperIcon.tooltip(for: .init(connected: true, agentCount: 0, dominant: .idle)), "Idle — no active agents")
    }

    private func event(state: SessionState,
                       activity: ActivityKind? = nil,
                       sessionId: String = "session") -> YukiEvent {
        YukiEvent(id: UUID().uuidString,
                  sessionId: sessionId,
                  agentKind: "agent",
                  state: state,
                  activity: activity,
                  timestamp: "2026-01-01T00:00:00.000Z")
    }

    private func companionClip(for state: SessionState?) -> String {
        switch state {
        case .working:
            return "typing_pp"
        case .waiting:
            return "needs_you"
        case .idle, .done, .error, .none:
            return "idle"
        }
    }
}
