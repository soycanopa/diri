import XCTest
@testable import DiriPhone

/// `SessionNotifier` with the system centre swapped for a capture list:
/// every transition it would announce lands in `delivered`.
@MainActor
final class SessionNotifierTests: XCTestCase {
    private final class Box {
        var prefs = NotificationPreferences(enabled: true, runFinished: true, waitingInput: true, runFailed: true)
        var delivered: [LocalNotificationPayload] = []
    }

    private func make() -> (SessionNotifier, Box) {
        let box = Box()
        let notifier = SessionNotifier(
            deliver: { box.delivered.append($0) },
            preferences: { box.prefs }
        )
        return (notifier, box)
    }

    private func session(
        _ id: String = "s_1",
        title: String = "Fix the tests",
        status: SessionStatus,
        updatedAt: Double = 10,
        lastSeenAt: Double? = nil,
        error: String? = nil,
        waiting: Bool = false,
        parentID: String? = nil
    ) -> SessionRecord {
        SessionRecord(
            id: id, kind: .claudeCode, foregroundAgent: nil, cwd: "/repo", projectID: "p",
            worktreePath: nil, gitBranch: nil, title: title, status: status,
            needsInput: waiting ? NeedsInputDetail(kind: .permission) : nil,
            parent: nil, parentID: parentID,
            createdAt: 1, updatedAt: updatedAt, lastSeenAt: lastSeenAt, pinned: false,
            archivedAt: nil, host: nil, hibernation: nil, noteId: nil, gateway: nil,
            surface: .chat, origin: .odin,
            error: error
        )
    }

    /// Idle and unseen (`attention == .doneUnseen`): `lastSeenAt` stays behind.
    private func idleUnseen(_ id: String = "s_1", title: String = "Fix the tests", parentID: String? = nil) -> SessionRecord {
        session(id, title: title, status: .idle, updatedAt: 10, lastSeenAt: 1, parentID: parentID)
    }

    // MARK: - Seeding

    func testFirstObservationSeedsWithoutRetroactiveNotices() {
        let (notifier, box) = make()
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: nil)
        XCTAssertTrue(box.delivered.isEmpty)
    }

    // MARK: - Run finished

    func testWorkingToIdleUnseenNotifiesRunFinished() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)

        XCTAssertEqual(box.delivered.map(\.title), ["Run finished"])
        XCTAssertEqual(box.delivered.first?.kind, .finished)
        XCTAssertEqual(box.delivered.first?.sessionID, "s_1")
        XCTAssertTrue(box.delivered.first?.body.contains("Fix the tests") == true)
    }

    func testWorkingToIdleSeenDoesNotNotify() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, updatedAt: 10, lastSeenAt: 10)], selectedSessionID: nil)
        XCTAssertTrue(box.delivered.isEmpty)
    }

    func testRepeatedIdleUpdatesDoNotRenotifyAndANewRunDoes() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.count, 1)

        notifier.observe(sessions: [session(status: .working, updatedAt: 20)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, updatedAt: 30, lastSeenAt: 1)], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.map(\.title), ["Run finished", "Run finished"])
    }

    // MARK: - Waiting on input

    func testNeedsInputFalseToTrueNotifies() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: nil)
        // Still waiting on the next refresh: the transition already fired.
        notifier.observe(sessions: [session(status: .needsInput(.question), waiting: true)], selectedSessionID: nil)

        XCTAssertEqual(box.delivered.map(\.title), ["Waiting on your input"])
        XCTAssertEqual(box.delivered.first?.kind, .waitingInput)
    }

    func testNeedsInputDetailWithoutNeedsInputStatusAlsoCounts() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .idle)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, waiting: true)], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.map(\.title), ["Waiting on your input"])
    }

    // MARK: - Run failed

    func testNewErrorNotifiesRunFailed() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: nil)
        // The same error again is not a new failure.
        notifier.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: nil)

        XCTAssertEqual(box.delivered.map(\.title), ["Run failed"])
        XCTAssertEqual(box.delivered.first?.kind, .failed)
        XCTAssertTrue(box.delivered.first?.body.contains("boom") == true)
    }

    // MARK: - Switches

    func testMasterSwitchOffSuppressesEveryKind() {
        let (notifier, box) = make()
        box.prefs.enabled = false
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: nil)
        notifier.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: nil)
        XCTAssertTrue(box.delivered.isEmpty)
    }

    func testEachSwitchSuppressesOnlyItsKind() {
        // Run finished off: waiting still fires.
        let (finishedOff, finishedBox) = make()
        finishedBox.prefs.runFinished = false
        finishedOff.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        finishedOff.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        XCTAssertTrue(finishedBox.delivered.isEmpty)
        finishedOff.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        finishedOff.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: nil)
        XCTAssertEqual(finishedBox.delivered.map(\.title), ["Waiting on your input"])

        // Waiting off: waiting stays silent, finished still fires.
        let (waitingOff, waitingBox) = make()
        waitingBox.prefs.waitingInput = false
        waitingOff.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        waitingOff.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: nil)
        XCTAssertTrue(waitingBox.delivered.isEmpty)
        waitingOff.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        waitingOff.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        XCTAssertEqual(waitingBox.delivered.map(\.title), ["Run finished"])

        // Run failed off: the error transition stays silent.
        let (failedOff, failedBox) = make()
        failedBox.prefs.runFailed = false
        failedOff.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        failedOff.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: nil)
        XCTAssertTrue(failedBox.delivered.isEmpty)
    }

    // MARK: - Open session

    func testOpenSessionNeverNotifies() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: "s_1")
        notifier.noteTurnFinished(sessionID: "s_1", sessions: [session(status: .working)], selectedSessionID: "s_1")
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: "s_1")
        notifier.observe(sessions: [session(status: .needsInput(.permission), waiting: true)], selectedSessionID: "s_1")
        notifier.observe(sessions: [session(status: .idle, error: "boom")], selectedSessionID: "s_1")
        XCTAssertTrue(box.delivered.isEmpty)
    }

    // MARK: - Delegated sessions

    func testChildNamesItsParentInTheBody() {
        let (notifier, box) = make()
        let parent = session("s_parent", title: "Parent run", status: .working)
        let child = session("s_child", title: "Child run", status: .working, parentID: "s_parent")
        notifier.observe(sessions: [parent, child], selectedSessionID: nil)
        notifier.observe(
            sessions: [parent, idleUnseen("s_child", title: "Child run", parentID: "s_parent")],
            selectedSessionID: nil
        )

        XCTAssertEqual(box.delivered.map(\.title), ["Run finished"])
        XCTAssertTrue(box.delivered.first?.body.contains("Delegated by Parent run") == true)
    }

    func testParentOutsideTheListAddsNoDelegatedLine() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working, parentID: "s_gone")], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen(parentID: "s_gone")], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.count, 1)
        XCTAssertFalse(box.delivered.first?.body.contains("Delegated by") == true)
    }

    // MARK: - turn_finished

    func testTurnFinishedAfterIdleObservationDoesNotDuplicate() {
        let (notifier, box) = make()
        notifier.observe(sessions: [session(status: .working)], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.noteTurnFinished(sessionID: "s_1", sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.noteTurnFinished(sessionID: "s_1", sessions: [idleUnseen()], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.map(\.title), ["Run finished"])
    }

    func testTurnFinishedBeforeIdleObservationDoesNotDuplicate() {
        let (notifier, box) = make()
        let working = session(status: .working)
        notifier.observe(sessions: [working], selectedSessionID: nil)
        notifier.noteTurnFinished(sessionID: "s_1", sessions: [working], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        notifier.observe(sessions: [idleUnseen()], selectedSessionID: nil)
        XCTAssertEqual(box.delivered.map(\.title), ["Run finished"])
    }

    func testTurnFinishedSessionIDParsing() {
        XCTAssertEqual(
            SessionNotifier.sessionID(fromTurnFinishedData: #"{"sessionID":"s_1","turn":3,"spoken":"Done."}"#),
            "s_1"
        )
        XCTAssertNil(SessionNotifier.sessionID(fromTurnFinishedData: #"{"turn":3}"#))
        XCTAssertNil(SessionNotifier.sessionID(fromTurnFinishedData: ""))
    }

    // MARK: - Tapping a notice

    func testTappedNoticeOpensItsSession() {
        let (notifier, _) = make()
        var opened: [String] = []
        notifier.onOpenSession = { opened.append($0) }
        notifier.notificationTapped(userInfo: ["sessionID": "s_9"])
        notifier.notificationTapped(userInfo: ["other": "x"])
        XCTAssertEqual(opened, ["s_9"])
    }
}
