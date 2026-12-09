import Foundation
import Testing
@testable import ShareKeeper

/// Pins the engine/`AppViewModel` teardown contract: `stop()` is authoritative, leaves
/// nothing armed, flushes pending event history, and a concurrent `start()` may not
/// resurrect observers or timers afterwards.
struct EngineLifecycleTests {
    @Test func stopThenStartReArmsBackgroundWork() async throws {
        let tempDir = try makeTestTempDirectory(name: "LifecycleRestart")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)

        await harness.engine.start()
        let running = await harness.engine.backgroundTaskState()
        #expect(running.lifecycleState == .running)
        #expect(running.hasWatchdogTask)
        #expect(running.hasNetworkTask)
        #expect(running.workspaceObserverCount == 2)

        await harness.engine.stop()
        let stopped = await harness.engine.backgroundTaskState()
        #expect(stopped.isFullyTornDown)

        await harness.engine.start()
        let restarted = await harness.engine.backgroundTaskState()
        #expect(restarted.lifecycleState == .running)
        #expect(restarted.hasWatchdogTask)
        #expect(restarted.hasNetworkTask)
        #expect(restarted.workspaceObserverCount == 2)

        await harness.engine.stop()
        let final = await harness.engine.backgroundTaskState()
        #expect(final.isFullyTornDown)
    }

    @Test func stopWinsOverAStartThatIsStillLoading() async throws {
        let tempDir = try makeTestTempDirectory(name: "LifecycleStopDuringStart")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let startTask = Task {
            await harness.engine.start()
        }

        try await waitUntil(description: "engine leaving the idle lifecycle state") {
            await harness.engine.backgroundTaskState().lifecycleState != .idle
        }

        await harness.engine.stop()
        await startTask.value

        let state = await harness.engine.backgroundTaskState()
        #expect(state.lifecycleState == .idle)
        #expect(!state.hasWatchdogTask)
        #expect(!state.hasNetworkTask)
        #expect(state.workspaceObserverCount == 0)
    }

    @Test func stopFlushesPendingEventHistoryWithoutAnExplicitFlush() async throws {
        let tempDir = try makeTestTempDirectory(name: "LifecycleHistoryFlush")
        defer { tempDir.cleanup() }

        let historyStore = EventHistoryStore(applicationSupportDirectory: tempDir.url)
        let (engine, _, _, _, _, _) = makeEngine(
            tempDir: tempDir,
            eventHistoryStore: historyStore
        )

        await engine.start()

        let share = makeTestShare(displayName: "FlushCheck", host: "nas.local", portOverride: 1545)
        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)

        await engine.stop()

        // A fresh store over the same directory represents the next app launch: every
        // event queued before shutdown must already be on disk.
        let reloaded = EventHistoryStore(applicationSupportDirectory: tempDir.url)
        let entries = await reloaded.loadAllEntries()
        #expect(entries.contains { $0.shareName == "FlushCheck" })
    }

    @Test @MainActor func viewModelStopStopsMirroringEngineState() async throws {
        let tempDir = try makeTestTempDirectory(name: "LifecycleViewModelStop")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel()
        viewModel.start()

        let mirrored = makeTestShare(displayName: "Mirrored", host: "nas.local", portOverride: 1545)
        #expect(await viewModel.addOrUpdateShare(mirrored, password: "pw") == .success)
        try await waitUntil(description: "view model mirrors the new share") {
            viewModel.shares.contains { $0.id == mirrored.id }
        }

        await viewModel.stop()

        let ignored = makeTestShare(displayName: "IgnoredAfterStop", host: "nas2.local", portOverride: 1546)
        #expect(await harness.engine.addOrUpdateShare(ignored, password: "pw") == .success)

        try? await Task.sleep(for: .milliseconds(150))
        #expect(viewModel.shares.count == 1)
        #expect(viewModel.shares.contains { $0.id == mirrored.id })

        let engineState = await harness.engine.backgroundTaskState()
        #expect(engineState.lifecycleState == .idle)
        #expect(!engineState.hasWatchdogTask)
        #expect(engineState.workspaceObserverCount == 0)
    }
}
