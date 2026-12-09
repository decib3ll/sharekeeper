import Foundation
import Testing
@testable import ShareKeeper

/// Shared test harness bundling `MountEngine`, `ConfigStore`, and deterministic test doubles
/// backed by an isolated temporary directory.
nonisolated struct EngineTestHarness {
    let tempDir: TempTestDirectory
    let configStore: ConfigStore
    let keychain: TestKeychainStore
    let mounter: TestShareMounting
    let networkProbe: TestNetworkProbe
    let notifications: TestNotificationManager
    let eventHistoryStore: TestEventHistoryStore
    let engine: MountEngine

    func currentSnapshot() async -> MountEngineSnapshot {
        await engine.currentSnapshot()
    }

    func flush() async {
        await engine.flushEventHistory()
    }

    func stop() async {
        await engine.stop()
    }

    @MainActor
    func makeViewModel(volumeMonitor: (any VolumeObserving)? = nil) -> AppViewModel {
        AppViewModel(engine: engine, volumeMonitor: volumeMonitor)
    }

    func cleanup() {
        tempDir.cleanup()
    }
}

nonisolated func makeEngineHarness(
    tempDir: TempTestDirectory,
    keychain: TestKeychainStore = TestKeychainStore(),
    mounter: TestShareMounting = TestShareMounting(),
    networkProbe: TestNetworkProbe = TestNetworkProbe(),
    notifications: TestNotificationManager = TestNotificationManager(),
    eventHistoryStore: TestEventHistoryStore = TestEventHistoryStore()
) -> EngineTestHarness {
    let configStore = ConfigStore(applicationSupportDirectory: tempDir.url)
    let engine = MountEngine(
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkMonitor: networkProbe,
        notificationManager: notifications,
        eventHistoryStore: eventHistoryStore
    )
    return EngineTestHarness(
        tempDir: tempDir,
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkProbe: networkProbe,
        notifications: notifications,
        eventHistoryStore: eventHistoryStore,
        engine: engine
    )
}

/// Overload for disk-backed `EventHistoryStore` or custom `EventHistoryStoring` engine tests.
nonisolated func makeEngine(
    tempDir: TempTestDirectory,
    keychain: TestKeychainStore = TestKeychainStore(),
    mounter: TestShareMounting = TestShareMounting(),
    networkProbe: TestNetworkProbe = TestNetworkProbe(),
    notifications: TestNotificationManager = TestNotificationManager(),
    eventHistoryStore: any EventHistoryStoring
) -> (
    engine: MountEngine,
    configStore: ConfigStore,
    keychain: TestKeychainStore,
    mounter: TestShareMounting,
    networkProbe: TestNetworkProbe,
    notifications: TestNotificationManager
) {
    let configStore = ConfigStore(applicationSupportDirectory: tempDir.url)
    let engine = MountEngine(
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkMonitor: networkProbe,
        notificationManager: notifications,
        eventHistoryStore: eventHistoryStore
    )
    return (engine, configStore, keychain, mounter, networkProbe, notifications)
}

/// Polls an async condition with short cooperative yields up to a hard deadline, failing explicitly
/// on timeout instead of relying on an unguarded sleep.
nonisolated func waitUntil(
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(5),
    description: String = "async condition",
    condition: () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while true {
        if await condition() {
            return
        }
        if clock.now >= deadline {
            Issue.record("Timed out after \(timeout) waiting for \(description)")
            throw CancellationError()
        }
        await Task.yield()
        try await Task.sleep(for: pollInterval)
    }
}
