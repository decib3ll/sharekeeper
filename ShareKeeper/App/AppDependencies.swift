import Foundation

/// Composition root wiring ShareKeeper's background actors, concrete platform services, and `@MainActor` UI state.
@MainActor
final class AppDependencies {
    private let configStore: ConfigStore
    private let eventHistoryStore: EventHistoryStore
    private let keychain: any KeychainStoring
    private let mounter: any ShareMounting
    private let networkMonitor: NetworkMonitor
    private let notificationManager: any NotificationManaging
    private let mountEngine: MountEngine
    let appViewModel: AppViewModel

    init() {
        let configStore = ConfigStore()
        let eventHistoryStore = EventHistoryStore()
        let keychain = KeychainService()
        let mounter = NetFSMounter()
        let networkMonitor = NetworkMonitor()
        let notificationManager = NotificationService()
        let mountEngine = MountEngine(
            configStore: configStore,
            keychain: keychain,
            mounter: mounter,
            networkMonitor: networkMonitor,
            notificationManager: notificationManager,
            eventHistoryStore: eventHistoryStore
        )
        let appViewModel = AppViewModel(
            engine: mountEngine,
            volumeMonitor: WorkspaceVolumeMonitor()
        )

        self.configStore = configStore
        self.eventHistoryStore = eventHistoryStore
        self.keychain = keychain
        self.mounter = mounter
        self.networkMonitor = networkMonitor
        self.notificationManager = notificationManager
        self.mountEngine = mountEngine
        self.appViewModel = appViewModel

        // One design-system-wide observer replaces the per-card/per-badge subscriptions.
        AccessibilityDisplay.shared.start()
        self.appViewModel.start()
    }
}
