import XCTest
import HelperKit
@testable import YukiEngineKit

// Ported from the legacy Node engine's src/__tests__/priority.test.ts.
final class PriorityTests: XCTestCase {
    private func session(_ sessionId: String, _ state: SessionState) -> SessionSummary {
        SessionSummary(sessionId: sessionId, agentKind: "claude-code",
                       state: state, activity: nil, updatedAt: "t")
    }

    func testEmptySessionsNil() {
        XCTAssertNil(Priority.dominant([]))
    }

    func testReturnsTheOnlySession() {
        let r = Priority.dominant([session("s1", .working)])
        XCTAssertEqual(r?.sessionId, "s1")
        XCTAssertEqual(r?.state, .working)
    }

    func testWaitingBeatsWorking() {
        let r = Priority.dominant([session("s1", .working), session("s2", .waiting)])
        XCTAssertEqual(r?.state, .waiting)
        XCTAssertEqual(r?.sessionId, "s2")
    }

    func testWaitingBeatsError() {
        let r = Priority.dominant([session("s1", .error), session("s2", .waiting)])
        XCTAssertEqual(r?.state, .waiting)
    }

    func testErrorBeatsWorking() {
        let r = Priority.dominant([session("s1", .working), session("s2", .error)])
        XCTAssertEqual(r?.state, .error)
    }

    func testWorkingBeatsDone() {
        let r = Priority.dominant([session("s1", .done), session("s2", .working)])
        XCTAssertEqual(r?.state, .working)
    }

    func testDoneBeatsIdle() {
        let r = Priority.dominant([session("s1", .idle), session("s2", .done)])
        XCTAssertEqual(r?.state, .done)
    }

    func testFullPriorityLadder() {
        let sessions = [
            session("idle", .idle),
            session("done", .done),
            session("working", .working),
            session("error", .error),
            session("waiting", .waiting),
        ]
        XCTAssertEqual(Priority.dominant(sessions)?.state, .waiting)
        XCTAssertEqual(Priority.dominant(sessions.filter { $0.state != .waiting })?.state, .error)
        XCTAssertEqual(Priority.dominant(sessions.filter { ![.waiting, .error].contains($0.state) })?.state, .working)
        XCTAssertEqual(Priority.dominant(sessions.filter { ![.waiting, .error, .working].contains($0.state) })?.state, .done)
    }
}
