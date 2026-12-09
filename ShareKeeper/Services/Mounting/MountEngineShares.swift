import AppKit
import Foundation

extension MountEngine {
    // MARK: - Credentials

    func loadPassword(for shareID: UUID) async -> CredentialLoadResult {
        // Read off the actor so a Keychain approval prompt never freezes the UI's snapshot feed.
        switch await keychain.loadedPassword(for: shareID) {
        case let .success(password):
            return CredentialLoadResult(password: password ?? "", errorMessage: nil)
        case let .failure(error):
            appendLog(
                shareName: String(localized: "Keychain"),
                level: .error,
                message: String(localized: "Could not read the saved password: \(error.localizedDescription)")
            )
            return CredentialLoadResult(
                password: "",
                errorMessage: error.localizedDescription
            )
        }
    }

    // MARK: - Mutations

    func addOrUpdateShare(_ share: ShareConfig, password: String?) async -> ShareMutationResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()

        let candidateKeys = Set(share.destinationKeys)
        if let duplicate = shares.first(where: {
            $0.id != share.id && !Set($0.destinationKeys).isDisjoint(with: candidateKeys)
        }) {
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .warning,
                message: String(localized: "Rejected duplicate destination already used by \(duplicate.effectiveDisplayName).")
            )
            return .duplicate(existingDisplayName: duplicate.effectiveDisplayName)
        }

        if let password {
            do {
                if share.isGuestOrAnonymous || password.isEmpty {
                    try keychain.deletePassword(for: share.id)
                } else {
                    try keychain.savePassword(password, for: share.id)
                }
            } catch {
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .error,
                    message: String(localized: "Keychain save failed: \(error.localizedDescription)")
                )
                return .credentialFailure(error.localizedDescription)
            }
        }

        var updatedShares = shares
        let previous: ShareConfig?
        if let index = updatedShares.firstIndex(where: { $0.id == share.id }) {
            previous = updatedShares[index]
            updatedShares[index] = share
        } else {
            previous = nil
            updatedShares.append(share)
        }

        if let error = await persistShares(updatedShares) {
            return .persistenceFailure(error)
        }

        shares = updatedShares

        if let previous {
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .info,
                message: String(localized: "Updated share configuration.")
            )

            let hostIdentityChanged = previous.protocolType != share.protocolType
                || previous.normalizedHost
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .lowercased()
                    != share.normalizedHost
                    .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .lowercased()
                || previous.effectivePort != share.effectivePort
                || previous.trimmedUsername != share.trimmedUsername
                || previous.isGuestOrAnonymous != share.isGuestOrAnonymous

            if hostIdentityChanged {
                let oldMountPoints = currentMountPoints(for: previous)
                if !oldMountPoints.isEmpty {
                    // Suppress automatic recovery while the old destinations are unmounted.
                    manuallyUnmountedShareIDs.insert(share.id)
                    for oldMountPoint in oldMountPoints {
                        let didUnmount = await mounter.unmountVolume(at: oldMountPoint, forceOnFailure: false)
                        appendLog(
                            shareName: share.effectiveDisplayName,
                            protocolLabel: share.protocolType.shortBadge,
                            level: didUnmount ? .info : .warning,
                            message: didUnmount
                                ? String(localized: "Unmounted previous location \(oldMountPoint.path) after the connection settings changed.")
                                : String(localized: "Could not unmount previous location \(oldMountPoint.path); it may still be mounted.")
                        )
                    }
                    trackedMountPoints.removeValue(forKey: share.id)
                    statuses[share.id] = .notMounted
                } else if statuses[share.id] == nil {
                    statuses[share.id] = .notMounted
                }
            } else {
                // Only share paths may have been added or removed; unmount removed paths
                // without interrupting surviving mounted paths on the same host.
                let newPathKeys = Set(share.targetPaths.map(ShareConfig.pathKey(for:)))
                if var existingPerPath = trackedMountPoints[share.id] {
                    let survivingURLs = Set(
                        newPathKeys
                            .compactMap { existingPerPath[$0]?.standardizedFileURL }
                    )
                    var removedKeys: [String] = []
                    for (key, url) in existingPerPath where !newPathKeys.contains(key) {
                        removedKeys.append(key)
                        let standardized = url.standardizedFileURL
                        guard !survivingURLs.contains(standardized) else { continue }
                        let didUnmount = await mounter.unmountVolume(at: standardized, forceOnFailure: false)
                        appendLog(
                            shareName: share.effectiveDisplayName,
                            protocolLabel: share.protocolType.shortBadge,
                            level: didUnmount ? .info : .warning,
                            message: didUnmount
                                ? String(localized: "Unmounted removed path at \(standardized.path).")
                                : String(localized: "Could not unmount removed path at \(standardized.path); it may still be mounted.")
                        )
                    }
                    for key in removedKeys {
                        existingPerPath.removeValue(forKey: key)
                    }
                    if existingPerPath.isEmpty {
                        trackedMountPoints.removeValue(forKey: share.id)
                        statuses[share.id] = .notMounted
                    } else {
                        trackedMountPoints[share.id] = existingPerPath
                    }
                } else if statuses[share.id] == nil {
                    statuses[share.id] = .notMounted
                }
            }
        } else {
            statuses[share.id] = .notMounted
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .info,
                message: String(localized: "Added new share configuration.")
            )
        }

        await resetBackoff(for: share.id)
        manuallyUnmountedShareIDs.remove(share.id)
        sharesPendingRecoveryAlert.remove(share.id)
        clearDiagnostic(for: share.id)
        if share.isAutoReconnectPaused {
            diagnostics[share.id] = DiagnosticClassifier.pausedDiagnostic(for: share)
        }
        publishSnapshot()

        await reconcileAndMount(forceRetry: true)
        return .success
    }

    func deleteShare(id shareID: UUID) async -> ShareMutationResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()
        guard let existing = shares.first(where: { $0.id == shareID }) else {
            return .success
        }

        let remainingShares = shares.filter { $0.id != shareID }
        if let error = await persistShares(remainingShares) {
            return .persistenceFailure(error)
        }

        let mountPointsToUnmount = currentMountPoints(for: existing)
        shares = remainingShares
        statuses.removeValue(forKey: shareID)
        diagnostics.removeValue(forKey: shareID)
        connectionSummaries.removeValue(forKey: shareID)
        await resetBackoff(for: shareID)
        manuallyUnmountedShareIDs.remove(shareID)
        sharesPendingRecoveryAlert.remove(shareID)
        previouslyConnectedShareIDs.remove(shareID)
        trackedMountPoints.removeValue(forKey: shareID)

        for mountPointToUnmount in mountPointsToUnmount {
            let didUnmount = await mounter.unmountVolume(at: mountPointToUnmount, forceOnFailure: false)
            appendLog(
                shareName: existing.effectiveDisplayName,
                protocolLabel: existing.protocolType.shortBadge,
                level: didUnmount ? .info : .warning,
                message: didUnmount
                    ? String(localized: "Unmounted \(mountPointToUnmount.path) before deleting the share.")
                    : String(localized: "Could not unmount \(mountPointToUnmount.path); the volume may still be mounted.")
            )
        }

        do {
            try keychain.deletePassword(for: shareID)
        } catch {
            appendLog(
                shareName: existing.effectiveDisplayName,
                protocolLabel: existing.protocolType.shortBadge,
                level: .warning,
                message: String(localized: "Could not remove Keychain credential: \(error.localizedDescription)")
            )
        }

        appendLog(
            shareName: existing.effectiveDisplayName,
            protocolLabel: existing.protocolType.shortBadge,
            level: .info,
            message: String(localized: "Deleted share configuration.")
        )
        publishSnapshot()
        return .success
    }

    // MARK: - Adoption

    func discoverActiveMountCandidates() async -> [ActiveMountCandidate] {
        await loadInitialStateIfNeeded()
        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        return ActiveMountInspector.inspect(
            volumes: mountedVolumes,
            existingShares: shares,
            trackedMountPoints: trackedMountPointsSnapshot(),
            mounter: mounter
        )
    }

    func isMountStillActive(at mountPoint: URL, protocolType: ShareProtocol? = nil) async -> Bool {
        let standardizedTarget = mountPoint.standardizedFileURL
        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        return mountedVolumes.contains { volume in
            guard volume.url.standardizedFileURL == standardizedTarget else {
                return false
            }
            if let protocolType {
                return volume.matchesProtocol(protocolType)
            }
            return true
        }
    }

    func adoptShare(
        _ share: ShareConfig,
        password: String?,
        adoptedMountPoint: URL
    ) async -> ShareMutationResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()

        if !share.isGuestOrAnonymous {
            guard let password, !password.isEmpty else {
                return .passwordRequired
            }
        }

        let standardizedMountPoint = adoptedMountPoint.standardizedFileURL
        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        let activeVolume = mountedVolumes.first { volume in
            volume.url.standardizedFileURL == standardizedMountPoint
                && volume.matchesProtocol(share.protocolType)
        }

        if let duplicate = findDuplicateShare(
            for: share,
            adoptedMountPoint: standardizedMountPoint,
            activeVolume: activeVolume
        ) {
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .warning,
                message: String(localized: "Rejected duplicate destination already used by \(duplicate.effectiveDisplayName).")
            )
            return .duplicate(existingDisplayName: duplicate.effectiveDisplayName)
        }

        var didSavePassword = false
        do {
            if share.isGuestOrAnonymous {
                try keychain.deletePassword(for: share.id)
            } else if let password, !password.isEmpty {
                try keychain.savePassword(password, for: share.id)
                didSavePassword = true
            }
        } catch {
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .error,
                message: String(localized: "Keychain save failed: \(error.localizedDescription)")
            )
            return .credentialFailure(error.localizedDescription)
        }

        var updatedShares = shares
        updatedShares.append(share)

        if let error = await persistShares(updatedShares) {
            if didSavePassword {
                try? keychain.deletePassword(for: share.id)
            }
            return .persistenceFailure(error)
        }

        shares = updatedShares
        await resetBackoff(for: share.id)
        manuallyUnmountedShareIDs.remove(share.id)
        sharesPendingRecoveryAlert.remove(share.id)

        let targetPaths = share.targetPaths
        var adoptedPerPath: [String: URL] = [:]
        for (index, path) in targetPaths.enumerated() {
            let key = ShareConfig.pathKey(for: path)
            let trackedOverride: URL? = (index == 0) ? activeVolume?.url : nil
            if let matched = mounter.matchingVolume(
                for: share,
                sharePath: path,
                trackedMountPoint: trackedOverride,
                among: mountedVolumes
            ) {
                adoptedPerPath[key] = matched.url.standardizedFileURL
            }
        }
        if adoptedPerPath.isEmpty, let activeVolume {
            let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
            adoptedPerPath[primaryKey] = activeVolume.url.standardizedFileURL
        }

        if !adoptedPerPath.isEmpty {
            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = adoptedPerPath

            for path in targetPaths {
                let key = ShareConfig.pathKey(for: path)
                if let resolved = adoptedPerPath[key] {
                    appendLog(
                        shareName: share.effectiveDisplayName,
                        protocolLabel: share.protocolType.shortBadge,
                        level: .success,
                        message: String(localized: "Adopted active mount at \(resolved.path)."),
                        shareID: share.id,
                        category: .connection
                    )
                }
            }

            if adoptedPerPath.count == targetPaths.count {
                let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
                let primaryMountPoint = adoptedPerPath[primaryKey] ?? adoptedPerPath.values.first ?? standardizedMountPoint
                statuses[share.id] = .connected(mountPoint: primaryMountPoint)
                recordConnectionSuccess(for: share)
                publishSnapshot()
                return .success
            }

            // Additional paths were added to the share beyond the already-mounted ones.
            statuses[share.id] = .notMounted
            publishSnapshot()
            await reconcileAndMount(forceRetry: true)
            return .success
        }

        trackedMountPoints.removeValue(forKey: share.id)
        statuses[share.id] = .notMounted
        appendLog(
            shareName: share.effectiveDisplayName,
            protocolLabel: share.protocolType.shortBadge,
            level: .info,
            message: String(localized: "Adopted share configuration; previous mount at \(standardizedMountPoint.path) is no longer active and will be reconnected.")
        )
        publishSnapshot()

        await reconcileAndMount(forceRetry: true)
        return .success
    }

    // MARK: - Configuration Assistant Batch Add

    /// Tests must already have run on each entry before calling. Serializes the commit phase
    /// through `ReconciliationGate.runExclusive` so batch additions cannot race an active
    /// reconciliation pass, then reconciles newly added active shares once outside the gate.
    func addBatchAssistantShares(_ entries: [AssistantBatchEntry]) async -> AssistantBatchAddResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()

        guard !entries.isEmpty else {
            return AssistantBatchAddResult(outcomes: [])
        }

        let (result, shouldReconcile) = await reconciliationGate.runExclusive {
            await self.performBatchAssistantCommit(entries)
        }

        if shouldReconcile {
            await reconcileAndMount(forceRetry: true)
        }
        return result
    }

    private func performBatchAssistantCommit(
        _ entries: [AssistantBatchEntry]
    ) async -> (result: AssistantBatchAddResult, shouldReconcile: Bool) {
        let mountedVolumes = entries.contains(where: { $0.adoptedMountPoint != nil })
            ? await mounter.discoverMountedNetworkVolumes()
            : []

        var updatedShares = shares
        var outcomesByIndex: [Int: AssistantBatchItemOutcome] = [:]
        var stagedAdditions: [(
            index: Int,
            entry: AssistantBatchEntry,
            share: ShareConfig,
            activeVolume: MountedVolumeInfo?
        )] = []
        var savedPasswordShareIDs: [UUID] = []

        for (index, entry) in entries.enumerated() {
            let standardizedMountPoint = entry.adoptedMountPoint?.standardizedFileURL
            let activeVolume: MountedVolumeInfo? = standardizedMountPoint.flatMap { mountPoint in
                mountedVolumes.first { volume in
                    volume.url.standardizedFileURL == mountPoint
                        && volume.matchesProtocol(entry.share.protocolType)
                }
            }

            if let duplicate = findDuplicateShare(
                for: entry.share,
                adoptedMountPoint: standardizedMountPoint,
                activeVolume: activeVolume,
                among: updatedShares
            ) {
                appendLog(
                    shareName: entry.share.effectiveDisplayName,
                    protocolLabel: entry.share.protocolType.shortBadge,
                    level: .warning,
                    message: String(localized: "Rejected duplicate destination already used by \(duplicate.effectiveDisplayName).")
                )
                outcomesByIndex[index] = AssistantBatchItemOutcome(
                    id: entry.share.id,
                    share: entry.share,
                    disposition: .skippedDuplicate(existingDisplayName: duplicate.effectiveDisplayName)
                )
                continue
            }

            var shareToPersist = entry.share
            if !entry.testResult.success {
                shareToPersist.isAutoReconnectPaused = true
            }

            do {
                if shareToPersist.isGuestOrAnonymous {
                    try keychain.deletePassword(for: shareToPersist.id)
                } else if let password = entry.password, !password.isEmpty {
                    try keychain.savePassword(password, for: shareToPersist.id)
                    savedPasswordShareIDs.append(shareToPersist.id)
                }
            } catch {
                appendLog(
                    shareName: shareToPersist.effectiveDisplayName,
                    protocolLabel: shareToPersist.protocolType.shortBadge,
                    level: .error,
                    message: String(localized: "Keychain save failed: \(error.localizedDescription)")
                )
                outcomesByIndex[index] = AssistantBatchItemOutcome(
                    id: shareToPersist.id,
                    share: shareToPersist,
                    disposition: .failed(message: error.localizedDescription)
                )
                continue
            }

            updatedShares.append(shareToPersist)
            stagedAdditions.append((
                index: index,
                entry: entry,
                share: shareToPersist,
                activeVolume: activeVolume
            ))
        }

        guard !stagedAdditions.isEmpty else {
            let orderedOutcomes = entries.indices.compactMap { outcomesByIndex[$0] }
            return (AssistantBatchAddResult(outcomes: orderedOutcomes), false)
        }

        if let error = await persistShares(updatedShares) {
            for shareID in savedPasswordShareIDs {
                try? keychain.deletePassword(for: shareID)
            }
            for staged in stagedAdditions {
                outcomesByIndex[staged.index] = AssistantBatchItemOutcome(
                    id: staged.share.id,
                    share: staged.share,
                    disposition: .failed(message: error)
                )
            }
            let orderedOutcomes = entries.indices.compactMap { outcomesByIndex[$0] }
            return (AssistantBatchAddResult(outcomes: orderedOutcomes), false)
        }

        shares = updatedShares
        var needsReconciliation = false

        for staged in stagedAdditions {
            let share = staged.share
            await resetBackoff(for: share.id)
            manuallyUnmountedShareIDs.remove(share.id)
            sharesPendingRecoveryAlert.remove(share.id)

            if !staged.entry.testResult.success {
                statuses[share.id] = .notMounted
                let safeDiagnostic = DiagnosticRedactor.redact(
                    Self.resolvedBatchFailureDiagnostic(for: share, testResult: staged.entry.testResult)
                )
                recordDiagnostic(
                    safeDiagnostic,
                    for: share,
                    logLevel: .warning,
                    logMessage: String(localized: "Added paused after connection test failed: \(safeDiagnostic.summary)"),
                    forceLog: true
                )
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .info,
                    message: String(localized: "Added share paused for automatic reconnect."),
                    shareID: share.id,
                    category: .configuration
                )
                let summaryReason = safeDiagnostic.summary.isEmpty
                    ? safeDiagnostic.stage.defaultSummary
                    : safeDiagnostic.summary
                outcomesByIndex[staged.index] = AssistantBatchItemOutcome(
                    id: share.id,
                    share: share,
                    disposition: .addedPaused(stage: safeDiagnostic.stage, reason: summaryReason)
                )
            } else if let adoptedMountPoint = staged.entry.adoptedMountPoint {
                let standardizedMountPoint = adoptedMountPoint.standardizedFileURL
                let targetPaths = share.targetPaths
                var adoptedPerPath: [String: URL] = [:]
                for (pathIndex, path) in targetPaths.enumerated() {
                    let key = ShareConfig.pathKey(for: path)
                    let trackedOverride: URL? = (pathIndex == 0) ? staged.activeVolume?.url : nil
                    if let matched = mounter.matchingVolume(
                        for: share,
                        sharePath: path,
                        trackedMountPoint: trackedOverride,
                        among: mountedVolumes
                    ) {
                        adoptedPerPath[key] = matched.url.standardizedFileURL
                    }
                }
                if adoptedPerPath.isEmpty, let activeVolume = staged.activeVolume {
                    let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
                    adoptedPerPath[primaryKey] = activeVolume.url.standardizedFileURL
                }

                if !adoptedPerPath.isEmpty {
                    previouslyConnectedShareIDs.insert(share.id)
                    trackedMountPoints[share.id] = adoptedPerPath

                    for path in targetPaths {
                        let key = ShareConfig.pathKey(for: path)
                        if let resolved = adoptedPerPath[key] {
                            appendLog(
                                shareName: share.effectiveDisplayName,
                                protocolLabel: share.protocolType.shortBadge,
                                level: .success,
                                message: String(localized: "Adopted active mount at \(resolved.path)."),
                                shareID: share.id,
                                category: .connection
                            )
                        }
                    }

                    if adoptedPerPath.count == targetPaths.count {
                        let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
                        let primaryMountPoint = adoptedPerPath[primaryKey] ?? adoptedPerPath.values.first ?? standardizedMountPoint
                        statuses[share.id] = .connected(mountPoint: primaryMountPoint)
                        recordConnectionSuccess(for: share)
                    } else {
                        statuses[share.id] = .notMounted
                        needsReconciliation = true
                    }
                } else {
                    trackedMountPoints.removeValue(forKey: share.id)
                    statuses[share.id] = .notMounted
                    clearDiagnostic(for: share.id)
                    appendLog(
                        shareName: share.effectiveDisplayName,
                        protocolLabel: share.protocolType.shortBadge,
                        level: .info,
                        message: String(localized: "Adopted share configuration; previous mount at \(standardizedMountPoint.path) is no longer active and will be reconnected."),
                        shareID: share.id,
                        category: .configuration
                    )
                    needsReconciliation = true
                }

                outcomesByIndex[staged.index] = AssistantBatchItemOutcome(
                    id: share.id,
                    share: share,
                    disposition: .addedActive
                )
            } else {
                statuses[share.id] = .notMounted
                clearDiagnostic(for: share.id)
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .info,
                    message: String(localized: "Added new share configuration."),
                    shareID: share.id,
                    category: .configuration
                )
                needsReconciliation = true
                outcomesByIndex[staged.index] = AssistantBatchItemOutcome(
                    id: share.id,
                    share: share,
                    disposition: .addedActive
                )
            }
        }

        publishSnapshot()
        let orderedOutcomes = entries.indices.compactMap { outcomesByIndex[$0] }
        return (AssistantBatchAddResult(outcomes: orderedOutcomes), needsReconciliation)
    }

    private static func resolvedBatchFailureDiagnostic(
        for share: ShareConfig,
        testResult: ConnectionTestResult
    ) -> ConnectionDiagnostic {
        if let diagnostic = testResult.diagnostic {
            if diagnostic.shareID == share.id {
                return diagnostic
            }
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: diagnostic.timestamp,
                stage: diagnostic.stage,
                statusCode: diagnostic.statusCode,
                summary: diagnostic.summary,
                nextStep: diagnostic.nextStep,
                isTransient: diagnostic.isTransient
            )
        }
        let stage = testResult.failureStage ?? .unknown
        let summary = testResult.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return ConnectionDiagnostic(
            shareID: share.id,
            stage: stage,
            summary: summary.isEmpty ? stage.defaultSummary : summary,
            nextStep: stage.defaultNextStep,
            isTransient: stage != .configuration
                && stage != .authentication
                && stage != .authorization
                && stage != .sharePath
                && stage != .protocolSupport
        )
    }

    private func findDuplicateShare(
        for share: ShareConfig,
        adoptedMountPoint: URL?,
        activeVolume: MountedVolumeInfo?,
        among candidateShares: [ShareConfig]? = nil
    ) -> ShareConfig? {
        let pool = candidateShares ?? shares
        let candidateKeys = Set(share.destinationKeys)
        if let keyMatch = pool.first(where: {
            $0.id != share.id && !Set($0.destinationKeys).isDisjoint(with: candidateKeys)
        }) {
            return keyMatch
        }

        if let adoptedMountPoint,
           let trackedMatch = pool.first(where: { existing in
               existing.id != share.id && (trackedMountPoints[existing.id]?.values.contains {
                   $0.standardizedFileURL == adoptedMountPoint
               } ?? false)
           }) {
            return trackedMatch
        }

        if let activeVolume,
           let volumeMatch = pool.first(where: { existing in
               existing.id != share.id
                   && !existing.isServerRoot
                   && existing.normalizedSharePaths.contains { path in
                       let key = ShareConfig.pathKey(for: path)
                       return mounter.matchingVolume(
                           for: existing,
                           sharePath: path,
                           trackedMountPoint: trackedMountPoints[existing.id]?[key],
                           among: [activeVolume]
                       ) != nil
                   }
           }) {
            return volumeMatch
        }

        return nil
    }

    // MARK: - Connection Testing

    func testConnection(
        for share: ShareConfig,
        password: String,
        trackedMountPointOverride: URL? = nil
    ) async -> ConnectionTestResult {
        let targetPaths = share.targetPaths
        let mountURLs = share.mountURLs
        guard !mountURLs.isEmpty, mountURLs.count == targetPaths.count else {
            return ConnectionTestResult(
                success: false,
                message: String(localized: "Invalid host or share path for \(share.protocolType.displayName)."),
                failureStage: .configuration,
                diagnostic: DiagnosticClassifier.classifyConfigurationFailure(for: share)
            )
        }

        guard !inFlightShareIDs.contains(share.id) else {
            return ConnectionTestResult(
                success: false,
                message: String(localized: "A mount operation is already in progress for this share. Try again in a moment.")
            )
        }
        inFlightShareIDs.insert(share.id)
        defer {
            inFlightShareIDs.remove(share.id)
        }

        if let requiredSSID = share.trimmedWiFiSSID {
            let currentSSID = await networkMonitor.currentWiFiSSID()
            if currentSSID != requiredSSID {
                let currentText = currentSSID ?? String(localized: "Unavailable / Different Network")
                let diagnostic = DiagnosticClassifier.classifyWiFiFilterMismatch(
                    for: share,
                    requiredSSID: requiredSSID,
                    currentSSID: currentSSID
                )
                return ConnectionTestResult(
                    success: false,
                    message: String(localized: "Wi-Fi SSID mismatch (required “\(requiredSSID)”, current: \(currentText))."),
                    failureStage: .wifiFilter,
                    diagnostic: diagnostic
                )
            }
        }

        let targetHost = share.normalizedHost
        let targetPort = share.effectivePort
        let dnsOutcome = await networkMonitor.resolveHost(targetHost, timeoutSeconds: 2.0)
        guard dnsOutcome.isResolved else {
            let diagnostic = DiagnosticClassifier.classifyDNSFailure(dnsOutcome, for: share)
            return ConnectionTestResult(
                success: false,
                message: "\(diagnostic.summary) \(diagnostic.nextStep)",
                failureStage: diagnostic.stage,
                diagnostic: diagnostic
            )
        }

        if let pathSnapshot = await networkMonitor.currentPathSnapshot() ?? lastNetworkSnapshot,
           !pathSnapshot.isSatisfied {
            let diagnostic = DiagnosticClassifier.classifyLocalNetworkOffline(for: share)
            return ConnectionTestResult(
                success: false,
                message: "\(diagnostic.summary) \(diagnostic.nextStep)",
                failureStage: diagnostic.stage,
                diagnostic: diagnostic
            )
        }

        let reachable = await networkMonitor.isTCPReachable(
            host: targetHost,
            port: targetPort,
            timeoutSeconds: 2.0
        )
        guard reachable else {
            let diagnostic = DiagnosticClassifier.classifyHostUnreachable(for: share)
            return ConnectionTestResult(
                success: false,
                message: "\(diagnostic.summary) \(diagnostic.nextStep)",
                failureStage: diagnostic.stage,
                diagnostic: diagnostic
            )
        }

        let previouslyMounted = await mounter.discoverMountedNetworkVolumes()
        let username: String? = share.isGuestOrAnonymous ? nil : share.trimmedUsername
        let secret: String? = share.isGuestOrAnonymous ? nil : password

        var temporaryMountPoints: [URL] = []
        var alreadyMountedPaths: [String] = []
        var failureMessage: String?
        var failureStage: ConnectionFailureStage?
        var failureDiagnostic: ConnectionDiagnostic?

        for (index, path) in targetPaths.enumerated() {
            let key = ShareConfig.pathKey(for: path)
            let trackedOverride = trackedMountPoints[share.id]?[key]
                ?? (index == 0 ? trackedMountPointOverride : nil)

            if let existing = mounter.matchingVolume(
                for: share,
                sharePath: path,
                trackedMountPoint: trackedOverride,
                among: previouslyMounted
            ) {
                let responsive = await mounter.isMountResponsive(at: existing.url, timeoutSeconds: 2.0)
                if responsive {
                    alreadyMountedPaths.append(existing.url.path)
                    continue
                }
                if trackedMountPointOverride != nil || trackedMountPoints[share.id]?[key] != nil {
                    failureStage = .unknown
                    failureDiagnostic = ConnectionDiagnostic(
                        shareID: share.id,
                        stage: .unknown,
                        summary: String(localized: "Server is reachable, but the active mount at \(existing.url.path) did not respond."),
                        nextStep: ConnectionFailureStage.unknown.defaultNextStep,
                        isTransient: true
                    )
                    failureMessage = String(localized: "Server is reachable, but the active mount at \(existing.url.path) did not respond.")
                    break
                }
            }

            let mountURL = mountURLs[index]
            let outcome = await mounter.mountShare(
                url: mountURL,
                username: username,
                password: secret,
                isGuest: share.isGuestOrAnonymous
            )

            if NetFSStatus.isCancellation(outcome.status) {
                failureStage = .cancelled
                failureDiagnostic = DiagnosticClassifier.classifyNetFSFailure(
                    status: outcome.status,
                    isGuest: share.isGuestOrAnonymous,
                    formattedMessage: ConnectionFailureStage.cancelled.defaultSummary,
                    share: share,
                    targetPath: path
                )
                failureMessage = String(localized: "Connection test was canceled.")
                break
            }

            if outcome.status == 0 {
                for tempMount in outcome.mountPoints {
                    let standardized = tempMount.standardizedFileURL
                    let wasAlreadyMounted = previouslyMounted.contains {
                        $0.url.standardizedFileURL == standardized
                    } || temporaryMountPoints.contains(standardized)
                    if !wasAlreadyMounted {
                        temporaryMountPoints.append(standardized)
                    }
                }
            } else {
                let errorText = mounter.formatMountError(outcome.status, isGuest: share.isGuestOrAnonymous)
                let diagnostic = DiagnosticClassifier.classifyNetFSFailure(
                    status: outcome.status,
                    isGuest: share.isGuestOrAnonymous,
                    formattedMessage: errorText,
                    share: share,
                    targetPath: path
                )
                failureStage = diagnostic.stage
                failureDiagnostic = diagnostic
                if targetPaths.count > 1 && !path.isEmpty {
                    failureMessage = String(localized: "Mount failed for “\(path)”: \(errorText). \(diagnostic.nextStep)")
                } else {
                    failureMessage = String(localized: "Mount failed: \(errorText). \(diagnostic.nextStep)")
                }
                break
            }
        }

        // Never unmount a volume that existed before the test; NetFS can
        // return the existing mount point for an already-mounted share.
        for tempMount in temporaryMountPoints {
            _ = await mounter.unmountVolume(at: tempMount, forceOnFailure: false)
        }

        if let failureMessage {
            return ConnectionTestResult(
                success: false,
                message: failureMessage,
                failureStage: failureStage,
                diagnostic: failureDiagnostic
            )
        }

        if targetPaths.count == 1 {
            if let existingPath = alreadyMountedPaths.first {
                return ConnectionTestResult(
                    success: true,
                    message: String(localized: "Reachable and already mounted cleanly at \(existingPath).")
                )
            }
            return ConnectionTestResult(
                success: true,
                message: String(localized: "Reachable on port \(targetPort) and mounted cleanly via \(share.protocolType.displayName).")
            )
        }

        return ConnectionTestResult(
            success: true,
            message: String(localized: "Reachable on port \(targetPort) and verified all \(targetPaths.count) paths cleanly via \(share.protocolType.displayName).")
        )
    }

    // MARK: - Discovery Share Path Enumeration

    /// Probes a discovered SMB server using its server-only URL (`smb://host/`) so macOS NetFS
    /// opens the native share picker, captures the user-selected share path(s), and unmounts any
    /// temporary mount created solely for the picker probe.
    func enumerateSMBSharePaths(
        for server: DiscoveredServer,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> SMBShareEnumerationResult {
        guard server.protocolType == .smb,
              let serverURL = server.protocolType.buildMountURL(
                host: server.host,
                port: server.effectivePort,
                sharePath: ""
              ) else {
            return .failure(
                stage: .configuration,
                message: String(localized: "Could not build an SMB server URL for \(server.host).")
            )
        }

        let syntheticShare = ShareConfig(
            displayName: server.displayTitle,
            protocolType: .smb,
            host: server.host,
            portOverride: server.portOverride,
            sharePath: "",
            username: username ?? "",
            isGuestOrAnonymous: isGuest
        )

        let targetHost = syntheticShare.normalizedHost
        let dnsOutcome = await networkMonitor.resolveHost(targetHost, timeoutSeconds: 2.0)
        guard dnsOutcome.isResolved else {
            let diagnostic = DiagnosticClassifier.classifyDNSFailure(dnsOutcome, for: syntheticShare)
            return .failure(stage: diagnostic.stage, message: "\(diagnostic.summary) \(diagnostic.nextStep)")
        }

        if let pathSnapshot = await networkMonitor.currentPathSnapshot() ?? lastNetworkSnapshot,
           !pathSnapshot.isSatisfied {
            let diagnostic = DiagnosticClassifier.classifyLocalNetworkOffline(for: syntheticShare)
            return .failure(stage: diagnostic.stage, message: "\(diagnostic.summary) \(diagnostic.nextStep)")
        }

        let reachable = await networkMonitor.isTCPReachable(
            host: targetHost,
            port: syntheticShare.effectivePort,
            timeoutSeconds: 2.0
        )
        guard reachable else {
            let diagnostic = DiagnosticClassifier.classifyHostUnreachable(for: syntheticShare)
            return .failure(stage: diagnostic.stage, message: "\(diagnostic.summary) \(diagnostic.nextStep)")
        }

        let previouslyMounted = await mounter.discoverMountedNetworkVolumes()
        let cleanedUser = isGuest ? nil : username?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedUser = cleanedUser.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedPassword: String? = (isGuest || resolvedUser == nil && (password?.isEmpty ?? true)) ? nil : password

        let outcome = await mounter.mountShare(
            url: serverURL,
            username: resolvedUser,
            password: resolvedPassword,
            isGuest: isGuest
        )

        if NetFSStatus.isCancellation(outcome.status) {
            return .cancelled
        }

        guard outcome.status == 0 else {
            let errorText = mounter.formatMountError(outcome.status, isGuest: isGuest)
            let diagnostic = DiagnosticClassifier.classifyNetFSFailure(
                status: outcome.status,
                isGuest: isGuest,
                formattedMessage: errorText,
                share: syntheticShare,
                targetPath: ""
            )
            return .failure(
                stage: diagnostic.stage,
                message: "\(errorText). \(diagnostic.nextStep)"
            )
        }

        let afterMounted = await mounter.discoverMountedNetworkVolumes()
        let previousURLs = Set(previouslyMounted.map { $0.url.standardizedFileURL })
        var extractedPaths: [String] = []
        var temporaryMountPoints: [URL] = []

        for rawMountPoint in outcome.mountPoints {
            let standardized = rawMountPoint.standardizedFileURL
            if !previousURLs.contains(standardized), !temporaryMountPoints.contains(standardized) {
                temporaryMountPoints.append(standardized)
            }
            let volume = afterMounted.first { $0.url.standardizedFileURL == standardized }
            if let extracted = Self.extractSMBSharePath(from: volume, mountPoint: standardized) {
                extractedPaths.append(extracted)
            }
        }

        for tempMount in temporaryMountPoints {
            _ = await mounter.unmountVolume(at: tempMount, forceOnFailure: false)
        }

        let normalizedPaths = DiscoveryKey.normalizePathHints(extractedPaths)
        guard !normalizedPaths.isEmpty else {
            return .failure(
                stage: .sharePath,
                message: String(localized: "No SMB share path was returned by the share picker. Enter the share name manually.")
            )
        }

        return .paths(normalizedPaths)
    }

    private static func extractSMBSharePath(from volume: MountedVolumeInfo?, mountPoint: URL) -> String? {
        if let remountPath = volume?.remountURL?.path {
            let clean = ShareProtocol.normalizeSharePathInput(remountPath)
            if !clean.isEmpty {
                return clean
            }
        }
        if let fromLocation = volume?.mountFromLocation {
            let trimmed = fromLocation.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("://"), let url = URL(string: trimmed) {
                let clean = ShareProtocol.normalizeSharePathInput(url.path)
                if !clean.isEmpty {
                    return clean
                }
            } else if trimmed.hasPrefix("//") {
                let withoutSlashes = trimmed.dropFirst(2)
                if let slashIndex = withoutSlashes.firstIndex(of: "/") {
                    let rawPath = String(withoutSlashes[withoutSlashes.index(after: slashIndex)...])
                    let decoded = rawPath.removingPercentEncoding ?? rawPath
                    let clean = ShareProtocol.normalizeSharePathInput(decoded)
                    if !clean.isEmpty {
                        return clean
                    }
                }
            }
        }
        if let volumeName = volume?.volumeName {
            let clean = ShareProtocol.normalizeSharePathInput(volumeName)
            if !clean.isEmpty {
                return clean
            }
        }
        let fallback = ShareProtocol.normalizeSharePathInput(mountPoint.lastPathComponent)
        return fallback.isEmpty ? nil : fallback
    }
}
