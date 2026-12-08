import AppKit

/// Sidebar and detail view for managing configured shares and adopting active
/// network mounts inline without leaving the main Shares page.
@MainActor
final class ShareListViewController: NSSplitViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum SidebarRow {
        case sectionHeader(title: String, isFirstSection: Bool)
        case configuredShare(ShareConfig)
        case adoptCandidate(ActiveMountCandidate)
    }

    private let viewModel: AppViewModel
    private var observerID: UUID?
    private var workspaceTask: Task<Void, Never>?
    private var activeMountsTask: Task<Void, Never>?

    private var selectedShareID: UUID?
    private var draftNewShare: ShareConfig?
    private var draftAdoption: ActiveMountCandidate?
    private var selectedIneligibleCandidate: ActiveMountCandidate?
    private var operationError: String?

    private var sidebarCandidates: [ActiveMountCandidate] = []
    private var sidebarRows: [SidebarRow] = []
    private var isUpdatingSelectionProgrammatically = false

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
        workspaceTask?.cancel()
        activeMountsTask?.cancel()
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
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        sidebarVC.tableView.menu = contextMenu
        sidebarVC.onAddClicked = { [weak self] in
            self?.startNewShareDraft()
        }
        sidebarVC.onRemoveClicked = { [weak self] in
            self?.requestDeleteSelectedShare()
        }
        sidebarVC.onRefreshClicked = { [weak self] in
            self?.reloadActiveMounts()
        }

        let sidebarItem = NSSplitViewItem(viewController: sidebarVC)
        sidebarItem.minimumThickness = 215
        sidebarItem.maximumThickness = 275
        sidebarItem.canCollapse = false

        let detailItem = NSSplitViewItem(viewController: detailContainerVC)
        detailItem.minimumThickness = 450

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)

        if selectedShareID == nil && draftNewShare == nil && draftAdoption == nil && selectedIneligibleCandidate == nil {
            selectedShareID = viewModel.shares.first?.id
        }
        rebuildSidebarRows()
        syncUI()
        reloadActiveMounts()
        observeMountChanges()

        observerID = viewModel.addObserver { [weak self] in
            self?.handleSharesUpdated()
        }
    }

    private func observeMountChanges() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for await _ in center.notifications(named: NSWorkspace.didMountNotification) {
                        guard !Task.isCancelled else { break }
                        await MainActor.run {
                            self?.reloadActiveMounts()
                        }
                    }
                }
                group.addTask { [weak self] in
                    for await _ in center.notifications(named: NSWorkspace.didUnmountNotification) {
                        guard !Task.isCancelled else { break }
                        await MainActor.run {
                            self?.reloadActiveMounts()
                        }
                    }
                }
            }
        }
    }

    private func reloadActiveMounts() {
        activeMountsTask?.cancel()
        sidebarVC.setRefreshing(true)
        activeMountsTask = Task { [weak self] in
            guard let self else { return }
            let discovered = await self.viewModel.discoverActiveMountCandidates()
            guard !Task.isCancelled else { return }

            let unconfigured = discovered.filter { candidate in
                if case .alreadyConfigured = candidate.ineligibilityReason {
                    return false
                }
                return true
            }

            self.sidebarCandidates = unconfigured
            self.sidebarVC.setRefreshing(false)

            if let selectedIneligible = self.selectedIneligibleCandidate {
                if let updated = unconfigured.first(where: { $0.id == selectedIneligible.id }) {
                    if updated.isAdoptable {
                        self.selectedIneligibleCandidate = nil
                        self.draftAdoption = updated
                    } else {
                        self.selectedIneligibleCandidate = updated
                    }
                } else {
                    self.selectedIneligibleCandidate = nil
                    if self.selectedShareID == nil && self.draftNewShare == nil && self.draftAdoption == nil {
                        self.selectedShareID = self.viewModel.shares.first?.id
                    }
                }
            }

            self.rebuildSidebarRows()
            self.syncUI()
        }
    }

    private func handleSharesUpdated() {
        let ids = viewModel.shares.map(\.id)
        if let selectedShareID, !ids.contains(selectedShareID) {
            self.selectedShareID = ids.first
        } else if selectedShareID == nil && draftNewShare == nil && draftAdoption == nil && selectedIneligibleCandidate == nil {
            self.selectedShareID = ids.first
        }
        rebuildSidebarRows()
        syncUI()
        reloadActiveMounts()
    }

    private var selectedShare: ShareConfig? {
        guard let selectedShareID else { return nil }
        return viewModel.shares.first { $0.id == selectedShareID }
    }

    private func rebuildSidebarRows() {
        var rows: [SidebarRow] = []
        let shares = viewModel.shares

        if !shares.isEmpty {
            if !sidebarCandidates.isEmpty {
                rows.append(.sectionHeader(title: String(localized: "Configured Shares"), isFirstSection: true))
            }
            for share in shares {
                rows.append(.configuredShare(share))
            }
        }

        if !sidebarCandidates.isEmpty {
            rows.append(
                .sectionHeader(
                    title: String(localized: "Available to Adopt"),
                    isFirstSection: shares.isEmpty
                )
            )
            for candidate in sidebarCandidates {
                rows.append(.adoptCandidate(candidate))
            }
        }

        sidebarRows = rows
    }

    private func syncUI() {
        isUpdatingSelectionProgrammatically = true
        sidebarVC.tableView.reloadData()
        syncSidebarSelection()
        isUpdatingSelectionProgrammatically = false

        sidebarVC.removeButton.isEnabled = (selectedShare != nil || draftNewShare != nil)
        sidebarVC.setOperationError(operationError)

        updateDetailController()
    }

    private func syncSidebarSelection() {
        let targetRow: Int?
        if draftNewShare != nil {
            targetRow = nil
        } else if let draftAdoption {
            targetRow = sidebarRows.firstIndex { row in
                if case let .adoptCandidate(candidate) = row {
                    return candidate.id == draftAdoption.id
                }
                return false
            }
        } else if let selectedIneligibleCandidate {
            targetRow = sidebarRows.firstIndex { row in
                if case let .adoptCandidate(candidate) = row {
                    return candidate.id == selectedIneligibleCandidate.id
                }
                return false
            }
        } else if let selectedShareID {
            targetRow = sidebarRows.firstIndex { row in
                if case let .configuredShare(share) = row {
                    return share.id == selectedShareID
                }
                return false
            }
        } else {
            targetRow = nil
        }

        if let targetRow {
            if sidebarVC.tableView.selectedRow != targetRow {
                sidebarVC.tableView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
            }
        } else {
            sidebarVC.tableView.deselectAll(nil)
        }
    }

    private func updateDetailController() {
        if let draftAdoption, let suggestedConfig = draftAdoption.suggestedConfig {
            let key = "adopt:\(draftAdoption.id)"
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
                    self?.rebuildSidebarRows()
                    self?.syncUI()
                },
                onCancelNew: { [weak self] in
                    guard let self else { return }
                    self.draftAdoption = nil
                    self.selectedShareID = self.viewModel.shares.first?.id
                    self.rebuildSidebarRows()
                    self.syncUI()
                }
            )
            detailContainerVC.setContentController(editor)
        } else if let selectedIneligibleCandidate {
            let key = "ineligible:\(selectedIneligibleCandidate.id):\(selectedIneligibleCandidate.ineligibilityReason?.shortBadge ?? "")"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let detailVC = IneligibleMountDetailViewController(
                candidate: selectedIneligibleCandidate,
                onRefresh: { [weak self] in
                    self?.reloadActiveMounts()
                },
                onAddManually: { [weak self] in
                    self?.startManualShareFromIneligible(selectedIneligibleCandidate)
                }
            )
            detailContainerVC.setContentController(detailVC)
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
                    self?.rebuildSidebarRows()
                    self?.syncUI()
                },
                onCancelNew: { [weak self] in
                    guard let self else { return }
                    self.draftNewShare = nil
                    self.selectedShareID = self.viewModel.shares.first?.id
                    self.rebuildSidebarRows()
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
                    self?.rebuildSidebarRows()
                    self?.syncUI()
                },
                onCancelNew: nil
            )
            detailContainerVC.setContentController(editor)
        } else {
            let hasAdoptable = sidebarCandidates.contains(where: \.isAdoptable)
            let key = "empty:\(hasAdoptable)"
            guard currentDetailKey != key else { return }
            currentDetailKey = key
            let emptyVC = EmptyShareDetailViewController(
                hasAdoptableMounts: hasAdoptable,
                onAdd: { [weak self] in
                    self?.startNewShareDraft()
                }
            )
            detailContainerVC.setContentController(emptyVC)
        }
    }

    func selectShare(id shareID: UUID) {
        draftNewShare = nil
        draftAdoption = nil
        selectedIneligibleCandidate = nil
        selectedShareID = shareID
        operationError = nil
        if isViewLoaded {
            rebuildSidebarRows()
            syncUI()
        }
    }

    private func startNewShareDraft() {
        operationError = nil
        draftAdoption = nil
        selectedIneligibleCandidate = nil
        selectedShareID = nil
        draftNewShare = ShareConfig(displayName: String(localized: "New Share"))
        syncUI()
    }

    private func startManualShareFromIneligible(_ candidate: ActiveMountCandidate) {
        operationError = nil
        draftAdoption = nil
        selectedIneligibleCandidate = nil
        selectedShareID = nil
        draftNewShare = ShareConfig(
            displayName: candidate.displayName,
            protocolType: candidate.detectedProtocol,
            isGuestOrAnonymous: candidate.detectedProtocol.defaultGuestMode
        )
        syncUI()
    }

    private func requestDeleteSelectedShare() {
        if draftNewShare != nil {
            draftNewShare = nil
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
                self.rebuildSidebarRows()
                self.syncUI()
            }
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        sidebarRows.count
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard sidebarRows.indices.contains(row) else { return false }
        if case .sectionHeader = sidebarRows[row] {
            return false
        }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard sidebarRows.indices.contains(row) else { return nil }

        switch sidebarRows[row] {
        case let .sectionHeader(title, isFirstSection):
            let id = NSUserInterfaceItemIdentifier("ShareSidebarSectionHeader")
            let cell: SidebarSectionHeaderCellView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? SidebarSectionHeaderCellView {
                cell = reused
            } else {
                cell = SidebarSectionHeaderCellView()
                cell.identifier = id
            }
            cell.configure(title: title, isFirstSection: isFirstSection)
            return cell

        case let .configuredShare(share):
            let status = viewModel.status(for: share)
            let retryState = viewModel.retryState(for: share)
            let diagnostic = viewModel.diagnostic(for: share)
            let id = NSUserInterfaceItemIdentifier("ShareSidebarCell")
            let cell: ShareSidebarCellView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? ShareSidebarCellView {
                cell = reused
            } else {
                cell = ShareSidebarCellView()
                cell.identifier = id
            }
            cell.configure(share: share, status: status, retryState: retryState, diagnostic: diagnostic)
            return cell

        case let .adoptCandidate(candidate):
            let id = NSUserInterfaceItemIdentifier("AdoptCandidateSidebarCell")
            let cell: AdoptCandidateSidebarCellView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? AdoptCandidateSidebarCellView {
                cell = reused
            } else {
                cell = AdoptCandidateSidebarCellView()
                cell.identifier = id
            }
            cell.configure(with: candidate)
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelectionProgrammatically else { return }
        let row = sidebarVC.tableView.selectedRow
        guard row >= 0, sidebarRows.indices.contains(row) else { return }

        switch sidebarRows[row] {
        case .sectionHeader:
            break
        case let .configuredShare(share):
            if draftNewShare != nil || draftAdoption != nil || selectedIneligibleCandidate != nil || selectedShareID != share.id {
                draftNewShare = nil
                draftAdoption = nil
                selectedIneligibleCandidate = nil
                selectedShareID = share.id
                operationError = nil
                sidebarVC.removeButton.isEnabled = true
                sidebarVC.setOperationError(nil)
                updateDetailController()
            }
        case let .adoptCandidate(candidate):
            if candidate.isAdoptable {
                if draftAdoption?.id != candidate.id || draftNewShare != nil || selectedIneligibleCandidate != nil || selectedShareID != nil {
                    draftNewShare = nil
                    selectedShareID = nil
                    selectedIneligibleCandidate = nil
                    draftAdoption = candidate
                    operationError = nil
                    sidebarVC.removeButton.isEnabled = false
                    sidebarVC.setOperationError(nil)
                    updateDetailController()
                }
            } else {
                if selectedIneligibleCandidate?.id != candidate.id || draftAdoption != nil || draftNewShare != nil || selectedShareID != nil {
                    draftNewShare = nil
                    selectedShareID = nil
                    draftAdoption = nil
                    selectedIneligibleCandidate = candidate
                    operationError = nil
                    sidebarVC.removeButton.isEnabled = false
                    sidebarVC.setOperationError(nil)
                    updateDetailController()
                }
            }
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let clickedRow = sidebarVC.tableView.clickedRow
        guard clickedRow >= 0,
              sidebarRows.indices.contains(clickedRow),
              case let .configuredShare(share) = sidebarRows[clickedRow] else {
            return
        }

        let status = viewModel.status(for: share)
        let retryState = viewModel.retryState(for: share)
        let presentation = ShareStatusPresentation(
            share: share,
            status: status,
            mountPoints: viewModel.mountPoints(for: share),
            retryState: retryState
        )

        if status.isConnected {
            let unmountItem = NSMenuItem(
                title: String(localized: "Unmount"),
                action: #selector(contextUnmountShare(_:)),
                keyEquivalent: ""
            )
            unmountItem.target = self
            unmountItem.representedObject = share.id
            menu.addItem(unmountItem)
        } else {
            let retryTitle = presentation.isRetryAction
                ? String(localized: "Retry Immediately")
                : String(localized: "Connect")
            let retryItem = NSMenuItem(
                title: retryTitle,
                action: #selector(contextRetryShare(_:)),
                keyEquivalent: ""
            )
            retryItem.target = self
            retryItem.representedObject = share.id
            retryItem.isEnabled = !status.isConnecting
            menu.addItem(retryItem)
        }

        menu.addItem(.separator())

        let pauseTitle = share.isAutoReconnectPaused
            ? String(localized: "Resume Automatic Reconnect")
            : String(localized: "Pause Automatic Reconnect")
        let pauseItem = NSMenuItem(
            title: pauseTitle,
            action: #selector(contextTogglePause(_:)),
            keyEquivalent: ""
        )
        pauseItem.target = self
        pauseItem.representedObject = share.id
        menu.addItem(pauseItem)

        let customizeItem = NSMenuItem(
            title: String(localized: "Customize Retry Behavior…"),
            action: #selector(contextCustomizeRetry(_:)),
            keyEquivalent: ""
        )
        customizeItem.target = self
        customizeItem.representedObject = share.id
        menu.addItem(customizeItem)
    }

    @objc private func contextRetryShare(_ sender: NSMenuItem) {
        guard let shareID = sender.representedObject as? UUID,
              let share = viewModel.shares.first(where: { $0.id == shareID }) else {
            return
        }
        Task {
            await viewModel.retryShareNow(share)
        }
    }

    @objc private func contextUnmountShare(_ sender: NSMenuItem) {
        guard let shareID = sender.representedObject as? UUID,
              let share = viewModel.shares.first(where: { $0.id == shareID }) else {
            return
        }
        Task {
            await viewModel.unmountShare(share)
        }
    }

    @objc private func contextTogglePause(_ sender: NSMenuItem) {
        guard let shareID = sender.representedObject as? UUID,
              let share = viewModel.shares.first(where: { $0.id == shareID }) else {
            return
        }
        Task {
            await viewModel.toggleAutoReconnectPaused(for: share)
        }
    }

    @objc private func contextCustomizeRetry(_ sender: NSMenuItem) {
        guard let shareID = sender.representedObject as? UUID else { return }
        selectShare(id: shareID)
    }
}

@MainActor
private final class ShareSidebarViewController: NSViewController {
    let tableView = NSTableView()
    let addButton = NSButton()
    let removeButton = NSButton()
    let refreshButton = NSButton()
    var onAddClicked: (() -> Void)?
    var onRemoveClicked: (() -> Void)?
    var onRefreshClicked: (() -> Void)?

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
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = nil
        tableView.style = .inset
        tableView.usesAutomaticRowHeights = true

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

        refreshButton.image = AppKitUI.makeSymbolImage(named: "arrow.clockwise", pointSize: 11.5)
        refreshButton.isBordered = false
        refreshButton.toolTip = String(localized: "Refresh Active Mounts")
        refreshButton.setAccessibilityLabel(String(localized: "Refresh Active Mounts"))
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(addButton)
        toolbar.addSubview(removeButton)
        toolbar.addSubview(refreshButton)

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

            refreshButton.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -8),
            refreshButton.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            refreshButton.widthAnchor.constraint(equalToConstant: 24),
            refreshButton.heightAnchor.constraint(equalToConstant: 22)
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

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    func setRefreshing(_ refreshing: Bool) {
        refreshButton.isEnabled = !refreshing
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

    @objc private func refreshClicked() {
        onRefreshClicked?()
    }
}

@MainActor
private final class SidebarSectionHeaderCellView: NSTableCellView {
    private let titleLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize - 0.5, weight: .semibold),
        color: .secondaryLabelColor,
        singleLine: true
    )
    private var topConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        addSubview(titleLabel)
        let top = titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10)
        topConstraint = top
        NSLayoutConstraint.activate([
            top,
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    func configure(title: String, isFirstSection: Bool) {
        titleLabel.stringValue = title
        topConstraint?.constant = isFirstSection ? 4 : 10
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
    private var defaultSummaryColor: NSColor = .secondaryLabelColor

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
            textColumn.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            textColumn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),

            topLine.widthAnchor.constraint(lessThanOrEqualTo: textColumn.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: textColumn.widthAnchor)
        ])
    }

    func configure(
        share: ShareConfig,
        status: MountStatus,
        retryState: ShareRetryState?,
        diagnostic: ConnectionDiagnostic?
    ) {
        let presentation = ShareStatusPresentation(
            share: share,
            status: status,
            mountPoints: [],
            retryState: retryState,
            diagnostic: diagnostic
        )
        statusTint = presentation.iconTint
        iconView.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: 11)
        nameLabel.stringValue = share.effectiveDisplayName
        badgeView.configure(protocolType: share.protocolType)
        if share.isAutoReconnectPaused {
            summaryLabel.stringValue = String(localized: "\(share.destinationSummary) • Paused")
            defaultSummaryColor = .secondaryLabelColor
        } else if retryState?.isExhausted == true {
            summaryLabel.stringValue = String(localized: "\(share.destinationSummary) • Retry limit")
            defaultSummaryColor = .statusError
        } else if !status.isConnected, !status.isConnecting, let badgeText = presentation.compactDiagnosticBadge {
            summaryLabel.stringValue = "\(share.destinationSummary) • \(badgeText)"
            defaultSummaryColor = presentation.labelTint
        } else {
            summaryLabel.stringValue = share.destinationSummary
            defaultSummaryColor = .secondaryLabelColor
        }
        toolTip = presentation.diagnosticTooltip ?? "\(share.effectiveDisplayName) — \(presentation.statusText)"
        updateSelectionAppearance()
    }

    private func updateSelectionAppearance() {
        let isEmphasized = backgroundStyle == .emphasized
        iconView.contentTintColor = isEmphasized ? .alternateSelectedControlTextColor : statusTint
        summaryLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : defaultSummaryColor
        badgeView.isEmphasized = isEmphasized
    }
}

@MainActor
private final class AdoptCandidateSidebarCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let nameLabel = AppKitUI.makeLabel("", singleLine: true)
    private let badgeView = ProtocolBadgeView()
    private let summaryLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: 10),
        color: .secondaryLabelColor,
        singleLine: true
    )
    private var defaultIconTint: NSColor = .statusSuccess
    private var defaultSummaryColor: NSColor = .secondaryLabelColor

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
            textColumn.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            textColumn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),

            topLine.widthAnchor.constraint(lessThanOrEqualTo: textColumn.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: textColumn.widthAnchor)
        ])
    }

    func configure(with candidate: ActiveMountCandidate) {
        nameLabel.stringValue = candidate.displayName
        badgeView.configure(protocolType: candidate.detectedProtocol)

        if candidate.isAdoptable {
            iconView.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.plus", pointSize: 11)
            defaultIconTint = .statusSuccess
            defaultSummaryColor = .secondaryLabelColor
            summaryLabel.stringValue = candidate.destinationSummary
        } else {
            iconView.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.exclamationmark", pointSize: 11)
            defaultIconTint = .statusWarning
            defaultSummaryColor = .statusWarning
            let badgeText = candidate.ineligibilityReason?.shortBadge ?? String(localized: "Incomplete")
            summaryLabel.stringValue = "\(badgeText) • \(candidate.mountPoint.path)"
        }
        updateSelectionAppearance()
    }

    private func updateSelectionAppearance() {
        let isEmphasized = backgroundStyle == .emphasized
        iconView.contentTintColor = isEmphasized ? .alternateSelectedControlTextColor : defaultIconTint
        summaryLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : defaultSummaryColor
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
private final class IneligibleMountDetailViewController: NSViewController {
    private let candidate: ActiveMountCandidate
    private let onRefresh: () -> Void
    private let onAddManually: () -> Void

    init(
        candidate: ActiveMountCandidate,
        onRefresh: @escaping () -> Void,
        onAddManually: @escaping () -> Void
    ) {
        self.candidate = candidate
        self.onRefresh = onRefresh
        self.onAddManually = onAddManually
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
        icon.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.exclamationmark", pointSize: 32)
        icon.contentTintColor = .statusWarning
        icon.translatesAutoresizingMaskIntoConstraints = false

        let badge = ProtocolBadgeView(protocolType: candidate.detectedProtocol)
        let title = AppKitUI.makeLabel(
            candidate.displayName,
            font: .systemFont(ofSize: NSFont.systemFontSize + 1, weight: .semibold),
            singleLine: true
        )
        let titleRow = NSStackView(views: [title, badge])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let reasonText = candidate.ineligibilityReason?.message
            ?? String(localized: "Cannot adopt: required connection details could not be determined.")
        let reasonLabel = AppKitUI.makeLabel(reasonText, color: .secondaryLabelColor)
        reasonLabel.alignment = .center

        let rawSource = candidate.volume.mountFromLocation ?? candidate.volume.remountURL?.absoluteString
        let pathText = rawSource.map { "\(candidate.mountPoint.path)  •  \($0)" } ?? candidate.mountPoint.path
        let pathLabel = AppKitUI.makeLabel(
            pathText,
            font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            color: .tertiaryLabelColor
        )
        pathLabel.alignment = .center
        pathLabel.isSelectable = true

        let refreshButton = NSButton(
            title: String(localized: "Refresh"),
            target: self,
            action: #selector(refreshClicked)
        )
        refreshButton.bezelStyle = .rounded
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        let addManuallyButton = NSButton(
            title: String(localized: "Add Manually…"),
            target: self,
            action: #selector(addManuallyClicked)
        )
        addManuallyButton.bezelStyle = .rounded
        addManuallyButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonRow = NSStackView(views: [refreshButton, addManuallyButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, titleRow, reasonLabel, pathLabel, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            reasonLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            pathLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20)
        ])

        self.view = root
    }

    @objc private func refreshClicked() {
        onRefresh()
    }

    @objc private func addManuallyClicked() {
        onAddManually()
    }
}

@MainActor
private final class EmptyShareDetailViewController: NSViewController {
    private let hasAdoptableMounts: Bool
    private let onAdd: () -> Void

    init(hasAdoptableMounts: Bool, onAdd: @escaping () -> Void) {
        self.hasAdoptableMounts = hasAdoptableMounts
        self.onAdd = onAdd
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

        let subtitleText = hasAdoptableMounts
            ? String(localized: "Select an active mount in the sidebar to adopt it without interrupting its connection, or click Add Share to configure one manually.")
            : String(localized: "Configured SMB, FTP, NFS, and WebDAV shares are kept mounted automatically across drops, sleep/wake cycles, and network switches.")
        let subtitle = AppKitUI.makeLabel(subtitleText, color: .secondaryLabelColor)
        subtitle.alignment = .center

        let addButton = NSButton(
            title: String(localized: "Add Share"),
            target: self,
            action: #selector(addClicked)
        )
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"
        addButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, title, subtitle, addButton])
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
}
