import Foundation
import os

/// Retention and rotation bounds for persistent event history on disk.
nonisolated struct EventHistoryRetentionPolicy: Equatable, Sendable {
    let maxFileSizeBytes: Int
    let maxRotatedFiles: Int
    let maxAgeDays: Int
    let maxMemoryHydrationCount: Int
    let maxPendingQueueCount: Int

    static let `default` = EventHistoryRetentionPolicy(
        maxFileSizeBytes: 2 * 1024 * 1024,
        maxRotatedFiles: 3,
        maxAgeDays: 30,
        maxMemoryHydrationCount: 50,
        maxPendingQueueCount: 256
    )

    init(
        maxFileSizeBytes: Int = 2 * 1024 * 1024,
        maxRotatedFiles: Int = 3,
        maxAgeDays: Int = 30,
        maxMemoryHydrationCount: Int = 50,
        maxPendingQueueCount: Int = 256
    ) {
        self.maxFileSizeBytes = max(256, maxFileSizeBytes)
        self.maxRotatedFiles = max(0, maxRotatedFiles)
        self.maxAgeDays = max(1, maxAgeDays)
        self.maxMemoryHydrationCount = max(1, maxMemoryHydrationCount)
        self.maxPendingQueueCount = max(16, maxPendingQueueCount)
    }
}

/// Versioned JSON document produced when exporting retained event history.
nonisolated struct EventHistoryDocument: Codable, Equatable, Sendable {
    static let formatIdentifier = "org.codeberg.bell.sharekeeper.event-history"
    static let currentVersion = 1

    let format: String
    let version: Int
    let exportedAt: Date
    let appVersion: String
    let osVersion: String
    let events: [LogEntry]

    init(
        format: String = EventHistoryDocument.formatIdentifier,
        version: Int = EventHistoryDocument.currentVersion,
        exportedAt: Date = Date(),
        appVersion: String,
        osVersion: String,
        events: [LogEntry]
    ) {
        self.format = format
        self.version = version
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.events = events
    }
}

/// Startup hydration payload containing the newest 50 entries and per-share connection summaries.
nonisolated struct EventHistoryHydration: Equatable, Sendable {
    let recentEntries: [LogEntry]
    let totalCount: Int
    let connectionSummaries: [UUID: ShareConnectionSummary]
}

nonisolated protocol EventHistoryStoring: Sendable {
    var retentionPolicy: EventHistoryRetentionPolicy { get }
    nonisolated func enqueue(_ entry: LogEntry)
    nonisolated func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?)
    func flush() async
    func hydrate(maxRecentCount: Int, shares: [ShareConfig]) async -> EventHistoryHydration
    func loadAllEntries() async -> [LogEntry]
    func retainedCount() async -> Int
    func exportHistory(to url: URL, appVersion: String, osVersion: String) async throws -> Int
    func clear() async throws
}

/// Fast in-memory fallback history store used when tests construct `MountEngine` without a temp directory.
actor InMemoryEventHistoryStore: EventHistoryStoring {
    nonisolated let retentionPolicy: EventHistoryRetentionPolicy
    private let maxStoredEntries: Int
    private nonisolated let entriesLock: OSAllocatedUnfairLock<[LogEntry]>

    init(retentionPolicy: EventHistoryRetentionPolicy = .default) {
        self.retentionPolicy = retentionPolicy
        self.maxStoredEntries = max(1_000, retentionPolicy.maxPendingQueueCount)
        self.entriesLock = OSAllocatedUnfairLock(initialState: [])
    }

    nonisolated func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {}

    nonisolated func enqueue(_ entry: LogEntry) {
        let safe = DiagnosticRedactor.redact(entry)
        entriesLock.withLock { entries in
            if entries.count >= maxStoredEntries {
                let overflow = entries.count - maxStoredEntries + 1
                entries.removeFirst(overflow)
            }
            entries.append(safe)
        }
    }

    func flush() async {}

    func hydrate(maxRecentCount: Int, shares: [ShareConfig]) async -> EventHistoryHydration {
        let sorted = entriesLock.withLock { $0 }.sorted { $0.timestamp < $1.timestamp }
        let newest = Array(sorted.suffix(maxRecentCount).reversed())
        let summaries = EventHistorySummaryBuilder.buildSummaries(from: sorted, shares: shares)
        return EventHistoryHydration(
            recentEntries: newest,
            totalCount: sorted.count,
            connectionSummaries: summaries
        )
    }

    func loadAllEntries() async -> [LogEntry] {
        entriesLock.withLock { $0 }.sorted { $0.timestamp < $1.timestamp }
    }

    func retainedCount() async -> Int {
        entriesLock.withLock { $0.count }
    }

    func exportHistory(to url: URL, appVersion: String, osVersion: String) async throws -> Int {
        let ordered = await loadAllEntries().map { DiagnosticRedactor.redact($0) }
        let document = EventHistoryDocument(
            exportedAt: Date(),
            appVersion: appVersion,
            osVersion: osVersion,
            events: ordered
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return ordered.count
    }

    func clear() async throws {
        entriesLock.withLock { $0.removeAll() }
    }
}

/// Derives bounded per-share summaries (`lastConnectedAt`, `lastFailureAt`, `lastDisconnectAt`, `lastDiagnostic`)
/// from chronological persisted events.
nonisolated enum EventHistorySummaryBuilder {
    static func buildSummaries(
        from chronologicalEntries: [LogEntry],
        shares: [ShareConfig]
    ) -> [UUID: ShareConnectionSummary] {
        guard !shares.isEmpty, !chronologicalEntries.isEmpty else {
            return [:]
        }

        let sharesByID = Dictionary(uniqueKeysWithValues: shares.map { ($0.id, $0) })
        let shareIDsByName = Dictionary(grouping: shares, by: { $0.effectiveDisplayName })
            .compactMapValues { matches -> UUID? in
                matches.count == 1 ? matches[0].id : nil
            }

        var summaries: [UUID: ShareConnectionSummary] = [:]

        for entry in chronologicalEntries {
            let resolvedShareID: UUID?
            if let shareID = entry.shareID, sharesByID[shareID] != nil {
                resolvedShareID = shareID
            } else {
                resolvedShareID = shareIDsByName[entry.shareName]
            }
            guard let shareID = resolvedShareID else { continue }

            var summary = summaries[shareID] ?? ShareConnectionSummary()
            switch entry.category {
            case .connection:
                if entry.level == .success {
                    summary.lastConnectedAt = entry.timestamp
                }
            case .disconnect:
                summary.lastDisconnectAt = entry.timestamp
            case .diagnostic:
                if entry.level == .error || entry.level == .warning {
                    summary.lastFailureAt = entry.timestamp
                }
                if let stage = entry.diagnosticStage {
                    summary.lastDiagnostic = ConnectionDiagnostic(
                        shareID: shareID,
                        timestamp: entry.timestamp,
                        stage: stage,
                        statusCode: entry.statusCode,
                        summary: entry.message,
                        nextStep: stage.defaultNextStep,
                        isTransient: stage != .configuration && stage != .authentication && stage != .authorization && stage != .sharePath && stage != .protocolSupport && stage != .mountConflict
                    )
                }
            case nil:
                if entry.level == .success {
                    summary.lastConnectedAt = entry.timestamp
                } else if entry.level == .error {
                    summary.lastFailureAt = entry.timestamp
                }
            case .configuration, .system, .network, .credentials:
                break
            }
            summaries[shareID] = summary
        }

        return summaries
    }
}

/// Bounded append-only JSON Lines (`events.jsonl`) history store with size/day rotation,
/// age retention, corrupt-line resilience, `0600` permissions, and atomic redacted JSON export.
///
/// All blocking file work runs on a dedicated utility queue rather than an actor’s cooperative
/// executor. Pending events are kept in a bounded queue with at most one scheduled drain.
nonisolated final class EventHistoryStore: EventHistoryStoring, @unchecked Sendable {
    private struct PendingQueueState {
        var entries: [LogEntry] = []
        var generation: UInt64 = 0
        var isDrainScheduled = false
    }

    private struct FileState {
        var cachedActiveFileDay: Date?
        var hasReportedWriteFailure = false
    }

    nonisolated let retentionPolicy: EventHistoryRetentionPolicy
    private let historyDirectoryURL: URL
    private let activeFileURL: URL
    private let fileManager: FileManager
    private let nowProvider: @Sendable () -> Date

    private nonisolated let pendingQueueLock: OSAllocatedUnfairLock<PendingQueueState>
    private nonisolated let fileStateLock: OSAllocatedUnfairLock<FileState>
    private nonisolated let writeFailureHandlerLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
    private nonisolated let ioQueue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.event-history",
        qos: .utility
    )

    private static func makeLineEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeLineDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func makeExportEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    init(
        applicationSupportDirectory: URL? = nil,
        retentionPolicy: EventHistoryRetentionPolicy = .default,
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.retentionPolicy = retentionPolicy
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        self.pendingQueueLock = OSAllocatedUnfairLock(initialState: PendingQueueState())
        self.fileStateLock = OSAllocatedUnfairLock(initialState: FileState())

        let baseDir = applicationSupportDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)

        let historyDir = baseDir
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        self.historyDirectoryURL = historyDir
        self.activeFileURL = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)
    }

    func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {
        writeFailureHandlerLock.withLock { $0 = handler }
    }

    /// Synchronously queues a redacted event into a bounded buffer and ensures at most one
    /// background drain is active. Never spawns one task per event.
    func enqueue(_ entry: LogEntry) {
        let safeEntry = DiagnosticRedactor.redact(entry)
        let shouldStartDrain = pendingQueueLock.withLock { state -> Bool in
            if state.entries.count >= retentionPolicy.maxPendingQueueCount {
                let overflow = state.entries.count - retentionPolicy.maxPendingQueueCount + 1
                state.entries.removeFirst(overflow)
            }
            state.entries.append(safeEntry)
            if state.isDrainScheduled {
                return false
            }
            state.isDrainScheduled = true
            return true
        }

        if shouldStartDrain {
            ioQueue.async { [weak self] in
                self?.drainPendingEntries()
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { [weak self] in
                self?.drainPendingEntries()
                continuation.resume()
            }
        }
    }

    func hydrate(maxRecentCount: Int = 50, shares: [ShareConfig] = []) async -> EventHistoryHydration {
        await flush()
        return await withCheckedContinuation { (continuation: CheckedContinuation<EventHistoryHydration, Never>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(
                        returning: EventHistoryHydration(
                            recentEntries: [],
                            totalCount: 0,
                            connectionSummaries: [:]
                        )
                    )
                    return
                }
                self.pruneExpiredFiles(referenceDate: self.nowProvider())

                let ordered = self.readAllValidEntriesChronological()
                let clampedCount = min(max(0, maxRecentCount), self.retentionPolicy.maxMemoryHydrationCount)
                let newest = Array(ordered.suffix(clampedCount).reversed())
                let summaries = EventHistorySummaryBuilder.buildSummaries(from: ordered, shares: shares)
                continuation.resume(
                    returning: EventHistoryHydration(
                        recentEntries: newest,
                        totalCount: ordered.count,
                        connectionSummaries: summaries
                    )
                )
            }
        }
    }

    func loadAllEntries() async -> [LogEntry] {
        await flush()
        return await withCheckedContinuation { (continuation: CheckedContinuation<[LogEntry], Never>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                self.pruneExpiredFiles(referenceDate: self.nowProvider())
                continuation.resume(returning: self.readAllValidEntriesChronological())
            }
        }
    }

    func retainedCount() async -> Int {
        await loadAllEntries().count
    }

    func exportHistory(
        to url: URL,
        appVersion: String = DiagnosticReportBuilder.currentAppVersionString(),
        osVersion: String = DiagnosticReportBuilder.currentOSVersionString()
    ) async throws -> Int {
        let ordered = await loadAllEntries().map { DiagnosticRedactor.redact($0) }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: ordered.count)
                    return
                }
                do {
                    let document = EventHistoryDocument(
                        exportedAt: self.nowProvider(),
                        appVersion: appVersion,
                        osVersion: osVersion,
                        events: ordered
                    )
                    let data = try Self.makeExportEncoder().encode(document)
                    try data.write(to: url, options: [.atomic])
                    try self.fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    continuation.resume(returning: ordered.count)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func clear() async throws {
        pendingQueueLock.withLock { state in
            state.entries.removeAll()
            state.generation &+= 1
            state.isDrainScheduled = false
        }
        fileStateLock.withLock { state in
            state.cachedActiveFileDay = nil
            state.hasReportedWriteFailure = false
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                let allFiles = [self.activeFileURL] + self.rotatedFileURLs()
                for fileURL in allFiles where self.fileManager.fileExists(atPath: fileURL.path) {
                    do {
                        try self.fileManager.removeItem(at: fileURL)
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Serialized Writer

    private func drainPendingEntries() {
        while true {
            let batch = pendingQueueLock.withLock { state -> (entries: [LogEntry], generation: UInt64)? in
                if state.entries.isEmpty {
                    state.isDrainScheduled = false
                    return nil
                }
                let drained = state.entries
                state.entries.removeAll(keepingCapacity: true)
                return (drained, state.generation)
            }

            guard let batch else {
                break
            }
            persistBatch(batch.entries, generation: batch.generation)
        }
    }

    private func persistBatch(_ batch: [LogEntry], generation: UInt64) {
        let currentGeneration = pendingQueueLock.withLock { $0.generation }
        guard generation == currentGeneration, !batch.isEmpty else { return }

        do {
            try ensureHistoryDirectoryExists()

            let encoder = Self.makeLineEncoder()
            for rawEntry in batch {
                let latestGen = pendingQueueLock.withLock { $0.generation }
                guard latestGen == generation else { return }

                let entry = DiagnosticRedactor.redact(rawEntry)
                let encodedLine = try encoder.encode(entry)
                var lineData = encodedLine
                lineData.append(0x0A) // '\n'

                try rotateIfNeeded(beforeAppendingByteCount: lineData.count, entryDate: entry.timestamp)
                try appendLineData(lineData, entryDate: entry.timestamp)
            }

            fileStateLock.withLock { state in
                state.hasReportedWriteFailure = false
            }
        } catch {
            AppLog.eventHistory.error(
                "Could not persist event history: \(error.localizedDescription, privacy: .private)"
            )
            let shouldReport = fileStateLock.withLock { state -> Bool in
                guard !state.hasReportedWriteFailure else { return false }
                state.hasReportedWriteFailure = true
                return true
            }
            if shouldReport {
                let handler = writeFailureHandlerLock.withLock { $0 }
                handler?(error.localizedDescription)
            }
        }
    }

    private func ensureHistoryDirectoryExists() throws {
        if !fileManager.fileExists(atPath: historyDirectoryURL.path) {
            try fileManager.createDirectory(
                at: historyDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: historyDirectoryURL.path)
        }
    }

    private func appendLineData(_ data: Data, entryDate: Date) throws {
        if !fileManager.fileExists(atPath: activeFileURL.path) {
            let created = fileManager.createFile(
                atPath: activeFileURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
            guard created else {
                throw CocoaError(.fileWriteUnknown)
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeFileURL.path)
            fileStateLock.withLock { $0.cachedActiveFileDay = Calendar.current.startOfDay(for: entryDate) }
            return
        }

        // If an earlier process was interrupted mid-line, terminate that partial
        // record before appending so the next valid event is not merged into it.
        try terminateIncompleteActiveLineIfNeeded()

        let handle = try FileHandle(forWritingTo: activeFileURL)
        defer {
            try? handle.close()
        }
        _ = handle.seekToEndOfFile()
        try handle.write(contentsOf: data)
        fileStateLock.withLock { state in
            if state.cachedActiveFileDay == nil {
                state.cachedActiveFileDay = Calendar.current.startOfDay(for: entryDate)
            }
        }
    }

    private func terminateIncompleteActiveLineIfNeeded() throws {
        let attributes = try fileManager.attributesOfItem(atPath: activeFileURL.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else { return }

        let endsWithNewline: Bool
        if let handle = try? FileHandle(forReadingFrom: activeFileURL) {
            defer { try? handle.close() }
            let endOffset = handle.seekToEndOfFile()
            guard endOffset > 0 else { return }
            handle.seek(toFileOffset: endOffset - 1)
            endsWithNewline = handle.readData(ofLength: 1).first == 0x0A
        } else {
            endsWithNewline = true
        }

        guard !endsWithNewline else { return }

        let handle = try FileHandle(forWritingTo: activeFileURL)
        defer { try? handle.close() }
        _ = handle.seekToEndOfFile()
        try handle.write(contentsOf: Data([0x0A]))
    }

    private func rotateIfNeeded(beforeAppendingByteCount incomingBytes: Int, entryDate: Date) throws {
        guard fileManager.fileExists(atPath: activeFileURL.path) else {
            fileStateLock.withLock { $0.cachedActiveFileDay = nil }
            return
        }

        let attributes = try fileManager.attributesOfItem(atPath: activeFileURL.path)
        let currentSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard currentSize > 0 else { return }

        let entryDay = Calendar.current.startOfDay(for: entryDate)
        let cachedDay = fileStateLock.withLock { $0.cachedActiveFileDay }
        let activeDay = cachedDay ?? inferActiveFileDay() ?? entryDay
        fileStateLock.withLock { $0.cachedActiveFileDay = activeDay }

        let exceedsSize = currentSize + incomingBytes > retentionPolicy.maxFileSizeBytes
        let crossedDay = entryDay != activeDay

        if exceedsSize || crossedDay {
            try rotateActiveFile()
            pruneExpiredFiles(referenceDate: nowProvider())
        }
    }

    private func inferActiveFileDay() -> Date? {
        // Reading only the tail avoids scanning the active file on every restart.
        let entries = readTailEntries(from: activeFileURL, maximumBytes: 128 * 1024)
        if let latest = entries.last?.timestamp {
            return Calendar.current.startOfDay(for: latest)
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: activeFileURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            return Calendar.current.startOfDay(for: modDate)
        }
        return nil
    }

    private func rotateActiveFile() throws {
        guard fileManager.fileExists(atPath: activeFileURL.path) else {
            fileStateLock.withLock { $0.cachedActiveFileDay = nil }
            return
        }

        if retentionPolicy.maxRotatedFiles <= 0 {
            try fileManager.removeItem(at: activeFileURL)
            fileStateLock.withLock { $0.cachedActiveFileDay = nil }
            return
        }

        let oldestURL = rotatedFileURL(index: retentionPolicy.maxRotatedFiles)
        if fileManager.fileExists(atPath: oldestURL.path) {
            try fileManager.removeItem(at: oldestURL)
        }

        if retentionPolicy.maxRotatedFiles >= 2 {
            for index in stride(from: retentionPolicy.maxRotatedFiles - 1, through: 1, by: -1) {
                let source = rotatedFileURL(index: index)
                let destination = rotatedFileURL(index: index + 1)
                if fileManager.fileExists(atPath: source.path) {
                    if fileManager.fileExists(atPath: destination.path) {
                        try fileManager.removeItem(at: destination)
                    }
                    try fileManager.moveItem(at: source, to: destination)
                    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                }
            }
        }

        let firstRotated = rotatedFileURL(index: 1)
        if fileManager.fileExists(atPath: firstRotated.path) {
            try fileManager.removeItem(at: firstRotated)
        }
        try fileManager.moveItem(at: activeFileURL, to: firstRotated)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: firstRotated.path)
        fileStateLock.withLock { $0.cachedActiveFileDay = nil }
        AppLog.eventHistory.debug("Rotated on-disk event history.")
    }

    private func pruneExpiredFiles(referenceDate: Date) {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -retentionPolicy.maxAgeDays, to: referenceDate) else {
            return
        }

        for rotatedURL in rotatedFileURLs() where fileManager.fileExists(atPath: rotatedURL.path) {
            if let newestDate = newestTimestamp(in: rotatedURL), newestDate < cutoff {
                try? fileManager.removeItem(at: rotatedURL)
            }
        }

        if fileManager.fileExists(atPath: activeFileURL.path),
           let newestActive = newestTimestamp(in: activeFileURL),
           newestActive < cutoff {
            try? fileManager.removeItem(at: activeFileURL)
            fileStateLock.withLock { $0.cachedActiveFileDay = nil }
        }
    }

    private func newestTimestamp(in fileURL: URL) -> Date? {
        let entries = readTailEntries(from: fileURL, maximumBytes: 128 * 1024)
        if let maxEntryDate = entries.map(\.timestamp).max() {
            return maxEntryDate
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            return Calendar.current.startOfDay(for: modDate)
        }
        return nil
    }

    private func rotatedFileURL(index: Int) -> URL {
        historyDirectoryURL.appendingPathComponent("events.\(index).jsonl", isDirectory: false)
    }

    private func rotatedFileURLs() -> [URL] {
        guard retentionPolicy.maxRotatedFiles > 0 else { return [] }
        return (1...retentionPolicy.maxRotatedFiles).map(rotatedFileURL(index:))
    }

    private func readAllValidEntriesChronological() -> [LogEntry] {
        var combined: [LogEntry] = []
        var seen: Set<UUID> = []

        // Read rotated files oldest-to-newest, then active file.
        let orderedFiles = rotatedFileURLs().reversed() + [activeFileURL]
        for fileURL in orderedFiles where fileManager.fileExists(atPath: fileURL.path) {
            for entry in readEntries(from: fileURL) {
                let safe = DiagnosticRedactor.redact(entry)
                if seen.insert(safe.id).inserted {
                    combined.append(safe)
                }
            }
        }

        combined.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return combined
    }

    private func readEntries(from fileURL: URL) -> [LogEntry] {
        guard let rawString = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        let decoder = Self.makeLineDecoder()
        var decodedEntries: [LogEntry] = []

        rawString.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else {
                return
            }
            // Deliberately skip malformed lines without deleting or quarantining the file.
            if let entry = try? decoder.decode(LogEntry.self, from: lineData) {
                decodedEntries.append(DiagnosticRedactor.redact(entry))
            }
        }

        return decodedEntries
    }

    private func readTailEntries(from fileURL: URL, maximumBytes: Int) -> [LogEntry] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return []
        }
        defer { try? handle.close() }

        let sizeValue = handle.seekToEndOfFile()
        guard sizeValue > 0 else { return [] }
        let tailLength = min(UInt64(maximumBytes), sizeValue)
        handle.seek(toFileOffset: sizeValue - tailLength)
        let tailData = handle.readDataToEndOfFile()
        guard let rawString = String(data: tailData, encoding: .utf8) else {
            return []
        }

        let decoder = Self.makeLineDecoder()
        var decodedEntries: [LogEntry] = []
        for line in rawString.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let lineData = trimmed.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(LogEntry.self, from: lineData) {
                decodedEntries.append(DiagnosticRedactor.redact(entry))
            }
        }
        return decodedEntries
    }
}
