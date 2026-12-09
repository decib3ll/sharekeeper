import Foundation
import Testing
@testable import ShareKeeper

struct DiscoveryCacheStoreTests {
    @Test func upsertsDeduplicatesOverwritesRefreshesLastSeenAndUses0600Permissions() async throws {
        let tempDir = try makeTestTempDirectory(name: "DiscoveryCacheUpsert")
        defer { tempDir.cleanup() }

        let clock = TestClock(initialDate: Date(timeIntervalSince1970: 1_765_000_000))
        let store = DiscoveryCacheStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )

        let first = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local.",
            port: 445,
            instanceName: "Home NAS",
            candidatePaths: ["/Media", "Backups"]
        )
        let webdav = DiscoveredServer(
            protocolType: .webdavs,
            host: "cloud.local",
            port: 8443,
            instanceName: "Nextcloud",
            candidatePaths: ["/remote.php/dav/files/alice/"]
        )

        let initial = try await store.upsertLiveServers([first, webdav])
        #expect(initial.count == 2)
        #expect(initial.first(where: { $0.protocolType == .smb })?.host == "nas.local")
        #expect(initial.first(where: { $0.protocolType == .smb })?.candidatePaths == ["Media", "Backups"])
        #expect(initial.first(where: { $0.protocolType == .smb })?.lastSeen == clock.now)

        let cacheURL = tempDir.url.appendingPathComponent("ShareKeeper/DiscoveryCache.json")
        if supportsPOSIXPermissionTests {
            let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
            let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(permissions == 0o600)
        }

        // Re-scan with equivalent host casing / trailing dot overwrites in-place and refreshes lastSeen.
        let later = clock.advance(by: 600)
        let rescanned = DiscoveredServer(
            protocolType: .smb,
            host: "NAS.LOCAL",
            port: 445,
            instanceName: "Home NAS (Updated)",
            candidatePaths: ["Public"]
        )
        let updated = try await store.upsertLiveServers([rescanned])
        #expect(updated.count == 2)
        let smbEntry = try #require(updated.first { $0.protocolType == .smb })
        #expect(smbEntry.instanceName == "Home NAS (Updated)")
        #expect(smbEntry.candidatePaths == ["Public"])
        #expect(smbEntry.lastSeen == later)
    }

    @Test func prunesEntriesUnseenForThirtyDaysOnLoad() async throws {
        let tempDir = try makeTestTempDirectory(name: "DiscoveryCacheTTL")
        defer { tempDir.cleanup() }

        let clock = TestClock(initialDate: Date(timeIntervalSince1970: 1_765_000_000))
        let store = DiscoveryCacheStore(
            applicationSupportDirectory: tempDir.url,
            nowProvider: clock.provider
        )

        let staleServer = DiscoveredServer(
            protocolType: .smb,
            host: "old-nas.local",
            port: 445,
            instanceName: "Old NAS"
        )
        try await store.upsertLiveServers([staleServer])

        // 29 days later: still retained, then a second server appears.
        clock.advance(days: 29)
        let freshServer = DiscoveredServer(
            protocolType: .webdav,
            host: "fresh-dav.local",
            port: 80,
            instanceName: "Fresh DAV"
        )
        try await store.upsertLiveServers([freshServer])
        #expect(try await store.loadEntries().count == 2)

        // Advance 1 more day (30 days since staleServer, 1 day since freshServer).
        clock.advance(days: 1)
        let loaded = try await store.loadEntries()
        #expect(loaded.count == 1)
        #expect(loaded.first?.host == "fresh-dav.local")
    }

    @Test func quarantinesCorruptCacheFileAndDeduplicatesKeys() async throws {
        let tempDir = try makeTestTempDirectory(name: "DiscoveryCacheCorrupt")
        defer { tempDir.cleanup() }

        let appDir = tempDir.url.appendingPathComponent("ShareKeeper", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let cacheURL = appDir.appendingPathComponent("DiscoveryCache.json")
        try Data("not valid json".utf8).write(to: cacheURL)

        let store = DiscoveryCacheStore(applicationSupportDirectory: tempDir.url)
        await #expect(throws: ConfigStoreError.self) {
            _ = try await store.loadEntries()
        }
        #expect(FileManager.default.fileExists(atPath: cacheURL.path) == false)

        // Saving after corruption succeeds cleanly and distinguishes distinct ports on the same host.
        let port445 = DiscoveredServer(protocolType: .smb, host: "nas.local", port: 445, instanceName: "NAS")
        let port1445 = DiscoveredServer(protocolType: .smb, host: "nas.local", port: 1445, instanceName: "NAS Alt")
        let saved = try await store.upsertLiveServers([port445, port1445])
        #expect(saved.count == 2)
    }

    @Test func txtPathHintsParseCaseInsensitivelyAndNormalize() {
        let txtData = NetService.data(fromTXTRecord: [
            "Path": Data("/Media/".utf8),
            "other": Data("ignored".utf8)
        ])
        let hints = BonjourServiceBrowser.parseTXTPathHints(from: txtData)
        #expect(hints == ["Media"])
    }
}
