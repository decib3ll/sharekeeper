import AppKit
import os
import ServiceManagement
import UniformTypeIdentifiers

/// General preferences covering Launch at Login, background watchdog interval, configuration import/export, and app metadata.
@MainActor
final class GeneralSettingsViewController: NSViewController {
    private let viewModel: AppViewModel
    private let buildMetadata: AppBuildMetadata
    private var tracker: ObservationTracker?
    private var activationTask: Task<Void, Never>?
    private var activeTransferTask: Task<Void, Never>?
    private var activeUpdateTask: Task<Void, Never>?

    private let developerURL = URL(string: "https://codeberg.org/bell")

    private let launchAtLoginSwitch = NSSwitch()
    private var startupSection: SettingsSectionView?
    private var approvalRow: NSView?
    private var errorRow: NSView?
    private let launchAtLoginErrorLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .statusError
    )

    private let intervalSegmented = NSSegmentedControl()
    private let networkSummaryLabel = AppKitUI.makeLabel("", singleLine: true)
    private let mountAllButton = NSButton(title: String(localized: "Mount All"), target: nil, action: nil)

    private let automaticUpdatesSwitch = NSSwitch()
    private let checkForUpdatesButton = NSButton(title: String(localized: "Check for Updates"), target: nil, action: nil)
    private let updateLastCheckedLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )
    private let updatesDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var configurationSection: SettingsSectionView?
    private let exportConfigButton = NSButton(title: String(localized: "Export Configuration…"), target: nil, action: nil)
    private let importConfigButton = NSButton(title: String(localized: "Import Configuration…"), target: nil, action: nil)
    private let transferSpinner = NSProgressIndicator()
    private let transferProgressLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )
    private var transferBannerRow: NSView?
    private let transferBannerIcon = NSImageView()
    private let transferBannerLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary
    )
    private let transferBannerDismissButton = NSButton(title: String(localized: "Dismiss"), target: nil, action: nil)

    private enum BannerTone {
        case success
        case warning
        case error
    }

    private var isTransferInProgress = false
    private var transferStatusText: String?
    private var transferBannerMessage: (text: String, tone: BannerTone)?

    init(viewModel: AppViewModel, buildMetadata: AppBuildMetadata = .current) {
        self.viewModel = viewModel
        self.buildMetadata = buildMetadata
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        activeTransferTask?.cancel()
        activeUpdateTask?.cancel()
        activationTask?.cancel()
        tracker?.cancel()
    }

    override func loadView() {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 18
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.addSubview(contentStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 20),
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 24),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -24),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -20)
        ])

        let startupSection = makeStartupSection()
        let watchdogSection = makeWatchdogSection()
        let configurationSection = makeConfigurationSection()
        let aboutSection = makeAboutSection()

        contentStack.addArrangedSubview(startupSection)
        contentStack.addArrangedSubview(watchdogSection)
        contentStack.addArrangedSubview(configurationSection)
        contentStack.addArrangedSubview(aboutSection)

        for section in [startupSection, watchdogSection, configurationSection, aboutSection] {
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        startTrackingModelChanges(in: &tracker, viewModel: viewModel) { [weak self] in
            self?.render()
        }
        // Login-item approval can change in System Settings while the pane is open.
        startTrackingAppActivation(in: &activationTask) { [weak self] in
            self?.refreshLaunchAtLoginStatus()
            self?.render()
        }
        refreshLaunchAtLoginStatus()
        render()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopTrackingModelChanges(in: &tracker)
        stopTrackingAppActivation(in: &activationTask)
        activeTransferTask?.cancel()
        activeTransferTask = nil
        activeUpdateTask?.cancel()
        activeUpdateTask = nil
        if isTransferInProgress {
            isTransferInProgress = false
            transferStatusText = nil
            render()
        }
    }

    private func makeStartupSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Startup"))

        launchAtLoginSwitch.controlSize = .small
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(launchAtLoginToggled)
        section.addLabeledRow(title: String(localized: "Launch at Login"), control: launchAtLoginSwitch)

        let approvalContainer = NSView()
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: Design.Icon.caption)
        icon.contentTintColor = .statusWarning
        icon.translatesAutoresizingMaskIntoConstraints = false

        let approvalLabel = AppKitUI.makeLabel(
            String(localized: "Requires approval in System Settings > Login Items."),
            font: Design.Typography.secondary,
            color: .statusWarning
        )
        let openLoginButton = NSButton(
            title: String(localized: "Open Login Items"),
            target: self,
            action: #selector(openLoginItemsClicked)
        )
        openLoginButton.controlSize = .small
        openLoginButton.bezelStyle = .rounded
        openLoginButton.translatesAutoresizingMaskIntoConstraints = false

        approvalContainer.addSubview(icon)
        approvalContainer.addSubview(approvalLabel)
        approvalContainer.addSubview(openLoginButton)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: approvalContainer.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: approvalContainer.centerYAnchor),
            approvalLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            approvalLabel.centerYAnchor.constraint(equalTo: approvalContainer.centerYAnchor),
            approvalLabel.trailingAnchor.constraint(lessThanOrEqualTo: openLoginButton.leadingAnchor, constant: -10),
            openLoginButton.trailingAnchor.constraint(equalTo: approvalContainer.trailingAnchor),
            openLoginButton.topAnchor.constraint(equalTo: approvalContainer.topAnchor),
            openLoginButton.bottomAnchor.constraint(equalTo: approvalContainer.bottomAnchor)
        ])
        let addedApproval = section.addRow(approvalContainer)
        approvalRow = addedApproval
        section.setRow(addedApproval, hidden: true)

        let addedError = section.addRow(launchAtLoginErrorLabel)
        errorRow = addedError
        section.setRow(addedError, hidden: true)
        startupSection = section

        return section
    }

    private func makeWatchdogSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Resilience Watchdog"))

        let intervals = WatchdogInterval.allCases
        intervalSegmented.segmentCount = intervals.count
        intervalSegmented.trackingMode = .selectOne
        for (index, interval) in intervals.enumerated() {
            intervalSegmented.setLabel(interval.label, forSegment: index)
        }
        intervalSegmented.target = self
        intervalSegmented.action = #selector(intervalChanged)
        section.addLabeledRow(title: String(localized: "Check Interval"), control: intervalSegmented)

        let caption = AppKitUI.makeLabel(
            String(localized: "Periodically verifies mounted shares and reconnects dropped or stale volumes, waiting progressively longer between failed attempts."),
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        section.addRow(caption)

        let statusContainer = NSView()
        let prefixLabel = AppKitUI.makeLabel(
            String(localized: "Network Status:"),
            color: .secondaryLabelColor,
            singleLine: true
        )
        prefixLabel.setContentHuggingPriority(.required, for: .horizontal)

        mountAllButton.bezelStyle = .rounded
        mountAllButton.target = self
        mountAllButton.action = #selector(mountAllClicked)
        mountAllButton.translatesAutoresizingMaskIntoConstraints = false
        mountAllButton.setContentHuggingPriority(.required, for: .horizontal)

        statusContainer.addSubview(prefixLabel)
        statusContainer.addSubview(networkSummaryLabel)
        statusContainer.addSubview(mountAllButton)

        NSLayoutConstraint.activate([
            prefixLabel.leadingAnchor.constraint(equalTo: statusContainer.leadingAnchor),
            prefixLabel.centerYAnchor.constraint(equalTo: mountAllButton.centerYAnchor),

            networkSummaryLabel.leadingAnchor.constraint(equalTo: prefixLabel.trailingAnchor, constant: 6),
            networkSummaryLabel.centerYAnchor.constraint(equalTo: mountAllButton.centerYAnchor),
            networkSummaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: mountAllButton.leadingAnchor, constant: -10),

            mountAllButton.trailingAnchor.constraint(equalTo: statusContainer.trailingAnchor),
            mountAllButton.topAnchor.constraint(equalTo: statusContainer.topAnchor),
            mountAllButton.bottomAnchor.constraint(equalTo: statusContainer.bottomAnchor)
        ])
        section.addRow(statusContainer)

        return section
    }

    private func makeConfigurationSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Configuration"))

        exportConfigButton.bezelStyle = .rounded
        exportConfigButton.target = self
        exportConfigButton.action = #selector(exportClicked)
        exportConfigButton.setAccessibilityLabel(String(localized: "Export configuration"))
        exportConfigButton.translatesAutoresizingMaskIntoConstraints = false

        importConfigButton.bezelStyle = .rounded
        importConfigButton.target = self
        importConfigButton.action = #selector(importClicked)
        importConfigButton.setAccessibilityLabel(String(localized: "Import configuration"))
        importConfigButton.translatesAutoresizingMaskIntoConstraints = false

        transferSpinner.style = .spinning
        transferSpinner.controlSize = .small
        transferSpinner.isDisplayedWhenStopped = false
        transferSpinner.translatesAutoresizingMaskIntoConstraints = false

        let controlsRow = NSView()
        controlsRow.addSubview(exportConfigButton)
        controlsRow.addSubview(importConfigButton)
        controlsRow.addSubview(transferSpinner)
        controlsRow.addSubview(transferProgressLabel)

        NSLayoutConstraint.activate([
            exportConfigButton.leadingAnchor.constraint(equalTo: controlsRow.leadingAnchor),
            exportConfigButton.topAnchor.constraint(equalTo: controlsRow.topAnchor),
            exportConfigButton.bottomAnchor.constraint(equalTo: controlsRow.bottomAnchor),

            importConfigButton.leadingAnchor.constraint(equalTo: exportConfigButton.trailingAnchor, constant: 8),
            importConfigButton.centerYAnchor.constraint(equalTo: exportConfigButton.centerYAnchor),

            transferSpinner.leadingAnchor.constraint(equalTo: importConfigButton.trailingAnchor, constant: 12),
            transferSpinner.centerYAnchor.constraint(equalTo: exportConfigButton.centerYAnchor),

            transferProgressLabel.leadingAnchor.constraint(equalTo: transferSpinner.trailingAnchor, constant: 6),
            transferProgressLabel.centerYAnchor.constraint(equalTo: exportConfigButton.centerYAnchor),
            transferProgressLabel.trailingAnchor.constraint(lessThanOrEqualTo: controlsRow.trailingAnchor)
        ])
        section.addRow(controlsRow)

        let caption = AppKitUI.makeLabel(
            String(localized: "Export or import share definitions and preferences as JSON. Saved passwords are excluded by default unless you choose encrypted export."),
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        section.addRow(caption)

        transferBannerIcon.translatesAutoresizingMaskIntoConstraints = false
        transferBannerIcon.setContentHuggingPriority(.required, for: .horizontal)

        transferBannerDismissButton.bezelStyle = .rounded
        transferBannerDismissButton.controlSize = .small
        transferBannerDismissButton.target = self
        transferBannerDismissButton.action = #selector(dismissTransferBannerClicked)
        transferBannerDismissButton.setAccessibilityLabel(String(localized: "Dismiss configuration status message"))
        transferBannerDismissButton.translatesAutoresizingMaskIntoConstraints = false
        transferBannerDismissButton.setContentHuggingPriority(.required, for: .horizontal)

        let bannerContainer = NSView()
        bannerContainer.addSubview(transferBannerIcon)
        bannerContainer.addSubview(transferBannerLabel)
        bannerContainer.addSubview(transferBannerDismissButton)

        NSLayoutConstraint.activate([
            transferBannerIcon.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor),
            transferBannerIcon.topAnchor.constraint(equalTo: bannerContainer.topAnchor, constant: 2),
            transferBannerIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameRow),
            transferBannerIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameRow),

            transferBannerLabel.leadingAnchor.constraint(equalTo: transferBannerIcon.trailingAnchor, constant: 6),
            transferBannerLabel.topAnchor.constraint(equalTo: bannerContainer.topAnchor),
            transferBannerLabel.bottomAnchor.constraint(equalTo: bannerContainer.bottomAnchor),
            transferBannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: transferBannerDismissButton.leadingAnchor, constant: -10),

            transferBannerDismissButton.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor),
            transferBannerDismissButton.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor)
        ])

        let addedBanner = section.addRow(bannerContainer)
        transferBannerRow = addedBanner
        section.setRow(addedBanner, hidden: true)

        configurationSection = section
        return section
    }

    private func makeAboutSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "About"))

        let applicationLabel = AppKitUI.makeLabel(
            buildMetadata.aboutDetailText,
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        applicationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        section.addLabeledRow(
            title: String(localized: "Application"),
            control: applicationLabel
        )

        section.addLabeledRow(
            title: String(localized: "Release Channel"),
            control: AppKitUI.makeLabel(
                buildMetadata.channel.displayName,
                color: .secondaryLabelColor,
                singleLine: true
            )
        )

        if buildMetadata.channel == .beta {
            let caption = AppKitUI.makeLabel(
                String(localized: "Beta builds track the latest tested main branch and may change without a tagged release."),
                font: Design.Typography.secondary,
                color: .statusWarning
            )
            caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            section.addRow(caption)
        }

        if buildMetadata.provenanceURL != nil {
            let sourceTitle = buildMetadata.channel == .beta
                ? String(localized: "Beta Source")
                : String(localized: "Source")
            let linkButton = NSButton(
                title: buildMetadata.provenanceLinkTitle,
                target: self,
                action: #selector(openBuildProvenanceURL)
            )
            linkButton.isBordered = false
            linkButton.attributedTitle = NSAttributedString(
                string: buildMetadata.provenanceLinkTitle,
                attributes: [
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .font: Design.Typography.body
                ]
            )
            linkButton.setAccessibilityLabel(String(localized: "Open the build source reference"))
            section.addLabeledRow(title: sourceTitle, control: linkButton)
        }

        section.addLabeledRow(
            title: String(localized: "Developer"),
            control: AppKitUI.makeLabel("belle", color: .secondaryLabelColor, singleLine: true)
        )

        if developerURL != nil {
            let linkButton = NSButton(
                title: "codeberg.org/bell",
                target: self,
                action: #selector(openDeveloperURL)
            )
            linkButton.isBordered = false
            linkButton.attributedTitle = NSAttributedString(
                string: "codeberg.org/bell",
                attributes: [
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .font: Design.Typography.body
                ]
            )
            section.addLabeledRow(title: String(localized: "Website"), control: linkButton)
        }

        automaticUpdatesSwitch.controlSize = .small
        automaticUpdatesSwitch.target = self
        automaticUpdatesSwitch.action = #selector(automaticUpdatesToggled)
        section.addLabeledRow(
            title: String(localized: "Automatically check for updates"),
            control: automaticUpdatesSwitch
        )

        let updatesCaption = AppKitUI.makeLabel(
            String(localized: "When on, ShareKeeper sends one anonymous HTTPS request per day to Codeberg (GitHub as fallback) to compare release versions. No identifiers or share data are sent."),
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        updatesCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        section.addRow(updatesCaption)

        checkForUpdatesButton.bezelStyle = .rounded
        checkForUpdatesButton.target = self
        checkForUpdatesButton.action = #selector(checkForUpdatesClicked)
        checkForUpdatesButton.setContentHuggingPriority(.required, for: .horizontal)
        updateLastCheckedLabel.setContentHuggingPriority(.required, for: .horizontal)
        let updatesControls = NSStackView(views: [updateLastCheckedLabel, checkForUpdatesButton])
        updatesControls.orientation = .horizontal
        updatesControls.spacing = Design.Spacing.wide
        section.addLabeledRow(
            title: String(localized: "Last checked"),
            control: updatesControls
        )

        return section
    }

    private func render() {
        let current = viewModel.preferences.watchdogInterval
        if let index = WatchdogInterval.allCases.firstIndex(of: current) {
            intervalSegmented.selectedSegment = index
        }
        networkSummaryLabel.stringValue = viewModel.networkSummary
        mountAllButton.isEnabled = !viewModel.isCheckingAll && !viewModel.shares.isEmpty

        let hasAttachedSheet = view.window?.attachedSheet != nil
        let transferControlsEnabled = !isTransferInProgress && !hasAttachedSheet
        exportConfigButton.isEnabled = transferControlsEnabled
        importConfigButton.isEnabled = transferControlsEnabled

        automaticUpdatesSwitch.state = viewModel.automaticUpdateChecksEnabled ? .on : .off
        updateLastCheckedLabel.stringValue = lastCheckedText
        checkForUpdatesButton.isEnabled = viewModel.hasUpdateService && !viewModel.isCheckingForUpdates && !hasAttachedSheet
        checkForUpdatesButton.title = viewModel.isCheckingForUpdates
            ? String(localized: "Checking…")
            : String(localized: "Check for Updates")

        if isTransferInProgress {
            transferSpinner.startAnimation(nil)
            transferProgressLabel.stringValue = transferStatusText ?? ""
            transferProgressLabel.isHidden = false
        } else {
            transferSpinner.stopAnimation(nil)
            transferProgressLabel.stringValue = ""
            transferProgressLabel.isHidden = true
        }

        if let banner = transferBannerMessage {
            let symbolName: String
            let tintColor: NSColor
            switch banner.tone {
            case .success:
                symbolName = "checkmark.circle.fill"
                tintColor = .statusSuccess
            case .warning:
                symbolName = "exclamationmark.triangle.fill"
                tintColor = .statusWarning
            case .error:
                symbolName = "xmark.octagon.fill"
                tintColor = .statusError
            }
            transferBannerIcon.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: Design.Icon.row)
            transferBannerIcon.contentTintColor = tintColor
            transferBannerLabel.stringValue = banner.text
            transferBannerLabel.textColor = tintColor
            configurationSection?.setRow(transferBannerRow, hidden: false)
        } else {
            transferBannerLabel.stringValue = ""
            configurationSection?.setRow(transferBannerRow, hidden: true)
        }
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        let enabled = (status == .enabled || status == .requiresApproval)
        launchAtLoginSwitch.state = enabled ? .on : .off
        startupSection?.setRow(approvalRow, hidden: status != .requiresApproval)
    }

    @objc private func launchAtLoginToggled() {
        let enabled = launchAtLoginSwitch.state == .on
        launchAtLoginErrorLabel.stringValue = ""
        startupSection?.setRow(errorRow, hidden: true)
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginErrorLabel.stringValue = String(localized: "Unable to update Login Item: \(error.localizedDescription)")
            startupSection?.setRow(errorRow, hidden: false)
        }
        refreshLaunchAtLoginStatus()
    }

    @objc private func openLoginItemsClicked() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func intervalChanged() {
        let selected = intervalSegmented.selectedSegment
        guard WatchdogInterval.allCases.indices.contains(selected) else { return }
        let newInterval = WatchdogInterval.allCases[selected]
        Task {
            await viewModel.updateWatchdogInterval(newInterval)
        }
    }

    @objc private func mountAllClicked() {
        Task {
            await viewModel.mountAll()
        }
    }

    @objc private func openBuildProvenanceURL() {
        if let url = buildMetadata.provenanceURL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openDeveloperURL() {
        if let developerURL {
            NSWorkspace.shared.open(developerURL)
        }
    }

    // MARK: - Updates

    private var lastCheckedText: String {
        guard let date = viewModel.lastUpdateCheckDate else {
            return String(localized: "Never")
        }
        return updatesDateFormatter.string(from: date)
    }

    @objc private func automaticUpdatesToggled() {
        let enabled = automaticUpdatesSwitch.state == .on
        viewModel.setAutomaticUpdateChecksEnabled(enabled)
        AppLog.settings.debug("Automatic update checks \(enabled ? "enabled" : "disabled", privacy: .public).")
    }

    @objc private func checkForUpdatesClicked() {
        guard !viewModel.isCheckingForUpdates, viewModel.hasUpdateService else { return }
        render()
        activeUpdateTask?.cancel()
        activeUpdateTask = Task { [weak self] in
            guard let self else { return }
            let status = await self.viewModel.checkForUpdates()
            guard !Task.isCancelled else { return }
            self.render()
            await UpdateDialog.present(
                status ?? .sourceUnavailable,
                installSource: self.viewModel.updateContext?.installSource ?? .manual,
                relativeTo: self.view.window
            )
            self.render()
        }
    }

    // MARK: - Configuration Import / Export

    @objc private func dismissTransferBannerClicked() {
        transferBannerMessage = nil
        render()
    }

    @objc private func exportClicked() {
        guard !isTransferInProgress, view.window?.attachedSheet == nil else { return }

        weak var sheetRef: ConfigurationExportViewController?
        let sheet = ConfigurationExportViewController(
            viewModel: viewModel,
            onConfirmed: { [weak self] includePreferences, includeCredentials, passphrase in
                guard let self else { return }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                self.activeTransferTask?.cancel()
                self.activeTransferTask = Task { [weak self] in
                    guard let self else { return }
                    await self.waitForAttachedSheetToClose()
                    guard !Task.isCancelled else { return }
                    self.presentSavePanel(
                        includePreferences: includePreferences,
                        includeCredentials: includeCredentials,
                        passphrase: passphrase
                    )
                }
            },
            onCancel: { [weak self] in
                guard let self else { return }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                self.scheduleRenderAfterSheetDismissal()
            }
        )
        sheetRef = sheet
        presentAsSheet(sheet)
        render()
    }

    private func presentSavePanel(
        includePreferences: Bool,
        includeCredentials: Bool,
        passphrase: String?
    ) {
        let panel = NSSavePanel()
        panel.title = String(localized: "Export ShareKeeper Configuration")
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = Self.defaultExportFilename()

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                self.render()
                return
            }

            self.isTransferInProgress = true
            self.transferStatusText = includeCredentials
                ? String(localized: "Encrypting and exporting configuration…")
                : String(localized: "Exporting configuration…")
            self.transferBannerMessage = nil
            self.render()

            self.activeTransferTask?.cancel()
            self.activeTransferTask = Task { [weak self] in
                guard let self else { return }
                let result = await self.viewModel.exportConfiguration(
                    to: url,
                    includePreferences: includePreferences,
                    includeCredentials: includeCredentials,
                    passphrase: passphrase
                )
                guard !Task.isCancelled else { return }
                self.isTransferInProgress = false
                self.transferStatusText = nil

                switch result {
                case let .success(output):
                    if includeCredentials {
                        if output.skippedCredentialCount > 0 {
                            self.showTransferBanner(
                                String(
                                    localized: "Exported \(output.shareCount) shares with encrypted credentials (\(output.skippedCredentialCount) without a saved password skipped)."
                                ),
                                tone: .warning
                            )
                        } else {
                            self.showTransferBanner(
                                String(
                                    localized: "Exported \(output.shareCount) shares with encrypted credentials."
                                ),
                                tone: .success
                            )
                        }
                    } else {
                        self.showTransferBanner(
                            String(
                                localized: "Exported \(output.shareCount) shares (credentials excluded)."
                            ),
                            tone: .success
                        )
                    }

                case let .failure(error):
                    self.showTransferBanner(error.localizedDescription, tone: .error)
                }
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
            render()
        } else {
            let response = panel.runModal()
            handleSelection(response)
        }
    }

    @objc private func importClicked() {
        guard !isTransferInProgress, view.window?.attachedSheet == nil else { return }

        let panel = NSOpenPanel()
        panel.title = String(localized: "Import ShareKeeper Configuration")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                self.render()
                return
            }
            self.beginImportRead(from: url)
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
            render()
        } else {
            let response = panel.runModal()
            handleSelection(response)
        }
    }

    private func beginImportRead(from url: URL) {
        activeTransferTask?.cancel()
        isTransferInProgress = true
        transferStatusText = String(localized: "Reading configuration file…")
        transferBannerMessage = nil
        render()

        activeTransferTask = Task { [weak self] in
            guard let self else { return }
            let readResult = await self.viewModel.readConfigurationFile(at: url)
            guard !Task.isCancelled else { return }

            let data: Data
            switch readResult {
            case let .success(loadedData):
                data = loadedData
            case let .failure(error):
                self.isTransferInProgress = false
                self.transferStatusText = nil
                self.showTransferBanner(error.localizedDescription, tone: .error)
                return
            }

            self.transferStatusText = String(localized: "Validating configuration…")
            self.render()

            let previewResult = await self.viewModel.previewConfigurationImport(
                data: data,
                passphrase: nil,
                allowMissingDecryptedCredentials: false
            )
            if Task.isCancelled {
                if case let .success(preview) = previewResult {
                    await self.viewModel.cancelConfigurationImportPreview(id: preview.previewID)
                }
                return
            }

            self.isTransferInProgress = false
            self.transferStatusText = nil
            self.render()

            switch previewResult {
            case let .success(preview):
                self.presentImportPreviewSheet(preview)

            case .failure(.passphraseRequired):
                self.presentPassphraseSheet(for: data)

            case let .failure(error):
                self.showTransferBanner(error.localizedDescription, tone: .error)
            }
        }
    }

    private func presentPassphraseSheet(for configurationData: Data) {
        weak var sheetRef: ConfigurationPassphraseViewController?
        let sheet = ConfigurationPassphraseViewController(
            viewModel: viewModel,
            configurationData: configurationData,
            onPreviewReady: { [weak self, viewModel] preview in
                guard let self else {
                    Task { @MainActor in
                        await viewModel.cancelConfigurationImportPreview(id: preview.previewID)
                    }
                    return
                }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                self.activeTransferTask?.cancel()
                self.activeTransferTask = Task { [weak self] in
                    guard let self else { return }
                    await self.waitForAttachedSheetToClose()
                    if Task.isCancelled {
                        await self.viewModel.cancelConfigurationImportPreview(id: preview.previewID)
                        return
                    }
                    self.presentImportPreviewSheet(preview)
                }
            },
            onCancel: { [weak self] in
                guard let self else { return }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                self.scheduleRenderAfterSheetDismissal()
            }
        )
        sheetRef = sheet
        presentAsSheet(sheet)
        render()
    }

    private func presentImportPreviewSheet(_ preview: ConfigurationImportPreview) {
        weak var sheetRef: ConfigurationImportViewController?
        let sheet = ConfigurationImportViewController(
            viewModel: viewModel,
            preview: preview,
            onCompleted: { [weak self] result in
                guard let self else { return }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                if !result.warnings.isEmpty {
                    let message = "\(result.summaryMessage) \(result.warnings[0])"
                    self.showTransferBanner(message, tone: .warning)
                } else {
                    self.showTransferBanner(result.summaryMessage, tone: .success)
                }
                self.scheduleRenderAfterSheetDismissal()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                if let sheetRef {
                    self.dismiss(sheetRef)
                }
                self.scheduleRenderAfterSheetDismissal()
            }
        )
        sheetRef = sheet
        presentAsSheet(sheet)
        render()
    }

    private func showTransferBanner(_ text: String, tone: BannerTone) {
        transferBannerMessage = (text: text, tone: tone)
        render()
    }

    private func scheduleRenderAfterSheetDismissal() {
        activeTransferTask?.cancel()
        activeTransferTask = Task { [weak self] in
            guard let self else { return }
            await self.waitForAttachedSheetToClose()
            guard !Task.isCancelled else { return }
            self.render()
        }
    }

    private func waitForAttachedSheetToClose() async {
        while view.window?.attachedSheet != nil && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    private static func defaultExportFilename() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dateString = formatter.string(from: Date())
        return "ShareKeeper-Configuration-\(dateString).json"
    }
}
