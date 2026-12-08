import AppKit
import Foundation

/// `@MainActor` bridge connecting `MountEngine` snapshots and actions to AppKit controllers.
@MainActor
final class AppViewModel {
    private static let logDateFormatter = ISO8601DateFormatter()

    private(set) var shares: [ShareConfig] = []
    private(set) var statuses: [UUID: MountStatus] = [:]
    private(set) var connectedMountPoints: [UUID: [URL]] = [:]
    private(set) var retryStates: [UUID: ShareRetryState] = [:]
    private(set) var diagnostics: [UUID: ConnectionDiagnostic] = [:]
    private(set) var connectionSummaries: [UUID: ShareConnectionSummary] = [:]
    private(set) var logs: [LogEntry] = []
    private(set) var persistedHistoryCount = 0
    private(set) var preferences = AppPreferences()
    private(set) var networkSummary = String(localized: "Checking network…")
    private(set) var isCheckingAll = false

    private let engine: MountEngine
    private var observationTask: Task<Void, Never>?
    private var observers: [UUID: @MainActor () -> Void] = [:]

    init(engine: MountEngine) {
        self.engine = engine
    }

    @discardableResult
    func addObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers() {
        for handler in observers.values {
            handler()
        }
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
        Task {
            await engine.start()
        }
    }

    func stop() async {
        observationTask?.cancel()
        observationTask = nil
        observers.removeAll()
        await engine.stop()
    }

    private func startObserving() {
        guard observationTask == nil else { return }
        observationTask = Task { [weak self, engine] in
            let stream = await engine.snapshots()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                var changed = false
                if self.shares != snapshot.shares {
                    self.shares = snapshot.shares
                    changed = true
                }
                if self.statuses != snapshot.statuses {
                    self.statuses = snapshot.statuses
                    changed = true
                }
                if self.connectedMountPoints != snapshot.connectedMountPoints {
                    self.connectedMountPoints = snapshot.connectedMountPoints
                    changed = true
                }
                if self.retryStates != snapshot.retryStates {
                    self.retryStates = snapshot.retryStates
                    changed = true
                }
                if self.diagnostics != snapshot.diagnostics {
                    self.diagnostics = snapshot.diagnostics
                    changed = true
                }
                if self.connectionSummaries != snapshot.connectionSummaries {
                    self.connectionSummaries = snapshot.connectionSummaries
                    changed = true
                }
                if self.logs != snapshot.logs {
                    self.logs = snapshot.logs
                    changed = true
                }
                if self.persistedHistoryCount != snapshot.persistedHistoryCount {
                    self.persistedHistoryCount = snapshot.persistedHistoryCount
                    changed = true
                }
                if self.preferences != snapshot.preferences {
                    self.preferences = snapshot.preferences
                    changed = true
                }
                if self.networkSummary != snapshot.networkSummary {
                    self.networkSummary = snapshot.networkSummary
                    changed = true
                }
                if self.isCheckingAll != snapshot.isCheckingAll {
                    self.isCheckingAll = snapshot.isCheckingAll
                    changed = true
                }
                if changed {
                    self.notifyObservers()
                }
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

    var currentSnapshot: MountEngineSnapshot {
        MountEngineSnapshot(
            shares: shares,
            statuses: statuses,
            connectedMountPoints: connectedMountPoints,
            retryStates: retryStates,
            diagnostics: diagnostics,
            connectionSummaries: connectionSummaries,
            logs: logs,
            persistedHistoryCount: persistedHistoryCount,
            preferences: preferences,
            networkSummary: networkSummary,
            isCheckingAll: isCheckingAll
        )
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
        logs.map { entry in
            let proto = entry.protocolLabel.map { " [\($0)]" } ?? ""
            return "[\(Self.logDateFormatter.string(from: entry.timestamp))] [\(entry.level.rawValue.uppercased())]\(proto) [\(entry.shareName)] \(entry.message)"
        }
        .joined(separator: "\n")
    }
}
