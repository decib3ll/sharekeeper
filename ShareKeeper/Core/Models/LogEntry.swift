import Foundation

/// High-level category for persisted diagnostic and connection history entries.
///
/// The raw value is also used as the `os.Logger` category so that the in-app event
/// list and the native Unified Logging stream share one vocabulary.
nonisolated enum LogCategory: String, Codable, Hashable, CaseIterable, Sendable {
    case connection
    case disconnect
    case diagnostic
    case configuration
    case system
    case network
    case credentials

    /// Localized, human-readable category name used by the log browser and filters.
    var displayName: String {
        switch self {
        case .connection:
            return String(localized: "Connection")
        case .disconnect:
            return String(localized: "Disconnect")
        case .diagnostic:
            return String(localized: "Diagnostic")
        case .configuration:
            return String(localized: "Configuration")
        case .system:
            return String(localized: "System")
        case .network:
            return String(localized: "Network")
        case .credentials:
            return String(localized: "Credentials")
        }
    }

    var symbolName: String {
        switch self {
        case .connection:
            return "cable.connector"
        case .disconnect:
            return "cable.connector.slash"
        case .diagnostic:
            return "stethoscope"
        case .configuration:
            return "slider.horizontal.3"
        case .system:
            return "gearshape"
        case .network:
            return "network"
        case .credentials:
            return "key"
        }
    }
}

/// Timestamped diagnostic event recorded by the mount engine.
nonisolated struct LogEntry: Identifiable, Codable, Hashable, Sendable {
    enum Level: String, Codable, Hashable, CaseIterable, Sendable {
        case info
        case success
        case warning
        case error

        var symbolName: String {
            switch self {
            case .info:
                return "info.circle"
            case .success:
                return "checkmark.circle"
            case .warning:
                return "exclamationmark.triangle"
            case .error:
                return "xmark.octagon"
            }
        }

        /// Localized name used by the level filter and accessibility descriptions.
        var displayName: String {
            switch self {
            case .info:
                return String(localized: "Info")
            case .success:
                return String(localized: "Success")
            case .warning:
                return String(localized: "Warning")
            case .error:
                return String(localized: "Error")
            }
        }
    }

    let id: UUID
    let timestamp: Date
    let shareName: String
    let protocolLabel: String?
    let level: Level
    let message: String
    let shareID: UUID?
    let category: LogCategory?
    let diagnosticStage: ConnectionFailureStage?
    let statusCode: Int32?

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        shareName: String,
        protocolLabel: String? = nil,
        level: Level,
        message: String,
        shareID: UUID? = nil,
        category: LogCategory? = nil,
        diagnosticStage: ConnectionFailureStage? = nil,
        statusCode: Int32? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.shareName = shareName
        self.protocolLabel = protocolLabel
        self.level = level
        self.message = message
        self.shareID = shareID
        self.category = category
        self.diagnosticStage = diagnosticStage
        self.statusCode = statusCode
    }
}
