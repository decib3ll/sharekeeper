import Darwin
import Foundation
import Testing
@testable import ShareKeeper

/// Work-order I5: engine-level coverage for mount edge cases — wake from sleep,
/// network loss/recovery, Wi-Fi SSID transitions, and credential rejection.
/// All scenarios run against the deterministic doubles; no real volumes involved.
struct MountEdgeCaseTests {
    @Test func wakeFromSleepResetsPendingBackoffAndRemountsAfterGrace() async throws {
        let tempDir = try makeTestTempDirectory(name: "WakeRemount")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Wake", host: "nas.local", sharePaths: ["Media"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        // First attempt fails, leaving a pending backoff (5 s by default policy).
        harness.mounter.configureMountResult(status: -1, mountPoints: [])
        await harness.engine.mountShare(id: share.id, forceRetry: true)
        let failedCalls = harness.mounter.mountCallsCount()
        #expect(failedCalls > 0)
        #expect(await harness.currentSnapshot().statuses[share.id]?.isConnected != true)

        // The server comes back; the next automatic attempt would be blocked by the
        // backoff, so the only path to a fresh attempt is the wake handling itself.
        let mountPoint = URL(fileURLWithPath: "/Volumes/WakeMedia")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        await harness.engine.handleSystemWake()

        // Wake waits ~3 s for interfaces, well inside the 5 s backoff window.
        try await waitUntil(
            timeout: .seconds(10),
            description: "wake grace elapses and the share remounts despite the pending backoff"
        ) {
            await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint)
        }
        #expect(harness.mounter.mountCallsCount() > failedCalls)
        await harness.stop()
        harness.cleanup()
    }

    @Test func networkLossMarksPendingSharesUnreachableAndRecoveryRemounts() async throws {
        let tempDir = try makeTestTempDirectory(name: "NetworkLoss")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Flap", host: "nas.local", sharePaths: ["Media"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        // Mounted while the network is satisfied, so the loss pass finds the share idle.
        harness.mounter.configureMountResult(status: -1, mountPoints: [])
        await harness.engine.start()

        await harness.engine.mountShare(id: share.id, forceRetry: true)
        #expect(await harness.currentSnapshot().statuses[share.id]?.isConnected != true)

        // Connectivity lost: the pending share must be reported unreachable with the
        // local-network diagnostic rather than a generic mount failure.
        harness.networkProbe.setSnapshot(
            NetworkSnapshot(isSatisfied: false, interfaceSignature: "lost", wifiSSID: nil)
        )
        try await waitUntil(
            timeout: .seconds(4),
            description: "network-loss snapshot marks the share unreachable"
        ) {
            await harness.currentSnapshot().statuses[share.id] == .unreachable
        }
        let lostDiagnostic = await harness.currentSnapshot().diagnostics[share.id]
        #expect(lostDiagnostic?.stage == .localNetwork)

        // Connectivity restored: mount succeeds after the ~1 s debounce.
        let mountPoint = URL(fileURLWithPath: "/Volumes/FlapMedia")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        harness.networkProbe.setSnapshot(
            NetworkSnapshot(isSatisfied: true, interfaceSignature: "wifi", wifiSSID: nil)
        )
        try await waitUntil(
            timeout: .seconds(8),
            description: "recovered network triggers an automatic remount"
        ) {
            await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint)
        }
        await harness.stop()
        harness.cleanup()
    }

    @Test func wifiFilterBlocksMountUntilRequiredSSIDAppears() async throws {
        let tempDir = try makeTestTempDirectory(name: "SSIDTransition")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(
            displayName: "Office",
            host: "nas.local",
            sharePaths: ["Media"],
            wifiSSIDFilter: "Office"
        )
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        let mountPoint = URL(fileURLWithPath: "/Volumes/OfficeMedia")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        harness.networkProbe.setWiFiSSID("CoffeeShop")

        // On a disallowed network the attempt is blocked even when forced.
        await harness.engine.mountShare(id: share.id, forceRetry: true)
        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.statuses[share.id] == .waitingForWiFi(requiredSSID: "Office"))
        #expect(snapshot.diagnostics[share.id]?.stage == .wifiFilter)
        #expect(harness.mounter.mountCallsCount() == 0)

        // Transition onto the required network: the same forced attempt now mounts.
        harness.networkProbe.setWiFiSSID("Office")
        await harness.engine.mountShare(id: share.id, forceRetry: true)
        try await waitUntil(description: "mount proceeds once the required SSID is active") {
            await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint)
        }
        #expect(harness.mounter.mountCallsCount() > 0)
        await harness.stop()
        harness.cleanup()
    }

    @Test func credentialRejectionClassifiesAuthenticationFailure() async throws {
        let tempDir = try makeTestTempDirectory(name: "AuthRejection")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Locked", host: "nas.local", sharePaths: ["Media"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "wrong-pw") == .success)

        // EAUTH mirrors the NetFS result for a rejected username/password (SecurityAgent
        // would be the interactive variant, which is not exercised deterministically).
        harness.mounter.configureMountResult(status: Int32(EAUTH), mountPoints: [])
        await harness.engine.mountShare(id: share.id, forceRetry: true)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.statuses[share.id]?.isConnected != true)
        let diagnostic = snapshot.diagnostics[share.id]
        #expect(diagnostic?.stage == .authentication)
        #expect(diagnostic?.statusCode == Int32(EAUTH))
        // Authentication failures are not transient: the share falls back into the
        // retry policy rather than a "keep retrying lightly" state.
        #expect(diagnostic?.isTransient == false)

        // Fixing the credential path yields a clean mount on the next forced pass.
        let mountPoint = URL(fileURLWithPath: "/Volumes/LockedMedia")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await harness.engine.mountShare(id: share.id, forceRetry: true)
        try await waitUntil(description: "share recovers after the credential failure clears") {
            await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint)
        }
        await harness.stop()
        harness.cleanup()
    }
}
