import Foundation

/// Off-main-actor worker handling file I/O, document validation, encryption/decryption,
/// and import preview generation.
actor ConfigurationTransferProcessor {
    func readConfigurationFile(at url: URL) throws -> Data {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if let isRegularFile = resourceValues.isRegularFile, !isRegularFile {
                throw ConfigurationTransferError.fileReadFailed(
                    String(localized: "The selected path is not a regular file.")
                )
            }
            if let fileSize = resourceValues.fileSize, fileSize > ConfigurationDocument.maxFileSizeBytes {
                throw ConfigurationTransferError.fileTooLarge(maxMegabytes: 5)
            }
        } catch let error as ConfigurationTransferError {
            throw error
        } catch {
            // Fall through to Data(contentsOf:) if resourceValues fails (e.g. non-local URLs),
            // though FileManager attributes / data.count still enforce the 5 MB cap.
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw ConfigurationTransferError.fileReadFailed(error.localizedDescription)
        }

        guard data.count <= ConfigurationDocument.maxFileSizeBytes else {
            throw ConfigurationTransferError.fileTooLarge(maxMegabytes: 5)
        }
        return data
    }

    func writeConfigurationData(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw ConfigurationTransferError.fileWriteFailed(error.localizedDescription)
        }
    }

    func countSavedCredentials(
        for shares: [ShareConfig],
        keychain: any KeychainStoring
    ) throws -> ConfigurationCredentialSummary {
        let nonGuestShares = shares.filter { !$0.isGuestOrAnonymous }
        var savedCount = 0
        var missingCount = 0
        for share in nonGuestShares {
            let password: String?
            do {
                password = try keychain.loadPassword(for: share.id)
            } catch {
                throw ConfigurationTransferError.credentialReadFailed(error.localizedDescription)
            }
            if let password, !password.isEmpty {
                savedCount += 1
            } else {
                missingCount += 1
            }
        }
        return ConfigurationCredentialSummary(
            eligibleShareCount: nonGuestShares.count,
            savedCredentialCount: savedCount,
            missingCredentialCount: missingCount
        )
    }

    func buildExportData(
        shares: [ShareConfig],
        preferences: AppPreferences?,
        includeCredentials: Bool,
        passphrase: String?,
        keychain: any KeychainStoring
    ) throws -> ConfigurationExportOutput {
        guard shares.count <= ConfigurationDocument.maxShareCount else {
            throw ConfigurationTransferError.tooManyShares(
                count: shares.count,
                limit: ConfigurationDocument.maxShareCount
            )
        }

        var envelope: ConfigurationCredentialEnvelope?
        var includedCredentialCount = 0
        var skippedCredentialCount = 0
        let exportShares = shares.map { $0.sanitizedForTransfer() }

        if includeCredentials {
            guard let passphrase,
                  passphrase.count >= ConfigurationCredentialEnvelope.minimumPassphraseLength else {
                throw ConfigurationTransferError.passphraseTooShort(
                    minimumLength: ConfigurationCredentialEnvelope.minimumPassphraseLength
                )
            }

            var credentialsMap: [UUID: String] = [:]
            for share in exportShares where !share.isGuestOrAnonymous {
                let password: String?
                do {
                    password = try keychain.loadPassword(for: share.id)
                } catch {
                    throw ConfigurationTransferError.credentialReadFailed(error.localizedDescription)
                }
                if let password, !password.isEmpty {
                    credentialsMap[share.id] = password
                    includedCredentialCount += 1
                } else {
                    skippedCredentialCount += 1
                }
            }

            envelope = try ConfigurationCrypto.encryptCredentials(
                credentialsMap,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: ConfigurationDocument.currentVersion,
                shares: exportShares
            )
            credentialsMap.removeAll()
        }

        let document = ConfigurationDocument(
            shares: exportShares,
            preferences: preferences,
            credentialEnvelope: envelope
        )

        let data: Data
        do {
            data = try ConfigurationDocument.makeEncoder().encode(document)
        } catch {
            throw ConfigurationTransferError.encodingFailed(error.localizedDescription)
        }

        guard data.count <= ConfigurationDocument.maxFileSizeBytes else {
            throw ConfigurationTransferError.fileTooLarge(maxMegabytes: 5)
        }

        return ConfigurationExportOutput(
            data: data,
            shareCount: shares.count,
            includedPreferences: preferences != nil,
            includedCredentialCount: includedCredentialCount,
            skippedCredentialCount: skippedCredentialCount
        )
    }

    func buildImportPreview(
        data: Data,
        passphrase: String?,
        allowMissingDecryptedCredentials: Bool,
        existingShares: [ShareConfig],
        keychain: any KeychainStoring,
        notificationAuthorizationStatus: NotificationAuthorizationStatus,
        currentWiFiSSID: String?
    ) throws -> (preview: ConfigurationImportPreview, decryptedCredentials: [UUID: String]) {
        guard data.count <= ConfigurationDocument.maxFileSizeBytes else {
            throw ConfigurationTransferError.fileTooLarge(maxMegabytes: 5)
        }

        let rootObjectAny: Any
        do {
            rootObjectAny = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ConfigurationTransferError.malformedDocument(error.localizedDescription)
        }

        guard let root = rootObjectAny as? [String: Any] else {
            throw ConfigurationTransferError.malformedDocument(
                String(localized: "Top-level JSON value must be an object.")
            )
        }

        guard let format = root["format"] as? String else {
            throw ConfigurationTransferError.unsupportedFormat(nil)
        }
        guard format == ConfigurationDocument.formatIdentifier else {
            throw ConfigurationTransferError.unsupportedFormat(format)
        }

        guard let version = Self.strictInt(from: root["version"]) else {
            throw ConfigurationTransferError.unsupportedVersion(nil)
        }
        guard version == ConfigurationDocument.currentVersion else {
            throw ConfigurationTransferError.unsupportedVersion(version)
        }

        var exportedAt: Date?
        if let rawExportedAt = root["exportedAt"], !(rawExportedAt is NSNull) {
            guard let dateString = rawExportedAt as? String,
                  let parsedDate = ConfigurationDocument.parseISO8601Date(dateString) else {
                throw ConfigurationTransferError.malformedDocument(
                    String(localized: "The export timestamp is invalid.")
                )
            }
            exportedAt = parsedDate
        }

        var appVersion: String?
        if let rawAppVersion = root["appVersion"], !(rawAppVersion is NSNull) {
            guard let versionString = rawAppVersion as? String else {
                throw ConfigurationTransferError.malformedDocument(
                    String(localized: "The appVersion field must be a string.")
                )
            }
            appVersion = versionString
        }

        guard let rawShares = root["shares"] as? [Any] else {
            throw ConfigurationTransferError.malformedDocument(
                String(localized: "Missing or invalid “shares” array.")
            )
        }
        guard rawShares.count <= ConfigurationDocument.maxShareCount else {
            throw ConfigurationTransferError.tooManyShares(
                count: rawShares.count,
                limit: ConfigurationDocument.maxShareCount
            )
        }

        var importedPreferences: AppPreferences?
        if let rawPreferences = root["preferences"], !(rawPreferences is NSNull) {
            guard JSONSerialization.isValidJSONObject(rawPreferences) else {
                throw ConfigurationTransferError.malformedDocument(
                    String(localized: "The “preferences” section is invalid.")
                )
            }
            do {
                let prefsData = try JSONSerialization.data(withJSONObject: rawPreferences)
                importedPreferences = try ConfigurationDocument.makeDecoder().decode(AppPreferences.self, from: prefsData)
            } catch {
                throw ConfigurationTransferError.malformedDocument(
                    String(localized: "Could not read preferences: \(error.localizedDescription)")
                )
            }
        }

        var envelope: ConfigurationCredentialEnvelope?
        if let rawEnvelope = root["credentialEnvelope"], !(rawEnvelope is NSNull) {
            guard JSONSerialization.isValidJSONObject(rawEnvelope) else {
                throw ConfigurationTransferError.invalidCredentialEnvelope(
                    String(localized: "Credential envelope must be a JSON object.")
                )
            }
            do {
                let envData = try JSONSerialization.data(withJSONObject: rawEnvelope)
                envelope = try ConfigurationDocument.makeDecoder().decode(
                    ConfigurationCredentialEnvelope.self,
                    from: envData
                )
            } catch {
                throw ConfigurationTransferError.invalidCredentialEnvelope(error.localizedDescription)
            }
            _ = try envelope?.validatedComponents()
        }

        var parsedEntries = rawShares.enumerated().map { index, rawElement in
            Self.parseShareEntry(
                rawElement,
                index: index,
                currentWiFiSSID: currentWiFiSSID
            )
        }

        // Verify decrypted credential envelope if present.
        var decryptedCredentials: [UUID: String] = [:]
        var decryptedSucceeded = false
        var skippedEncryptedCredentials = false
        var documentWarnings: [String] = []

        if let envelope {
            if let passphrase {
                let shareBindings = parsedEntries.compactMap(\.parsedShare)
                decryptedCredentials = try ConfigurationCrypto.decryptCredentials(
                    from: envelope,
                    passphrase: passphrase,
                    format: format,
                    version: version,
                    shares: shareBindings
                )
                decryptedSucceeded = true
            } else if allowMissingDecryptedCredentials {
                skippedEncryptedCredentials = true
                documentWarnings.append(
                    String(localized: "Encrypted credentials in this file were skipped. Enter passwords manually or allow importing without credentials.")
                )
            } else {
                throw ConfigurationTransferError.passphraseRequired
            }
        }

        // Detect duplicate share identifiers in the file. A duplicated UUID would
        // make credential-to-share mapping ambiguous.
        var identifierClaimants: [UUID: [Int]] = [:]
        for (index, entry) in parsedEntries.enumerated() {
            guard entry.parsedShare != nil, entry.blockingErrors.isEmpty else { continue }
            identifierClaimants[entry.importedShareID, default: []].append(index)
        }
        var duplicateIdentifierIndices: Set<Int> = []
        for (_, indices) in identifierClaimants where indices.count > 1 {
            duplicateIdentifierIndices.formUnion(indices)
            let message = String(localized: "Duplicate share identifier in imported file.")
            for index in indices where !parsedEntries[index].blockingErrors.contains(message) {
                parsedEntries[index].blockingErrors.append(message)
            }
        }

        // Detect intra-file duplicate destination keys across valid shares.
        var destinationClaimants: [String: [Int]] = [:]
        for (index, entry) in parsedEntries.enumerated() {
            guard let share = entry.parsedShare, entry.blockingErrors.isEmpty else { continue }
            for key in share.destinationKeys {
                destinationClaimants[key, default: []].append(index)
            }
        }
        var duplicateDestinationIndices: Set<Int> = []
        for (_, indices) in destinationClaimants where indices.count > 1 {
            duplicateDestinationIndices.formUnion(indices)
            for index in indices {
                let peerNames = indices
                    .filter { $0 != index }
                    .compactMap { parsedEntries[$0].parsedShare?.effectiveDisplayName }
                let peerSummary = peerNames.first ?? String(localized: "another share")
                let message = String(localized: "Duplicate destination in imported file (conflicts with “\(peerSummary)”).")
                if !parsedEntries[index].blockingErrors.contains(message) {
                    parsedEntries[index].blockingErrors.append(message)
                }
            }
        }

        // Build per-item preview entries matched against existing shares & Keychain presence.
        var existingIDSet = Set(existingShares.map(\.id))
        var keychainPresenceCache: [UUID: Bool] = [:]

        var items: [ConfigurationImportItem] = []
        items.reserveCapacity(parsedEntries.count)

        for (entryIndex, entry) in parsedEntries.enumerated() {
            let matchingExisting: ShareConfig?
            if let share = entry.parsedShare, entry.blockingErrors.isEmpty {
                let keys = Set(share.destinationKeys)
                matchingExisting = existingShares.first {
                    !Set($0.destinationKeys).isDisjoint(with: keys)
                }
            } else {
                matchingExisting = nil
            }

            let uuidCollidesWithDifferentShare: Bool = {
                guard let share = entry.parsedShare else { return false }
                return existingIDSet.contains(share.id) && share.id != matchingExisting?.id
            }()

            let hasExported = decryptedCredentials[entry.importedShareID].map { !$0.isEmpty } ?? false
            let hasUUIDKeychain: Bool
            if !uuidCollidesWithDifferentShare {
                hasUUIDKeychain = try Self.cachedHasKeychainPassword(
                    for: entry.importedShareID,
                    keychain: keychain,
                    cache: &keychainPresenceCache
                )
            } else {
                hasUUIDKeychain = false
            }

            let hasDestKeychain: Bool
            if let matchingExisting {
                hasDestKeychain = try Self.cachedHasKeychainPassword(
                    for: matchingExisting.id,
                    keychain: keychain,
                    cache: &keychainPresenceCache
                )
            } else {
                hasDestKeychain = false
            }

            let isValid = entry.parsedShare != nil && entry.blockingErrors.isEmpty
            let isConflict = matchingExisting != nil
            // Merge mode defaults: new valid shares are included; conflicting shares default to Skip.
            let defaultIncluded = isValid && !isConflict

            if let share = entry.parsedShare {
                existingIDSet.insert(share.id)
            }

            items.append(
                ConfigurationImportItem(
                    id: UUID(),
                    importedShareID: entry.importedShareID,
                    parsedShare: entry.parsedShare,
                    rawDisplayName: entry.displayName,
                    rawProtocolLabel: entry.protocolLabel,
                    rawDestinationSummary: entry.destinationSummary,
                    matchedExistingShareID: matchingExisting?.id,
                    matchedExistingDisplayName: matchingExisting?.effectiveDisplayName,
                    hasUUIDCollisionWithDifferentShare: uuidCollidesWithDifferentShare,
                    hasExportedCredential: hasExported,
                    hasExistingUUIDKeychainItem: hasUUIDKeychain,
                    hasExistingDestinationKeychainItem: hasDestKeychain,
                    hasIntraFileDuplicateDestination: duplicateDestinationIndices.contains(entryIndex),
                    hasIntraFileDuplicateIdentifier: duplicateIdentifierIndices.contains(entryIndex),
                    isIncluded: defaultIncluded,
                    replaceExisting: false,
                    allowWithoutCredentials: false,
                    hasManualPassword: false,
                    baseBlockingErrors: entry.blockingErrors,
                    baseWarnings: entry.warnings,
                    dynamicConflictErrors: []
                )
            )
        }

        var preview = ConfigurationImportPreview(
            previewID: UUID(),
            documentFormat: format,
            documentVersion: version,
            exportedAt: exportedAt,
            appVersion: appVersion,
            items: items,
            importedPreferences: importedPreferences,
            applyPreferences: false,
            mode: .merge,
            hasCredentialEnvelope: envelope != nil,
            decryptedCredentialsSucceeded: decryptedSucceeded,
            skippedEncryptedCredentials: skippedEncryptedCredentials,
            notificationAuthorizationStatus: notificationAuthorizationStatus,
            existingShares: existingShares,
            documentWarnings: documentWarnings
        )
        preview.recomputeDynamicConflicts()

        return (preview, decryptedCredentials)
    }

    // MARK: - Raw Share Validation

    private static func cachedHasKeychainPassword(
        for shareID: UUID,
        keychain: any KeychainStoring,
        cache: inout [UUID: Bool]
    ) throws -> Bool {
        if let cached = cache[shareID] {
            return cached
        }
        let exists: Bool
        do {
            let password = try keychain.loadPassword(for: shareID)
            exists = password.map { !$0.isEmpty } ?? false
        } catch {
            throw ConfigurationTransferError.credentialReadFailed(error.localizedDescription)
        }
        cache[shareID] = exists
        return exists
    }

    private struct ParsedShareEntry {
        var importedShareID: UUID
        var parsedShare: ShareConfig?
        var displayName: String
        var protocolLabel: String
        var destinationSummary: String
        var blockingErrors: [String]
        var warnings: [String]
    }

    private static func parseShareEntry(
        _ rawElement: Any,
        index: Int,
        currentWiFiSSID: String?
    ) -> ParsedShareEntry {
        let fallbackName = String(localized: "Share #\(index + 1)")
        guard let dict = rawElement as? [String: Any] else {
            return ParsedShareEntry(
                importedShareID: UUID(),
                parsedShare: nil,
                displayName: fallbackName,
                protocolLabel: "?",
                destinationSummary: String(localized: "Invalid entry"),
                blockingErrors: [String(localized: "Share entry #\(index + 1) is not a valid JSON object.")],
                warnings: []
            )
        }

        var blockingErrors: [String] = []
        var warnings: [String] = []

        // ID
        let shareID: UUID
        if let rawID = dict["id"], !(rawID is NSNull) {
            if let idString = rawID as? String, let parsed = UUID(uuidString: idString) {
                shareID = parsed
            } else {
                shareID = UUID()
                blockingErrors.append(String(localized: "Share identifier is not a valid UUID."))
            }
        } else {
            shareID = UUID()
        }

        // Display name
        let rawDisplayName = (dict["displayName"] as? String) ?? ""
        let trimmedDisplayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Protocol
        let rawProtocol = dict["protocolType"] as? String
        let parsedProtocol = rawProtocol.flatMap(ShareProtocol.init(rawValue:))
        if parsedProtocol == nil {
            if let rawProtocol, !rawProtocol.isEmpty {
                blockingErrors.append(String(localized: "Unsupported protocol “\(rawProtocol)”."))
            } else {
                blockingErrors.append(String(localized: "Missing protocol type."))
            }
        }

        // Host
        let rawHost = (dict["host"] as? String) ?? ""
        let normalizedHost = ShareProtocol.normalizeHostInput(rawHost)
        if normalizedHost.isEmpty {
            blockingErrors.append(String(localized: "Missing host address."))
        } else if ShareProtocol.hasInvalidInlinePort(in: rawHost) {
            blockingErrors.append(String(localized: "Host contains an invalid port number."))
        }

        // Port override
        var portOverride: UInt16?
        if let rawPort = dict["portOverride"], !(rawPort is NSNull) {
            if let intPort = strictInt(from: rawPort),
               intPort >= 1 && intPort <= Int(UInt16.max) {
                portOverride = UInt16(intPort)
            } else {
                blockingErrors.append(String(localized: "Port override must be a whole number between 1 and 65535."))
            }
        }

        // Share paths
        var rawPaths: [String] = []
        if let arrayPaths = dict["sharePaths"] as? [Any] {
            for element in arrayPaths {
                if let str = element as? String {
                    rawPaths.append(str)
                } else {
                    blockingErrors.append(String(localized: "Share paths must be text strings."))
                    break
                }
            }
        } else if let rawPathsValue = dict["sharePaths"], !(rawPathsValue is NSNull) {
            blockingErrors.append(String(localized: "“sharePaths” must be an array of strings."))
        } else if let legacyPath = dict["sharePath"] as? String {
            let trimmed = legacyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawPaths = [legacyPath]
            }
        }

        // Username / Guest / Wi-Fi / Pause
        let username = (dict["username"] as? String) ?? ""
        let isGuest = (dict["isGuestOrAnonymous"] as? Bool) ?? (parsedProtocol?.defaultGuestMode ?? false)
        let wifiSSIDFilter = dict["wifiSSIDFilter"] as? String
        let isAutoReconnectPaused = (dict["isAutoReconnectPaused"] as? Bool) ?? false

        // Retry policy (detect clamping before ShareRetryPolicy clamps values)
        var retryPolicy = ShareRetryPolicy.default
        if let rawPolicy = dict["retryPolicy"], !(rawPolicy is NSNull) {
            if let policyDict = rawPolicy as? [String: Any] {
                if detectRetryPolicyClamping(in: policyDict) {
                    warnings.append(
                        String(localized: "Retry policy values were clamped to supported bounds (1–3600s delay, 1–99 attempts).")
                    )
                }
                if JSONSerialization.isValidJSONObject(policyDict),
                   let policyData = try? JSONSerialization.data(withJSONObject: policyDict),
                   let decodedPolicy = try? ConfigurationDocument.makeDecoder().decode(ShareRetryPolicy.self, from: policyData) {
                    retryPolicy = decodedPolicy
                } else {
                    warnings.append(String(localized: "Unrecognized retry policy; default schedule will be used."))
                }
            } else {
                warnings.append(String(localized: "Invalid retry policy; default schedule will be used."))
            }
        }

        // Construct candidate ShareConfig when protocol is known.
        var parsedShare: ShareConfig?
        if let protocolType = parsedProtocol {
            var candidate = ShareConfig(
                id: shareID,
                displayName: rawDisplayName,
                protocolType: protocolType,
                host: rawHost,
                portOverride: portOverride,
                sharePaths: rawPaths,
                username: username,
                isGuestOrAnonymous: isGuest,
                wifiSSIDFilter: wifiSSIDFilter,
                isAutoReconnectPaused: isAutoReconnectPaused,
                retryPolicy: retryPolicy
            )
            candidate = candidate.sanitizedForTransfer()

            if protocolType.requiresSharePath && candidate.normalizedSharePaths.isEmpty {
                blockingErrors.append(
                    String(localized: "\(protocolType.displayName) shares require an export path.")
                )
            } else if blockingErrors.isEmpty && !candidate.isValidConfiguration {
                blockingErrors.append(
                    String(localized: "Host or path settings cannot form a valid mount URL.")
                )
            }

            if candidate.hasDuplicateSharePaths {
                warnings.append(String(localized: "Duplicate paths inside this share will be deduplicated."))
            }

            if trimmedDisplayName.isEmpty {
                warnings.append(
                    String(localized: "Display name is empty; “\(candidate.effectiveDisplayName)” will be used.")
                )
            }

            if let ssid = candidate.trimmedWiFiSSID {
                if let currentWiFiSSID, !currentWiFiSSID.isEmpty {
                    if currentWiFiSSID != ssid {
                        warnings.append(
                            String(localized: "Wi-Fi filter “\(ssid)” does not match current network “\(currentWiFiSSID)”.")
                        )
                    }
                } else {
                    warnings.append(
                        String(localized: "Wi-Fi filter “\(ssid)” could not be verified against the current network.")
                    )
                }
            }

            parsedShare = candidate
        }

        let summaryName: String
        if let parsedShare {
            summaryName = parsedShare.effectiveDisplayName
        } else if !trimmedDisplayName.isEmpty {
            summaryName = trimmedDisplayName
        } else if !normalizedHost.isEmpty {
            summaryName = normalizedHost
        } else {
            summaryName = fallbackName
        }

        let summaryDestination = parsedShare?.destinationSummary
            ?? (!normalizedHost.isEmpty ? normalizedHost : String(localized: "Invalid destination"))

        return ParsedShareEntry(
            importedShareID: shareID,
            parsedShare: parsedShare,
            displayName: summaryName,
            protocolLabel: parsedProtocol?.shortBadge ?? (rawProtocol?.uppercased() ?? "?"),
            destinationSummary: summaryDestination,
            blockingErrors: blockingErrors,
            warnings: warnings
        )
    }

    private static func strictInt(from value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        return Int(exactly: number.doubleValue)
    }

    private static func detectRetryPolicyClamping(in dict: [String: Any]) -> Bool {
        let minDelay = ShareRetryPolicy.minimumDelaySeconds
        let maxDelay = ShareRetryPolicy.maximumDelaySeconds
        let minAttempts = ShareRetryPolicy.minimumMaxAttempts
        let maxAttempts = ShareRetryPolicy.maximumMaxAttempts

        let initial = strictInt(from: dict["initialDelaySeconds"])
        let maximum = strictInt(from: dict["maxDelaySeconds"])
        let fixed = strictInt(from: dict["fixedIntervalSeconds"])
        let attempts = strictInt(from: dict["maxAttempts"])

        if let initial, initial < minDelay || initial > maxDelay { return true }
        if let maximum, maximum < minDelay || maximum > maxDelay { return true }
        if let fixed, fixed < minDelay || fixed > maxDelay { return true }
        if let attempts, attempts < minAttempts || attempts > maxAttempts { return true }
        if let initial, let maximum, maximum < initial { return true }
        return false
    }
}
