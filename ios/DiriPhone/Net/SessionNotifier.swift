import Foundation
import UserNotifications

/// One local notification to show, as plain data so tests can capture what
/// would be handed to `UNUserNotificationCenter` without touching it.
struct LocalNotificationPayload: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case finished
        case waitingInput
        case failed

        var title: String {
            switch self {
            case .finished: "Run finished"
            case .waitingInput: "Waiting on your input"
            case .failed: "Run failed"
            }
        }
    }

    var sessionID: String
    var kind: Kind
    var title: String
    var body: String
}

/// The notification switches, read from `NotificationSetting` by default and
/// injected in tests.
struct NotificationPreferences: Equatable, Sendable {
    var enabled: Bool
    var runFinished: Bool
    var waitingInput: Bool
    var runFailed: Bool

    static var current: NotificationPreferences {
        NotificationPreferences(
            enabled: NotificationSetting.enabled,
            runFinished: NotificationSetting.runFinished,
            waitingInput: NotificationSetting.waitingInput,
            runFailed: NotificationSetting.runFailed
        )
    }

    func allows(_ kind: LocalNotificationPayload.Kind) -> Bool {
        guard enabled else { return false }
        switch kind {
        case .finished: return runFinished
        case .waitingInput: return waitingInput
        case .failed: return runFailed
        }
    }
}

/// Turns session state changes into local notifications while the app is
/// alive: a run finishing unseen, a run asking for input, a run failing.
/// There is no APNs yet, so nothing here can fire while the app is suspended
/// or terminated — the Settings subtitle says so plainly.
@MainActor
final class SessionNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// What `willPresent` allows, and `didReceive` extraction, in one place.
    static let presentationOptions: UNNotificationPresentationOptions = [.banner, .sound, .list]

    /// Called with the session a tapped notification belongs to.
    var onOpenSession: ((String) -> Void)?

    /// Enqueues one notification. Injectable so tests never touch the centre.
    var deliver: (LocalNotificationPayload) -> Void

    /// Reads the switches at each decision, never cached across observes.
    var preferences: () -> NotificationPreferences

    init(
        deliver: ((LocalNotificationPayload) -> Void)? = nil,
        preferences: @escaping () -> NotificationPreferences = { .current }
    ) {
        self.deliver = deliver ?? Self.systemDeliver
        self.preferences = preferences
        super.init()
    }

    /// Becomes the centre's delegate. Never asks for authorization: that
    /// stays with the Settings toggle that already calls
    /// `NotificationSetting.requestAuthorization()`.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    private static func systemDeliver(_ payload: LocalNotificationPayload) {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default
        content.userInfo = ["sessionID": payload.sessionID]
        let request = UNNotificationRequest(
            identifier: "session-\(payload.sessionID)-\(payload.kind.rawValue)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Centre delegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        Self.presentationOptions
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        notificationTapped(userInfo: response.notification.request.content.userInfo)
    }

    /// Routes a tapped notification to `onOpenSession`. Split out so tests
    /// can drive it with a plain user-info dictionary.
    func notificationTapped(userInfo: [AnyHashable: Any]) {
        guard let sessionID = Self.sessionID(from: userInfo) else { return }
        onOpenSession?(sessionID)
    }

    static func sessionID(from userInfo: [AnyHashable: Any]) -> String? {
        userInfo["sessionID"] as? String
    }

    /// The session a `turn_finished` event names, if its payload carries one.
    static func sessionID(fromTurnFinishedData data: String) -> String? {
        struct Payload: Decodable { var sessionID: String? }
        return (try? JSONDecoder().decode(Payload.self, from: Data(data.utf8)))?.sessionID
    }

    // MARK: - State

    private struct Snapshot: Equatable {
        var status: SessionStatus
        var needsInput: Bool
        var error: String?
        var title: String
    }

    /// Last state seen per session. A session enters this on its first
    /// observation with no notices: a list the app opens on may already hold
    /// finished, waiting or failed runs, and none of them just happened.
    private var previous: [String: Snapshot] = [:]
    /// Sessions whose current run-end already produced (or consumed) a
    /// "Run finished" notice, so a `turn_finished` confirmation and the
    /// `working → idle` observation of the same end cannot both fire.
    /// Cleared when a session next enters working from a non-working state.
    private var finishClaimed: Set<String> = []

    /// Compares every session against its last snapshot and fires for the
    /// transitions that just happened. The open session never fires: the
    /// person is already looking at it.
    func observe(sessions: [SessionRecord], selectedSessionID: String?) {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for session in sessions {
            let current = Self.snapshot(of: session)
            guard let before = previous[session.id] else {
                previous[session.id] = current
                continue
            }
            defer { previous[session.id] = current }

            if Self.isActive(current.status), !Self.isActive(before.status) {
                finishClaimed.remove(session.id)
            }

            let open = session.id == selectedSessionID
            var wantFinished = false
            if Self.isWorking(before.status), Self.isIdle(current.status) {
                wantFinished = !finishClaimed.contains(session.id) && session.attention == .doneUnseen
                finishClaimed.insert(session.id)
            }
            let wantWaiting = !before.needsInput && current.needsInput
            let wantFailed = current.error != nil && current.error != before.error

            // A failed end is not also announced as finished.
            let kind: LocalNotificationPayload.Kind? = wantFailed ? .failed
                : wantFinished ? .finished
                : wantWaiting ? .waitingInput
                : nil
            guard let kind, !open else { continue }
            emit(kind: kind, session: session, in: byID)
        }
        let live = Set(sessions.map(\.id))
        previous = previous.filter { live.contains($0.key) }
        finishClaimed.formIntersection(live)
    }

    /// A `turn_finished` event for one session: confirmation that its turn
    /// ended. Fires only from a working snapshot that has not claimed its
    /// finish yet, so event and observation never double-announce one end.
    func noteTurnFinished(sessionID: String, sessions: [SessionRecord], selectedSessionID: String?) {
        guard let before = previous[sessionID] else { return }
        guard Self.isWorking(before.status) || Self.isStarting(before.status) else {
            finishClaimed.insert(sessionID)
            return
        }
        guard !finishClaimed.contains(sessionID) else { return }
        finishClaimed.insert(sessionID)
        guard sessionID != selectedSessionID else { return }

        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let session = byID[sessionID] {
            emit(kind: .finished, session: session, in: byID)
        } else {
            emit(kind: .finished, sessionID: sessionID, title: before.title, error: before.error, parentTitle: nil)
        }
    }

    // MARK: - Firing

    private func emit(kind: LocalNotificationPayload.Kind, session: SessionRecord, in byID: [String: SessionRecord]) {
        let parentID = session.parentID ?? session.parent
        let parentTitle = parentID.flatMap { byID[$0] }?.displayTitle
        emit(
            kind: kind,
            sessionID: session.id,
            title: session.displayTitle,
            error: kind == .failed ? Self.normalized(session.error) : nil,
            parentTitle: parentTitle
        )
    }

    private func emit(kind: LocalNotificationPayload.Kind, sessionID: String, title: String, error: String?, parentTitle: String?) {
        guard preferences().allows(kind) else { return }
        var lines = [title]
        if let error { lines.append(error) }
        if let parentTitle { lines.append("Delegated by \(parentTitle)") }
        deliver(LocalNotificationPayload(
            sessionID: sessionID,
            kind: kind,
            title: kind.title,
            body: lines.joined(separator: "\n")
        ))
    }

    // MARK: - Snapshots

    private static func snapshot(of session: SessionRecord) -> Snapshot {
        Snapshot(
            status: session.status,
            needsInput: isWaiting(session),
            error: normalized(session.error),
            title: session.displayTitle
        )
    }

    private static func isWaiting(_ session: SessionRecord) -> Bool {
        if case .needsInput = session.status { return true }
        return session.needsInput != nil
    }

    private static func normalized(_ error: String?) -> String? {
        guard let error = error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return nil }
        return error
    }

    private static func isWorking(_ status: SessionStatus) -> Bool {
        if case .working = status { return true }
        return false
    }

    private static func isStarting(_ status: SessionStatus) -> Bool {
        if case .starting = status { return true }
        return false
    }

    private static func isActive(_ status: SessionStatus) -> Bool {
        isWorking(status) || isStarting(status)
    }

    private static func isIdle(_ status: SessionStatus) -> Bool {
        if case .idle = status { return true }
        return false
    }
}
