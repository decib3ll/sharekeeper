import AppKit
import Foundation

extension MountEngine {
    // MARK: - Reconciliation

    func reconcileAndMount(forceRetry: Bool) async {
        guard !shares.isEmpty else { return }
        isCheckingAll = true
        publishSnapshot()

        await reconciliationGate.run(forceRetry: forceRetry) { [weak self] force in
            guard let self else { return }
            await self.performReconciliation(forceRetry: force)
        }

        isCheckingAll = false
        publishSnapshot()
    }

    func performReconciliation(forceRetry: Bool) async {
        guard !shares.isEmpty else { return }

        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        let sharesToCheck = shares
        for share in sharesToCheck {
            guard shares.contains(where: { $0.id == share.id }) else { continue }
            await ensureMounted(share: share, mountedVolumes: mountedVolumes, forceRetry: forceRetry)
        }
    }

    func ensureMounted(
        share: ShareConfig,
        mountedVolumes: [MountedVolumeInfo],
        forceRetry: Bool
    ) async {
        guard shares.contains(where: { $0.id == share.id }),
              !inFlightShareIDs.contains(share.id) else {
            return
        }
        inFlightShareIDs.insert(share.id)
        defer {
            inFlightShareIDs.remove(share.id)
            publishSnapshot()
        }

        // Verify mounted state and non-blocking health even for manually unmounted shares.
        if let mounted = mounter.matchingVolume(
            for: share,
            trackedMountPoint: trackedMountPoints[share.id],
            among: mountedVolumes
        ) {
            let isResponsive = await mounter.isMountResponsive(at: mounted.url, timeoutSeconds: 2.0)
            guard shares.contains(where: { $0.id == share.id }) else { return }

            if isResponsive {
                manuallyUnmountedShareIDs.remove(share.id)
                previouslyConnectedShareIDs.insert(share.id)
                trackedMountPoints[share.id] = mounted.url

                let wasAlreadyConnected = statuses[share.id]?.isConnected ?? false
                statuses[share.id] = .connected(mountPoint: mounted.url)
                await resetBackoff(for: share.id)

                if !wasAlreadyConnected {
                    appendLog(
                        shareName: share.effectiveDisplayName,
                        protocolLabel: share.protocolType.shortBadge,
                        level: .success,
                        message: String(localized: "Mounted at \(mounted.url.path).")
                    )
                    if sharesPendingRecoveryAlert.remove(share.id) != nil {
                        await notificationManager.notify(
                            share: share,
                            event: .recovered(mountPointName: mounted.url.lastPathComponent)
                        )
                    }
                }
                return
            }

            // Stale mount detected: force-unmount and transparently recover.
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .warning,
                message: String(localized: "Stale mount at \(mounted.url.path) failed responsiveness check; forcing unmount.")
            )
            _ = await mounter.unmountVolume(at: mounted.url, forceOnFailure: true)
            trackedMountPoints.removeValue(forKey: share.id)
            statuses[share.id] = .disconnected(lastError: String(localized: "Stale mount"))
            sharesPendingRecoveryAlert.insert(share.id)

            await notificationManager.notify(
                share: share,
                event: .unexpectedDisconnect(reason: String(localized: "Stale mount failed responsiveness check and was reset."))
            )
        } else {
            trackedMountPoints.removeValue(forKey: share.id)
        }

        guard !manuallyUnmountedShareIDs.contains(share.id) else {
            statuses[share.id] = .disconnected(lastError: nil)
            return
        }

        guard let mountURL = share.mountURL else {
            statuses[share.id] = .error(String(localized: "Invalid configuration"))
            return
        }

        if let requiredSSID = share.trimmedWiFiSSID {
            let currentSSID = networkMonitor.currentWiFiSSID()
            if currentSSID != requiredSSID {
                statuses[share.id] = .waitingForWiFi(requiredSSID: requiredSSID)
                return
            }
        }

        if !forceRetry, await retryScheduler.shouldWait(for: share.id) {
            return
        }

        statuses[share.id] = .connecting
        publishSnapshot()

        let reachable = await networkMonitor.isTCPReachable(
            host: share.normalizedHost,
            port: share.effectivePort,
            timeoutSeconds: 2.0
        )
        guard shares.contains(where: { $0.id == share.id }),
              !manuallyUnmountedShareIDs.contains(share.id) else {
            return
        }

        guard reachable else {
            await scheduleFailureBackoff(
                for: share,
                status: .unreachable,
                reason: String(localized: "Server \(share.normalizedHost):\(share.effectivePort) unreachable.")
            )
            return
        }

        let username: String?
        let password: String?
        if share.isGuestOrAnonymous {
            username = nil
            password = nil
        } else {
            username = share.trimmedUsername
            do {
                password = try keychain.loadPassword(for: share.id)
            } catch {
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .error,
                    message: String(localized: "Keychain read failed: \(error.localizedDescription)")
                )
                password = nil
            }
        }

        let outcome = await mounter.mountShare(
            url: mountURL,
            username: username,
            password: password,
            isGuest: share.isGuestOrAnonymous
        )
        let shareStillExists = shares.contains(where: { $0.id == share.id })
        guard shareStillExists, !manuallyUnmountedShareIDs.contains(share.id) else {
            // The user deleted or unmounted while NetFS was mounting. Clean up the
            // newly created mount rather than leaving an untracked volume behind.
            if outcome.status == 0 {
                for mountPoint in outcome.mountPoints {
                    _ = await mounter.unmountVolume(at: mountPoint, forceOnFailure: false)
                }
            }
            return
        }

        if outcome.status == 0 {
            let refreshedVolumes = await mounter.discoverMountedNetworkVolumes()
            let resolvedURL = outcome.mountPoints.first
                ?? mounter.matchingVolume(for: share, trackedMountPoint: nil, among: refreshedVolumes)?.url
                ?? URL(fileURLWithPath: "/Volumes/\(share.terminalShareSegment.isEmpty ? share.effectiveDisplayName : share.terminalShareSegment)")

            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = resolvedURL
            statuses[share.id] = .connected(mountPoint: resolvedURL)
            await resetBackoff(for: share.id)
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .success,
                message: String(localized: "Mounted successfully at \(resolvedURL.path).")
            )
            if sharesPendingRecoveryAlert.remove(share.id) != nil {
                await notificationManager.notify(
                    share: share,
                    event: .recovered(mountPointName: resolvedURL.lastPathComponent)
                )
            }
        } else {
            let errorText = mounter.formatMountError(outcome.status, isGuest: share.isGuestOrAnonymous)
            await scheduleFailureBackoff(
                for: share,
                status: .error(errorText),
                reason: errorText
            )
        }
    }

    // MARK: - Backoff

    func scheduleFailureBackoff(
        for share: ShareConfig,
        status: MountStatus,
        reason: String
    ) async {
        let record = await retryScheduler.recordFailure(for: share.id)

        // Only a share that was previously mounted can meaningfully "recover".
        if previouslyConnectedShareIDs.contains(share.id) {
            sharesPendingRecoveryAlert.insert(share.id)
        }

        statuses[share.id] = status
        appendLog(
            shareName: share.effectiveDisplayName,
            protocolLabel: share.protocolType.shortBadge,
            level: .error,
            message: String(localized: "\(reason) Retrying in \(Int(record.delay))s (attempt \(record.attempt)).")
        )

        let shareID = share.id
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(record.delay))
            guard !Task.isCancelled, let self else { return }
            await self.mountShare(id: shareID, forceRetry: false)
        }
        await retryScheduler.setRetryTask(task, for: share.id)

        if record.consecutiveFailures >= Self.persistentFailureThreshold {
            await notificationManager.notify(
                share: share,
                event: .persistentFailure(
                    consecutiveFailures: record.consecutiveFailures,
                    lastError: reason
                )
            )
        }
    }

    func resetBackoff(for shareID: UUID) async {
        await retryScheduler.reset(for: shareID)
    }

    func resetAllBackoffs() async {
        await retryScheduler.resetAll()
    }
}
