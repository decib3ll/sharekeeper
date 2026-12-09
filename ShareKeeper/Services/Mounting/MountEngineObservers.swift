import AppKit
import Foundation

extension MountEngine {
    // MARK: - Event Listeners & Watchdog

    func observeWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter

        let unmountTask = Task { [weak self] in
            for await notification in center.notifications(named: NSWorkspace.didUnmountNotification) {
                guard let self, !Task.isCancelled else { break }
                let urlFromKey = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                let pathFallback = (notification.userInfo?["NSDevicePath"] as? String).map {
                    URL(fileURLWithPath: $0)
                }
                if let unmountedURL = (urlFromKey ?? pathFallback)?.standardizedFileURL {
                    await self.handleWorkspaceUnmount(at: unmountedURL)
                }
            }
        }

        let wakeTask = Task { [weak self] in
            for await _ in center.notifications(named: NSWorkspace.didWakeNotification) {
                guard let self, !Task.isCancelled else { break }
                await self.handleSystemWake()
            }
        }

        workspaceObserverTasks = [unmountTask, wakeTask]
    }

    func observeNetworkChanges() {
        networkTask = Task { [weak self] in
            guard let self else { return }
            for await snapshot in networkMonitor.pathUpdates() {
                guard !Task.isCancelled else { break }
                await self.handleNetworkSnapshot(snapshot)
            }
        }
    }

    func restartWatchdogTimer() {
        watchdogTask?.cancel()
        guard lifecycleState == .running else {
            watchdogTask = nil
            return
        }
        let intervalSeconds = preferences.watchdogInterval.rawValue

        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled, let self else { break }
                await self.reconcileAndMount(forceRetry: false)
            }
        }
    }

    func handleWorkspaceUnmount(at unmountedURL: URL) async {
        let standardizedUnmounted = unmountedURL.standardizedFileURL
        var affected: [(share: ShareConfig, matchedKeys: Set<String>)] = []

        for share in shares {
            var matchedKeys: Set<String> = []
            let perPath = trackedMountPoints[share.id] ?? [:]

            for (key, url) in perPath where url.standardizedFileURL == standardizedUnmounted {
                matchedKeys.insert(key)
            }

            if case let .connected(mountPoint) = statuses[share.id],
               mountPoint.standardizedFileURL == standardizedUnmounted {
                if matchedKeys.isEmpty, let primary = share.targetPaths.first {
                    matchedKeys.insert(ShareConfig.pathKey(for: primary))
                }
            }

            for path in share.normalizedSharePaths {
                let key = ShareConfig.pathKey(for: path)
                if let tracked = perPath[key], tracked.standardizedFileURL != standardizedUnmounted {
                    continue
                }
                let terminal = ShareConfig.terminalSegment(of: path)
                if !terminal.isEmpty,
                   standardizedUnmounted.lastPathComponent.caseInsensitiveCompare(terminal) == .orderedSame {
                    matchedKeys.insert(key)
                }
            }

            let isPrimaryMatch: Bool = {
                if case let .connected(mountPoint) = statuses[share.id] {
                    return mountPoint.standardizedFileURL == standardizedUnmounted
                }
                return false
            }()

            if !matchedKeys.isEmpty || isPrimaryMatch {
                affected.append((share: share, matchedKeys: matchedKeys))
            }
        }

        guard !affected.isEmpty else { return }

        for entry in affected {
            let share = entry.share
            if var perPath = trackedMountPoints[share.id] {
                for key in entry.matchedKeys {
                    perPath.removeValue(forKey: key)
                }
                for (key, url) in perPath where url.standardizedFileURL == standardizedUnmounted {
                    perPath.removeValue(forKey: key)
                }
                if perPath.isEmpty {
                    trackedMountPoints.removeValue(forKey: share.id)
                } else {
                    trackedMountPoints[share.id] = perPath
                }
            }

            if manuallyUnmountedShareIDs.contains(share.id) {
                if (trackedMountPoints[share.id] ?? [:]).isEmpty {
                    statuses[share.id] = .disconnected(lastError: nil)
                }
                publishSnapshot()
                continue
            }

            statuses[share.id] = .disconnected(lastError: String(localized: "Dropped by macOS"))
            if !share.isAutoReconnectPaused {
                sharesPendingRecoveryAlert.insert(share.id)
            }
            if share.isAutoReconnectPaused {
                diagnostics[share.id] = DiagnosticClassifier.pausedDiagnostic(
                    for: share,
                    underlyingReason: String(localized: "Dropped by macOS")
                )
            } else {
                diagnostics[share.id] = ConnectionDiagnostic(
                    shareID: share.id,
                    stage: .unknown,
                    summary: String(localized: "Volume unmounted unexpectedly at \(standardizedUnmounted.lastPathComponent)."),
                    nextStep: String(localized: "Checking connectivity and attempting to remount automatically."),
                    isTransient: true
                )
            }
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .warning,
                message: share.isAutoReconnectPaused
                    ? String(localized: "Detected unexpected unmount at \(standardizedUnmounted.path) (automatic reconnect is paused).")
                    : String(localized: "Detected unexpected unmount at \(standardizedUnmounted.path)."),
                shareID: share.id,
                category: .disconnect
            )
            publishSnapshot()

            await notificationManager.notify(
                share: share,
                event: .unexpectedDisconnect(reason: String(localized: "Volume unmounted unexpectedly at \(standardizedUnmounted.lastPathComponent)."))
            )

            await resetBackoff(for: share.id)
            let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
            await ensureMounted(
                share: share,
                mountedVolumes: mountedVolumes,
                forceRetry: true,
                userInitiated: false
            )
        }
    }

    func handleSystemWake() async {
        appendLog(
            shareName: String(localized: "System"),
            level: .info,
            message: String(localized: "Mac woke from sleep; waiting 3s for network interfaces.")
        )
        await resetAllBackoffs()
        publishSnapshot()

        wakeGraceTask?.cancel()
        wakeGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            await self.reconcileAndMount(forceRetry: true)
        }
    }

    func handleNetworkSnapshot(_ snapshot: NetworkSnapshot) async {
        let previous = lastNetworkSnapshot
        guard previous != snapshot else {
            return
        }
        lastNetworkSnapshot = snapshot
        networkSummary = snapshot.summaryDescription

        if snapshot.isSatisfied {
            appendLog(
                shareName: String(localized: "Network"),
                level: .info,
                message: String(localized: "Network changed: \(snapshot.summaryDescription)."),
                category: .network
            )
            await resetAllBackoffs()
            publishSnapshot()

            networkDebounceTask?.cancel()
            networkDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                await self.reconcileAndMount(forceRetry: true)
            }
        } else {
            appendLog(
                shareName: String(localized: "Network"),
                level: .warning,
                message: String(localized: "Network connectivity lost."),
                category: .network
            )
            for share in shares {
                if statuses[share.id]?.isConnected == true {
                    continue
                }
                if manuallyUnmountedShareIDs.contains(share.id) {
                    continue
                }
                if share.isAutoReconnectPaused {
                    continue
                }
                if case .waitingForWiFi = statuses[share.id] {
                    continue
                }
                statuses[share.id] = .unreachable
                let offlineDiagnostic = DiagnosticClassifier.classifyLocalNetworkOffline(for: share)
                recordDiagnostic(offlineDiagnostic, for: share, logLevel: .warning)
            }
            publishSnapshot()
        }
    }
}
