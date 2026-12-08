import Foundation

/// Bounded in-memory log buffer used by the mount engine and the Logs settings tab.
nonisolated struct MountLogStore: Sendable {
    private(set) var entries: [LogEntry] = []
    private let maxCount: Int

    init(maxCount: Int = 50) {
        self.maxCount = max(1, maxCount)
    }

    @discardableResult
    mutating func append(
        id: UUID = UUID(),
        shareName: String,
        protocolLabel: String? = nil,
        level: LogEntry.Level,
        message: String,
        timestamp: Date = Date(),
        shareID: UUID? = nil,
        category: LogCategory? = nil,
        diagnosticStage: ConnectionFailureStage? = nil,
        statusCode: Int32? = nil
    ) -> LogEntry {
        let entry = DiagnosticRedactor.redact(
            LogEntry(
                id: id,
                timestamp: timestamp,
                shareName: shareName,
                protocolLabel: protocolLabel,
                level: level,
                message: message,
                shareID: shareID,
                category: category,
                diagnosticStage: diagnosticStage,
                statusCode: statusCode
            )
        )
        entries.insert(entry, at: 0)
        if entries.count > maxCount {
            entries.removeLast(entries.count - maxCount)
        }
        return entry
    }

    /// Hydrates up to `maxCount` newest unique entries (e.g. from persisted history on launch),
    /// preserving any newer events already recorded in memory without duplicating IDs.
    mutating func hydrate(with persistedEntries: [LogEntry]) {
        guard !persistedEntries.isEmpty else { return }
        var seen: Set<UUID> = []
        var merged: [LogEntry] = []
        merged.reserveCapacity(min(maxCount, entries.count + persistedEntries.count))

        for entry in entries + persistedEntries {
            let safe = DiagnosticRedactor.redact(entry)
            if seen.insert(safe.id).inserted {
                merged.append(safe)
            }
        }

        merged.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return lhs.id.uuidString > rhs.id.uuidString
        }

        if merged.count > maxCount {
            merged.removeLast(merged.count - maxCount)
        }
        entries = merged
    }

    mutating func clear() {
        entries.removeAll()
    }
}
