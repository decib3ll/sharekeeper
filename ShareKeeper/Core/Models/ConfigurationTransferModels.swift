import Foundation

/// Versioned, inspectable configuration export/import document.
nonisolated struct ConfigurationDocument: Codable, Equatable, Sendable {
    static let formatIdentifier = "org.codeberg.bell.sharekeeper.configuration"
    static let currentVersion = 1
    static let maxFileSizeBytes = 5 * 1024 * 1024
    static let maxShareCount = 1_000

    var format: String
    var version: Int
    var exportedAt: Date
    var appVersion: String
    var shares: [ShareConfig]
    var preferences: AppPreferences?
    var credentialEnvelope: ConfigurationCredentialEnvelope?

    init(
        format: String = ConfigurationDocument.formatIdentifier,
        version: Int = ConfigurationDocument.currentVersion,
        exportedAt: Date = Date(),
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0",
        shares: [ShareConfig],
        preferences: AppPreferences? = nil,
        credentialEnvelope: ConfigurationCredentialEnvelope? = nil
    ) {
        self.format = format
        self.version = version
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.shares = shares
        self.preferences = preferences
        self.credentialEnvelope = credentialEnvelope
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case version
        case exportedAt
        case appVersion
        case shares
        case preferences
        case credentialEnvelope
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let format = try container.decode(String.self, forKey: .format)
        guard format == Self.formatIdentifier else {
            throw ConfigurationTransferError.unsupportedFormat(format)
        }
        let version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw ConfigurationTransferError.unsupportedVersion(version)
        }

        let exportedAtString = try container.decodeIfPresent(String.self, forKey: .exportedAt)
        let parsedDate: Date
        if let exportedAtString {
            guard let date = Self.parseISO8601Date(exportedAtString) else {
                throw ConfigurationTransferError.malformedDocument(
                    String(localized: "The export timestamp is invalid.")
                )
            }
            parsedDate = date
        } else {
            parsedDate = Date()
        }

        let appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion) ?? "1.0.0"
        let shares = try container.decode([ShareConfig].self, forKey: .shares)
        guard shares.count <= Self.maxShareCount else {
            throw ConfigurationTransferError.tooManyShares(count: shares.count, limit: Self.maxShareCount)
        }
        let preferences = try container.decodeIfPresent(AppPreferences.self, forKey: .preferences)
        let credentialEnvelope = try container.decodeIfPresent(ConfigurationCredentialEnvelope.self, forKey: .credentialEnvelope)

        self.init(
            format: format,
            version: version,
            exportedAt: parsedDate,
            appVersion: appVersion,
            shares: shares,
            preferences: preferences,
            credentialEnvelope: credentialEnvelope
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(version, forKey: .version)
        try container.encode(Self.formatISO8601Date(exportedAt), forKey: .exportedAt)
        try container.encode(appVersion, forKey: .appVersion)
        try container.encode(shares, forKey: .shares)
        try container.encodeIfPresent(preferences, forKey: .preferences)
        // Always write `"credentialEnvelope": null` when excluded so the structure is explicit.
        try container.encode(credentialEnvelope, forKey: .credentialEnvelope)
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    static func formatISO8601Date(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func parseISO8601Date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }
}

/// Authenticated encryption envelope holding share credentials keyed by share UUID.
nonisolated struct ConfigurationCredentialEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let supportedAlgorithm = "AES-256-GCM"
    static let supportedKDFAlgorithm = "PBKDF2-HMAC-SHA256"
    static let defaultIterations = 600_000
    static let minimumIterations = 100_000
    static let maximumIterations = 5_000_000
    static let saltLength = 16
    static let maximumSaltLength = 64
    static let nonceLength = 12
    static let tagLength = 16
    static let keyLength = 32
    static let minimumPassphraseLength = 12

    nonisolated struct KDFParameters: Codable, Equatable, Sendable {
        var algorithm: String
        var salt: String
        var iterations: Int
    }

    var version: Int
    var algorithm: String
    var kdf: KDFParameters
    var nonce: String
    var ciphertext: String
    var tag: String

    /// Validates envelope header, algorithm identifiers, Base64 payloads, lengths, and KDF bounds
    /// before deriving any key.
    func validatedComponents() throws -> (salt: Data, iterations: Int, nonce: Data, ciphertext: Data, tag: Data) {
        guard version == Self.currentVersion else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "Unsupported credential envelope version (\(version)).")
            )
        }
        guard algorithm == Self.supportedAlgorithm else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "Unsupported credential encryption algorithm “\(algorithm)”.")
            )
        }
        guard kdf.algorithm == Self.supportedKDFAlgorithm else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "Unsupported key derivation algorithm “\(kdf.algorithm)”.")
            )
        }
        guard (Self.minimumIterations...Self.maximumIterations).contains(kdf.iterations) else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "Key derivation iteration count (\(kdf.iterations)) is outside supported bounds.")
            )
        }
        guard let saltData = Data(base64Encoded: kdf.salt),
              (Self.saltLength...Self.maximumSaltLength).contains(saltData.count) else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "The credential salt is missing or invalid.")
            )
        }
        guard let nonceData = Data(base64Encoded: nonce),
              nonceData.count == Self.nonceLength else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "The credential nonce is missing or invalid.")
            )
        }
        guard let tagData = Data(base64Encoded: tag),
              tagData.count == Self.tagLength else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "The credential authentication tag is missing or invalid.")
            )
        }
        guard let ciphertextData = Data(base64Encoded: ciphertext),
              !ciphertextData.isEmpty else {
            throw ConfigurationTransferError.invalidCredentialEnvelope(
                String(localized: "The encrypted credential payload is missing or invalid.")
            )
        }
        return (
            salt: saltData,
            iterations: kdf.iterations,
            nonce: nonceData,
            ciphertext: ciphertextData,
            tag: tagData
        )
    }
}

/// Non-secret errors surfaced during configuration export, validation, decryption, or import.
nonisolated enum ConfigurationTransferError: LocalizedError, Equatable, Sendable {
    case fileTooLarge(maxMegabytes: Int)
    case fileReadFailed(String)
    case fileWriteFailed(String)
    case malformedDocument(String)
    case encodingFailed(String)
    case unsupportedFormat(String?)
    case unsupportedVersion(Int?)
    case tooManyShares(count: Int, limit: Int)
    case passphraseTooShort(minimumLength: Int)
    case passphraseRequired
    case invalidCredentialEnvelope(String)
    case decryptionFailed
    case encryptionFailed(String)
    case credentialReadFailed(String)
    case credentialWriteFailed(String)
    case persistenceFailed(String)
    case validationFailed(String)
    case previewExpired

    var errorDescription: String? {
        switch self {
        case let .fileTooLarge(maxMegabytes):
            return String(localized: "The configuration file exceeds the \(maxMegabytes) MB maximum size limit.")
        case let .fileReadFailed(reason):
            return String(localized: "Could not read the configuration file: \(reason)")
        case let .fileWriteFailed(reason):
            return String(localized: "Could not write the configuration file: \(reason)")
        case let .malformedDocument(reason):
            return String(localized: "The configuration file is malformed: \(reason)")
        case let .encodingFailed(reason):
            return String(localized: "Could not encode the configuration: \(reason)")
        case let .unsupportedFormat(format):
            if let format, !format.isEmpty {
                return String(localized: "Unsupported configuration format “\(format)”.")
            }
            return String(localized: "Missing or unsupported configuration format identifier.")
        case let .unsupportedVersion(version):
            if let version {
                return String(localized: "Unsupported configuration version (\(version)). Update ShareKeeper before importing this file.")
            }
            return String(localized: "Missing or unsupported configuration version.")
        case let .tooManyShares(count, limit):
            return String(localized: "The configuration contains \(count) shares, exceeding the maximum of \(limit).")
        case let .passphraseTooShort(minimumLength):
            return String(localized: "Enter a passphrase of at least \(minimumLength) characters.")
        case .passphraseRequired:
            return String(localized: "Enter the passphrase to decrypt the credentials in this configuration file.")
        case let .invalidCredentialEnvelope(reason):
            return String(localized: "The encrypted credential envelope is invalid: \(reason)")
        case .decryptionFailed:
            return String(localized: "The passphrase is incorrect or the encrypted credentials are damaged.")
        case let .encryptionFailed(reason):
            return String(localized: "Could not encrypt credentials: \(reason)")
        case let .credentialReadFailed(reason):
            return String(localized: "Could not read saved Keychain credentials: \(reason)")
        case let .credentialWriteFailed(reason):
            return String(localized: "Could not update Keychain credentials: \(reason)")
        case let .persistenceFailed(reason):
            return String(localized: "Could not save imported configuration: \(reason)")
        case let .validationFailed(reason):
            return reason
        case .previewExpired:
            return String(localized: "This import preview is no longer active. Please reopen the configuration file.")
        }
    }
}

/// Summary of configured shares that have or lack saved Keychain credentials.
nonisolated struct ConfigurationCredentialSummary: Equatable, Sendable {
    let eligibleShareCount: Int
    let savedCredentialCount: Int
    let missingCredentialCount: Int
}

/// Result of generating or writing a configuration export.
nonisolated struct ConfigurationExportOutput: Equatable, Sendable {
    let data: Data
    let shareCount: Int
    let includedPreferences: Bool
    let includedCredentialCount: Int
    let skippedCredentialCount: Int
}

/// Controls whether an import merges into existing shares or replaces the entire configuration.
nonisolated enum ConfigurationImportMode: String, CaseIterable, Equatable, Sendable {
    case merge
    case replaceAll
}

/// Per-share outcome shown in the import preview table.
nonisolated enum ConfigurationImportDisposition: Equatable, Sendable {
    case new
    case replaceExisting
    case skip
    case needsCredentials
    case invalid

    var title: String {
        switch self {
        case .new:
            return String(localized: "New")
        case .replaceExisting:
            return String(localized: "Replace existing")
        case .skip:
            return String(localized: "Skip")
        case .needsCredentials:
            return String(localized: "Needs credentials")
        case .invalid:
            return String(localized: "Invalid")
        }
    }
}

/// Credential resolution status for an imported share row.
nonisolated enum ConfigurationCredentialStatus: Equatable, Sendable {
    case exportedCredential
    case existingKeychainItem
    case enteredManually
    case notRequiredGuest
    case missing

    var title: String {
        switch self {
        case .exportedCredential:
            return String(localized: "Exported credential")
        case .existingKeychainItem:
            return String(localized: "Existing Keychain item")
        case .enteredManually:
            return String(localized: "Entered manually")
        case .notRequiredGuest:
            return String(localized: "Not required (guest)")
        case .missing:
            return String(localized: "Missing")
        }
    }
}

/// High-level migration checklist row displayed in the import preview.
nonisolated struct ConfigurationMigrationChecklistItem: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case formatSupported
        case sharesParsed
        case destinationsValid
        case duplicatesResolved
        case credentialsResolved
        case preferencesReviewed
        case readyToImport
    }

    nonisolated enum Status: Equatable, Sendable {
        case passed
        case warning
        case failed
    }

    let id: Kind
    let title: String
    let status: Status
    let detail: String?
}

/// Per-share preview item inspected and edited by the user before applying an import.
nonisolated struct ConfigurationImportItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let importedShareID: UUID
    let parsedShare: ShareConfig?
    let rawDisplayName: String
    let rawProtocolLabel: String
    let rawDestinationSummary: String

    let matchedExistingShareID: UUID?
    let matchedExistingDisplayName: String?
    let hasUUIDCollisionWithDifferentShare: Bool

    let hasExportedCredential: Bool
    let hasExistingUUIDKeychainItem: Bool
    let hasExistingDestinationKeychainItem: Bool
    let hasIntraFileDuplicateDestination: Bool
    let hasIntraFileDuplicateIdentifier: Bool

    var isIncluded: Bool
    var replaceExisting: Bool
    var allowWithoutCredentials: Bool
    var hasManualPassword: Bool

    let baseBlockingErrors: [String]
    let baseWarnings: [String]
    var dynamicConflictErrors: [String]

    var isValidEntry: Bool {
        parsedShare != nil && baseBlockingErrors.isEmpty
    }

    var canToggleInclude: Bool {
        isValidEntry
    }

    var isGuestOrAnonymous: Bool {
        parsedShare?.isGuestOrAnonymous ?? false
    }

    var credentialStatus: ConfigurationCredentialStatus {
        guard let parsedShare else {
            return .missing
        }
        if parsedShare.isGuestOrAnonymous {
            return .notRequiredGuest
        }
        if hasManualPassword {
            return .enteredManually
        }
        if hasExportedCredential {
            return .exportedCredential
        }
        if hasExistingUUIDKeychainItem && !hasUUIDCollisionWithDifferentShare {
            return .existingKeychainItem
        }
        if hasExistingDestinationKeychainItem && matchedExistingShareID != nil {
            return .existingKeychainItem
        }
        return .missing
    }

    var disposition: ConfigurationImportDisposition {
        guard isValidEntry else {
            return .invalid
        }
        guard isIncluded else {
            return .skip
        }
        if !isGuestOrAnonymous && credentialStatus == .missing && !allowWithoutCredentials {
            return .needsCredentials
        }
        if matchedExistingShareID != nil && replaceExisting {
            return .replaceExisting
        }
        return .new
    }

    var blockingErrors: [String] {
        var errors = baseBlockingErrors + dynamicConflictErrors
        if isValidEntry && isIncluded && !isGuestOrAnonymous && credentialStatus == .missing && !allowWithoutCredentials {
            errors.append(String(localized: "Enter a password or choose “Import without credentials”."))
        }
        return errors
    }

    /// True when this invalid item still blocks the whole import because the file
    /// itself contains duplicate identifiers or destinations.
    var hasIntraFileBlockingConflict: Bool {
        hasIntraFileDuplicateDestination || hasIntraFileDuplicateIdentifier
    }

    var warnings: [String] {
        var result = baseWarnings
        if disposition == .replaceExisting, let matchedExistingDisplayName {
            result.append(String(localized: "Will replace existing share “\(matchedExistingDisplayName)”."))
        }
        if isValidEntry && isIncluded && !isGuestOrAnonymous && credentialStatus == .missing && allowWithoutCredentials {
            result.append(String(localized: "Missing password: this share will be imported without a saved credential."))
        }
        return result
    }
}

/// Interactive preview and migration checklist generated before mutating configuration.
nonisolated struct ConfigurationImportPreview: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let previewID: UUID
    let documentFormat: String
    let documentVersion: Int
    let exportedAt: Date?
    let appVersion: String?
    var items: [ConfigurationImportItem]
    let importedPreferences: AppPreferences?
    var applyPreferences: Bool
    var mode: ConfigurationImportMode

    let hasCredentialEnvelope: Bool
    let decryptedCredentialsSucceeded: Bool
    let skippedEncryptedCredentials: Bool
    let notificationAuthorizationStatus: NotificationAuthorizationStatus

    let existingShares: [ShareConfig]
    let documentWarnings: [String]

    var description: String {
        "ConfigurationImportPreview(items: \(items.count), mode: \(mode.rawValue), canImport: \(canImport))"
    }

    var debugDescription: String {
        description
    }

    mutating func setMode(_ newMode: ConfigurationImportMode) {
        guard mode != newMode else { return }
        mode = newMode
        for index in items.indices {
            guard items[index].isValidEntry else { continue }
            if items[index].matchedExistingShareID != nil {
                if newMode == .replaceAll {
                    items[index].replaceExisting = true
                    items[index].isIncluded = true
                } else {
                    items[index].replaceExisting = false
                    items[index].isIncluded = false
                }
            }
        }
        recomputeDynamicConflicts()
    }

    mutating func setIncluded(_ included: Bool, forItemID itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }),
              items[index].isValidEntry else {
            return
        }
        items[index].isIncluded = included
        if items[index].matchedExistingShareID != nil {
            items[index].replaceExisting = included
        }
        recomputeDynamicConflicts()
    }

    mutating func setAllowWithoutCredentials(_ allowed: Bool, forItemID itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        items[index].allowWithoutCredentials = allowed
        recomputeDynamicConflicts()
    }

    mutating func setHasManualPassword(_ hasPassword: Bool, forItemID itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        items[index].hasManualPassword = hasPassword
        recomputeDynamicConflicts()
    }

    mutating func recomputeDynamicConflicts() {
        for index in items.indices {
            items[index].dynamicConflictErrors = []
        }

        // Check multiple included rows targeting the same existing share.
        var replaceTargets: [UUID: [Int]] = [:]
        for (index, item) in items.enumerated() where item.isValidEntry && item.isIncluded {
            if item.replaceExisting, let targetID = item.matchedExistingShareID {
                replaceTargets[targetID, default: []].append(index)
            }
        }
        for (_, indices) in replaceTargets where indices.count > 1 {
            for index in indices {
                let targetName = items[index].matchedExistingDisplayName ?? String(localized: "existing share")
                items[index].dynamicConflictErrors.append(
                    String(localized: "Multiple imported shares cannot replace the same existing share “\(targetName)”.")
                )
            }
        }

        // Simulate resulting destination ownership across surviving existing shares and included items.
        let replacedExistingIDs = Set(replaceTargets.keys)
        var survivingExisting: [(id: UUID, name: String, keys: Set<String>)] = []
        if mode == .merge {
            for existing in existingShares where !replacedExistingIDs.contains(existing.id) {
                survivingExisting.append((
                    id: existing.id,
                    name: existing.effectiveDisplayName,
                    keys: Set(existing.destinationKeys)
                ))
            }
        }

        var claimedByIncluded: [(index: Int, name: String, keys: Set<String>)] = []
        for (index, item) in items.enumerated() where item.isValidEntry && item.isIncluded {
            guard let share = item.parsedShare else { continue }
            let keys = Set(share.destinationKeys)

            if let existingConflict = survivingExisting.first(where: { !$0.keys.isDisjoint(with: keys) }) {
                items[index].dynamicConflictErrors.append(
                    String(localized: "Destination conflicts with existing share “\(existingConflict.name)”.")
                )
            }

            if let peerConflict = claimedByIncluded.first(where: { !$0.keys.isDisjoint(with: keys) }) {
                let peerName = peerConflict.name
                let currentName = share.effectiveDisplayName
                items[index].dynamicConflictErrors.append(
                    String(localized: "Destination conflicts with “\(peerName)” in this import.")
                )
                items[peerConflict.index].dynamicConflictErrors.append(
                    String(localized: "Destination conflicts with “\(currentName)” in this import.")
                )
            }

            claimedByIncluded.append((index: index, name: share.effectiveDisplayName, keys: keys))
        }
    }

    var removedExistingSharesInReplaceAll: [ShareConfig] {
        guard mode == .replaceAll else { return [] }
        let replacedIDs = Set(
            items.compactMap { item -> UUID? in
                guard item.isValidEntry, item.isIncluded, item.replaceExisting else { return nil }
                return item.matchedExistingShareID
            }
        )
        return existingShares.filter { !replacedIDs.contains($0.id) }
    }

    var hasIntraFileDuplicates: Bool {
        items.contains { $0.hasIntraFileBlockingConflict }
    }

    var hasActionableSelection: Bool {
        let anyIncludedShare = items.contains { $0.isValidEntry && $0.isIncluded }
        if mode == .replaceAll {
            return anyIncludedShare
        }
        let applyingPrefs = applyPreferences && importedPreferences != nil
        return anyIncludedShare || applyingPrefs
    }

    var blockingErrors: [String] {
        var errors: [String] = []
        for item in items {
            if item.isIncluded || !item.baseBlockingErrors.isEmpty {
                // Invalid non-included entries are disabled; intra-file conflicts and included errors block import.
                if item.isIncluded || item.hasIntraFileBlockingConflict {
                    for error in item.blockingErrors where !errors.contains(error) {
                        errors.append(error)
                    }
                }
            }
        }
        let totalResultingShares: Int = {
            let includedCount = items.filter { $0.isValidEntry && $0.isIncluded }.count
            if mode == .replaceAll {
                return includedCount
            }
            let replacedCount = Set(items.compactMap { ($0.isValidEntry && $0.isIncluded && $0.replaceExisting) ? $0.matchedExistingShareID : nil }).count
            return existingShares.count - replacedCount + includedCount
        }()
        if totalResultingShares > ConfigurationDocument.maxShareCount {
            errors.append(
                String(localized: "Resulting configuration would exceed \(ConfigurationDocument.maxShareCount) shares.")
            )
        }
        return errors
    }

    var warnings: [String] {
        var result = documentWarnings
        for item in items where item.isIncluded || !item.isValidEntry {
            for warning in item.warnings where !result.contains(warning) {
                result.append(warning)
            }
        }
        if applyPreferences,
           let importedPreferences,
           importedPreferences.notifications.isEnabled,
           !notificationAuthorizationStatus.allowsDelivery {
            let note = String(localized: "Imported preferences enable notifications, but macOS notification permission still requires approval in System Settings.")
            if !result.contains(note) {
                result.append(note)
            }
        }
        return result
    }

    var canImport: Bool {
        blockingErrors.isEmpty && hasActionableSelection
    }

    var checklist: [ConfigurationMigrationChecklistItem] {
        let invalidItems = items.filter { !$0.isValidEntry }
        let includedItems = items.filter { $0.isValidEntry && $0.isIncluded }
        let unresolvedCredentialItems = includedItems.filter { $0.disposition == .needsCredentials }
        let skippedCredentialItems = includedItems.filter {
            !$0.isGuestOrAnonymous && $0.credentialStatus == .missing && $0.allowWithoutCredentials
        }

        let sharesParsedStatus: ConfigurationMigrationChecklistItem.Status = items.isEmpty ? .warning : .passed
        let sharesParsedDetail = items.isEmpty
            ? String(localized: "No shares found in this file.")
            : String(localized: "\(items.count) share(s) found (\(includedItems.count) selected).")

        let destinationsStatus: ConfigurationMigrationChecklistItem.Status
        let destinationsDetail: String?
        if invalidItems.isEmpty {
            destinationsStatus = .passed
            destinationsDetail = String(localized: "All share protocols, hosts, ports, and paths are valid.")
        } else if includedItems.isEmpty && importedPreferences == nil {
            destinationsStatus = .failed
            destinationsDetail = String(localized: "\(invalidItems.count) share(s) have invalid settings and cannot be imported.")
        } else {
            destinationsStatus = .warning
            destinationsDetail = String(localized: "\(invalidItems.count) invalid share(s) disabled and excluded.")
        }

        let hasConflictErrors = items.contains {
            !$0.dynamicConflictErrors.isEmpty || $0.hasIntraFileBlockingConflict
        }
        let replaceCount = includedItems.filter { $0.disposition == .replaceExisting }.count
        let skippedConflictsCount = items.filter { $0.isValidEntry && !$0.isIncluded && $0.matchedExistingShareID != nil }.count
        let duplicatesStatus: ConfigurationMigrationChecklistItem.Status
        let duplicatesDetail: String?
        if hasConflictErrors {
            duplicatesStatus = .failed
            duplicatesDetail = String(localized: "Resolve duplicate destinations before importing.")
        } else if replaceCount > 0 {
            duplicatesStatus = .warning
            duplicatesDetail = String(localized: "\(replaceCount) existing share(s) will be replaced; \(skippedConflictsCount) conflict(s) skipped.")
        } else if skippedConflictsCount > 0 {
            duplicatesStatus = .passed
            duplicatesDetail = String(localized: "\(skippedConflictsCount) matching existing share(s) will be skipped.")
        } else {
            duplicatesStatus = .passed
            duplicatesDetail = String(localized: "No destination conflicts detected.")
        }

        let credentialsStatus: ConfigurationMigrationChecklistItem.Status
        let credentialsDetail: String?
        if !unresolvedCredentialItems.isEmpty {
            credentialsStatus = .failed
            credentialsDetail = String(localized: "\(unresolvedCredentialItems.count) share(s) still require a password or explicit skip.")
        } else if !skippedCredentialItems.isEmpty || skippedEncryptedCredentials {
            credentialsStatus = .warning
            credentialsDetail = String(localized: "\(skippedCredentialItems.count) share(s) will be imported without a saved password.")
        } else {
            credentialsStatus = .passed
            credentialsDetail = String(localized: "All required credentials are resolved.")
        }

        let preferencesStatus: ConfigurationMigrationChecklistItem.Status
        let preferencesDetail: String?
        if let importedPreferences {
            if applyPreferences && importedPreferences.notifications.isEnabled && !notificationAuthorizationStatus.allowsDelivery {
                preferencesStatus = .warning
                preferencesDetail = String(localized: "Will apply preferences; macOS notification permission is still required in System Settings.")
            } else if applyPreferences {
                preferencesStatus = .passed
                preferencesDetail = String(localized: "Will apply watchdog (\(importedPreferences.watchdogInterval.label)) and notification settings.")
            } else {
                preferencesStatus = .passed
                preferencesDetail = String(localized: "Included in file, keeping current app preferences (unchecked by default).")
            }
        } else {
            preferencesStatus = .passed
            preferencesDetail = String(localized: "No app preferences included in this file.")
        }

        let readyStatus: ConfigurationMigrationChecklistItem.Status
        let readyDetail: String?
        if !blockingErrors.isEmpty {
            readyStatus = .failed
            readyDetail = blockingErrors.first
        } else if !hasActionableSelection {
            readyStatus = .failed
            readyDetail = String(localized: "Select at least one share or preference to import.")
        } else if !warnings.isEmpty {
            readyStatus = .warning
            readyDetail = String(localized: "Ready to import with \(warnings.count) warning(s).")
        } else {
            readyStatus = .passed
            readyDetail = String(localized: "Ready to import.")
        }

        return [
            ConfigurationMigrationChecklistItem(
                id: .formatSupported,
                title: String(localized: "File format and version supported"),
                status: .passed,
                detail: String(localized: "Format v\(documentVersion)")
            ),
            ConfigurationMigrationChecklistItem(
                id: .sharesParsed,
                title: String(localized: "Shares parsed"),
                status: sharesParsedStatus,
                detail: sharesParsedDetail
            ),
            ConfigurationMigrationChecklistItem(
                id: .destinationsValid,
                title: String(localized: "Destinations valid"),
                status: destinationsStatus,
                detail: destinationsDetail
            ),
            ConfigurationMigrationChecklistItem(
                id: .duplicatesResolved,
                title: String(localized: "Duplicate destinations resolved"),
                status: duplicatesStatus,
                detail: duplicatesDetail
            ),
            ConfigurationMigrationChecklistItem(
                id: .credentialsResolved,
                title: String(localized: "Credentials available or explicitly skipped"),
                status: credentialsStatus,
                detail: credentialsDetail
            ),
            ConfigurationMigrationChecklistItem(
                id: .preferencesReviewed,
                title: String(localized: "Preferences reviewed"),
                status: preferencesStatus,
                detail: preferencesDetail
            ),
            ConfigurationMigrationChecklistItem(
                id: .readyToImport,
                title: String(localized: "Ready to import"),
                status: readyStatus,
                detail: readyDetail
            )
        ]
    }

    func makePlan(manualCredentials: [UUID: String] = [:]) -> ConfigurationImportPlan {
        let decisions: [ConfigurationImportPlan.Decision] = items.compactMap { item in
            guard let share = item.parsedShare, item.isValidEntry else {
                return nil
            }
            return ConfigurationImportPlan.Decision(
                itemID: item.id,
                importedShare: share,
                isIncluded: item.isIncluded,
                replaceExistingShareID: item.replaceExisting ? item.matchedExistingShareID : nil,
                allowWithoutCredentials: item.allowWithoutCredentials
            )
        }
        return ConfigurationImportPlan(
            previewID: previewID,
            mode: mode,
            decisions: decisions,
            manualCredentials: RedactedCredentialMap(manualCredentials),
            preferencesToApply: applyPreferences ? importedPreferences : nil
        )
    }
}

/// Wrapper preventing secret dictionaries from leaking into logs or debug descriptions.
nonisolated struct RedactedCredentialMap: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private var storage: [UUID: String]

    init(_ storage: [UUID: String] = [:]) {
        self.storage = storage
    }

    subscript(id: UUID) -> String? {
        get { storage[id] }
        set { storage[id] = newValue }
    }

    var isEmpty: Bool {
        storage.isEmpty
    }

    var description: String {
        "<redacted:\(storage.count)>"
    }

    var debugDescription: String {
        description
    }
}

/// Explicit user-confirmed import execution plan passed to `MountEngine`.
nonisolated struct ConfigurationImportPlan: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    nonisolated struct Decision: Equatable, Sendable {
        let itemID: UUID
        let importedShare: ShareConfig
        let isIncluded: Bool
        let replaceExistingShareID: UUID?
        let allowWithoutCredentials: Bool
    }

    let previewID: UUID
    let mode: ConfigurationImportMode
    let decisions: [Decision]
    let manualCredentials: RedactedCredentialMap
    let preferencesToApply: AppPreferences?

    init(
        previewID: UUID = UUID(),
        mode: ConfigurationImportMode = .merge,
        decisions: [Decision],
        manualCredentials: RedactedCredentialMap = RedactedCredentialMap(),
        preferencesToApply: AppPreferences? = nil
    ) {
        self.previewID = previewID
        self.mode = mode
        self.decisions = decisions
        self.manualCredentials = manualCredentials
        self.preferencesToApply = preferencesToApply
    }

    var description: String {
        "ConfigurationImportPlan(mode: \(mode.rawValue), decisions: \(decisions.count), applyPreferences: \(preferencesToApply != nil))"
    }

    var debugDescription: String {
        description
    }
}

/// Result of applying a `ConfigurationImportPlan` transactionally.
nonisolated struct ConfigurationImportResult: Equatable, Sendable {
    let succeeded: Bool
    let addedCount: Int
    let replacedCount: Int
    let skippedCount: Int
    let removedCount: Int
    let appliedPreferences: Bool
    let warnings: [String]
    let error: ConfigurationTransferError?

    var summaryMessage: String {
        if let error {
            return error.localizedDescription
        }
        var parts: [String] = []
        if addedCount > 0 {
            parts.append(String(localized: "\(addedCount) added"))
        }
        if replacedCount > 0 {
            parts.append(String(localized: "\(replacedCount) replaced"))
        }
        if skippedCount > 0 {
            parts.append(String(localized: "\(skippedCount) skipped"))
        }
        if removedCount > 0 {
            parts.append(String(localized: "\(removedCount) removed"))
        }
        if appliedPreferences {
            parts.append(String(localized: "preferences applied"))
        }
        if parts.isEmpty {
            return String(localized: "Configuration import completed with no changes.")
        }
        let joined = parts.joined(separator: ", ")
        return String(localized: "Imported configuration: \(joined).")
    }
}
