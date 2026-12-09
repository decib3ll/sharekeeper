import AppKit

//
//  Section builders for ShareEditorViewController, split out of the main file to keep the
//  behavior-critical state/actions reviewable. No behavior changes; members are module-
//  internal so the extension can reach them.
//
extension ShareEditorViewController {
    // MARK: - Section Builders

    func makeAdoptionSection() -> SettingsSectionView {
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

    func makeDiagnosticsSection() -> SettingsSectionView {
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
            diagnosticsIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            diagnosticsIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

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

    func makeConnectionSection() -> SettingsSectionView {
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
        let portPreferredWidth = portStack.widthAnchor.constraint(equalToConstant: Design.FieldWidth.text)
        portPreferredWidth.priority = .defaultHigh
        portPreferredWidth.isActive = true
        portStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        section.addLabeledRow(title: String(localized: "Custom Port"), control: portStack, maxLabelWidth: 180)

        portValidationRow = section.addRow(portValidationLabel)

        sharePathsStack.orientation = .vertical
        sharePathsStack.alignment = .leading
        sharePathsStack.spacing = 6
        sharePathsStack.translatesAutoresizingMaskIntoConstraints = false

        addPathButton.image = AppKitUI.makeSymbolImage(named: "plus", pointSize: Design.Icon.badge)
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
        let pathsPreferredWidth = sharePathsControl.widthAnchor.constraint(equalToConstant: Design.FieldWidth.text)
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

    func makeCredentialsSection() -> SettingsSectionView {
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

    func makeNetworkSection() -> SettingsSectionView {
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
        let ssidWidth = ssidControl.widthAnchor.constraint(equalToConstant: Design.FieldWidth.text)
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

    func makeReconnectSection() -> SettingsSectionView {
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
            reconnectStatusIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameRow),
            reconnectStatusIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameRow),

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

    func makeNumericStepperControl(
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
        field.widthAnchor.constraint(equalToConstant: Design.FieldWidth.port).isActive = true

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

    func setupBanner() {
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

    func makeFooterBar() -> NSView {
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

    func configureTextField(_ field: NSTextField, placeholder: String, disableAutocorrect: Bool) {
        field.delegate = self
        field.placeholderString = placeholder
        field.translatesAutoresizingMaskIntoConstraints = false
        if disableAutocorrect {
            field.isAutomaticTextCompletionEnabled = false
        }
    }

    func makeExpandingFieldWrapper(_ field: NSView) -> NSView {
        field.translatesAutoresizingMaskIntoConstraints = false
        let preferredWidth = field.widthAnchor.constraint(equalToConstant: Design.FieldWidth.text)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: Design.FieldWidth.minimumText).isActive = true
        return field
    }

    func makeInfoRow(label: NSTextField) -> NSView {
        let container = NSView()
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "info.circle", pointSize: Design.Icon.caption)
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

}
