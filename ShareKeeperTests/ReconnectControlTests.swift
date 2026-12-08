import Foundation
import os
import Testing
@testable import ShareKeeper

struct ReconnectControlTests {
    @Test func pausedShareSkipsAutomaticReconnectButManualActionsStillMount() async throws {
        let tempDir = try makeTestTempDirectory(name: "PausedReconnect")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/PausedShare")
        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        let share = makePausedShare(
            displayName: "PausedShare",
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["PausedShare"]
        )

        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
        #expect(harness.mounter.recordedMountCalls().isEmpty)
        #expect(await harness.currentSnapshot().statuses[share.id] == .notMounted)

        // Explicit Mount All is a user action and should mount a paused share
        // without changing the saved pause preference.
        await harness.engine.mountAll()
        #expect(harness.mounter.recordedMountCalls().count == 1)
        #expect(await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(try await harness.configStore.loadShares().first?.isAutoReconnectPaused == true)

        // Pause is persisted and an unexpected unmount does not auto-reconnect.
        await harness.engine.setAutoReconnectPaused(true, for: share.id)
        harness.mounter.setVolumes([])
        await harness.engine.handleWorkspaceUnmount(at: mountPoint)
        #expect(harness.mounter.recordedMountCalls().count == 1)
        #expect(await harness.currentSnapshot().statuses[share.id] == .disconnected(lastError: "Dropped by macOS"))

        // Retry Immediately bypasses the pause.
        await harness.engine.retryShareNow(id: share.id)
        #expect(harness.mounter.recordedMountCalls().count == 2)
        #expect(await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))

        // Resuming automatic reconnect clears the manual-unmount guard and mounts.
        await harness.engine.unmountShare(id: share.id)
        #expect(await harness.currentSnapshot().statuses[share.id] == .disconnected(lastError: nil))
        await harness.engine.setAutoReconnectPaused(false, for: share.id)
        #expect(harness.mounter.recordedMountCalls().count == 3)
        #expect(try await harness.configStore.loadShares().first?.isAutoReconnectPaused == false)
    }

    @Test func retryLimitExhaustsAutomaticRetriesUntilManualRetry() async throws {
        let tempDir = try makeTestTempDirectory(name: "RetryLimit")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Limited")
        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.configureMountResult(status: -1, mountPoints: [])

        let share = makeTestShare(
            displayName: "Limited",
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["Limited"],
            retryPolicy: makeTestRetryPolicy(mode: .fixed, fixedIntervalSeconds: 60, maxAttempts: 1)
        )

        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
        #expect(await harness.currentSnapshot().retryStates[share.id]?.attempt == 1)
        #expect(await harness.currentSnapshot().retryStates[share.id]?.isExhausted == false)

        // Force the next automatic attempt immediately rather than waiting 60s.
        await harness.engine.performScheduledRetry(for: share.id)
        let exhaustedState = await harness.currentSnapshot().retryStates[share.id]
        #expect(exhaustedState?.attempt == 1)
        #expect(exhaustedState?.isExhausted == true)
        #expect(exhaustedState?.nextRetryDate == nil)

        // Retry Immediately resets the exhausted backoff and succeeds.
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await harness.engine.retryShareNow(id: share.id)
        #expect(await harness.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(await harness.currentSnapshot().retryStates[share.id] == nil)
    }

    @Test func pausingWhileConnectingLeavesNoStaleConnectingState() async throws {
        let tempDir = try makeTestTempDirectory(name: "PauseWhileConnecting")
        defer { tempDir.cleanup() }

        let gateState = OSAllocatedUnfairLock<(
            entered: CheckedContinuation<Void, Never>?,
            release: CheckedContinuation<Void, Never>?
        )>(initialState: (nil, nil))

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "SlowHost", host: "slow.local", sharePaths: ["Media"])

        harness.networkProbe.setTCPReachable(false)
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
        #expect(harness.mounter.recordedMountCalls().isEmpty)

        harness.networkProbe.setTCPReachable(true)
        harness.networkProbe.setResolveHostHook { _ in
            await withCheckedContinuation { continuation in
                let entered = gateState.withLock { state -> CheckedContinuation<Void, Never>? in
                    state.release = continuation
                    let enteredCont = state.entered
                    state.entered = nil
                    return enteredCont
                }
                entered?.resume()
            }
        }

        let enteredTask = Task {
            await withCheckedContinuation { continuation in
                let releaseReady = gateState.withLock { state -> Bool in
                    if state.release != nil {
                        return true
                    }
                    state.entered = continuation
                    return false
                }
                if releaseReady {
                    continuation.resume()
                }
            }
        }

        let reconnectTask = Task {
            await harness.engine.reconcileAndMount(forceRetry: true)
        }

        await enteredTask.value

        let midConnectSnapshot = await harness.currentSnapshot()
        #expect(midConnectSnapshot.statuses[share.id] == .connecting)

        let pauseResult = await harness.engine.setAutoReconnectPaused(true, for: share.id)
        #expect(pauseResult == .success)

        let releaseCont = gateState.withLock { state -> CheckedContinuation<Void, Never>? in
            let cont = state.release
            state.release = nil
            return cont
        }
        releaseCont?.resume()

        await reconnectTask.value

        let finalSnapshot = await harness.currentSnapshot()
        #expect(finalSnapshot.statuses[share.id] == .notMounted)
        #expect(finalSnapshot.diagnostics[share.id]?.stage == .paused)
        #expect(harness.mounter.recordedMountCalls().isEmpty)
        #expect(try await harness.configStore.loadShares().first?.isAutoReconnectPaused == true)
    }
}
