import AppKit
import Foundation

/// Central resilience actor orchestrating shares, mount state, and UI snapshots.
/// Retry policy, logging, and reconciliation serialization live in dedicated types.
actor MountEngine {
    static let persistentFailureThreshold = 3

    let configStore: ConfigStore
    let keychain: any KeychainStoring
    let mounter: any ShareMounting
    let networkMonitor: any NetworkProbing
    let notificationManager: any NotificationManaging
    let eventHistoryStore: any EventHistoryStoring

    let retryScheduler = RetryScheduler()
    let reconciliationGate = ReconciliationGate()
    let transferProcessor = ConfigurationTransferProcessor()

    var shares: [ShareConfig] = []
    var statuses: [UUID: MountStatus] = [:]
    var retryStates: [UUID: ShareRetryState] = [:]
    var diagnostics: [UUID: ConnectionDiagnostic] = [:]
    var connectionSummaries: [UUID: ShareConnectionSummary] = [:]
    var logStore = MountLogStore()
    var persistedHistoryCount = 0
    var preferences = AppPreferences()
    var networkSummary = String(localized: "Checking network…")
    var isCheckingAll = false
    private var hasLoggedHistoryWriteWarning = false

    var inFlightShareIDs: Set<UUID> = []
    var manuallyUnmountedShareIDs: Set<UUID> = []
    var sharesPendingRecoveryAlert: Set<UUID> = []
    var previouslyConnectedShareIDs: Set<UUID> = []
    /// Per-share, per-pathKey (`ShareConfig.pathKey(for:)`) active mount points.
    var trackedMountPoints: [UUID: [String: URL]] = [:]
    /// Transient decrypted import credentials indexed by `ConfigurationImportPreview.previewID`.
    var pendingDecryptedImportCredentials: [UUID: [UUID: String]] = [:]
    /// Preview IDs issued by this engine that may still be applied.
    var activeImportPreviewIDs: Set<UUID> = []
    /// Serializes share/preference mutations so an import cannot overwrite a
    /// concurrent edit or settings change.
    var isConfigurationMutationInProgress = false
    var configurationMutationWaiterCount = 0

    var hasLoadedInitialState = false
    var initialStateTask: Task<Void, Never>?
    var hasStarted = false
    var lastNetworkSnapshot: NetworkSnapshot?

    var watchdogTask: Task<Void, Never>?
    var networkTask: Task<Void, Never>?
    var networkDebounceTask: Task<Void, Never>?
    var wakeGraceTask: Task<Void, Never>?
    var workspaceObserverTasks: [Task<Void, Never>] = []

    var snapshotContinuations: [UUID: AsyncStream<MountEngineSnapshot>.Continuation] = [:]
    private var lastPublishedSnapshot: MountEngineSnapshot?

    init(
        configStore: ConfigStore,
        keychain: any KeychainStoring,
        mounter: any ShareMounting,
        networkMonitor: any NetworkProbing,
        notificationManager: any NotificationManaging,
        eventHistoryStore: any EventHistoryStoring
    ) {
        self.configStore = configStore
        self.keychain = keychain
        self.mounter = mounter
        self.networkMonitor = networkMonitor
        self.notificationManager = notificationManager
        self.eventHistoryStore = eventHistoryStore
    }

    // MARK: - Observation & Lifecycle

    /// Subscribes to live immutable snapshots of shares, mount statuses, logs, and preferences.
    func snapshots() -> AsyncStream<MountEngineSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            snapshotContinuations[id] = continuation
            let snapshot = currentSnapshot()
            lastPublishedSnapshot = snapshot
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeSnapshotContinuation(id: id)
                }
            }
        }
    }

    func start() async {
        await loadInitialStateIfNeeded()
        guard !hasStarted else { return }
        hasStarted = true

        appendLog(
            shareName: String(localized: "System"),
            level: .info,
            message: String(localized: "ShareKeeper started."),
            category: .system
        )
        observeWorkspaceNotifications()
        observeNetworkChanges()
        restartWatchdogTimer()

        await reconcileAndMount(forceRetry: true)
    }

    func stop() async {
        initialStateTask?.cancel()
        initialStateTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        networkTask?.cancel()
        networkTask = nil
        networkDebounceTask?.cancel()
        networkDebounceTask = nil
        wakeGraceTask?.cancel()
        wakeGraceTask = nil

        for task in workspaceObserverTasks {
            task.cancel()
        }
        workspaceObserverTasks.removeAll()

        await retryScheduler.resetAll()
        pendingDecryptedImportCredentials.removeAll()
        activeImportPreviewIDs.removeAll()
        hasStarted = false

        for continuation in snapshotContinuations.values {
            continuation.finish()
        }
        snapshotContinuations.removeAll()
        lastPublishedSnapshot = nil

        await eventHistoryStore.flush()
    }

    func loadInitialStateIfNeeded() async {
        if hasLoadedInitialState {
            return
        }
        if let initialStateTask {
            await initialStateTask.value
            return
        }

        // Actor methods are reentrant, so concurrent callers must await the same
        // load rather than observing an empty in-memory state.
        let task = Task {
            await self.loadInitialState()
            self.hasLoadedInitialState = true
            self.initialStateTask = nil
            self.publishSnapshot()
        }
        initialStateTask = task
        await task.value
    }

    private func loadInitialState() async {
        eventHistoryStore.setWriteFailureHandler { [weak self] reason in
            Task {
                await self?.handleHistoryWriteFailure(reason)
            }
        }

        do {
            shares = try await configStore.loadShares()
        } catch {
            shares = []
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: error.localizedDescription,
                category: .configuration
            )
        }

        do {
            preferences = try await configStore.loadPreferences()
        } catch {
            preferences = AppPreferences()
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: error.localizedDescription,
                category: .configuration
            )
        }

        let hydration = await eventHistoryStore.hydrate(maxRecentCount: 50, shares: shares)
        logStore.hydrate(with: hydration.recentEntries)
        connectionSummaries = hydration.connectionSummaries
        persistedHistoryCount = hydration.totalCount

        if let pathSnapshot = await networkMonitor.currentPathSnapshot() {
            lastNetworkSnapshot = pathSnapshot
            networkSummary = pathSnapshot.summaryDescription
        }

        for share in shares {
            if statuses[share.id] == nil {
                statuses[share.id] = .notMounted
            }
            if share.isAutoReconnectPaused, diagnostics[share.id] == nil {
                diagnostics[share.id] = DiagnosticClassifier.pausedDiagnostic(for: share)
            }
        }

        await notificationManager.updatePreferences(preferences.notifications)
    }

    func removeSnapshotContinuation(id: UUID) {
        snapshotContinuations.removeValue(forKey: id)
    }

    func currentSnapshot() -> MountEngineSnapshot {
        MountEngineSnapshot(
            shares: shares,
            statuses: statuses,
            connectedMountPoints: orderedConnectedMountPoints(),
            retryStates: retryStates,
            diagnostics: diagnostics,
            connectionSummaries: connectionSummaries,
            logs: logStore.entries,
            persistedHistoryCount: persistedHistoryCount,
            preferences: preferences,
            networkSummary: networkSummary,
            isCheckingAll: isCheckingAll
        )
    }

    private func orderedConnectedMountPoints() -> [UUID: [URL]] {
        var result: [UUID: [URL]] = [:]
        for share in shares {
            guard let perPath = trackedMountPoints[share.id], !perPath.isEmpty else {
                continue
            }
            var seen: Set<URL> = []
            var urls: [URL] = []
            for path in share.targetPaths {
                let key = ShareConfig.pathKey(for: path)
                if let url = perPath[key]?.standardizedFileURL, seen.insert(url).inserted {
                    urls.append(url)
                }
            }
            for url in perPath.values {
                let standardized = url.standardizedFileURL
                if seen.insert(standardized).inserted {
                    urls.append(standardized)
                }
            }
            if !urls.isEmpty {
                result[share.id] = urls
            }
        }
        return result
    }

    func publishSnapshot() {
        guard !snapshotContinuations.isEmpty else {
            return
        }
        let snapshot = currentSnapshot()
        guard snapshot != lastPublishedSnapshot else {
            return
        }
        lastPublishedSnapshot = snapshot
        for continuation in snapshotContinuations.values {
            continuation.yield(snapshot)
        }
    }

    // MARK: - Preferences

    func updateWatchdogInterval(_ interval: WatchdogInterval) async {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()
        guard preferences.watchdogInterval != interval else { return }

        let previous = preferences.watchdogInterval
        preferences.watchdogInterval = interval

        if let error = await persistPreferences() {
            preferences.watchdogInterval = previous
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: String(localized: "Watchdog interval was not saved. \(error)")
            )
            publishSnapshot()
            return
        }

        if hasStarted {
            restartWatchdogTimer()
        }
        appendLog(
            shareName: String(localized: "Watchdog"),
            level: .info,
            message: String(localized: "Watchdog interval updated to \(interval.label).")
        )
        publishSnapshot()
    }

    func updateNotificationPreferences(_ newPreferences: NotificationPreferences) async -> NotificationPreferences {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()

        var resolved = newPreferences
        if resolved.isEnabled && !preferences.notifications.isEnabled {
            let granted = await notificationManager.requestAuthorization()
            if !granted {
                resolved.isEnabled = false
                appendLog(
                    shareName: String(localized: "Notifications"),
                    level: .warning,
                    message: String(localized: "Notification permission was not granted in macOS System Settings.")
                )
            } else {
                appendLog(
                    shareName: String(localized: "Notifications"),
                    level: .info,
                    message: String(localized: "User notifications enabled.")
                )
            }
        }

        let previous = preferences.notifications
        preferences.notifications = resolved
        await notificationManager.updatePreferences(resolved)

        if let error = await persistPreferences() {
            preferences.notifications = previous
            await notificationManager.updatePreferences(previous)
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: String(localized: "Notification preferences were not saved. \(error)")
            )
            publishSnapshot()
            return previous
        }

        publishSnapshot()
        return resolved
    }

    func notificationAuthorizationStatus() async -> NotificationAuthorizationStatus {
        await notificationManager.authorizationStatus()
    }

    @discardableResult
    func requestNotificationAuthorization() async -> Bool {
        let granted = await notificationManager.requestAuthorization()
        appendLog(
            shareName: String(localized: "Notifications"),
            level: granted ? .info : .warning,
            message: granted
                ? String(localized: "Notification permission granted.")
                : String(localized: "Notification permission was not granted in macOS System Settings.")
        )
        publishSnapshot()
        return granted
    }

    // MARK: - User Actions

    func mountAll() async {
        await loadInitialStateIfNeeded()
        // Mount All is an explicit user action, so it mounts paused shares too
        // while leaving their automatic-reconnect preference unchanged.
        for share in shares {
            manuallyUnmountedShareIDs.remove(share.id)
            await resetBackoff(for: share.id)
        }
        await reconcileAndMount(forceRetry: true, userInitiated: true)
    }

    func mountShare(id shareID: UUID, forceRetry: Bool = true) async {
        await loadInitialStateIfNeeded()
        guard let share = shares.first(where: { $0.id == shareID }) else { return }

        if forceRetry {
            manuallyUnmountedShareIDs.remove(shareID)
            await resetBackoff(for: shareID)
        }

        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        await ensureMounted(
            share: share,
            mountedVolumes: mountedVolumes,
            forceRetry: forceRetry,
            userInitiated: true
        )
    }

    func retryShareNow(id shareID: UUID) async {
        await loadInitialStateIfNeeded()
        guard let share = shares.first(where: { $0.id == shareID }) else { return }

        manuallyUnmountedShareIDs.remove(shareID)
        await resetBackoff(for: shareID)
        appendLog(
            shareName: share.effectiveDisplayName,
            protocolLabel: share.protocolType.shortBadge,
            level: .info,
            message: String(localized: "Retrying connection immediately.")
        )
        publishSnapshot()

        let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
        await ensureMounted(
            share: share,
            mountedVolumes: mountedVolumes,
            forceRetry: true,
            userInitiated: true
        )
    }

    @discardableResult
    func setAutoReconnectPaused(_ paused: Bool, for shareID: UUID) async -> ShareMutationResult {
        await acquireConfigurationMutationLock()
        defer { releaseConfigurationMutationLock() }
        await loadInitialStateIfNeeded()
        guard let index = shares.firstIndex(where: { $0.id == shareID }) else {
            return .success
        }
        guard shares[index].isAutoReconnectPaused != paused else {
            return .success
        }

        var updatedShares = shares
        updatedShares[index].isAutoReconnectPaused = paused

        if let error = await persistShares(updatedShares) {
            return .persistenceFailure(error)
        }

        shares = updatedShares
        let share = updatedShares[index]

        if paused {
            await resetBackoff(for: shareID)
            sharesPendingRecoveryAlert.remove(shareID)
            if statuses[shareID]?.isConnecting == true {
                statuses[shareID] = .notMounted
            }
            let reasonText: String? = {
                switch statuses[shareID] {
                case .connected, .notMounted, .none:
                    return nil
                case let .disconnected(lastError):
                    return lastError
                default:
                    return statuses[shareID]?.statusText
                }
            }()
            diagnostics[shareID] = DiagnosticClassifier.pausedDiagnostic(
                for: share,
                underlyingReason: reasonText
            )
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .info,
                message: String(localized: "Paused automatic reconnect."),
                shareID: shareID,
                category: .configuration
            )
            publishSnapshot()
        } else {
            manuallyUnmountedShareIDs.remove(shareID)
            await resetBackoff(for: shareID)
            if diagnostics[shareID]?.stage == .paused {
                diagnostics.removeValue(forKey: shareID)
            }
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: .info,
                message: String(localized: "Resumed automatic reconnect."),
                shareID: shareID,
                category: .configuration
            )
            publishSnapshot()

            let mountedVolumes = await mounter.discoverMountedNetworkVolumes()
            await ensureMounted(
                share: share,
                mountedVolumes: mountedVolumes,
                forceRetry: true,
                userInitiated: false
            )
        }

        return .success
    }

    func unmountShare(id shareID: UUID) async {
        await loadInitialStateIfNeeded()
        guard let share = shares.first(where: { $0.id == shareID }) else { return }

        await resetBackoff(for: shareID)
        sharesPendingRecoveryAlert.remove(shareID)

        let mountURLs = currentMountPoints(for: share)
        guard !mountURLs.isEmpty else {
            trackedMountPoints.removeValue(forKey: shareID)
            statuses[shareID] = .disconnected(lastError: nil)
            clearDiagnostic(for: shareID)
            publishSnapshot()
            return
        }

        manuallyUnmountedShareIDs.insert(shareID)
        var anyFailed = false

        for mountURL in mountURLs {
            let standardized = mountURL.standardizedFileURL
            let didUnmount = await mounter.unmountVolume(at: standardized, forceOnFailure: false)
            if didUnmount {
                if var perPath = trackedMountPoints[shareID] {
                    for (key, trackedURL) in perPath where trackedURL.standardizedFileURL == standardized {
                        perPath.removeValue(forKey: key)
                    }
                    if perPath.isEmpty {
                        trackedMountPoints.removeValue(forKey: shareID)
                    } else {
                        trackedMountPoints[shareID] = perPath
                    }
                }
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .info,
                    message: String(localized: "Unmounted \(standardized.path).")
                )
            } else {
                anyFailed = true
                appendLog(
                    shareName: share.effectiveDisplayName,
                    protocolLabel: share.protocolType.shortBadge,
                    level: .warning,
                    message: String(localized: "Failed to unmount \(standardized.path) (volume may be in use).")
                )
            }
        }

        if anyFailed, let surviving = currentMountPoint(for: share) {
            manuallyUnmountedShareIDs.remove(shareID)
            statuses[shareID] = .connected(mountPoint: surviving)
        } else {
            trackedMountPoints.removeValue(forKey: shareID)
            statuses[shareID] = .disconnected(lastError: nil)
            clearDiagnostic(for: shareID)
        }
        publishSnapshot()
    }

    func toggleMount(for shareID: UUID) async {
        let isConnected = statuses[shareID]?.isConnected ?? false
        if isConnected {
            await unmountShare(id: shareID)
        } else {
            await mountShare(id: shareID, forceRetry: true)
        }
    }

    // MARK: - Logs & History

    @discardableResult
    func clearLogs(includeHistory: Bool = true) async -> Bool {
        logStore.clear()
        guard includeHistory else {
            publishSnapshot()
            return true
        }
        do {
            try await eventHistoryStore.clear()
            persistedHistoryCount = 0
            connectionSummaries.removeAll()
            hasLoggedHistoryWriteWarning = false
            publishSnapshot()
            return true
        } catch {
            persistedHistoryCount = await eventHistoryStore.retainedCount()
            appendLog(
                shareName: String(localized: "History"),
                level: .warning,
                message: String(localized: "Recent logs were cleared, but persisted event history could not be deleted: \(error.localizedDescription)"),
                category: .system,
                persistToHistory: false
            )
            publishSnapshot()
            return false
        }
    }

    func flushEventHistory() async {
        await eventHistoryStore.flush()
    }

    func exportEventHistory(to url: URL) async throws -> Int {
        let count = try await eventHistoryStore.exportHistory(
            to: url,
            appVersion: DiagnosticReportBuilder.currentAppVersionString(),
            osVersion: DiagnosticReportBuilder.currentOSVersionString()
        )
        persistedHistoryCount = count
        publishSnapshot()
        return count
    }

    func handleHistoryWriteFailure(_ reason: String) {
        guard !hasLoggedHistoryWriteWarning else { return }
        hasLoggedHistoryWriteWarning = true
        appendLog(
            shareName: String(localized: "History"),
            level: .warning,
            message: String(localized: "Event history could not be saved to disk: \(reason)"),
            category: .system,
            persistToHistory: false
        )
        publishSnapshot()
    }

    nonisolated var historyRetentionPolicy: EventHistoryRetentionPolicy {
        eventHistoryStore.retentionPolicy
    }

    // MARK: - Persistence & Helpers

    /// Acquires the configuration mutation lock. Actor reentrancy means callers
    /// must hold this across persistence awaits so concurrent edits cannot race
    /// an import or silently overwrite newer state.
    func acquireConfigurationMutationLock() async {
        if isConfigurationMutationInProgress {
            configurationMutationWaiterCount += 1
            defer { configurationMutationWaiterCount -= 1 }
            while isConfigurationMutationInProgress {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        isConfigurationMutationInProgress = true
    }

    func configurationMutationLockState() -> (isHeld: Bool, waiterCount: Int) {
        (isConfigurationMutationInProgress, configurationMutationWaiterCount)
    }

    func releaseConfigurationMutationLock() {
        isConfigurationMutationInProgress = false
    }

    /// Returns a user-facing error message, or `nil` on success.
    func persistShares(_ newShares: [ShareConfig]) async -> String? {
        do {
            try await configStore.saveShares(newShares)
            return nil
        } catch {
            appendLog(
                shareName: String(localized: "Configuration"),
                level: .error,
                message: error.localizedDescription
            )
            return error.localizedDescription
        }
    }

    /// Returns a user-facing error message, or `nil` on success.
    func persistPreferences() async -> String? {
        do {
            try await configStore.savePreferences(preferences)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func currentMountPoints(for share: ShareConfig) -> [URL] {
        var seen: Set<URL> = []
        var urls: [URL] = []

        if let perPath = trackedMountPoints[share.id] {
            for path in share.targetPaths {
                let key = ShareConfig.pathKey(for: path)
                if let url = perPath[key]?.standardizedFileURL, seen.insert(url).inserted {
                    urls.append(url)
                }
            }
            for url in perPath.values {
                let standardized = url.standardizedFileURL
                if seen.insert(standardized).inserted {
                    urls.append(standardized)
                }
            }
        }

        if case let .connected(mountPoint) = statuses[share.id] {
            let standardized = mountPoint.standardizedFileURL
            if seen.insert(standardized).inserted {
                urls.append(standardized)
            }
        }

        return urls
    }

    func currentMountPoint(for share: ShareConfig) -> URL? {
        currentMountPoints(for: share).first
    }

    func trackedMountPointsSnapshot() -> [UUID: [URL]] {
        trackedMountPoints.mapValues { perPath in
            var seen: Set<URL> = []
            return perPath.values.compactMap { url in
                let standardized = url.standardizedFileURL
                return seen.insert(standardized).inserted ? standardized : nil
            }
        }
    }

    func recordDiagnostic(
        _ diagnostic: ConnectionDiagnostic,
        for share: ShareConfig,
        logLevel: LogEntry.Level = .error,
        logMessage: String? = nil,
        forceLog: Bool = false
    ) {
        let safeDiagnostic = DiagnosticRedactor.redact(diagnostic)
        let existing = diagnostics[share.id]
        let isNewCause = existing.map { !$0.hasSameCause(as: safeDiagnostic) } ?? true
        diagnostics[share.id] = safeDiagnostic

        var summary = connectionSummaries[share.id] ?? ShareConnectionSummary()
        summary.lastDiagnostic = safeDiagnostic
        if logLevel == .error || logLevel == .warning {
            summary.lastFailureAt = safeDiagnostic.timestamp
        }
        connectionSummaries[share.id] = summary

        if forceLog || isNewCause {
            appendLog(
                shareName: share.effectiveDisplayName,
                protocolLabel: share.protocolType.shortBadge,
                level: logLevel,
                message: logMessage ?? safeDiagnostic.summary,
                shareID: share.id,
                category: .diagnostic,
                diagnosticStage: safeDiagnostic.stage,
                statusCode: safeDiagnostic.statusCode
            )
        }
    }

    func clearDiagnostic(for shareID: UUID) {
        diagnostics.removeValue(forKey: shareID)
    }

    func recordConnectionSuccess(for share: ShareConfig, timestamp: Date = Date()) {
        clearDiagnostic(for: share.id)
        var summary = connectionSummaries[share.id] ?? ShareConnectionSummary()
        summary.lastConnectedAt = timestamp
        summary.lastDiagnostic = nil
        connectionSummaries[share.id] = summary
    }

    func appendLog(
        shareName: String,
        protocolLabel: String? = nil,
        level: LogEntry.Level,
        message: String,
        shareID: UUID? = nil,
        category: LogCategory? = nil,
        diagnosticStage: ConnectionFailureStage? = nil,
        statusCode: Int32? = nil,
        persistToHistory: Bool = true
    ) {
        let entry = logStore.append(
            shareName: shareName,
            protocolLabel: protocolLabel,
            level: level,
            message: message,
            shareID: shareID,
            category: category,
            diagnosticStage: diagnosticStage,
            statusCode: statusCode
        )

        if let shareID {
            var summary = connectionSummaries[shareID] ?? ShareConnectionSummary()
            switch category {
            case .connection:
                if level == .success {
                    summary.lastConnectedAt = entry.timestamp
                }
            case .disconnect:
                summary.lastDisconnectAt = entry.timestamp
            case .diagnostic:
                if level == .error || level == .warning {
                    summary.lastFailureAt = entry.timestamp
                }
            case .configuration, .system, .network, .credentials, nil:
                break
            }
            connectionSummaries[shareID] = summary
        }

        if persistToHistory {
            eventHistoryStore.enqueue(entry)
            persistedHistoryCount += 1
        }
    }
}
