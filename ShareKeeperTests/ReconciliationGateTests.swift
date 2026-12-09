import Foundation
import os
import Testing
@testable import ShareKeeper

/// Pins reconciliation coalescing: exactly one pass runs at a time, coalesced requests merge
/// into it, a cancelled waiter never hangs, and `isCheckingAll` stays true until every
/// outstanding caller has finished.
struct ReconciliationGateTests {
    @Test func coalescedRequestMergesIntoTheRunningPass() async throws {
        let gate = ReconciliationGate()
        let passCount = OSAllocatedUnfairLock(initialState: 0)
        let entered = SignalGate()
        let release = SignalGate()

        let owner = Task {
            await gate.run(forceRetry: false, userInitiated: false) { _, _ in
                let count = passCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    entered.signal()
                    await release.wait()
                }
            }
        }

        await entered.wait()

        let waiter = Task {
            await gate.run(forceRetry: true, userInitiated: true) { _, _ in
                passCount.withLock { $0 += 1 }
            }
        }

        try await waitUntil(description: "second request parks behind the gate") {
            (await gate.state()).waiterCount == 1
        }
        let midState = await gate.state()
        #expect(midState.isRunning)

        release.signal()
        let ownerRanWork = await owner.value
        let waiterRanWork = await waiter.value

        #expect(ownerRanWork == true)
        // The waiter's request was folded into the owner's pass loop instead of racing it.
        #expect(waiterRanWork == false)
        #expect(passCount.withLock { $0 } == 2)
        #expect(!(await gate.state()).isRunning)
    }

    @Test func cancelledWaiterWakesWithoutWaitingForTheOwner() async throws {
        let gate = ReconciliationGate()
        let entered = SignalGate()
        let release = SignalGate()

        let owner = Task {
            await gate.run(forceRetry: false, userInitiated: false) { _, _ in
                entered.signal()
                await release.wait()
            }
        }
        await entered.wait()

        let waiter = Task {
            await gate.run(forceRetry: false, userInitiated: false) { _, _ in }
        }
        try await waitUntil(description: "waiter parked") {
            (await gate.state()).waiterCount == 1
        }

        waiter.cancel()
        // Must return even though the owner is still blocked.
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = await waiter.value
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(completed)

        release.signal()
        _ = await owner.value
    }

    @Test func isCheckingAllRemainsTrueWhileACoalescedPassIsPending() async throws {
        let tempDir = try makeTestTempDirectory(name: "ReconcileOwnership")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Gate", host: "nas.local", sharePaths: ["Gate"])
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        // Force the next pass to reach the DNS stage: drop the mount and make mounting fail,
        // otherwise an already-connected share short-circuits before any probe.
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

        let first = Task {
            await harness.engine.reconcileAndMount(forceRetry: true)
        }
        await entered.wait()

        let second = Task {
            await harness.engine.reconcileAndMount(forceRetry: true)
        }
        try await waitUntil(description: "both passes counted") {
            (await harness.engine.reconciliationState()).passCount == 2
        }
        #expect((await harness.engine.reconciliationState()).isCheckingAll)

        release.signal()
        await first.value
        await second.value

        let final = await harness.engine.reconciliationState()
        #expect(final.passCount == 0)
        #expect(final.isCheckingAll == false)
    }
}
