import AppKit
import Foundation
import Observation

/// `@Observable` `@MainActor` bridge connecting `MountEngine` snapshots and actions to SwiftUI views.
@Observable
@MainActor
final class AppViewModel {
    private(set) var shares: [ShareConfig] = []
    private(set) var statuses: [UUID: MountStatus] = [:]
    private(set) var logs: [LogEntry] = []
    private(set) var preferences = AppPreferences()
    private(set) var networkSummary = String(localized: "Checking network…")
    private(set) var isCheckingAll = false

    private let engine: MountEngine
    private var observationTask: Task<Void, Never>?

    init(engine: MountEngine) {
        self.engine = engine
    }

    func status(for share: ShareConfig) -> MountStatus {
        statuses[share.id] ?? .disconnected(lastError: nil)
    }

    // MARK: - Lifecycle

    func start() {
        startObserving()
        Task {
            await engine.start()
        }
    }

    private func startObserving() {
        guard observationTask == nil else { return }
        observationTask = Task { [weak self, engine] in
            let stream = await engine.snapshots()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                self.shares = snapshot.shares
                self.statuses = snapshot.statuses
                self.logs = snapshot.logs
                self.preferences = snapshot.preferences
                self.networkSummary = snapshot.networkSummary
                self.isCheckingAll = snapshot.isCheckingAll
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

    func openInFinder(for share: ShareConfig) {
        if let mountPoint = status(for: share).mountPoint {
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

    func deleteShare(_ share: ShareConfig) async -> ShareMutationResult {
        await engine.deleteShare(id: share.id)
    }

    func testConnection(for share: ShareConfig, password: String) async -> ConnectionTestResult {
        await engine.testConnection(for: share, password: password)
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

    func clearLogs() async {
        await engine.clearLogs()
    }

    func formattedLogsText() -> String {
        let formatter = ISO8601DateFormatter()
        return logs.map { entry in
            let proto = entry.protocolLabel.map { " [\($0)]" } ?? ""
            return "[\(formatter.string(from: entry.timestamp))] [\(entry.level.rawValue.uppercased())]\(proto) [\(entry.shareName)] \(entry.message)"
        }
        .joined(separator: "\n")
    }
}
