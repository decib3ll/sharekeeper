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

    private var observerID: UUID?
    private var passwordLoadTask: Task<Void, Never>?
    private var ssidTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var mountCheckTask: Task<Void, Never>?
    private var mountMonitorTask: Task<Void, Never>?

    private var draft: ShareConfig
    private var previousProtocol: ShareProtocol
    private var isAdoptedMountDisconnected = false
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
    private let adoptionTitleLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold), singleLine: true)
    private let adoptionDetailLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)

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
    private let readOnlyNoteLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let portResetButton = NSButton(title: String(localized: "Reset"), target: nil, action: nil)
    private var portValidationRow: NSView?
    private let portValidationLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .statusError)
    private let sharePathTitleLabel = AppKitUI.makeLabel("", singleLine: true)
    private let sharePathsStack = NSStackView()
    private var pathRowEntries: [PathRowEntry] = []
    private let addPathButton = NSButton(title: String(localized: "Add Path"), target: nil, action: nil)
    private var pathValidationRow: NSView?
    private let pathValidationLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .statusError)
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
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .secondaryLabelColor
    )
    private var usernameRow: NSView?
    private let usernameField = NSTextField()
    private var passwordRow: NSView?
    private let passwordField = NSSecureTextField()
    private var passwordStatusRow: NSView?
    private let passwordSpinner = NSProgressIndicator()
    private let passwordStatusLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)

    private let wifiSSIDField = NSTextField()
    private let useCurrentSSIDButton = NSButton(title: String(localized: "Use Current"), target: nil, action: nil)
    private let ssidSpinner = NSProgressIndicator()
    private let ssidNoteLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
    private let locationSettingsButton = NSButton(title: String(localized: "Location Settings"), target: nil, action: nil)

    private let bannerDivider = AppKitUI.makeSeparator()
    private let bannerContainer = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize))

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
        mountMonitorTask?.cancel()
        if let observerID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(observerID)
            }
        }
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

        let connectionSection = makeConnectionSection()
        let credentialsSection = makeCredentialsSection()
        let networkSection = makeNetworkSection()
        sections.append(contentsOf: [connectionSection, credentialsSection, networkSection])

        sectionsStack.addArrangedSubview(connectionSection)
        sectionsStack.addArrangedSubview(credentialsSection)
        sectionsStack.addArrangedSubview(networkSection)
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

        observerID = viewModel.addObserver { [weak self] in
            self?.updateFooterButtons()
        }

        if !isNewShare {
            let shareID = originalShare.id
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
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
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

    private func setupBanner() {
        bannerDivider.isHidden = true
        bannerContainer.isHidden = true
        bannerContainer.translatesAutoresizingMaskIntoConstraints = false

        bannerIcon.translatesAutoresizingMaskIntoConstraints = false
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)

        bannerContainer.addSubview(bannerIcon)
        bannerContainer.addSubview(bannerLabel)

        NSLayoutConstraint.activate([
            bannerIcon.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor, constant: 16),
            bannerIcon.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor),

            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 6),
            bannerLabel.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor, constant: -16),
            bannerLabel.topAnchor.constraint(equalTo: bannerContainer.topAnchor, constant: 8),
            bannerLabel.bottomAnchor.constraint(equalTo: bannerContainer.bottomAnchor, constant: -8)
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
        canTestConnection && !isMissingRequiredPassword
    }

    private var hasUnsavedChanges: Bool {
        if isNewShare {
            return true
        }
        return builtDraft != originalShare || passwordField.stringValue != loadedPassword
    }

    private func refreshAdoptedMountPresence(for mountPoint: URL) {
        mountCheckTask?.cancel()
        mountCheckTask = Task { [weak self] in
            guard let self else { return }
            let stillActive = await self.viewModel.isMountStillActive(at: mountPoint)
            guard !Task.isCancelled else { return }
            self.isAdoptedMountDisconnected = !stillActive
            self.updateUIState()
        }
    }

    private func observeAdoptedMountChanges(at mountPoint: URL) {
        let standardizedTarget = mountPoint.standardizedFileURL
        let center = NSWorkspace.shared.notificationCenter
        mountMonitorTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for await notification in center.notifications(named: NSWorkspace.didUnmountNotification) {
                        guard !Task.isCancelled, let self else { break }
                        let urlFromKey = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                        let pathFallback = (notification.userInfo?["NSDevicePath"] as? String).map {
                            URL(fileURLWithPath: $0)
                        }
                        if let unmountedURL = (urlFromKey ?? pathFallback)?.standardizedFileURL,
                           unmountedURL == standardizedTarget {
                            await MainActor.run {
                                self.isAdoptedMountDisconnected = true
                                self.updateUIState()
                            }
                        } else {
                            await MainActor.run {
                                self.refreshAdoptedMountPresence(for: standardizedTarget)
                            }
                        }
                    }
                }
                group.addTask { [weak self] in
                    for await _ in center.notifications(named: NSWorkspace.didMountNotification) {
                        guard !Task.isCancelled, let self else { break }
                        await MainActor.run {
                            self.refreshAdoptedMountPresence(for: standardizedTarget)
                        }
                    }
                }
            }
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

        // Result banner
        let bannerContent: (message: String, success: Bool)?
        if let saveError {
            bannerContent = (saveError, false)
        } else if let testResult {
            bannerContent = (testResult.message, testResult.success)
        } else {
            bannerContent = nil
        }

        if let bannerContent {
            bannerDivider.isHidden = false
            bannerContainer.isHidden = false
            bannerIcon.image = AppKitUI.makeSymbolImage(
                named: bannerContent.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                pointSize: 12
            )
            bannerIcon.contentTintColor = bannerContent.success ? .statusSuccess : .statusError
            bannerLabel.stringValue = bannerContent.message
            bannerLabel.textColor = bannerContent.success ? .statusSuccess : .statusError
            bannerContainer.setAccessibilityLabel(bannerContent.message)
        } else {
            bannerDivider.isHidden = true
            bannerContainer.isHidden = true
        }

        updateFooterButtons()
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
            let status = viewModel.status(for: originalShare)
            secondaryButton.title = status.isConnected
                ? String(localized: "Unmount")
                : String(localized: "Mount Now")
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

    @objc private func secondaryClicked() {
        if let onCancelNew {
            onCancelNew()
            return
        }
        let share = originalShare
        Task { [weak self] in
            await self?.viewModel.toggleMount(for: share)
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
                self.updateUIState()
                self.onSaved(candidate.id)
            case .duplicate, .passwordRequired, .credentialFailure, .persistenceFailure:
                self.saveError = result.errorMessage
                self.updateUIState()
            }
        }
    }
}
