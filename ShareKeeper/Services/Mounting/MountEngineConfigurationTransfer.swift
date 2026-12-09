import Foundation

extension MountEngine {
    // MARK: - Configuration Export

    func countSharesWithSavedCredentials() async -> Result<ConfigurationCredentialSummary, ConfigurationTransferError> {
        await loadInitialStateIfNeeded()
        do {
            let summary = try await transferProcessor.countSavedCredentials(
                for: shares,
                keychain: keychain
            )
            return .success(summary)
        } catch let error as ConfigurationTransferError {
            return .failure(error)
        } catch {
            return .failure(.credentialReadFailed(error.localizedDescription))
        }
    }

    func makeConfigurationExport(
        includePreferences: Bool = true,
        includeCredentials: Bool,
        passphrase: String?
    ) async -> Result<ConfigurationExportOutput, ConfigurationTransferError> {
        await loadInitialStateIfNeeded()
        let exportedPreferences = includePreferences ? preferences : nil
        do {
            let output = try await transferProcessor.buildExportData(
                shares: shares,
                preferences: exportedPreferences,
                includeCredentials: includeCredentials,
                passphrase: passphrase,
                keychain: keychain
            )
            return .success(output)
        } catch let error as ConfigurationTransferError {
            return .failure(error)
        } catch {
            return .failure(.encodingFailed(error.localizedDescription))
        }
    }

    func exportConfiguration(
        to url: URL,
        includePreferences: Bool = true,
        includeCredentials: Bool,
        passphrase: String?
    ) async -> Result<ConfigurationExportOutput, ConfigurationTransferError> {
        let buildResult = await makeConfigurationExport(
            includePreferences: includePreferences,
            includeCredentials: includeCredentials,
            passphrase: passphrase
        )
        switch buildResult {
        case let .failure(error):
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: error.localizedDescription
            )
            publishSnapshot()
            return .failure(error)

        case let .success(output):
            do {
                try await transferProcessor.writeConfigurationData(output.data, to: url)
            } catch let error as ConfigurationTransferError {
                appendLog(
                    shareName: String(localized: "Configuration"),
                    level: .error,
                    message: error.localizedDescription
                )
                publishSnapshot()
                return .failure(error)
            } catch {
                let wrapped = ConfigurationTransferError.fileWriteFailed(error.localizedDescription)
                appendLog(
                    shareName: String(localized: "Configuration"),
                    level: .error,
                    message: wrapped.localizedDescription
                )
                publishSnapshot()
                return .failure(wrapped)
            }

            let logMessage = includeCredentials
                ? String(localized: "Exported configuration with encrypted credentials")
                : String(localized: "Exported configuration (credentials excluded)")
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .info,
                message: logMessage
            )
            if includeCredentials && output.skippedCredentialCount > 0 {
                appendLog(
                    shareName: String(localized: "Configuration"),
                    level: .warning,
                    message: String(localized: "Skipped \(output.skippedCredentialCount) share(s) with no saved Keychain password.")
                )
            }
            publishSnapshot()
            return .success(output)
        }
    }

    // MARK: - Configuration Import Preview

    func readConfigurationFile(at url: URL) async -> Result<Data, ConfigurationTransferError> {
        do {
            let data = try await transferProcessor.readConfigurationFile(at: url)
            return .success(data)
        } catch let error as ConfigurationTransferError {
            return .failure(error)
        } catch {
            return .failure(.fileReadFailed(error.localizedDescription))
        }
    }

    func previewConfigurationImport(
        data: Data,
        passphrase: String?,
        allowMissingDecryptedCredentials: Bool = false
    ) async -> Result<ConfigurationImportPreview, ConfigurationTransferError> {
        await loadInitialStateIfNeeded()
        let authStatus = await notificationManager.authorizationStatus()
        let currentSSID = await networkMonitor.currentWiFiSSID()

        do {
            let result = try await transferProcessor.buildImportPreview(
                data: data,
                passphrase: passphrase,
                allowMissingDecryptedCredentials: allowMissingDecryptedCredentials,
                existingShares: shares,
                keychain: keychain,
                notificationAuthorizationStatus: authStatus,
                currentWiFiSSID: currentSSID
            )
            if !result.decryptedCredentials.isEmpty {
                pendingDecryptedImportCredentials[result.preview.previewID] = result.decryptedCredentials
            } else {
                pendingDecryptedImportCredentials.removeValue(forKey: result.preview.previewID)
            }
            activeImportPreviewIDs.insert(result.preview.previewID)
            return .success(result.preview)
        } catch let error as ConfigurationTransferError {
            return .failure(error)
        } catch {
            return .failure(.malformedDocument(error.localizedDescription))
        }
    }

    func cancelConfigurationImportPreview(id previewID: UUID) {
        pendingDecryptedImportCredentials.removeValue(forKey: previewID)
        activeImportPreviewIDs.remove(previewID)
    }

    // MARK: - Configuration Import Apply (Transactional)

    func applyConfigurationImport(_ plan: ConfigurationImportPlan) async -> ConfigurationImportResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()

        enum CredentialMutation {
            case save(String)
            case delete
        }

        func failureResult(_ error: ConfigurationTransferError) -> ConfigurationImportResult {
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: error.localizedDescription
            )
            publishSnapshot()
            return ConfigurationImportResult(
                succeeded: false,
                addedCount: 0,
                replacedCount: 0,
                skippedCount: 0,
                removedCount: 0,
                appliedPreferences: false,
                warnings: [],
                error: error
            )
        }

        let decryptedCredentials = pendingDecryptedImportCredentials[plan.previewID] ?? [:]
        guard activeImportPreviewIDs.contains(plan.previewID) else {
            return failureResult(.previewExpired)
        }
        let includedDecisions = plan.decisions.filter(\.isIncluded)
        let skippedCount = plan.decisions.count - includedDecisions.count

        if plan.mode == .replaceAll && includedDecisions.isEmpty {
            return failureResult(
                .validationFailed(
                    String(localized: "Select at least one share when replacing all existing shares.")
                )
            )
        }

        // 1. Revalidate plan against current in-memory shares.
        var targetedExistingIDs: Set<UUID> = []
        for decision in includedDecisions {
            let share = decision.importedShare
            guard !share.normalizedHost.isEmpty,
                  !ShareProtocol.hasInvalidInlinePort(in: share.host),
                  (!share.protocolType.requiresSharePath || !share.normalizedSharePaths.isEmpty),
                  share.isValidConfiguration else {
                return failureResult(
                    .validationFailed(
                        String(localized: "Share “\(share.effectiveDisplayName)” has an invalid configuration.")
                    )
                )
            }

            if let targetID = decision.replaceExistingShareID {
                guard shares.contains(where: { $0.id == targetID }) else {
                    return failureResult(
                        .validationFailed(
                            String(localized: "Existing share “\(share.effectiveDisplayName)” is no longer present to replace.")
                        )
                    )
                }
                guard targetedExistingIDs.insert(targetID).inserted else {
                    return failureResult(
                        .validationFailed(
                            String(localized: "Multiple imported shares cannot replace the same existing share.")
                        )
                    )
                }
            }
        }

        // 2. Build complete final share array and credential mutations.
        // Reserve every existing UUID, including shares removed by replace-all,
        // so a newly imported share can never inherit a removed share's UUID and
        // race its credential deletion.
        var usedIDs: Set<UUID> = Set(shares.map(\.id))

        var replacedByExistingID: [UUID: ShareConfig] = [:]
        var orderedReplaceAllShares: [ShareConfig] = []
        var newSharesToAppend: [ShareConfig] = []
        var replacedPairs: [(previous: ShareConfig, updated: ShareConfig)] = []
        var addedShares: [ShareConfig] = []
        var credentialMutations: [UUID: CredentialMutation] = [:]
        var warnings: [String] = []

        for decision in includedDecisions {
            let imported = decision.importedShare
            let manualPassword = plan.manualCredentials[decision.itemID].flatMap { $0.isEmpty ? nil : $0 }
            let exportedPassword = decryptedCredentials[imported.id].flatMap { $0.isEmpty ? nil : $0 }

            if let targetID = decision.replaceExistingShareID,
               let existing = shares.first(where: { $0.id == targetID }) {
                var updated = imported
                updated.id = existing.id
                replacedByExistingID[existing.id] = updated
                replacedPairs.append((previous: existing, updated: updated))
                if plan.mode == .replaceAll {
                    orderedReplaceAllShares.append(updated)
                }

                if updated.isGuestOrAnonymous {
                    credentialMutations[existing.id] = .delete
                } else if let manualPassword {
                    credentialMutations[existing.id] = .save(manualPassword)
                } else if let exportedPassword {
                    credentialMutations[existing.id] = .save(exportedPassword)
                } else {
                    let existingPassword: String?
                    do {
                        existingPassword = try keychain.loadPassword(for: existing.id)
                    } catch {
                        return failureResult(.credentialReadFailed(error.localizedDescription))
                    }

                    if let existingPassword, !existingPassword.isEmpty {
                        // Reuse existing share's Keychain item under existing.id (no write needed).
                    } else if imported.id != existing.id,
                              !shares.contains(where: { $0.id == imported.id && $0.id != existing.id }) {
                        let importedUUIDPassword: String?
                        do {
                            importedUUIDPassword = try keychain.loadPassword(for: imported.id)
                        } catch {
                            return failureResult(.credentialReadFailed(error.localizedDescription))
                        }
                        if let importedUUIDPassword, !importedUUIDPassword.isEmpty {
                            credentialMutations[existing.id] = .save(importedUUIDPassword)
                        } else if decision.allowWithoutCredentials {
                            warnings.append(
                                String(localized: "“\(updated.effectiveDisplayName)” was imported without a saved password.")
                            )
                        } else {
                            return failureResult(
                                .validationFailed(
                                    String(localized: "Credentials are required for “\(updated.effectiveDisplayName)”.")
                                )
                            )
                        }
                    } else if decision.allowWithoutCredentials {
                        warnings.append(
                            String(localized: "“\(updated.effectiveDisplayName)” was imported without a saved password.")
                        )
                    } else {
                        return failureResult(
                            .validationFailed(
                                String(localized: "Credentials are required for “\(updated.effectiveDisplayName)”.")
                            )
                        )
                    }
                }
            } else {
                let assignedID: UUID
                if usedIDs.contains(imported.id) {
                    assignedID = UUID()
                } else {
                    assignedID = imported.id
                }
                usedIDs.insert(assignedID)

                var newShare = imported
                newShare.id = assignedID
                addedShares.append(newShare)
                if plan.mode == .replaceAll {
                    orderedReplaceAllShares.append(newShare)
                } else {
                    newSharesToAppend.append(newShare)
                }

                if newShare.isGuestOrAnonymous {
                    // Guest shares require no credential.
                } else if let manualPassword {
                    credentialMutations[assignedID] = .save(manualPassword)
                } else if let exportedPassword {
                    credentialMutations[assignedID] = .save(exportedPassword)
                } else {
                    let collidesWithDifferentExistingShare = shares.contains { $0.id == imported.id }
                    var reusedExistingPassword: String?
                    if !collidesWithDifferentExistingShare {
                        do {
                            reusedExistingPassword = try keychain.loadPassword(for: imported.id)
                        } catch {
                            return failureResult(.credentialReadFailed(error.localizedDescription))
                        }
                    }

                    if let reusedExistingPassword, !reusedExistingPassword.isEmpty {
                        if assignedID != imported.id {
                            credentialMutations[assignedID] = .save(reusedExistingPassword)
                        }
                    } else if decision.allowWithoutCredentials {
                        warnings.append(
                            String(localized: "“\(newShare.effectiveDisplayName)” was imported without a saved password.")
                        )
                    } else {
                        return failureResult(
                            .validationFailed(
                                String(localized: "Credentials are required for “\(newShare.effectiveDisplayName)”.")
                            )
                        )
                    }
                }
            }
        }

        let removedShares: [ShareConfig] = (plan.mode == .replaceAll)
            ? shares.filter { replacedByExistingID[$0.id] == nil }
            : []

        for removed in removedShares {
            credentialMutations[removed.id] = .delete
        }

        let finalShares: [ShareConfig]
        if plan.mode == .replaceAll {
            finalShares = orderedReplaceAllShares
        } else {
            finalShares = shares.map { replacedByExistingID[$0.id] ?? $0 } + newSharesToAppend
        }

        guard finalShares.count <= ConfigurationDocument.maxShareCount else {
            return failureResult(
                .tooManyShares(count: finalShares.count, limit: ConfigurationDocument.maxShareCount)
            )
        }

        var seenKeys: Set<String> = []
        for share in finalShares {
            for key in share.destinationKeys {
                guard seenKeys.insert(key).inserted else {
                    return failureResult(
                        .validationFailed(
                            String(localized: "Duplicate destination detected for “\(share.effectiveDisplayName)”.")
                        )
                    )
                }
            }
        }

        // 3. Snapshot any Keychain entries that will be added, changed, or deleted.
        var keychainSnapshot: [UUID: String?] = [:]
        for shareID in credentialMutations.keys {
            do {
                keychainSnapshot[shareID] = try keychain.loadPassword(for: shareID)
            } catch {
                return failureResult(.credentialReadFailed(error.localizedDescription))
            }
        }

        // 4. Write/delete credentials with full rollback on error.
        var mutatedKeychainIDs: [UUID] = []
        func logRollbackFailure(_ error: Error) {
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: String(localized: "Could not roll back a Keychain credential after a failed import: \(error.localizedDescription)")
            )
        }
        func rollbackKeychain() {
            for id in mutatedKeychainIDs {
                if let previous = keychainSnapshot[id] ?? nil, !previous.isEmpty {
                    do {
                        try keychain.savePassword(previous, for: id)
                    } catch {
                        logRollbackFailure(error)
                    }
                } else {
                    do {
                        try keychain.deletePassword(for: id)
                    } catch {
                        logRollbackFailure(error)
                    }
                }
            }
        }

        for (shareID, mutation) in credentialMutations {
            do {
                switch mutation {
                case let .save(password):
                    try keychain.savePassword(password, for: shareID)
                case .delete:
                    try keychain.deletePassword(for: shareID)
                }
                mutatedKeychainIDs.append(shareID)
            } catch {
                rollbackKeychain()
                return failureResult(.credentialWriteFailed(error.localizedDescription))
            }
        }

        // 5. Persist final shares and optional preferences atomically with ConfigStore.
        let previousShares = shares
        do {
            try await configStore.saveShares(finalShares)
        } catch {
            rollbackKeychain()
            return failureResult(.persistenceFailed(error.localizedDescription))
        }

        if let newPreferences = plan.preferencesToApply {
            do {
                try await configStore.savePreferences(newPreferences)
            } catch {
                rollbackKeychain()
                do {
                    try await configStore.saveShares(previousShares)
                } catch {
                    appendLog(
                        shareName: String(localized: "Configuration"),
                        level: .error,
                        message: String(localized: "Could not restore shares after a preferences save failure: \(error.localizedDescription)")
                    )
                }
                return failureResult(.persistenceFailed(error.localizedDescription))
            }
        }

        // 6. Commit in-memory state, clear transient credentials, and collect mounts to unmount.
        pendingDecryptedImportCredentials.removeValue(forKey: plan.previewID)
        activeImportPreviewIDs.remove(plan.previewID)

        var mountPointsToUnmount: [(shareName: String, protocolLabel: String, url: URL)] = []

        for removed in removedShares {
            for url in currentMountPoints(for: removed) {
                mountPointsToUnmount.append((removed.effectiveDisplayName, removed.protocolType.shortBadge, url))
            }
            statuses.removeValue(forKey: removed.id)
            await resetBackoff(for: removed.id)
            manuallyUnmountedShareIDs.remove(removed.id)
            sharesPendingRecoveryAlert.remove(removed.id)
            previouslyConnectedShareIDs.remove(removed.id)
            trackedMountPoints.removeValue(forKey: removed.id)
        }

        for (previous, updated) in replacedPairs {
            await resetBackoff(for: updated.id)
            manuallyUnmountedShareIDs.remove(updated.id)
            sharesPendingRecoveryAlert.remove(updated.id)

            let hostIdentityChanged = previous.protocolType != updated.protocolType
                || previous.normalizedHost
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .lowercased()
                    != updated.normalizedHost
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .lowercased()
                || previous.effectivePort != updated.effectivePort
                || previous.trimmedUsername != updated.trimmedUsername
                || previous.isGuestOrAnonymous != updated.isGuestOrAnonymous

            if hostIdentityChanged {
                for oldMountPoint in currentMountPoints(for: previous) {
                    mountPointsToUnmount.append((updated.effectiveDisplayName, updated.protocolType.shortBadge, oldMountPoint))
                }
                trackedMountPoints.removeValue(forKey: updated.id)
                statuses[updated.id] = .notMounted
            } else {
                let newPathKeys = Set(updated.targetPaths.map(ShareConfig.pathKey(for:)))
                if var existingPerPath = trackedMountPoints[updated.id] {
                    let survivingURLs = Set(
                        newPathKeys.compactMap { existingPerPath[$0]?.standardizedFileURL }
                    )
                    var removedKeys: [String] = []
                    for (key, url) in existingPerPath where !newPathKeys.contains(key) {
                        removedKeys.append(key)
                        let standardized = url.standardizedFileURL
                        if !survivingURLs.contains(standardized) {
                            mountPointsToUnmount.append((updated.effectiveDisplayName, updated.protocolType.shortBadge, standardized))
                        }
                    }
                    for key in removedKeys {
                        existingPerPath.removeValue(forKey: key)
                    }
                    if existingPerPath.isEmpty {
                        trackedMountPoints.removeValue(forKey: updated.id)
                        statuses[updated.id] = .notMounted
                    } else {
                        trackedMountPoints[updated.id] = existingPerPath
                    }
                } else if statuses[updated.id] == nil {
                    statuses[updated.id] = .notMounted
                }
            }
        }

        for added in addedShares {
            statuses[added.id] = .notMounted
            await resetBackoff(for: added.id)
            manuallyUnmountedShareIDs.remove(added.id)
            sharesPendingRecoveryAlert.remove(added.id)
        }

        shares = finalShares

        var appliedPreferences = false
        if let newPreferences = plan.preferencesToApply {
            let intervalChanged = preferences.watchdogInterval != newPreferences.watchdogInterval
            preferences = newPreferences
            appliedPreferences = true
            // Do not prompt for notification authorization as an import side effect.
            await notificationManager.updatePreferences(newPreferences.notifications)
            if lifecycleState == .running, intervalChanged {
                restartWatchdogTimer()
            }
            if newPreferences.notifications.isEnabled {
                let authStatus = await notificationManager.authorizationStatus()
                if !authStatus.allowsDelivery {
                    let warning = String(localized: "Notifications are enabled in imported preferences, but macOS permission still requires approval in System Settings.")
                    warnings.append(warning)
                    appendLog(
                        shareName: String(localized: "Notifications"),
                        level: .warning,
                        message: warning
                    )
                }
            }
        }

        // 7. Best-effort unmount of removed or superseded mount points.
        for item in mountPointsToUnmount {
            let didUnmount = await mounter.unmountVolume(at: item.url, forceOnFailure: false)
            if !didUnmount {
                let warning = String(localized: "Could not unmount \(item.url.path) (volume may be in use).")
                warnings.append(warning)
                appendLog(
                    shareName: item.shareName,
                    protocolLabel: item.protocolLabel,
                    level: .warning,
                    message: warning
                )
            } else {
                appendLog(
                    shareName: item.shareName,
                    protocolLabel: item.protocolLabel,
                    level: .info,
                    message: String(localized: "Unmounted \(item.url.path) during configuration import.")
                )
            }
        }

        let result = ConfigurationImportResult(
            succeeded: true,
            addedCount: addedShares.count,
            replacedCount: replacedPairs.count,
            skippedCount: skippedCount,
            removedCount: removedShares.count,
            appliedPreferences: appliedPreferences,
            warnings: warnings,
            error: nil
        )

        appendLog(
            shareName: String(localized: "Configuration"),
            level: .info,
            message: result.summaryMessage
        )
        publishSnapshot()

        await reconcileAndMount(forceRetry: true)
        return result
    }
}
