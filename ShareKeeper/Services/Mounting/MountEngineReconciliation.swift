import AppKit
import Foundation

extension MountEngine {
    // MARK: - Reconciliation

    func reconcileAndMount(forceRetry: Bool, userInitiated: Bool = false) async {
        guard !shares.isEmpty else { return }
        isCheckingAll = true
        publishSnapshot()

        await reconciliationGate.run(forceRetry: forceRetry, userInitiated: userInitiated) { [weak self] force, userInitiatedPass in
            guard let self else { return }
            await self.performReconciliation(forceRetry: force, userInitiated: userInitiatedPass)
        }

        isCheckingAll = false
        publishSnapshot()
    }

    func performReconciliation(forceRetry: Bool, userInitiated: Bool = false) async {
        guard !shares.isEmpty else { return }

        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        let sharesToCheck = shares
        for share in sharesToCheck {
            guard let latestShare = shares.first(where: { $0.id == share.id }) else { continue }
            await ensureMounted(
                share: latestShare,
                mountedVolumes: mountedVolumes,
                forceRetry: forceRetry,
                userInitiated: userInitiated
            )
        }
    }

    func ensureMounted(
        share: ShareConfig,
        mountedVolumes: [MountedVolumeInfo],
        forceRetry: Bool,
        userInitiated: Bool = false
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

        let targetPaths = share.targetPaths
        var existingPerPath = trackedMountPoints[share.id] ?? [:]
        var healthyMountPoints: [String: URL] = [:]
        var missingPaths: [String] = []
        var detectedStaleMount = false

        // Verify mounted state and non-blocking health across every configured path,
        // even when the share was previously marked manually unmounted.
        for path in targetPaths {
            let key = ShareConfig.pathKey(for: path)
            if let mounted = mounter.matchingVolume(
                for: share,
                sharePath: path,
                trackedMountPoint: existingPerPath[key],
                among: mountedVolumes
            ) {
                let isResponsive = await mounter.isMountResponsive(at: mounted.url, timeoutSeconds: 2.0)
                guard shares.contains(where: { $0.id == share.id }) else { return }

                if isResponsive {
                    healthyMountPoints[key] = mounted.url.standardizedFileURL
                } else {
                    detectedStaleMount = true
                    appendLog(
                        shareName: share.effectiveDisplayName,
                        protocolLabel: share.protocolType.shortBadge,
                        level: .warning,
                        message: String(localized: "Stale mount at \(mounted.url.path) failed responsiveness check; forcing unmount.")
                    )
                    _ = await mounter.unmountVolume(at: mounted.url, forceOnFailure: true)
                    existingPerPath.removeValue(forKey: key)
                    missingPaths.append(path)
                }
            } else {
                existingPerPath.removeValue(forKey: key)
                missingPaths.append(path)
            }
        }

        if healthyMountPoints.isEmpty {
            trackedMountPoints.removeValue(forKey: share.id)
        } else {
            trackedMountPoints[share.id] = healthyMountPoints
        }

        if detectedStaleMount {
            statuses[share.id] = .disconnected(lastError: String(localized: "Stale mount"))
            let currentShare = shares.first(where: { $0.id == share.id }) ?? share
            if !currentShare.isAutoReconnectPaused {
                sharesPendingRecoveryAlert.insert(share.id)
            }
            await notificationManager.notify(
                share: currentShare,
                event: .unexpectedDisconnect(reason: String(localized: "Stale mount failed responsiveness check and was reset."))
            )
        }

        if missingPaths.isEmpty {
            let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
            guard let primaryURL = healthyMountPoints[primaryKey] ?? healthyMountPoints.values.first else {
                return
            }

            manuallyUnmountedShareIDs.remove(share.id)
            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = healthyMountPoints

            let wasAlreadyConnected = statuses[share.id]?.isConnected ?? false
            statuses[share.id] = .connected(mountPoint: primaryURL)
            await resetBackoff(for: share.id)

            if !wasAlreadyConnected {
                let summaryPaths = targetPaths.compactMap { healthyMountPoints[ShareConfig.pathKey(for: $0)]?.path }
                let mountedSummary = summaryPaths.isEmpty ? primaryURL.path : summaryPaths.joined(separator: ", ")
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .success,
                    message: String(localized: "Mounted at \(mountedSummary).")
                )
                if sharesPendingRecoveryAlert.remove(share.id) != nil {
                    await notificationManager.notify(
                        share: share,
                        event: .recovered(mountPointName: primaryURL.lastPathComponent)
                    )
                }
            }
            return
        }

        guard !manuallyUnmountedShareIDs.contains(share.id) else {
            if healthyMountPoints.isEmpty {
                statuses[share.id] = .disconnected(lastError: nil)
            }
            return
        }

        let currentShare = shares.first(where: { $0.id == share.id }) ?? share
        if currentShare.isAutoReconnectPaused && !userInitiated {
            if healthyMountPoints.isEmpty {
                if statuses[share.id] == nil || statuses[share.id]?.isConnecting == true {
                    statuses[share.id] = .notMounted
                }
            }
            return
        }

        var missingTargets: [(path: String, url: URL)] = []
        for path in missingPaths {
            guard let mountURL = share.mountURL(forSharePath: path) else {
                statuses[share.id] = .error(String(localized: "Invalid configuration"))
                return
            }
            missingTargets.append((path: path, url: mountURL))
        }

        if let requiredSSID = share.trimmedWiFiSSID {
            let currentSSID = networkMonitor.currentWiFiSSID()
            if currentSSID != requiredSSID {
                statuses[share.id] = .waitingForWiFi(requiredSSID: requiredSSID)
                return
            }
        }

        if !forceRetry && !userInitiated, await retryScheduler.shouldSkipAutomaticRetry(for: share.id) {
            return
        }

        statuses[share.id] = .connecting
        publishSnapshot()

        let reachable = await networkMonitor.isTCPReachable(
            host: share.normalizedHost,
            port: share.effectivePort,
            timeoutSeconds: 2.0
        )
        guard let refreshedShare = shares.first(where: { $0.id == share.id }),
              !manuallyUnmountedShareIDs.contains(share.id),
              !(refreshedShare.isAutoReconnectPaused && !userInitiated) else {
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

        var firstFailureReason: String?

        for target in missingTargets {
            let outcome = await mounter.mountShare(
                url: target.url,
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
                let resolvedURL: URL
                if let directMountPoint = outcome.mountPoints.first {
                    resolvedURL = directMountPoint.standardizedFileURL
                } else {
                    let refreshedVolumes = await mounter.discoverMountedNetworkVolumes()
                    if let matched = mounter.matchingVolume(
                        for: share,
                        sharePath: target.path,
                        trackedMountPoint: nil,
                        among: refreshedVolumes
                    ) {
                        resolvedURL = matched.url.standardizedFileURL
                    } else {
                        let fallbackSegment = ShareConfig.terminalSegment(of: target.path)
                        let fallbackName = fallbackSegment.isEmpty ? share.effectiveDisplayName : fallbackSegment
                        resolvedURL = URL(fileURLWithPath: "/Volumes/\(fallbackName)").standardizedFileURL
                    }
                }

                previouslyConnectedShareIDs.insert(share.id)
                healthyMountPoints[ShareConfig.pathKey(for: target.path)] = resolvedURL
                trackedMountPoints[share.id] = healthyMountPoints
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .success,
                    message: String(localized: "Mounted successfully at \(resolvedURL.path).")
                )
            } else {
                let errorText = mounter.formatMountError(outcome.status, isGuest: share.isGuestOrAnonymous)
                let failureMessage = (targetPaths.count > 1 && !target.path.isEmpty)
                    ? "\(target.path): \(errorText)"
                    : errorText
                if firstFailureReason == nil {
                    firstFailureReason = failureMessage
                }
                if isAuthenticationFailure(outcome.status) {
                    break
                }
            }
        }

        if let firstFailureReason {
            if healthyMountPoints.isEmpty {
                trackedMountPoints.removeValue(forKey: share.id)
            } else {
                trackedMountPoints[share.id] = healthyMountPoints
            }
            await scheduleFailureBackoff(
                for: share,
                status: .error(firstFailureReason),
                reason: firstFailureReason
            )
            return
        }

        let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
        if let primaryURL = healthyMountPoints[primaryKey] ?? healthyMountPoints.values.first {
            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = healthyMountPoints
            statuses[share.id] = .connected(mountPoint: primaryURL)
            await resetBackoff(for: share.id)
            if sharesPendingRecoveryAlert.remove(share.id) != nil {
                await notificationManager.notify(
                    share: share,
                    event: .recovered(mountPointName: primaryURL.lastPathComponent)
                )
            }
        }
    }

    private func isAuthenticationFailure(_ status: Int32) -> Bool {
        switch status {
        case EACCES, EPERM, EAUTH, -6600, -6004, -6005, -5999, Int32(errSecAuthFailed):
            return true
        default:
            return false
        }
    }

    // MARK: - Backoff

    func scheduleFailureBackoff(
        for share: ShareConfig,
        status: MountStatus,
        reason: String
    ) async {
        let currentShare = shares.first(where: { $0.id == share.id }) ?? share

        if currentShare.isAutoReconnectPaused {
            statuses[currentShare.id] = status
            appendLog(
                shareName: currentShare.effectiveDisplayName,
                protocolLabel: currentShare.protocolType.shortBadge,
                level: .error,
                message: String(localized: "\(reason) Automatic reconnect is paused.")
            )
            return
        }

        let record = await retryScheduler.recordFailure(
            for: currentShare.id,
            policy: currentShare.retryPolicy
        )
        if let retryState = await retryScheduler.state(for: currentShare.id) {
            retryStates[currentShare.id] = retryState
        } else {
            retryStates.removeValue(forKey: currentShare.id)
        }

        // Only a share that was previously mounted can meaningfully "recover".
        if previouslyConnectedShareIDs.contains(currentShare.id) {
            sharesPendingRecoveryAlert.insert(currentShare.id)
        }

        statuses[currentShare.id] = status

        if record.isExhausted {
            let limit = currentShare.retryPolicy.maxAttempts ?? record.attempt
            let limitMessage = limit == 1
                ? String(localized: "\(reason) Automatic retry limit reached (1 retry).")
                : String(localized: "\(reason) Automatic retry limit reached (\(limit) retries).")
            appendLog(
                shareName: currentShare.effectiveDisplayName,
                protocolLabel: currentShare.protocolType.shortBadge,
                level: .error,
                message: limitMessage
            )
        } else if let delay = record.delay {
            let logMessage: String
            if let maxAttempts = currentShare.retryPolicy.maxAttempts {
                logMessage = String(localized: "\(reason) Retrying in \(Int(delay))s (attempt \(record.attempt) of \(maxAttempts)).")
            } else {
                logMessage = String(localized: "\(reason) Retrying in \(Int(delay))s (attempt \(record.attempt)).")
            }
            appendLog(
                shareName: currentShare.effectiveDisplayName,
                protocolLabel: currentShare.protocolType.shortBadge,
                level: .error,
                message: logMessage
            )

            let shareID = currentShare.id
            let task = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                await self.performScheduledRetry(for: shareID)
            }
            await retryScheduler.setRetryTask(task, for: currentShare.id)
        }

        if record.consecutiveFailures >= Self.persistentFailureThreshold {
            await notificationManager.notify(
                share: currentShare,
                event: .persistentFailure(
                    consecutiveFailures: record.consecutiveFailures,
                    lastError: reason
                )
            )
        }
    }

    func performScheduledRetry(for shareID: UUID) async {
        await loadInitialStateIfNeeded()
        guard let share = shares.first(where: { $0.id == shareID }),
              !share.isAutoReconnectPaused,
              !manuallyUnmountedShareIDs.contains(shareID) else {
            return
        }

        await retryScheduler.clearNextRetryDate(for: shareID)
        if let retryState = await retryScheduler.state(for: shareID) {
            retryStates[shareID] = retryState
        } else {
            retryStates.removeValue(forKey: shareID)
        }

        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        await ensureMounted(
            share: share,
            mountedVolumes: mountedVolumes,
            forceRetry: false,
            userInitiated: false
        )
    }

    func resetBackoff(for shareID: UUID) async {
        await retryScheduler.reset(for: shareID)
        retryStates.removeValue(forKey: shareID)
    }

    func resetAllBackoffs() async {
        await retryScheduler.resetAll()
        retryStates.removeAll()
    }
}
