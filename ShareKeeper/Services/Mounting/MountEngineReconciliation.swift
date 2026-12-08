import AppKit
import Foundation

extension MountEngine {
    private static let retryTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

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
                        message: String(localized: "Stale mount at \(mounted.url.path) failed responsiveness check; forcing unmount."),
                        shareID: share.id,
                        category: .disconnect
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
            recordConnectionSuccess(for: share)
            await resetBackoff(for: share.id)

            if !wasAlreadyConnected {
                let summaryPaths = targetPaths.compactMap { healthyMountPoints[ShareConfig.pathKey(for: $0)]?.path }
                let mountedSummary = summaryPaths.isEmpty ? primaryURL.path : summaryPaths.joined(separator: ", ")
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .success,
                    message: String(localized: "Mounted at \(mountedSummary)."),
                    shareID: share.id,
                    category: .connection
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
            if diagnostics[share.id]?.stage != .paused {
                let reasonText: String? = {
                    switch statuses[share.id] {
                    case .connected, .notMounted, .none:
                        return nil
                    case let .disconnected(lastError):
                        return lastError
                    default:
                        return statuses[share.id]?.statusText
                    }
                }()
                diagnostics[share.id] = DiagnosticClassifier.pausedDiagnostic(
                    for: currentShare,
                    underlyingReason: reasonText
                )
            }
            return
        }

        // Pre-mount stage 1: Configuration validation
        var missingTargets: [(path: String, url: URL)] = []
        let hasInvalidHostSyntax = share.normalizedHost.isEmpty || ShareProtocol.hasInvalidInlinePort(in: share.host)
        if !hasInvalidHostSyntax {
            for path in missingPaths {
                if let mountURL = share.mountURL(forSharePath: path) {
                    missingTargets.append((path: path, url: mountURL))
                }
            }
        }
        guard !hasInvalidHostSyntax, missingTargets.count == missingPaths.count else {
            statuses[share.id] = .error(String(localized: "Invalid configuration"))
            let diagnostic = DiagnosticClassifier.classifyConfigurationFailure(for: share)
            recordDiagnostic(diagnostic, for: share, logLevel: .error)
            return
        }

        // Pre-mount stage 2: Wi-Fi SSID filter
        if let requiredSSID = share.trimmedWiFiSSID {
            let currentSSID = networkMonitor.currentWiFiSSID()
            if currentSSID != requiredSSID {
                statuses[share.id] = .waitingForWiFi(requiredSSID: requiredSSID)
                let diagnostic = DiagnosticClassifier.classifyWiFiFilterMismatch(
                    for: share,
                    requiredSSID: requiredSSID,
                    currentSSID: currentSSID
                )
                recordDiagnostic(diagnostic, for: share, logLevel: .info)
                return
            }
        }

        if !forceRetry && !userInitiated, await retryScheduler.shouldSkipAutomaticRetry(for: share.id) {
            return
        }

        statuses[share.id] = .connecting
        publishSnapshot()

        // Pre-mount stage 3: DNS resolution (skipped automatically for IP literals)
        let dnsOutcome = await networkMonitor.resolveHost(share.normalizedHost, timeoutSeconds: 2.0)
        guard let refreshedAfterDNS = shares.first(where: { $0.id == share.id }),
              !manuallyUnmountedShareIDs.contains(share.id),
              !(refreshedAfterDNS.isAutoReconnectPaused && !userInitiated) else {
            return
        }
        guard dnsOutcome.isResolved else {
            let diagnostic = DiagnosticClassifier.classifyDNSFailure(dnsOutcome, for: share)
            await scheduleFailureBackoff(
                for: share,
                status: .unreachable,
                reason: diagnostic.summary,
                diagnostic: diagnostic
            )
            return
        }

        // Pre-mount stage 4: Local network interface availability
        if let pathSnapshot = await networkMonitor.currentPathSnapshot() ?? lastNetworkSnapshot,
           !pathSnapshot.isSatisfied {
            let diagnostic = DiagnosticClassifier.classifyLocalNetworkOffline(for: share)
            await scheduleFailureBackoff(
                for: share,
                status: .unreachable,
                reason: diagnostic.summary,
                diagnostic: diagnostic
            )
            return
        }

        // Pre-mount stage 5: TCP reachability probe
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
            let diagnostic = DiagnosticClassifier.classifyHostUnreachable(for: share)
            await scheduleFailureBackoff(
                for: share,
                status: .unreachable,
                reason: diagnostic.summary,
                diagnostic: diagnostic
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
                    message: String(localized: "Keychain read failed: \(error.localizedDescription)"),
                    shareID: share.id,
                    category: .credentials
                )
                password = nil
            }
        }

        var firstFailureReason: String?
        var firstFailureDiagnostic: ConnectionDiagnostic?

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
                    message: String(localized: "Mounted successfully at \(resolvedURL.path)."),
                    shareID: share.id,
                    category: .connection
                )
            } else {
                let errorText = mounter.formatMountError(outcome.status, isGuest: share.isGuestOrAnonymous)
                let failureMessage = (targetPaths.count > 1 && !target.path.isEmpty)
                    ? "\(target.path): \(errorText)"
                    : errorText
                let classified = DiagnosticClassifier.classifyNetFSFailure(
                    status: outcome.status,
                    isGuest: share.isGuestOrAnonymous,
                    formattedMessage: errorText,
                    share: share,
                    targetPath: target.path
                )
                if firstFailureReason == nil {
                    firstFailureReason = failureMessage
                    firstFailureDiagnostic = classified
                }
                if classified.stage == .authentication || classified.stage == .authorization {
                    break
                }
            }
        }

        if let firstFailureReason, let firstFailureDiagnostic {
            if healthyMountPoints.isEmpty {
                trackedMountPoints.removeValue(forKey: share.id)
            } else {
                trackedMountPoints[share.id] = healthyMountPoints
            }
            await scheduleFailureBackoff(
                for: share,
                status: .error(firstFailureReason),
                reason: firstFailureReason,
                diagnostic: firstFailureDiagnostic
            )
            return
        }

        let primaryKey = ShareConfig.pathKey(for: targetPaths[0])
        if let primaryURL = healthyMountPoints[primaryKey] ?? healthyMountPoints.values.first {
            previouslyConnectedShareIDs.insert(share.id)
            trackedMountPoints[share.id] = healthyMountPoints
            statuses[share.id] = .connected(mountPoint: primaryURL)
            recordConnectionSuccess(for: share)
            await resetBackoff(for: share.id)
            if sharesPendingRecoveryAlert.remove(share.id) != nil {
                await notificationManager.notify(
                    share: share,
                    event: .recovered(mountPointName: primaryURL.lastPathComponent)
                )
            }
        }
    }

    // MARK: - Backoff

    func scheduleFailureBackoff(
        for share: ShareConfig,
        status: MountStatus,
        reason: String,
        diagnostic: ConnectionDiagnostic
    ) async {
        let currentShare = shares.first(where: { $0.id == share.id }) ?? share

        if currentShare.isAutoReconnectPaused {
            statuses[currentShare.id] = status
            let pausedDiagnostic = DiagnosticClassifier.pausedDiagnostic(
                for: currentShare,
                underlyingReason: reason,
                statusCode: diagnostic.statusCode
            )
            recordDiagnostic(
                pausedDiagnostic,
                for: currentShare,
                logLevel: .error,
                logMessage: String(localized: "\(reason) Automatic reconnect is paused.")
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
            let limitDiagnostic = DiagnosticClassifier.retryLimitDiagnostic(
                for: currentShare,
                attemptCount: limit,
                underlying: diagnostic
            )
            recordDiagnostic(
                limitDiagnostic,
                for: currentShare,
                logLevel: .error,
                logMessage: limitMessage
            )
        } else if let delay = record.delay {
            let retryTimeText = record.nextRetryDate.map { Self.retryTimeFormatter.string(from: $0) } ?? ""
            let logMessage: String
            if let maxAttempts = currentShare.retryPolicy.maxAttempts {
                logMessage = String(
                    localized: "\(reason) Retrying in \(Int(delay))s (attempt \(record.attempt) of \(maxAttempts), next retry at \(retryTimeText))."
                )
            } else {
                logMessage = String(
                    localized: "\(reason) Retrying in \(Int(delay))s (attempt \(record.attempt), next retry at \(retryTimeText))."
                )
            }

            let scheduledNextStep: String
            if retryTimeText.isEmpty {
                scheduledNextStep = diagnostic.nextStep
            } else {
                scheduledNextStep = diagnostic.nextStep
                    + " "
                    + String(localized: "(Retry \(record.attempt) in \(Int(delay))s at \(retryTimeText).)")
            }
            let scheduledDiagnostic = ConnectionDiagnostic(
                shareID: diagnostic.shareID,
                timestamp: diagnostic.timestamp,
                stage: diagnostic.stage,
                statusCode: diagnostic.statusCode,
                summary: diagnostic.summary,
                nextStep: scheduledNextStep,
                isTransient: diagnostic.isTransient
            )
            recordDiagnostic(
                scheduledDiagnostic,
                for: currentShare,
                logLevel: .error,
                logMessage: logMessage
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
