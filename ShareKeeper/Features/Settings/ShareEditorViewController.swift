import AppKit

/// Multi-protocol share configuration form supporting port overrides, guest mode,
/// Keychain credentials, Wi-Fi SSID filters, and live connection testing.
@MainActor
final class ShareEditorViewController: NSViewController, NSTextFieldDelegate {
    private let viewModel: AppViewModel
    private var originalShare: ShareConfig
    private let isNewShare: Bool
    private let adoptionMountPoint: URL?
    private let adoptedUsesAppleIDAuth: Bool
    private let onSaved: (UUID) -> Void
    private let onCancelNew: (() -> Void)?

    private static let diagnosticsDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var tracker: ObservationTracker?
    private var passwordLoadTask: Task<Void, Never>?
    private var ssidTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var mountCheckTask: Task<Void, Never>?
    private var lastCheckedVolumeRevision = -1
    private var countdownTask: Task<Void, Never>?
    private var diagnosticsCopyResetTask: Task<Void, Never>?

    private var draft: ShareConfig
    private var previousProtocol: ShareProtocol
    private var isAdoptedMountDisconnected = false

    /// Test/diagnostic view of the adoption banner state.
    var isAdoptedMountCurrentlyDisconnected: Bool { isAdoptedMountDisconnected }

    /// Test/diagnostic views of external-change conflict detection.
    var externalChangeNoticeText: String? { externalChangeNotice }
    var hasLocalEdits: Bool { hasUnsavedChanges }
    var isReloadBannerVisible: Bool { !bannerReloadButton.isHidden && !bannerContainer.isHidden }
    var hostFieldValue: String { hostField.stringValue }
    var displayNameFieldValue: String { displayNameField.stringValue }

    /// Test hook: simulates the user typing into the host field, making the form dirty.
    func setHostTextForTesting(_ text: String) {
        hostField.stringValue = text
        syncDraftFromFields()
        updateUIState()
    }

    /// Test hook: invokes the banner's reload action exactly as a click would.
    func clickReloadBannerForTesting() { bannerReloadButton.performClick(nil) }

    var isLoadingPasswordForTesting: Bool { isLoadingPassword }

    private var loadedPassword = ""
    private var passwordLoadError: String?
    private var saveError: String?
    private var testResult: ConnectionTestResult?
    private var isTesting = false
    private var isSaving = false
    private var isLoadingPassword: Bool
    private var isResolvingSSID = false
    private var ssidNotice: String?
    private var ssidPermissionDenied = false
    private var lastDestinationKey: String

    // Controls
    var adoptionSection: SettingsSectionView?
    let adoptionIcon = NSImageView()
    let adoptionTitleLabel = AppKitUI.makeLabel("", font: Design.Typography.sectionHeader, singleLine: true)
    let adoptionDetailLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    var diagnosticsSection: SettingsSectionView?
    let diagnosticsIcon = NSImageView()
    let diagnosticsStageLabel = AppKitUI.makeLabel("", font: Design.Typography.sectionHeader)
    let diagnosticsSummaryLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .labelColor)
    let diagnosticsNextStepLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    var diagnosticsTimestampsRow: NSView?
    let diagnosticsTimestampsLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    let diagnosticsRetryButton = NSButton(title: String(localized: "Retry Now"), target: nil, action: nil)
    let diagnosticsCopyReportButton = NSButton(title: String(localized: "Copy Diagnostic Report"), target: nil, action: nil)

    private struct PathRowEntry {
        let container: NSStackView
        let field: NSTextField
        let removeButton: NSButton
    }

    var connectionSection: SettingsSectionView?
    var credentialsSection: SettingsSectionView?
    let displayNameField = NSTextField()
    let protocolPopUp = NSPopUpButton()
    var readOnlyNoteRow: NSView?
    let readOnlyNoteLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    let hostField = NSTextField()
    let portField = NSTextField()
    let portResetButton = NSButton(title: String(localized: "Reset"), target: nil, action: nil)
    var portValidationRow: NSView?
    let portValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    let sharePathTitleLabel = AppKitUI.makeLabel("", singleLine: true)
    let sharePathsStack = NSStackView()
    private var pathRowEntries: [PathRowEntry] = []
    let addPathButton = NSButton(title: String(localized: "Add Path"), target: nil, action: nil)
    var pathValidationRow: NSView?
    let pathValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    var smbRootNoteRow: NSView?
    var mountURLRow: NSView?
    let mountURLTitleLabel = AppKitUI.makeLabel(String(localized: "Mount URL"), singleLine: true)
    let mountURLLabel = AppKitUI.makeLabel(
        "",
        font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
        color: .secondaryLabelColor
    )

    let guestSwitch = NSSwitch()
    var appleIDNoteRow: NSView?
    let appleIDNoteLabel = AppKitUI.makeLabel(
        String(localized: "Mounted with Apple ID authentication. Enter a Registered User username and password for automatic reconnect, or enable Guest / Anonymous Access."),
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    var usernameRow: NSView?
    let usernameField = NSTextField()
    var passwordRow: NSView?
    let passwordField = NSSecureTextField()
    var passwordStatusRow: NSView?
    let passwordSpinner = NSProgressIndicator()
    let passwordStatusLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    let wifiSSIDField = NSTextField()
    let useCurrentSSIDButton = NSButton(title: String(localized: "Use Current"), target: nil, action: nil)
    let ssidSpinner = NSProgressIndicator()
    let ssidNoteLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    let locationSettingsButton = NSButton(title: String(localized: "Location Settings"), target: nil, action: nil)

    var reconnectSection: SettingsSectionView?
    var reconnectStatusRow: NSView?
    let reconnectStatusIcon = NSImageView()
    let reconnectStatusSpinner = NSProgressIndicator()
    let reconnectStatusLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary)
    let retryNowButton = NSButton(title: String(localized: "Retry Now"), target: nil, action: nil)
    let pauseAutoReconnectSwitch = NSSwitch()
    let retryModePopUp = NSPopUpButton()
    var initialDelayRow: NSView?
    let initialDelayField = NSTextField()
    let initialDelayStepper = NSStepper()
    var maxDelayRow: NSView?
    let maxDelayField = NSTextField()
    let maxDelayStepper = NSStepper()
    var fixedIntervalRow: NSView?
    let fixedIntervalField = NSTextField()
    let fixedIntervalStepper = NSStepper()
    var retryDelayValidationRow: NSView?
    let retryDelayValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    let limitRetriesSwitch = NSSwitch()
    var maxAttemptsRow: NSView?
    let maxAttemptsField = NSTextField()
    let maxAttemptsStepper = NSStepper()
    var maxAttemptsValidationRow: NSView?
    let maxAttemptsValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    let retrySummaryLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    let bannerDivider = AppKitUI.makeSeparator()
    let bannerContainer = NSView()
    let bannerIcon = NSImageView()
    let bannerLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary)
    let bannerReloadButton = NSButton(title: String(localized: "Reload Saved Settings"), target: nil, action: nil)

    /// Banner tones for the editor's single result strip.
    private enum BannerTone {
        case success
        case warning
        case error
    }

    /// Set when the saved share changed elsewhere (import, another pane) while this form holds
    /// unsaved edits, so the user can reload instead of silently overwriting.
    private var externalChangeNotice: String?
    private var savedShareStillExists = true

    let testButton = NSButton(title: String(localized: "Test Connection"), target: nil, action: nil)
    let secondaryButton = NSButton(title: "", target: nil, action: nil)
    let saveButton = NSButton(title: "", target: nil, action: nil)

    init(
        viewModel: AppViewModel,
        share: ShareConfig,
        isNewShare: Bool,
        adoptionMountPoint: URL? = nil,
        adoptedUsesAppleIDAuth: Bool = false,
        onSaved: @escaping (UUID) -> Void,
        onCancelNew: (() -> Void)?
    ) {
        self.viewModel = viewModel
        self.originalShare = share
        self.isNewShare = isNewShare
        self.adoptionMountPoint = adoptionMountPoint?.standardizedFileURL
        self.adoptedUsesAppleIDAuth = adoptedUsesAppleIDAuth
        self.onSaved = onSaved
        self.onCancelNew = onCancelNew
        self.draft = share
        self.previousProtocol = share.protocolType
        self.isLoadingPassword = !isNewShare
        self.lastDestinationKey = share.destinationKey
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        passwordLoadTask?.cancel()
        ssidTask?.cancel()
        testTask?.cancel()
        saveTask?.cancel()
        mountCheckTask?.cancel()
        countdownTask?.cancel()
        diagnosticsCopyResetTask?.cancel()
        tracker?.cancel()
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        let sectionsStack = NSStackView()
        sectionsStack.orientation = .vertical
        sectionsStack.alignment = .leading
        sectionsStack.spacing = 18
        sectionsStack.detachesHiddenViews = true
        sectionsStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.addSubview(sectionsStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            sectionsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 18),
            sectionsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 20),
            sectionsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -20),
            sectionsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -18)
        ])

        var sections: [SettingsSectionView] = []
        if isAdopting {
            let adoptionBanner = makeAdoptionSection()
            sections.append(adoptionBanner)
            sectionsStack.addArrangedSubview(adoptionBanner)
        }

        let diagnosticsSection = makeDiagnosticsSection()
        let connectionSection = makeConnectionSection()
        let credentialsSection = makeCredentialsSection()
        let networkSection = makeNetworkSection()
        let reconnectSection = makeReconnectSection()
        sections.append(contentsOf: [diagnosticsSection, connectionSection, credentialsSection, networkSection, reconnectSection])

        sectionsStack.addArrangedSubview(diagnosticsSection)
        sectionsStack.addArrangedSubview(connectionSection)
        sectionsStack.addArrangedSubview(credentialsSection)
        sectionsStack.addArrangedSubview(networkSection)
        sectionsStack.addArrangedSubview(reconnectSection)
        for section in sections {
            section.widthAnchor.constraint(equalTo: sectionsStack.widthAnchor).isActive = true
        }

        setupBanner()
        let footerDivider = AppKitUI.makeSeparator()
        let footerBar = makeFooterBar()

        let bottomStack = NSStackView(views: [scrollView, bannerDivider, bannerContainer, footerDivider, footerBar])
        bottomStack.orientation = .vertical
        bottomStack.alignment = .leading
        bottomStack.spacing = 0
        bottomStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(bottomStack)
        NSLayoutConstraint.activate([
            bottomStack.topAnchor.constraint(equalTo: root.topAnchor),
            bottomStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomStack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        for item in [scrollView, bannerDivider, bannerContainer, footerDivider, footerBar] {
            item.widthAnchor.constraint(equalTo: bottomStack.widthAnchor).isActive = true
        }

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        populateInitialFields()
        updateUIState()

        reloadSavedPassword()

        if isAdopting {
            refreshAdoptedMountPresence()
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        startTrackingModelChanges(
            in: &tracker,
            viewModel: viewModel,
            includesVolumeChanges: isAdopting
        ) { [weak self] in
            self?.handleViewModelDidUpdate()
        }
        handleViewModelDidUpdate()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopTrackingModelChanges(in: &tracker)
        countdownTask?.cancel()
        countdownTask = nil
    }

    // MARK: - State Synchronization

    private func populateInitialFields() {
        displayNameField.stringValue = draft.displayName
        if let index = ShareProtocol.allCases.firstIndex(of: draft.protocolType) {
            protocolPopUp.selectItem(at: index)
        }
        hostField.stringValue = draft.host
        portField.stringValue = draft.portOverride.map(String.init) ?? ""
        rebuildPathRows(with: draft.sharePaths)
        guestSwitch.state = draft.isGuestOrAnonymous ? .on : .off
        usernameField.stringValue = draft.username
        wifiSSIDField.stringValue = draft.wifiSSIDFilter ?? ""

        pauseAutoReconnectSwitch.state = draft.isAutoReconnectPaused ? .on : .off
        if let modeIndex = RetryBackoffMode.allCases.firstIndex(of: draft.retryPolicy.mode) {
            retryModePopUp.selectItem(at: modeIndex)
        }
        initialDelayField.stringValue = String(draft.retryPolicy.initialDelaySeconds)
        initialDelayStepper.integerValue = draft.retryPolicy.initialDelaySeconds
        maxDelayField.stringValue = String(draft.retryPolicy.maxDelaySeconds)
        maxDelayStepper.integerValue = draft.retryPolicy.maxDelaySeconds
        fixedIntervalField.stringValue = String(draft.retryPolicy.fixedIntervalSeconds)
        fixedIntervalStepper.integerValue = draft.retryPolicy.fixedIntervalSeconds

        if let maxAttempts = draft.retryPolicy.maxAttempts {
            limitRetriesSwitch.state = .on
            maxAttemptsField.stringValue = String(maxAttempts)
            maxAttemptsStepper.integerValue = maxAttempts
        } else {
            limitRetriesSwitch.state = .off
            maxAttemptsField.stringValue = "5"
            maxAttemptsStepper.integerValue = 5
        }
    }

    private func rebuildPathRows(with paths: [String]) {
        for entry in pathRowEntries {
            sharePathsStack.removeArrangedSubview(entry.container)
            entry.container.removeFromSuperview()
        }
        pathRowEntries.removeAll()

        let initialPaths = paths.isEmpty ? [""] : paths
        for path in initialPaths {
            appendPathRow(with: path)
        }
        updatePathRowChrome()
    }

    @discardableResult
    private func appendPathRow(with value: String) -> PathRowEntry {
        let field = NSTextField()
        configureTextField(field, placeholder: draft.protocolType.sharePathPlaceholder, disableAutocorrect: true)
        field.stringValue = value

        let removeButton = NSButton()
        removeButton.image = AppKitUI.makeSymbolImage(named: "minus.circle", pointSize: Design.Icon.row)
        removeButton.isBordered = false
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.toolTip = String(localized: "Remove Path")
        removeButton.setAccessibilityLabel(String(localized: "Remove Path"))
        removeButton.target = self
        removeButton.action = #selector(removePathClicked(_:))
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            removeButton.widthAnchor.constraint(equalToConstant: 20),
            removeButton.heightAnchor.constraint(equalToConstant: 20)
        ])

        let rowStack = NSStackView(views: [field, removeButton])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 6
        rowStack.detachesHiddenViews = true
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        sharePathsStack.addArrangedSubview(rowStack)
        rowStack.widthAnchor.constraint(equalTo: sharePathsStack.widthAnchor).isActive = true

        let entry = PathRowEntry(container: rowStack, field: field, removeButton: removeButton)
        pathRowEntries.append(entry)
        return entry
    }

    private func updatePathRowChrome() {
        let showRemove = pathRowEntries.count > 1
        for entry in pathRowEntries {
            entry.field.placeholderString = draft.protocolType.sharePathPlaceholder
            entry.removeButton.isHidden = !showRemove
        }
    }

    private func syncDraftFromFields() {
        draft.displayName = displayNameField.stringValue
        let selectedIndex = protocolPopUp.indexOfSelectedItem
        if ShareProtocol.allCases.indices.contains(selectedIndex) {
            draft.protocolType = ShareProtocol.allCases[selectedIndex]
        }
        draft.host = hostField.stringValue
        if pathRowEntries.count == 1,
           pathRowEntries[0].field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.sharePaths = []
        } else {
            draft.sharePaths = pathRowEntries.map { $0.field.stringValue }
        }
        draft.isGuestOrAnonymous = guestSwitch.state == .on
        draft.username = usernameField.stringValue
        draft.isAutoReconnectPaused = pauseAutoReconnectSwitch.state == .on
        draft.retryPolicy = builtRetryPolicy
    }

    private var selectedRetryMode: RetryBackoffMode {
        let modeIndex = retryModePopUp.indexOfSelectedItem
        if RetryBackoffMode.allCases.indices.contains(modeIndex) {
            return RetryBackoffMode.allCases[modeIndex]
        }
        return draft.retryPolicy.mode
    }

    private func parsedInt(from field: NSTextField) -> Int? {
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed)
    }

    private var builtRetryPolicy: ShareRetryPolicy {
        let initialDelay = parsedInt(from: initialDelayField) ?? draft.retryPolicy.initialDelaySeconds
        let maxDelay = parsedInt(from: maxDelayField) ?? draft.retryPolicy.maxDelaySeconds
        let fixedInterval = parsedInt(from: fixedIntervalField) ?? draft.retryPolicy.fixedIntervalSeconds
        let maxAttempts: Int? = limitRetriesSwitch.state == .on
            ? (parsedInt(from: maxAttemptsField) ?? draft.retryPolicy.maxAttempts ?? 5)
            : nil

        return ShareRetryPolicy(
            mode: selectedRetryMode,
            initialDelaySeconds: initialDelay,
            maxDelaySeconds: maxDelay,
            fixedIntervalSeconds: fixedInterval,
            maxAttempts: maxAttempts
        )
    }

    private var builtDraft: ShareConfig {
        var copy = draft
        let trimmedPort = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = UInt16(trimmedPort), parsed > 0 {
            copy.portOverride = parsed
        } else {
            copy.portOverride = nil
        }

        let trimmedSSID = wifiSSIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.wifiSSIDFilter = trimmedSSID.isEmpty ? nil : trimmedSSID
        copy.isAutoReconnectPaused = pauseAutoReconnectSwitch.state == .on
        copy.retryPolicy = builtRetryPolicy
        return copy
    }

    private var portValidationMessage: String? {
        let trimmed = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let port = UInt16(trimmed), port > 0 else {
            return String(localized: "Enter a port between 1 and 65535.")
        }
        return nil
    }

    private var pathValidationMessage: String? {
        if pathRowEntries.count > 1,
           pathRowEntries.contains(where: { ShareProtocol.normalizeSharePathInput($0.field.stringValue).isEmpty }) {
            return String(localized: "Enter a path for each row, or remove unused path rows.")
        }
        if builtDraft.hasDuplicateSharePaths {
            return String(localized: "Duplicate paths are listed. Remove duplicate entries.")
        }
        return nil
    }

    private var retryDelayValidationMessage: String? {
        let range = ShareRetryPolicy.minimumDelaySeconds...ShareRetryPolicy.maximumDelaySeconds
        switch selectedRetryMode {
        case .standard:
            return nil
        case .exponential:
            guard let initialDelay = parsedInt(from: initialDelayField), range.contains(initialDelay) else {
                return String(localized: "Enter an initial delay between 1 and 3600 seconds.")
            }
            guard let maxDelay = parsedInt(from: maxDelayField), range.contains(maxDelay) else {
                return String(localized: "Enter a maximum delay between 1 and 3600 seconds.")
            }
            if maxDelay < initialDelay {
                return String(localized: "Maximum delay must be at least the initial delay.")
            }
            return nil
        case .fixed:
            guard let fixedInterval = parsedInt(from: fixedIntervalField), range.contains(fixedInterval) else {
                return String(localized: "Enter a retry interval between 1 and 3600 seconds.")
            }
            return nil
        }
    }

    private var maxAttemptsValidationMessage: String? {
        guard limitRetriesSwitch.state == .on else { return nil }
        let range = ShareRetryPolicy.minimumMaxAttempts...ShareRetryPolicy.maximumMaxAttempts
        guard let attempts = parsedInt(from: maxAttemptsField), range.contains(attempts) else {
            return String(localized: "Enter a retry limit between 1 and 99 retries.")
        }
        return nil
    }

    private var isAdopting: Bool {
        adoptionMountPoint != nil
    }

    private var requiresPasswordForAdoption: Bool {
        isAdopting && !builtDraft.isGuestOrAnonymous
    }

    private var isMissingRequiredPassword: Bool {
        requiresPasswordForAdoption && passwordField.stringValue.isEmpty
    }

    private var canTestConnection: Bool {
        builtDraft.isValidConfiguration && portValidationMessage == nil && pathValidationMessage == nil
    }

    private var isFormValid: Bool {
        canTestConnection
            && !isMissingRequiredPassword
            && retryDelayValidationMessage == nil
            && maxAttemptsValidationMessage == nil
    }

    private var hasUnsavedChanges: Bool {
        if isNewShare {
            return true
        }
        return builtDraft != originalShare || passwordField.stringValue != loadedPassword
    }

    /// Re-checks whether the mount being adopted is still present. Driven by
    /// `AppViewModel.volumeRevision`, so the editor needs no `NSWorkspace` observer of its own.
    private func refreshAdoptedMountPresence() {
        guard let mountPoint = adoptionMountPoint else { return }
        lastCheckedVolumeRevision = viewModel.volumeRevision
        mountCheckTask?.cancel()
        mountCheckTask = Task { [weak self] in
            guard let self else { return }
            let stillActive = await self.viewModel.isMountStillActive(at: mountPoint)
            guard !Task.isCancelled else { return }
            self.isAdoptedMountDisconnected = !stillActive
            self.updateUIState()
        }
    }

    private func updateUIState() {
        syncDraftFromFields()
        let candidate = builtDraft

        if candidate.destinationKey != lastDestinationKey {
            lastDestinationKey = candidate.destinationKey
            testResult = nil
            saveError = nil
        }

        if let adoptionMountPoint {
            if isAdoptedMountDisconnected {
                adoptionIcon.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: Design.Icon.title)
                adoptionIcon.contentTintColor = .statusWarning
                adoptionTitleLabel.stringValue = String(localized: "Active Mount Disconnected")
                adoptionDetailLabel.stringValue = String(
                    localized: "The mount at \(adoptionMountPoint.path) is no longer mounted. You can still save these verified settings and ShareKeeper will reconnect it automatically."
                )
            } else {
                adoptionIcon.image = AppKitUI.makeSymbolImage(named: "externaldrive.connected.to.line.below", pointSize: Design.Icon.title)
                adoptionIcon.contentTintColor = .statusSuccess
                adoptionTitleLabel.stringValue = String(localized: "Adopting Active Mount")
                adoptionDetailLabel.stringValue = String(
                    localized: "Mounted at \(adoptionMountPoint.path). Verify the detected connection details and enter required credentials below. ShareKeeper will adopt this share without interrupting the active connection."
                )
            }
        }

        // Connection section
        if let readOnlyNote = draft.protocolType.readOnlyNote {
            readOnlyNoteLabel.stringValue = readOnlyNote
            connectionSection?.setRow(readOnlyNoteRow, hidden: false)
        } else {
            connectionSection?.setRow(readOnlyNoteRow, hidden: true)
        }

        portField.placeholderString = String(localized: "Default (\(draft.protocolType.defaultPort))")
        portResetButton.isHidden = portField.stringValue.isEmpty

        if let portMsg = portValidationMessage {
            portValidationLabel.stringValue = portMsg
            connectionSection?.setRow(portValidationRow, hidden: false)
        } else {
            connectionSection?.setRow(portValidationRow, hidden: true)
        }

        sharePathTitleLabel.stringValue = pathRowEntries.count > 1
            ? draft.protocolType.sharePathPluralLabel
            : draft.protocolType.sharePathLabel
        updatePathRowChrome()

        if let pathMsg = pathValidationMessage {
            pathValidationLabel.stringValue = pathMsg
            connectionSection?.setRow(pathValidationRow, hidden: false)
        } else {
            connectionSection?.setRow(pathValidationRow, hidden: true)
        }

        connectionSection?.setRow(
            smbRootNoteRow,
            hidden: !(draft.protocolType == .smb && candidate.isServerRoot && pathRowEntries.count == 1)
        )

        let urlPreviews = candidate.mountURLs.map(\.absoluteString)
        if !urlPreviews.isEmpty {
            mountURLTitleLabel.stringValue = urlPreviews.count > 1
                ? String(localized: "Mount URLs")
                : String(localized: "Mount URL")
            mountURLLabel.stringValue = urlPreviews.joined(separator: "\n")
            connectionSection?.setRow(mountURLRow, hidden: false)
        } else {
            connectionSection?.setRow(mountURLRow, hidden: true)
        }

        // Credentials section
        let showAuthFields = !draft.isGuestOrAnonymous
        credentialsSection?.setRow(appleIDNoteRow, hidden: !(adoptedUsesAppleIDAuth && showAuthFields))
        credentialsSection?.setRow(usernameRow, hidden: !showAuthFields)
        credentialsSection?.setRow(passwordRow, hidden: !showAuthFields)

        if showAuthFields && isLoadingPassword {
            credentialsSection?.setRow(passwordStatusRow, hidden: false)
            passwordSpinner.startAnimation(nil)
            passwordStatusLabel.stringValue = String(localized: "Loading saved password…")
            passwordStatusLabel.textColor = .secondaryLabelColor
        } else if showAuthFields, let passwordLoadError {
            credentialsSection?.setRow(passwordStatusRow, hidden: false)
            passwordSpinner.stopAnimation(nil)
            passwordStatusLabel.stringValue = passwordLoadError
            passwordStatusLabel.textColor = .statusError
        } else if showAuthFields && isMissingRequiredPassword {
            credentialsSection?.setRow(passwordStatusRow, hidden: false)
            passwordSpinner.stopAnimation(nil)
            passwordStatusLabel.stringValue = String(localized: "Enter a password or enable Guest / Anonymous Access before saving.")
            passwordStatusLabel.textColor = .statusWarning
        } else {
            passwordSpinner.stopAnimation(nil)
            credentialsSection?.setRow(passwordStatusRow, hidden: true)
        }

        // Network Filter section
        useCurrentSSIDButton.isHidden = isResolvingSSID
        useCurrentSSIDButton.isEnabled = !isResolvingSSID
        if isResolvingSSID {
            ssidSpinner.startAnimation(nil)
        } else {
            ssidSpinner.stopAnimation(nil)
        }

        if let ssidNotice {
            ssidNoteLabel.stringValue = ssidNotice
            ssidNoteLabel.textColor = .statusWarning
            locationSettingsButton.isHidden = !ssidPermissionDenied
        } else {
            ssidNoteLabel.stringValue = String(localized: "If set, ShareKeeper only attempts mounting when connected to this Wi-Fi network.")
            ssidNoteLabel.textColor = .secondaryLabelColor
            locationSettingsButton.isHidden = true
        }

        // Automatic Reconnect section
        let mode = selectedRetryMode
        reconnectSection?.setRow(initialDelayRow, hidden: mode != .exponential)
        reconnectSection?.setRow(maxDelayRow, hidden: mode != .exponential)
        reconnectSection?.setRow(fixedIntervalRow, hidden: mode != .fixed)

        if let delayValidation = retryDelayValidationMessage {
            retryDelayValidationLabel.stringValue = delayValidation
            reconnectSection?.setRow(retryDelayValidationRow, hidden: false)
        } else {
            reconnectSection?.setRow(retryDelayValidationRow, hidden: true)
        }

        let limitEnabled = limitRetriesSwitch.state == .on
        reconnectSection?.setRow(maxAttemptsRow, hidden: !limitEnabled)
        if let attemptsValidation = maxAttemptsValidationMessage {
            maxAttemptsValidationLabel.stringValue = attemptsValidation
            reconnectSection?.setRow(maxAttemptsValidationRow, hidden: false)
        } else {
            reconnectSection?.setRow(maxAttemptsValidationRow, hidden: true)
        }

        if candidate.isAutoReconnectPaused {
            retrySummaryLabel.stringValue = String(
                localized: "Automatic reconnect is paused for this share. You can still mount or retry it manually."
            )
        } else {
            retrySummaryLabel.stringValue = candidate.retryPolicy.summaryDescription
        }
        updateDiagnosticsSection()
        updateReconnectStatusRow()

        // Result banner
        let bannerContent: (message: String, tone: BannerTone)?
        if let saveError {
            bannerContent = (saveError, .error)
        } else if let externalChangeNotice {
            bannerContent = (externalChangeNotice, .warning)
        } else if let testResult {
            bannerContent = (testResult.message, testResult.success ? .success : .error)
        } else {
            bannerContent = nil
        }

        if let bannerContent {
            let symbolName: String
            let tintColor: NSColor
            switch bannerContent.tone {
            case .success:
                symbolName = "checkmark.circle.fill"
                tintColor = .statusSuccess
            case .warning:
                symbolName = "exclamationmark.triangle.fill"
                tintColor = .statusWarning
            case .error:
                symbolName = "exclamationmark.triangle.fill"
                tintColor = .statusError
            }
            bannerDivider.isHidden = false
            bannerContainer.isHidden = false
            bannerIcon.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: Design.Icon.caption)
            bannerIcon.contentTintColor = tintColor
            bannerLabel.stringValue = bannerContent.message
            bannerLabel.textColor = tintColor
            bannerReloadButton.isHidden = bannerContent.tone != .warning
            bannerContainer.setAccessibilityLabel(bannerContent.message)
        } else {
            bannerDivider.isHidden = true
            bannerContainer.isHidden = true
            bannerReloadButton.isHidden = true
        }

        updateFooterButtons()
    }

    private func handleViewModelDidUpdate() {
        if isAdopting, viewModel.volumeRevision != lastCheckedVolumeRevision {
            refreshAdoptedMountPresence()
        }

        syncWithSavedConfiguration()
        updateDiagnosticsSection()
        updateReconnectStatusRow()
        updateFooterButtons()
    }

    /// Reconciles the form against the saved share.
    ///
    /// An import, a menu bar action, or another pane can change the share while this editor is
    /// open. Without local edits the form adopts the saved state; with local edits the user is
    /// warned instead of having their typing — or theirs — silently overwritten.
    private func syncWithSavedConfiguration() {
        guard !isNewShare else { return }
        let noticeBefore = externalChangeNotice

        if let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) {
            savedShareStillExists = true
            if latestShare != originalShare {
                if hasUnsavedChanges {
                    externalChangeNotice = String(
                        localized: "These settings changed elsewhere while you were editing. Reload the saved settings before saving, or your changes will replace theirs."
                    )
                } else {
                    originalShare = latestShare
                    draft = latestShare
                    previousProtocol = latestShare.protocolType
                    lastDestinationKey = latestShare.destinationKey
                    externalChangeNotice = nil
                    populateInitialFields()
                    testResult = nil
                    updateUIState()
                    reloadSavedPassword()
                }
            } else {
                externalChangeNotice = nil
            }
        } else if savedShareStillExists {
            savedShareStillExists = false
            externalChangeNotice = String(
                localized: "This share was removed while you were editing. Saving will add it again."
            )
        }

        // The banner lives in `updateUIState`; redraw when the conflict state flipped.
        if externalChangeNotice != noticeBefore {
            updateUIState()
        }
    }

    private func updateDiagnosticsSection() {
        guard let diagnosticsSection else { return }
        if isNewShare {
            diagnosticsSection.isHidden = true
            return
        }

        let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        let status = viewModel.status(for: latestShare)
        let mountPoints = viewModel.mountPoints(for: latestShare)
        let retryState = viewModel.retryState(for: latestShare)
        let diagnostic = viewModel.diagnostic(for: latestShare)
        let summary = viewModel.connectionSummary(for: latestShare)

        let shouldShow = !status.isConnected || diagnostic != nil
        diagnosticsSection.isHidden = !shouldShow
        guard shouldShow else { return }

        let presentation = ShareStatusPresentation(
            share: latestShare,
            status: status,
            mountPoints: mountPoints,
            retryState: retryState,
            diagnostic: diagnostic
        )

        if let diagnostic {
            diagnosticsIcon.image = AppKitUI.makeSymbolImage(named: diagnostic.stage.symbolName, pointSize: Design.Icon.title)
            diagnosticsIcon.contentTintColor = presentation.iconTint
            if let code = diagnostic.statusCode {
                diagnosticsStageLabel.stringValue = String(localized: "\(diagnostic.stage.title) (code \(code))")
            } else {
                diagnosticsStageLabel.stringValue = diagnostic.stage.title
            }
            diagnosticsSummaryLabel.stringValue = diagnostic.summary
            diagnosticsNextStepLabel.stringValue = String(localized: "Next step: \(diagnostic.nextStep)")
        } else {
            diagnosticsIcon.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: Design.Icon.title)
            diagnosticsIcon.contentTintColor = presentation.iconTint
            diagnosticsStageLabel.stringValue = presentation.statusText
            diagnosticsSummaryLabel.stringValue = status.isConnecting
                ? String(localized: "Connecting to \(latestShare.normalizedHost)…")
                : String(localized: "This share is not currently mounted.")
            diagnosticsNextStepLabel.stringValue = status.isConnecting
                ? String(localized: "Next step: Wait for the mount attempt to complete.")
                : String(localized: "Next step: Click Retry Now or Test Connection to verify access.")
        }

        var timestampParts: [String] = []
        if let connectedAt = summary?.lastConnectedAt {
            timestampParts.append(
                String(localized: "Last connected: \(Self.diagnosticsDateFormatter.string(from: connectedAt))")
            )
        }
        let failureDate = summary?.lastFailureAt ?? (diagnostic?.stage == .paused ? nil : diagnostic?.timestamp)
        if let failureDate {
            timestampParts.append(
                String(localized: "Last failure: \(Self.diagnosticsDateFormatter.string(from: failureDate))")
            )
        }
        if timestampParts.isEmpty {
            diagnosticsSection.setRow(diagnosticsTimestampsRow, hidden: true)
        } else {
            diagnosticsTimestampsLabel.stringValue = timestampParts.joined(separator: "  •  ")
            diagnosticsSection.setRow(diagnosticsTimestampsRow, hidden: false)
        }

        diagnosticsRetryButton.isHidden = status.isConnected
        diagnosticsRetryButton.title = presentation.isRetryAction
            ? String(localized: "Retry Now")
            : String(localized: "Connect")
        diagnosticsRetryButton.isEnabled = !status.isConnecting && !hasUnsavedChanges && !isSaving
    }

    private func updateReconnectStatusRow() {
        if isNewShare {
            reconnectSection?.setRow(reconnectStatusRow, hidden: true)
            countdownTask?.cancel()
            countdownTask = nil
            return
        }

        reconnectSection?.setRow(reconnectStatusRow, hidden: false)
        let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        let status = viewModel.status(for: latestShare)
        let mountPoints = viewModel.mountPoints(for: latestShare)
        let retryState = viewModel.retryState(for: latestShare)
        let presentation = ShareStatusPresentation(
            share: latestShare,
            status: status,
            mountPoints: mountPoints,
            retryState: retryState,
            diagnostic: viewModel.diagnostic(for: latestShare)
        )

        if status.isConnecting {
            reconnectStatusIcon.isHidden = true
            reconnectStatusSpinner.startAnimation(nil)
        } else {
            reconnectStatusSpinner.stopAnimation(nil)
            reconnectStatusIcon.isHidden = false
            reconnectStatusIcon.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: Design.Icon.row)
            reconnectStatusIcon.contentTintColor = presentation.iconTint
        }

        reconnectStatusLabel.stringValue = presentation.statusText
        reconnectStatusLabel.textColor = presentation.labelTint

        retryNowButton.isHidden = status.isConnected
        retryNowButton.title = presentation.isRetryAction
            ? String(localized: "Retry Now")
            : String(localized: "Connect")
        retryNowButton.isEnabled = !status.isConnecting && !hasUnsavedChanges && !isSaving

        updateCountdownTask(for: latestShare, status: status, retryState: retryState)
    }

    private func updateCountdownTask(
        for share: ShareConfig,
        status: MountStatus,
        retryState: ShareRetryState?
    ) {
        let needsTick = !isNewShare
            && !share.isAutoReconnectPaused
            && !status.isConnected
            && !status.isConnecting
            && retryState?.isExhausted != true
            && retryState?.nextRetryDate != nil

        if needsTick {
            guard countdownTask == nil else { return }
            countdownTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { break }
                    self.updateReconnectStatusRow()
                }
            }
        } else {
            countdownTask?.cancel()
            countdownTask = nil
        }
    }

    private func updateFooterButtons() {
        testButton.title = isTesting
            ? String(localized: "Testing…")
            : String(localized: "Test Connection")
        testButton.isEnabled = !isTesting && !isLoadingPassword && canTestConnection

        if onCancelNew != nil {
            secondaryButton.title = String(localized: "Cancel")
            secondaryButton.isEnabled = true
        } else {
            let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
            let status = viewModel.status(for: latestShare)
            let retryState = viewModel.retryState(for: latestShare)
            let presentation = ShareStatusPresentation(
                share: latestShare,
                status: status,
                mountPoints: viewModel.mountPoints(for: latestShare),
                retryState: retryState,
                diagnostic: viewModel.diagnostic(for: latestShare)
            )
            if status.isConnected {
                secondaryButton.title = String(localized: "Unmount")
            } else if presentation.isRetryAction {
                secondaryButton.title = String(localized: "Retry Now")
            } else {
                secondaryButton.title = String(localized: "Mount Now")
            }
            secondaryButton.isEnabled = !status.isConnecting && !hasUnsavedChanges && !isSaving
        }

        if isSaving {
            saveButton.title = String(localized: "Saving…")
        } else if isAdopting {
            saveButton.title = String(localized: "Adopt Share")
        } else {
            saveButton.title = isNewShare ? String(localized: "Add Share") : String(localized: "Save")
        }

        saveButton.isEnabled = isFormValid
            && !isSaving
            && !isLoadingPassword
            && (isNewShare || hasUnsavedChanges)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField {
            if field === wifiSSIDField {
                ssidNotice = nil
                ssidPermissionDenied = false
            } else if field === passwordField {
                saveError = nil
            } else if field === initialDelayField, let val = parsedInt(from: field) {
                initialDelayStepper.integerValue = ShareRetryPolicy.clampedDelay(val)
            } else if field === maxDelayField, let val = parsedInt(from: field) {
                maxDelayStepper.integerValue = ShareRetryPolicy.clampedDelay(val)
            } else if field === fixedIntervalField, let val = parsedInt(from: field) {
                fixedIntervalStepper.integerValue = ShareRetryPolicy.clampedDelay(val)
            } else if field === maxAttemptsField, let val = parsedInt(from: field) {
                maxAttemptsStepper.integerValue = ShareRetryPolicy.clampedAttempts(val)
            }
        }
        updateUIState()
    }

    // MARK: - Actions

    @objc func protocolChanged() {
        let selectedIndex = protocolPopUp.indexOfSelectedItem
        guard ShareProtocol.allCases.indices.contains(selectedIndex) else { return }
        let newProto = ShareProtocol.allCases[selectedIndex]
        if isNewShare && !isAdopting && draft.isGuestOrAnonymous == previousProtocol.defaultGuestMode {
            draft.isGuestOrAnonymous = newProto.defaultGuestMode
            guestSwitch.state = draft.isGuestOrAnonymous ? .on : .off
        }
        previousProtocol = newProto
        testResult = nil
        updateUIState()
    }

    @objc func resetPortClicked() {
        portField.stringValue = ""
        updateUIState()
    }

    @objc func addPathClicked() {
        let entry = appendPathRow(with: "")
        updateUIState()
        view.window?.makeFirstResponder(entry.field)
    }

    @objc private func removePathClicked(_ sender: NSButton) {
        guard pathRowEntries.count > 1,
              let index = pathRowEntries.firstIndex(where: { $0.removeButton === sender }) else {
            return
        }
        let removed = pathRowEntries.remove(at: index)
        sharePathsStack.removeArrangedSubview(removed.container)
        removed.container.removeFromSuperview()
        updateUIState()
    }

    @objc func guestToggled() {
        saveError = nil
        updateUIState()
    }

    @objc func useCurrentSSIDClicked() {
        ssidNotice = nil
        ssidPermissionDenied = false
        isResolvingSSID = true
        updateUIState()

        ssidTask?.cancel()
        ssidTask = Task { [weak self] in
            let resolver = WiFiSSIDResolver()
            let outcome = await resolver.resolveCurrentSSID()
            guard !Task.isCancelled, let self else { return }
            self.isResolvingSSID = false

            switch outcome {
            case let .found(ssid):
                self.wifiSSIDField.stringValue = ssid
            case .permissionDenied:
                self.ssidPermissionDenied = true
                self.ssidNotice = String(localized: "Enable Location access for ShareKeeper to read the current Wi-Fi SSID, or type it manually.")
            case .unavailable:
                self.ssidNotice = String(localized: "No active Wi-Fi SSID detected. You can type the network name manually.")
            }
            self.updateUIState()
        }
    }

    @objc func openLocationSettingsClicked() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func testConnectionClicked() {
        syncDraftFromFields()
        let candidate = builtDraft
        let secret = passwordField.stringValue
        testResult = nil
        saveError = nil
        isTesting = true
        updateUIState()

        let existingMountPoint = (adoptionMountPoint != nil
            && candidate.protocolType == originalShare.protocolType
            && candidate.normalizedHost.caseInsensitiveCompare(originalShare.normalizedHost) == .orderedSame
            && candidate.effectivePort == originalShare.effectivePort
            && candidate.destinationKeys.first == originalShare.destinationKeys.first)
            ? adoptionMountPoint
            : nil

        testTask?.cancel()
        testTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.viewModel.testConnection(
                for: candidate,
                password: secret,
                existingMountPoint: existingMountPoint
            )
            guard !Task.isCancelled else { return }
            self.testResult = result
            self.isTesting = false
            self.updateUIState()
        }
    }

    @objc func pauseAutoReconnectToggled() {
        updateUIState()
    }

    @objc func retryModeChanged() {
        updateUIState()
    }

    @objc func initialDelayStepped() {
        let value = ShareRetryPolicy.clampedDelay(initialDelayStepper.integerValue)
        initialDelayField.stringValue = String(value)
        if let currentMax = parsedInt(from: maxDelayField), currentMax < value {
            maxDelayField.stringValue = String(value)
            maxDelayStepper.integerValue = value
        }
        updateUIState()
    }

    @objc func maxDelayStepped() {
        var value = ShareRetryPolicy.clampedDelay(maxDelayStepper.integerValue)
        if let currentInitial = parsedInt(from: initialDelayField), value < currentInitial {
            value = currentInitial
            maxDelayStepper.integerValue = value
        }
        maxDelayField.stringValue = String(value)
        updateUIState()
    }

    @objc func fixedIntervalStepped() {
        let value = ShareRetryPolicy.clampedDelay(fixedIntervalStepper.integerValue)
        fixedIntervalField.stringValue = String(value)
        updateUIState()
    }

    @objc func limitRetriesToggled() {
        if limitRetriesSwitch.state == .on, parsedInt(from: maxAttemptsField) == nil {
            maxAttemptsField.stringValue = "5"
            maxAttemptsStepper.integerValue = 5
        }
        updateUIState()
    }

    @objc func maxAttemptsStepped() {
        let value = ShareRetryPolicy.clampedAttempts(maxAttemptsStepper.integerValue)
        maxAttemptsField.stringValue = String(value)
        updateUIState()
    }

    /// Adopts the saved configuration, discarding this form's unsaved typing, after an
    /// external change was flagged.
    @objc func reloadFromCurrentSettingsClicked() {
        guard let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) else {
            externalChangeNotice = nil
            updateUIState()
            return
        }
        originalShare = latestShare
        draft = latestShare
        previousProtocol = latestShare.protocolType
        lastDestinationKey = latestShare.destinationKey
        externalChangeNotice = nil
        saveError = nil
        testResult = nil
        populateInitialFields()
        updateUIState()
        reloadSavedPassword()
    }

    /// Reads the stored credential for the current share into the password field. Used on
    /// load and whenever the form adopts a configuration saved elsewhere.
    private func reloadSavedPassword() {
        guard !isNewShare else { return }
        let shareID = originalShare.id
        isLoadingPassword = true
        passwordLoadTask?.cancel()
        passwordLoadTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.viewModel.loadPassword(for: shareID)
            guard !Task.isCancelled else { return }
            self.passwordField.stringValue = result.password
            self.loadedPassword = result.password
            self.passwordLoadError = result.errorMessage.map {
                String(localized: "Could not read the saved password. \($0)")
            }
            self.isLoadingPassword = false
            self.updateUIState()
        }
    }

    @objc func retryNowClicked() {
        let share = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        Task { [weak self] in
            await self?.viewModel.retryShareNow(share)
        }
    }

    @objc func copyDiagnosticReportClicked() {
        let latestShare = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        let report = viewModel.diagnosticReport(forShareID: latestShare.id)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)

        diagnosticsCopyReportButton.title = String(localized: "Copied")
        diagnosticsCopyResetTask?.cancel()
        diagnosticsCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.diagnosticsCopyReportButton.title = String(localized: "Copy Diagnostic Report")
        }
    }

    @objc func secondaryClicked() {
        if let onCancelNew {
            onCancelNew()
            return
        }
        let share = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        let isConnected = viewModel.status(for: share).isConnected
        Task { [weak self] in
            if isConnected {
                await self?.viewModel.unmountShare(share)
            } else {
                await self?.viewModel.retryShareNow(share)
            }
        }
    }

    @objc func saveClicked() {
        syncDraftFromFields()
        guard isFormValid, !isSaving else { return }
        let candidate = builtDraft
        let currentPassword = passwordField.stringValue

        // Pass `nil` when the stored credential is unchanged so a failed Keychain
        // read can never turn an ordinary save into a credential deletion.
        let passwordToSave: String?
        if isNewShare || candidate.isGuestOrAnonymous || currentPassword != loadedPassword {
            passwordToSave = currentPassword
        } else {
            passwordToSave = nil
        }

        saveError = nil
        isSaving = true
        updateUIState()

        saveTask?.cancel()
        saveTask = Task { [weak self] in
            guard let self else { return }
            let result: ShareMutationResult
            if let adoptionMountPoint {
                result = await self.viewModel.adoptShare(
                    candidate,
                    password: passwordToSave,
                    adoptedMountPoint: adoptionMountPoint
                )
            } else {
                result = await self.viewModel.addOrUpdateShare(candidate, password: passwordToSave)
            }
            guard !Task.isCancelled else { return }
            self.isSaving = false

            switch result {
            case .success:
                self.loadedPassword = currentPassword
                self.originalShare = candidate
                self.passwordLoadError = nil
                self.externalChangeNotice = nil
                self.savedShareStillExists = true
                self.updateUIState()
                self.onSaved(candidate.id)
            case .duplicate, .passwordRequired, .credentialFailure, .persistenceFailure:
                self.saveError = result.errorMessage
                self.updateUIState()
            }
        }
    }
}
