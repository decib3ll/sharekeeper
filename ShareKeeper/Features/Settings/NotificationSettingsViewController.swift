import AppKit

/// Granular opt-in notification preferences with system permission handling.
@MainActor
final class NotificationSettingsViewController: NSViewController {
    private let viewModel: AppViewModel
    private var observerID: UUID?
    private var activeObservationTask: Task<Void, Never>?

    private var authorizationStatus: NotificationAuthorizationStatus = .notDetermined
    private var permissionDeniedWarning = false

    private let enableSwitch = NSSwitch()
    private var alertsSection: SettingsSectionView?
    private var permissionWarningRow: NSView?
    private let permissionActionButton = NSButton(title: "", target: nil, action: nil)

    private let disconnectSwitch = NSSwitch()
    private let recoverySwitch = NSSwitch()
    private let persistentFailureSwitch = NSSwitch()

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        activeObservationTask?.cancel()
        if let observerID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(observerID)
            }
        }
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

        let alertsSection = makeAlertsSection()
        let eventsSection = makeEventsSection()
        let noteSection = SettingsSectionView()
        noteSection.addRow(
            AppKitUI.makeLabel(
                String(localized: "Duplicate alerts for the same share and event type are automatically throttled (5-minute cooldown) so flapping networks never flood Notification Center."),
                font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                color: .secondaryLabelColor
            )
        )

        contentStack.addArrangedSubview(alertsSection)
        contentStack.addArrangedSubview(eventsSection)
        contentStack.addArrangedSubview(noteSection)

        for section in [alertsSection, eventsSection, noteSection] {
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
        observerID = viewModel.addObserver { [weak self] in
            self?.render()
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        Task { [weak self] in
            await self?.refreshAuthorizationWarning()
        }
        startAppActivationObservation()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        activeObservationTask?.cancel()
        activeObservationTask = nil
    }

    private func makeAlertsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Alerts"))

        enableSwitch.controlSize = .small
        enableSwitch.target = self
        enableSwitch.action = #selector(enableToggled)
        section.addLabeledRow(title: String(localized: "Enable Notifications"), control: enableSwitch)

        let warningContainer = NSView()
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "bell.slash", pointSize: 12)
        icon.contentTintColor = .statusWarning
        icon.translatesAutoresizingMaskIntoConstraints = false

        let warningLabel = AppKitUI.makeLabel(
            String(localized: "Notifications are not authorized in macOS System Settings."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .statusWarning
        )

        permissionActionButton.bezelStyle = .rounded
        permissionActionButton.controlSize = .small
        permissionActionButton.target = self
        permissionActionButton.action = #selector(permissionActionClicked)
        permissionActionButton.translatesAutoresizingMaskIntoConstraints = false
        permissionActionButton.setContentHuggingPriority(.required, for: .horizontal)

        warningContainer.addSubview(icon)
        warningContainer.addSubview(warningLabel)
        warningContainer.addSubview(permissionActionButton)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: warningContainer.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: warningContainer.centerYAnchor),
            warningLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            warningLabel.centerYAnchor.constraint(equalTo: warningContainer.centerYAnchor),
            warningLabel.trailingAnchor.constraint(lessThanOrEqualTo: permissionActionButton.leadingAnchor, constant: -10),
            permissionActionButton.trailingAnchor.constraint(equalTo: warningContainer.trailingAnchor),
            permissionActionButton.topAnchor.constraint(equalTo: warningContainer.topAnchor),
            permissionActionButton.bottomAnchor.constraint(equalTo: warningContainer.bottomAnchor)
        ])

        let addedWarning = section.addRow(warningContainer)
        permissionWarningRow = addedWarning
        section.setRow(addedWarning, hidden: true)
        alertsSection = section

        return section
    }

    private func makeEventsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Event Types"))

        for toggle in [disconnectSwitch, recoverySwitch, persistentFailureSwitch] {
            toggle.controlSize = .small
            toggle.target = self
            toggle.action = #selector(eventToggleChanged)
        }

        section.addLabeledRow(
            title: String(localized: "Notify on unexpected disconnect"),
            control: disconnectSwitch
        )
        section.addLabeledRow(
            title: String(localized: "Notify on automatic recovery / remount"),
            control: recoverySwitch
        )
        section.addLabeledRow(
            title: String(localized: "Notify on persistent mount failure (after 3 consecutive failures)"),
            control: persistentFailureSwitch
        )

        return section
    }

    private func render() {
        let prefs = viewModel.preferences.notifications
        enableSwitch.state = prefs.isEnabled ? .on : .off
        disconnectSwitch.state = prefs.notifyOnUnexpectedDisconnect ? .on : .off
        recoverySwitch.state = prefs.notifyOnRecovery ? .on : .off
        persistentFailureSwitch.state = prefs.notifyOnPersistentFailure ? .on : .off

        disconnectSwitch.isEnabled = prefs.isEnabled
        recoverySwitch.isEnabled = prefs.isEnabled
        persistentFailureSwitch.isEnabled = prefs.isEnabled

        alertsSection?.setRow(permissionWarningRow, hidden: !permissionDeniedWarning)
        permissionActionButton.title = (authorizationStatus == .notDetermined)
            ? String(localized: "Request Permission")
            : String(localized: "Open Settings")
    }

    private func startAppActivationObservation() {
        guard activeObservationTask == nil else { return }
        activeObservationTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                guard !Task.isCancelled, let self else { break }
                await self.refreshAuthorizationWarning()
            }
        }
    }

    private func applyPreferences(_ updated: NotificationPreferences, requestedEnable: Bool) {
        permissionDeniedWarning = false
        render()
        Task { [weak self] in
            guard let self else { return }
            let applied = await self.viewModel.updateNotificationPreferences(updated)
            if requestedEnable && !applied.isEnabled {
                self.permissionDeniedWarning = true
                self.render()
            } else {
                await self.refreshAuthorizationWarning()
            }
        }
    }

    private func refreshAuthorizationWarning() async {
        let status = await viewModel.notificationAuthorizationStatus()
        authorizationStatus = status
        permissionDeniedWarning = viewModel.preferences.notifications.isEnabled && !status.allowsDelivery
        render()
    }

    @objc private func enableToggled() {
        let newValue = enableSwitch.state == .on
        var updated = viewModel.preferences.notifications
        updated.isEnabled = newValue
        applyPreferences(updated, requestedEnable: newValue)
    }

    @objc private func eventToggleChanged() {
        var updated = viewModel.preferences.notifications
        updated.notifyOnUnexpectedDisconnect = disconnectSwitch.state == .on
        updated.notifyOnRecovery = recoverySwitch.state == .on
        updated.notifyOnPersistentFailure = persistentFailureSwitch.state == .on
        applyPreferences(updated, requestedEnable: false)
    }

    @objc private func permissionActionClicked() {
        if authorizationStatus == .notDetermined {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.viewModel.requestNotificationAuthorization()
                await self.refreshAuthorizationWarning()
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
