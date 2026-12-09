import Foundation

/// Live runtime mount state tracked per configured share.
nonisolated enum MountStatus: Equatable, Sendable {
    case connected(mountPoint: URL)
    case connecting
    /// Configured but not attempted yet.
    case notMounted
    /// Was mounted or attempted, and is currently disconnected.
    case disconnected(lastError: String?)
    case unreachable
    case waitingForWiFi(requiredSSID: String)
    case error(String)

    var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self {
            return true
        }
        return false
    }

    var mountPoint: URL? {
        if case let .connected(url) = self {
            return url
        }
        return nil
    }

    var statusText: String {
        switch self {
        case let .connected(mountPoint):
            return String(localized: "Connected (\(mountPoint.lastPathComponent))")
        case .connecting:
            return String(localized: "Connecting…")
        case .notMounted:
            return String(localized: "Not mounted")
        case let .disconnected(lastError):
            if let lastError, !lastError.isEmpty {
                return String(localized: "Disconnected — \(lastError)")
            }
            return String(localized: "Disconnected")
        case .unreachable:
            return String(localized: "Unreachable")
        case let .waitingForWiFi(requiredSSID):
            return String(localized: "Waiting for Wi-Fi “\(requiredSSID)”")
        case let .error(message):
            return String(localized: "Error — \(message)")
        }
    }

    var shortLabel: String {
        switch self {
        case .connected:
            return String(localized: "Connected")
        case .connecting:
            return String(localized: "Connecting")
        case .notMounted:
            return String(localized: "Not Mounted")
        case .disconnected:
            return String(localized: "Disconnected")
        case .unreachable:
            return String(localized: "Unreachable")
        case .waitingForWiFi:
            return String(localized: "Wrong Wi-Fi")
        case .error:
            return String(localized: "Error")
        }
    }

    var symbolName: String {
        switch self {
        case .connected:
            return "checkmark.circle.fill"
        case .connecting:
            return "arrow.triangle.2.circlepath.circle.fill"
        case .notMounted:
            return "externaldrive"
        case .disconnected:
            return "xmark.circle.fill"
        case .unreachable:
            return "wifi.slash"
        case .waitingForWiFi:
            return "wifi.exclamationmark"
        case .error:
            return "exclamationmark.triangle.fill"
        }
    }
}

/// Configurable background watchdog polling interval.
nonisolated enum WatchdogInterval: Int, CaseIterable, Identifiable, Codable, Sendable {
    case fifteenSeconds = 15
    case thirtySeconds = 30
    case sixtySeconds = 60

    var id: Int { rawValue }

    var label: String {
        String(localized: "\(rawValue) seconds")
    }
}

/// Granular user notification preferences (disabled by default until opted in).
nonisolated struct NotificationPreferences: Equatable, Codable, Sendable {
    var isEnabled: Bool
    var notifyOnUnexpectedDisconnect: Bool
    var notifyOnRecovery: Bool
    var notifyOnPersistentFailure: Bool

    init(
        isEnabled: Bool = false,
        notifyOnUnexpectedDisconnect: Bool = true,
        notifyOnRecovery: Bool = true,
        notifyOnPersistentFailure: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.notifyOnUnexpectedDisconnect = notifyOnUnexpectedDisconnect
        self.notifyOnRecovery = notifyOnRecovery
        self.notifyOnPersistentFailure = notifyOnPersistentFailure
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case notifyOnUnexpectedDisconnect
        case notifyOnRecovery
        case notifyOnPersistentFailure
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        notifyOnUnexpectedDisconnect = try container.decodeIfPresent(Bool.self, forKey: .notifyOnUnexpectedDisconnect) ?? true
        notifyOnRecovery = try container.decodeIfPresent(Bool.self, forKey: .notifyOnRecovery) ?? true
        notifyOnPersistentFailure = try container.decodeIfPresent(Bool.self, forKey: .notifyOnPersistentFailure) ?? true
    }
}

/// User-facing persisted application preferences.
nonisolated struct AppPreferences: Equatable, Codable, Sendable {
    var watchdogInterval: WatchdogInterval
    var notifications: NotificationPreferences

    init(
        watchdogInterval: WatchdogInterval = .thirtySeconds,
        notifications: NotificationPreferences = NotificationPreferences()
    ) {
        self.watchdogInterval = watchdogInterval
        self.notifications = notifications
    }

    private enum CodingKeys: String, CodingKey {
        case watchdogInterval
        case notifications
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        watchdogInterval = try container.decodeIfPresent(WatchdogInterval.self, forKey: .watchdogInterval) ?? .thirtySeconds
        notifications = try container.decodeIfPresent(NotificationPreferences.self, forKey: .notifications) ?? NotificationPreferences()
    }
}

/// Result returned by ShareEditorView's Test Connection action and Configuration Assistant probes.
nonisolated struct ConnectionTestResult: Equatable, Sendable {
    let success: Bool
    let message: String
    let failureStage: ConnectionFailureStage?
    let diagnostic: ConnectionDiagnostic?

    init(
        success: Bool,
        message: String,
        failureStage: ConnectionFailureStage? = nil,
        diagnostic: ConnectionDiagnostic? = nil
    ) {
        self.success = success
        self.message = message
        self.failureStage = failureStage
        self.diagnostic = diagnostic
    }
}

/// Live retry-backoff metadata tracked per share.
nonisolated struct ShareRetryState: Equatable, Sendable {
    let attempt: Int
    let consecutiveFailures: Int
    let nextRetryDate: Date?
    let isExhausted: Bool
}

/// Immutable snapshot pushed from `MountEngine` to `@MainActor` UI state.
nonisolated struct MountEngineSnapshot: Equatable, Sendable {
    let shares: [ShareConfig]
    let statuses: [UUID: MountStatus]
    let connectedMountPoints: [UUID: [URL]]
    let retryStates: [UUID: ShareRetryState]
    let diagnostics: [UUID: ConnectionDiagnostic]
    let connectionSummaries: [UUID: ShareConnectionSummary]
    let logs: [LogEntry]
    let persistedHistoryCount: Int
    let preferences: AppPreferences
    let networkSummary: String
    let isCheckingAll: Bool

    init(
        shares: [ShareConfig],
        statuses: [UUID: MountStatus],
        connectedMountPoints: [UUID: [URL]] = [:],
        retryStates: [UUID: ShareRetryState] = [:],
        diagnostics: [UUID: ConnectionDiagnostic] = [:],
        connectionSummaries: [UUID: ShareConnectionSummary] = [:],
        logs: [LogEntry],
        persistedHistoryCount: Int = 0,
        preferences: AppPreferences,
        networkSummary: String,
        isCheckingAll: Bool
    ) {
        self.shares = shares
        self.statuses = statuses
        self.connectedMountPoints = connectedMountPoints
        self.retryStates = retryStates
        self.diagnostics = diagnostics
        self.connectionSummaries = connectionSummaries
        self.logs = logs
        self.persistedHistoryCount = persistedHistoryCount
        self.preferences = preferences
        self.networkSummary = networkSummary
        self.isCheckingAll = isCheckingAll
    }

    static let empty = MountEngineSnapshot(
        shares: [],
        statuses: [:],
        connectedMountPoints: [:],
        retryStates: [:],
        diagnostics: [:],
        connectionSummaries: [:],
        logs: [],
        persistedHistoryCount: 0,
        preferences: AppPreferences(),
        networkSummary: String(localized: "Checking network…"),
        isCheckingAll: false
    )
}
