import AppKit
import SwiftUI

/// Multi-protocol share configuration form supporting port overrides, guest mode,
/// Keychain credentials, Wi-Fi SSID filters, and live connection testing.
struct ShareEditorView: View {
    @Environment(AppViewModel.self) private var viewModel

    let originalShare: ShareConfig
    let isNewShare: Bool
    let onSaved: (UUID) -> Void
    let onCancelNew: (() -> Void)?

    @State private var draft: ShareConfig
    @State private var portOverrideText: String
    @State private var password = ""
    @State private var loadedPassword = ""
    @State private var passwordLoadError: String?
    @State private var saveError: String?
    @State private var wifiSSIDText: String
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var isLoadingPassword: Bool
    @State private var isResolvingSSID = false
    @State private var ssidNotice: String?
    @State private var ssidPermissionDenied = false
    @State private var testResult: ConnectionTestResult?
    @State private var ssidResolver = WiFiSSIDResolver()

    init(
        share: ShareConfig,
        isNewShare: Bool,
        onSaved: @escaping (UUID) -> Void,
        onCancelNew: (() -> Void)?
    ) {
        self.originalShare = share
        self.isNewShare = isNewShare
        self.onSaved = onSaved
        self.onCancelNew = onCancelNew
        _draft = State(initialValue: share)
        _portOverrideText = State(initialValue: share.portOverride.map(String.init) ?? "")
        _wifiSSIDText = State(initialValue: share.wifiSSIDFilter ?? "")
        _isLoadingPassword = State(initialValue: !isNewShare)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Connection") {
                    TextField("Display Name", text: $draft.displayName, prompt: Text("e.g. Home NAS Media"))

                    Picker("Protocol", selection: $draft.protocolType) {
                        ForEach(ShareProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .onChange(of: draft.protocolType) { oldProto, newProto in
                        if isNewShare && draft.isGuestOrAnonymous == oldProto.defaultGuestMode {
                            draft.isGuestOrAnonymous = newProto.defaultGuestMode
                        }
                        testResult = nil
                    }

                    if let readOnlyNote = draft.protocolType.readOnlyNote {
                        Label(readOnlyNote, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    TextField("Server / IP", text: $draft.host, prompt: Text("e.g. 192.168.1.50 or nas.local"))
                        .autocorrectionDisabled(true)

                    LabeledContent("Custom Port") {
                        HStack(spacing: 8) {
                            TextField(
                                "Custom Port",
                                text: $portOverrideText,
                                prompt: Text("Default (\(draft.protocolType.defaultPort))")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)

                            if !portOverrideText.isEmpty {
                                Button("Reset") {
                                    portOverrideText = ""
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    if let portValidationMessage {
                        Text(portValidationMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    TextField(
                        draft.protocolType.sharePathLabel,
                        text: $draft.sharePath,
                        prompt: Text(draft.protocolType.sharePathPlaceholder)
                    )
                    .autocorrectionDisabled(true)

                    if draft.protocolType == .smb && builtDraft.isServerRoot {
                        Label(
                            "Leave this blank to connect to the server root. macOS will ask which shares to mount if the server root cannot be mounted directly.",
                            systemImage: "info.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    if let urlPreview = builtDraft.mountURL?.absoluteString {
                        LabeledContent("Mount URL") {
                            Text(urlPreview)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("Credentials (Stored in Keychain)") {
                    Toggle("Guest / Anonymous Access", isOn: $draft.isGuestOrAnonymous)

                    if !draft.isGuestOrAnonymous {
                        TextField("Username", text: $draft.username, prompt: Text("Account username"))
                            .autocorrectionDisabled(true)
                        SecureField("Password", text: $password, prompt: Text("Stored securely in macOS Keychain"))

                        if isLoadingPassword {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading saved password…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let passwordLoadError {
                            Label(passwordLoadError, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Section("Network Filter") {
                    LabeledContent("Required Wi-Fi SSID") {
                        HStack(spacing: 8) {
                            TextField(
                                "Required Wi-Fi SSID",
                                text: $wifiSSIDText,
                                prompt: Text("Any network (optional)")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled(true)
                            .onChange(of: wifiSSIDText) { _, _ in
                                ssidNotice = nil
                                ssidPermissionDenied = false
                            }

                            Button {
                                resolveCurrentSSID()
                            } label: {
                                if isResolvingSSID {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("Use Current")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isResolvingSSID)
                        }
                    }

                    if let ssidNotice {
                        HStack(spacing: 8) {
                            Text(ssidNotice)
                                .font(.caption)
                                .foregroundStyle(.orange)

                            if ssidPermissionDenied {
                                Spacer()
                                Button("Location Settings") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        Text("If set, ShareKeeper only attempts mounting when connected to this Wi-Fi network.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            if let bannerContent = resultBannerContent {
                Divider()
                resultBanner(bannerContent)
            }

            Divider()

            footerBar
        }
        .task(id: originalShare.id) {
            guard !isNewShare else { return }
            isLoadingPassword = true
            let result = await viewModel.loadPassword(for: originalShare.id)
            password = result.password
            loadedPassword = result.password
            passwordLoadError = result.errorMessage.map {
                String(localized: "Could not read the saved password. \($0)")
            }
            isLoadingPassword = false
        }
        .onChange(of: builtDraft.destinationKey) { _, _ in
            testResult = nil
            saveError = nil
        }
    }

    private var footerBar: some View {
        HStack {
            Button {
                runConnectionTest()
            } label: {
                if isTesting {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Testing...")
                    }
                } else {
                    Text("Test Connection")
                }
            }
            .disabled(isTesting || isLoadingPassword || !isFormValid)

            Spacer()

            if let onCancelNew {
                Button("Cancel") {
                    onCancelNew()
                }
            } else {
                let status = viewModel.status(for: originalShare)
                Button(status.isConnected ? String(localized: "Unmount") : String(localized: "Mount Now")) {
                    Task {
                        await viewModel.toggleMount(for: originalShare)
                    }
                }
                .disabled(status.isConnecting || hasUnsavedChanges || isSaving)
            }

            Button {
                saveShare()
            } label: {
                if isSaving {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Saving...")
                    }
                } else {
                    Text(isNewShare ? String(localized: "Add Share") : String(localized: "Save"))
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                !isFormValid
                    || isSaving
                    || isLoadingPassword
                    || (!isNewShare && !hasUnsavedChanges)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var builtDraft: ShareConfig {
        var copy = draft
        let trimmedPort = portOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = UInt16(trimmedPort), parsed > 0 {
            copy.portOverride = parsed
        } else {
            copy.portOverride = nil
        }

        let trimmedSSID = wifiSSIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.wifiSSIDFilter = trimmedSSID.isEmpty ? nil : trimmedSSID
        return copy
    }

    private var portValidationMessage: String? {
        let trimmed = portOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let port = UInt16(trimmed), port > 0 else {
            return String(localized: "Enter a port between 1 and 65535.")
        }
        return nil
    }

    private var isFormValid: Bool {
        builtDraft.isValidConfiguration && portValidationMessage == nil
    }

    private var hasUnsavedChanges: Bool {
        if isNewShare {
            return true
        }
        return builtDraft != originalShare || password != loadedPassword
    }

    private var resultBannerContent: (message: String, success: Bool)? {
        if let saveError {
            return (saveError, false)
        }
        if let testResult {
            return (testResult.message, testResult.success)
        }
        return nil
    }

    private func resultBanner(_ content: (message: String, success: Bool)) -> some View {
        Label(
            content.message,
            systemImage: content.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .font(.caption)
        .foregroundStyle(content.success ? .green : .red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityLabel(content.message)
    }

    private func resolveCurrentSSID() {
        ssidNotice = nil
        ssidPermissionDenied = false
        isResolvingSSID = true

        Task {
            let outcome = await ssidResolver.resolveCurrentSSID()
            isResolvingSSID = false

            switch outcome {
            case let .found(ssid):
                wifiSSIDText = ssid
            case .permissionDenied:
                ssidPermissionDenied = true
                ssidNotice = String(localized: "Enable Location access for ShareKeeper to read the current Wi-Fi SSID, or type it manually.")
            case .unavailable:
                ssidNotice = String(localized: "No active Wi-Fi SSID detected. You can type the network name manually.")
            }
        }
    }

    private func runConnectionTest() {
        let candidate = builtDraft
        testResult = nil
        saveError = nil
        isTesting = true

        Task {
            let result = await viewModel.testConnection(for: candidate, password: password)
            testResult = result
            isTesting = false
        }
    }

    private func saveShare() {
        guard isFormValid, !isSaving else { return }
        let candidate = builtDraft

        // Pass `nil` when the stored credential is unchanged so a failed Keychain
        // read can never turn an ordinary save into a credential deletion.
        let passwordToSave: String?
        if isNewShare || candidate.isGuestOrAnonymous || password != loadedPassword {
            passwordToSave = password
        } else {
            passwordToSave = nil
        }

        saveError = nil
        isSaving = true
        Task {
            let result = await viewModel.addOrUpdateShare(candidate, password: passwordToSave)
            isSaving = false

            switch result {
            case .success:
                loadedPassword = password
                passwordLoadError = nil
                onSaved(candidate.id)
            case .duplicate, .credentialFailure, .persistenceFailure:
                saveError = result.errorMessage
            }
        }
    }
}
