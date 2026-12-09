import Foundation
import os
import Testing
@testable import ShareKeeper

/// Pins that a mount pass never uses a configuration the user already replaced: the live
/// share is re-read after every suspension point, and a destination that moved mid-probe is
/// re-reconciled instead of being mounted from the stale snapshot.
struct StaleConfigurationTests {
    @Test func mountUsesHostEditedWhileThePassWasSuspended() async throws {
        let tempDir = try makeTestTempDirectory(name: "StaleConfigMount")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let mountPoint = URL(fileURLWithPath: "/Volumes/Moved")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        let share = makeTestShare(displayName: "Mover", host: "old.local", sharePaths: ["Media"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
        harness.mounter.setVolumes([])
        harness.mounter.configureMountResult(status: -1, mountPoints: [])

        let entered = SignalGate()
        let release = SignalGate()
        let resolveCount = OSAllocatedUnfairLock(initialState: 0)
        harness.networkProbe.setResolveHostHook { _ in
            let count = resolveCount.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                entered.signal()
                await release.wait()
            }
        }

        let mountTask = Task {
            await harness.engine.mountShare(id: share.id, forceRetry: true)
        }
        await entered.wait()
        #expect(await harness.currentSnapshot().statuses[share.id] == .connecting)

        // The user edits the host while the pass is parked inside DNS.
        var moved = share
        moved.host = "new.local"
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        let callsBeforeEdit = harness.mounter.recordedMountCalls().count
        #expect(await harness.engine.addOrUpdateShare(moved, password: "pw") == .success)

        release.signal()
        await mountTask.value

        // The stale pass must not commit the `old.local` URL it captured before suspending;
        // the follow-up pass mounts the current destination instead.
        try await waitUntil(description: "follow-up pass mounts the edited destination") {
            harness.mounter.recordedMountCalls().dropFirst(callsBeforeEdit).contains { $0.url.host == "new.local" }
        }
        let hostsAfterEdit = harness.mounter.recordedMountCalls().dropFirst(callsBeforeEdit).map(\.url.host)
        #expect(hostsAfterEdit.allSatisfy { $0 == "new.local" })
    }

    @Test func deletedShareStopsMidPassWithoutMounting() async throws {
        let tempDir = try makeTestTempDirectory(name: "StaleConfigDelete")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Dropper", host: "nas.local", sharePaths: ["Media"])
        harness.mounter.configureMountResult(status: -1, mountPoints: [])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
        harness.mounter.setVolumes([])

        let entered = SignalGate()
        let release = SignalGate()
        let resolveCount = OSAllocatedUnfairLock(initialState: 0)
        harness.networkProbe.setResolveHostHook { _ in
            let count = resolveCount.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                entered.signal()
                await release.wait()
            }
        }

        let mountTask = Task {
            await harness.engine.mountShare(id: share.id, forceRetry: true)
        }
        await entered.wait()

        #expect(await harness.engine.deleteShare(id: share.id) == .success)
        let callsBeforeRelease = harness.mounter.recordedMountCalls().count

        release.signal()
        await mountTask.value

        #expect(harness.mounter.recordedMountCalls().count == callsBeforeRelease)
        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares.isEmpty)
        #expect(snapshot.statuses[share.id] == nil)
    }
}
