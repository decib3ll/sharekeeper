import AppKit
import Foundation

extension MountEngine {
    // MARK: - Credentials

    func loadPassword(for shareID: UUID) -> CredentialLoadResult {
        do {
            return CredentialLoadResult(
                password: try keychain.loadPassword(for: shareID) ?? "",
                errorMessage: nil
            )
        } catch {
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
        await loadInitialStateIfNeeded()

        if let duplicate = shares.first(where: {
            $0.id != share.id && $0.destinationKey == share.destinationKey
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

            let connectionIdentityChanged = previous.destinationKey != share.destinationKey
                || previous.trimmedUsername != share.trimmedUsername
                || previous.isGuestOrAnonymous != share.isGuestOrAnonymous

            if connectionIdentityChanged, let oldMountPoint = currentMountPoint(for: previous) {
                // Suppress automatic recovery while the old destination is unmounted.
                manuallyUnmountedShareIDs.insert(share.id)
                let didUnmount = await mounter.unmountVolume(at: oldMountPoint, forceOnFailure: false)
                trackedMountPoints.removeValue(forKey: share.id)
                statuses[share.id] = .notMounted
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: didUnmount ? .info : .warning,
                    message: didUnmount
                        ? String(localized: "Unmounted previous location \(oldMountPoint.path) after the connection settings changed.")
                        : String(localized: "Could not unmount previous location \(oldMountPoint.path); it may still be mounted.")
                )
            } else if statuses[share.id] == nil {
                statuses[share.id] = .notMounted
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
        publishSnapshot()

        await reconcileAndMount(forceRetry: true)
        return .success
    }

    func deleteShare(id shareID: UUID) async -> ShareMutationResult {
        await loadInitialStateIfNeeded()
        guard let existing = shares.first(where: { $0.id == shareID }) else {
            return .success
        }

        let remainingShares = shares.filter { $0.id != shareID }
        if let error = await persistShares(remainingShares) {
            return .persistenceFailure(error)
        }

        let mountPointToUnmount = currentMountPoint(for: existing)
        shares = remainingShares
        statuses.removeValue(forKey: shareID)
        await resetBackoff(for: shareID)
        manuallyUnmountedShareIDs.remove(shareID)
        sharesPendingRecoveryAlert.remove(shareID)
        previouslyConnectedShareIDs.remove(shareID)
        trackedMountPoints.removeValue(forKey: shareID)

        if let mountPointToUnmount {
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
            trackedMountPoints: trackedMountPoints,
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

        if let activeVolume {
            let resolvedMountPoint = activeVolume.url.standardizedFileURL
            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = resolvedMountPoint
            statuses[share.id] = .connected(mountPoint: resolvedMountPoint)

            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .success,
                message: String(localized: "Adopted active mount at \(resolvedMountPoint.path).")
            )
            publishSnapshot()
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
        if let keyMatch = shares.first(where: {
            $0.id != share.id && $0.destinationKey == share.destinationKey
        }) {
            return keyMatch
        }

        if let trackedMatch = shares.first(where: {
            $0.id != share.id && trackedMountPoints[$0.id]?.standardizedFileURL == adoptedMountPoint
        }) {
            return trackedMatch
        }

        if let activeVolume,
           let volumeMatch = shares.first(where: {
               $0.id != share.id
                   && !$0.isServerRoot
                   && mounter.matchingVolume(
                       for: $0,
                       trackedMountPoint: trackedMountPoints[$0.id],
                       among: [activeVolume]
                   ) != nil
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
        guard let mountURL = share.mountURL else {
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
            let currentSSID = networkMonitor.currentWiFiSSID()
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
        let reachable = await networkMonitor.isTCPReachable(
            host: targetHost,
            port: targetPort,
            timeoutSeconds: 2.0
        )
        guard reachable else {
            return ConnectionTestResult(
                success: false,
                message: String(localized: "Server \(targetHost):\(targetPort) (\(share.protocolType.displayName)) is unreachable.")
            )
        }

        let previouslyMounted = await mounter.discoverMountedNetworkVolumes()
        if let existing = mounter.matchingVolume(
            for: share,
            trackedMountPoint: trackedMountPointOverride ?? trackedMountPoints[share.id],
            among: previouslyMounted
        ) {
            let responsive = await mounter.isMountResponsive(at: existing.url, timeoutSeconds: 2.0)
            if responsive {
                return ConnectionTestResult(
                    success: true,
                    message: String(localized: "Reachable and already mounted cleanly at \(existing.url.path).")
                )
            }
            if trackedMountPointOverride != nil {
                return ConnectionTestResult(
                    success: false,
                    message: String(localized: "Server is reachable, but the active mount at \(existing.url.path) did not respond.")
                )
            }
        }

        let username: String? = share.isGuestOrAnonymous ? nil : share.trimmedUsername
        let secret: String? = share.isGuestOrAnonymous ? nil : password
        let outcome = await mounter.mountShare(
            url: mountURL,
            username: username,
            password: secret,
            isGuest: share.isGuestOrAnonymous
        )

        if outcome.status == 0 {
            for tempMount in outcome.mountPoints {
                let wasAlreadyMounted = previouslyMounted.contains {
                    $0.url.standardizedFileURL == tempMount.standardizedFileURL
                }
                // Never unmount a volume that existed before the test; NetFS can
                // return the existing mount point for an already-mounted share.
                if !wasAlreadyMounted {
                    _ = await mounter.unmountVolume(at: tempMount, forceOnFailure: false)
                }
            }
            return ConnectionTestResult(
                success: true,
                message: String(localized: "Reachable on port \(targetPort) and mounted cleanly via \(share.protocolType.displayName).")
            )
        }

        let errorText = mounter.formatMountError(outcome.status, isGuest: share.isGuestOrAnonymous)
        return ConnectionTestResult(
            success: false,
            message: String(localized: "Mount failed: \(errorText)")
        )
    }
}
