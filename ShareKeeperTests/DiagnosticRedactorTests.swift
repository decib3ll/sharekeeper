import Foundation
import os
import Testing
@testable import ShareKeeper

struct DiagnosticRedactorTests {
    @Test func redactsSchemeAndUNCURLUserinfo() {
        #expect(
            DiagnosticRedactor.redact("smb://alice:SuperSecret@nas.local/Media")
                == "smb://nas.local/Media"
        )
        #expect(
            DiagnosticRedactor.redact("//alice:SuperSecret@nas.local/Media")
                == "//nas.local/Media"
        )
    }

    @Test func redactsBareUserPasswordHostAndCommonSecretKeys() {
        #expect(
            DiagnosticRedactor.redact("connect alice:SuperSecret@nas.local")
                .contains("SuperSecret") == false
        )
        #expect(
            DiagnosticRedactor.redact("password=SuperSecret value=keep")
                == "password=[REDACTED] value=keep"
        )
        #expect(
            DiagnosticRedactor.redact(#"{"passphrase":"My Passphrase","username":"bob"}"#)
                .contains("My Passphrase") == false
        )
        #expect(
            DiagnosticRedactor.redact("token=abc.def.ghi refresh_token=xyz")
                .contains("abc.def.ghi") == false
        )
        #expect(
            DiagnosticRedactor.redact("api_key: private-value")
                .contains("private-value") == false
        )
    }

    @Test func redactsAuthorizationBearerAndCookieValues() {
        #expect(
            DiagnosticRedactor.redact("Authorization: Bearer live-secret-token")
                .contains("live-secret-token") == false
        )
        #expect(
            DiagnosticRedactor.redact("Bearer another-secret-value")
                .contains("another-secret-value") == false
        )
        #expect(
            DiagnosticRedactor.redact("Cookie: session=abc123secret")
                .contains("abc123secret") == false
        )
        #expect(
            DiagnosticRedactor.redact("Set-Cookie: sid=abc123secret")
                .contains("abc123secret") == false
        )
    }

    @Test func redactsExplicitKnownSecretsAndLeavesOrdinaryText() {
        let text = DiagnosticRedactor.redact(
            "host nas.local user alice account secret-value-123",
            knownSecrets: ["secret-value-123"]
        )
        #expect(!text.contains("secret-value-123"))
        #expect(text.contains("host nas.local"))
        #expect(text.contains("user alice"))
    }
}

struct EngineHistoryRedactionTests {
    @Test func mountEngineRedactsBeforePassingEventsToANonRedactingStore() async throws {
        let tempDir = try makeTestTempDirectory(name: "EngineRedaction")
        defer { tempDir.cleanup() }

        let historyStore = NonRedactingEventHistoryStore()
        let (engine, _, _, _, _, _) = makeEngine(
            tempDir: tempDir,
            eventHistoryStore: historyStore
        )

        await engine.appendLog(
            shareName: "RawStoreTest",
            level: .error,
            message: "Failed smb://alice:EngineRawSecret@nas.local/Media token=tok_engine_raw",
            category: .diagnostic
        )

        let recorded = historyStore.recordedEntries()
        #expect(recorded.count == 1)
        #expect(recorded.first?.message.contains("EngineRawSecret") == false)
        #expect(recorded.first?.message.contains("tok_engine_raw") == false)
    }
}

/// Deliberately bypasses redaction so tests can prove `MountEngine` sanitizes events before enqueueing.
private nonisolated final class NonRedactingEventHistoryStore: EventHistoryStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [LogEntry]())
    nonisolated let retentionPolicy = EventHistoryRetentionPolicy.default

    func setWriteFailureHandler(_ handler: (@Sendable (String) -> Void)?) {}

    func enqueue(_ entry: LogEntry) {
        lock.withLock { $0.append(entry) }
    }

    func flush() async {}

    func hydrate(maxRecentCount: Int, shares: [ShareConfig]) async -> EventHistoryHydration {
        let sorted = recordedEntries().sorted { $0.timestamp < $1.timestamp }
        let newest = Array(sorted.suffix(min(maxRecentCount, retentionPolicy.maxMemoryHydrationCount)).reversed())
        return EventHistoryHydration(
            recentEntries: newest,
            totalCount: sorted.count,
            connectionSummaries: [:]
        )
    }

    func loadAllEntries() async -> [LogEntry] {
        recordedEntries()
    }

    func retainedCount() async -> Int {
        lock.withLock { $0.count }
    }

    func exportHistory(to url: URL, appVersion: String, osVersion: String) async throws -> Int {
        0
    }

    func clear() async throws {
        lock.withLock { $0.removeAll() }
    }

    func recordedEntries() -> [LogEntry] {
        lock.withLock { $0 }
    }
}
