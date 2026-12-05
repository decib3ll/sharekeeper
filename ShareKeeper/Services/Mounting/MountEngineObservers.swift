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
        let affectedShares = shares.filter { share in
            if let tracked = trackedMountPoints[share.id],
               tracked.standardizedFileURL == unmountedURL {
                return true
            }
            if case let .connected(mountPoint) = statuses[share.id],
               mountPoint.standardizedFileURL == unmountedURL {
                return true
            }
            let terminal = share.terminalShareSegment
            return !terminal.isEmpty
                && unmountedURL.lastPathComponent.caseInsensitiveCompare(terminal) == .orderedSame
        }

        guard !affectedShares.isEmpty else { return }

        for share in affectedShares {
            trackedMountPoints.removeValue(forKey: share.id)

            if manuallyUnmountedShareIDs.contains(share.id) {
                statuses[share.id] = .disconnected(lastError: nil)
                publishSnapshot()
                continue
            }

            statuses[share.id] = .disconnected(lastError: String(localized: "Dropped by macOS"))
            sharesPendingRecoveryAlert.insert(share.id)
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .warning,
                message: String(localized: "Detected unexpected unmount at \(unmountedURL.path).")
            )
            publishSnapshot()

            await notificationManager.notify(
                share: share,
                event: .unexpectedDisconnect(reason: String(localized: "Volume unmounted unexpectedly at \(unmountedURL.lastPathComponent)."))
            )

            await resetBackoff(for: share.id)
            let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
            await ensureMounted(share: share, mountedVolumes: mountedVolumes, forceRetry: true)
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
        lastNetworkSnapshot = snapshot
        networkSummary = snapshot.summaryDescription

        guard previous != snapshot else {
            publishSnapshot()
            return
        }

        if snapshot.isSatisfied {
            appendLog(
                shareName: String(localized: "Network"),
                level: .info,
                message: String(localized: "Network changed: \(snapshot.summaryDescription).")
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
                message: String(localized: "Network connectivity lost.")
            )
            for share in shares {
                if statuses[share.id]?.isConnected == true {
                    continue
                }
                if manuallyUnmountedShareIDs.contains(share.id) {
                    continue
                }
                if case .waitingForWiFi = statuses[share.id] {
                    continue
                }
                statuses[share.id] = .unreachable
            }
            publishSnapshot()
        }
    }
}
