import AppKit
import Foundation
import Observation

/// `@MainActor` bridge connecting `MountEngine` snapshots and actions to AppKit controllers.
///
/// State lives in exactly one place: the observable `snapshot`. Everything else is a
/// derived accessor, so a view can never read a half-updated mix of fields.
@Observable
@MainActor
final class AppViewModel {
    private static let logDateFormatter = ISO8601DateFormatter()

    /// The single source of UI truth. Written only from the engine snapshot stream.
    private(set) var snapshot = MountEngineSnapshot.empty

    /// Bumped on every system volume mount/unmount. Panes that show live mounts (the share
    /// list sidebar, the adoption editor) read this so they can refresh without owning their
    /// own `NSWorkspace` observer.
    private(set) var volumeRevision = 0

    @ObservationIgnored private let engine: MountEngine
    @ObservationIgnored private let volumeMonitor: (any VolumeObserving)?
    @ObservationIgnored private let serviceDiscoverer: (any ServiceDiscovering)?
    @ObservationIgnored private let discoveryCacheStore: DiscoveryCacheStore
    @ObservationIgnored private let updateService: UpdateService?
    @ObservationIgnored private let updateSettings: UpdateSettingsStore
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var engineStartTask: Task<Void, Never>?
    @ObservationIgnored private var volumeTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?

    /// Newest release found by the most recent *automatic* check; drives the popover badge.
    private(set) var availableUpdate: ReleaseInfo?
    private(set) var lastUpdateCheckDate: Date?
    private(set) var isCheckingForUpdates = false
    private(set) var automaticUpdateChecksEnabled = false

    var shares: [ShareConfig] { snapshot.shares }
    var statuses: [UUID: MountStatus] { snapshot.statuses }
    var connectedMountPoints: [UUID: [URL]] { snapshot.connectedMountPoints }
    var retryStates: [UUID: ShareRetryState] { snapshot.retryStates }
    var diagnostics: [UUID: ConnectionDiagnostic] { snapshot.diagnostics }
    var connectionSummaries: [UUID: ShareConnectionSummary] { snapshot.connectionSummaries }
    var logs: [LogEntry] { snapshot.logs }
    var persistedHistoryCount: Int { snapshot.persistedHistoryCount }
    var preferences: AppPreferences { snapshot.preferences }
    var networkSummary: String { snapshot.networkSummary }
    var isCheckingAll: Bool { snapshot.isCheckingAll }

    init(
        engine: MountEngine,
        volumeMonitor: (any VolumeObserving)? = nil,
        serviceDiscoverer: (any ServiceDiscovering)? = nil,
        discoveryCacheStore: DiscoveryCacheStore = DiscoveryCacheStore(),
        updateService: UpdateService? = nil,
        updateSettings: UpdateSettingsStore = UpdateSettingsStore()
    ) {
        self.engine = engine
        self.volumeMonitor = volumeMonitor
        self.serviceDiscoverer = serviceDiscoverer
        self.discoveryCacheStore = discoveryCacheStore
        self.updateService = updateService
        self.updateSettings = updateSettings
        self.automaticUpdateChecksEnabled = updateSettings.automaticChecksEnabled
        self.lastUpdateCheckDate = updateSettings.lastCheckDate
    }

    func status(for share: ShareConfig) -> MountStatus {
        statuses[share.id] ?? .disconnected(lastError: nil)
    }

    func retryState(for share: ShareConfig) -> ShareRetryState? {
        retryStates[share.id]
    }

    func diagnostic(for share: ShareConfig) -> ConnectionDiagnostic? {
        diagnostics[share.id]
    }

    func connectionSummary(for share: ShareConfig) -> ShareConnectionSummary? {
        connectionSummaries[share.id]
    }

    func mountPoints(for share: ShareConfig) -> [URL] {
        let tracked = connectedMountPoints[share.id] ?? []
        if !tracked.isEmpty {
            return tracked
        }
        if let primary = status(for: share).mountPoint {
            return [primary]
        }
        return []
    }

    // MARK: - Lifecycle

    func start() {
        startObserving()
        startObservingVolumes()
        startUpdateTask()
        guard engineStartTask == nil else { return }
        engineStartTask = Task { [engine] in
            await engine.start()
        }
    }

    func stop() async {
        observationTask?.cancel()
        observationTask = nil
        volumeTask?.cancel()
        volumeTask = nil
        updateTask?.cancel()
        updateTask = nil
        engineStartTask?.cancel()
        engineStartTask = nil
        await serviceDiscoverer?.stop()
        await engine.stop()
    }

    private func startObservingVolumes() {
        guard volumeTask == nil, let volumeMonitor else { return }
        volumeTask = Task { [weak self] in
            for await change in volumeMonitor.volumeChanges() {
                guard !Task.isCancelled, let self else { break }
                self.recordVolumeChange(change)
            }
        }
    }

    /// Advances the revision counter that mount-aware panes observe.
    func recordVolumeChange(_ change: VolumeChange) {
        volumeRevision += 1
    }

    private func startObserving() {
        guard observationTask == nil else { return }
        observationTask = Task { [weak self, engine] in
            let stream = await engine.snapshots()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                // The engine already coalesces identical snapshots, so every value here
                // is a real delta. One assignment wakes every Observation consumer.
                self.snapshot = snapshot
            }
        }
    }

    // MARK: - Share Actions

    func mountAll() async {
        await engine.mountAll()
    }

    func mountShare(_ share: ShareConfig) async {
        await engine.mountShare(id: share.id, forceRetry: true)
    }

    func unmountShare(_ share: ShareConfig) async {
        await engine.unmountShare(id: share.id)
    }

    func toggleMount(for share: ShareConfig) async {
        await engine.toggleMount(for: share.id)
    }

    func retryShareNow(_ share: ShareConfig) async {
        await engine.retryShareNow(id: share.id)
    }

    @discardableResult
    func setAutoReconnectPaused(_ paused: Bool, for share: ShareConfig) async -> ShareMutationResult {
        await engine.setAutoReconnectPaused(paused, for: share.id)
    }

    @discardableResult
    func toggleAutoReconnectPaused(for share: ShareConfig) async -> ShareMutationResult {
        await engine.setAutoReconnectPaused(!share.isAutoReconnectPaused, for: share.id)
    }

    func openInFinder(for share: ShareConfig) {
        for mountPoint in mountPoints(for: share) {
            NSWorkspace.shared.open(mountPoint)
        }
    }

    // MARK: - Share CRUD & Testing

    func loadPassword(for shareID: UUID) async -> CredentialLoadResult {
        await engine.loadPassword(for: shareID)
    }

    func addOrUpdateShare(_ share: ShareConfig, password: String?) async -> ShareMutationResult {
        await engine.addOrUpdateShare(share, password: password)
    }

    func adoptShare(_ share: ShareConfig, password: String?, adoptedMountPoint: URL) async -> ShareMutationResult {
        await engine.adoptShare(share, password: password, adoptedMountPoint: adoptedMountPoint)
    }

    func deleteShare(_ share: ShareConfig) async -> ShareMutationResult {
        await engine.deleteShare(id: share.id)
    }

    func discoverActiveMountCandidates() async -> [ActiveMountCandidate] {
        await engine.discoverActiveMountCandidates()
    }

    func isMountStillActive(at mountPoint: URL, protocolType: ShareProtocol? = nil) async -> Bool {
        await engine.isMountStillActive(at: mountPoint, protocolType: protocolType)
    }

    func testConnection(
        for share: ShareConfig,
        password: String,
        existingMountPoint: URL? = nil
    ) async -> ConnectionTestResult {
        await engine.testConnection(
            for: share,
            password: password,
            trackedMountPointOverride: existingMountPoint
        )
    }

    // MARK: - Discovery & Configuration Assistant

    var hasServiceDiscoverer: Bool { serviceDiscoverer != nil }

    func discoveryEvents() -> AsyncStream<DiscoveryEvent> {
        guard let serviceDiscoverer else {
            return AsyncStream { continuation in
                continuation.yield(.state(.idle))
                continuation.finish()
            }
        }
        return serviceDiscoverer.events()
    }

    func startDiscoveryScan() async {
        await serviceDiscoverer?.start()
    }

    func stopDiscoveryScan() async {
        await serviceDiscoverer?.stop()
    }

    func loadDiscoveryCacheEntries() async -> [DiscoveryCacheEntry] {
        (try? await discoveryCacheStore.loadEntries()) ?? []
    }

    @discardableResult
    func persistDiscoveryCache(liveServers: [DiscoveredServer]) async -> [DiscoveryCacheEntry] {
        (try? await discoveryCacheStore.upsertLiveServers(liveServers)) ?? []
    }

    @discardableResult
    func recordDiscoveredPathHints(
        _ paths: [String],
        for server: DiscoveredServer
    ) async -> [DiscoveryCacheEntry] {
        (try? await discoveryCacheStore.recordPathHints(paths, for: server)) ?? []
    }

    func enumerateSMBSharePaths(
        for server: DiscoveredServer,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> SMBShareEnumerationResult {
        let result = await engine.enumerateSMBSharePaths(
            for: server,
            username: username,
            password: password,
            isGuest: isGuest
        )
        if case let .paths(paths) = result {
            await recordDiscoveredPathHints(paths, for: server)
        }
        return result
    }

    func addBatchAssistantShares(_ entries: [AssistantBatchEntry]) async -> AssistantBatchAddResult {
        await engine.addBatchAssistantShares(entries)
    }

    // MARK: - Preferences & Logs

    func updateWatchdogInterval(_ interval: WatchdogInterval) async {
        await engine.updateWatchdogInterval(interval)
    }

    @discardableResult
    func updateNotificationPreferences(_ newPreferences: NotificationPreferences) async -> NotificationPreferences {
        await engine.updateNotificationPreferences(newPreferences)
    }

    func notificationAuthorizationStatus() async -> NotificationAuthorizationStatus {
        await engine.notificationAuthorizationStatus()
    }

    @discardableResult
    func requestNotificationAuthorization() async -> Bool {
        await engine.requestNotificationAuthorization()
    }

    @discardableResult
    func clearLogs(includeHistory: Bool = true) async -> Bool {
        await engine.clearLogs(includeHistory: includeHistory)
    }

    func exportEventHistory(to url: URL) async throws -> Int {
        try await engine.exportEventHistory(to: url)
    }

    func flushEventHistory() async {
        await engine.flushEventHistory()
    }

    var currentSnapshot: MountEngineSnapshot { snapshot }

    // MARK: - Updates

    /// The check uses the same hardcoded anonymous GETs automatically; only the toggle gates them.
    var updateContext: (channel: AppBuildMetadata.Channel, installSource: InstallSource)? {
        updateService?.context
    }

    var hasUpdateService: Bool { updateService != nil }

    @discardableResult
    func setAutomaticUpdateChecksEnabled(_ enabled: Bool) -> Bool {
        updateSettings.automaticChecksEnabled = enabled
        automaticUpdateChecksEnabled = enabled
        return enabled
    }

    /// Explicit, user-initiated check. Never shows modals on its own; the caller renders feedback.
    @discardableResult
    func checkForUpdates() async -> UpdateStatus? {
        guard let updateService, !isCheckingForUpdates else { return nil }
        isCheckingForUpdates = true
        defer { isCheckingForUpdates = false }
        let status = await updateService.check(explicit: true)
        lastUpdateCheckDate = updateSettings.lastCheckDate
        return status
    }

    /// One long-lived cancellable task (no per-feature timers): initial delay after launch,
    /// then a slow heartbeat whose 24h gate lives in persisted state. Sleep/wake simply resumes
    /// the loop; the persisted last-check date prevents a wake-triggered double fetch, and
    /// `start()`/`stop()` keep exactly one task alive.
    private func startUpdateTask() {
        guard updateTask == nil, updateService != nil else { return }
        updateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(UpdateService.launchDelaySeconds))
            while !Task.isCancelled {
                await self?.runAutomaticUpdateCheckIfNeeded()
                try? await Task.sleep(for: .seconds(UpdateService.heartbeatSeconds))
            }
        }
    }

    private func runAutomaticUpdateCheckIfNeeded() async {
        guard updateSettings.automaticChecksEnabled, let updateService else { return }
        guard UpdateService.automaticCheckIsDue(
            now: Date(),
            lastCheckDate: updateSettings.lastCheckDate
        ) else {
            return
        }
        let status = await updateService.check(explicit: false)
        lastUpdateCheckDate = updateSettings.lastCheckDate
        applyAutomaticCheckResult(status)
    }

    /// Folds an automatic-check outcome into the passive badge state. Explicit checks never
    /// touch the badge; their result is shown to the user directly.
    func applyAutomaticCheckResult(_ status: UpdateStatus) {
        switch status {
        case .available(let release):
            availableUpdate = release
        case .upToDate, .upToDateButCaskMayLag:
            availableUpdate = nil
        case .networkError, .sourceUnavailable:
            // A failed check does not prove the badge's release is gone; keep it until a
            // successful check clears it.
            break
        }
    }

    func diagnosticReport(forShareID shareID: UUID? = nil) -> String {
        DiagnosticReportBuilder.buildReport(
            snapshot: currentSnapshot,
            focusShareID: shareID,
            retentionPolicy: engine.historyRetentionPolicy
        )
    }

    // MARK: - Configuration Import & Export

    func countSharesWithSavedCredentials() async -> Result<ConfigurationCredentialSummary, ConfigurationTransferError> {
        await engine.countSharesWithSavedCredentials()
    }

    func makeConfigurationExport(
        includePreferences: Bool = true,
        includeCredentials: Bool,
        passphrase: String?
    ) async -> Result<ConfigurationExportOutput, ConfigurationTransferError> {
        await engine.makeConfigurationExport(
            includePreferences: includePreferences,
            includeCredentials: includeCredentials,
            passphrase: passphrase
        )
    }

    func exportConfiguration(
        to url: URL,
        includePreferences: Bool = true,
        includeCredentials: Bool,
        passphrase: String?
    ) async -> Result<ConfigurationExportOutput, ConfigurationTransferError> {
        await engine.exportConfiguration(
            to: url,
            includePreferences: includePreferences,
            includeCredentials: includeCredentials,
            passphrase: passphrase
        )
    }

    func readConfigurationFile(at url: URL) async -> Result<Data, ConfigurationTransferError> {
        await engine.readConfigurationFile(at: url)
    }

    func previewConfigurationImport(
        data: Data,
        passphrase: String?,
        allowMissingDecryptedCredentials: Bool = false
    ) async -> Result<ConfigurationImportPreview, ConfigurationTransferError> {
        await engine.previewConfigurationImport(
            data: data,
            passphrase: passphrase,
            allowMissingDecryptedCredentials: allowMissingDecryptedCredentials
        )
    }

    func cancelConfigurationImportPreview(id previewID: UUID) async {
        await engine.cancelConfigurationImportPreview(id: previewID)
    }

    func applyConfigurationImport(_ plan: ConfigurationImportPlan) async -> ConfigurationImportResult {
        await engine.applyConfigurationImport(plan)
    }

    func formattedLogsText() -> String {
        formattedLogsText(for: logs)
    }

    func formattedLogsText(for entries: [LogEntry]) -> String {
        entries.map { entry in
            let proto = entry.protocolLabel.map { " [\($0)]" } ?? ""
            return "[\(Self.logDateFormatter.string(from: entry.timestamp))] [\(entry.level.rawValue.uppercased())]\(proto) [\(entry.shareName)] \(entry.message)"
        }
        .joined(separator: "\n")
    }
}
