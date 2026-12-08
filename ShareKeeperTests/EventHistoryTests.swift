import Foundation
import os
import Testing
@testable import ShareKeeper

// MARK: - Test Doubles

nonisolated private final class HistoryTestKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [UUID: String]())

    func savePassword(_ password: String, for shareID: UUID) throws {
        lock.withLock { $0[shareID] = password }
    }

    func loadPassword(for shareID: UUID) throws -> String? {
        lock.withLock { $0[shareID] }
    }

    func deletePassword(for shareID: UUID) throws {
        lock.withLock { _ = $0.removeValue(forKey: shareID) }
    }
}

nonisolated private final class HistoryTestNetworkProbe: NetworkProbing, @unchecked Sendable {
    func pathUpdates() -> AsyncStream<NetworkSnapshot> {
        AsyncStream { continuation in
            continuation.yield(NetworkSnapshot(isSatisfied: true, interfaceSignature: "wiredEthernet", wifiSSID: nil))
            continuation.finish()
        }
    }

    func currentPathSnapshot() -> NetworkSnapshot {
        NetworkSnapshot(isSatisfied: true, interfaceSignature: "wiredEthernet", wifiSSID: nil)
    }

    func currentWiFiSSID() -> String? { nil }

    func resolveHost(_ host: String, timeoutSeconds: TimeInterval) async -> HostResolutionResult {
        .resolved(addresses: ["127.0.0.1"], skippedIPLiteral: true)
    }

    func isTCPReachable(host: String, port: UInt16, timeoutSeconds: TimeInterval) async -> Bool {
        true
    }
}

nonisolated private final class HistoryTestMounter: ShareMounting, @unchecked Sendable {
    private let delegate = NetFSMounter()

    func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] { [] }

    func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? { nil }

    func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? { nil }

    func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval) async -> Bool { true }

    func mountShare(url: URL, username: String?, password: String?, isGuest: Bool) async -> MountAttemptOutcome {
        MountAttemptOutcome(status: 0, mountPoints: [URL(fileURLWithPath: "/Volumes/Test")])
    }

    func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool { true }

    func formatMountError(_ status: Int32, isGuest: Bool) -> String {
        delegate.formatMountError(status, isGuest: isGuest)
    }
}

nonisolated private final class HistoryTestNotifications: NotificationManaging, @unchecked Sendable {
    func requestAuthorization() async -> Bool { true }
    func authorizationStatus() async -> NotificationAuthorizationStatus { .authorized }
    func updatePreferences(_ preferences: NotificationPreferences) async {}
    func notify(share: ShareConfig, event: ShareAlertEvent) async {}
}

nonisolated private enum HistoryTestError: LocalizedError {
    case clearFailed
    var errorDescription: String? { "Simulated history clear failure" }
}

nonisolated private final class ClearFailureHistoryStore: EventHistoryStoring, @unchecked Sendable {
    nonisolated let retentionPolicy = EventHistoryRetentionPolicy.default
    func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {}
    func enqueue(_ entry: LogEntry) {}
    func flush() async {}
    func hydrate(maxRecentCount: Int, shares: [ShareConfig]) async -> EventHistoryHydration {
        EventHistoryHydration(recentEntries: [], totalCount: 0, connectionSummaries: [:])
    }
    func loadAllEntries() async -> [LogEntry] { [] }
    func retainedCount() async -> Int { 0 }
    func exportHistory(to url: URL, appVersion: String, osVersion: String) async throws -> Int { 0 }
    func clear() async throws { throw HistoryTestError.clearFailed }
}

nonisolated private func makeHistoryTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareKeeperEventHistoryTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Tests

struct EventHistoryTests {
    @Test func persistsEventsBeyond50HydratesWithoutDuplicatesAndKeeps0600Permissions() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let shareID = UUID()
        let share = ShareConfig(
            id: shareID,
            displayName: "Media",
            protocolType: .smb,
            host: "127.0.0.1",
            sharePath: "Media",
            username: "alice"
        )

        let store = EventHistoryStore(applicationSupportDirectory: tempDir)
        let baseDate = Date().addingTimeInterval(-300)

        for index in 0..<75 {
            store.enqueue(
                LogEntry(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(index)),
                    shareName: share.effectiveDisplayName,
                    protocolLabel: "SMB",
                    level: index == 74 ? .success : .info,
                    message: "Event #\(index)",
                    shareID: shareID,
                    category: index == 74 ? .connection : .diagnostic,
                    diagnosticStage: index == 74 ? nil : .hostReachability
                )
            )
        }
        await store.flush()

        // Verify file permissions (0600) on active history file.
        let historyFile = tempDir
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
            .appendingPathComponent("events.jsonl", isDirectory: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: historyFile.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)

        // Reload in a fresh store instance (simulating app restart).
        let reloadedStore = EventHistoryStore(applicationSupportDirectory: tempDir)
        let hydration = await reloadedStore.hydrate(maxRecentCount: 50, shares: [share])
        #expect(hydration.totalCount == 75)
        #expect(hydration.recentEntries.count == 50)
        // Newest-first in memory buffer
        #expect(hydration.recentEntries.first?.message == "Event #74")
        #expect(hydration.recentEntries.last?.message == "Event #25")
        #expect(hydration.connectionSummaries[shareID]?.lastConnectedAt != nil)

        // Hydrating MountLogStore and calling hydrate again must not duplicate or exceed 50.
        var logStore = MountLogStore()
        logStore.hydrate(with: hydration.recentEntries)
        #expect(logStore.entries.count == 50)
        logStore.hydrate(with: hydration.recentEntries)
        #expect(logStore.entries.count == 50)
    }

    @Test func skipsCorruptJSONLLinesWithoutLosingValidEvents() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let historyDir = tempDir
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let activeFile = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let baseDate = Date().addingTimeInterval(-300)
        let e1 = LogEntry(timestamp: baseDate.addingTimeInterval(10), shareName: "A", level: .info, message: "First valid")
        let e2 = LogEntry(timestamp: baseDate.addingTimeInterval(20), shareName: "B", level: .success, message: "Second valid")
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","level":"warning","message":"Legacy schema","protocolLabel":"SMB","shareName":"Legacy","timestamp":"2026-12-08T00:00:00Z"}"#

        let lines = [
            String(decoding: try encoder.encode(e1), as: UTF8.self),
            "{not valid json at all",
            "   ",
            legacyJSON,
            #"{"corrupt_partial":"#,
            String(decoding: try encoder.encode(e2), as: UTF8.self)
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: activeFile, atomically: true, encoding: .utf8)

        let store = EventHistoryStore(applicationSupportDirectory: tempDir)
        let loaded = await store.loadAllEntries()
        #expect(loaded.count == 3)
        #expect(Set(loaded.map(\.message)) == ["Legacy schema", "First valid", "Second valid"])
        // File must not be deleted/quarantined because of corrupt lines.
        #expect(FileManager.default.fileExists(atPath: activeFile.path))
    }

    @Test func rotatesBySizeRespectsMaxRotatedFilesAndPrunesExpiredFiles() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clockLock = OSAllocatedUnfairLock(initialState: Date().addingTimeInterval(-300))
        let policy = EventHistoryRetentionPolicy(
            maxFileSizeBytes: 300,
            maxRotatedFiles: 2,
            maxAgeDays: 7,
            maxMemoryHydrationCount: 50,
            maxPendingQueueCount: 256
        )
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir,
            retentionPolicy: policy,
            nowProvider: { clockLock.withLock { $0 } }
        )

        // Write enough events on the same day to force multiple size rotations.
        let baseDate = clockLock.withLock { $0 }
        for idx in 0..<25 {
            store.enqueue(
                LogEntry(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(idx)),
                    shareName: "RotateShare",
                    protocolLabel: "SMB",
                    level: .info,
                    message: "Rotation test payload entry number \(idx) with padding for size trigger"
                )
            )
        }
        await store.flush()

        let historyDir = tempDir
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: historyDir.path)
        // Only events.jsonl, events.1.jsonl, events.2.jsonl should exist (maxRotatedFiles = 2).
        #expect(files.contains("events.jsonl"))
        #expect(files.contains("events.1.jsonl"))
        #expect(files.contains("events.2.jsonl"))
        #expect(!files.contains("events.3.jsonl"))

        let retainedBeforeExpiry = await store.retainedCount()
        #expect(retainedBeforeExpiry > 0 && retainedBeforeExpiry < 25)

        // Advance clock by 20 days (> maxAgeDays = 7) and enqueue one fresh event.
        let futureDate = baseDate.addingTimeInterval(20 * 24 * 60 * 60)
        clockLock.withLock { $0 = futureDate }
        store.enqueue(
            LogEntry(
                timestamp: futureDate,
                shareName: "RotateShare",
                level: .success,
                message: "Fresh post-expiry event"
            )
        )
        await store.flush()

        let entriesAfterExpiry = await store.loadAllEntries()
        #expect(entriesAfterExpiry.count == 1)
        #expect(entriesAfterExpiry.first?.message == "Fresh post-expiry event")
    }

    @Test func exportIncludesAllRetainedChronologicalEventsRedactsSecretsAndUses0600() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = EventHistoryStore(applicationSupportDirectory: tempDir)
        let baseDate = Date().addingTimeInterval(-300)

        for idx in 0..<65 {
            store.enqueue(
                LogEntry(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(idx)),
                    shareName: "ExportShare",
                    protocolLabel: "SMB",
                    level: idx == 10 ? .error : .info,
                    message: idx == 10
                        ? "Failed smb://user:TopSecretPW99@nas.local/Share password=PlainPassword88 token=tok_abc"
                        : "Chronological event \(idx)",
                    diagnosticStage: idx == 10 ? .authentication : nil,
                    statusCode: idx == 10 ? EAUTH : nil
                )
            )
        }
        await store.flush()

        let exportURL = tempDir.appendingPathComponent("exported-history.json", isDirectory: false)
        let exportedCount = try await store.exportHistory(
            to: exportURL,
            appVersion: "1.0.0 (1)",
            osVersion: "macOS 27.0"
        )
        #expect(exportedCount == 65)

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)

        let rawText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawText.contains("TopSecretPW99"))
        #expect(!rawText.contains("PlainPassword88"))
        #expect(!rawText.contains("tok_abc"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(EventHistoryDocument.self, from: Data(rawText.utf8))
        #expect(decoded.format == EventHistoryDocument.formatIdentifier)
        #expect(decoded.version == EventHistoryDocument.currentVersion)
        try #require(decoded.events.count == 65)
        // Chronological order (oldest -> newest)
        #expect(decoded.events.first?.message == "Chronological event 0")
        #expect(decoded.events.last?.message == "Chronological event 64")
        #expect(decoded.events[10].diagnosticStage == .authentication)
        #expect(decoded.events[10].statusCode == EAUTH)
    }

    @Test func clearRemovesInMemoryAndPersistedEventsWhilePreservingSharesPreferencesAndKeychain() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configStore = ConfigStore(applicationSupportDirectory: tempDir)
        let keychain = HistoryTestKeychain()
        let historyStore = EventHistoryStore(applicationSupportDirectory: tempDir)
        let engine = MountEngine(
            configStore: configStore,
            keychain: keychain,
            mounter: HistoryTestMounter(),
            networkMonitor: HistoryTestNetworkProbe(),
            notificationManager: HistoryTestNotifications(),
            eventHistoryStore: historyStore
        )

        let share = ShareConfig(
            displayName: "KeepMe",
            protocolType: .smb,
            host: "127.0.0.1",
            sharePath: "Keep",
            username: "alice"
        )
        #expect(await engine.addOrUpdateShare(share, password: "StoredPassword!") == .success)
        await engine.updateWatchdogInterval(.fifteenSeconds)
        await engine.flushEventHistory()

        let beforeClear = await engine.currentSnapshot()
        #expect(!beforeClear.logs.isEmpty)
        #expect(beforeClear.persistedHistoryCount > 0)

        await engine.clearLogs(includeHistory: true)
        await engine.flushEventHistory()

        let afterClear = await engine.currentSnapshot()
        #expect(afterClear.logs.isEmpty)
        #expect(afterClear.persistedHistoryCount == 0)
        #expect(await historyStore.retainedCount() == 0)
        #expect(afterClear.shares == [share])
        #expect(afterClear.preferences.watchdogInterval == .fifteenSeconds)
        #expect(try keychain.loadPassword(for: share.id) == "StoredPassword!")
    }

    @Test func clearHistoryFailureReportsErrorWhileClearingVisibleLogs() async throws {
        let configStoreDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: configStoreDir) }

        let engine = MountEngine(
            configStore: ConfigStore(applicationSupportDirectory: configStoreDir),
            keychain: HistoryTestKeychain(),
            mounter: HistoryTestMounter(),
            networkMonitor: HistoryTestNetworkProbe(),
            notificationManager: HistoryTestNotifications(),
            eventHistoryStore: ClearFailureHistoryStore()
        )

        await engine.start()
        await engine.updateWatchdogInterval(.fifteenSeconds)
        await engine.flushEventHistory()

        let cleared = await engine.clearLogs(includeHistory: true)
        #expect(cleared == false)

        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.logs.contains {
            $0.shareName == "History" &&
            $0.message.contains("persisted event history could not be deleted")
        })
    }

    @Test func historyWriteFailureLogsAtMostOneInMemoryWarning() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Block history directory creation by placing a regular file where ShareKeeper/History would live.
        let blockingPath = tempDir.appendingPathComponent("ShareKeeper", isDirectory: false)
        try Data("blocker".utf8).write(to: blockingPath)

        let historyStore = EventHistoryStore(applicationSupportDirectory: tempDir)
        let configStoreDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: configStoreDir) }

        let engine = MountEngine(
            configStore: ConfigStore(applicationSupportDirectory: configStoreDir),
            keychain: HistoryTestKeychain(),
            mounter: HistoryTestMounter(),
            networkMonitor: HistoryTestNetworkProbe(),
            notificationManager: HistoryTestNotifications(),
            eventHistoryStore: historyStore
        )

        await engine.start()
        await engine.updateWatchdogInterval(.sixtySeconds)
        await engine.updateWatchdogInterval(.fifteenSeconds)
        await engine.flushEventHistory()
        try? await Task.sleep(for: .milliseconds(100))

        let snapshot = await engine.currentSnapshot()
        let historyWarnings = snapshot.logs.filter { $0.shareName == "History" && $0.level == .warning }
        #expect(historyWarnings.count == 1)
    }

    @Test func interruptedPartialLineDoesNotSwallowTheNextEvent() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let historyDir = tempDir
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        let activeFile = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let baseDate = Date().addingTimeInterval(-100)
        let first = LogEntry(
            timestamp: baseDate,
            shareName: "Torn",
            level: .info,
            message: "First complete event"
        )
        let firstLine = String(decoding: try encoder.encode(first), as: UTF8.self)
        let partial = firstLine + "\n" + String(decoding: try encoder.encode(first), as: UTF8.self).dropLast(10)
        try partial.write(to: activeFile, atomically: true, encoding: .utf8)

        let store = EventHistoryStore(applicationSupportDirectory: tempDir)
        store.enqueue(
            LogEntry(
                timestamp: baseDate.addingTimeInterval(10),
                shareName: "Torn",
                level: .info,
                message: "Event after torn write"
            )
        )
        await store.flush()

        let entries = await store.loadAllEntries()
        #expect(entries.map(\.message).contains("First complete event"))
        #expect(entries.map(\.message).contains("Event after torn write"))
        #expect(!entries.contains { $0.message.contains("First complete eventEvent") })
    }

    @Test func clearBeforeDrainPreventsQueuedEventsFromReappearing() async throws {
        let tempDir = try makeHistoryTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = EventHistoryStore(applicationSupportDirectory: tempDir)
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)
        for index in 0..<50 {
            store.enqueue(
                LogEntry(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(index)),
                    shareName: "Race",
                    level: .info,
                    message: "Queued event \(index)"
                )
            )
        }

        try await store.clear()
        await store.flush()

        let entries = await store.loadAllEntries()
        #expect(entries.isEmpty)
    }
}
