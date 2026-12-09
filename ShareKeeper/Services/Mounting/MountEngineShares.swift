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

    private func findDuplicateShare(
        for share: ShareConfig,
        adoptedMountPoint: URL,
        activeVolume: MountedVolumeInfo?
    ) -> ShareConfig? {
        let candidateKeys = Set(share.destinationKeys)
        if let keyMatch = shares.first(where: {
            $0.id != share.id && !Set($0.destinationKeys).isDisjoint(with: candidateKeys)
        }) {
            return keyMatch
        }

        if let trackedMatch = shares.first(where: { existing in
            existing.id != share.id && (trackedMountPoints[existing.id]?.values.contains {
                $0.standardizedFileURL == adoptedMountPoint
            } ?? false)
        }) {
            return trackedMatch
        }

        if let activeVolume,
           let volumeMatch = shares.first(where: { existing in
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
                message: String(localized: "Invalid host or share path for \(share.protocolType.displayName).")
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
                return ConnectionTestResult(
                    success: false,
                    message: String(localized: "Wi-Fi SSID mismatch (required “\(requiredSSID)”, current: \(currentText)).")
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
                message: "\(diagnostic.summary) \(diagnostic.nextStep)"
            )
        }

        if let pathSnapshot = await networkMonitor.currentPathSnapshot() ?? lastNetworkSnapshot,
           !pathSnapshot.isSatisfied {
            let diagnostic = DiagnosticClassifier.classifyLocalNetworkOffline(for: share)
            return ConnectionTestResult(
                success: false,
                message: "\(diagnostic.summary) \(diagnostic.nextStep)"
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
                message: "\(diagnostic.summary) \(diagnostic.nextStep)"
            )
        }

        let previouslyMounted = await mounter.discoverMountedNetworkVolumes()
        let username: String? = share.isGuestOrAnonymous ? nil : share.trimmedUsername
        let secret: String? = share.isGuestOrAnonymous ? nil : password

        var temporaryMountPoints: [URL] = []
        var alreadyMountedPaths: [String] = []
        var failureMessage: String?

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
            return ConnectionTestResult(success: false, message: failureMessage)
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
}
