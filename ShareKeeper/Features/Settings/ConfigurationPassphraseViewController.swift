import AppKit

/// Modal sheet prompting for the export passphrase when importing a file with encrypted credentials.
@MainActor
final class ConfigurationPassphraseViewController: NSViewController, NSTextFieldDelegate {
    private let viewModel: AppViewModel
    private let configurationData: Data
    private let onPreviewReady: (ConfigurationImportPreview) -> Void
    private let onCancel: () -> Void

    private var decryptTask: Task<Void, Never>?
    private var isDecrypting = false
    private var errorMessage: String?

    private let passphraseField = NSSecureTextField()
    private let errorLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .statusError
    )
    private let spinner = NSProgressIndicator()
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let skipCredentialsButton = NSButton(title: String(localized: "Import Without Credentials"), target: nil, action: nil)
    private let decryptButton = NSButton(title: String(localized: "Decrypt"), target: nil, action: nil)

    init(
        viewModel: AppViewModel,
        configurationData: Data,
        onPreviewReady: @escaping (ConfigurationImportPreview) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.configurationData = configurationData
        self.onPreviewReady = onPreviewReady
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        decryptTask?.cancel()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        decryptTask?.cancel()
        decryptTask = nil
        passphraseField.stringValue = ""
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "Enter Export Passphrase"),
            font: .systemFont(ofSize: 15, weight: .semibold),
            singleLine: true
        )
        let subtitleLabel = AppKitUI.makeLabel(
            String(localized: "This configuration file contains encrypted credentials. Enter the passphrase used when exporting it, or continue without decrypting credentials."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )

        let section = SettingsSectionView()
        passphraseField.placeholderString = String(localized: "Passphrase")
        passphraseField.delegate = self
        passphraseField.setAccessibilityLabel(String(localized: "Import decryption passphrase"))
        passphraseField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        section.addLabeledRow(title: String(localized: "Passphrase"), control: passphraseField)

        errorLabel.isHidden = true

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.setAccessibilityLabel(String(localized: "Cancel import"))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        skipCredentialsButton.bezelStyle = .rounded
        skipCredentialsButton.target = self
        skipCredentialsButton.action = #selector(importWithoutCredentialsClicked)
        skipCredentialsButton.setAccessibilityLabel(String(localized: "Import without encrypted credentials"))
        skipCredentialsButton.translatesAutoresizingMaskIntoConstraints = false

        decryptButton.bezelStyle = .rounded
        decryptButton.keyEquivalent = "\r"
        decryptButton.target = self
        decryptButton.action = #selector(decryptClicked)
        decryptButton.setAccessibilityLabel(String(localized: "Decrypt configuration credentials"))
        decryptButton.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(spinner)
        footer.addSubview(cancelButton)
        footer.addSubview(skipCredentialsButton)
        footer.addSubview(decryptButton)

        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            spinner.centerYAnchor.constraint(equalTo: decryptButton.centerYAnchor),

            cancelButton.trailingAnchor.constraint(equalTo: skipCredentialsButton.leadingAnchor, constant: -8),
            cancelButton.topAnchor.constraint(equalTo: footer.topAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor),

            skipCredentialsButton.trailingAnchor.constraint(equalTo: decryptButton.leadingAnchor, constant: -8),
            skipCredentialsButton.topAnchor.constraint(equalTo: footer.topAnchor),
            skipCredentialsButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor),

            decryptButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            decryptButton.topAnchor.constraint(equalTo: footer.topAnchor),
            decryptButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor)
        ])

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(section)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(footer)

        for view in [subtitleLabel, section, errorLabel, footer] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 490),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        updateUIState()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(passphraseField)
    }

    func controlTextDidChange(_ obj: Notification) {
        if errorMessage != nil {
            errorMessage = nil
        }
        updateUIState()
    }

    private func updateUIState() {
        if isDecrypting {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }

        if let errorMessage, !errorMessage.isEmpty {
            errorLabel.stringValue = errorMessage
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }

        passphraseField.isEnabled = !isDecrypting
        skipCredentialsButton.isEnabled = !isDecrypting
        decryptButton.isEnabled = !isDecrypting && !passphraseField.stringValue.isEmpty
    }

    @objc private func cancelClicked() {
        decryptTask?.cancel()
        decryptTask = nil
        passphraseField.stringValue = ""
        onCancel()
    }

    @objc private func decryptClicked() {
        let passphrase = passphraseField.stringValue
        guard !passphrase.isEmpty, !isDecrypting else { return }

        runPreview(passphrase: passphrase, allowMissingDecryptedCredentials: false)
    }

    @objc private func importWithoutCredentialsClicked() {
        guard !isDecrypting else { return }
        passphraseField.stringValue = ""
        runPreview(passphrase: nil, allowMissingDecryptedCredentials: true)
    }

    private func runPreview(passphrase: String?, allowMissingDecryptedCredentials: Bool) {
        isDecrypting = true
        errorMessage = nil
        updateUIState()

        decryptTask?.cancel()
        decryptTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.viewModel.previewConfigurationImport(
                data: self.configurationData,
                passphrase: passphrase,
                allowMissingDecryptedCredentials: allowMissingDecryptedCredentials
            )
            if Task.isCancelled {
                if case let .success(preview) = result {
                    await self.viewModel.cancelConfigurationImportPreview(id: preview.previewID)
                }
                return
            }
            self.isDecrypting = false

            switch result {
            case let .success(preview):
                self.passphraseField.stringValue = ""
                self.onPreviewReady(preview)

            case let .failure(error):
                self.errorMessage = error.localizedDescription
                self.updateUIState()
                self.view.window?.makeFirstResponder(self.passphraseField)
            }
        }
    }
}
