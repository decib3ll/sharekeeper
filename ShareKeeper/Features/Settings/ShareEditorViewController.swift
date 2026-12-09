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
    private var adoptionSection: SettingsSectionView?
    private let adoptionIcon = NSImageView()
    private let adoptionTitleLabel = AppKitUI.makeLabel("", font: Design.Typography.sectionHeader, singleLine: true)
    private let adoptionDetailLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    private var diagnosticsSection: SettingsSectionView?
    private let diagnosticsIcon = NSImageView()
    private let diagnosticsStageLabel = AppKitUI.makeLabel("", font: Design.Typography.sectionHeader)
    private let diagnosticsSummaryLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .labelColor)
    private let diagnosticsNextStepLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    private var diagnosticsTimestampsRow: NSView?
    private let diagnosticsTimestampsLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    private let diagnosticsRetryButton = NSButton(title: String(localized: "Retry Now"), target: nil, action: nil)
    private let diagnosticsCopyReportButton = NSButton(title: String(localized: "Copy Diagnostic Report"), target: nil, action: nil)

    private struct PathRowEntry {
        let container: NSStackView
        let field: NSTextField
        let removeButton: NSButton
    }

    private var connectionSection: SettingsSectionView?
    private var credentialsSection: SettingsSectionView?
    private let displayNameField = NSTextField()
    private let protocolPopUp = NSPopUpButton()
    private var readOnlyNoteRow: NSView?
    private let readOnlyNoteLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let portResetButton = NSButton(title: String(localized: "Reset"), target: nil, action: nil)
    private var portValidationRow: NSView?
    private let portValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    private let sharePathTitleLabel = AppKitUI.makeLabel("", singleLine: true)
    private let sharePathsStack = NSStackView()
    private var pathRowEntries: [PathRowEntry] = []
    private let addPathButton = NSButton(title: String(localized: "Add Path"), target: nil, action: nil)
    private var pathValidationRow: NSView?
    private let pathValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    private var smbRootNoteRow: NSView?
    private var mountURLRow: NSView?
    private let mountURLTitleLabel = AppKitUI.makeLabel(String(localized: "Mount URL"), singleLine: true)
    private let mountURLLabel = AppKitUI.makeLabel(
        "",
        font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
        color: .secondaryLabelColor
    )

    private let guestSwitch = NSSwitch()
    private var appleIDNoteRow: NSView?
    private let appleIDNoteLabel = AppKitUI.makeLabel(
        String(localized: "Mounted with Apple ID authentication. Enter a Registered User username and password for automatic reconnect, or enable Guest / Anonymous Access."),
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    private var usernameRow: NSView?
    private let usernameField = NSTextField()
    private var passwordRow: NSView?
    private let passwordField = NSSecureTextField()
    private var passwordStatusRow: NSView?
    private let passwordSpinner = NSProgressIndicator()
    private let passwordStatusLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    private let wifiSSIDField = NSTextField()
    private let useCurrentSSIDButton = NSButton(title: String(localized: "Use Current"), target: nil, action: nil)
    private let ssidSpinner = NSProgressIndicator()
    private let ssidNoteLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)
    private let locationSettingsButton = NSButton(title: String(localized: "Location Settings"), target: nil, action: nil)

    private var reconnectSection: SettingsSectionView?
    private var reconnectStatusRow: NSView?
    private let reconnectStatusIcon = NSImageView()
    private let reconnectStatusSpinner = NSProgressIndicator()
    private let reconnectStatusLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary)
    private let retryNowButton = NSButton(title: String(localized: "Retry Now"), target: nil, action: nil)
    private let pauseAutoReconnectSwitch = NSSwitch()
    private let retryModePopUp = NSPopUpButton()
    private var initialDelayRow: NSView?
    private let initialDelayField = NSTextField()
    private let initialDelayStepper = NSStepper()
    private var maxDelayRow: NSView?
    private let maxDelayField = NSTextField()
    private let maxDelayStepper = NSStepper()
    private var fixedIntervalRow: NSView?
    private let fixedIntervalField = NSTextField()
    private let fixedIntervalStepper = NSStepper()
    private var retryDelayValidationRow: NSView?
    private let retryDelayValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    private let limitRetriesSwitch = NSSwitch()
    private var maxAttemptsRow: NSView?
    private let maxAttemptsField = NSTextField()
    private let maxAttemptsStepper = NSStepper()
    private var maxAttemptsValidationRow: NSView?
    private let maxAttemptsValidationLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .statusError)
    private let retrySummaryLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary, color: .secondaryLabelColor)

    private let bannerDivider = AppKitUI.makeSeparator()
    private let bannerContainer = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary)
    private let bannerReloadButton = NSButton(title: String(localized: "Reload Saved Settings"), target: nil, action: nil)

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

    private let testButton = NSButton(title: String(localized: "Test Connection"), target: nil, action: nil)
    private let secondaryButton = NSButton(title: "", target: nil, action: nil)
    private let saveButton = NSButton(title: "", target: nil, action: nil)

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

    // MARK: - Section Builders

    private func makeAdoptionSection() -> SettingsSectionView {
        let section = SettingsSectionView()
        adoptionSection = section

        adoptionIcon.translatesAutoresizingMaskIntoConstraints = false
        adoptionIcon.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = NSStackView(views: [adoptionTitleLabel, adoptionDetailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(adoptionIcon)
        row.addSubview(textStack)
        NSLayoutConstraint.activate([
            adoptionIcon.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            adoptionIcon.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),

            textStack.leadingAnchor.constraint(equalTo: adoptionIcon.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            textStack.topAnchor.constraint(equalTo: row.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            adoptionDetailLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor)
        ])

        section.addRow(row)
        return section
    }

    private func makeDiagnosticsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Connection Diagnostics"))
        diagnosticsSection = section

        diagnosticsIcon.translatesAutoresizingMaskIntoConstraints = false
        diagnosticsIcon.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = NSStackView(views: [diagnosticsStageLabel, diagnosticsSummaryLabel, diagnosticsNextStepLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(diagnosticsIcon)
        headerRow.addSubview(textStack)
        NSLayoutConstraint.activate([
            diagnosticsIcon.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            diagnosticsIcon.topAnchor.constraint(equalTo: headerRow.topAnchor, constant: 2),
            diagnosticsIcon.widthAnchor.constraint(equalToConstant: 16),
            diagnosticsIcon.heightAnchor.constraint(equalToConstant: 16),

            textStack.leadingAnchor.constraint(equalTo: diagnosticsIcon.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            textStack.topAnchor.constraint(equalTo: headerRow.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),
            diagnosticsStageLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            diagnosticsSummaryLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            diagnosticsNextStepLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor)
        ])
        section.addRow(headerRow)

        diagnosticsTimestampsRow = section.addRow(diagnosticsTimestampsLabel)

        diagnosticsRetryButton.bezelStyle = .rounded
        diagnosticsRetryButton.controlSize = .small
        diagnosticsRetryButton.target = self
        diagnosticsRetryButton.action = #selector(retryNowClicked)
        diagnosticsRetryButton.translatesAutoresizingMaskIntoConstraints = false

        diagnosticsCopyReportButton.bezelStyle = .rounded
        diagnosticsCopyReportButton.controlSize = .small
        diagnosticsCopyReportButton.target = self
        diagnosticsCopyReportButton.action = #selector(copyDiagnosticReportClicked)
        diagnosticsCopyReportButton.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false

        let actionsStack = NSStackView(views: [diagnosticsRetryButton, diagnosticsCopyReportButton, spacer])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 8
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        section.addRow(actionsStack)

        return section
    }

    private func makeConnectionSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Connection"))
        connectionSection = section

        configureTextField(displayNameField, placeholder: String(localized: "e.g. Home NAS Media"), disableAutocorrect: false)
        section.addLabeledRow(title: String(localized: "Display Name"), control: makeExpandingFieldWrapper(displayNameField), maxLabelWidth: 180)

        for proto in ShareProtocol.allCases {
            protocolPopUp.addItem(withTitle: proto.displayName)
        }
        protocolPopUp.target = self
        protocolPopUp.action = #selector(protocolChanged)
        section.addLabeledRow(title: String(localized: "Protocol"), control: protocolPopUp, maxLabelWidth: 180)

        let noteContainer = makeInfoRow(label: readOnlyNoteLabel)
        readOnlyNoteRow = section.addRow(noteContainer)

        configureTextField(hostField, placeholder: String(localized: "e.g. 192.168.1.50 or nas.local"), disableAutocorrect: true)
        section.addLabeledRow(title: String(localized: "Server / IP"), control: makeExpandingFieldWrapper(hostField), maxLabelWidth: 180)

        configureTextField(portField, placeholder: "", disableAutocorrect: true)
        portResetButton.bezelStyle = .rounded
        portResetButton.controlSize = .small
        portResetButton.target = self
        portResetButton.action = #selector(resetPortClicked)
        portResetButton.translatesAutoresizingMaskIntoConstraints = false
        portResetButton.setContentHuggingPriority(.required, for: .horizontal)

        let portStack = NSStackView(views: [portField, portResetButton])
        portStack.orientation = .horizontal
        portStack.spacing = 8
        portStack.translatesAutoresizingMaskIntoConstraints = false
        let portPreferredWidth = portStack.widthAnchor.constraint(equalToConstant: 250)
        portPreferredWidth.priority = .defaultHigh
        portPreferredWidth.isActive = true
        portStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        section.addLabeledRow(title: String(localized: "Custom Port"), control: portStack, maxLabelWidth: 180)

        portValidationRow = section.addRow(portValidationLabel)

        sharePathsStack.orientation = .vertical
        sharePathsStack.alignment = .leading
        sharePathsStack.spacing = 6
        sharePathsStack.translatesAutoresizingMaskIntoConstraints = false

        addPathButton.image = AppKitUI.makeSymbolImage(named: "plus", pointSize: 10.5)
        addPathButton.imagePosition = .imageLeading
        addPathButton.bezelStyle = .rounded
        addPathButton.controlSize = .small
        addPathButton.target = self
        addPathButton.action = #selector(addPathClicked)
        addPathButton.translatesAutoresizingMaskIntoConstraints = false

        let sharePathsControl = NSStackView(views: [sharePathsStack, addPathButton])
        sharePathsControl.orientation = .vertical
        sharePathsControl.alignment = .leading
        sharePathsControl.spacing = 6
        sharePathsControl.translatesAutoresizingMaskIntoConstraints = false
        let pathsPreferredWidth = sharePathsControl.widthAnchor.constraint(equalToConstant: 250)
        pathsPreferredWidth.priority = .defaultHigh
        pathsPreferredWidth.isActive = true
        sharePathsControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        sharePathsStack.widthAnchor.constraint(equalTo: sharePathsControl.widthAnchor).isActive = true

        sharePathTitleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let pathRow = NSView()
        pathRow.addSubview(sharePathTitleLabel)
        pathRow.addSubview(sharePathsControl)
        NSLayoutConstraint.activate([
            sharePathTitleLabel.leadingAnchor.constraint(equalTo: pathRow.leadingAnchor),
            sharePathTitleLabel.topAnchor.constraint(equalTo: sharePathsControl.topAnchor, constant: 3),
            sharePathTitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            sharePathsControl.leadingAnchor.constraint(greaterThanOrEqualTo: sharePathTitleLabel.trailingAnchor, constant: 12),
            sharePathsControl.trailingAnchor.constraint(equalTo: pathRow.trailingAnchor),
            sharePathsControl.topAnchor.constraint(equalTo: pathRow.topAnchor),
            sharePathsControl.bottomAnchor.constraint(equalTo: pathRow.bottomAnchor)
        ])
        section.addRow(pathRow)

        pathValidationRow = section.addRow(pathValidationLabel)

        let smbNoteLabel = AppKitUI.makeLabel(
            String(localized: "Leave this blank to connect to the server root. macOS will ask which shares to mount if the server root cannot be mounted directly."),
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        smbRootNoteRow = section.addRow(makeInfoRow(label: smbNoteLabel))

        mountURLTitleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        mountURLLabel.isSelectable = true
        let mountURLContainer = NSView()
        mountURLContainer.addSubview(mountURLTitleLabel)
        mountURLContainer.addSubview(mountURLLabel)
        NSLayoutConstraint.activate([
            mountURLTitleLabel.leadingAnchor.constraint(equalTo: mountURLContainer.leadingAnchor),
            mountURLTitleLabel.firstBaselineAnchor.constraint(equalTo: mountURLLabel.firstBaselineAnchor),
            mountURLTitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            mountURLLabel.leadingAnchor.constraint(greaterThanOrEqualTo: mountURLTitleLabel.trailingAnchor, constant: 12),
            mountURLLabel.trailingAnchor.constraint(equalTo: mountURLContainer.trailingAnchor),
            mountURLLabel.topAnchor.constraint(equalTo: mountURLContainer.topAnchor),
            mountURLLabel.bottomAnchor.constraint(equalTo: mountURLContainer.bottomAnchor)
        ])
        mountURLRow = section.addRow(mountURLContainer)

        return section
    }

    private func makeCredentialsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Credentials (Stored in Keychain)"))
        credentialsSection = section

        guestSwitch.controlSize = .small
        guestSwitch.target = self
        guestSwitch.action = #selector(guestToggled)
        section.addLabeledRow(title: String(localized: "Guest / Anonymous Access"), control: guestSwitch, maxLabelWidth: 180)

        appleIDNoteRow = section.addRow(makeInfoRow(label: appleIDNoteLabel))

        configureTextField(usernameField, placeholder: String(localized: "Account username"), disableAutocorrect: true)
        usernameRow = section.addLabeledRow(title: String(localized: "Username"), control: makeExpandingFieldWrapper(usernameField), maxLabelWidth: 180)

        passwordField.delegate = self
        passwordField.placeholderString = String(localized: "Stored securely in macOS Keychain")
        passwordField.translatesAutoresizingMaskIntoConstraints = false
        passwordRow = section.addLabeledRow(title: String(localized: "Password"), control: makeExpandingFieldWrapper(passwordField), maxLabelWidth: 180)

        passwordSpinner.style = .spinning
        passwordSpinner.controlSize = .small
        passwordSpinner.isDisplayedWhenStopped = false
        passwordSpinner.translatesAutoresizingMaskIntoConstraints = false

        let statusStack = NSStackView(views: [passwordSpinner, passwordStatusLabel])
        statusStack.orientation = .horizontal
        statusStack.spacing = 6
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        passwordStatusRow = section.addRow(statusStack)

        return section
    }

    private func makeNetworkSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Network Filter"))

        configureTextField(wifiSSIDField, placeholder: String(localized: "Any network (optional)"), disableAutocorrect: true)

        useCurrentSSIDButton.bezelStyle = .rounded
        useCurrentSSIDButton.controlSize = .small
        useCurrentSSIDButton.target = self
        useCurrentSSIDButton.action = #selector(useCurrentSSIDClicked)
        useCurrentSSIDButton.translatesAutoresizingMaskIntoConstraints = false
        useCurrentSSIDButton.setContentHuggingPriority(.required, for: .horizontal)

        ssidSpinner.style = .spinning
        ssidSpinner.controlSize = .small
        ssidSpinner.isDisplayedWhenStopped = false
        ssidSpinner.translatesAutoresizingMaskIntoConstraints = false

        let ssidControl = NSView()
        ssidControl.translatesAutoresizingMaskIntoConstraints = false
        ssidControl.addSubview(wifiSSIDField)
        ssidControl.addSubview(useCurrentSSIDButton)
        ssidControl.addSubview(ssidSpinner)
        let ssidWidth = ssidControl.widthAnchor.constraint(equalToConstant: 250)
        ssidWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            ssidWidth,
            ssidControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 210),

            wifiSSIDField.leadingAnchor.constraint(equalTo: ssidControl.leadingAnchor),
            wifiSSIDField.topAnchor.constraint(equalTo: ssidControl.topAnchor),
            wifiSSIDField.bottomAnchor.constraint(equalTo: ssidControl.bottomAnchor),

            useCurrentSSIDButton.leadingAnchor.constraint(equalTo: wifiSSIDField.trailingAnchor, constant: 8),
            useCurrentSSIDButton.trailingAnchor.constraint(equalTo: ssidControl.trailingAnchor),
            useCurrentSSIDButton.centerYAnchor.constraint(equalTo: wifiSSIDField.centerYAnchor),

            ssidSpinner.centerXAnchor.constraint(equalTo: useCurrentSSIDButton.centerXAnchor),
            ssidSpinner.centerYAnchor.constraint(equalTo: useCurrentSSIDButton.centerYAnchor)
        ])
        section.addLabeledRow(title: String(localized: "Required Wi-Fi SSID"), control: ssidControl)

        locationSettingsButton.bezelStyle = .rounded
        locationSettingsButton.controlSize = .small
        locationSettingsButton.target = self
        locationSettingsButton.action = #selector(openLocationSettingsClicked)
        locationSettingsButton.translatesAutoresizingMaskIntoConstraints = false
        locationSettingsButton.setContentHuggingPriority(.required, for: .horizontal)

        let noteStack = NSStackView(views: [ssidNoteLabel, locationSettingsButton])
        noteStack.orientation = .horizontal
        noteStack.alignment = .centerY
        noteStack.spacing = 10
        noteStack.translatesAutoresizingMaskIntoConstraints = false
        section.addRow(noteStack)

        return section
    }

    private func makeReconnectSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Automatic Reconnect"))
        reconnectSection = section

        reconnectStatusIcon.translatesAutoresizingMaskIntoConstraints = false
        reconnectStatusIcon.setContentHuggingPriority(.required, for: .horizontal)

        reconnectStatusSpinner.style = .spinning
        reconnectStatusSpinner.controlSize = .small
        reconnectStatusSpinner.isDisplayedWhenStopped = false
        reconnectStatusSpinner.translatesAutoresizingMaskIntoConstraints = false

        retryNowButton.bezelStyle = .rounded
        retryNowButton.controlSize = .small
        retryNowButton.target = self
        retryNowButton.action = #selector(retryNowClicked)
        retryNowButton.translatesAutoresizingMaskIntoConstraints = false
        retryNowButton.setContentHuggingPriority(.required, for: .horizontal)

        let statusContainer = NSView()
        statusContainer.translatesAutoresizingMaskIntoConstraints = false
        statusContainer.addSubview(reconnectStatusIcon)
        statusContainer.addSubview(reconnectStatusSpinner)
        statusContainer.addSubview(reconnectStatusLabel)
        statusContainer.addSubview(retryNowButton)
        NSLayoutConstraint.activate([
            reconnectStatusIcon.leadingAnchor.constraint(equalTo: statusContainer.leadingAnchor),
            reconnectStatusIcon.centerYAnchor.constraint(equalTo: statusContainer.centerYAnchor),
            reconnectStatusIcon.widthAnchor.constraint(equalToConstant: 14),
            reconnectStatusIcon.heightAnchor.constraint(equalToConstant: 14),

            reconnectStatusSpinner.centerXAnchor.constraint(equalTo: reconnectStatusIcon.centerXAnchor),
            reconnectStatusSpinner.centerYAnchor.constraint(equalTo: reconnectStatusIcon.centerYAnchor),

            reconnectStatusLabel.leadingAnchor.constraint(equalTo: reconnectStatusIcon.trailingAnchor, constant: 8),
            reconnectStatusLabel.topAnchor.constraint(equalTo: statusContainer.topAnchor),
            reconnectStatusLabel.bottomAnchor.constraint(equalTo: statusContainer.bottomAnchor),
            reconnectStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: retryNowButton.leadingAnchor, constant: -10),

            retryNowButton.trailingAnchor.constraint(equalTo: statusContainer.trailingAnchor),
            retryNowButton.centerYAnchor.constraint(equalTo: statusContainer.centerYAnchor)
        ])
        reconnectStatusRow = section.addRow(statusContainer)

        pauseAutoReconnectSwitch.controlSize = .small
        pauseAutoReconnectSwitch.target = self
        pauseAutoReconnectSwitch.action = #selector(pauseAutoReconnectToggled)
        section.addLabeledRow(
            title: String(localized: "Pause Automatic Reconnect"),
            control: pauseAutoReconnectSwitch,
            maxLabelWidth: 180
        )

        for mode in RetryBackoffMode.allCases {
            retryModePopUp.addItem(withTitle: mode.displayName)
        }
        retryModePopUp.target = self
        retryModePopUp.action = #selector(retryModeChanged)
        section.addLabeledRow(
            title: String(localized: "Retry Behavior"),
            control: retryModePopUp,
            maxLabelWidth: 180
        )

        initialDelayRow = section.addLabeledRow(
            title: String(localized: "Initial Delay"),
            control: makeNumericStepperControl(
                field: initialDelayField,
                stepper: initialDelayStepper,
                min: Double(ShareRetryPolicy.minimumDelaySeconds),
                max: Double(ShareRetryPolicy.maximumDelaySeconds),
                step: 5,
                unitText: String(localized: "seconds"),
                action: #selector(initialDelayStepped)
            ),
            maxLabelWidth: 180
        )

        maxDelayRow = section.addLabeledRow(
            title: String(localized: "Maximum Delay"),
            control: makeNumericStepperControl(
                field: maxDelayField,
                stepper: maxDelayStepper,
                min: Double(ShareRetryPolicy.minimumDelaySeconds),
                max: Double(ShareRetryPolicy.maximumDelaySeconds),
                step: 15,
                unitText: String(localized: "seconds"),
                action: #selector(maxDelayStepped)
            ),
            maxLabelWidth: 180
        )

        fixedIntervalRow = section.addLabeledRow(
            title: String(localized: "Retry Interval"),
            control: makeNumericStepperControl(
                field: fixedIntervalField,
                stepper: fixedIntervalStepper,
                min: Double(ShareRetryPolicy.minimumDelaySeconds),
                max: Double(ShareRetryPolicy.maximumDelaySeconds),
                step: 5,
                unitText: String(localized: "seconds"),
                action: #selector(fixedIntervalStepped)
            ),
            maxLabelWidth: 180
        )

        retryDelayValidationRow = section.addRow(retryDelayValidationLabel)

        limitRetriesSwitch.controlSize = .small
        limitRetriesSwitch.target = self
        limitRetriesSwitch.action = #selector(limitRetriesToggled)
        section.addLabeledRow(
            title: String(localized: "Limit Retry Attempts"),
            control: limitRetriesSwitch,
            maxLabelWidth: 180
        )

        maxAttemptsRow = section.addLabeledRow(
            title: String(localized: "Maximum Retries"),
            control: makeNumericStepperControl(
                field: maxAttemptsField,
                stepper: maxAttemptsStepper,
                min: Double(ShareRetryPolicy.minimumMaxAttempts),
                max: Double(ShareRetryPolicy.maximumMaxAttempts),
                step: 1,
                unitText: String(localized: "retries"),
                action: #selector(maxAttemptsStepped)
            ),
            maxLabelWidth: 180
        )

        maxAttemptsValidationRow = section.addRow(maxAttemptsValidationLabel)

        section.addRow(makeInfoRow(label: retrySummaryLabel))

        return section
    }

    private func makeNumericStepperControl(
        field: NSTextField,
        stepper: NSStepper,
        min: Double,
        max: Double,
        step: Double,
        unitText: String,
        action: Selector
    ) -> NSView {
        configureTextField(field, placeholder: "", disableAutocorrect: true)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true

        stepper.minValue = min
        stepper.maxValue = max
        stepper.increment = step
        stepper.valueWraps = false
        stepper.controlSize = .small
        stepper.target = self
        stepper.action = action
        stepper.translatesAutoresizingMaskIntoConstraints = false

        let unitLabel = AppKitUI.makeLabel(
            unitText,
            font: Design.Typography.secondary,
            color: .secondaryLabelColor,
            singleLine: true
        )

        let stack = NSStackView(views: [field, stepper, unitLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func setupBanner() {
        bannerDivider.isHidden = true
        bannerContainer.isHidden = true
        bannerContainer.translatesAutoresizingMaskIntoConstraints = false

        bannerIcon.translatesAutoresizingMaskIntoConstraints = false
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)

        bannerReloadButton.isHidden = true
        bannerReloadButton.bezelStyle = .rounded
        bannerReloadButton.controlSize = .small
        bannerReloadButton.target = self
        bannerReloadButton.action = #selector(reloadFromCurrentSettingsClicked)
        bannerReloadButton.setAccessibilityLabel(String(localized: "Reload the saved share settings"))
        bannerReloadButton.translatesAutoresizingMaskIntoConstraints = false
        bannerReloadButton.setContentHuggingPriority(.required, for: .horizontal)

        bannerContainer.addSubview(bannerIcon)
        bannerContainer.addSubview(bannerLabel)
        bannerContainer.addSubview(bannerReloadButton)

        NSLayoutConstraint.activate([
            bannerIcon.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor, constant: 16),
            bannerIcon.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor),

            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 6),
            bannerLabel.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor),
            bannerLabel.topAnchor.constraint(greaterThanOrEqualTo: bannerContainer.topAnchor, constant: 8),
            bannerLabel.bottomAnchor.constraint(lessThanOrEqualTo: bannerContainer.bottomAnchor, constant: -8),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: bannerReloadButton.leadingAnchor, constant: -10),

            bannerReloadButton.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor, constant: -16),
            bannerReloadButton.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor)
        ])
    }

    private func makeFooterBar() -> NSView {
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        testButton.bezelStyle = .rounded
        testButton.target = self
        testButton.action = #selector(testConnectionClicked)
        testButton.translatesAutoresizingMaskIntoConstraints = false

        secondaryButton.bezelStyle = .rounded
        secondaryButton.target = self
        secondaryButton.action = #selector(secondaryClicked)
        secondaryButton.translatesAutoresizingMaskIntoConstraints = false

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(testButton)
        footer.addSubview(secondaryButton)
        footer.addSubview(saveButton)

        NSLayoutConstraint.activate([
            testButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            testButton.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            testButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -10),

            secondaryButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            secondaryButton.centerYAnchor.constraint(equalTo: testButton.centerYAnchor),

            saveButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            saveButton.centerYAnchor.constraint(equalTo: testButton.centerYAnchor)
        ])

        return footer
    }

    private func configureTextField(_ field: NSTextField, placeholder: String, disableAutocorrect: Bool) {
        field.delegate = self
        field.placeholderString = placeholder
        field.translatesAutoresizingMaskIntoConstraints = false
        if disableAutocorrect {
            field.isAutomaticTextCompletionEnabled = false
        }
    }

    private func makeExpandingFieldWrapper(_ field: NSView) -> NSView {
        field.translatesAutoresizingMaskIntoConstraints = false
        let preferredWidth = field.widthAnchor.constraint(equalToConstant: 250)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        return field
    }

    private func makeInfoRow(label: NSTextField) -> NSView {
        let container = NSView()
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "info.circle", pointSize: 12)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)

        container.addSubview(icon)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            icon.topAnchor.constraint(equalTo: container.topAnchor, constant: 1),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            label.topAnchor.constraint(equalTo: container.topAnchor),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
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
        removeButton.image = AppKitUI.makeSymbolImage(named: "minus.circle", pointSize: 13)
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
                adoptionIcon.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: 15)
                adoptionIcon.contentTintColor = .statusWarning
                adoptionTitleLabel.stringValue = String(localized: "Active Mount Disconnected")
                adoptionDetailLabel.stringValue = String(
                    localized: "The mount at \(adoptionMountPoint.path) is no longer mounted. You can still save these verified settings and ShareKeeper will reconnect it automatically."
                )
            } else {
                adoptionIcon.image = AppKitUI.makeSymbolImage(named: "externaldrive.connected.to.line.below", pointSize: 15)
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
            bannerIcon.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: 12)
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
            diagnosticsIcon.image = AppKitUI.makeSymbolImage(named: diagnostic.stage.symbolName, pointSize: 15)
            diagnosticsIcon.contentTintColor = presentation.iconTint
            if let code = diagnostic.statusCode {
                diagnosticsStageLabel.stringValue = String(localized: "\(diagnostic.stage.title) (code \(code))")
            } else {
                diagnosticsStageLabel.stringValue = diagnostic.stage.title
            }
            diagnosticsSummaryLabel.stringValue = diagnostic.summary
            diagnosticsNextStepLabel.stringValue = String(localized: "Next step: \(diagnostic.nextStep)")
        } else {
            diagnosticsIcon.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: 15)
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
            reconnectStatusIcon.image = AppKitUI.makeSymbolImage(named: presentation.symbolName, pointSize: 13)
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
            ? String(localized: "Testing...")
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
            saveButton.title = String(localized: "Saving...")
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

    @objc private func protocolChanged() {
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

    @objc private func resetPortClicked() {
        portField.stringValue = ""
        updateUIState()
    }

    @objc private func addPathClicked() {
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

    @objc private func guestToggled() {
        saveError = nil
        updateUIState()
    }

    @objc private func useCurrentSSIDClicked() {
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

    @objc private func openLocationSettingsClicked() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func testConnectionClicked() {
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

    @objc private func pauseAutoReconnectToggled() {
        updateUIState()
    }

    @objc private func retryModeChanged() {
        updateUIState()
    }

    @objc private func initialDelayStepped() {
        let value = ShareRetryPolicy.clampedDelay(initialDelayStepper.integerValue)
        initialDelayField.stringValue = String(value)
        if let currentMax = parsedInt(from: maxDelayField), currentMax < value {
            maxDelayField.stringValue = String(value)
            maxDelayStepper.integerValue = value
        }
        updateUIState()
    }

    @objc private func maxDelayStepped() {
        var value = ShareRetryPolicy.clampedDelay(maxDelayStepper.integerValue)
        if let currentInitial = parsedInt(from: initialDelayField), value < currentInitial {
            value = currentInitial
            maxDelayStepper.integerValue = value
        }
        maxDelayField.stringValue = String(value)
        updateUIState()
    }

    @objc private func fixedIntervalStepped() {
        let value = ShareRetryPolicy.clampedDelay(fixedIntervalStepper.integerValue)
        fixedIntervalField.stringValue = String(value)
        updateUIState()
    }

    @objc private func limitRetriesToggled() {
        if limitRetriesSwitch.state == .on, parsedInt(from: maxAttemptsField) == nil {
            maxAttemptsField.stringValue = "5"
            maxAttemptsStepper.integerValue = 5
        }
        updateUIState()
    }

    @objc private func maxAttemptsStepped() {
        let value = ShareRetryPolicy.clampedAttempts(maxAttemptsStepper.integerValue)
        maxAttemptsField.stringValue = String(value)
        updateUIState()
    }

    /// Adopts the saved configuration, discarding this form's unsaved typing, after an
    /// external change was flagged.
    @objc private func reloadFromCurrentSettingsClicked() {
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

    @objc private func retryNowClicked() {
        let share = viewModel.shares.first(where: { $0.id == originalShare.id }) ?? originalShare
        Task { [weak self] in
            await self?.viewModel.retryShareNow(share)
        }
    }

    @objc private func copyDiagnosticReportClicked() {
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

    @objc private func secondaryClicked() {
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

    @objc private func saveClicked() {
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
