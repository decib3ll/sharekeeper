import Foundation

/// High-level category for persisted diagnostic and connection history entries.
nonisolated enum LogCategory: String, Codable, Hashable, Sendable {
    case connection
    case disconnect
    case diagnostic
    case configuration
    case system
    case network
    case credentials
}

/// Timestamped diagnostic event recorded by the mount engine.
nonisolated struct LogEntry: Identifiable, Codable, Hashable, Sendable {
    enum Level: String, Codable, Hashable, Sendable {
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
