import Foundation
import Observation
import os
import Testing
@testable import ShareKeeper

/// Pins `AppViewModel`'s observable state contract and the `ObservationTracker` bridge that
/// replaces the old manual observer registry.
struct AppViewModelTests {
    @Test @MainActor func exposesEngineStateThroughOneSnapshot() async throws {
        let tempDir = try makeTestTempDirectory(name: "ViewModelSnapshot")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel()
        viewModel.start()
        defer { Task { await viewModel.stop() } }

        let share = makeTestShare(displayName: "Mirror", host: "nas.local", portOverride: 1545)
        #expect(await viewModel.addOrUpdateShare(share, password: "pw") == .success)

        try await waitUntil(description: "snapshot mirrors the new share") {
            viewModel.snapshot.shares.contains { $0.id == share.id }
        }

        let snapshot = viewModel.snapshot
        #expect(viewModel.shares == snapshot.shares)
        #expect(viewModel.statuses == snapshot.statuses)
        #expect(viewModel.logs == snapshot.logs)
        #expect(viewModel.preferences == snapshot.preferences)
        #expect(viewModel.networkSummary == snapshot.networkSummary)
        #expect(viewModel.isCheckingAll == snapshot.isCheckingAll)
        #expect(viewModel.currentSnapshot == snapshot)
    }

    @Test @MainActor func snapshotIsObservableWithoutAManualRegistry() async throws {
        let tempDir = try makeTestTempDirectory(name: "ViewModelObservation")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel()
        viewModel.start()
        defer { Task { await viewModel.stop() } }

        let didChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = viewModel.shares.count
        } onChange: {
            Task { @MainActor in
                didChange.withLock { $0 = true }
            }
        }

        let share = makeTestShare(displayName: "Tracked", host: "nas.local", portOverride: 1548)
        #expect(await viewModel.addOrUpdateShare(share, password: "pw") == .success)

        try await waitUntil(description: "Observation wakes the tracked read") {
            didChange.withLock { $0 }
        }
    }

    @Test func noOpPreferenceUpdateProducesNoSnapshotDelta() async throws {
        let tempDir = try makeTestTempDirectory(name: "ViewModelNoOpDelta")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        await harness.engine.start()

        let before = await harness.currentSnapshot()
        await harness.engine.updateWatchdogInterval(before.preferences.watchdogInterval)
        let after = await harness.currentSnapshot()
        #expect(before == after)

        await harness.engine.updateWatchdogInterval(.fifteenSeconds)
        let changed = await harness.currentSnapshot()
        #expect(changed.preferences.watchdogInterval == .fifteenSeconds)

        await harness.stop()
    }

    @Test @MainActor func volumeRevisionsBumpWithoutTouchingTheSnapshot() async throws {
        let tempDir = try makeTestTempDirectory(name: "ViewModelVolumeRevision")
        defer { tempDir.cleanup() }

        let volumes = TestVolumeObserver()
        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel(volumeMonitor: volumes)
        #expect(viewModel.volumeRevision == 0)
        #expect(viewModel.snapshot == .empty)

        viewModel.start()
        volumes.emit(.mounted(url: URL(fileURLWithPath: "/Volumes/Injected")))
        try await waitUntil(description: "volume change advances the revision") {
            viewModel.volumeRevision > 0
        }

        volumes.emit(.unmounted(url: URL(fileURLWithPath: "/Volumes/Injected")))
        try await waitUntil(description: "unmount advances the revision again") {
            viewModel.volumeRevision > 1
        }

        #expect(volumes.recordedChanges().count == 2)
        await viewModel.stop()
    }

    @Test @MainActor func stoppedViewModelIgnoresVolumeChanges() async throws {
        let tempDir = try makeTestTempDirectory(name: "ViewModelVolumeStop")
        defer { tempDir.cleanup() }

        let volumes = TestVolumeObserver()
        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel(volumeMonitor: volumes)
        viewModel.start()

        await viewModel.stop()
        volumes.emit(.mounted(url: URL(fileURLWithPath: "/Volumes/Late")))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(viewModel.volumeRevision == 0)
    }

    @Test @MainActor func trackerWakesOncePerChangeAndStopsAfterCancel() async throws {
        let model = ObservationProbeModel()
        let wakeCount = OSAllocatedUnfairLock(initialState: 0)
        let tracker = ObservationTracker(
            read: { [weak model] in _ = model?.value },
            onChange: { wakeCount.withLock { $0 += 1 } }
        )

        model.value = 1
        try await waitUntil(description: "tracker wakes for the change") {
            wakeCount.withLock { $0 } >= 1
        }

        tracker.cancel()
        let wakesBeforeCancel = wakeCount.withLock { $0 }
        model.value = 2
        try? await Task.sleep(for: .milliseconds(60))
        #expect(wakeCount.withLock { $0 } == wakesBeforeCancel)
    }
}

@Observable
@MainActor
private final class ObservationProbeModel {
    var value = 0
}
