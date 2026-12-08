import AppKit

/// Modal sheet displaying the migration checklist, per-share dispositions, inline credential
/// resolution, and preference/merge options before atomically importing configuration.
@MainActor
final class ConfigurationImportViewController: NSViewController, NSTextFieldDelegate {
    private let viewModel: AppViewModel
    private var preview: ConfigurationImportPreview
    private let onCompleted: (ConfigurationImportResult) -> Void
    private let onCancel: () -> Void

    private var applyTask: Task<Void, Never>?
    private var isApplying = false
    private var isClosing = false
    private var didFinishApply = false
    private var manualPasswords: [UUID: String] = [:]

    private struct ChecklistRowRefs {
        let iconView: NSImageView
        let titleLabel: NSTextField
        let detailLabel: NSTextField
    }

    private struct ShareRowRefs {
        let itemID: UUID
        let includeCheckbox: NSButton
        let dispositionLabel: NSTextField
        let conflictPopUp: NSPopUpButton?
        let credentialLabel: NSTextField
        let passwordContainer: NSView?
        let passwordField: NSSecureTextField?
        let allowWithoutCredentialsCheckbox: NSButton?
        let messageLabel: NSTextField
    }

    private var checklistRefs: [ConfigurationMigrationChecklistItem.Kind: ChecklistRowRefs] = [:]
    private var shareRefs: [UUID: ShareRowRefs] = [:]

    private var optionsSection: SettingsSectionView?
    private var applyPreferencesRow: NSView?
    private let applyPreferencesCheckbox = NSButton(checkboxWithTitle: String(localized: "Apply app preferences"), target: nil, action: nil)
    private let preferencesSummaryLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
    private var preferencesWarningRow: NSView?
    private let preferencesWarningLabel = AppKitUI.makeLabel(
        String(localized: "Imported preferences enable notifications, but macOS permission still requires approval in System Settings."),
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .statusWarning
    )
    private let replaceAllCheckbox = NSButton(checkboxWithTitle: String(localized: "Replace all existing shares"), target: nil, action: nil)
    private let replaceAllCaptionLabel = AppKitUI.makeLabel(
        String(localized: "Existing shares not included in this import will be unmounted and removed along with their saved passwords."),
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .secondaryLabelColor
    )

    private let footerStatusLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let importButton = NSButton(title: String(localized: "Import"), target: nil, action: nil)

    init(
        viewModel: AppViewModel,
        preview: ConfigurationImportPreview,
        onCompleted: @escaping (ConfigurationImportResult) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.preview = preview
        self.onCompleted = onCompleted
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        applyTask?.cancel()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        isClosing = true
        manualPasswords.removeAll()
        if isApplying {
            // The engine cannot be safely interrupted mid-transaction. Let the
            // apply task finish and clean up its preview credentials afterward.
            return
        }
        applyTask?.cancel()
        applyTask = nil
        if !didFinishApply {
            let vm = viewModel
            let previewID = preview.previewID
            Task { @MainActor in
                await vm.cancelConfigurationImportPreview(id: previewID)
            }
        }
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let headerStack = NSStackView()
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 4
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "Import Configuration"),
            font: .systemFont(ofSize: 15, weight: .semibold),
            singleLine: true
        )
        let subtitleLabel = AppKitUI.makeLabel(
            makeHeaderSubtitle(),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )
        headerStack.addArrangedSubview(titleLabel)
        headerStack.addArrangedSubview(subtitleLabel)

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 16
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let checklistSection = makeChecklistSection()
        let sharesSection = makeSharesSection()
        let optionsSection = makeOptionsSection()
        self.optionsSection = optionsSection

        contentStack.addArrangedSubview(checklistSection)
        contentStack.addArrangedSubview(sharesSection)
        contentStack.addArrangedSubview(optionsSection)

        for section in [checklistSection, sharesSection, optionsSection] {
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        documentView.addSubview(contentStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 4),
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 2),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -2),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -6)
        ])

        let separator = AppKitUI.makeSeparator()
        let footer = makeFooter()

        root.addSubview(headerStack)
        root.addSubview(scrollView)
        root.addSubview(separator)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 720),
            root.heightAnchor.constraint(equalToConstant: 580),

            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            scrollView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            separator.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            footer.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
    }

    private func makeHeaderSubtitle() -> String {
        var parts: [String] = []
        if let appVersion = preview.appVersion {
            parts.append(String(localized: "Exported from v\(appVersion)"))
        }
        if let exportedAt = preview.exportedAt {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            parts.append(formatter.string(from: exportedAt))
        }
        parts.append(String(localized: "\(preview.items.count) share(s)"))
        if preview.hasCredentialEnvelope {
            if preview.decryptedCredentialsSucceeded {
                parts.append(String(localized: "Encrypted credentials decrypted"))
            } else if preview.skippedEncryptedCredentials {
                parts.append(String(localized: "Encrypted credentials skipped"))
            }
        } else {
            parts.append(String(localized: "Credentials excluded"))
        }
        return parts.joined(separator: " • ")
    }

    private func makeChecklistSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Migration Checklist"))
        for item in preview.checklist {
            let row = NSView()
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.setContentHuggingPriority(.required, for: .horizontal)

            let title = AppKitUI.makeLabel(
                item.title,
                font: .systemFont(ofSize: NSFont.systemFontSize, weight: .medium),
                singleLine: true
            )
            title.setContentHuggingPriority(.required, for: .horizontal)

            let detail = AppKitUI.makeLabel(
                item.detail ?? "",
                font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                color: .secondaryLabelColor
            )

            row.addSubview(icon)
            row.addSubview(title)
            row.addSubview(detail)

            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                icon.centerYAnchor.constraint(equalTo: title.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14),
                icon.heightAnchor.constraint(equalToConstant: 14),

                title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                title.topAnchor.constraint(equalTo: row.topAnchor),

                detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
                detail.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                detail.topAnchor.constraint(equalTo: row.topAnchor),
                detail.bottomAnchor.constraint(equalTo: row.bottomAnchor)
            ])

            section.addRow(row, insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14))
            checklistRefs[item.id] = ChecklistRowRefs(iconView: icon, titleLabel: title, detailLabel: detail)
        }
        return section
    }

    private func makeSharesSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Shares"))
        if preview.items.isEmpty {
            section.addRow(
                AppKitUI.makeLabel(
                    String(localized: "No shares are included in this configuration file."),
                    font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                    color: .secondaryLabelColor
                )
            )
            return section
        }

        for item in preview.items {
            let rowStack = NSStackView()
            rowStack.orientation = .vertical
            rowStack.alignment = .leading
            rowStack.spacing = 6

            let topRow = NSView()
            topRow.translatesAutoresizingMaskIntoConstraints = false

            let includeCheckbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(shareIncludeToggled(_:)))
            includeCheckbox.translatesAutoresizingMaskIntoConstraints = false
            includeCheckbox.setContentHuggingPriority(.required, for: .horizontal)
            includeCheckbox.setAccessibilityLabel(String(localized: "Include \(item.rawDisplayName)"))
            includeCheckbox.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)

            let nameLabel = AppKitUI.makeLabel(
                item.rawDisplayName,
                font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
                singleLine: true
            )
            let badge = ProtocolBadgeView(label: item.rawProtocolLabel)
            let destinationLabel = AppKitUI.makeLabel(
                item.rawDestinationSummary,
                font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                color: .secondaryLabelColor,
                singleLine: true
            )

            let dispositionLabel = AppKitUI.makeLabel(
                item.disposition.title,
                font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                singleLine: true
            )
            dispositionLabel.setContentHuggingPriority(.required, for: .horizontal)
            dispositionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            topRow.addSubview(includeCheckbox)
            topRow.addSubview(nameLabel)
            topRow.addSubview(badge)
            topRow.addSubview(destinationLabel)
            topRow.addSubview(dispositionLabel)

            var topConstraints: [NSLayoutConstraint] = [
                includeCheckbox.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
                includeCheckbox.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

                nameLabel.leadingAnchor.constraint(equalTo: includeCheckbox.trailingAnchor, constant: 6),
                nameLabel.topAnchor.constraint(equalTo: topRow.topAnchor),

                badge.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
                badge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

                destinationLabel.leadingAnchor.constraint(equalTo: includeCheckbox.trailingAnchor, constant: 6),
                destinationLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
                destinationLabel.bottomAnchor.constraint(equalTo: topRow.bottomAnchor),

                dispositionLabel.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
                dispositionLabel.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor)
            ]

            var conflictPopUp: NSPopUpButton?
            if item.matchedExistingShareID != nil && item.isValidEntry {
                let popUp = NSPopUpButton()
                popUp.controlSize = .small
                popUp.translatesAutoresizingMaskIntoConstraints = false
                popUp.addItems(withTitles: [
                    String(localized: "Skip"),
                    String(localized: "Replace existing")
                ])
                popUp.target = self
                popUp.action = #selector(conflictActionChanged(_:))
                popUp.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)
                popUp.setAccessibilityLabel(String(localized: "Conflict action for \(item.rawDisplayName)"))
                topRow.addSubview(popUp)
                topConstraints.append(contentsOf: [
                    popUp.trailingAnchor.constraint(equalTo: dispositionLabel.leadingAnchor, constant: -8),
                    popUp.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
                    badge.trailingAnchor.constraint(lessThanOrEqualTo: popUp.leadingAnchor, constant: -8),
                    destinationLabel.trailingAnchor.constraint(lessThanOrEqualTo: popUp.leadingAnchor, constant: -8)
                ])
                conflictPopUp = popUp
            } else {
                topConstraints.append(contentsOf: [
                    badge.trailingAnchor.constraint(lessThanOrEqualTo: dispositionLabel.leadingAnchor, constant: -8),
                    destinationLabel.trailingAnchor.constraint(lessThanOrEqualTo: dispositionLabel.leadingAnchor, constant: -8)
                ])
            }

            NSLayoutConstraint.activate(topConstraints)
            rowStack.addArrangedSubview(topRow)
            topRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

            let credentialLabel = AppKitUI.makeLabel(
                "",
                font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                color: .secondaryLabelColor
            )
            rowStack.addArrangedSubview(credentialLabel)

            // Provide inline password entry whenever a valid non-guest share does not already
            // have an exported or existing Keychain credential resolved.
            let needsInlineCredentialControls = item.isValidEntry
                && !item.isGuestOrAnonymous
                && !item.hasExportedCredential
                && !(item.hasExistingUUIDKeychainItem && !item.hasUUIDCollisionWithDifferentShare)
                && !(item.hasExistingDestinationKeychainItem && item.matchedExistingShareID != nil)

            var passwordContainer: NSView?
            var passwordField: NSSecureTextField?
            var allowWithoutCheckbox: NSButton?

            if needsInlineCredentialControls {
                let container = NSView()
                container.translatesAutoresizingMaskIntoConstraints = false

                let field = NSSecureTextField()
                field.controlSize = .small
                field.placeholderString = String(localized: "Enter password")
                field.delegate = self
                field.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)
                field.setAccessibilityLabel(String(localized: "Password for \(item.rawDisplayName)"))
                field.translatesAutoresizingMaskIntoConstraints = false

                let allowCheck = NSButton(
                    checkboxWithTitle: String(localized: "Import without credentials"),
                    target: self,
                    action: #selector(allowWithoutCredentialsToggled(_:))
                )
                allowCheck.controlSize = .small
                allowCheck.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)
                allowCheck.setAccessibilityLabel(String(localized: "Import \(item.rawDisplayName) without credentials"))
                allowCheck.translatesAutoresizingMaskIntoConstraints = false

                container.addSubview(field)
                container.addSubview(allowCheck)
                NSLayoutConstraint.activate([
                    field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 22),
                    field.topAnchor.constraint(equalTo: container.topAnchor),
                    field.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                    field.widthAnchor.constraint(equalToConstant: 210),

                    allowCheck.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 12),
                    allowCheck.centerYAnchor.constraint(equalTo: field.centerYAnchor),
                    allowCheck.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor)
                ])

                rowStack.addArrangedSubview(container)
                container.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

                passwordContainer = container
                passwordField = field
                allowWithoutCheckbox = allowCheck
            }

            let messageLabel = AppKitUI.makeLabel(
                "",
                font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                color: .statusError
            )
            rowStack.addArrangedSubview(messageLabel)

            section.addRow(rowStack, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
            shareRefs[item.id] = ShareRowRefs(
                itemID: item.id,
                includeCheckbox: includeCheckbox,
                dispositionLabel: dispositionLabel,
                conflictPopUp: conflictPopUp,
                credentialLabel: credentialLabel,
                passwordContainer: passwordContainer,
                passwordField: passwordField,
                allowWithoutCredentialsCheckbox: allowWithoutCheckbox,
                messageLabel: messageLabel
            )
        }
        return section
    }

    private func makeOptionsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Options"))

        applyPreferencesCheckbox.state = preview.applyPreferences ? .on : .off
        applyPreferencesCheckbox.target = self
        applyPreferencesCheckbox.action = #selector(applyPreferencesToggled)
        applyPreferencesCheckbox.setAccessibilityLabel(String(localized: "Apply app preferences"))

        let prefsContainer = NSStackView()
        prefsContainer.orientation = .vertical
        prefsContainer.alignment = .leading
        prefsContainer.spacing = 4
        prefsContainer.addArrangedSubview(applyPreferencesCheckbox)
        prefsContainer.addArrangedSubview(preferencesSummaryLabel)

        applyPreferencesRow = section.addRow(prefsContainer)
        let warningRow = section.addRow(preferencesWarningLabel)
        preferencesWarningRow = warningRow

        if let prefs = preview.importedPreferences {
            let notifState = prefs.notifications.isEnabled
                ? String(localized: "Notifications enabled")
                : String(localized: "Notifications disabled")
            preferencesSummaryLabel.stringValue = String(
                localized: "Watchdog interval: \(prefs.watchdogInterval.label) • \(notifState)"
            )
        } else {
            section.setRow(applyPreferencesRow, hidden: true)
            section.setRow(warningRow, hidden: true)
        }

        replaceAllCheckbox.state = preview.mode == .replaceAll ? .on : .off
        replaceAllCheckbox.target = self
        replaceAllCheckbox.action = #selector(replaceAllToggled)
        replaceAllCheckbox.setAccessibilityLabel(String(localized: "Replace all existing shares"))

        let replaceContainer = NSStackView()
        replaceContainer.orientation = .vertical
        replaceContainer.alignment = .leading
        replaceContainer.spacing = 4
        replaceContainer.addArrangedSubview(replaceAllCheckbox)
        replaceContainer.addArrangedSubview(replaceAllCaptionLabel)
        section.addRow(replaceContainer)

        return section
    }

    private func makeFooter() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        footerStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.setAccessibilityLabel(String(localized: "Cancel import"))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        importButton.bezelStyle = .rounded
        importButton.keyEquivalent = "\r"
        importButton.target = self
        importButton.action = #selector(importClicked)
        importButton.setAccessibilityLabel(String(localized: "Apply configuration import"))
        importButton.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(spinner)
        container.addSubview(footerStatusLabel)
        container.addSubview(cancelButton)
        container.addSubview(importButton)

        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            spinner.centerYAnchor.constraint(equalTo: importButton.centerYAnchor),

            footerStatusLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 8),
            footerStatusLabel.centerYAnchor.constraint(equalTo: importButton.centerYAnchor),
            footerStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -12),

            cancelButton.trailingAnchor.constraint(equalTo: importButton.leadingAnchor, constant: -8),
            cancelButton.topAnchor.constraint(equalTo: container.topAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            importButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            importButton.topAnchor.constraint(equalTo: container.topAnchor),
            importButton.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        return container
    }

    // MARK: - Rendering

    private func render() {
        for checklistItem in preview.checklist {
            guard let refs = checklistRefs[checklistItem.id] else { continue }
            switch checklistItem.status {
            case .passed:
                refs.iconView.image = AppKitUI.makeSymbolImage(named: "checkmark.circle.fill", pointSize: 13)
                refs.iconView.contentTintColor = .statusSuccess
            case .warning:
                refs.iconView.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: 13)
                refs.iconView.contentTintColor = .statusWarning
            case .failed:
                refs.iconView.image = AppKitUI.makeSymbolImage(named: "xmark.octagon.fill", pointSize: 13)
                refs.iconView.contentTintColor = .statusError
            }
            refs.detailLabel.stringValue = checklistItem.detail ?? ""
            refs.detailLabel.textColor = checklistItem.status == .failed ? .statusError : .secondaryLabelColor
        }

        for item in preview.items {
            guard let refs = shareRefs[item.id] else { continue }
            refs.includeCheckbox.isEnabled = item.canToggleInclude && !isApplying
            refs.includeCheckbox.state = item.isIncluded ? .on : .off

            let disposition = item.disposition
            refs.dispositionLabel.stringValue = disposition.title
            switch disposition {
            case .new:
                refs.dispositionLabel.textColor = .statusSuccess
            case .replaceExisting:
                refs.dispositionLabel.textColor = .statusWarning
            case .skip:
                refs.dispositionLabel.textColor = .secondaryLabelColor
            case .needsCredentials, .invalid:
                refs.dispositionLabel.textColor = .statusError
            }

            if let conflictPopUp = refs.conflictPopUp {
                conflictPopUp.isEnabled = !isApplying
                conflictPopUp.selectItem(at: item.replaceExisting && item.isIncluded ? 1 : 0)
            }

            refs.credentialLabel.stringValue = String(localized: "Credentials: \(item.credentialStatus.title)")
            if item.isGuestOrAnonymous {
                refs.credentialLabel.textColor = .secondaryLabelColor
            } else if item.credentialStatus == .missing {
                refs.credentialLabel.textColor = item.allowWithoutCredentials ? .statusWarning : .statusError
            } else {
                refs.credentialLabel.textColor = .secondaryLabelColor
            }

            if let passwordContainer = refs.passwordContainer {
                passwordContainer.isHidden = !item.isIncluded
                refs.passwordField?.isEnabled = !isApplying
                refs.allowWithoutCredentialsCheckbox?.isEnabled = !isApplying
                refs.allowWithoutCredentialsCheckbox?.state = item.allowWithoutCredentials ? .on : .off
            }

            let blocking = item.blockingErrors
            let warnings = item.warnings
            if !blocking.isEmpty {
                refs.messageLabel.stringValue = blocking.joined(separator: " ")
                refs.messageLabel.textColor = .statusError
                refs.messageLabel.isHidden = false
            } else if !warnings.isEmpty {
                refs.messageLabel.stringValue = warnings.joined(separator: " ")
                refs.messageLabel.textColor = .statusWarning
                refs.messageLabel.isHidden = false
            } else {
                refs.messageLabel.stringValue = ""
                refs.messageLabel.isHidden = true
            }
        }

        applyPreferencesCheckbox.isEnabled = !isApplying && preview.importedPreferences != nil
        applyPreferencesCheckbox.state = preview.applyPreferences ? .on : .off

        let showPrefWarning = preview.applyPreferences
            && (preview.importedPreferences?.notifications.isEnabled == true)
            && !preview.notificationAuthorizationStatus.allowsDelivery
        optionsSection?.setRow(preferencesWarningRow, hidden: !showPrefWarning)

        replaceAllCheckbox.isEnabled = !isApplying
        replaceAllCheckbox.state = preview.mode == .replaceAll ? .on : .off

        if isApplying {
            spinner.startAnimation(nil)
            footerStatusLabel.stringValue = String(localized: "Applying configuration…")
            footerStatusLabel.textColor = .secondaryLabelColor
        } else {
            spinner.stopAnimation(nil)
            if let blocking = preview.blockingErrors.first {
                footerStatusLabel.stringValue = blocking
                footerStatusLabel.textColor = .statusError
            } else if !preview.hasActionableSelection {
                footerStatusLabel.stringValue = String(localized: "Select at least one share or preference to import.")
                footerStatusLabel.textColor = .secondaryLabelColor
            } else if let warning = preview.warnings.first {
                footerStatusLabel.stringValue = warning
                footerStatusLabel.textColor = .statusWarning
            } else {
                footerStatusLabel.stringValue = String(localized: "Ready to import.")
                footerStatusLabel.textColor = .secondaryLabelColor
            }
        }

        importButton.isEnabled = !isApplying && preview.canImport
        cancelButton.isEnabled = !isApplying
    }

    // MARK: - Actions

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSecureTextField,
              let rawID = field.identifier?.rawValue,
              let itemID = UUID(uuidString: rawID) else {
            return
        }
        let value = field.stringValue
        if value.isEmpty {
            manualPasswords.removeValue(forKey: itemID)
            preview.setHasManualPassword(false, forItemID: itemID)
        } else {
            manualPasswords[itemID] = value
            preview.setHasManualPassword(true, forItemID: itemID)
        }
        render()
    }

    @objc private func shareIncludeToggled(_ sender: NSButton) {
        guard let rawID = sender.identifier?.rawValue,
              let itemID = UUID(uuidString: rawID) else {
            return
        }
        preview.setIncluded(sender.state == .on, forItemID: itemID)
        render()
    }

    @objc private func conflictActionChanged(_ sender: NSPopUpButton) {
        guard let rawID = sender.identifier?.rawValue,
              let itemID = UUID(uuidString: rawID) else {
            return
        }
        let replace = sender.indexOfSelectedItem == 1
        preview.setIncluded(replace, forItemID: itemID)
        render()
    }

    @objc private func allowWithoutCredentialsToggled(_ sender: NSButton) {
        guard let rawID = sender.identifier?.rawValue,
              let itemID = UUID(uuidString: rawID) else {
            return
        }
        preview.setAllowWithoutCredentials(sender.state == .on, forItemID: itemID)
        render()
    }

    @objc private func applyPreferencesToggled() {
        preview.applyPreferences = applyPreferencesCheckbox.state == .on
        render()
    }

    @objc private func replaceAllToggled() {
        let mode: ConfigurationImportMode = (replaceAllCheckbox.state == .on) ? .replaceAll : .merge
        preview.setMode(mode)
        render()
    }

    @objc private func cancelClicked() {
        guard !isApplying else { return }
        applyTask?.cancel()
        applyTask = nil
        manualPasswords.removeAll()
        onCancel()
    }

    @objc private func importClicked() {
        guard preview.canImport, !isApplying else { return }

        if preview.mode == .replaceAll {
            let removedCount = preview.removedExistingSharesInReplaceAll.count
            guard let window = view.window else {
                footerStatusLabel.stringValue = String(localized: "Cannot confirm replacing all shares without an active window.")
                footerStatusLabel.textColor = .statusError
                return
            }

            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(localized: "Replace All Existing Shares?")
            if removedCount > 0 {
                alert.informativeText = String(
                    localized: "\(removedCount) existing share(s) not matched by this import will be unmounted, removed from ShareKeeper, and have their saved Keychain passwords deleted."
                )
            } else {
                alert.informativeText = String(
                    localized: "All existing shares will be replaced by this imported configuration."
                )
            }
            alert.addButton(withTitle: String(localized: "Replace All"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn {
                    self?.executeImport()
                }
            }
            return
        }

        executeImport()
    }

    private func executeImport() {
        let plan = preview.makePlan(manualCredentials: manualPasswords)
        isApplying = true
        render()

        applyTask?.cancel()
        applyTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.viewModel.applyConfigurationImport(plan)
            guard !Task.isCancelled else { return }

            self.isApplying = false
            self.manualPasswords.removeAll()
            self.didFinishApply = result.succeeded
            self.render()

            if result.succeeded {
                self.onCompleted(result)
            } else {
                if self.isClosing {
                    await self.viewModel.cancelConfigurationImportPreview(id: plan.previewID)
                }
                if let error = result.error {
                    self.footerStatusLabel.stringValue = error.localizedDescription
                    self.footerStatusLabel.textColor = .statusError
                }
            }
        }
    }
}
