import Foundation

/// Composition root wiring ShareKeeper's background actors, concrete platform services, and `@MainActor` UI state.
@MainActor
final class AppDependencies {
    let configStore: ConfigStore
    let eventHistoryStore: EventHistoryStore
    let keychain: any KeychainStoring
    let mounter: any ShareMounting
    let networkMonitor: NetworkMonitor
    let notificationManager: any NotificationManaging
    let mountEngine: MountEngine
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
        let appViewModel = AppViewModel(engine: mountEngine)

        self.configStore = configStore
        self.eventHistoryStore = eventHistoryStore
        self.keychain = keychain
        self.mounter = mounter
        self.networkMonitor = networkMonitor
        self.notificationManager = notificationManager
        self.mountEngine = mountEngine
        self.appViewModel = appViewModel

        self.appViewModel.start()
    }
}
