import AppKit

/// Modal sheet listing detected active network mounts (SMB, NFS, FTP, WebDAV)
/// so the user can pick one mount at a time to verify and adopt into ShareKeeper.
@MainActor
final class AdoptMountSheetViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("AdoptMountCandidateRow")

    private let viewModel: AppViewModel
    private let onAdopt: (ActiveMountCandidate) -> Void

    private var candidates: [ActiveMountCandidate] = []
    private var selectedCandidateID: String?
    private var isRefreshing = false
    private var noticeMessage: String?

    private var refreshTask: Task<Void, Never>?
    private var workspaceTask: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
    private var viewModelObserverID: UUID?

    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyStateView = NSView()
    private let loadingView = NSView()
    private let loadingSpinner = NSProgressIndicator()

    private let noticeContainer = ThemedSurfaceView(
        fillColor: .popoverRowBackground,
        borderColor: .popoverRowBorder,
        cornerRadius: 8,
        clipsToBounds: true
    )
    private let noticeIcon = NSImageView()
    private let noticeLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize))

    private let refreshButton = NSButton(title: String(localized: "Refresh"), target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let adoptButton = NSButton(title: String(localized: "Adopt…"), target: nil, action: nil)

    init(viewModel: AppViewModel, onAdopt: @escaping (ActiveMountCandidate) -> Void) {
        self.viewModel = viewModel
        self.onAdopt = onAdopt
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        refreshTask?.cancel()
        workspaceTask?.cancel()
        verifyTask?.cancel()
        if let viewModelObserverID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(viewModelObserverID)
            }
        }
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        preferredContentSize = NSSize(width: 560, height: 420)

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "Adopt Active Network Mount"),
            font: .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold),
            singleLine: true
        )
        let subtitleLabel = AppKitUI.makeLabel(
            String(localized: "Select an active SMB, NFS, FTP, or WebDAV mount to review its connection details and adopt it one share at a time without interrupting the active connection."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )

        let listCard = ThemedSurfaceView(
            fillColor: .cardBackground,
            borderColor: .cardBorder,
            cornerRadius: 10,
            clipsToBounds: true
        )
        setupTableView()
        setupEmptyState()
        setupLoadingState()

        listCard.addSubview(scrollView)
        listCard.addSubview(emptyStateView)
        listCard.addSubview(loadingView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: listCard.topAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: -4),
            scrollView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor, constant: -4),

            emptyStateView.topAnchor.constraint(equalTo: listCard.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor),

            loadingView.topAnchor.constraint(equalTo: listCard.topAnchor),
            loadingView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor),
            loadingView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor),
            loadingView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor)
        ])

        setupNoticeBanner()

        refreshButton.bezelStyle = .rounded
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        adoptButton.bezelStyle = .rounded
        adoptButton.keyEquivalent = "\r"
        adoptButton.target = self
        adoptButton.action = #selector(adoptClicked)
        adoptButton.translatesAutoresizingMaskIntoConstraints = false

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(refreshButton)
        footer.addSubview(cancelButton)
        footer.addSubview(adoptButton)
        NSLayoutConstraint.activate([
            refreshButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            refreshButton.topAnchor.constraint(equalTo: footer.topAnchor),
            refreshButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor),

            cancelButton.trailingAnchor.constraint(equalTo: adoptButton.leadingAnchor, constant: -8),
            cancelButton.centerYAnchor.constraint(equalTo: refreshButton.centerYAnchor),

            adoptButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            adoptButton.centerYAnchor.constraint(equalTo: refreshButton.centerYAnchor)
        ])

        let mainStack = NSStackView(views: [titleLabel, subtitleLabel, listCard, noticeContainer, footer])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.setCustomSpacing(4, after: titleLabel)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(mainStack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 520),
            root.heightAnchor.constraint(greaterThanOrEqualToConstant: 380),

            mainStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),

            subtitleLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            listCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            listCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 210),
            noticeContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        updateUIState()
        reloadCandidates(showLoadingIndicator: true)
        observeMountChanges()

        viewModelObserverID = viewModel.addObserver { [weak self] in
            self?.reloadCandidates(showLoadingIndicator: false)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    private func setupTableView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ActiveMountColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = nil
        tableView.style = .inset
        tableView.usesAutomaticRowHeights = true
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
    }

    private func setupEmptyState() {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.questionmark", pointSize: 28)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        let title = AppKitUI.makeLabel(
            String(localized: "No Supported Network Mounts Found"),
            font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
            singleLine: true
        )
        let message = AppKitUI.makeLabel(
            String(localized: "Mount an SMB, NFS, FTP, or WebDAV share in Finder or Terminal, then click Refresh. Local disks and unsupported protocols are excluded."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )
        message.alignment = .center

        let stack = NSStackView(views: [icon, title, message])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.addSubview(stack)
        NSLayoutConstraint.activate([
            message.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            stack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor, constant: -20)
        ])
    }

    private func setupLoadingState() {
        loadingView.translatesAutoresizingMaskIntoConstraints = false

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .regular
        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false

        let label = AppKitUI.makeLabel(
            String(localized: "Scanning active network mounts…"),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor,
            singleLine: true
        )

        let stack = NSStackView(views: [loadingSpinner, label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        loadingView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: loadingView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: loadingView.centerYAnchor)
        ])
    }

    private func setupNoticeBanner() {
        noticeIcon.translatesAutoresizingMaskIntoConstraints = false
        noticeIcon.setContentHuggingPriority(.required, for: .horizontal)

        noticeContainer.addSubview(noticeIcon)
        noticeContainer.addSubview(noticeLabel)
        NSLayoutConstraint.activate([
            noticeIcon.leadingAnchor.constraint(equalTo: noticeContainer.leadingAnchor, constant: 12),
            noticeIcon.topAnchor.constraint(equalTo: noticeContainer.topAnchor, constant: 9),

            noticeLabel.leadingAnchor.constraint(equalTo: noticeIcon.trailingAnchor, constant: 8),
            noticeLabel.trailingAnchor.constraint(equalTo: noticeContainer.trailingAnchor, constant: -12),
            noticeLabel.topAnchor.constraint(equalTo: noticeContainer.topAnchor, constant: 8),
            noticeLabel.bottomAnchor.constraint(equalTo: noticeContainer.bottomAnchor, constant: -8)
        ])
    }

    private func observeMountChanges() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for await _ in center.notifications(named: NSWorkspace.didMountNotification) {
                        guard !Task.isCancelled else { break }
                        await self?.reloadCandidates(showLoadingIndicator: false)
                    }
                }
                group.addTask { [weak self] in
                    for await _ in center.notifications(named: NSWorkspace.didUnmountNotification) {
                        guard !Task.isCancelled else { break }
                        await self?.reloadCandidates(showLoadingIndicator: false)
                    }
                }
            }
        }
    }

    private func reloadCandidates(showLoadingIndicator: Bool) {
        if showLoadingIndicator {
            isRefreshing = true
            updateUIState()
        }

        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let discovered = await self.viewModel.discoverActiveMountCandidates()
            guard !Task.isCancelled else { return }

            let previousSelectedID = self.selectedCandidateID
            self.candidates = discovered
            self.isRefreshing = false

            if let previousSelectedID, discovered.contains(where: { $0.id == previousSelectedID }) {
                self.selectedCandidateID = previousSelectedID
            } else {
                self.selectedCandidateID = discovered.first(where: \.isAdoptable)?.id ?? discovered.first?.id
            }

            self.tableView.reloadData()
            self.syncTableSelection()
            self.updateUIState()
        }
    }

    private func syncTableSelection() {
        if let selectedCandidateID,
           let row = candidates.firstIndex(where: { $0.id == selectedCandidateID }) {
            if tableView.selectedRow != row {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            tableView.deselectAll(nil)
        }
    }

    private var selectedCandidate: ActiveMountCandidate? {
        guard let selectedCandidateID else { return nil }
        return candidates.first { $0.id == selectedCandidateID }
    }

    private func updateUIState() {
        let showLoading = isRefreshing && candidates.isEmpty
        loadingView.isHidden = !showLoading
        if showLoading {
            loadingSpinner.startAnimation(nil)
        } else {
            loadingSpinner.stopAnimation(nil)
        }

        let isEmpty = !showLoading && candidates.isEmpty
        emptyStateView.isHidden = !isEmpty
        scrollView.isHidden = showLoading || isEmpty

        let selected = selectedCandidate
        adoptButton.isEnabled = !showLoading && (selected?.isAdoptable ?? false) && verifyTask == nil
        refreshButton.isEnabled = !isRefreshing && verifyTask == nil

        let bannerText: String?
        let isWarning: Bool
        if let noticeMessage {
            bannerText = noticeMessage
            isWarning = true
        } else if let selected, let reason = selected.ineligibilityReason {
            bannerText = reason.message
            isWarning = true
        } else {
            bannerText = nil
            isWarning = false
        }

        if let bannerText {
            noticeContainer.isHidden = false
            noticeIcon.image = AppKitUI.makeSymbolImage(
                named: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill",
                pointSize: 12
            )
            noticeIcon.contentTintColor = isWarning ? .statusWarning : .secondaryLabelColor
            noticeLabel.stringValue = bannerText
            noticeLabel.textColor = .labelColor
        } else {
            noticeContainer.isHidden = true
        }
    }

    // MARK: - Actions

    @objc private func refreshClicked() {
        noticeMessage = nil
        reloadCandidates(showLoadingIndicator: candidates.isEmpty)
    }

    @objc private func cancelClicked() {
        dismiss(nil)
    }

    @objc private func tableDoubleClicked() {
        guard let selected = selectedCandidate, selected.isAdoptable else { return }
        adoptClicked()
    }

    @objc private func adoptClicked() {
        guard let selected = selectedCandidate, selected.isAdoptable, verifyTask == nil else {
            return
        }

        noticeMessage = nil
        verifyTask = Task { [weak self] in
            guard let self else { return }
            self.updateUIState()
            let stillActive = await self.viewModel.isMountStillActive(
                at: selected.mountPoint,
                protocolType: selected.detectedProtocol
            )
            guard !Task.isCancelled else { return }
            self.verifyTask = nil

            if !stillActive {
                self.noticeMessage = String(localized: "“\(selected.displayName)” is no longer mounted. Select another active mount or refresh the list.")
                self.reloadCandidates(showLoadingIndicator: false)
                return
            }

            self.dismiss(nil)
            self.onAdopt(selected)
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        candidates.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard candidates.indices.contains(row) else { return nil }
        let candidate = candidates[row]

        let cell: AdoptMountCandidateCellView
        if let reused = tableView.makeView(withIdentifier: Self.rowIdentifier, owner: nil) as? AdoptMountCandidateCellView {
            cell = reused
        } else {
            cell = AdoptMountCandidateCellView()
            cell.identifier = Self.rowIdentifier
        }
        cell.configure(with: candidate)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        if row >= 0, candidates.indices.contains(row) {
            selectedCandidateID = candidates[row].id
        } else {
            selectedCandidateID = nil
        }
        noticeMessage = nil
        updateUIState()
    }
}

@MainActor
private final class AdoptMountCandidateCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.systemFontSize, weight: .medium), singleLine: true)
    private let protocolBadge = ProtocolBadgeView()
    private let stateBadge = ProtocolBadgeView()
    private let detailsLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .secondaryLabelColor,
        singleLine: true
    )
    private let reasonLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize - 0.5),
        color: .statusWarning
    )
    private var defaultIconTint: NSColor = .labelColor
    private var defaultReasonColor: NSColor = .statusWarning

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

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow - 10, for: .horizontal)

        let topLine = NSStackView(views: [titleLabel, protocolBadge, spacer, stateBadge])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.spacing = 6
        topLine.translatesAutoresizingMaskIntoConstraints = false

        let textColumn = NSStackView(views: [topLine, detailsLabel, reasonLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2
        textColumn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textColumn)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            textColumn.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textColumn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            textColumn.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textColumn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            topLine.widthAnchor.constraint(equalTo: textColumn.widthAnchor),
            detailsLabel.widthAnchor.constraint(equalTo: textColumn.widthAnchor),
            reasonLabel.widthAnchor.constraint(equalTo: textColumn.widthAnchor)
        ])
    }

    func configure(with candidate: ActiveMountCandidate) {
        titleLabel.stringValue = candidate.displayName
        protocolBadge.configure(protocolType: candidate.detectedProtocol)

        if candidate.isAdoptable {
            iconView.image = AppKitUI.makeSymbolImage(named: "externaldrive.connected.to.line.below", pointSize: 14)
            defaultIconTint = .statusSuccess
            stateBadge.isHidden = true
            reasonLabel.isHidden = true
        } else {
            iconView.image = AppKitUI.makeSymbolImage(named: "externaldrive.badge.exclamationmark", pointSize: 14)
            if case .alreadyConfigured = candidate.ineligibilityReason {
                defaultIconTint = .secondaryLabelColor
                defaultReasonColor = .secondaryLabelColor
            } else {
                defaultIconTint = .statusWarning
                defaultReasonColor = .statusWarning
            }
            if let reason = candidate.ineligibilityReason {
                stateBadge.configure(label: reason.shortBadge)
                stateBadge.isHidden = false
                reasonLabel.stringValue = reason.message
                reasonLabel.isHidden = false
            } else {
                stateBadge.isHidden = true
                reasonLabel.isHidden = true
            }
        }

        let sourceSummary: String
        if let suggested = candidate.suggestedConfig {
            sourceSummary = "\(candidate.mountPoint.path)  •  \(suggested.destinationSummary)"
        } else if let rawSource = candidate.volume.mountFromLocation ?? candidate.volume.remountURL?.absoluteString,
                  !rawSource.isEmpty {
            sourceSummary = "\(candidate.mountPoint.path)  •  \(rawSource)"
        } else {
            sourceSummary = candidate.mountPoint.path
        }
        detailsLabel.stringValue = sourceSummary

        updateSelectionAppearance()
    }

    private func updateSelectionAppearance() {
        let isEmphasized = backgroundStyle == .emphasized
        iconView.contentTintColor = isEmphasized ? .alternateSelectedControlTextColor : defaultIconTint
        protocolBadge.isEmphasized = isEmphasized
        stateBadge.isEmphasized = isEmphasized
        detailsLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        reasonLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : defaultReasonColor
    }
}
