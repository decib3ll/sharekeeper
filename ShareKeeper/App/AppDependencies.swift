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
    private let serviceDiscoverer: any ServiceDiscovering
    private let discoveryCacheStore: DiscoveryCacheStore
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
        let serviceDiscoverer = BonjourServiceBrowser()
        let discoveryCacheStore = DiscoveryCacheStore()
        // Stat the Caskroom receipts once per launch; the update service only consumes the value.
        let buildMetadata = AppBuildMetadata.current
        let installSource = InstallSourceDetector().detect(forChannel: buildMetadata.channel)
        let updateSettings = UpdateSettingsStore()
        let updateService = UpdateService(
            metadata: buildMetadata,
            installSource: installSource,
            transport: URLSessionUpdateTransport(),
            settings: updateSettings
        )
        let appViewModel = AppViewModel(
            engine: mountEngine,
            volumeMonitor: WorkspaceVolumeMonitor(),
            serviceDiscoverer: serviceDiscoverer,
            discoveryCacheStore: discoveryCacheStore,
            updateService: updateService,
            updateSettings: updateSettings
        )

        self.configStore = configStore
        self.eventHistoryStore = eventHistoryStore
        self.keychain = keychain
        self.mounter = mounter
        self.networkMonitor = networkMonitor
        self.notificationManager = notificationManager
        self.mountEngine = mountEngine
        self.serviceDiscoverer = serviceDiscoverer
        self.discoveryCacheStore = discoveryCacheStore
        self.appViewModel = appViewModel

        // One design-system-wide observer replaces the per-card/per-badge subscriptions.
        AccessibilityDisplay.shared.start()
        self.appViewModel.start()
    }
}
