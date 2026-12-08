import Foundation
import Testing
@testable import ShareKeeper

struct EventHistoryTests {
    @Test func persistsEventsBeyond50HydratesWithoutDuplicatesAndKeeps0600Permissions() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryHydration")
        defer { tempDir.cleanup() }

        let shareID = UUID()
        let share = makeTestShare(
            id: shareID,
            displayName: "Media",
            protocolType: .smb,
            host: "127.0.0.1",
            sharePaths: ["Media"],
            username: "alice"
        )

        let clock = TestClock()
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
        let baseDate = clock.now.addingTimeInterval(-300)

        for index in 0..<75 {
            store.enqueue(
                makeTestLogEntry(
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
        let historyFile = tempDir.url
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
            .appendingPathComponent("events.jsonl", isDirectory: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: historyFile.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)

        // Reload in a fresh store instance (simulating app restart).
        let reloadedStore = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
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

    @Test func hydrateClampsRecentCountBounds() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryHydrateClamping")
        defer { tempDir.cleanup() }

        let clock = TestClock()
        let policy = EventHistoryRetentionPolicy(
            maxFileSizeBytes: 64 * 1024,
            maxRotatedFiles: 1,
            maxAgeDays: 30,
            maxMemoryHydrationCount: 5,
            maxPendingQueueCount: 64
        )
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            retentionPolicy: policy,
            nowProvider: clock.provider
        )

        for idx in 0..<10 {
            store.enqueue(
                makeTestLogEntry(
                    timestamp: clock.now.addingTimeInterval(TimeInterval(idx)),
                    shareName: "Clamp",
                    message: "Entry \(idx)"
                )
            )
        }
        await store.flush()

        let zeroHydration = await store.hydrate(maxRecentCount: 0, shares: [])
        #expect(zeroHydration.totalCount == 10)
        #expect(zeroHydration.recentEntries.isEmpty)

        let negativeHydration = await store.hydrate(maxRecentCount: -10, shares: [])
        #expect(negativeHydration.totalCount == 10)
        #expect(negativeHydration.recentEntries.isEmpty)

        let cappedHydration = await store.hydrate(maxRecentCount: 50, shares: [])
        #expect(cappedHydration.totalCount == 10)
        #expect(cappedHydration.recentEntries.count == 5)
        #expect(cappedHydration.recentEntries.first?.message == "Entry 9")
        #expect(cappedHydration.recentEntries.last?.message == "Entry 5")
    }

    @Test func skipsCorruptJSONLLinesWithoutLosingValidEvents() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryCorruptLines")
        defer { tempDir.cleanup() }

        let historyDir = tempDir.url
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let activeFile = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let clock = TestClock()
        let baseDate = clock.now.addingTimeInterval(-300)
        let e1 = makeTestLogEntry(timestamp: baseDate.addingTimeInterval(10), shareName: "A", level: .info, message: "First valid")
        let e2 = makeTestLogEntry(timestamp: baseDate.addingTimeInterval(20), shareName: "B", level: .success, message: "Second valid")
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

        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
        let loaded = await store.loadAllEntries()
        #expect(loaded.count == 3)
        #expect(Set(loaded.map(\.message)) == ["Legacy schema", "First valid", "Second valid"])
        // File must not be deleted/quarantined because of corrupt lines.
        #expect(FileManager.default.fileExists(atPath: activeFile.path))
    }

    @Test func rotatesBySizeRespectsMaxRotatedFilesAndPrunesExpiredFiles() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistorySizeRotation")
        defer { tempDir.cleanup() }

        let clock = TestClock()
        let policy = EventHistoryRetentionPolicy(
            maxFileSizeBytes: 300,
            maxRotatedFiles: 2,
            maxAgeDays: 7,
            maxMemoryHydrationCount: 50,
            maxPendingQueueCount: 256
        )
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            retentionPolicy: policy,
            nowProvider: clock.provider
        )

        // Write enough events on the same day to force multiple size rotations.
        let baseDate = clock.now
        for idx in 0..<25 {
            store.enqueue(
                makeTestLogEntry(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(idx)),
                    shareName: "RotateShare",
                    protocolLabel: "SMB",
                    level: .info,
                    message: "Rotation test payload entry number \(idx) with padding for size trigger"
                )
            )
        }
        await store.flush()

        let historyDir = tempDir.url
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
        let futureDate = clock.advance(days: 20)
        store.enqueue(
            makeTestLogEntry(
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

    @Test func rotatesAcrossDayBoundaryEvenWhenFileSizeIsSmall() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryDayRotation")
        defer { tempDir.cleanup() }

        let dayOne = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 23, minute: 59, second: 50))!
        let clock = TestClock(initialDate: dayOne)
        let policy = EventHistoryRetentionPolicy(
            maxFileSizeBytes: 1024 * 1024,
            maxRotatedFiles: 2,
            maxAgeDays: 30,
            maxMemoryHydrationCount: 50,
            maxPendingQueueCount: 256
        )
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            retentionPolicy: policy,
            nowProvider: clock.provider
        )

        store.enqueue(
            makeTestLogEntry(
                timestamp: dayOne,
                shareName: "DayShare",
                level: .info,
                message: "Day 1 event"
            )
        )
        await store.flush()

        let dayTwo = clock.advance(by: 20)
        store.enqueue(
            makeTestLogEntry(
                timestamp: dayTwo,
                shareName: "DayShare",
                level: .success,
                message: "Day 2 event"
            )
        )
        await store.flush()

        let historyDir = tempDir.url
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: historyDir.path)
        #expect(files.contains("events.jsonl"))
        #expect(files.contains("events.1.jsonl"))

        let allEntries = await store.loadAllEntries()
        #expect(allEntries.map(\.message) == ["Day 1 event", "Day 2 event"])
    }

    @Test func exportIncludesAllRetainedChronologicalEventsRedactsSecretsAndUses0600() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryExport")
        defer { tempDir.cleanup() }

        let clock = TestClock()
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
        let baseDate = clock.now.addingTimeInterval(-300)

        for idx in 0..<65 {
            store.enqueue(
                makeTestLogEntry(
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

    @Test(.enabled(if: supportsPOSIXPermissionTests)) func exportHandlesUnreadableHistoryFileAndSurfacesUnwritableDestinationError() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryUnreadableExport")
        defer { tempDir.cleanup() }

        let clock = TestClock()
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
        store.enqueue(makeTestLogEntry(timestamp: clock.now, shareName: "Media", message: "Persisted"))
        await store.flush()

        let historyDir = tempDir.url
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        let activeFile = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: activeFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeFile.path) }

        // When the history file itself is unreadable, export falls back cleanly to 0 readable entries.
        let safeExportURL = tempDir.appendingPathComponent("safe-export.json", isDirectory: false)
        let readableCount = try await store.exportHistory(
            to: safeExportURL,
            appVersion: "1.0.0",
            osVersion: "macOS 27.0"
        )
        #expect(readableCount == 0)

        // Writing export onto an existing directory fails cleanly with an error.
        let unwritableTarget = tempDir.appendingPathComponent("occupied-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: unwritableTarget, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            _ = try await store.exportHistory(
                to: unwritableTarget,
                appVersion: "1.0.0",
                osVersion: "macOS 27.0"
            )
        }
    }

    @Test func clearRemovesInMemoryAndPersistedEventsWhilePreservingSharesPreferencesAndKeychain() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryClear")
        defer { tempDir.cleanup() }

        let historyStore = EventHistoryStore(applicationSupportDirectory: tempDir.url)
        let (engine, _, keychain, _, _, _) = makeEngine(
            tempDir: tempDir,
            eventHistoryStore: historyStore
        )

        let share = makeTestShare(
            displayName: "KeepMe",
            protocolType: .smb,
            host: "127.0.0.1",
            sharePaths: ["Keep"],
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
        let tempDir = try makeTestTempDirectory(name: "HistoryClearFailure")
        defer { tempDir.cleanup() }

        let historyStore = TestEventHistoryStore()
        historyStore.setFailOnClear(true)
        let harness = makeEngineHarness(tempDir: tempDir, eventHistoryStore: historyStore)

        await harness.engine.start()
        await harness.engine.updateWatchdogInterval(.fifteenSeconds)
        await harness.flush()

        let cleared = await harness.engine.clearLogs(includeHistory: true)
        #expect(cleared == false)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.logs.contains {
            $0.shareName == "History" &&
            $0.message.contains("persisted event history could not be deleted")
        })

        await harness.stop()
    }

    @Test func historyWriteFailureLogsAtMostOneInMemoryWarning() async throws {
        let historyRoot = try makeTestTempDirectory(name: "HistoryWriteFailureRoot")
        defer { historyRoot.cleanup() }

        // Block history directory creation by placing a regular file where ShareKeeper/History would live.
        let blockingPath = historyRoot.appendingPathComponent("ShareKeeper", isDirectory: false)
        try Data("blocker".utf8).write(to: blockingPath)

        let historyStore = EventHistoryStore(applicationSupportDirectory: historyRoot.url)
        let configStoreDir = try makeTestTempDirectory(name: "HistoryWriteFailureConfig")
        defer { configStoreDir.cleanup() }

        let (engine, _, _, _, _, _) = makeEngine(
            tempDir: configStoreDir,
            eventHistoryStore: historyStore
        )

        await engine.start()
        await engine.updateWatchdogInterval(.sixtySeconds)
        await engine.updateWatchdogInterval(.fifteenSeconds)
        await engine.flushEventHistory()

        // `EventHistoryStore.flush()` invokes the synchronous `writeFailureHandler` on its utility
        // queue, which dispatches an unstructured `Task { await self?.handleHistoryWriteFailure(...) }`
        // onto `MountEngine`. Wait explicitly for that actor hop to land instead of using a blind sleep.
        try await waitUntil(description: "history write-failure warning") {
            let snapshot = await engine.currentSnapshot()
            return snapshot.logs.contains { $0.shareName == "History" && $0.level == .warning }
        }

        // Subsequent writes while failing must not produce a second warning.
        await engine.updateWatchdogInterval(.thirtySeconds)
        await engine.flushEventHistory()

        let snapshot = await engine.currentSnapshot()
        let historyWarnings = snapshot.logs.filter { $0.shareName == "History" && $0.level == .warning }
        #expect(historyWarnings.count == 1)

        await engine.stop()
    }

    @Test func interruptedPartialLineDoesNotSwallowTheNextEvent() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryTornLine")
        defer { tempDir.cleanup() }

        let historyDir = tempDir.url
            .appendingPathComponent("ShareKeeper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        let activeFile = historyDir.appendingPathComponent("events.jsonl", isDirectory: false)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let clock = TestClock()
        let baseDate = clock.now.addingTimeInterval(-100)
        let first = makeTestLogEntry(
            timestamp: baseDate,
            shareName: "Torn",
            level: .info,
            message: "First complete event"
        )
        let firstLine = String(decoding: try encoder.encode(first), as: UTF8.self)
        let partial = firstLine + "\n" + String(decoding: try encoder.encode(first), as: UTF8.self).dropLast(10)
        try partial.write(to: activeFile, atomically: true, encoding: .utf8)

        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )
        store.enqueue(
            makeTestLogEntry(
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
        let tempDir = try makeTestTempDirectory(name: "HistoryClearRace")
        defer { tempDir.cleanup() }

        let store = EventHistoryStore(applicationSupportDirectory: tempDir.url)
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)
        for index in 0..<50 {
            store.enqueue(
                makeTestLogEntry(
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

    @Test func concurrentEnqueueAndClearMaintainsConsistentState() async throws {
        let tempDir = try makeTestTempDirectory(name: "HistoryConcurrentClearEnqueue")
        defer { tempDir.cleanup() }

        let clock = TestClock()
        let store = EventHistoryStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for batch in 0..<4 {
                group.addTask {
                    for idx in 0..<25 {
                        store.enqueue(
                            makeTestLogEntry(
                                timestamp: clock.now.addingTimeInterval(TimeInterval(batch * 25 + idx)),
                                shareName: "Concurrent",
                                message: "Batch \(batch) Event \(idx)"
                            )
                        )
                    }
                }
            }
            group.addTask {
                try await store.clear()
            }
            try await group.waitForAll()
        }

        await store.flush()
        let entriesBeforeFinalClear = await store.loadAllEntries()
        #expect(entriesBeforeFinalClear.count <= 100)

        try await store.clear()
        await store.flush()
        #expect(await store.retainedCount() == 0)
    }
}
