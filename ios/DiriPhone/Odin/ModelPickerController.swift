import UIKit

/// The Mac model picker adapted to the phone as a bottom sheet: the same logo
/// tabs with the active one named, search for the current tab, every model a
/// provider or ACP agent offers, and the chosen model's reasoning levels.
@MainActor
final class ModelPickerController: UIViewController, UITextFieldDelegate, UIGestureRecognizerDelegate {
    private struct Tab {
        enum Mark {
            case logo(OdinLogo)
            case letter(String)
        }

        var key: String
        var title: String
        var mark: Mark
        var agentID: String? // ACP base id ("acp:opencode")
        var models: [DiriClient.Model]
    }

    private static let fitDetentID = UISheetPresentationController.Detent.Identifier("diri-model-picker-fit")
    private let allModels: [DiriClient.Model]
    private let host: String?
    private weak var sheet: UISheetPresentationController?
    private let onPick: (DiriClient.Model, String?) -> Void
    private var tabs: [Tab] = []
    private var switcher: ModelTabSwitcher?
    private var tabIndex = 0
    private var query = ""
    private var chosen: DiriClient.Model?
    private var chosenEffort: String?
    private var pickedOnce = false

    private let header = UIView()
    private let heading = UILabel(Odin.font(23, .semibold), Odin.Ink.text)
    private let hostIcon = UIImageView(image: OdinIcon.monitor.image(12))
    private let hostLabel = UILabel(Odin.font(13), Odin.Ink.muted)
    private let close = OdinButton(.close, 15, label: "Close")
    private let searchBox = BorderedView()
    private let searchIcon = UIImageView(image: OdinIcon.search.image(14))
    private let searchField = UITextField()
    private var searchTopConstraint: NSLayoutConstraint!
    private var searchHeightConstraint: NSLayoutConstraint!
    private var listTopConstraint: NSLayoutConstraint!
    private let listScroll = UIScrollView()
    private let listStack = UIStackView()
    private let footerStack = UIStackView()
    private let footerLabel = UILabel(Odin.font(Odin.caption), Odin.Ink.muted)
    private let effortScroll = UIScrollView()
    private let effortStack = UIStackView()

    init(
        models: [DiriClient.Model],
        selectedID: String?,
        selectedEffort: String?,
        host: String? = nil,
        onPick: @escaping (DiriClient.Model, String?) -> Void
    ) {
        allModels = models.filter { $0.available != false }
        self.host = host?.isEmpty == false ? host : nil
        self.onPick = onPick
        super.init(nibName: nil, bundle: nil)
        chosen = allModels.first { $0.id == selectedID } ?? allModels.first
        chosenEffort = selectedEffort
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func present(from presenter: UIViewController) {
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            let fit = UISheetPresentationController.Detent.custom(identifier: Self.fitDetentID) { [weak self] context in
                self?.fittedHeight(context.maximumDetentValue) ?? context.maximumDetentValue * 0.55
            }
            sheet.detents = [fit, .large()]
            sheet.selectedDetentIdentifier = Self.fitDetentID
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 26
            self.sheet = sheet
        }
        presenter.present(self, animated: true)
    }

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { [EscapeKey.command(#selector(closeKey))] }
    @objc private func closeKey() { dismiss(animated: true) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Odin.Ink.surface1
        tabs = Self.buildTabs(allModels)
        if let chosen, let key = Self.tabKey(for: chosen) {
            tabIndex = tabs.firstIndex { $0.key == key } ?? 0
        }

        heading.text = "Model"
        heading.accessibilityTraits = .header
        hostIcon.tintColor = Odin.Ink.muted
        hostIcon.contentMode = .center
        hostIcon.isHidden = host == nil
        hostLabel.text = host
        hostLabel.isHidden = host == nil
        close.tintColor = Odin.Ink.secondary
        close.fill = Odin.Ink.active
        close.onTap = { [weak self] in self?.dismiss(animated: true) }
        close.accessibilityIdentifier = "model-picker-close"
        for part in [heading, hostIcon, hostLabel, close] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(part)
        }

        let tabSwitcher = ModelTabSwitcher(items: tabs.map {
            ModelTabSwitcher.Item(
                key: $0.key, title: $0.title, image: markImage($0.mark, size: 16), selected: false
            )
        }, selected: tabIndex, height: Odin.pt(39))
        tabSwitcher.onSelect = { [weak self] index in self?.selectTab(index) }
        tabSwitcher.translatesAutoresizingMaskIntoConstraints = false
        switcher = tabSwitcher
        view.addSubview(tabSwitcher)

        searchBox.border = Odin.Ink.border
        searchBox.backgroundColor = Odin.Ink.field
        searchBox.layer.cornerRadius = Odin.pt(11)
        searchBox.layer.cornerCurve = .continuous
        searchBox.clipsToBounds = true
        searchIcon.tintColor = Odin.Ink.muted
        searchIcon.contentMode = .center
        searchField.font = Odin.font(14.5)
        searchField.textColor = Odin.Ink.text
        searchField.tintColor = Odin.Ink.text
        searchField.autocapitalizationType = .none
        searchField.autocorrectionType = .no
        searchField.returnKeyType = .search
        searchField.clearButtonMode = .whileEditing
        searchField.delegate = self
        searchField.accessibilityIdentifier = "model-search"
        searchField.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        for part in [searchIcon, searchField] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
            searchBox.addSubview(part)
        }

        listScroll.alwaysBounceVertical = true
        listScroll.keyboardDismissMode = .interactive
        listScroll.showsVerticalScrollIndicator = false
        listStack.axis = .vertical
        listStack.spacing = Odin.pt(2)
        listScroll.addSubview(listStack)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(listSwiped(_:)))
            swipe.direction = direction
            swipe.delegate = self
            swipe.cancelsTouchesInView = false
            listScroll.addGestureRecognizer(swipe)
        }

        footerStack.axis = .vertical
        footerStack.alignment = .fill
        footerStack.spacing = Odin.pt(6)
        footerLabel.text = "Intelligence"
        effortScroll.showsHorizontalScrollIndicator = false
        effortScroll.alwaysBounceHorizontal = true
        effortStack.axis = .horizontal
        effortStack.alignment = .center
        effortStack.spacing = Odin.pt(5)
        effortScroll.addSubview(effortStack)
        footerStack.addArrangedSubview(footerLabel)
        footerStack.addArrangedSubview(effortScroll)

        for part in [header, searchBox, listScroll, footerStack] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        for part in [listStack, footerStack, effortStack] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
        }
        effortScroll.translatesAutoresizingMaskIntoConstraints = false

        let safe = view.safeAreaLayoutGuide
        searchTopConstraint = searchBox.topAnchor.constraint(equalTo: tabSwitcher.bottomAnchor, constant: Odin.pt(16))
        searchHeightConstraint = searchBox.heightAnchor.constraint(equalToConstant: Odin.pt(31))
        listTopConstraint = listScroll.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: Odin.pt(6))
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safe.topAnchor, constant: Odin.pt(18)),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Odin.pt(22)),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Odin.pt(18)),
            heading.topAnchor.constraint(equalTo: header.topAnchor),
            heading.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            hostIcon.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: Odin.pt(4)),
            hostIcon.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            hostIcon.widthAnchor.constraint(equalToConstant: Odin.pt(13)),
            hostIcon.heightAnchor.constraint(equalToConstant: Odin.pt(13)),
            hostLabel.centerYAnchor.constraint(equalTo: hostIcon.centerYAnchor),
            hostLabel.leadingAnchor.constraint(equalTo: hostIcon.trailingAnchor, constant: Odin.pt(3)),
            hostLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -Odin.pt(8)),
            hostIcon.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            close.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: Odin.pt(34)),
            close.heightAnchor.constraint(equalToConstant: Odin.pt(34)),

            tabSwitcher.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Odin.pt(12)),
            tabSwitcher.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Odin.pt(18)),
            tabSwitcher.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Odin.pt(18)),
            tabSwitcher.heightAnchor.constraint(equalToConstant: Odin.pt(39)),

            searchTopConstraint,
            searchBox.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Odin.pt(18)),
            searchBox.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Odin.pt(18)),
            searchHeightConstraint,
            searchIcon.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: Odin.pt(11)),
            searchIcon.centerYAnchor.constraint(equalTo: searchBox.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: Odin.pt(15)),
            searchIcon.heightAnchor.constraint(equalToConstant: Odin.pt(15)),
            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: Odin.pt(6)),
            searchField.trailingAnchor.constraint(equalTo: searchBox.trailingAnchor, constant: -Odin.pt(10)),
            searchField.topAnchor.constraint(equalTo: searchBox.topAnchor),
            searchField.bottomAnchor.constraint(equalTo: searchBox.bottomAnchor),

            footerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Odin.pt(22)),
            footerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Odin.pt(18)),
            footerStack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -Odin.pt(8)),
            effortScroll.heightAnchor.constraint(equalToConstant: Odin.pt(34)),
            effortStack.leadingAnchor.constraint(equalTo: effortScroll.contentLayoutGuide.leadingAnchor),
            effortStack.trailingAnchor.constraint(equalTo: effortScroll.contentLayoutGuide.trailingAnchor),
            effortStack.topAnchor.constraint(equalTo: effortScroll.contentLayoutGuide.topAnchor),
            effortStack.bottomAnchor.constraint(equalTo: effortScroll.contentLayoutGuide.bottomAnchor),
            effortStack.heightAnchor.constraint(equalTo: effortScroll.frameLayoutGuide.heightAnchor),

            listTopConstraint,
            listScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            listScroll.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -Odin.pt(4)),
            listStack.leadingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.leadingAnchor, constant: Odin.pt(14)),
            listStack.trailingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.trailingAnchor, constant: -Odin.pt(14)),
            listStack.topAnchor.constraint(equalTo: listScroll.contentLayoutGuide.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: listScroll.contentLayoutGuide.bottomAnchor),
            listStack.widthAnchor.constraint(equalTo: listScroll.frameLayoutGuide.widthAnchor, constant: -Odin.pt(28)),
        ])

        updateSearchVisibility()
        updateSearchPlaceholder()
        reloadList()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        refitSheet()
    }

    private func fittedHeight(_ maximum: CGFloat) -> CGFloat {
        let estimate = maximum * 0.55
        guard isViewLoaded, view.window != nil, listScroll.frame.minY > 0, listStack.bounds.height > 0 else {
            return estimate
        }
        let listTop = listScroll.frame.minY
        let bottomReserve: CGFloat
        if footerStack.isHidden {
            bottomReserve = view.safeAreaInsets.bottom + Odin.pt(12)
        } else {
            bottomReserve = view.bounds.height - footerStack.frame.minY
        }
        let needed = listTop + listStack.bounds.height + bottomReserve + Odin.pt(8)
        return min(maximum * 0.78, max(needed, 280))
    }

    private func refitSheet() {
        guard let sheet, view.window != nil, sheet.selectedDetentIdentifier != .large else { return }
        view.layoutIfNeeded()
        sheet.animateChanges { sheet.invalidateDetents() }
    }

    // MARK: - Tabs

    private func updateSearchPlaceholder() {
        let title = tabs.indices.contains(tabIndex) ? tabs[tabIndex].title : "models"
        let text = "Search \(title) models"
        searchField.attributedPlaceholder = NSAttributedString(
            string: text,
            attributes: [.foregroundColor: Odin.Ink.muted, .font: Odin.font(14.5)]
        )
    }

    /// Search only takes room when the current provider has more than ten
    /// models; short lists get the space instead.
    private func updateSearchVisibility() {
        let count = tabs.indices.contains(tabIndex) ? tabs[tabIndex].models.count : 0
        let show = count > 10
        searchBox.isHidden = !show
        searchTopConstraint.constant = show ? Odin.pt(16) : Odin.pt(10)
        searchHeightConstraint.constant = show ? Odin.pt(31) : 0
        listTopConstraint.constant = show ? Odin.pt(6) : 0
        if !show {
            query = ""
            searchField.text = nil
            searchField.resignFirstResponder()
        }
    }

    private func selectTab(_ index: Int, direction: Int = 0, animated: Bool = true) {
        guard index != tabIndex, tabs.indices.contains(index) else { return }
        tabIndex = index
        Haptics.play(.pick)
        switcher?.setPosition(CGFloat(index), animated: animated)
        query = ""
        searchField.text = nil
        updateSearchVisibility()
        updateSearchPlaceholder()
        reloadList()
        listScroll.setContentOffset(.zero, animated: false)
        view.layoutIfNeeded()
        if direction != 0, animated, !UIAccessibility.isReduceMotionEnabled {
            let width = listScroll.bounds.width
            listStack.transform = CGAffineTransform(translationX: CGFloat(direction) * width * 0.26, y: 0)
            listStack.alpha = 0
            UIView.animate(
                withDuration: 0.30, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.listStack.transform = .identity
                self.listStack.alpha = 1
            }
        }
        refitSheet()
    }

    @objc private func listSwiped(_ gesture: UISwipeGestureRecognizer) {
        let delta = gesture.direction == .left ? 1 : -1
        selectTab(tabIndex + delta, direction: delta)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    // MARK: - List

    private var visibleModels: [DiriClient.Model] {
        guard tabs.indices.contains(tabIndex) else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return tabs[tabIndex].models }
        return tabs[tabIndex].models.filter { model in
            model.label.localizedCaseInsensitiveContains(q)
                || model.id.localizedCaseInsensitiveContains(q)
                || (model.source?.localizedCaseInsensitiveContains(q) ?? false)
                || (model.defaultTitle?.localizedCaseInsensitiveContains(q) ?? false)
                || (model.defaultTag?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private func rowText(for model: DiriClient.Model, in tab: Tab) -> (title: String, subtitle: String?) {
        if model.isDefault == true {
            let fallbackTitle = model.id.hasSuffix(":default") || model.id == tab.agentID ? "Not selected" : model.label
            let fallbackTag = tab.agentID == nil ? "CLI default" : "Agent default"
            return (model.defaultTitle ?? fallbackTitle, model.defaultTag ?? fallbackTag)
        }
        if let base = tab.agentID {
            if model.id == base { return ("Not selected", "Agent default") }
            let source = model.source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (model.label, source.isEmpty ? nil : source)
        }
        return (model.label, nil)
    }

    private func reloadList() {
        for view in listStack.arrangedSubviews { listStack.removeArrangedSubview(view); view.removeFromSuperview() }
        let models = visibleModels
        if models.isEmpty {
            let empty = UILabel(Odin.font(Odin.body), Odin.Ink.muted)
            empty.text = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No models available" : "No models match"
            empty.textAlignment = .center
            empty.accessibilityIdentifier = "model-picker-empty"
            listStack.addArrangedSubview(empty)
        } else if tabs.indices.contains(tabIndex) {
            let tab = tabs[tabIndex]
            for model in models {
                let (title, subtitle) = rowText(for: model, in: tab)
                let row = ModelRowButton(
                    model: model, title: title, subtitle: subtitle, selected: model.id == chosen?.id
                )
                row.addAction(UIAction { [weak self] _ in self?.pick(model, effort: nil) }, for: .touchUpInside)
                listStack.addArrangedSubview(row)
                row.heightAnchor.constraint(equalToConstant: Odin.pt(subtitle == nil ? 36 : 47)).isActive = true
            }
        }
        reloadEfforts()
    }

    private func reloadEfforts() {
        for view in effortStack.arrangedSubviews { effortStack.removeArrangedSubview(view); view.removeFromSuperview() }
        guard let chosen, let efforts = chosen.efforts, efforts.count > 1 else {
            footerLabel.isHidden = true
            effortScroll.isHidden = true
            footerStack.isHidden = true
            return
        }
        footerLabel.isHidden = false
        effortScroll.isHidden = false
        footerStack.isHidden = false
        let current = chosenEffort ?? chosen.effort ?? chosen.defaultEffort ?? "medium"
        for level in efforts {
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.title = DiriClient.Model.effortLabel(level)
            config.baseForegroundColor = level == current ? Odin.Ink.text : Odin.Ink.secondary
            let font = Odin.font(13, level == current ? .medium : .regular)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = font
                return outgoing
            }
            config.contentInsets = NSDirectionalEdgeInsets(
                top: Odin.pt(5), leading: Odin.pt(11), bottom: Odin.pt(5), trailing: Odin.pt(11)
            )
            config.background.backgroundColor = level == current ? Odin.Ink.active : .clear
            config.background.cornerRadius = Odin.pt(9)
            button.configuration = config
            button.accessibilityIdentifier = "model-effort-\(level.isEmpty ? "default" : level)"
            button.addAction(UIAction { [weak self] _ in self?.pick(chosen, effort: level) }, for: .touchUpInside)
            effortStack.addArrangedSubview(button)
        }
    }

    private func pick(_ model: DiriClient.Model, effort: String?) {
        guard !pickedOnce else { return }
        pickedOnce = true
        Haptics.play(.pick)
        onPick(model, effort)
        dismiss(animated: true)
    }

    @objc private func searchChanged() {
        query = searchField.text ?? ""
        reloadList()
        listScroll.setContentOffset(.zero, animated: false)
        refitSheet()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    // MARK: - Grouping

    private static func canonicalProvider(_ provider: String) -> String {
        switch provider.lowercased() {
        case "claude", "claude-code": return "claude"
        case "codex", "openai": return "codex"
        case "gemini", "antigravity": return "gemini"
        default: return provider.lowercased()
        }
    }

    private static func tabKey(for model: DiriClient.Model) -> String? {
        let provider = model.provider.lowercased()
        if provider == "acp" {
            return model.id.split(separator: "/", maxSplits: 1).first.map(String.init) ?? model.id
        }
        return canonicalProvider(provider)
    }

    private static func buildTabs(_ models: [DiriClient.Model]) -> [Tab] {
        var tabs: [Tab] = []
        func append(_ key: String, _ title: String, _ mark: Tab.Mark, agent: String? = nil, _ matching: [DiriClient.Model]) {
            guard !matching.isEmpty else { return }
            tabs.append(Tab(key: key, title: title, mark: mark, agentID: agent, models: matching))
        }
        let builtins: [(String, String, OdinLogo)] = [
            ("claude", "Claude", .claude),
            ("codex", "Codex", .openAI),
            ("gemini", "Antigravity", .antigravity),
        ]
        for (key, title, logo) in builtins {
            append(key, title, .logo(logo), models.filter { canonicalProvider($0.provider) == key })
        }

        var acpOrder: [String] = []
        var acpModels: [String: [DiriClient.Model]] = [:]
        for model in models where model.provider.lowercased() == "acp" {
            let base = model.id.split(separator: "/", maxSplits: 1).first.map(String.init) ?? model.id
            if acpModels[base] == nil { acpOrder.append(base) }
            acpModels[base, default: []].append(model)
        }
        for base in acpOrder {
            let list = acpModels[base] ?? []
            let defaults = list.filter { $0.id == base }
            let rest = list.filter { $0.id != base }
            let ordered = defaults + rest
            let title = defaults.first?.label ?? list.first?.label ?? base
            let logo = OdinLogo.forACP(base)
            let mark: Tab.Mark = logo.map { .logo($0) } ?? .letter(String(title.prefix(1)).uppercased())
            append(base, title, mark, agent: base, ordered)
        }

        var otherOrder: [String] = []
        var otherModels: [String: [DiriClient.Model]] = [:]
        let known: Set<String> = ["claude", "codex", "gemini", "acp"]
        for model in models {
            let key = canonicalProvider(model.provider)
            guard !known.contains(key) else { continue }
            if otherModels[key] == nil { otherOrder.append(key) }
            otherModels[key, default: []].append(model)
        }
        for key in otherOrder {
            let list = otherModels[key] ?? []
            append(key, list.first?.provider.capitalized ?? key.capitalized, .letter(String(key.prefix(1)).uppercased()), list)
        }
        return tabs
    }

    private func markImage(_ mark: Tab.Mark, size: CGFloat) -> UIImage {
        switch mark {
        case let .logo(logo):
            return logo.image(size).withTintColor(logo.tint, renderingMode: .alwaysOriginal)
        case let .letter(text):
            let side = Odin.pt(size)
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: side * 0.86, weight: .semibold),
                    .foregroundColor: Odin.Ink.secondary.resolvedColor(with: traitCollection),
                    .paragraphStyle: paragraph,
                ]
                let string = text as NSString
                let box = string.boundingRect(
                    with: CGSize(width: side, height: side), options: [.usesLineFragmentOrigin],
                    attributes: attributes, context: nil
                )
                string.draw(
                    in: CGRect(x: 0, y: (side - box.height) / 2, width: side, height: box.height),
                    withAttributes: attributes
                )
            }
            return image.withRenderingMode(.alwaysOriginal)
        }
    }
}

/// One model row. A UIButton so VoiceOver and UI tests see each model as a button.
@MainActor
private final class ModelRowButton: UIButton {
    private let name = UILabel()
    private let detail = UILabel()
    private let check = UIImageView(image: OdinIcon.check.image(12))
    private let selectedRow: Bool

    init(model: DiriClient.Model, title: String, subtitle: String?, selected: Bool) {
        selectedRow = selected
        super.init(frame: .zero)
        accessibilityLabel = model.isDefault == true
            ? [title, subtitle].compactMap { $0 }.joined(separator: ", ")
            : model.label
        accessibilityIdentifier = "model-row-" + model.id
        accessibilityTraits = selected ? [.button, .selected] : .button
        layer.cornerRadius = Odin.pt(12)
        layer.cornerCurve = .continuous
        backgroundColor = selected ? Odin.Ink.active : .clear
        for view in [name, detail, check] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        name.text = title
        name.font = Odin.font(Odin.row + 1.5, selected ? .medium : .regular)
        name.textColor = Odin.Ink.text
        name.lineBreakMode = .byTruncatingTail
        detail.text = subtitle
        detail.font = Odin.font(Odin.caption)
        detail.textColor = Odin.Ink.muted
        detail.lineBreakMode = .byTruncatingTail
        detail.isHidden = subtitle == nil
        check.tintColor = Odin.Ink.text
        check.contentMode = .center
        check.isHidden = !selected
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(
                withDuration: isHighlighted ? 0.06 : 0.26, delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.backgroundColor = self.isHighlighted ? Odin.Ink.hover : (self.selectedRow ? Odin.Ink.active : .clear)
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        let checkSide = Odin.pt(16)
        check.frame = CGRect(x: bounds.width - Odin.pt(12) - checkSide, y: (h - checkSide) / 2, width: checkSide, height: checkSide)
        let end = (selectedRow ? check.frame.minX : bounds.width - Odin.pt(12)) - Odin.pt(8)
        let start = Odin.pt(14)
        let width = max(0, end - start)
        if detail.isHidden {
            name.frame = CGRect(x: start, y: 0, width: width, height: h)
        } else {
            let titleH = ceil(name.font.lineHeight), detailH = ceil(detail.font.lineHeight)
            let gap: CGFloat = 1
            let top = (h - titleH - detailH - gap) / 2
            name.frame = CGRect(x: start, y: top, width: width, height: titleH)
            detail.frame = CGRect(x: start, y: name.frame.maxY + gap, width: width, height: detailH)
        }
    }
}

/// The Mac picker's tab bar on a phone: the active provider shows its logo and
/// name in a sliding pill; the other providers show their logos. Segments fill
/// the bar evenly and rebalance as providers are added; past what fits, the
/// bar scrolls to keep the active one in view. Adapted from Zeron's provider
/// switcher (MIT).
@MainActor
final class ModelTabSwitcher: UIView, UIScrollViewDelegate {
    struct Item {
        var key: String
        var title: String
        var image: UIImage?
        var selected: Bool
    }

    var onSelect: ((Int) -> Void)?

    private let height: CGFloat
    private let inset: CGFloat = 3
    private let fade: CGFloat = 30
    private let clip = UIView()
    private let scroller = UIScrollView()
    private let edges = CAGradientLayer()
    private let thumb = UIView()
    private var segments: [Segment] = []
    private var position: CGFloat = 0

    init(items: [Item], selected: Int, height: CGFloat) {
        self.height = height
        super.init(frame: .zero)
        backgroundColor = Odin.Ink.surface2
        layer.cornerRadius = height / 2
        layer.cornerCurve = .continuous
        layer.borderWidth = 1 / UIScreen.main.scale * 2
        clipsToBounds = true
        clip.layer.cornerRadius = height / 2
        clip.layer.cornerCurve = .continuous
        clip.clipsToBounds = true
        addSubview(clip)
        scroller.showsHorizontalScrollIndicator = false
        scroller.alwaysBounceHorizontal = false
        scroller.scrollsToTop = false
        scroller.contentInsetAdjustmentBehavior = .never
        scroller.delegate = self
        clip.addSubview(scroller)
        thumb.backgroundColor = Odin.Ink.active
        thumb.layer.cornerCurve = .continuous
        thumb.layer.shadowColor = UIColor.black.cgColor
        thumb.layer.shadowOffset = CGSize(width: 0, height: 1)
        thumb.layer.shadowRadius = 5
        scroller.addSubview(thumb)
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        for (ix, item) in items.enumerated() {
            let segment = Segment(key: item.key, title: item.title, image: item.image, height: height)
            segment.addAction(UIAction { [weak self] _ in self?.onSelect?(ix) }, for: .touchUpInside)
            segments.append(segment)
            scroller.addSubview(segment)
        }
        selectedIndex = min(max(selected, 0), max(0, items.count - 1))
        position = CGFloat(selectedIndex)
        if selectedIndex < segments.count { segments[selectedIndex].emphasis = 1 }
        updateAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ModelTabSwitcher, _) in
            self.updateAppearance()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var selectedIndex: Int = 0

    private func updateAppearance() {
        layer.borderColor = Odin.Ink.border.resolvedColor(with: traitCollection).cgColor
        thumb.layer.shadowOpacity = traitCollection.userInterfaceStyle == .dark ? 0 : 0.10
    }

    func setPosition(_ position: CGFloat, animated: Bool) {
        self.position = position
        let target = min(max(Int(position.rounded()), 0), max(0, segments.count - 1))
        selectedIndex = target
        for (i, segment) in segments.enumerated() { segment.emphasis = i == target ? 1 : 0 }
        let apply = {
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            apply()
            return
        }
        UIView.animate(
            withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
            options: [.allowUserInteraction, .beginFromCurrentState], animations: apply
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !segments.isEmpty, bounds.width > 0 else { return }
        clip.frame = bounds
        scroller.frame = bounds
        let frames = segmentFrames(selected: selectedIndex)
        let compact = isCompact
        for (k, segment) in segments.enumerated() {
            let frame = frames[k]
            segment.bounds = CGRect(origin: .zero, size: frame.size)
            segment.center = CGPoint(x: frame.midX, y: frame.midY)
            segment.nameVisibility = compact ? (k == selectedIndex ? 1 : 0) : 1
            segment.emphasis = k == selectedIndex ? 1 : 0
            segment.setNeedsLayout()
        }
        if frames.indices.contains(selectedIndex) {
            thumb.frame = frames[selectedIndex]
        }
        thumb.layer.cornerRadius = thumb.bounds.height / 2
        let content = max(bounds.width, (segments.last?.frame.maxX ?? 0) + inset)
        scroller.contentSize = CGSize(width: content, height: bounds.height)
        let maxOffset = content - bounds.width
        if maxOffset > 0 {
            let center = thumb.frame.midX - scroller.contentInset.left
            scroller.contentOffset.x = min(max(center - bounds.width / 2, 0), maxOffset)
        } else {
            scroller.contentOffset.x = 0
        }
        updateEdges()
    }

    private func updateEdges() {
        let maxOffset = scroller.contentSize.width - bounds.width
        guard maxOffset > 0.5, bounds.width > 0 else {
            clip.layer.mask = nil
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let x = scroller.contentOffset.x
        let f = fade / bounds.width
        let start: UIColor = x > 0.5 ? .clear : .black
        let end: UIColor = x < maxOffset - 0.5 ? .clear : .black
        edges.frame = clip.bounds
        edges.colors = [start.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, end.cgColor]
        edges.locations = [0, NSNumber(value: Double(f)), NSNumber(value: Double(1 - f)), 1]
        clip.layer.mask = edges
        CATransaction.commit()
    }

    private var available: CGFloat { bounds.width - inset * 2 }

    private var isCompact: Bool {
        let sum = segments.map(\.naturalWidth).reduce(0, +)
        return sum > available || (segments.map(\.naturalWidth).max() ?? 0) * CGFloat(segments.count) > available
    }

    /// Segments fill the whole bar. With room for every name they share the
    /// width evenly; in compact form the active one takes its natural width,
    /// the rest share the remaining space equally (with a floor so they stay
    /// tappable, scrolling only once even the floor no longer fits).
    private func segmentFrames(selected: Int) -> [CGRect] {
        let n = CGFloat(segments.count)
        let natural = segments.map(\.naturalWidth)
        var widths: [CGFloat]
        if let maxNatural = natural.max(), maxNatural * n <= available {
            widths = Array(repeating: available / n, count: segments.count)
        } else if natural.reduce(0, +) <= available {
            let extra = (available - natural.reduce(0, +)) / n
            widths = natural.map { $0 + extra }
        } else {
            let logoSlot = min(Odin.pt(32), 46)
            widths = segments.indices.map { $0 == selected ? max(natural[$0], logoSlot) : logoSlot }
            let total = widths.reduce(0, +)
            if total <= available {
                let extra = (available - total) / n
                widths = widths.map { $0 + extra }
            }
        }
        var x = inset
        return widths.map { w in
            defer { x += w }
            return CGRect(x: x, y: inset, width: w, height: bounds.height - inset * 2)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateEdges() }

    private final class Segment: UIControl {
        private static let logoSize: CGFloat = 17
        private static let gap: CGFloat = 7
        var nameVisibility: CGFloat = 1
        var emphasis: CGFloat = 0
        private let icon = UIImageView()
        private let muted = UILabel()
        private let full = UILabel()
        private let nameWidth: CGFloat

        init(key: String, title: String, image: UIImage?, height: CGFloat) {
            for label in [muted, full] {
                label.text = title
                label.font = Odin.font(13.5, .medium)
            }
            muted.textColor = Odin.Ink.secondary
            full.textColor = Odin.Ink.text
            nameWidth = ceil(full.intrinsicContentSize.width)
            super.init(frame: .zero)
            icon.image = image
            icon.contentMode = .scaleAspectFit
            for view in [icon, muted, full] as [UIView] {
                view.isUserInteractionEnabled = false
                addSubview(view)
            }
            clipsToBounds = true
            isAccessibilityElement = true
            accessibilityLabel = title
            accessibilityIdentifier = "model-tab-" + key
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        var naturalWidth: CGFloat {
            let logo = Odin.pt(Self.logoSize)
            return Odin.pt(10) + logo + Odin.pt(6) + nameWidth + Odin.pt(12)
        }

        override var accessibilityTraits: UIAccessibilityTraits {
            get { emphasis > 0.5 ? [.button, .selected] : .button }
            set {}
        }

        override var isHighlighted: Bool {
            didSet {
                UIView.animate(withDuration: isHighlighted ? 0.08 : 0.24) {
                    self.icon.alpha = self.isHighlighted ? 0.45 : self.iconAlpha
                    self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.96, y: 0.96) : .identity
                }
            }
        }

        private var iconAlpha: CGFloat { 0.55 + 0.45 * emphasis }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = bounds.size
            let logo = Odin.pt(Self.logoSize), gap = Odin.pt(Self.gap)
            let content = logo + (gap + nameWidth) * nameVisibility
            let x0 = ((size.width - content) / 2).rounded()
            icon.frame = CGRect(
                x: x0, y: ((size.height - logo) / 2).rounded(), width: logo, height: logo
            )
            icon.alpha = isHighlighted ? 0.45 : iconAlpha
            let h = ceil(full.font.lineHeight)
            let name = CGRect(
                x: x0 + logo + gap, y: ((size.height - h) / 2).rounded(), width: nameWidth, height: h
            )
            muted.frame = name
            full.frame = name
            muted.alpha = nameVisibility * (1 - emphasis)
            full.alpha = nameVisibility * emphasis
        }
    }
}
