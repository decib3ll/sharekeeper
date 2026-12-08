import AppKit

/// Sheet presenting export options, optional passphrase entry, and explicit credential confirmation.
@MainActor
final class ConfigurationExportViewController: NSViewController, NSTextFieldDelegate {
    private let viewModel: AppViewModel
    private let onConfirmed: (Bool, Bool, String?) -> Void
    private let onCancel: () -> Void

    private var countTask: Task<Void, Never>?
    private var isCountingCredentials = false

    private let includePreferencesSwitch = NSSwitch()
    private let includeCredentialsSwitch = NSSwitch()

    private var passphraseSection: SettingsSectionView?
    private let passphraseField = NSSecureTextField()
    private let confirmPassphraseField = NSSecureTextField()
    private var validationRow: NSView?
    private let validationLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .statusError
    )

    private let spinner = NSProgressIndicator()
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let exportButton = NSButton(title: String(localized: "Export…"), target: nil, action: nil)

    init(
        viewModel: AppViewModel,
        onConfirmed: @escaping (Bool, Bool, String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onConfirmed = onConfirmed
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        countTask?.cancel()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        countTask?.cancel()
        countTask = nil
        clearPassphraseFields()
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 14
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "Export Configuration"),
            font: .systemFont(ofSize: 15, weight: .semibold),
            singleLine: true
        )
        let subtitleLabel = AppKitUI.makeLabel(
            String(localized: "Export share definitions and preferences as JSON to transfer to another Mac."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )

        let optionsSection = makeOptionsSection()
        let passphraseSection = makePassphraseSection()
        self.passphraseSection = passphraseSection

        let footer = makeFooter()

        contentStack.addArrangedSubview(titleLabel)
        contentStack.addArrangedSubview(subtitleLabel)
        contentStack.addArrangedSubview(optionsSection)
        contentStack.addArrangedSubview(passphraseSection)
        contentStack.addArrangedSubview(footer)

        for child in [subtitleLabel, optionsSection, passphraseSection, footer] {
            child.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        root.addSubview(contentStack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 480),
            contentStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        updateUIState()
    }

    private func makeOptionsSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Options"))

        includePreferencesSwitch.controlSize = .small
        includePreferencesSwitch.state = .on
        includePreferencesSwitch.setAccessibilityLabel(String(localized: "Include app preferences"))
        section.addLabeledRow(
            title: String(localized: "Include app preferences"),
            control: includePreferencesSwitch
        )

        includeCredentialsSwitch.controlSize = .small
        includeCredentialsSwitch.state = .off
        includeCredentialsSwitch.target = self
        includeCredentialsSwitch.action = #selector(includeCredentialsChanged)
        includeCredentialsSwitch.setAccessibilityLabel(String(localized: "Include credentials (encrypted)"))
        section.addLabeledRow(
            title: String(localized: "Include credentials (encrypted)"),
            control: includeCredentialsSwitch
        )

        let caption = AppKitUI.makeLabel(
            String(localized: "Credentials are excluded by default. Encrypted exports protect passwords with AES-256-GCM, and are only as safe as your passphrase."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )
        section.addRow(caption)

        return section
    }

    private func makePassphraseSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Encryption Passphrase"))

        let warning = AppKitUI.makeLabel(
            String(localized: "Anyone who obtains the exported file and this passphrase can decrypt and recover your saved passwords. Minimum 12 characters."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .statusWarning
        )
        section.addRow(warning)

        passphraseField.placeholderString = String(localized: "At least 12 characters")
        passphraseField.delegate = self
        passphraseField.setAccessibilityLabel(String(localized: "Encryption passphrase"))
        passphraseField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        section.addLabeledRow(title: String(localized: "Passphrase"), control: passphraseField)

        confirmPassphraseField.placeholderString = String(localized: "Re-enter passphrase")
        confirmPassphraseField.delegate = self
        confirmPassphraseField.setAccessibilityLabel(String(localized: "Confirm encryption passphrase"))
        confirmPassphraseField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        section.addLabeledRow(title: String(localized: "Confirm Passphrase"), control: confirmPassphraseField)

        let addedValidation = section.addRow(validationLabel)
        validationRow = addedValidation
        section.setRow(addedValidation, hidden: true)

        return section
    }

    private func makeFooter() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityLabel(String(localized: "Cancel export"))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        exportButton.bezelStyle = .rounded
        exportButton.keyEquivalent = "\r"
        exportButton.target = self
        exportButton.action = #selector(exportClicked)
        exportButton.setAccessibilityLabel(String(localized: "Continue to save configuration"))
        exportButton.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(spinner)
        container.addSubview(cancelButton)
        container.addSubview(exportButton)

        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            spinner.centerYAnchor.constraint(equalTo: exportButton.centerYAnchor),

            cancelButton.trailingAnchor.constraint(equalTo: exportButton.leadingAnchor, constant: -8),
            cancelButton.topAnchor.constraint(equalTo: container.topAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            exportButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            exportButton.topAnchor.constraint(equalTo: container.topAnchor),
            exportButton.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        return container
    }

    func controlTextDidChange(_ obj: Notification) {
        updateUIState()
    }

    private var passphraseValidationMessage: String? {
        guard includeCredentialsSwitch.state == .on else { return nil }
        let passphrase = passphraseField.stringValue
        let confirmation = confirmPassphraseField.stringValue

        if passphrase.isEmpty && confirmation.isEmpty {
            return String(localized: "Enter a passphrase of at least 12 characters.")
        }
        if passphrase.count < ConfigurationCredentialEnvelope.minimumPassphraseLength {
            return String(localized: "Passphrase must be at least 12 characters (\(passphrase.count)/12).")
        }
        if passphrase != confirmation {
            return String(localized: "Passphrases do not match.")
        }
        return nil
    }

    private func updateUIState() {
        let includeCredentials = includeCredentialsSwitch.state == .on
        passphraseSection?.isHidden = !includeCredentials

        if !includeCredentials {
            clearPassphraseFields()
        }

        if let validationMessage = passphraseValidationMessage, includeCredentials {
            validationLabel.stringValue = validationMessage
            passphraseSection?.setRow(validationRow, hidden: false)
        } else {
            validationLabel.stringValue = ""
            passphraseSection?.setRow(validationRow, hidden: true)
        }

        if isCountingCredentials {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }

        includePreferencesSwitch.isEnabled = !isCountingCredentials
        includeCredentialsSwitch.isEnabled = !isCountingCredentials
        passphraseField.isEnabled = !isCountingCredentials
        confirmPassphraseField.isEnabled = !isCountingCredentials
        exportButton.isEnabled = !isCountingCredentials && passphraseValidationMessage == nil

        view.layoutSubtreeIfNeeded()
    }

    private func clearPassphraseFields() {
        passphraseField.stringValue = ""
        confirmPassphraseField.stringValue = ""
    }

    @objc private func includeCredentialsChanged() {
        updateUIState()
        if includeCredentialsSwitch.state == .on {
            view.window?.makeFirstResponder(passphraseField)
        }
    }

    @objc private func cancelClicked() {
        countTask?.cancel()
        countTask = nil
        clearPassphraseFields()
        onCancel()
    }

    @objc private func exportClicked() {
        let includePreferences = includePreferencesSwitch.state == .on
        let includeCredentials = includeCredentialsSwitch.state == .on

        guard includeCredentials else {
            onConfirmed(includePreferences, false, nil)
            return
        }

        guard passphraseValidationMessage == nil else {
            updateUIState()
            return
        }

        let passphrase = passphraseField.stringValue
        isCountingCredentials = true
        updateUIState()

        countTask?.cancel()
        countTask = Task { [weak self] in
            guard let self else { return }
            let summaryResult = await self.viewModel.countSharesWithSavedCredentials()
            guard !Task.isCancelled else { return }
            self.isCountingCredentials = false
            self.updateUIState()

            switch summaryResult {
            case let .failure(error):
                self.validationLabel.stringValue = error.localizedDescription
                self.passphraseSection?.setRow(self.validationRow, hidden: false)

            case let .success(summary):
                self.presentCredentialConfirmationAlert(
                    summary: summary,
                    includePreferences: includePreferences,
                    passphrase: passphrase
                )
            }
        }
    }

    private func presentCredentialConfirmationAlert(
        summary: ConfigurationCredentialSummary,
        includePreferences: Bool,
        passphrase: String
    ) {
        guard let window = view.window else {
            clearPassphraseFields()
            validationLabel.stringValue = String(localized: "Cannot confirm encrypted credential export without an active window.")
            passphraseSection?.setRow(validationRow, hidden: false)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Export Encrypted Credentials?")

        var lines: [String] = []
        if summary.savedCredentialCount == 1 {
            lines.append(String(localized: "1 share has a saved password in your Keychain that will be included in this export."))
        } else {
            lines.append(String(localized: "\(summary.savedCredentialCount) shares have saved passwords in your Keychain that will be included in this export."))
        }
        if summary.missingCredentialCount > 0 {
            lines.append(String(localized: "\(summary.missingCredentialCount) non-guest share(s) do not have a saved password and will be skipped."))
        }
        lines.append(String(localized: "Anyone with the exported file and your passphrase can decrypt and recover these credentials."))

        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "Continue"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                self.clearPassphraseFields()
                self.onConfirmed(includePreferences, true, passphrase)
            }
        }
    }
}
