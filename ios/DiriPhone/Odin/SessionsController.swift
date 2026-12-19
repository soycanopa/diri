import UIKit

/// Full-screen Sessions view: the list of sessions with the floating
/// settings, search and new-session controls at the bottom, and the three-dot
/// button at the top right for settled sessions.
@MainActor
final class SessionsController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onOpen: (SidebarController.Destination) -> Void = { _ in }

    private let model: AppModel
    private let follower = Follower()
    private var rows: [SessionRecord] = []
    private var sectionRows: [[SessionRecord]] = []
    /// Nesting depth per row, parallel to `sectionRows`.
    private var sectionDepths: [[Int]] = []
    private var sectionProjects: [String?] = []
    private var showingSettled = false
    private var clock: Timer?
    private var flatHeight: CGFloat = 0

    private let heading = UILabel(Odin.font(31, .bold), Odin.Ink.text)
    private let more = OdinButton(.dots, 17, label: "Settled sessions")
    private let table = UITableView(frame: .zero, style: .plain)
    private let dock = UIView()
    private let settingsButton = OdinButton(.settings, 18, label: "Settings")
    private let searchButton = UIButton(type: .system)
    private let newButton = OdinButton(.compose, 18, label: "New session")
    private let empty = UILabel(Odin.font(Odin.body), Odin.Ink.muted)

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface0
        heading.text = "Sessions"
        heading.accessibilityTraits = .header
        heading.accessibilityIdentifier = "sessions-title"

        more.tintColor = Odin.Ink.text
        more.fill = Odin.Ink.surface2
        more.accessibilityIdentifier = "sessions-more"
        more.accessibilityLabel = "Settled sessions"
        more.onTap = { [weak self] in self?.toggleSettled() }

        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.showsVerticalScrollIndicator = false
        table.delaysContentTouches = false
        table.keyboardDismissMode = .onDrag
        table.dataSource = self
        table.delegate = self
        table.register(SessionListCell.self, forCellReuseIdentifier: "session")
        table.accessibilityIdentifier = "sidebar"
        table.contentInsetAdjustmentBehavior = .never
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak refresh] _ in
            Task { await self?.model.refresh(); refresh?.endRefreshing() }
        }, for: .valueChanged)
        table.refreshControl = refresh
        empty.textAlignment = .center
        empty.numberOfLines = 0

        settingsButton.tintColor = Odin.Ink.text
        settingsButton.fill = Odin.Ink.surface2
        settingsButton.accessibilityIdentifier = "settings"
        settingsButton.accessibilityLabel = "Settings"
        settingsButton.onTap = { [weak self] in self?.openSettings() }

        var config = UIButton.Configuration.plain()
        config.image = OdinIcon.search.image(16)
        config.imagePadding = Odin.pt(7)
        config.title = "Search"
        config.baseForegroundColor = Odin.Ink.muted
        config.titleAlignment = .leading
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Odin.pt(15), bottom: 0, trailing: Odin.pt(14))
        config.background.backgroundColor = Odin.Ink.surface2
        config.background.cornerRadius = 22
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = Odin.font(16)
            return outgoing
        }
        searchButton.configuration = config
        searchButton.contentHorizontalAlignment = .leading
        searchButton.accessibilityIdentifier = "sidebar-search"
        searchButton.accessibilityLabel = "Search"
        searchButton.addAction(UIAction { [weak self] _ in self?.onOpen(.search) }, for: .touchUpInside)

        newButton.fill = Odin.Ink.primary
        newButton.tintColor = Odin.Ink.onPrimary
        newButton.accessibilityIdentifier = "new-session"
        newButton.onTap = { [weak self] in self?.onOpen(.new(project: nil)) }

        for part in [table, heading, more, dock] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = true
            view.addSubview(part)
        }
        for part in [settingsButton, searchButton, newButton] as [UIView] { dock.addSubview(part) }
        follower.follow { [weak self] in self?.reload() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(groupingChanged), name: .sessionsGroupingChanged, object: nil
        )
    }

    @objc private func groupingChanged() { reload() }

    private func openSettings() {
        let settings = SettingsController(model: model)
        settings.onOpen = { [weak self] destination in self?.onOpen(destination) }
        settings.onShowArchived = { [weak self] in self?.showSettled() }
        settings.modalPresentationStyle = .fullScreen
        present(settings, animated: true)
    }

    func showSettled() {
        if !showingSettled { toggleSettled() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        clock = .scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clock?.invalidate()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        let side = Odin.pt(18)
        let moreSide = Odin.pt(36)
        more.frame = CGRect(x: view.bounds.width - safe.right - side - moreSide, y: safe.top + Odin.pt(4), width: moreSide, height: moreSide)
        let titleH = ceil(heading.font.lineHeight)
        heading.frame = CGRect(x: safe.left + side, y: safe.top + Odin.pt(38), width: view.bounds.width - safe.left - safe.right - side * 2, height: titleH)

        let dockH = Odin.pt(38), gap = Odin.pt(10)
        dock.frame = CGRect(x: 0, y: view.bounds.height - safe.bottom - Odin.pt(12) - dockH, width: view.bounds.width, height: dockH)
        let circle = dockH
        let left = safe.left + side
        settingsButton.frame = CGRect(x: left, y: 0, width: circle, height: circle)
        settingsButton.radius = circle / 2
        newButton.frame = CGRect(x: dock.bounds.width - safe.right - side - circle, y: 0, width: circle, height: circle)
        newButton.radius = circle / 2
        let searchX = settingsButton.frame.maxX + gap
        let searchW = max(60, newButton.frame.minX - gap - searchX)
        searchButton.frame = CGRect(x: searchX, y: 0, width: searchW, height: circle)
        if let config = searchButton.configuration {
            var updated = config
            updated.background.cornerRadius = circle / 2
            searchButton.configuration = updated
            searchButton.contentHorizontalAlignment = .leading
        }

        table.frame = CGRect(x: 0, y: heading.frame.maxY + Odin.pt(10), width: view.bounds.width, height: max(0, dock.frame.minY - Odin.pt(8) - heading.frame.maxY - Odin.pt(10)))
        table.contentInset = UIEdgeInsets(top: Odin.pt(2), left: 0, bottom: Odin.pt(12), right: 0)
        let rowH = SessionListCell.rowHeight
        if table.rowHeight != rowH { table.rowHeight = rowH }
        if flatHeight != table.bounds.height {
            flatHeight = table.bounds.height
            table.tableFooterView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    // MARK: - Contents

    /// Threads another thread started sit under it, two levels at most,
    /// mirroring `SidebarOutline.nested`: the input order (already newest
    /// first) is kept between parents and between siblings, a session whose
    /// parent is not in the list stays on top at depth 0, and a loop of
    /// parents is still listed. Pure, so the grouping can be tested alone.
    nonisolated static func nested(_ list: [SessionRecord]) -> [(session: SessionRecord, depth: Int)] {
        let ids = Set(list.map(\.id))
        var children: [String: [SessionRecord]] = [:]
        var tops: [SessionRecord] = []
        for session in list {
            if let parent = session.parentID ?? session.parent, parent != session.id, ids.contains(parent) {
                children[parent, default: []].append(session)
            } else {
                tops.append(session)
            }
        }
        var ordered: [(session: SessionRecord, depth: Int)] = []
        var seen: Set<String> = []
        func add(_ session: SessionRecord, _ depth: Int) {
            guard seen.insert(session.id).inserted else { return }
            ordered.append((session, min(depth, 2)))
            for child in children[session.id] ?? [] { add(child, depth + 1) }
        }
        tops.forEach { add($0, 0) }
        // A loop of parents has no top; its threads are still listed.
        list.forEach { add($0, 0) }
        return ordered
    }

    private func reload() {
        let visible = model.sessions.filter { !$0.isAuxiliaryTerminal }
        if showingSettled {
            let settledList = visible.filter { $0.settled == true || $0.isArchived }
                .sorted { ($0.archivedAt ?? $0.updatedAt, $0.id) > ($1.archivedAt ?? $1.updatedAt, $1.id) }
            let nestedSettled = Self.nested(settledList)
            rows = nestedSettled.map(\.session)
            heading.text = "Settled"
            sectionRows = [rows]
            sectionDepths = [nestedSettled.map(\.depth)]
            sectionProjects = [nil]
        } else {
            let live = visible.filter { $0.settled != true && !$0.isArchived }
                .sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
            heading.text = "Sessions"
            if SessionsSetting.groupByProject, !live.isEmpty {
                var byProject: [String: [SessionRecord]] = [:]
                var seen: [String] = []
                for session in live {
                    if byProject[session.projectID] == nil { seen.append(session.projectID) }
                    byProject[session.projectID, default: []].append(session)
                }
                let order = model.projectOrder.filter { byProject[$0] != nil }
                    + seen.filter { !model.projectOrder.contains($0) }
                let grouped = order.map { Self.nested(byProject[$0] ?? []) }
                sectionProjects = order.map { Optional($0) }
                sectionRows = grouped.map { $0.map(\.session) }
                sectionDepths = grouped.map { $0.map(\.depth) }
                rows = sectionRows.flatMap { $0 }
            } else {
                let nestedLive = Self.nested(live)
                rows = nestedLive.map(\.session)
                sectionRows = [rows]
                sectionDepths = [nestedLive.map(\.depth)]
                sectionProjects = [nil]
            }
        }
        empty.text = showingSettled ? "No settled sessions" : "No sessions yet"
        table.backgroundView = rows.isEmpty ? empty : nil
        table.reloadData()
    }

    private func toggleSettled() {
        Haptics.play(.pick)
        showingSettled.toggle()
        more.setImage((showingSettled ? OdinIcon.close : .dots).image(17), for: .normal)
        more.accessibilityLabel = showingSettled ? "Back to sessions" : "Settled sessions"
        table.setContentOffset(CGPoint(x: 0, y: -table.contentInset.top), animated: false)
        reload()
    }

    /// The session above or below, in the order drawn here.
    func neighbour(of id: String?, step: Int) -> String? {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return nil }
        guard let index = ids.firstIndex(where: { $0 == id }) else { return ids.first }
        return ids[(index + step + ids.count) % ids.count]
    }

    // MARK: - Table

    func numberOfSections(in tableView: UITableView) -> Int { max(1, sectionRows.count) }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sectionRows.indices.contains(section) ? sectionRows[section].count : 0
    }

    private func session(at indexPath: IndexPath) -> SessionRecord? {
        guard sectionRows.indices.contains(indexPath.section),
              sectionRows[indexPath.section].indices.contains(indexPath.row) else { return nil }
        return sectionRows[indexPath.section][indexPath.row]
    }

    private func depth(at indexPath: IndexPath) -> Int {
        guard sectionDepths.indices.contains(indexPath.section),
              sectionDepths[indexPath.section].indices.contains(indexPath.row) else { return 0 }
        return sectionDepths[indexPath.section][indexPath.row]
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard sectionProjects.indices.contains(section), let projectID = sectionProjects[section] else { return nil }
        let header = SessionsProjectHeader()
        let name = model.projects[projectID]?.displayName ?? projectID
        header.configure(name: name, look: model.look(of: projectID))
        header.accessibilityIdentifier = "project-" + projectID
        return header
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        guard sectionProjects.indices.contains(section), sectionProjects[section] != nil else { return 0 }
        return Odin.pt(34)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "session", for: indexPath) as! SessionListCell
        guard let session = session(at: indexPath) else { return cell }
        let now = Date()
        let outline = SidebarOutline.row(session, now: now)
        cell.configure(
            session: session, project: model.project(of: session), look: model.look(of: session.projectID),
            trailing: outline.trailing, selected: session.id == model.selectedSessionID,
            depth: depth(at: indexPath)
        )
        cell.accessibilityIdentifier = "session-row-" + session.id
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let session = session(at: indexPath) else { return }
        Haptics.play(.pick)
        onOpen(.session(session.id))
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let session = session(at: indexPath) else { return nil }
        guard session.origin == .odin else { return nil }
        let settled = session.settled == true
        let action = UIContextualAction(style: .normal, title: nil) { [weak self] _, _, done in
            done(true)
            self?.settle(session, !settled)
        }
        action.image = (settled ? OdinIcon.undo : .check).image(18).withTintColor(Odin.Ink.text, renderingMode: .alwaysOriginal)
        action.accessibilityLabel = settled ? "Move back to list" : "Settle"
        action.backgroundColor = Odin.Ink.surface0
        return UISwipeActionsConfiguration(actions: [action])
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let session = session(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: session.id as NSString, previewProvider: nil) { [weak self] _ in
            self?.rowMenu(session)
        }
    }

    // MARK: - Session actions (same as the Mac sidebar's row menu)

    private func rowMenu(_ session: SessionRecord) -> UIMenu {
        var elements: [UIMenuElement] = []
        if session.isOdinChat, session.attention == .working || session.attention == .needsInput {
            elements.append(UIAction(title: "Stop") { [weak self] _ in Haptics.play(.stop); self?.run { try await $0.stop(session.id) } })
        }
        if model.liveFeatures.contains("triage") {
            if session.isOdinChat {
                elements.append(UIAction(title: session.pinned ? "Unpin" : "Pin", image: OdinIcon.pin.image(14)) { [weak self] _ in
                    Haptics.play(.pick)
                    self?.run { try await $0.pin(session.id, !session.pinned) }
                })
                elements.append(UIAction(title: "Rename…", image: OdinIcon.edit.image(14)) { [weak self] _ in
                    guard let self else { return }
                    self.promptRename(session)
                })
            }
            if session.origin == .odin {
                if session.isSnoozed {
                    elements.append(UIAction(title: "Wake up", image: OdinIcon.alarm.image(14)) { [weak self] _ in
                        Haptics.play(.light)
                        self?.run { try await $0.snooze(session.id, until: 0) }
                    })
                } else if session.settled != true {
                    let snoozeMenu = UIMenu(title: "Snooze", image: OdinIcon.alarm.image(14), children: [
                        UIAction(title: "1 hour") { [weak self] _ in self?.snooze(session, secondsFromNow: 3600) },
                        UIAction(title: "3 hours") { [weak self] _ in self?.snooze(session, secondsFromNow: 3 * 3600) },
                        UIAction(title: "Tomorrow morning") { [weak self] _ in self?.snoozeUntilTomorrowMorning(session) },
                    ])
                    elements.append(snoozeMenu)
                }
                if session.attention != .doneUnseen, session.settled != true, !session.isSnoozed {
                    elements.append(UIAction(title: "Mark unread") { [weak self] _ in
                        Haptics.play(.light)
                        self?.run { try await $0.markUnread(session.id) }
                    })
                }
            }
        }
        if session.origin == .odin {
            let settled = session.settled == true
            elements.append(UIAction(title: settled ? "Move back to list" : "Settle") { [weak self] _ in self?.settle(session, !settled) })
        }
        elements.append(UIAction(title: "Close session", attributes: .destructive) { [weak self] _ in self?.close(session) })
        return UIMenu(children: elements)
    }

    private func snooze(_ session: SessionRecord, secondsFromNow: Int64) {
        Haptics.play(.light)
        let until = Int64(Date().timeIntervalSince1970) + secondsFromNow
        run { try await $0.snooze(session.id, until: until) }
    }

    private func snoozeUntilTomorrowMorning(_ session: SessionRecord) {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
        let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        snooze(session, secondsFromNow: max(0, Int64(morning.timeIntervalSince1970 - Date().timeIntervalSince1970)))
    }

    private func promptRename(_ session: SessionRecord) {
        let alert = UIAlertController(title: "Rename session", message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = session.displayTitle
            field.placeholder = "Session title"
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .sentences
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            let title = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, title != session.displayTitle else { return }
            Haptics.play(.light)
            self?.run { try await $0.rename(session.id, title: title) }
        })
        present(alert, animated: true)
    }

    private func settle(_ session: SessionRecord, _ settled: Bool) {
        Haptics.play(.light)
        run { try await $0.settle(session.id, settled) }
    }

    private func close(_ session: SessionRecord) {
        let busy = session.attention == .working || session.attention == .needsInput
        let only = model.notes.notes[session.id].map { $0.version == nil && !$0.isBlank } ?? false
        let close = { [weak self] in
            guard let self else { return }
            Haptics.play(.stop)
            run { model in
                try await model.kill(session.id)
                if model.selectedSessionID == session.id { model.selectedSessionID = nil }
            }
        }
        guard busy || only else { close(); return }
        let alert = only
            ? UIAlertController(title: "Delete this note?", message: "It is only on this \(Device.name).", preferredStyle: .alert)
            : UIAlertController(title: "Close this session?", message: "It is still working and will be stopped.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: only ? "Delete note" : "Close session", style: .destructive) { _ in close() })
        present(alert, animated: true)
    }

    private func run(_ work: @escaping @MainActor (AppModel) async throws -> Void) {
        Task {
            do { try await work(model) } catch { say(error) }
        }
    }

    // MARK: - Settings

    private func settingsMenu() -> UIMenu {
        var parts: [UIMenuElement] = model.gateways.map { gateway in
            let reachable = model.outcomes[gateway.id]?.isReachable == true
            var actions: [UIAction] = []
            if gateway.id != model.gateways.first?.id {
                actions.append(UIAction(title: "Use first") { [weak self] _ in self?.model.preferGateway(gateway.id) })
            }
            actions.append(UIAction(title: "Forget", attributes: .destructive) { [weak self] _ in self?.forget(gateway) })
            let menu = UIMenu(title: gateway.name, children: actions)
            menu.subtitle = reachable ? "Connected" : "Can’t be reached"
            return menu
        }
        if model.liveFeatures.contains("usage") {
            parts.append(UIAction(title: "Usage", image: OdinIcon.clock.image(14)) { [weak self] _ in self?.onOpen(.usage) })
        }
        parts.append(UIAction(title: "Live screen…", image: UIImage(systemName: "macwindow")) { [weak self] _ in self?.onOpen(.liveView) })
        parts.append(UIAction(title: "Connect a Mac…", image: OdinIcon.plus.image(14)) { [weak self] _ in self?.onOpen(.connect) })
        return UIMenu(children: parts)
    }

    private func forget(_ gateway: Gateway) {
        let alert = UIAlertController(title: "Forget \(gateway.name)?", message: "You will need its pairing code to connect again.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Forget", style: .destructive) { [weak self] _ in self?.model.removeGateway(gateway.id) })
        present(alert, animated: true)
    }
}

/// Project heading shown when Sessions is grouped by project.
@MainActor
private final class SessionsProjectHeader: UIView {
    private let tile = TileView()
    private let name = UILabel(Odin.font(13.5, .medium), Odin.Ink.muted)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(tile)
        addSubview(name)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(name projectName: String, look: ProjectLook) {
        tile.set(projectName, look)
        name.text = projectName
        isAccessibilityElement = true
        accessibilityTraits = .header
        accessibilityLabel = projectName
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Odin.pt(18), tileSide = Odin.pt(16)
        let y = Odin.pt(8)
        tile.frame = CGRect(x: side, y: y, width: tileSide, height: tileSide)
        name.frame = CGRect(x: tile.frame.maxX + Odin.pt(6), y: 0, width: bounds.width - tile.frame.maxX - side, height: bounds.height)
    }
}

/// One session in the full-screen Sessions list, matching the Mac/Zeron row:
/// agent mark, title and age on top; project tile, branch and change count below.
@MainActor
final class SessionListCell: UITableViewCell {
    static let rowHeight: CGFloat = Odin.pt(59)

    private let plate = UIView()
    private let mark = UIImageView()
    private let title = UILabel(Odin.font(16.5, .medium), Odin.Ink.text)
    private let time = UILabel(Odin.font(12.5), Odin.Ink.muted)
    private let tile = TileView()
    private let project = UILabel(Odin.font(Odin.caption), Odin.Ink.muted)
    private let branchIcon = UIImageView(image: OdinIcon.branch.image(10.5))
    private let branch = UILabel(Odin.font(Odin.caption), Odin.Ink.muted)
    private let diffPill = UIView()
    private let diffLabel = UILabel()
    /// The L-shaped connector a nested row hangs from, as in the sidebar.
    private let elbow = CAShapeLayer()
    private var chosen = false
    private var depth = 0

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        elbow.fillColor = nil
        elbow.lineWidth = 1
        elbow.isHidden = true
        layer.addSublayer(elbow)
        contentView.addSubview(plate)
        plate.layer.cornerRadius = Odin.pt(12)
        plate.layer.cornerCurve = .continuous
        for view in [mark, title, time, tile, project, branchIcon, branch, diffPill] as [UIView] {
            view.isUserInteractionEnabled = false
            contentView.addSubview(view)
        }
        diffPill.addSubview(diffLabel)
        mark.contentMode = .center
        title.lineBreakMode = .byTruncatingTail
        time.textAlignment = .right
        project.lineBreakMode = .byTruncatingTail
        branch.lineBreakMode = .byTruncatingTail
        branchIcon.contentMode = .center
        branchIcon.tintColor = Odin.Ink.muted
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        depth = 0
        elbow.isHidden = true
        elbow.path = nil
    }

    func configure(session: SessionRecord, project projectName: String, look: ProjectLook, trailing: SidebarOutline.Row.Trailing, selected: Bool, depth: Int = 0) {
        chosen = selected
        self.depth = min(max(depth, 0), 2)
        let markInfo = session.mark(20)
        mark.image = markInfo.image
        mark.tintColor = markInfo.tint
        title.text = session.displayTitle
        accessibilityLabel = session.displayTitle
        switch trailing {
        case .needsYou:
            time.text = "Needs you"
            time.textColor = Odin.Ink.waiting
        case .working:
            time.text = "Working"
            time.textColor = Odin.Ink.running
        case .unread:
            time.text = "Finished"
            time.textColor = Odin.Ink.running
        case .failed:
            time.text = "Failed"
            time.textColor = Odin.Ink.failed
        case let .age(text):
            time.text = text
            time.textColor = Odin.Ink.muted
        case .draft:
            time.text = "Draft"
            time.textColor = Odin.Ink.muted
        }
        tile.set(projectName, look)
        tile.isHidden = projectName.isEmpty
        project.text = projectName
        project.isHidden = projectName.isEmpty
        var branchName = session.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A nested worktree session still says where it runs when the Mac
        // sent no branch: the worktree's own name. Top-level rows keep
        // showing nothing, exactly as before.
        if branchName.isEmpty, self.depth > 0, let worktreePath = session.worktreePath, !worktreePath.isEmpty {
            branchName = (worktreePath as NSString).lastPathComponent
        }
        branch.text = branchName
        branch.isHidden = branchName.isEmpty
        branchIcon.isHidden = branchName.isEmpty
        if let changes = session.changes, changes.files > 0 || changes.added > 0 || changes.removed > 0 {
            diffLabel.attributedText = nil
            diffLabel.font = .monospacedDigitSystemFont(ofSize: 11.5 * Odin.scale, weight: .medium)
            diffLabel.textColor = Odin.Ink.running
            var parts: [String] = []
            if changes.added > 0 { parts.append("+\(changes.added)") }
            if changes.removed > 0 { parts.append("−\(changes.removed)") }
            diffLabel.text = parts.isEmpty ? "\(changes.files)" : parts.joined(separator: " ")
            diffPill.isHidden = false
            diffPill.backgroundColor = Odin.Ink.running.withAlphaComponent(0.13)
            diffPill.layer.cornerRadius = Odin.pt(5)
        } else {
            diffPill.isHidden = true
        }
        paint()
        setNeedsLayout()
    }

    override var isHighlighted: Bool { didSet { paint() } }

    private func paint() {
        plate.backgroundColor = isHighlighted ? Odin.Ink.hover : (chosen ? Odin.Ink.active : .clear)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = Odin.pt(18)
        // Nested rows hang indented from their parent, as in the sidebar
        // (`depth * 14`); the plate and the trailing edge stay put, and a
        // top-level row (depth 0) lays out exactly as before.
        let indent = CGFloat(min(depth, 2)) * Odin.pt(14)
        let lead = side + indent
        plate.frame = CGRect(x: Odin.pt(10), y: Odin.pt(2), width: bounds.width - Odin.pt(20), height: bounds.height - Odin.pt(4))
        let titleH = ceil(title.font.lineHeight)
        let markSide = Odin.pt(21)
        let titleY = Odin.pt(11)
        mark.frame = CGRect(x: lead, y: titleY + (titleH - markSide) / 2, width: markSide, height: markSide)
        let titleX = mark.frame.maxX + Odin.pt(12)
        time.sizeToFit()
        let timeW = min(ceil(time.bounds.width), bounds.width * 0.34)
        time.frame = CGRect(x: bounds.width - side - timeW, y: titleY + (titleH - ceil(time.font.lineHeight)) / 2, width: timeW, height: ceil(time.font.lineHeight))
        let titleW = max(0, time.frame.minX - Odin.pt(8) - titleX)
        title.frame = CGRect(x: titleX, y: titleY, width: titleW, height: titleH)

        let secondY = title.frame.maxY + Odin.pt(3)
        let lineH = ceil(project.font.lineHeight)
        let right = bounds.width - side
        var limit = right
        if !diffPill.isHidden {
            diffLabel.sizeToFit()
            let pw = ceil(diffLabel.bounds.width) + Odin.pt(8)
            let ph = Odin.pt(17)
            diffPill.frame = CGRect(x: right - pw, y: secondY + (lineH - ph) / 2, width: pw, height: ph)
            diffLabel.frame = CGRect(x: Odin.pt(4), y: 0, width: pw - Odin.pt(8), height: ph)
            limit = diffPill.frame.minX - Odin.pt(8)
        }
        let tileSide = Odin.pt(14)
        if !tile.isHidden {
            tile.frame = CGRect(x: titleX, y: secondY + (lineH - tileSide) / 2, width: tileSide, height: tileSide)
        }
        project.sizeToFit()
        let projectX = tile.isHidden ? titleX : tile.frame.maxX + Odin.pt(5)
        let projectW = min(ceil(project.bounds.width), max(0, limit - projectX))
        project.frame = CGRect(x: projectX, y: secondY, width: projectW, height: lineH)
        let branchX = project.frame.maxX + (projectW > 0 ? Odin.pt(9) : 0)
        if !branch.isHidden, limit - branchX > Odin.pt(38) {
            branchIcon.isHidden = false
            let iconSide = Odin.pt(11)
            branchIcon.frame = CGRect(x: branchX, y: secondY + (lineH - iconSide) / 2, width: iconSide, height: iconSide)
            let bx = branchIcon.frame.maxX + Odin.pt(3)
            branch.frame = CGRect(x: bx, y: secondY, width: max(0, limit - bx), height: lineH)
        } else {
            branchIcon.isHidden = true
            branch.frame = .zero
        }

        elbow.isHidden = depth == 0
        if depth > 0 {
            // The sidebar's elbow: down from the row above, turning toward
            // this row's mark, in the border colour.
            let x = lead - Odin.pt(8), turn = Odin.pt(5), middle = mark.frame.midY
            let path = UIBezierPath()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: middle - turn))
            path.addQuadCurve(to: CGPoint(x: x + turn, y: middle), controlPoint: CGPoint(x: x, y: middle))
            elbow.frame = bounds
            elbow.path = path.cgPath
            elbow.strokeColor = Odin.Ink.borderStrong.resolvedColor(with: traitCollection).cgColor
        }
    }
}
