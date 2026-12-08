import Foundation
import os
@testable import ShareKeeper

/// Thread-safe in-memory `EventHistoryStoring` test double with call counts,
/// export inspection, write-failure simulation, and error injection.
nonisolated final class TestEventHistoryStore: EventHistoryStoring, @unchecked Sendable {
    enum FailureMode: Error, LocalizedError, Equatable {
        case clearFailed
        case exportFailed

        var errorDescription: String? {
            switch self {
            case .clearFailed:
                return "Simulated history clear failure"
            case .exportFailed:
                return "Simulated history export failure"
            }
        }
    }

    private struct State: Sendable {
        var entries: [LogEntry] = []
        var hydrateCallCount = 0
        var flushCallCount = 0
        var clearCallCount = 0
        var exportCallCount = 0
        var lastHydrateMaxRecentCount: Int?
        var lastExportedDocument: EventHistoryDocument?
        var failOnClear: Bool = false
        var failOnExport: Bool = false
        var customClearError: (any Error)?
        var customExportError: (any Error)?
    }

    nonisolated let retentionPolicy: EventHistoryRetentionPolicy
    private let nowProvider: @Sendable () -> Date
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let writeFailureHandlerLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    init(
        retentionPolicy: EventHistoryRetentionPolicy = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.retentionPolicy = retentionPolicy
        self.nowProvider = nowProvider
    }

    func setFailOnClear(_ shouldFail: Bool, error: (any Error)? = nil) {
        lock.withLock { state in
            state.failOnClear = shouldFail
            state.customClearError = error
        }
    }

    func setFailOnExport(_ shouldFail: Bool, error: (any Error)? = nil) {
        lock.withLock { state in
            state.failOnExport = shouldFail
            state.customExportError = error
        }
    }

    func seedEntries(_ entries: [LogEntry]) {
        let safeEntries = entries.map { DiagnosticRedactor.redact($0) }
        lock.withLock { state in
            state.entries.append(contentsOf: safeEntries)
        }
    }

    func recordedEntries() -> [LogEntry] {
        lock.withLock { state in
            state.entries.sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    func hydrateCallCount() -> Int {
        lock.withLock { $0.hydrateCallCount }
    }

    func flushCallCount() -> Int {
        lock.withLock { $0.flushCallCount }
    }

    func clearCallCount() -> Int {
        lock.withLock { $0.clearCallCount }
    }

    func exportCallCount() -> Int {
        lock.withLock { $0.exportCallCount }
    }

    func lastHydrateMaxRecentCount() -> Int? {
        lock.withLock { $0.lastHydrateMaxRecentCount }
    }

    func lastExportedDocument() -> EventHistoryDocument? {
        lock.withLock { $0.lastExportedDocument }
    }

    func triggerWriteFailure(_ reason: String = "Simulated disk write failure") {
        let handler = writeFailureHandlerLock.withLock { $0 }
        handler?(reason)
    }

    nonisolated func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {
        writeFailureHandlerLock.withLock { $0 = handler }
    }

    nonisolated func enqueue(_ entry: LogEntry) {
        let safe = DiagnosticRedactor.redact(entry)
        lock.withLock { state in
            state.entries.append(safe)
        }
    }

    func flush() async {
        lock.withLock { $0.flushCallCount += 1 }
    }

    func hydrate(maxRecentCount: Int, shares: [ShareConfig]) async -> EventHistoryHydration {
        let clampedCount = min(max(0, maxRecentCount), retentionPolicy.maxMemoryHydrationCount)
        let sorted = lock.withLock { state -> [LogEntry] in
            state.hydrateCallCount += 1
            state.lastHydrateMaxRecentCount = clampedCount
            return state.entries.sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
        let newest = Array(sorted.suffix(clampedCount).reversed())
        let summaries = EventHistorySummaryBuilder.buildSummaries(from: sorted, shares: shares)
        return EventHistoryHydration(
            recentEntries: newest,
            totalCount: sorted.count,
            connectionSummaries: summaries
        )
    }

    func loadAllEntries() async -> [LogEntry] {
        recordedEntries()
    }

    func retainedCount() async -> Int {
        lock.withLock { $0.entries.count }
    }

    func exportHistory(to url: URL, appVersion: String, osVersion: String) async throws -> Int {
        let snapshot = lock.withLock { state -> (entries: [LogEntry], shouldFail: Bool, customError: (any Error)?) in
            state.exportCallCount += 1
            let sorted = state.entries.sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            return (sorted.map { DiagnosticRedactor.redact($0) }, state.failOnExport, state.customExportError)
        }

        if snapshot.shouldFail {
            throw snapshot.customError ?? FailureMode.exportFailed
        }

        let document = EventHistoryDocument(
            exportedAt: nowProvider(),
            appVersion: appVersion,
            osVersion: osVersion,
            events: snapshot.entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        lock.withLock { $0.lastExportedDocument = document }
        return snapshot.entries.count
    }

    func clear() async throws {
        try lock.withLock { state in
            state.clearCallCount += 1
            if state.failOnClear {
                throw state.customClearError ?? FailureMode.clearFailed
            }
            state.entries.removeAll()
        }
    }
}
