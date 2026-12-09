import Foundation
import os

/// Centralized Unified Logging entry point.
///
/// Every `os.Logger` in ShareKeeper is created here so the app writes a consistent
/// `subsystem`/`category` hierarchy that can be filtered in Console.app or with
/// `log stream`. Dynamic user content (share names, paths, server messages) is
/// logged as private data; stable metadata (category, protocol, diagnostic stage,
/// status code) is public so support logs remain useful without exposing secrets.
nonisolated enum AppLog {
    /// Reverse-DNS identifier shared by every Unified Logging category.
    static let subsystem = "org.codeberg.bell.sharekeeper"

    // MARK: - Persisted event categories

    static let connection = Logger(subsystem: subsystem, category: LogCategory.connection.rawValue)
    static let disconnect = Logger(subsystem: subsystem, category: LogCategory.disconnect.rawValue)
    static let diagnostic = Logger(subsystem: subsystem, category: LogCategory.diagnostic.rawValue)
    static let configuration = Logger(subsystem: subsystem, category: LogCategory.configuration.rawValue)
    static let system = Logger(subsystem: subsystem, category: LogCategory.system.rawValue)
    static let network = Logger(subsystem: subsystem, category: LogCategory.network.rawValue)
    static let credentials = Logger(subsystem: subsystem, category: LogCategory.credentials.rawValue)
    static let general = Logger(subsystem: subsystem, category: "general")

    // MARK: - Internal diagnostics

    static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    static let mounting = Logger(subsystem: subsystem, category: "mounting")
    static let netFS = Logger(subsystem: subsystem, category: "netfs")
    static let eventHistory = Logger(subsystem: subsystem, category: "event-history")
    static let notifications = Logger(subsystem: subsystem, category: "notifications")
    static let keychain = Logger(subsystem: subsystem, category: "keychain")
    static let settings = Logger(subsystem: subsystem, category: "settings")
    static let updates = Logger(subsystem: subsystem, category: "updates")

    /// Used for performance intervals around reconciliation and mount work.
    static let signposter = OSSignposter(subsystem: subsystem, category: "performance")

    /// Returns the category-specific logger used for a persisted event.
    static func logger(for category: LogCategory?) -> Logger {
        switch category {
        case .connection:
            return connection
        case .disconnect:
            return disconnect
        case .diagnostic:
            return diagnostic
        case .configuration:
            return configuration
        case .system:
            return system
        case .network:
            return network
        case .credentials:
            return credentials
        case nil:
            return general
        }
    }

    /// Mirrors a redacted in-app event into the Unified Logging System.
    ///
    /// The event message and share name stay private. The remaining fields are
    /// stable, non-secret identifiers that make `log show`/Console filtering easy.
    static func record(_ entry: LogEntry) {
        let logger = logger(for: entry.category)
        let shareName = entry.shareName
        let protocolLabel = entry.protocolLabel ?? "none"
        let category = entry.category?.rawValue ?? "general"
        let stage = entry.diagnosticStage?.rawValue ?? "none"
        let statusCode = entry.statusCode.map(String.init) ?? "none"

        logger.log(
            level: entry.level.osLogType,
            "\(entry.message, privacy: .private) [share=\(shareName, privacy: .private) protocol=\(protocolLabel, privacy: .public) category=\(category, privacy: .public) stage=\(stage, privacy: .public) status=\(statusCode, privacy: .public)]"
        )
    }
}

extension LogEntry.Level {
    /// Maps ShareKeeper's presentation levels onto recommended `OSLogType` values.
    nonisolated var osLogType: OSLogType {
        switch self {
        case .info, .success:
            return .info
        case .warning:
            return .default
        case .error:
            return .error
        }
    }
}
