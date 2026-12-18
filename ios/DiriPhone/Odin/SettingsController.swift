import UIKit
import UserNotifications

// MARK: - Phone preferences

enum AppearanceSetting {
    enum Choice: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        var symbol: String {
            switch self {
            case .system: "circle.lefthalf.filled"
            case .light: "sun.max"
            case .dark: "moon"
            }
        }
    }

    private static let key = "settings.appearance"

    static var current: Choice {
        Choice(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system
    }

    static func apply() {
        let style: UIUserInterfaceStyle = switch current {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows { window.overrideUserInterfaceStyle = style }
        }
    }

    static func set(_ choice: Choice) {
        UserDefaults.standard.set(choice.rawValue, forKey: key)
        apply()
    }
}

enum NotificationSetting {
    private static let masterKey = "settings.notifications.enabled"
    private static let finishedKey = "settings.notifications.finished"
    private static let waitingKey = "settings.notifications.waiting"
    private static let failedKey = "settings.notifications.failed"

    static var enabled: Bool { stored(masterKey) ?? true }
    static var runFinished: Bool { stored(finishedKey) ?? true }
    static var waitingInput: Bool { stored(waitingKey) ?? true }
    static var runFailed: Bool { stored(failedKey) ?? true }

    static func setEnabled(_ on: Bool) { set(masterKey, on) }
    static func setRunFinished(_ on: Bool) { set(finishedKey, on) }
    static func setWaitingInput(_ on: Bool) { set(waitingKey, on) }
    static func setRunFailed(_ on: Bool) { set(failedKey, on) }

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private static func stored(_ key: String) -> Bool? {
        UserDefaults.standard.object(forKey: key) == nil ? nil : UserDefaults.standard.bool(forKey: key)
    }

    private static func set(_ key: String, _ on: Bool) { UserDefaults.standard.set(on, forKey: key) }
}

enum SessionsSetting {
    private static let groupKey = "sessions.groupByProject"

    static var groupByProject: Bool { UserDefaults.standard.bool(forKey: groupKey) }

    static func setGroupByProject(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: groupKey)
        NotificationCenter.default.post(name: .sessionsGroupingChanged, object: nil)
    }
}

extension Notification.Name {
    static let sessionsGroupingChanged = Notification.Name("diri.sessionsGroupingChanged")
}

// MARK: - Settings

/// Full-screen phone Settings: Providers with enable switches and per-model
/// visibility, the connected device, notifications, appearance and session
/// grouping. Presented from the gear button on the Sessions screen.
@MainActor
final class SettingsController: UIViewController {
    enum Page: Equatable {
        case main
        case providers
        case provider(String)
    }

    var onOpen: (SidebarController.Destination) -> Void = { _ in }
    var onShowArchived: () -> Void = {}

    private let model: AppModel
    private let scroll = UIScrollView()
    private let content = UIStackView()
    private let backButton = SettingsController.glassBack()
    private let topTitle = UILabel(Odin.font(17, .semibold), Odin.Ink.text)
    private var pageStack: [Page] = [.main]
    private var currentPage: Page { pageStack.last ?? .main }

    private var providers: [DiriClient.Provider] = []
    private var providersLoaded = false
    private var providersLoading = false
    private var providersError: String?
    private var providersTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface0
        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.addAction(UIAction { [weak self] _ in self?.goBack() }, for: .touchUpInside)
        backButton.accessibilityIdentifier = "settings-back"
        view.addSubview(backButton)

        topTitle.textAlignment = .center
        topTitle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topTitle)

        scroll.alwaysBounceVertical = true
        scroll.showsVerticalScrollIndicator = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        content.axis = .vertical
        content.alignment = .fill
        content.spacing = Odin.pt(16)
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            backButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: Odin.pt(4)),
            backButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Odin.pt(16)),
            backButton.widthAnchor.constraint(equalToConstant: Odin.pt(34)),
            backButton.heightAnchor.constraint(equalToConstant: Odin.pt(34)),
            topTitle.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            topTitle.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
            topTitle.leadingAnchor.constraint(greaterThanOrEqualTo: backButton.trailingAnchor, constant: Odin.pt(8)),
            topTitle.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -Odin.pt(56)),

            scroll.topAnchor.constraint(equalTo: backButton.bottomAnchor, constant: Odin.pt(6)),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Odin.pt(4)),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: Odin.pt(16)),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -Odin.pt(16)),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -Odin.pt(32)),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -Odin.pt(20)),
        ])
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.contentInset.bottom = max(view.safeAreaInsets.bottom, Odin.pt(12))
        scroll.verticalScrollIndicatorInsets.bottom = view.safeAreaInsets.bottom
    }

    private static func glassBack() -> UIButton {
        let image = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        if #available(iOS 26.0, *) {
            var config = UIButton.Configuration.glass()
            config.image = image
            config.baseForegroundColor = Odin.Ink.text
            config.cornerStyle = .capsule
            let button = UIButton(configuration: config)
            button.accessibilityLabel = "Back"
            return button
        }
        var config = UIButton.Configuration.filled()
        config.image = image
        config.baseBackgroundColor = Odin.Ink.surface2
        config.baseForegroundColor = Odin.Ink.text
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config)
        button.accessibilityLabel = "Back"
        return button
    }

    // MARK: - Navigation

    private func push(_ page: Page) {
        pageStack.append(page)
        render()
        if page == .providers { loadProviders() }
    }

    private func goBack() {
        guard pageStack.count > 1 else {
            dismiss(animated: true)
            return
        }
        pageStack.removeLast()
        render()
        if currentPage == .providers, !providersLoaded, !providersLoading { loadProviders() }
    }

    private func forward(_ destination: SidebarController.Destination) {
        let callback = onOpen
        dismiss(animated: true) { callback(destination) }
    }

    private func deviceName() -> String {
        if !model.machine.isEmpty { return model.machine }
        if !model.host.isEmpty { return model.host }
        return model.gateways.first?.name ?? "Your Mac"
    }

    private func deviceStatus() -> (text: String, color: UIColor) {
        switch model.connection {
        case .online: return ("Online", Odin.Ink.running)
        case .connecting: return ("Connecting", Odin.Ink.waiting)
        case .offline, .unconfigured: return ("Offline", Odin.Ink.failed)
        }
    }

    // MARK: - Rendering

    private func render(keepOffset: Bool = false) {
        let saved = scroll.contentOffset.y
        for view in content.arrangedSubviews {
            content.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        switch currentPage {
        case .main:
            topTitle.isHidden = true
            topTitle.text = nil
            buildMain()
        case .providers:
            topTitle.isHidden = false
            topTitle.text = "Providers"
            buildProviders()
        case let .provider(id):
            topTitle.isHidden = false
            topTitle.text = providers.first { $0.id == id }?.name ?? "Provider"
            buildProviderDetail(id)
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        if keepOffset {
            let maxY = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            scroll.setContentOffset(CGPoint(x: 0, y: min(max(saved, 0), maxY)), animated: false)
        }
    }

    private func buildMain() {
        let title = UILabel(Odin.font(31, .bold), Odin.Ink.text)
        title.text = "Settings"
        title.accessibilityTraits = .header
        title.accessibilityIdentifier = "settings-title"
        content.addArrangedSubview(title)
        content.setCustomSpacing(Odin.pt(6), after: title)

        // Agents
        let providersRow = SettingRowView(
            symbol: "cpu", title: "Providers",
            subtitle: "Agents and models on each device", accessory: .chevron,
            onTap: { [weak self] in self?.push(.providers) }
        )
        providersRow.accessibilityIdentifier = "settings-providers"
        content.addArrangedSubview(section("Agents", rows: [providersRow]))

        // Devices
        let status = deviceStatus()
        let deviceRow = SettingRowView(
            symbol: "desktopcomputer", title: deviceName(), subtitle: status.text,
            accessory: .dot(status.color)
        )
        deviceRow.accessibilityIdentifier = "settings-device"
        content.addArrangedSubview(section("Devices", rows: [deviceRow]))

        // Computer (Diri-specific controls kept here)
        var computerRows: [UIView] = []
        if model.liveFeatures.contains("usage") {
            let usageRow = SettingRowView(symbol: "chart.bar", title: "Usage", accessory: .chevron) { [weak self] in
                self?.forward(.usage)
            }
            computerRows.append(usageRow)
        }
        let liveRow = SettingRowView(symbol: "macwindow", title: "Live screen…", accessory: .chevron) { [weak self] in
            self?.forward(.liveView)
        }
        computerRows.append(liveRow)
        let connectRow = SettingRowView(symbol: "plus.circle", title: "Connect a Mac…", accessory: .chevron) { [weak self] in
            self?.forward(.connect)
        }
        computerRows.append(connectRow)
        content.addArrangedSubview(section("Computer", rows: computerRows))

        // Notifications
        let master = SettingRowView(
            symbol: "bell", title: "Notifications",
            subtitle: "Session activity on this phone",
            accessory: .toggle, toggleOn: NotificationSetting.enabled,
            toggleID: "settings-notifications-toggle"
        ) { sw, on in
            NotificationSetting.setEnabled(on)
            if on { NotificationSetting.requestAuthorization() }
            _ = sw
        }
        let finished = SettingRowView(
            symbol: "checkmark.circle", title: "Run finished", accessory: .toggle,
            toggleOn: NotificationSetting.runFinished, toggleID: "settings-notifications-finished"
        ) { _, on in NotificationSetting.setRunFinished(on) }
        let waiting = SettingRowView(
            symbol: "questionmark.bubble", title: "Waiting on your input", accessory: .toggle,
            toggleOn: NotificationSetting.waitingInput, toggleID: "settings-notifications-waiting"
        ) { _, on in NotificationSetting.setWaitingInput(on) }
        let failed = SettingRowView(
            symbol: "exclamationmark.triangle", title: "Run failed", accessory: .toggle,
            toggleOn: NotificationSetting.runFailed, toggleID: "settings-notifications-failed"
        ) { _, on in NotificationSetting.setRunFailed(on) }
        content.addArrangedSubview(section("Notifications", rows: [master, finished, waiting, failed]))

        // Appearance
        let appearanceRows = AppearanceSetting.Choice.allCases.map { choice in
            let row = SettingRowView(
                symbol: choice.symbol, title: choice.title,
                accessory: .check(AppearanceSetting.current == choice)
            ) { [weak self] in
                AppearanceSetting.set(choice)
                self?.render(keepOffset: true)
            }
            row.accessibilityIdentifier = "settings-appearance-" + choice.rawValue
            return row
        }
        content.addArrangedSubview(section("Appearance", rows: appearanceRows))

        // Sessions
        let groupRow = SettingRowView(
            symbol: "square.stack.3d.up", title: "Group by Project",
            subtitle: "Group sessions under each project",
            accessory: .toggle, toggleOn: SessionsSetting.groupByProject,
            toggleID: "settings-group-by-project"
        ) { _, on in
            SessionsSetting.setGroupByProject(on)
        }
        let archivedRow = SettingRowView(symbol: "archivebox", title: "Archived Sessions", accessory: .chevron) { [weak self] in
            guard let self else { return }
            let callback = onShowArchived
            dismiss(animated: true) { callback() }
        }
        archivedRow.accessibilityIdentifier = "settings-archived"
        content.addArrangedSubview(section("Sessions", rows: [groupRow, archivedRow]))
    }

    private func loadProviders() {
        guard !providersLoading else { return }
        providersLoading = true
        providersError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let list = try await model.providers()
                guard !Task.isCancelled else { return }
                providers = list
                providersLoaded = true
                providersLoading = false
                providersError = nil
            } catch {
                guard !Task.isCancelled else { return }
                providersLoading = false
                providersError = error.localizedDescription
            }
            if currentPage == .providers { render(keepOffset: true) }
        }
    }

    private func buildProviders() {
        let deviceRow = SettingRowView(
            symbol: "desktopcomputer", title: "Device", accessory: .label(deviceName())
        )
        let deviceCard = makeCard(rows: [deviceRow])
        content.addArrangedSubview(deviceCard)
        content.setCustomSpacing(Odin.pt(18), after: deviceCard)

        if providersLoading && !providersLoaded {
            let loading = SettingRowView(symbol: nil, title: "Loading providers…", accessory: .none, dimmed: true)
            content.addArrangedSubview(section("Agents", rows: [loading]))
            return
        }
        if let providersError, !providersLoaded {
            let errorRow = SettingRowView(
                symbol: "exclamationmark.triangle", title: "Couldn’t load providers",
                subtitle: providersError, accessory: .chevron
            ) { [weak self] in self?.loadProviders() }
            content.addArrangedSubview(section("Agents", rows: [errorRow]))
            return
        }

        // Only providers installed and active on the Mac, keeping the Mac's order. An
        // older Mac may still send the whole registry; never show its inactive entries.
        let ordered = providers.filter(\.installed)
        let rows: [UIView] = ordered.map { provider in
            let row = SettingRowView(
                image: providerIcon(provider), title: provider.name,
                subtitle: provider.detail ?? (provider.installed ? "" : "Not installed"),
                accessory: .toggleChevron, dimmed: !provider.installed,
                toggleOn: provider.enabled,
                toggleID: "provider-switch-\(provider.id)",
                switchEnabled: provider.installed,
                onToggle: { [weak self] sw, on in
                    guard let self else { return }
                    Haptics.play(.pick)
                    Task { @MainActor [weak self] in
                        do {
                            try await self?.model.setProvider(provider.id, enabled: on)
                            if let index = self?.providers.firstIndex(where: { $0.id == provider.id }) {
                                self?.providers[index].enabled = on
                            }
                        } catch {
                            sw.setOn(!on, animated: true)
                            self?.say(error)
                        }
                    }
                },
                onTap: { [weak self] in self?.push(.provider(provider.id)) }
            )
            row.accessibilityIdentifier = "provider-row-\(provider.id)"
            row.setTitleAccessibilityIdentifier("provider-row-\(provider.id)")
            return row
        }
        content.addArrangedSubview(section("Agents", rows: rows))
    }

    private func buildProviderDetail(_ id: String) {
        guard let provider = providers.first(where: { $0.id == id }) else {
            content.addArrangedSubview(section("Models", rows: [
                SettingRowView(symbol: nil, title: providersLoading ? "Loading…" : "Provider not found", accessory: .none, dimmed: true),
            ]))
            return
        }
        let models = provider.models ?? []
        if models.isEmpty {
            let message = provider.installed
                ? "No models listed yet on \(deviceName()). Open Diri on that Mac and choose a model once."
                : "\(provider.name) is not installed on \(deviceName())."
            let note = UILabel(Odin.font(Odin.body), Odin.Ink.muted)
            note.text = message
            note.numberOfLines = 0
            content.addArrangedSubview(note)
            return
        }
        let rows: [UIView] = models.map { item in
            let row = SettingRowView(
                symbol: nil, title: item.label, accessory: .toggle, dimmed: !provider.installed,
                toggleOn: item.enabled, toggleID: "provider-model-switch-\(item.id)",
                switchEnabled: provider.installed
            ) { [weak self] sw, on in
                guard let self else { return }
                Haptics.play(.pick)
                Task { @MainActor [weak self] in
                    do {
                        try await self?.model.setProviderModel(item.id, enabled: on)
                        if let pi = self?.providers.firstIndex(where: { $0.id == id }),
                           var list = self?.providers[pi].models,
                           let mi = list.firstIndex(where: { $0.id == item.id }) {
                            list[mi].enabled = on
                            self?.providers[pi].models = list
                        }
                    } catch {
                        sw.setOn(!on, animated: true)
                        self?.say(error)
                    }
                }
            }
            row.accessibilityIdentifier = "provider-model-row-\(item.id)"
            return row
        }
        content.addArrangedSubview(section("Models on \(deviceName())", rows: rows))
        let note = UILabel(Odin.font(13), Odin.Ink.muted)
        note.numberOfLines = 0
        note.text = "Changes affect new sessions on \(deviceName()). Models hidden here stop appearing in the model picker."
        content.addArrangedSubview(note)
    }

    private func providerIcon(_ provider: DiriClient.Provider) -> UIImage? {
        let key = provider.id
        let logo: OdinLogo?
        if key.hasPrefix("acp:") {
            logo = OdinLogo.forACP(key)
        } else {
            logo = OdinLogo(kind: key)
        }
        if let logo {
            return logo.image(19).withTintColor(logo.tint, renderingMode: .alwaysOriginal)
        }
        let image = UIImage(systemName: "cpu", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        return image?.withTintColor(Odin.Ink.secondary, renderingMode: .alwaysOriginal)
    }

    private func section(_ title: String, rows: [UIView]) -> UIView {
        let header = UILabel(Odin.font(13.5, .medium), Odin.Ink.muted)
        header.text = title
        let headerRow = UIStackView(arrangedSubviews: [header])
        headerRow.isLayoutMarginsRelativeArrangement = true
        headerRow.layoutMargins = UIEdgeInsets(top: 0, left: Odin.pt(14), bottom: 0, right: 0)
        let card = makeCard(rows: rows)
        let outer = UIStackView(arrangedSubviews: [headerRow, card])
        outer.axis = .vertical
        outer.spacing = Odin.pt(7)
        outer.alignment = .fill
        return outer
    }

    private func makeCard(rows: [UIView]) -> UIView {
        let card = UIView()
        card.backgroundColor = Odin.Ink.surface2
        card.layer.cornerRadius = Odin.pt(15)
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0
        stack.alignment = .fill
        for (index, row) in rows.enumerated() {
            if index > 0 { stack.addArrangedSubview(SettingsSeparator()) }
            stack.addArrangedSubview(row)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        return card
    }
}

/// Hairline between rows of a settings card, inset past the icon.
private final class SettingsSeparator: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        let line = UIView()
        line.backgroundColor = Odin.Ink.border
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Odin.pt(48)),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Odin.pt(14)),
            line.topAnchor.constraint(equalTo: topAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// One settings row matching the Zeron/Zeron-style cards: optional icon,
/// title and subtitle, with a chevron, switch, checkmark, value or status dot.
@MainActor
final class SettingRowView: UIControl {
    enum Accessory {
        case none
        case chevron
        case toggle
        case toggleChevron
        case check(Bool)
        case label(String)
        case dot(UIColor)
    }

    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)))
    private let check = UIImageView(image: UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)))
    private let valueLabel = UILabel()
    private let dot = UIView()
    private let switchView = UISwitch()
    private let accessory: Accessory
    private let dimmed: Bool
    private var onToggle: ((UISwitch, Bool) -> Void)?

    init(
        symbol: String? = nil, image: UIImage? = nil, title: String, subtitle: String? = nil,
        accessory: Accessory, dimmed: Bool = false, toggleOn: Bool = false, toggleID: String? = nil,
        switchEnabled: Bool = true,
        onToggle: ((UISwitch, Bool) -> Void)? = nil, onTap: (() -> Void)? = nil
    ) {
        self.accessory = accessory
        self.dimmed = dimmed
        super.init(frame: .zero)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        self.onToggle = onToggle
        if let onTap { onTapAction = onTap }

        if let image {
            icon.image = image
            icon.contentMode = .center
        } else if let symbol {
            icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
            icon.tintColor = dimmed ? Odin.Ink.muted : Odin.Ink.secondary
            icon.contentMode = .center
        } else {
            icon.isHidden = true
        }
        titleLabel.text = title
        titleLabel.font = Odin.font(16, .regular)
        titleLabel.textColor = dimmed ? Odin.Ink.muted : Odin.Ink.text
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.text = subtitle
        subtitleLabel.font = Odin.font(13)
        subtitleLabel.textColor = Odin.Ink.muted
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isHidden = (subtitle ?? "").isEmpty

        for part in [icon, titleLabel, subtitleLabel, chevron, check, valueLabel, dot, switchView] as [UIView] {
            part.isUserInteractionEnabled = false
            addSubview(part)
        }
        chevron.tintColor = dimmed ? Odin.Ink.muted : Odin.Ink.muted.withAlphaComponent(0.75)
        chevron.isHidden = true
        check.tintColor = Odin.Ink.link
        check.isHidden = true
        valueLabel.font = Odin.font(15)
        valueLabel.textColor = Odin.Ink.secondary
        valueLabel.textAlignment = .right
        valueLabel.isHidden = true
        dot.isHidden = true
        dot.layer.cornerRadius = 4
        switchView.isHidden = true

        switch accessory {
        case .chevron:
            chevron.isHidden = false
        case .toggle, .toggleChevron:
            if case .toggleChevron = accessory { chevron.isHidden = false }
            switchView.isHidden = false
            switchView.isOn = toggleOn
            switchView.isEnabled = switchEnabled
            switchView.onTintColor = Odin.Ink.link
            switchView.accessibilityIdentifier = toggleID
            switchView.isUserInteractionEnabled = true
            switchView.addTarget(self, action: #selector(switchChanged(_:)), for: .valueChanged)
        case let .check(selected):
            check.isHidden = !selected
        case let .label(text):
            valueLabel.isHidden = false
            valueLabel.text = text
        case let .dot(color):
            dot.isHidden = false
            dot.backgroundColor = color
        case .none:
            break
        }

        switch accessory {
        case .toggle, .toggleChevron:
            isAccessibilityElement = false
            titleLabel.isAccessibilityElement = true
            switchView.accessibilityLabel = title
        default:
            isAccessibilityElement = true
            accessibilityLabel = title
            accessibilityTraits = .button
        }
    }

    private var onTapAction: (() -> Void)?

    func setTitleAccessibilityIdentifier(_ id: String) {
        titleLabel.accessibilityIdentifier = id
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted && !dimmed ? 0.72 : 1 }
    }

    @objc private func tapped() {
        Haptics.play(.pick)
        onTapAction?()
    }

    @objc private func switchChanged(_ sender: UISwitch) {
        onToggle?(sender, sender.isOn)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Odin.pt(subtitleLabel.isHidden ? 48 : 58))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        let iconSide = Odin.pt(22)
        if !icon.isHidden {
            icon.frame = CGRect(x: Odin.pt(14), y: (h - iconSide) / 2, width: iconSide, height: iconSide)
        }
        let start = icon.isHidden ? Odin.pt(16) : icon.frame.maxX + Odin.pt(11)
        var limit = bounds.width - Odin.pt(16)
        switch accessory {
        case .chevron:
            let side = Odin.pt(14)
            chevron.frame = CGRect(x: bounds.width - Odin.pt(15) - side, y: (h - side) / 2, width: side, height: side)
            limit = chevron.frame.minX - Odin.pt(8)
        case .toggle:
            switchView.sizeToFit()
            switchView.frame.origin = CGPoint(x: bounds.width - Odin.pt(14) - switchView.bounds.width, y: (h - switchView.bounds.height) / 2)
            limit = switchView.frame.minX - Odin.pt(8)
        case .toggleChevron:
            let side = Odin.pt(14)
            chevron.frame = CGRect(x: bounds.width - Odin.pt(15) - side, y: (h - side) / 2, width: side, height: side)
            switchView.sizeToFit()
            switchView.frame.origin = CGPoint(x: chevron.frame.minX - Odin.pt(8) - switchView.bounds.width, y: (h - switchView.bounds.height) / 2)
            limit = switchView.frame.minX - Odin.pt(8)
        case let .check(selected):
            if selected {
                let side = Odin.pt(18)
                check.frame = CGRect(x: bounds.width - Odin.pt(16) - side, y: (h - side) / 2, width: side, height: side)
                limit = check.frame.minX - Odin.pt(8)
            }
        case let .label(text):
            valueLabel.text = text
            valueLabel.sizeToFit()
            let w = min(ceil(valueLabel.bounds.width), bounds.width * 0.5)
            valueLabel.frame = CGRect(x: bounds.width - Odin.pt(16) - w, y: 0, width: w, height: h)
            limit = valueLabel.frame.minX - Odin.pt(8)
        case .dot:
            dot.frame = CGRect(x: bounds.width - Odin.pt(18) - 8, y: (h - 8) / 2, width: 8, height: 8)
            limit = dot.frame.minX - Odin.pt(8)
        case .none:
            break
        }
        let titleH = ceil(titleLabel.font.lineHeight)
        let subtitleH = ceil(subtitleLabel.font.lineHeight)
        if subtitleLabel.isHidden {
            titleLabel.frame = CGRect(x: start, y: (h - titleH) / 2, width: max(0, limit - start), height: titleH)
            subtitleLabel.frame = .zero
        } else {
            let gap = Odin.pt(2)
            let top = (h - titleH - subtitleH - gap) / 2
            titleLabel.frame = CGRect(x: start, y: top, width: max(0, limit - start), height: titleH)
            subtitleLabel.frame = CGRect(x: start, y: titleLabel.frame.maxY + gap, width: max(0, limit - start), height: subtitleH)
        }
    }
}
