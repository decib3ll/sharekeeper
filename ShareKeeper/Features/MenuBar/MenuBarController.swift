import AppKit

/// Owns the macOS status bar item and lazily presents/destroys the popover UI so
/// no popover view hierarchy or layers remain resident while closed.
@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private let viewModel: AppViewModel
    private let onOpenSettings: (UUID?) -> Void
    private let onOpenConfigurationAssistant: () -> Void
    private let statusItem: NSStatusItem
    private var tracker: ObservationTracker?
    private var popover: NSPopover?
    private var lastSymbolName: String?
    private var lastAccessibilityLabel: String?

    init(
        viewModel: AppViewModel,
        onOpenSettings: @escaping (UUID?) -> Void,
        onOpenConfigurationAssistant: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.onOpenSettings = onOpenSettings
        self.onOpenConfigurationAssistant = onOpenConfigurationAssistant
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        updateStatusItem()
        tracker = ObservationTracker(
            read: { [weak viewModel] in _ = viewModel?.snapshot },
            onChange: { [weak self] in self?.updateStatusItem() }
        )
    }

    deinit {
        tracker?.cancel()
    }

    private func updateStatusItem() {
        let symbolName = viewModel.menuBarSymbolName
        let accessibilityLabel = viewModel.menuBarAccessibilityLabel

        guard symbolName != lastSymbolName || accessibilityLabel != lastAccessibilityLabel else {
            return
        }
        lastSymbolName = symbolName
        lastAccessibilityLabel = accessibilityLabel

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)
            image?.isTemplate = true
            button.image = image
            // No toolTip: on macOS 27.2 status-item tooltips can stick around after the
            // pointer leaves the item. The accessibility label carries the same text.
            button.setAccessibilityLabel(accessibilityLabel)
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let popover, popover.isShown {
            popover.performClose(sender)
            return
        }
        showPopover()
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }

        let newPopover = NSPopover()
        newPopover.behavior = .transient
        newPopover.animates = true
        newPopover.delegate = self

        let contentVC = MenuBarPopoverViewController(
            viewModel: viewModel,
            onOpenSettings: { [weak self] shareID in
                self?.closePopover()
                Task { @MainActor [weak self] in
                    self?.onOpenSettings(shareID)
                }
            },
            onOpenConfigurationAssistant: { [weak self] in
                self?.closePopover()
                Task { @MainActor [weak self] in
                    self?.onOpenConfigurationAssistant()
                }
            },
            onDismiss: { [weak self] in
                self?.closePopover()
            },
            onShowUpdate: { [weak self] in
                self?.showUpdateDialog()
            }
        )
        newPopover.contentViewController = contentVC
        self.popover = newPopover

        newPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func closePopover() {
        popover?.performClose(nil)
    }

    /// Passive badge click: an automatic check already found a release, so just present the
    /// same dialog the Settings pane uses (no window exists once the popover closes).
    private func showUpdateDialog() {
        guard let release = viewModel.availableUpdate else { return }
        closePopover()
        Task { @MainActor [viewModel] in
            await UpdateDialog.present(
                .available(release),
                installSource: viewModel.updateContext?.installSource ?? .manual
            )
        }
    }

    func popoverDidClose(_ notification: Notification) {
        popover?.contentViewController = nil
        popover = nil
    }
}

/// Ephemeral AppKit popover view controller built on open and released immediately on close.
@MainActor
private final class MenuBarPopoverViewController: NSViewController {
    /// Value identity of everything that changes popover row *structure*. Labels that only
    /// depend on the clock are refreshed separately so layout passes stay cheap.
    private struct ShareRowSignature: Equatable {
        let id: UUID
        let displayName: String
        let protocolType: ShareProtocol
        let destinationKey: String
        let status: MountStatus
        let mountPoints: [URL]
        let retryState: ShareRetryState?
        let diagnosticStage: ConnectionFailureStage?
        let isPaused: Bool
    }

    private let viewModel: AppViewModel
    private let onOpenSettings: (UUID?) -> Void
    private let onOpenConfigurationAssistant: () -> Void
    private let onDismiss: () -> Void
    private let onShowUpdate: () -> Void
    private var tracker: ObservationTracker?
    private var countdownTask: Task<Void, Never>?
    private var lastRowSignature: [ShareRowSignature] = []

    private let rootStack = NSStackView()
    private let networkSummaryLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )
    private let mountAllButton = NSButton(title: String(localized: "Mount All"), target: nil, action: nil)
    private let mountAllSpinner = NSProgressIndicator()

    /// Passive "Update available (x.y.z)" chip shown only when an automatic check found one.
    private let updateBadgeButton = NSButton(title: "", target: nil, action: nil)

    private let contentContainer = NSView()
    private lazy var emptyStateView: EmptyStateView = {
        let discoverSharesButton = NSButton(
            title: String(localized: "Add Shares…"),
            target: self,
            action: #selector(openConfigurationAssistantClicked)
        )
        discoverSharesButton.controlSize = .small
        discoverSharesButton.bezelStyle = .rounded
        discoverSharesButton.keyEquivalent = "\r"
        return EmptyStateView(
            symbolName: "externaldrive.badge.plus",
            iconPointSize: 22,
            title: String(localized: "No Network Shares Configured"),
            titleFont: Design.Typography.font(for: .callout, weight: .medium),
            subtitle: String(localized: "Discover local network servers or adopt mounted shares in Settings."),
            action: discoverSharesButton
        )
    }()
    private let scrollView = NSScrollView()
    private let sharesStack = NSStackView()
    private var shareRowViews: [MenuBarShareRowView] = []
    private var scrollHeightConstraint: NSLayoutConstraint?

    init(
        viewModel: AppViewModel,
        onOpenSettings: @escaping (UUID?) -> Void,
        onOpenConfigurationAssistant: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onShowUpdate: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onOpenSettings = onOpenSettings
        self.onOpenConfigurationAssistant = onOpenConfigurationAssistant
        self.onDismiss = onDismiss
        self.onShowUpdate = onShowUpdate
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        countdownTask?.cancel()
        tracker?.cancel()
    }

    override func loadView() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 370).isActive = true

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: container.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        let header = makeHeaderSection()
        let topDivider = AppKitUI.makeSeparator()
        setupContentSection()
        let bottomDivider = AppKitUI.makeSeparator()
        let footer = makeFooterSection()

        rootStack.addArrangedSubview(header)
        rootStack.addArrangedSubview(topDivider)
        rootStack.addArrangedSubview(contentContainer)
        rootStack.addArrangedSubview(bottomDivider)
        rootStack.addArrangedSubview(footer)

        for subview in [header, topDivider, contentContainer, bottomDivider, footer] {
            subview.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        }

        self.view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
        tracker = ObservationTracker(
            read: { [weak viewModel] in
                _ = viewModel?.snapshot
                _ = viewModel?.availableUpdate
            },
            onChange: { [weak self] in self?.render() }
        )
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        countdownTask?.cancel()
        countdownTask = nil
    }

    private func makeHeaderSection() -> NSView {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "ShareKeeper"),
            font: Design.Typography.sectionHeader,
            singleLine: true
        )

        let textStack = NSStackView(views: [titleLabel, networkSummaryLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        mountAllButton.controlSize = .small
        mountAllButton.bezelStyle = .rounded
        mountAllButton.image = AppKitUI.makeSymbol(named: "arrow.triangle.2.circlepath", pointSize: Design.Icon.caption)
        mountAllButton.imagePosition = .imageLeading
        mountAllButton.target = self
        mountAllButton.action = #selector(mountAllClicked)
        mountAllButton.translatesAutoresizingMaskIntoConstraints = false
        mountAllButton.setContentHuggingPriority(.required, for: .horizontal)

        mountAllSpinner.style = .spinning
        mountAllSpinner.controlSize = .small
        mountAllSpinner.isDisplayedWhenStopped = false
        mountAllSpinner.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(textStack)
        header.addSubview(mountAllButton)
        header.addSubview(mountAllSpinner)

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            textStack.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            textStack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -10),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: mountAllButton.leadingAnchor, constant: -10),

            mountAllButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            mountAllButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            mountAllSpinner.centerXAnchor.constraint(equalTo: mountAllButton.centerXAnchor),
            mountAllSpinner.centerYAnchor.constraint(equalTo: mountAllButton.centerYAnchor)
        ])

        return header
    }

    private func setupContentSection() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false

        // Share list scroll view
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        sharesStack.orientation = .vertical
        sharesStack.alignment = .leading
        sharesStack.spacing = 4
        sharesStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.addSubview(sharesStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            sharesStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 8),
            sharesStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            sharesStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
            sharesStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -8)
        ])

        let heightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 80)
        heightConstraint.isActive = true
        scrollHeightConstraint = heightConstraint
    }

    private func makeFooterSection() -> NSView {
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        let settingsButton = NSButton(
            title: String(localized: "Settings…"),
            target: self,
            action: #selector(openSettingsClicked)
        )
        settingsButton.image = AppKitUI.makeSymbol(named: "gearshape", pointSize: Design.Icon.caption)
        settingsButton.imagePosition = .imageLeading
        settingsButton.isBordered = false
        settingsButton.keyEquivalent = ","
        settingsButton.keyEquivalentModifierMask = .command
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        let quitButton = NSButton(
            title: String(localized: "Quit"),
            target: self,
            action: #selector(quitClicked)
        )
        quitButton.isBordered = false
        quitButton.keyEquivalent = "q"
        quitButton.keyEquivalentModifierMask = .command
        quitButton.translatesAutoresizingMaskIntoConstraints = false

        updateBadgeButton.isBordered = false
        updateBadgeButton.controlSize = .small
        updateBadgeButton.image = AppKitUI.makeSymbol(named: "arrow.down.circle.fill", pointSize: Design.Icon.caption)
        updateBadgeButton.imagePosition = .imageLeading
        updateBadgeButton.contentTintColor = .statusWarning
        updateBadgeButton.font = Design.Typography.secondary
        updateBadgeButton.target = self
        updateBadgeButton.action = #selector(updateBadgeClicked)
        updateBadgeButton.translatesAutoresizingMaskIntoConstraints = false
        updateBadgeButton.isHidden = true

        footer.addSubview(settingsButton)
        footer.addSubview(updateBadgeButton)
        footer.addSubview(quitButton)

        NSLayoutConstraint.activate([
            settingsButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            settingsButton.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            settingsButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -10),

            updateBadgeButton.leadingAnchor.constraint(equalTo: settingsButton.trailingAnchor, constant: Design.Spacing.standard),
            updateBadgeButton.centerYAnchor.constraint(equalTo: settingsButton.centerYAnchor),
            updateBadgeButton.trailingAnchor.constraint(lessThanOrEqualTo: quitButton.leadingAnchor, constant: -Design.Spacing.standard),

            quitButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            quitButton.centerYAnchor.constraint(equalTo: settingsButton.centerYAnchor)
        ])

        return footer
    }

    private func render() {
        networkSummaryLabel.stringValue = viewModel.networkSummary

        if let release = viewModel.availableUpdate {
            updateBadgeButton.title = String(localized: "Update available (\(release.displayVersion))")
            updateBadgeButton.isHidden = false
        } else {
            updateBadgeButton.isHidden = true
        }

        let isEmpty = viewModel.shares.isEmpty
        let isChecking = viewModel.isCheckingAll
        mountAllButton.isEnabled = !isEmpty && !isChecking
        mountAllButton.isHidden = isChecking
        if isChecking {
            mountAllSpinner.startAnimation(nil)
        } else {
            mountAllSpinner.stopAnimation(nil)
        }
        mountAllButton.setAccessibilityLabel(
            isChecking
                ? String(localized: "Mounting all shares")
                : String(localized: "Mount all shares")
        )

        if isEmpty {
            lastRowSignature = []
            shareRowViews.removeAll()
            updateCountdownTask()
            if scrollView.superview != nil {
                scrollView.removeFromSuperview()
            }
            if emptyStateView.superview == nil {
                contentContainer.addSubview(emptyStateView)
                NSLayoutConstraint.activate([
                    emptyStateView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                    emptyStateView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                    emptyStateView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                    emptyStateView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
                ])
            }
        } else {
            if emptyStateView.superview != nil {
                emptyStateView.removeFromSuperview()
            }
            if scrollView.superview == nil {
                contentContainer.addSubview(scrollView)
                NSLayoutConstraint.activate([
                    scrollView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                    scrollView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                    scrollView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                    scrollView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
                ])
            }

            let signature = currentRowSignature()
            if signature != lastRowSignature {
                lastRowSignature = signature
                rebuildShareRows()
            } else {
                refreshRowCountdownText()
                updateCountdownTask()
            }
        }
    }

    private func currentRowSignature() -> [ShareRowSignature] {
        viewModel.shares.map { share in
            ShareRowSignature(
                id: share.id,
                displayName: share.effectiveDisplayName,
                protocolType: share.protocolType,
                destinationKey: share.destinationKey,
                status: viewModel.status(for: share),
                mountPoints: viewModel.mountPoints(for: share),
                retryState: viewModel.retryState(for: share),
                diagnosticStage: viewModel.diagnostic(for: share)?.stage,
                isPaused: share.isAutoReconnectPaused
            )
        }
    }

    private func refreshRowCountdownText() {
        let now = Date()
        for row in shareRowViews {
            row.refreshStatusText(now: now)
        }
    }

    private func rebuildShareRows() {
        for subview in sharesStack.arrangedSubviews {
            sharesStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        shareRowViews.removeAll()

        for share in viewModel.shares {
            let status = viewModel.status(for: share)
            let mountPoints = viewModel.mountPoints(for: share)
            let retryState = viewModel.retryState(for: share)
            let diagnostic = viewModel.diagnostic(for: share)
            let row = MenuBarShareRowView(
                share: share,
                status: status,
                mountPoints: mountPoints,
                retryState: retryState,
                diagnostic: diagnostic,
                onPrimaryAction: { [weak self] in
                    guard let self else { return }
                    if status.isConnected {
                        self.viewModel.openInFinder(for: share)
                        self.onDismiss()
                    } else {
                        Task {
                            await self.viewModel.retryShareNow(share)
                        }
                    }
                },
                onToggleMountAction: { [weak self] in
                    guard let self else { return }
                    Task {
                        if status.isConnected {
                            await self.viewModel.unmountShare(share)
                        } else {
                            await self.viewModel.retryShareNow(share)
                        }
                    }
                },
                onTogglePauseAction: { [weak self] in
                    guard let self else { return }
                    Task {
                        await self.viewModel.toggleAutoReconnectPaused(for: share)
                    }
                },
                onCustomizeRetryAction: { [weak self] in
                    self?.onOpenSettings(share.id)
                }
            )
            shareRowViews.append(row)
            sharesStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: sharesStack.widthAnchor).isActive = true
        }

        if view.window == nil {
            sharesStack.layoutSubtreeIfNeeded()
        }
        let contentHeight = sharesStack.fittingSize.height + 16
        scrollHeightConstraint?.constant = min(max(contentHeight, 48), 320)
        updateCountdownTask()
    }

    private func updateCountdownTask() {
        let needsCountdown = viewModel.shares.contains { share in
            let status = viewModel.status(for: share)
            guard !share.isAutoReconnectPaused, !status.isConnected, !status.isConnecting else {
                return false
            }
            return viewModel.retryState(for: share)?.nextRetryDate != nil
        }

        if needsCountdown {
            guard countdownTask == nil else { return }
            countdownTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { break }
                    let now = Date()
                    for row in self.shareRowViews {
                        row.refreshStatusText(now: now)
                    }
                }
            }
        } else {
            countdownTask?.cancel()
            countdownTask = nil
        }
    }

    @objc private func mountAllClicked() {
        Task {
            await viewModel.mountAll()
        }
    }

    @objc private func openSettingsClicked() {
        onOpenSettings(nil)
    }

    @objc private func openConfigurationAssistantClicked() {
        onOpenConfigurationAssistant()
    }

    @objc private func updateBadgeClicked() {
        onShowUpdate()
    }

    @objc private func quitClicked() {
        NSApplication.shared.terminate(nil)
    }
}

private extension AppKitUI {
    static func makeSymbol(
        named name: String,
        pointSize: CGFloat = 13,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        makeSymbolImage(named: name, pointSize: pointSize, weight: weight)
    }
}

/// Single share row inside the menu bar popover.
@MainActor
private final class MenuBarShareRowView: ThemedSurfaceView {
    private let share: ShareConfig
    private let status: MountStatus
    private let mountPoints: [URL]
    private let retryState: ShareRetryState?
    private let diagnostic: ConnectionDiagnostic?
    private let onPrimaryAction: () -> Void
    private let onToggleMountAction: () -> Void
    private let onTogglePauseAction: () -> Void
    private let onCustomizeRetryAction: () -> Void

    private let statusLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )

    init(
        share: ShareConfig,
        status: MountStatus,
        mountPoints: [URL],
        retryState: ShareRetryState?,
        diagnostic: ConnectionDiagnostic?,
        onPrimaryAction: @escaping () -> Void,
        onToggleMountAction: @escaping () -> Void,
        onTogglePauseAction: @escaping () -> Void,
        onCustomizeRetryAction: @escaping () -> Void
    ) {
        self.share = share
        self.status = status
        self.mountPoints = mountPoints
        self.retryState = retryState
        self.diagnostic = diagnostic
        self.onPrimaryAction = onPrimaryAction
        self.onToggleMountAction = onToggleMountAction
        self.onTogglePauseAction = onTogglePauseAction
        self.onCustomizeRetryAction = onCustomizeRetryAction
        super.init(
            fillColor: .popoverRowBackground,
            borderColor: .popoverRowBorder,
            cornerRadius: 8,
            standardBorderWidth: 0.5,
            highContrastBorderWidth: 1
        )
        setup()
    }

    private func setup() {
        let presentation = ShareStatusPresentation(
            share: share,
            status: status,
            mountPoints: mountPoints,
            retryState: retryState,
            diagnostic: diagnostic
        )

        let indicatorContainer = NSView()
        indicatorContainer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            indicatorContainer.widthAnchor.constraint(equalToConstant: Design.Icon.frameRow),
            indicatorContainer.heightAnchor.constraint(equalToConstant: Design.Icon.frameRow)
        ])

        if status.isConnecting {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinner.startAnimation(nil)
            indicatorContainer.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: indicatorContainer.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: indicatorContainer.centerYAnchor)
            ])
        } else {
            let imageView = NSImageView()
            imageView.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: Design.Icon.row)
            imageView.contentTintColor = presentation.iconTint
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.setAccessibilityHidden(true)
            indicatorContainer.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.centerXAnchor.constraint(equalTo: indicatorContainer.centerXAnchor),
                imageView.centerYAnchor.constraint(equalTo: indicatorContainer.centerYAnchor)
            ])
        }

        let nameLabel = AppKitUI.makeLabel(
            share.effectiveDisplayName,
            font: Design.Typography.font(for: .callout, weight: .medium),
            color: .labelColor,
            singleLine: true
        )
        let badge = ProtocolBadgeView(protocolType: share.protocolType)

        let topLine = NSStackView(views: [nameLabel, badge])
        topLine.orientation = .horizontal
        topLine.alignment = .centerY
        topLine.spacing = 6
        topLine.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.stringValue = presentation.statusText
        statusLabel.textColor = presentation.labelTint

        let textColumn = NSStackView(views: [topLine, statusLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        // The transparent primary button already announces "name, status"; exposing the
        // visible labels as separate elements would make VoiceOver read every row twice.
        nameLabel.setAccessibilityElement(false)
        statusLabel.setAccessibilityElement(false)

        let primaryClickButton = NSButton(title: "", target: self, action: #selector(primaryClicked))
        primaryClickButton.isBordered = false
        primaryClickButton.isTransparent = true
        primaryClickButton.isEnabled = !status.isConnecting
        primaryClickButton.toolTip = rowHelpText(for: share, status: status, presentation: presentation)
        primaryClickButton.setAccessibilityLabel("\(share.effectiveDisplayName), \(presentation.statusText)")
        primaryClickButton.translatesAutoresizingMaskIntoConstraints = false

        let pauseButton = NSButton(
            image: AppKitUI.makeSymbolImage(
                named: share.isAutoReconnectPaused ? "play.fill" : "pause.fill",
                pointSize: Design.Icon.badge
            ) ?? NSImage(),
            target: self,
            action: #selector(pauseClicked)
        )
        pauseButton.bezelStyle = .rounded
        pauseButton.controlSize = .small
        pauseButton.toolTip = share.isAutoReconnectPaused
            ? String(localized: "Resume automatic reconnect")
            : String(localized: "Pause automatic reconnect")
        pauseButton.setAccessibilityLabel(
            share.isAutoReconnectPaused
                ? String(localized: "Resume automatic reconnect for \(share.effectiveDisplayName)")
                : String(localized: "Pause automatic reconnect for \(share.effectiveDisplayName)")
        )
        pauseButton.translatesAutoresizingMaskIntoConstraints = false

        let toggleButton = NSButton(
            image: AppKitUI.makeSymbolImage(
                named: status.isConnected ? "eject.fill" : "arrow.clockwise",
                pointSize: Design.Icon.caption
            ) ?? NSImage(),
            target: self,
            action: #selector(toggleMountClicked)
        )
        toggleButton.bezelStyle = .rounded
        toggleButton.controlSize = .small
        toggleButton.isEnabled = !status.isConnecting
        if status.isConnected {
            toggleButton.toolTip = String(localized: "Unmount share")
            toggleButton.setAccessibilityLabel(String(localized: "Unmount \(share.effectiveDisplayName)"))
        } else if presentation.isRetryAction {
            toggleButton.toolTip = String(localized: "Retry immediately")
            toggleButton.setAccessibilityLabel(String(localized: "Retry \(share.effectiveDisplayName) immediately"))
        } else {
            toggleButton.toolTip = String(localized: "Connect share")
            toggleButton.setAccessibilityLabel(String(localized: "Connect \(share.effectiveDisplayName)"))
        }
        toggleButton.translatesAutoresizingMaskIntoConstraints = false

        let contextMenu = makeContextMenu(presentation: presentation)
        self.menu = contextMenu
        primaryClickButton.menu = contextMenu

        addSubview(indicatorContainer)
        addSubview(textColumn)
        addSubview(primaryClickButton)
        addSubview(pauseButton)
        addSubview(toggleButton)

        NSLayoutConstraint.activate([
            indicatorContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            indicatorContainer.centerYAnchor.constraint(equalTo: centerYAnchor),

            textColumn.leadingAnchor.constraint(equalTo: indicatorContainer.trailingAnchor, constant: 10),
            textColumn.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            textColumn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            textColumn.trailingAnchor.constraint(lessThanOrEqualTo: pauseButton.leadingAnchor, constant: -8),

            primaryClickButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            primaryClickButton.topAnchor.constraint(equalTo: topAnchor),
            primaryClickButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            primaryClickButton.trailingAnchor.constraint(equalTo: pauseButton.leadingAnchor, constant: -6),

            pauseButton.trailingAnchor.constraint(equalTo: toggleButton.leadingAnchor, constant: -4),
            pauseButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            pauseButton.widthAnchor.constraint(equalToConstant: 26),
            pauseButton.heightAnchor.constraint(equalToConstant: 22),

            toggleButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            toggleButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            toggleButton.widthAnchor.constraint(equalToConstant: 28),
            toggleButton.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    func refreshStatusText(now: Date) {
        let presentation = ShareStatusPresentation(
            share: share,
            status: status,
            mountPoints: mountPoints,
            retryState: retryState,
            diagnostic: diagnostic,
            now: now
        )
        statusLabel.stringValue = presentation.statusText
    }

    private func makeContextMenu(presentation: ShareStatusPresentation) -> NSMenu {
        let menu = NSMenu()
        if status.isConnected {
            let openItem = NSMenuItem(
                title: String(localized: "Open in Finder"),
                action: #selector(primaryClicked),
                keyEquivalent: ""
            )
            openItem.target = self
            menu.addItem(openItem)

            let unmountItem = NSMenuItem(
                title: String(localized: "Unmount"),
                action: #selector(toggleMountClicked),
                keyEquivalent: ""
            )
            unmountItem.target = self
            menu.addItem(unmountItem)
        } else {
            let retryTitle = presentation.isRetryAction
                ? String(localized: "Retry Immediately")
                : String(localized: "Connect")
            let retryItem = NSMenuItem(
                title: retryTitle,
                action: #selector(toggleMountClicked),
                keyEquivalent: ""
            )
            retryItem.target = self
            retryItem.isEnabled = !status.isConnecting
            menu.addItem(retryItem)
        }

        menu.addItem(.separator())

        let pauseTitle = share.isAutoReconnectPaused
            ? String(localized: "Resume Automatic Reconnect")
            : String(localized: "Pause Automatic Reconnect")
        let pauseItem = NSMenuItem(
            title: pauseTitle,
            action: #selector(pauseClicked),
            keyEquivalent: ""
        )
        pauseItem.target = self
        menu.addItem(pauseItem)

        let customizeItem = NSMenuItem(
            title: String(localized: "Customize Retry Behavior…"),
            action: #selector(customizeRetryClicked),
            keyEquivalent: ""
        )
        customizeItem.target = self
        menu.addItem(customizeItem)

        return menu
    }

    private func rowHelpText(
        for share: ShareConfig,
        status: MountStatus,
        presentation: ShareStatusPresentation
    ) -> String {
        var parts: [String] = []
        if let diagnosticTooltip = presentation.diagnosticTooltip, !status.isConnected {
            parts.append(diagnosticTooltip)
        }
        if status.isConnected {
            parts.append(String(localized: "Open in Finder"))
        } else if presentation.isRetryAction {
            parts.append(String(localized: "Click to retry immediately"))
        } else {
            parts.append(String(localized: "Click to connect"))
        }
        if let readOnlyNote = share.protocolType.readOnlyNote {
            parts.append(readOnlyNote)
        }
        return parts.joined(separator: "\n")
    }

    @objc private func primaryClicked() {
        onPrimaryAction()
    }

    @objc private func toggleMountClicked() {
        onToggleMountAction()
    }

    @objc private func pauseClicked() {
        onTogglePauseAction()
    }

    @objc private func customizeRetryClicked() {
        onCustomizeRetryAction()
    }
}
