import AppKit

/// Sidebar and detail view for adding, selecting, editing, and removing configured shares.
@MainActor
final class ShareListViewController: NSSplitViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let viewModel: AppViewModel
    private var observerID: UUID?

    private var selectedShareID: UUID?
    private var draftNewShare: ShareConfig?
    private var draftAdoption: ActiveMountCandidate?
    private var operationError: String?

    private let sidebarVC: ShareSidebarViewController
    private let detailContainerVC = DetailContainerViewController()
    private var currentDetailKey: String?

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self.sidebarVC = ShareSidebarViewController(viewModel: viewModel)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observerID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(observerID)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        sidebarVC.tableView.dataSource = self
        sidebarVC.tableView.delegate = self
        sidebarVC.onAddClicked = { [weak self] in
            self?.startNewShareDraft()
        }
        sidebarVC.onAdoptClicked = { [weak self] in
            self?.presentAdoptionSheet()
        }
        sidebarVC.onRemoveClicked = { [weak self] in
            self?.requestDeleteSelectedShare()
        }

        let sidebarItem = NSSplitViewItem(viewController: sidebarVC)
        sidebarItem.minimumThickness = 210
        sidebarItem.maximumThickness = 265
        sidebarItem.canCollapse = false

        let detailItem = NSSplitViewItem(viewController: detailContainerVC)
        detailItem.minimumThickness = 450

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)

        if selectedShareID == nil && draftNewShare == nil && draftAdoption == nil {
            selectedShareID = viewModel.shares.first?.id
        }
        syncUI()

        observerID = viewModel.addObserver { [weak self] in
            self?.handleSharesUpdated()
        }
    }

    private func handleSharesUpdated() {
        let ids = viewModel.shares.map(\.id)
        if let selectedShareID, !ids.contains(selectedShareID) {
            self.selectedShareID = ids.first
        } else if selectedShareID == nil && draftNewShare == nil && draftAdoption == nil {
            self.selectedShareID = ids.first
        }
        syncUI()
    }

    private var selectedShare: ShareConfig? {
        guard let selectedShareID else { return nil }
        return viewModel.shares.first { $0.id == selectedShareID }
    }

    private func syncUI() {
        sidebarVC.tableView.reloadData()

        if draftNewShare == nil,
           draftAdoption == nil,
           let selectedShareID,
           let row = viewModel.shares.firstIndex(where: { $0.id == selectedShareID }) {
            if sidebarVC.tableView.selectedRow != row {
                sidebarVC.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            sidebarVC.tableView.deselectAll(nil)
        }

        sidebarVC.removeButton.isEnabled = (selectedShare != nil || draftNewShare != nil || draftAdoption != nil)
        sidebarVC.setOperationError(operationError)

        updateDetailController()
    }

    private func updateDetailController() {
        if let draftAdoption, let suggestedConfig = draftAdoption.suggestedConfig {
            let key = "adopt:\(suggestedConfig.id.uuidString)"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let editor = ShareEditorViewController(
                viewModel: viewModel,
                share: suggestedConfig,
                isNewShare: true,
                adoptionMountPoint: draftAdoption.mountPoint,
                adoptedUsesAppleIDAuth: draftAdoption.usesAppleIDAuth,
                onSaved: { [weak self] savedID in
                    self?.draftAdoption = nil
                    self?.selectedShareID = savedID
                    self?.syncUI()
                },
                onCancelNew: { [weak self] in
                    guard let self else { return }
                    self.draftAdoption = nil
                    self.selectedShareID = self.viewModel.shares.first?.id
                    self.syncUI()
                }
            )
            detailContainerVC.setContentController(editor)
        } else if let draft = draftNewShare {
            let key = "new:\(draft.id.uuidString)"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let editor = ShareEditorViewController(
                viewModel: viewModel,
                share: draft,
                isNewShare: true,
                onSaved: { [weak self] savedID in
                    self?.draftNewShare = nil
                    self?.selectedShareID = savedID
                    self?.syncUI()
                },
                onCancelNew: { [weak self] in
                    guard let self else { return }
                    self.draftNewShare = nil
                    self.selectedShareID = self.viewModel.shares.first?.id
                    self.syncUI()
                }
            )
            detailContainerVC.setContentController(editor)
        } else if let selectedShare {
            let key = "edit:\(selectedShare.id.uuidString)"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let editor = ShareEditorViewController(
                viewModel: viewModel,
                share: selectedShare,
                isNewShare: false,
                onSaved: { [weak self] savedID in
                    self?.selectedShareID = savedID
                    self?.syncUI()
                },
                onCancelNew: nil
            )
            detailContainerVC.setContentController(editor)
        } else {
            let key = "empty"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let emptyVC = EmptyShareDetailViewController(
                onAdd: { [weak self] in
                    self?.startNewShareDraft()
                },
                onAdopt: { [weak self] in
                    self?.presentAdoptionSheet()
                }
            )
            detailContainerVC.setContentController(emptyVC)
        }
    }

    private func startNewShareDraft() {
        operationError = nil
        draftAdoption = nil
        draftNewShare = ShareConfig(displayName: String(localized: "New Share"))
        syncUI()
    }

    private func startAdoption(candidate: ActiveMountCandidate) {
        guard candidate.isAdoptable else { return }
        operationError = nil
        draftNewShare = nil
        draftAdoption = candidate
        syncUI()
    }

    private func presentAdoptionSheet() {
        let sheet = AdoptMountSheetViewController(viewModel: viewModel) { [weak self] candidate in
            self?.startAdoption(candidate: candidate)
        }
        presentAsSheet(sheet)
    }

    private func requestDeleteSelectedShare() {
        if draftNewShare != nil || draftAdoption != nil {
            draftNewShare = nil
            draftAdoption = nil
            selectedShareID = viewModel.shares.first?.id
            syncUI()
            return
        }
        guard let share = selectedShare else { return }

        let alert = NSAlert()
        alert.messageText = String(localized: "Delete Share?")
        alert.informativeText = String(
            localized: "“\(share.effectiveDisplayName)” will be disconnected and removed from ShareKeeper, including its saved password."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        guard let window = view.window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.viewModel.deleteShare(share)
                self.operationError = result.errorMessage
                self.syncUI()
            }
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        viewModel.shares.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard viewModel.shares.indices.contains(row) else { return nil }
        let share = viewModel.shares[row]
        let status = viewModel.status(for: share)

        let id = NSUserInterfaceItemIdentifier("ShareSidebarCell")
        let cell: ShareSidebarCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? ShareSidebarCellView {
            cell = reused
        } else {
            cell = ShareSidebarCellView()
            cell.identifier = id
        }
        cell.configure(share: share, status: status)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebarVC.tableView.selectedRow
        guard row >= 0, viewModel.shares.indices.contains(row) else { return }
        let clickedID = viewModel.shares[row].id
        if draftNewShare != nil || draftAdoption != nil || selectedShareID != clickedID {
            draftNewShare = nil
            draftAdoption = nil
            selectedShareID = clickedID
            operationError = nil
            updateDetailController()
            sidebarVC.removeButton.isEnabled = true
            sidebarVC.setOperationError(nil)
        }
    }
}

@MainActor
private final class ShareSidebarViewController: NSViewController {
    let tableView = NSTableView()
    let addButton = NSButton()
    let removeButton = NSButton()
    let adoptButton = NSButton()
    var onAddClicked: (() -> Void)?
    var onRemoveClicked: (() -> Void)?
    var onAdoptClicked: (() -> Void)?

    private let viewModel: AppViewModel
    private let errorLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .statusError
    )

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ShareColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = 38

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.setContentHuggingPriority(.defaultLow - 1, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let divider = AppKitUI.makeSeparator()

        addButton.image = AppKitUI.makeSymbolImage(named: "plus", pointSize: 12)
        addButton.isBordered = false
        addButton.toolTip = String(localized: "Add Share")
        addButton.setAccessibilityLabel(String(localized: "Add Share"))
        addButton.target = self
        addButton.action = #selector(addClicked)
        addButton.translatesAutoresizingMaskIntoConstraints = false

        removeButton.image = AppKitUI.makeSymbolImage(named: "minus", pointSize: 12)
        removeButton.isBordered = false
        removeButton.toolTip = String(localized: "Remove Selected Share")
        removeButton.setAccessibilityLabel(String(localized: "Remove Selected Share"))
        removeButton.target = self
        removeButton.action = #selector(removeClicked)
        removeButton.translatesAutoresizingMaskIntoConstraints = false

        adoptButton.title = String(localized: "Adopt…")
        adoptButton.bezelStyle = .rounded
        adoptButton.controlSize = .small
        adoptButton.toolTip = String(localized: "Adopt an Active Network Mount")
        adoptButton.setAccessibilityLabel(String(localized: "Adopt an Active Network Mount"))
        adoptButton.target = self
        adoptButton.action = #selector(adoptClicked)
        adoptButton.translatesAutoresizingMaskIntoConstraints = false

        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(addButton)
        toolbar.addSubview(removeButton)
        toolbar.addSubview(adoptButton)

        NSLayoutConstraint.activate([
            addButton.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 8),
            addButton.topAnchor.constraint(equalTo: toolbar.topAnchor, constant: 6),
            addButton.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: -6),
            addButton.widthAnchor.constraint(equalToConstant: 24),
            addButton.heightAnchor.constraint(equalToConstant: 22),

            removeButton.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 4),
            removeButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 24),
            removeButton.heightAnchor.constraint(equalToConstant: 22),

            adoptButton.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -8),
            adoptButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            adoptButton.leadingAnchor.constraint(greaterThanOrEqualTo: removeButton.trailingAnchor, constant: 8)
        ])

        errorLabel.isHidden = true

        let stack = NSStackView(views: [scrollView, divider, toolbar, errorLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            toolbar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 8),
            errorLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8)
        ])

        self.view = root
    }

    func setOperationError(_ message: String?) {
        if let message, !message.isEmpty {
            errorLabel.stringValue = message
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }
    }

    @objc private func addClicked() {
        onAddClicked?()
    }

    @objc private func removeClicked() {
        onRemoveClicked?()
    }

    @objc private func adoptClicked() {
        onAdoptClicked?()
    }
}

@MainActor
private final class ShareSidebarCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let nameLabel = AppKitUI.makeLabel("", singleLine: true)
    private let badgeView = ProtocolBadgeView()
    private let summaryLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: 10),
        color: .secondaryLabelColor,
        singleLine: true
    )
    private var statusTint: NSColor = .secondaryLabelColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            updateSelectionAppearance()
        }
    }

    private func setup() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setAccessibilityHidden(true)

        let topLine = NSStackView(views: [nameLabel, badgeView])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.spacing = 5
        topLine.translatesAutoresizingMaskIntoConstraints = false

        let textColumn = NSStackView(views: [topLine, summaryLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 1
        textColumn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textColumn)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),

            textColumn.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            textColumn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            textColumn.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(share: ShareConfig, status: MountStatus) {
        statusTint = status.tint
        iconView.image = AppKitUI.makeSymbolImage(named: status.symbolName, pointSize: 11)
        nameLabel.stringValue = share.effectiveDisplayName
        badgeView.configure(protocolType: share.protocolType)
        summaryLabel.stringValue = share.destinationSummary
        updateSelectionAppearance()
    }

    private func updateSelectionAppearance() {
        let isEmphasized = backgroundStyle == .emphasized
        iconView.contentTintColor = isEmphasized ? .alternateSelectedControlTextColor : statusTint
        badgeView.isEmphasized = isEmphasized
    }
}

@MainActor
private final class DetailContainerViewController: NSViewController {
    private var currentChild: NSViewController?

    override func loadView() {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        self.view = view
    }

    func setContentController(_ controller: NSViewController) {
        if let currentChild {
            currentChild.view.removeFromSuperview()
            currentChild.removeFromParent()
        }
        currentChild = controller
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }
}

@MainActor
private final class EmptyShareDetailViewController: NSViewController {
    private let onAdd: () -> Void
    private let onAdopt: () -> Void

    init(onAdd: @escaping () -> Void, onAdopt: @escaping () -> Void) {
        self.onAdd = onAdd
        self.onAdopt = onAdopt
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.plus", pointSize: 32)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        let title = AppKitUI.makeLabel(
            String(localized: "Select or Add a Network Share"),
            font: .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold),
            singleLine: true
        )

        let subtitle = AppKitUI.makeLabel(
            String(localized: "Configured SMB, FTP, NFS, and WebDAV shares are kept mounted automatically across drops, sleep/wake cycles, and network switches."),
            color: .secondaryLabelColor
        )
        subtitle.alignment = .center

        let addButton = NSButton(
            title: String(localized: "Add Share"),
            target: self,
            action: #selector(addClicked)
        )
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"
        addButton.translatesAutoresizingMaskIntoConstraints = false

        let adoptButton = NSButton(
            title: String(localized: "Adopt Active Mount…"),
            target: self,
            action: #selector(adoptClicked)
        )
        adoptButton.bezelStyle = .rounded
        adoptButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonRow = NSStackView(views: [addButton, adoptButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, title, subtitle, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20)
        ])

        self.view = root
    }

    @objc private func addClicked() {
        onAdd()
    }

    @objc private func adoptClicked() {
        onAdopt()
    }
}
