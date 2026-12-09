import Foundation
import Testing
@testable import ShareKeeper

/// Covers the utility-queue helpers that keep blocking Security/CoreWLAN reads off the
/// engine actor.
struct ServiceIOHelperTests {
    @Test func keychainReadHopsOffTheCallerAndReportsFailures() async throws {
        let shareID = UUID()
        let keychain = TestKeychainStore()
        keychain.seedPassword("s3cret", for: shareID)

        let loaded = await keychain.loadedPassword(for: shareID)
        switch loaded {
        case let .success(password):
            #expect(password == "s3cret")
        case .failure:
            Issue.record("Expected a stored password")
        }

        keychain.setFailOnLoad(true)
        let failed = await keychain.loadedPassword(for: shareID)
        switch failed {
        case .success:
            Issue.record("Expected the injected load failure")
        case let .failure(error):
            #expect(!error.localizedDescription.isEmpty)
        }
        #expect(keychain.loadCallCount() == 2)
    }

    @Test func ssidReadReturnsTheProbedValueWithoutBlocking() async throws {
        let probe = TestNetworkProbe()
        probe.setWiFiSSID("HomeNet")
        let ssid = await probe.currentWiFiSSID()
        #expect(ssid == "HomeNet")

        probe.setWiFiSSID(nil)
        let missing = await probe.currentWiFiSSID()
        #expect(missing == nil)
    }

    @Test func engineLoadPasswordSurfacesKeychainFailureWithoutLosingTheValue() async throws {
        let tempDir = try makeTestTempDirectory(name: "EngineKeychainHop")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Hop", host: "nas.local", sharePaths: ["Media"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw123") == .success)

        let loaded = await harness.engine.loadPassword(for: share.id)
        #expect(loaded.password == "pw123")
        #expect(loaded.errorMessage == nil)

        harness.keychain.setFailOnLoad(true)
        let failed = await harness.engine.loadPassword(for: share.id)
        #expect(failed.password.isEmpty)
        #expect(failed.errorMessage != nil)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.logs.contains { $0.shareName == "Keychain" && $0.level == .error })
    }
}
