import Foundation

/// Bounded in-memory log buffer used by the mount engine and the Logs settings tab.
nonisolated struct MountLogStore: Sendable {
    private(set) var entries: [LogEntry] = []
    private let maxCount: Int

    init(maxCount: Int = 50) {
        self.maxCount = maxCount
    }

    mutating func append(
        shareName: String,
        protocolLabel: String? = nil,
        level: LogEntry.Level,
        message: String,
        timestamp: Date = Date()
    ) {
        entries.insert(
            LogEntry(
                timestamp: timestamp,
                shareName: shareName,
                protocolLabel: protocolLabel,
                level: level,
                message: message
            ),
            at: 0
        )
        if entries.count > maxCount {
            entries.removeLast(entries.count - maxCount)
        }
    }

    mutating func clear() {
        entries.removeAll()
    }
}
