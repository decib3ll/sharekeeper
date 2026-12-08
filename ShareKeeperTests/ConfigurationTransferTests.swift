import Foundation
import os
import Testing
@testable import ShareKeeper

// MARK: - Test Doubles

nonisolated private final class TransferKeychainStore: KeychainStoring, @unchecked Sendable {
    enum FailureMode: Error, LocalizedError {
        case saveFailed
        case loadFailed
        case deleteFailed

        var errorDescription: String? {
            switch self {
            case .saveFailed: "Simulated Keychain save failure"
            case .loadFailed: "Simulated Keychain load failure"
            case .deleteFailed: "Simulated Keychain delete failure"
            }
        }
    }

    private struct State: Sendable {
        var passwords: [UUID: String] = [:]
        var loadCallCount = 0
        var saveCallCount = 0
        var deleteCallCount = 0
        var failOnSave = false
        var failOnLoad = false
        var failOnDelete = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func setFailOnSave(_ fail: Bool) {
        lock.withLock { $0.failOnSave = fail }
    }

    func setFailOnLoad(_ fail: Bool) {
        lock.withLock { $0.failOnLoad = fail }
    }

    func setFailOnDelete(_ fail: Bool) {
        lock.withLock { $0.failOnDelete = fail }
    }

    func storedPassword(for shareID: UUID) -> String? {
        lock.withLock { $0.passwords[shareID] }
    }

    func loadCallCount() -> Int {
        lock.withLock { $0.loadCallCount }
    }

    func saveCallCount() -> Int {
        lock.withLock { $0.saveCallCount }
    }

    nonisolated func savePassword(_ password: String, for shareID: UUID) throws {
        try lock.withLock { state in
            state.saveCallCount += 1
            if state.failOnSave {
                throw FailureMode.saveFailed
            }
            state.passwords[shareID] = password
        }
    }

    nonisolated func loadPassword(for shareID: UUID) throws -> String? {
        try lock.withLock { state in
            state.loadCallCount += 1
            if state.failOnLoad {
                throw FailureMode.loadFailed
            }
            return state.passwords[shareID]
        }
    }

    nonisolated func deletePassword(for shareID: UUID) throws {
        try lock.withLock { state in
            state.deleteCallCount += 1
            if state.failOnDelete {
                throw FailureMode.deleteFailed
            }
            state.passwords.removeValue(forKey: shareID)
        }
    }
}

nonisolated private final class TransferNotificationManager: NotificationManaging, @unchecked Sendable {
    private struct State: Sendable {
        var authStatus: NotificationAuthorizationStatus = .authorized
        var requestAuthCallCount = 0
        var updatedPreferences: [NotificationPreferences] = []
        var sentEvents: [(share: ShareConfig, event: ShareAlertEvent)] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func setAuthorizationStatus(_ status: NotificationAuthorizationStatus) {
        lock.withLock { $0.authStatus = status }
    }

    func requestAuthCallCount() -> Int {
        lock.withLock { $0.requestAuthCallCount }
    }

    func recordedPreferenceUpdates() -> [NotificationPreferences] {
        lock.withLock { $0.updatedPreferences }
    }

    nonisolated func requestAuthorization() async -> Bool {
        lock.withLock { $0.requestAuthCallCount += 1 }
        return true
    }

    nonisolated func authorizationStatus() async -> NotificationAuthorizationStatus {
        lock.withLock { $0.authStatus }
    }

    nonisolated func updatePreferences(_ preferences: NotificationPreferences) async {
        lock.withLock { $0.updatedPreferences.append(preferences) }
    }

    nonisolated func notify(share: ShareConfig, event: ShareAlertEvent) async {
        lock.withLock { $0.sentEvents.append((share, event)) }
    }
}

nonisolated private final class TransferShareMounting: ShareMounting, @unchecked Sendable {
    private struct State: Sendable {
        var volumes: [MountedVolumeInfo] = []
        var unmountCalls: [URL] = []
        var unmountSucceeds = true
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let delegate = NetFSMounter()

    func setVolumes(_ volumes: [MountedVolumeInfo]) {
        lock.withLock { $0.volumes = volumes }
    }

    func setUnmountSucceeds(_ succeeds: Bool) {
        lock.withLock { $0.unmountSucceeds = succeeds }
    }

    func recordedUnmountCalls() -> [URL] {
        lock.withLock { $0.unmountCalls }
    }

    nonisolated func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] {
        lock.withLock { $0.volumes }
    }

    nonisolated func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        delegate.matchingVolume(for: share, trackedMountPoint: trackedMountPoint, among: volumes)
    }

    nonisolated func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        delegate.matchingVolume(
            for: share,
            sharePath: sharePath,
            trackedMountPoint: trackedMountPoint,
            among: volumes
        )
    }

    nonisolated func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval) async -> Bool {
        true
    }

    nonisolated func mountShare(
        url: URL,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> MountAttemptOutcome {
        MountAttemptOutcome(status: EHOSTUNREACH, mountPoints: [])
    }

    nonisolated func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        lock.withLock { state in
            state.unmountCalls.append(url.standardizedFileURL)
            guard state.unmountSucceeds else {
                return false
            }
            state.volumes.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
            return true
        }
    }

    nonisolated func formatMountError(_ status: Int32, isGuest: Bool) -> String {
        delegate.formatMountError(status, isGuest: isGuest)
    }
}

nonisolated private func makeTransferTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareKeeperTransferTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

nonisolated private func makeTransferHarness(
    tempDir: URL,
    keychain: TransferKeychainStore = TransferKeychainStore(),
    mounter: TransferShareMounting = TransferShareMounting(),
    notifications: TransferNotificationManager = TransferNotificationManager()
) -> (
    engine: MountEngine,
    configStore: ConfigStore,
    keychain: TransferKeychainStore,
    mounter: TransferShareMounting,
    notifications: TransferNotificationManager
) {
    let configStore = ConfigStore(applicationSupportDirectory: tempDir)
    let engine = MountEngine(
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkMonitor: NetworkMonitor(),
        notificationManager: notifications
    )
    return (engine, configStore, keychain, mounter, notifications)
}

nonisolated private func makeTestShare(
    id: UUID = UUID(),
    displayName: String = "Media",
    protocolType: ShareProtocol = .smb,
    host: String = "nas.local",
    portOverride: UInt16? = nil,
    sharePaths: [String] = ["Media"],
    username: String = "alice",
    isGuestOrAnonymous: Bool = false,
    wifiSSIDFilter: String? = nil,
    isAutoReconnectPaused: Bool = false,
    retryPolicy: ShareRetryPolicy = .default
) -> ShareConfig {
    ShareConfig(
        id: id,
        displayName: displayName,
        protocolType: protocolType,
        host: host,
        portOverride: portOverride,
        sharePaths: sharePaths,
        username: username,
        isGuestOrAnonymous: isGuestOrAnonymous,
        wifiSSIDFilter: wifiSSIDFilter,
        isAutoReconnectPaused: isAutoReconnectPaused,
        retryPolicy: retryPolicy
    )
}

// MARK: - Document & Envelope Validation Tests

struct ConfigurationDocumentAndCryptoTests {
    @Test func documentEncodeDecodeRoundTripAndToleratesUnknownKeys() throws {
        let share = makeTestShare(
            displayName: "NAS Media",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Media", "Backups"],
            username: "owen",
            isAutoReconnectPaused: true,
            retryPolicy: ShareRetryPolicy(
                mode: .exponential,
                initialDelaySeconds: 15,
                maxDelaySeconds: 300,
                maxAttempts: 5
            )
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        prefs.notifications.isEnabled = true

        let document = ConfigurationDocument(
            exportedAt: Date(timeIntervalSince1970: 1_796_733_296),
            appVersion: "1.2.3",
            shares: [share],
            preferences: prefs,
            credentialEnvelope: nil
        )

        let data = try ConfigurationDocument.makeEncoder().encode(document)
        let rawObject = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(rawObject["format"] as? String == ConfigurationDocument.formatIdentifier)
        #expect(rawObject["version"] as? Int == 1)
        #expect(rawObject["credentialEnvelope"] is NSNull)

        let decoded = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: data)
        #expect(decoded.format == ConfigurationDocument.formatIdentifier)
        #expect(decoded.version == 1)
        #expect(decoded.appVersion == "1.2.3")
        #expect(decoded.shares == [share])
        #expect(decoded.preferences == prefs)
        #expect(decoded.credentialEnvelope == nil)

        // Inject unknown keys at top-level and inside a share for forward compatibility.
        var mutableRoot = rawObject
        mutableRoot["futureTopLevelFlag"] = true
        if var sharesArray = mutableRoot["shares"] as? [[String: Any]], !sharesArray.isEmpty {
            sharesArray[0]["futureShareOption"] = "enabled"
            mutableRoot["shares"] = sharesArray
        }
        let extendedData = try JSONSerialization.data(withJSONObject: mutableRoot)
        let decodedExtended = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: extendedData)
        #expect(decodedExtended.shares == [share])
    }

    @Test func rejectsUnsupportedVersionFormatMalformedAndOversizedDocuments() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)

        // Malformed JSON
        let malformedResult = await harness.engine.previewConfigurationImport(
            data: Data("{not valid json".utf8),
            passphrase: nil
        )
        if case .failure(.malformedDocument) = malformedResult {
        } else {
            Issue.record("Expected malformedDocument error")
        }

        // Unsupported format
        let wrongFormatJSON = """
        {"format": "com.example.other", "version": 1, "shares": []}
        """
        let formatResult = await harness.engine.previewConfigurationImport(
            data: Data(wrongFormatJSON.utf8),
            passphrase: nil
        )
        #expect(formatResult == .failure(.unsupportedFormat("com.example.other")))

        // Unsupported version (> 1)
        let futureVersionJSON = """
        {"format": "\(ConfigurationDocument.formatIdentifier)", "version": 2, "shares": []}
        """
        let versionResult = await harness.engine.previewConfigurationImport(
            data: Data(futureVersionJSON.utf8),
            passphrase: nil
        )
        #expect(versionResult == .failure(.unsupportedVersion(2)))

        // > 5 MB file limit on read
        let oversizedFileURL = tempDir.appendingPathComponent("huge.json")
        let oversizedData = Data(repeating: 0x20, count: ConfigurationDocument.maxFileSizeBytes + 1)
        try oversizedData.write(to: oversizedFileURL)
        let readResult = await harness.engine.readConfigurationFile(at: oversizedFileURL)
        #expect(readResult == .failure(.fileTooLarge(maxMegabytes: 5)))

        // > 1,000 shares limit
        let manyShares = (0..<1_001).map { index in
            ["id": UUID().uuidString, "protocolType": "smb", "host": "nas-\(index).local", "sharePaths": ["Data"]]
        }
        let tooManyPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": manyShares
        ]
        let tooManyData = try JSONSerialization.data(withJSONObject: tooManyPayload)
        let tooManyResult = await harness.engine.previewConfigurationImport(data: tooManyData, passphrase: nil)
        #expect(tooManyResult == .failure(.tooManyShares(count: 1_001, limit: 1_000)))
    }

    @Test func rejectsInvalidEnvelopeParametersBeforeRunningKDF() throws {
        let shareID = UUID()
        let share = makeTestShare(id: shareID, host: "envelope.local", sharePaths: ["Envelope"])
        let envelope = try ConfigurationCrypto.encryptCredentials(
            [shareID: "top-secret-password"],
            passphrase: "correct horse battery",
            shares: [share]
        )

        var badIterations = envelope
        badIterations.kdf.iterations = 50_000_000
        #expect(throws: ConfigurationTransferError.self) {
            try badIterations.validatedComponents()
        }

        var tooFewIterations = envelope
        tooFewIterations.kdf.iterations = 100
        #expect(throws: ConfigurationTransferError.self) {
            try tooFewIterations.validatedComponents()
        }

        var badAlgorithm = envelope
        badAlgorithm.algorithm = "AES-128-CBC"
        #expect(throws: ConfigurationTransferError.self) {
            try badAlgorithm.validatedComponents()
        }

        var badNonce = envelope
        badNonce.nonce = Data([1, 2, 3]).base64EncodedString()
        #expect(throws: ConfigurationTransferError.self) {
            try badNonce.validatedComponents()
        }

        var badBase64 = envelope
        badBase64.kdf.salt = "not-valid-base64!!!"
        #expect(throws: ConfigurationTransferError.self) {
            try badBase64.validatedComponents()
        }
    }

    @Test func encryptDecryptTamperAndAADMismatchBehavior() throws {
        let idA = UUID()
        let idB = UUID()
        let secretA = "SuperSecret-Alpha-99"
        let secretB = "SuperSecret-Beta-42"
        let passphrase = "correct-horse-battery-staple"
        let shareA = makeTestShare(id: idA, host: "alpha.local", sharePaths: ["Alpha"], username: "alice")
        let shareB = makeTestShare(id: idB, host: "beta.local", sharePaths: ["Beta"], username: "bob")

        let envelope = try ConfigurationCrypto.encryptCredentials(
            [idA: secretA, idB: secretB],
            passphrase: passphrase,
            format: ConfigurationDocument.formatIdentifier,
            version: 1,
            shares: [shareA, shareB]
        )

        // Plaintext passwords must not appear anywhere in encoded envelope.
        let envelopeJSON = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        #expect(!envelopeJSON.contains(secretA))
        #expect(!envelopeJSON.contains(secretB))
        #expect(!envelopeJSON.contains(passphrase))

        // Correct passphrase & AAD (even with shares passed in opposite order) decrypts cleanly.
        let decrypted = try ConfigurationCrypto.decryptCredentials(
            from: envelope,
            passphrase: passphrase,
            format: ConfigurationDocument.formatIdentifier,
            version: 1,
            shares: [shareB, shareA]
        )
        #expect(decrypted[idA] == secretA)
        #expect(decrypted[idB] == secretB)

        // Wrong passphrase fails with generic decryptionFailed.
        do {
            _ = try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: "wrong-passphrase-entirely",
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
            Issue.record("Expected wrong passphrase to fail")
        } catch let error as ConfigurationTransferError {
            #expect(error == .decryptionFailed)
            #expect(error.localizedDescription == "The passphrase is incorrect or the encrypted credentials are damaged.")
        }

        // Tampered ciphertext produces the exact same generic error.
        var tamperedCiphertext = envelope
        var cipherBytes = try #require(Data(base64Encoded: envelope.ciphertext))
        cipherBytes[0] ^= 0xFF
        tamperedCiphertext.ciphertext = cipherBytes.base64EncodedString()
        do {
            _ = try ConfigurationCrypto.decryptCredentials(
                from: tamperedCiphertext,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
            Issue.record("Expected tampered ciphertext to fail")
        } catch let error as ConfigurationTransferError {
            #expect(error == .decryptionFailed)
            #expect(error.localizedDescription == "The passphrase is incorrect or the encrypted credentials are damaged.")
        }

        // Tampered authentication tag fails.
        var tamperedTag = envelope
        var tagBytes = try #require(Data(base64Encoded: envelope.tag))
        tagBytes[0] ^= 0x01
        tamperedTag.tag = tagBytes.base64EncodedString()
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: tamperedTag,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
        }

        // AAD mismatch (moved envelope to different share UUIDs) fails.
        let differentID = UUID()
        let differentShare = makeTestShare(id: differentID, host: "alpha.local", sharePaths: ["Alpha"], username: "alice")
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, differentShare]
            )
        }

        // AAD mismatch (same UUID but changed destination) fails.
        var movedShare = shareA
        movedShare.host = "attacker.local"
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [movedShare, shareB]
            )
        }
    }
}

// MARK: - Export Behavior Tests

struct ConfigurationExportTests {
    @Test func defaultExportExcludesCredentialsAndNeverReadsKeychain() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Work", sharePaths: ["Work"])
        let guestShare = makeTestShare(displayName: "Public", sharePaths: ["Public"], username: "", isGuestOrAnonymous: true)
        let secret = "UltraSecretPassword123!"

        _ = await harness.engine.addOrUpdateShare(share, password: secret)
        _ = await harness.engine.addOrUpdateShare(guestShare, password: nil)

        let loadsBeforeExport = harness.keychain.loadCallCount()
        let exportURL = tempDir.appendingPathComponent("export-default.json")
        let exportResult = await harness.engine.exportConfiguration(
            to: exportURL,
            includePreferences: true,
            includeCredentials: false,
            passphrase: nil
        )

        let output = try exportResult.get()
        #expect(output.shareCount == 2)
        #expect(output.includedCredentialCount == 0)
        #expect(harness.keychain.loadCallCount() == loadsBeforeExport)

        let rawText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawText.contains(secret))

        let decoded = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: output.data)
        #expect(decoded.credentialEnvelope == nil)
        #expect(decoded.shares.count == 2)

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPermissions == 0o600)

        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.logs.contains { $0.message == "Exported configuration (credentials excluded)" })
    }

    @Test func encryptedExportSkipsMissingPasswordsAndExcludesPlaintextSecrets() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let withPassword = makeTestShare(displayName: "WithCred", sharePaths: ["One"])
        let withoutPassword = makeTestShare(displayName: "NoCred", host: "other.local", sharePaths: ["Two"])
        let guestShare = makeTestShare(displayName: "Guest", host: "guest.local", sharePaths: ["Pub"], username: "", isGuestOrAnonymous: true)

        let secret = "S3cr3t-Export-Value!"
        let passphrase = "long-passphrase-for-export"

        _ = await harness.engine.addOrUpdateShare(withPassword, password: secret)
        _ = await harness.engine.addOrUpdateShare(withoutPassword, password: nil)
        _ = await harness.engine.addOrUpdateShare(guestShare, password: nil)

        // Short passphrase must be rejected.
        let shortResult = await harness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: true,
            passphrase: "short"
        )
        #expect(shortResult == .failure(.passphraseTooShort(minimumLength: 12)))

        let exportURL = tempDir.appendingPathComponent("export-encrypted.json")
        let exportResult = await harness.engine.exportConfiguration(
            to: exportURL,
            includePreferences: false,
            includeCredentials: true,
            passphrase: passphrase
        )
        let output = try exportResult.get()
        #expect(output.shareCount == 3)
        #expect(output.includedPreferences == false)
        #expect(output.includedCredentialCount == 1)
        #expect(output.skippedCredentialCount == 1)

        let rawText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawText.contains(secret))
        #expect(!rawText.contains(passphrase))

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPermissions == 0o600)

        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.logs.contains { $0.message == "Exported configuration with encrypted credentials" })
        #expect(snapshot.logs.allSatisfy { !$0.message.contains(secret) && !$0.message.contains(passphrase) })
    }

    @Test func exportAndImportStripEmbeddedURLCredentialsFromHost() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let leakedSecret = "Super-Secret-Host-Password"
        let exportedShare = makeTestShare(
            displayName: "Sanitized Export",
            host: "smb://alice:\(leakedSecret)@nas.local:1445/Media",
            username: "alice",
            isAutoReconnectPaused: true
        )
        try await harness.configStore.saveShares([exportedShare])
        await harness.engine.loadInitialStateIfNeeded()

        let exportOutput = try await harness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: false,
            passphrase: nil
        ).get()
        let exportText = String(decoding: exportOutput.data, as: UTF8.self)
        #expect(!exportText.contains(leakedSecret))
        #expect(!exportText.contains("alice:"))
        let exportedDocument = try ConfigurationDocument.makeDecoder().decode(
            ConfigurationDocument.self,
            from: exportOutput.data
        )
        #expect(exportedDocument.shares[0].host == "nas.local")
        #expect(exportedDocument.shares[0].portOverride == 1445)

        let importedShare = makeTestShare(
            displayName: "Sanitized Import",
            host: "smb://bob:\(leakedSecret)@import.local:8443/Vault",
            sharePaths: ["Vault"],
            username: "bob",
            isGuestOrAnonymous: true,
            isAutoReconnectPaused: true
        )
        let importDocument = ConfigurationDocument(shares: [importedShare], preferences: nil)
        let importData = try ConfigurationDocument.makeEncoder().encode(importDocument)

        let preview = try await harness.engine.previewConfigurationImport(
            data: importData,
            passphrase: nil
        ).get()
        #expect(preview.items[0].parsedShare?.host == "import.local")
        #expect(preview.items[0].parsedShare?.portOverride == 8443)
        #expect(!preview.items[0].rawDestinationSummary.contains(leakedSecret))
        #expect(preview.canImport)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        let snapshot = await harness.engine.currentSnapshot()
        let importedResult = try #require(snapshot.shares.first { $0.displayName == "Sanitized Import" })
        #expect(importedResult.host == "import.local")
        #expect(importedResult.portOverride == 8443)
        #expect(snapshot.logs.allSatisfy { !$0.message.contains(leakedSecret) })
    }
}

// MARK: - Import Preview, Merge/Replace, Credential Resolution & Rollback Tests

struct ConfigurationImportTests {
    @Test func previewFlagsDuplicatesInvalidSharesAndWarnings() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let payload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": UUID().uuidString,
                    "displayName": "DupA",
                    "protocolType": "smb",
                    "host": "nas.local",
                    "sharePaths": ["Media"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "DupB",
                    "protocolType": "smb",
                    "host": "NAS.LOCAL",
                    "sharePaths": ["/Media/"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "BadProto",
                    "protocolType": "sftp",
                    "host": "sftp.local",
                    "sharePaths": ["files"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "BadPort",
                    "protocolType": "smb",
                    "host": "nas2.local",
                    "portOverride": 99999,
                    "sharePaths": ["files"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "MissingHost",
                    "protocolType": "smb",
                    "host": "   ",
                    "sharePaths": ["Share"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "MissingNFSPath",
                    "protocolType": "nfs",
                    "host": "nfs.local",
                    "sharePaths": []
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "",
                    "protocolType": "smb",
                    "host": "clamped.local",
                    "sharePaths": ["Vol", "/vol/"],
                    "isGuestOrAnonymous": true,
                    "wifiSSIDFilter": "OfficeWiFi",
                    "retryPolicy": [
                        "initialDelaySeconds": 99999,
                        "maxDelaySeconds": 0,
                        "maxAttempts": 500
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: payload)
        let preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()

        #expect(preview.items.count == 7)
        #expect(preview.items[0].disposition == .invalid)
        #expect(preview.items[1].disposition == .invalid)
        #expect(preview.items[2].disposition == .invalid)
        #expect(preview.items[3].disposition == .invalid)
        #expect(preview.items[4].disposition == .invalid)
        #expect(preview.items[5].disposition == .invalid)

        let clampedItem = preview.items[6]
        #expect(clampedItem.isValidEntry)
        #expect(clampedItem.disposition == .new)
        #expect(clampedItem.warnings.contains { $0.contains("clamped") })
        #expect(clampedItem.warnings.contains { $0.contains("deduplicated") })
        #expect(clampedItem.warnings.contains { $0.contains("Display name is empty") })
        #expect(clampedItem.warnings.contains { $0.contains("Wi-Fi filter") })

        #expect(preview.canImport == false)
        #expect(preview.items[0].hasIntraFileDuplicateDestination)
        #expect(preview.items[1].hasIntraFileDuplicateDestination)
        #expect(preview.items[2].hasIntraFileDuplicateDestination == false)
        let dupChecklist = preview.checklist.first { $0.id == .duplicatesResolved }
        #expect(dupChecklist?.status == .failed)
    }

    @Test func hugeNumericFieldsAreRejectedWithoutCrashing() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let oversizedVersionPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": Int64.max,
            "shares": []
        ]
        let versionResult = await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: oversizedVersionPayload),
            passphrase: nil
        )
        switch versionResult {
        case let .failure(error):
            if case .unsupportedVersion = error {
            } else {
                Issue.record("Expected unsupportedVersion, got \(error)")
            }
        case .success:
            Issue.record("Expected oversized version to be rejected")
        }

        let oversizedPortPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": UUID().uuidString,
                    "displayName": "Oversized Port",
                    "protocolType": "smb",
                    "host": "huge.local",
                    "portOverride": Int64.max,
                    "sharePaths": ["Huge"],
                    "isGuestOrAnonymous": true
                ]
            ]
        ]
        let portPreview = try await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: oversizedPortPayload),
            passphrase: nil
        ).get()
        #expect(portPreview.items.count == 1)
        #expect(portPreview.items[0].isValidEntry == false)
        #expect(portPreview.canImport == false)
    }

    @Test func duplicateShareIdentifiersBlockImportEntirely() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let duplicateID = UUID().uuidString
        let payload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": duplicateID,
                    "displayName": "First",
                    "protocolType": "smb",
                    "host": "first.local",
                    "sharePaths": ["First"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": duplicateID,
                    "displayName": "Second",
                    "protocolType": "smb",
                    "host": "second.local",
                    "sharePaths": ["Second"],
                    "isGuestOrAnonymous": true
                ]
            ]
        ]

        let preview = try await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: payload),
            passphrase: nil
        ).get()

        #expect(preview.items.count == 2)
        #expect(preview.items.allSatisfy { !$0.isValidEntry })
        #expect(preview.items.allSatisfy { $0.hasIntraFileDuplicateIdentifier })
        #expect(preview.hasIntraFileDuplicates)
        #expect(preview.canImport == false)
        #expect(preview.checklist.first { $0.id == .duplicatesResolved }?.status == .failed)
    }

    @Test func mergeSkipsConflictsByDefaultAndPreservesExistingUUIDAndKeychainOnReplace() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let existingID = UUID()
        let existingShare = makeTestShare(
            id: existingID,
            displayName: "Original",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen",
            isAutoReconnectPaused: false
        )
        _ = await harness.engine.addOrUpdateShare(existingShare, password: "local-keychain-password")

        // Export from another Mac with a different UUID for the same destination, excluding credentials.
        let importedID = UUID()
        let importedConflicting = makeTestShare(
            id: importedID,
            displayName: "Updated From Backup",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen",
            isAutoReconnectPaused: true
        )
        let document = ConfigurationDocument(shares: [importedConflicting], preferences: nil, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(document)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        #expect(preview.items.count == 1)
        #expect(preview.items[0].matchedExistingShareID == existingID)
        #expect(preview.items[0].disposition == .skip)
        #expect(preview.items[0].credentialStatus == .existingKeychainItem)

        // Default merge leaves existing share untouched.
        preview.setIncluded(false, forItemID: preview.items[0].id)
        #expect(preview.canImport == false)

        // Select Replace existing.
        preview.setIncluded(true, forItemID: preview.items[0].id)
        #expect(preview.items[0].disposition == .replaceExisting)
        #expect(preview.canImport == true)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.replacedCount == 1)
        #expect(result.addedCount == 0)

        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.shares.count == 1)
        #expect(snapshot.shares[0].id == existingID)
        #expect(snapshot.shares[0].displayName == "Updated From Backup")
        #expect(snapshot.shares[0].isAutoReconnectPaused == true)
        #expect(harness.keychain.storedPassword(for: existingID) == "local-keychain-password")
        #expect(harness.keychain.storedPassword(for: importedID) == nil)
    }

    @Test func newShareUUIDCollisionIsRemappedAndCredentialsFollowNewID() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Source engine exports a share with ID `collidingID`.
        let sourceDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceHarness = makeTransferHarness(tempDir: sourceDir)

        let collidingID = UUID()
        let exportedShare = makeTestShare(
            id: collidingID,
            displayName: "Imported Studio",
            host: "studio.local",
            sharePaths: ["Studio"],
            username: "editor"
        )
        _ = await sourceHarness.engine.addOrUpdateShare(exportedShare, password: "imported-studio-password")
        let exportOutput = try await sourceHarness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: true,
            passphrase: "my-strong-passphrase-123"
        ).get()

        // Target engine already has a DIFFERENT share using the exact same UUID `collidingID`.
        let targetHarness = makeTransferHarness(tempDir: tempDir)
        let existingSameIDShare = makeTestShare(
            id: collidingID,
            displayName: "Existing Home",
            host: "home.local",
            sharePaths: ["Home"],
            username: "owen"
        )
        _ = await targetHarness.engine.addOrUpdateShare(existingSameIDShare, password: "existing-home-password")

        let preview = try await targetHarness.engine.previewConfigurationImport(
            data: exportOutput.data,
            passphrase: "my-strong-passphrase-123"
        ).get()

        #expect(preview.items.count == 1)
        #expect(preview.items[0].hasUUIDCollisionWithDifferentShare == true)
        #expect(preview.items[0].credentialStatus == .exportedCredential)
        #expect(preview.items[0].disposition == .new)
        #expect(preview.canImport)

        let result = await targetHarness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.addedCount == 1)

        let snapshot = await targetHarness.engine.currentSnapshot()
        #expect(snapshot.shares.count == 2)
        let importedResultShare = try #require(snapshot.shares.first { $0.host == "studio.local" })
        #expect(importedResultShare.id != collidingID)
        #expect(targetHarness.keychain.storedPassword(for: collidingID) == "existing-home-password")
        #expect(targetHarness.keychain.storedPassword(for: importedResultShare.id) == "imported-studio-password")
    }

    @Test func missingCredentialsBlockImportUnlessEnteredOrExplicitlySkippedAndGuestRequiresNone() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let protectedShare = makeTestShare(displayName: "Private", host: "priv.local", sharePaths: ["Docs"])
        let guestShare = makeTestShare(displayName: "Guest", host: "pub.local", sharePaths: ["Pub"], username: "", isGuestOrAnonymous: true)

        let doc = ConfigurationDocument(shares: [protectedShare, guestShare], preferences: nil, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        #expect(preview.items[0].disposition == .needsCredentials)
        #expect(preview.items[0].credentialStatus == .missing)
        #expect(preview.items[1].disposition == .new)
        #expect(preview.items[1].credentialStatus == .notRequiredGuest)
        #expect(preview.canImport == false)

        // Direct apply without resolving credentials must be rejected by engine.
        let blockedApply = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(blockedApply.succeeded == false)
        #expect(await harness.engine.currentSnapshot().shares.isEmpty)

        // Allow without credentials for row 0 -> passes with warning.
        preview.setAllowWithoutCredentials(true, forItemID: preview.items[0].id)
        #expect(preview.canImport == true)
        let allowedApply = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(allowedApply.succeeded)
        #expect(allowedApply.addedCount == 2)
        #expect(!allowedApply.warnings.isEmpty)
        #expect(harness.keychain.storedPassword(for: protectedShare.id) == nil)
        #expect(harness.keychain.storedPassword(for: guestShare.id) == nil)

        // Also test manual password entry on a fresh share.
        let manualShare = makeTestShare(displayName: "Manual", host: "manual.local", sharePaths: ["Vault"])
        let doc2 = ConfigurationDocument(shares: [manualShare], preferences: nil, credentialEnvelope: nil)
        var preview2 = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc2),
            passphrase: nil
        ).get()
        preview2.setHasManualPassword(true, forItemID: preview2.items[0].id)
        #expect(preview2.items[0].credentialStatus == .enteredManually)
        #expect(preview2.canImport)

        let manualResult = await harness.engine.applyConfigurationImport(
            preview2.makePlan(manualCredentials: [preview2.items[0].id: "entered-in-sheet"])
        )
        #expect(manualResult.succeeded)
        #expect(harness.keychain.storedPassword(for: manualShare.id) == "entered-in-sheet")
    }

    @Test func passphraseSkippedAllowsImportWithoutEncryptedCredentials() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let shareID = UUID()
        let share = makeTestShare(id: shareID, displayName: "Encrypted", host: "enc.local", sharePaths: ["Vault"])
        let envelope = try ConfigurationCrypto.encryptCredentials(
            [shareID: "hidden-pass"],
            passphrase: "valid-passphrase-123",
            shares: [share]
        )
        let doc = ConfigurationDocument(shares: [share], preferences: nil, credentialEnvelope: envelope)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        let harness = makeTransferHarness(tempDir: tempDir)
        let requiredResult = await harness.engine.previewConfigurationImport(data: data, passphrase: nil)
        #expect(requiredResult == .failure(.passphraseRequired))

        var skippedPreview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil,
            allowMissingDecryptedCredentials: true
        ).get()
        #expect(skippedPreview.skippedEncryptedCredentials == true)
        #expect(skippedPreview.items[0].disposition == .needsCredentials)
        skippedPreview.setAllowWithoutCredentials(true, forItemID: skippedPreview.items[0].id)
        #expect(skippedPreview.canImport == true)
    }

    @Test func keychainAndSharesRollBackWhenPersistenceFails() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let existingID = UUID()
        let existingShare = makeTestShare(id: existingID, displayName: "Existing", host: "old.local", sharePaths: ["Old"])
        _ = await harness.engine.addOrUpdateShare(existingShare, password: "old-password")

        let appDir = tempDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        // Make Application Support/ShareKeeper read-only so atomic write of shares.json fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: appDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appDir.path) }

        let newID = UUID()
        let newShare = makeTestShare(id: newID, displayName: "New", host: "new.local", sharePaths: ["New"])
        let doc = ConfigurationDocument(shares: [newShare], preferences: nil, credentialEnvelope: nil)
        var preview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc),
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)

        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "new-password"])
        )

        #expect(result.succeeded == false)
        if case .persistenceFailed = result.error {
        } else {
            Issue.record("Expected persistenceFailed error")
        }

        // Keychain & in-memory state must be rolled back completely.
        #expect(harness.keychain.storedPassword(for: existingID) == "old-password")
        #expect(harness.keychain.storedPassword(for: newID) == nil)
        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.shares == [existingShare])
    }

    @Test func replaceAllDeletesCredentialsOnlyForRemovedSharesAndUnmountsBestEffort() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let keptID = UUID()
        let removedID = UUID()
        let keptShare = makeTestShare(id: keptID, displayName: "Kept", host: "kept.local", sharePaths: ["Kept"])
        let removedShare = makeTestShare(id: removedID, displayName: "Removed", host: "removed.local", sharePaths: ["Removed"])

        _ = await harness.engine.addOrUpdateShare(keptShare, password: "kept-password")
        _ = await harness.engine.addOrUpdateShare(removedShare, password: "removed-password")

        // Mark removedShare as mounted so replace-all attempts to unmount it.
        let removedMountURL = URL(fileURLWithPath: "/Volumes/Removed")
        harness.mounter.setVolumes([
            MountedVolumeInfo(
                url: removedMountURL,
                remountURL: URL(string: "smb://removed.local/Removed"),
                mountFromLocation: "//removed.local/Removed",
                volumeTypeName: "smbfs",
                volumeName: "Removed",
                isLocal: false
            )
        ])
        await harness.engine.reconcileAndMount(forceRetry: false)

        // Simulate unmount failure — import should still succeed with a warning.
        harness.mounter.setUnmountSucceeds(false)

        let incomingReplacement = makeTestShare(
            id: UUID(),
            displayName: "Kept Updated",
            host: "kept.local",
            sharePaths: ["Kept"],
            username: "alice"
        )
        let incomingAdded = makeTestShare(
            id: UUID(),
            displayName: "Brand New",
            host: "fresh.local",
            sharePaths: ["Fresh"],
            username: "bob",
            isGuestOrAnonymous: true
        )
        let doc = ConfigurationDocument(shares: [incomingReplacement, incomingAdded], preferences: nil, credentialEnvelope: nil)
        var preview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc),
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        #expect(preview.canImport == true)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.replacedCount == 1)
        #expect(result.addedCount == 1)
        #expect(result.removedCount == 1)
        #expect(result.warnings.contains { $0.contains("Could not unmount") })

        #expect(harness.keychain.storedPassword(for: keptID) == "kept-password")
        #expect(harness.keychain.storedPassword(for: removedID) == nil)
        #expect(harness.mounter.recordedUnmountCalls().contains(removedMountURL.standardizedFileURL))

        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.shares.count == 2)
        #expect(snapshot.shares.contains { $0.id == keptID && $0.displayName == "Kept Updated" })
        #expect(snapshot.shares.contains { $0.host == "fresh.local" })
        #expect(!snapshot.shares.contains { $0.id == removedID })
    }

    @Test func preferencesImportDefaultsOffDoesNotPromptAuthorizationAndWarnsWhenDenied() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let notifications = TransferNotificationManager()
        notifications.setAuthorizationStatus(.denied)
        let harness = makeTransferHarness(tempDir: tempDir, notifications: notifications)

        var importedPrefs = AppPreferences()
        importedPrefs.watchdogInterval = .sixtySeconds
        importedPrefs.notifications.isEnabled = true

        let guest = makeTestShare(displayName: "Public", host: "pub.local", sharePaths: ["Pub"], username: "", isGuestOrAnonymous: true)
        let doc = ConfigurationDocument(shares: [guest], preferences: importedPrefs, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        // Apply preferences defaults to off.
        #expect(preview.applyPreferences == false)
        preview.applyPreferences = true

        let warningChecklist = preview.checklist.first { $0.id == .preferencesReviewed }
        #expect(warningChecklist?.status == .warning)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.appliedPreferences == true)
        #expect(notifications.requestAuthCallCount() == 0)
        #expect(notifications.recordedPreferenceUpdates().last == importedPrefs.notifications)
        #expect(result.warnings.contains { $0.contains("System Settings") })
        #expect(await harness.engine.currentSnapshot().preferences == importedPrefs)
    }

    @MainActor
    @Test func appViewModelWrappersExposeExportPreviewApplyWithoutLeakingSecrets() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let viewModel = AppViewModel(engine: harness.engine)

        let share = makeTestShare(displayName: "Studio", host: "studio.local", sharePaths: ["Media"])
        let secret = "VmWrapperSecret-789!"
        let passphrase = "vm-wrapper-passphrase-123"
        _ = await viewModel.addOrUpdateShare(share, password: secret)

        let exportURL = tempDir.appendingPathComponent("vm-export.json")
        let exportOutput = try await viewModel.exportConfiguration(
            to: exportURL,
            includePreferences: true,
            includeCredentials: true,
            passphrase: passphrase
        ).get()
        #expect(exportOutput.includedCredentialCount == 1)

        // Import into a fresh ViewModel backed by a new engine.
        let targetDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: targetDir) }
        let targetHarness = makeTransferHarness(tempDir: targetDir)
        let targetViewModel = AppViewModel(engine: targetHarness.engine)

        let loadedData = try await targetViewModel.readConfigurationFile(at: exportURL).get()
        let preview = try await targetViewModel.previewConfigurationImport(
            data: loadedData,
            passphrase: passphrase
        ).get()

        #expect(!String(describing: preview).contains(secret))
        #expect(!String(describing: preview).contains(passphrase))

        let plan = preview.makePlan()
        #expect(!String(describing: plan).contains(secret))

        let importResult = await targetViewModel.applyConfigurationImport(plan)
        #expect(importResult.succeeded)
        #expect(targetHarness.keychain.storedPassword(for: share.id) == secret)

        let snapshot = await targetHarness.engine.currentSnapshot()
        for entry in snapshot.logs {
            #expect(!entry.message.contains(secret))
            #expect(!entry.message.contains(passphrase))
        }
    }

    @Test func cancelledPreviewCannotBeApplied() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let guest = makeTestShare(
            displayName: "Preview Guest",
            host: "preview.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        let doc = ConfigurationDocument(shares: [guest], preferences: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        let preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        let plan = preview.makePlan()
        await harness.engine.cancelConfigurationImportPreview(id: preview.previewID)

        let result = await harness.engine.applyConfigurationImport(plan)
        #expect(result.succeeded == false)
        #expect(result.error == .previewExpired)
        #expect(await harness.engine.currentSnapshot().shares.isEmpty)
    }

    @Test func replaceAllRequiresAnIncludedShareEvenWhenApplyingPreferences() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let existing = makeTestShare(displayName: "Existing", host: "existing.local", sharePaths: ["Existing"])
        _ = await harness.engine.addOrUpdateShare(existing, password: "existing-password")

        let guest = makeTestShare(
            displayName: "Incoming",
            host: "incoming.local",
            sharePaths: ["Incoming"],
            username: "",
            isGuestOrAnonymous: true
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        let doc = ConfigurationDocument(shares: [guest], preferences: prefs)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        preview.setIncluded(false, forItemID: preview.items[0].id)
        preview.applyPreferences = true

        #expect(preview.hasActionableSelection == false)
        #expect(preview.canImport == false)
        #expect(preview.removedExistingSharesInReplaceAll.count == 1)
    }

    @Test func keychainReadFailureSurfacesDuringPreview() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = TransferKeychainStore()
        keychain.setFailOnLoad(true)
        let harness = makeTransferHarness(tempDir: tempDir, keychain: keychain)
        let guest = makeTestShare(
            displayName: "Keychain Failure",
            host: "keychain.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        let data = try ConfigurationDocument.makeEncoder().encode(
            ConfigurationDocument(shares: [guest], preferences: nil)
        )

        let result = await harness.engine.previewConfigurationImport(data: data, passphrase: nil)
        switch result {
        case let .failure(error):
            if case .credentialReadFailed = error {
            } else {
                Issue.record("Expected credentialReadFailed, got \(error)")
            }
        case .success:
            Issue.record("Expected Keychain read failure to surface")
        }
    }

    @Test func keychainSaveFailureAbortsImportBeforePersistence() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = TransferKeychainStore()
        keychain.setFailOnSave(true)
        let harness = makeTransferHarness(tempDir: tempDir, keychain: keychain)
        let share = makeTestShare(displayName: "Save Failure", host: "save.local", sharePaths: ["Vault"])
        let data = try ConfigurationDocument.makeEncoder().encode(
            ConfigurationDocument(shares: [share], preferences: nil)
        )

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)
        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "cannot-save"])
        )

        #expect(result.succeeded == false)
        if case .credentialWriteFailed = result.error {
        } else {
            Issue.record("Expected credentialWriteFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.engine.currentSnapshot().shares.isEmpty)
        #expect(try await harness.configStore.loadShares().isEmpty)
        #expect(keychain.storedPassword(for: share.id) == nil)
    }

    @Test func keychainDeleteFailureRollsBackReplaceAll() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = TransferKeychainStore()
        let harness = makeTransferHarness(tempDir: tempDir, keychain: keychain)
        let existing = makeTestShare(displayName: "Keep On Failure", host: "keep.local", sharePaths: ["Keep"])
        _ = await harness.engine.addOrUpdateShare(existing, password: "keep-password")
        keychain.setFailOnDelete(true)

        let guest = makeTestShare(
            displayName: "Replacement",
            host: "replacement.local",
            sharePaths: ["New"],
            username: "",
            isGuestOrAnonymous: true
        )
        let data = try ConfigurationDocument.makeEncoder().encode(
            ConfigurationDocument(shares: [guest], preferences: nil)
        )
        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.setMode(.replaceAll)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded == false)
        if case .credentialWriteFailed = result.error {
        } else {
            Issue.record("Expected credentialWriteFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.engine.currentSnapshot().shares == [existing])
        #expect(try await harness.configStore.loadShares() == [existing])
        #expect(keychain.storedPassword(for: existing.id) == "keep-password")
    }

    @Test func preferencesSaveFailureRestoresSharesAndKeychain() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let appDir = tempDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let preferencesPath = appDir.appendingPathComponent("preferences.json", isDirectory: false)
        try FileManager.default.createDirectory(at: preferencesPath, withIntermediateDirectories: true)

        let harness = makeTransferHarness(tempDir: tempDir)
        let guest = makeTestShare(
            displayName: "Prefs Failure",
            host: "prefs.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        let data = try ConfigurationDocument.makeEncoder().encode(
            ConfigurationDocument(shares: [guest], preferences: prefs)
        )
        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.applyPreferences = true

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded == false)
        if case .persistenceFailed = result.error {
        } else {
            Issue.record("Expected persistenceFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.engine.currentSnapshot().shares.isEmpty)
        #expect(try await harness.configStore.loadShares().isEmpty)
    }

    @Test func replaceAllRemapsNewShareReusingRemovedShareUUIDWithoutLosingCredentials() async throws {
        let tempDir = try makeTransferTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let harness = makeTransferHarness(tempDir: tempDir)
        let removedID = UUID()
        let removedShare = makeTestShare(
            id: removedID,
            displayName: "Removed",
            host: "removed.local",
            sharePaths: ["Removed"]
        )
        _ = await harness.engine.addOrUpdateShare(removedShare, password: "removed-password")

        // Incoming share reuses the UUID of an existing share that replace-all
        // will remove, but targets a different destination.
        let incoming = makeTestShare(
            id: removedID,
            displayName: "Incoming",
            host: "incoming.local",
            sharePaths: ["Incoming"],
            username: "bob"
        )
        let doc = ConfigurationDocument(shares: [incoming], preferences: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        #expect(preview.items[0].hasUUIDCollisionWithDifferentShare)
        preview.setMode(.replaceAll)
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)
        #expect(preview.canImport)

        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "incoming-password"])
        )
        #expect(result.succeeded)
        #expect(result.addedCount == 1)
        #expect(result.removedCount == 1)

        let snapshot = await harness.engine.currentSnapshot()
        #expect(snapshot.shares.count == 1)
        let importedShare = try #require(snapshot.shares.first)
        #expect(importedShare.displayName == "Incoming")
        #expect(importedShare.id != removedID)
        #expect(harness.keychain.storedPassword(for: importedShare.id) == "incoming-password")
        #expect(harness.keychain.storedPassword(for: removedID) == nil)
    }
}
