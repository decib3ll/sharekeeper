import AppKit

/// Unified modal sheet ("Add Shares") that discovers SMB and WebDAV servers via Bonjour,
/// merges them with currently mounted volumes and persisted `DiscoveryCache.json` entries,
/// allows multi-path selection, probing, or manual path entry, and lets the user batch-select shares.
@MainActor
final class ConfigurationAssistantViewController: NSViewController, NSTextFieldDelegate {
    enum ScanBannerState: Equatable {
        case idle
        case scanning
        case complete
        case failed(String)
    }

    nonisolated struct HostCredential: Equatable, Sendable {
        let username: String
        let password: String
        let isGuestOrAnonymous: Bool
    }

    nonisolated struct HostCredentialRequest: Equatable, Sendable {
        let host: String
        let hostKey: String
        let displayName: String
        let initialUsername: String
        let allowsGuest: Bool
    }

    nonisolated enum HostCredentialDecision: Equatable, Sendable {
        case credentials(HostCredential)
        case skipped
    }

    private enum SelectionTarget: Hashable {
        case mounted(id: String)
        case server(discoveryKey: String)
    }

    private struct RowProbeFeedback {
        let isSuccess: Bool
        let message: String
    }

    private struct ServerRowControls {
        let discoveryKey: String
        let pathField: NSTextField
        let addPathButton: NSButton
        let probeButton: NSButton
        let probeSpinner: NSProgressIndicator
        let feedbackLabel: NSTextField
    }

    static let defaultSettleWindowSeconds: TimeInterval = 10.0

    private let viewModel: AppViewModel
    private let settleWindowSeconds: TimeInterval
    private let onSharesAdded: (([UUID]) -> Void)?
    private let onClose: (() -> Void)?

    /// Optional testing override returning inline host credentials without driving UI controls.
    var credentialPromptHandlerForTesting: ((HostCredentialRequest) async -> HostCredentialDecision)?

    private var tracker: ObservationTracker?
    private var eventStreamTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var refreshMountsTask: Task<Void, Never>?
    private var probeTasksByKey: [String: Task<Void, Never>] = [:]
    private var batchAddTask: Task<AssistantBatchAddResult?, Never>?
    private var scanGeneration: Int = 0
    private var lastObservedVolumeRevision: Int = -1
    private var didTriggerStopOnClose = false

    private(set) var scanState: ScanBannerState = .idle
    private var mountedCandidates: [ActiveMountCandidate] = []
    private var liveServersByKey: [String: DiscoveredServer] = [:]
    private var cachedEntries: [DiscoveryCacheEntry] = []
    private(set) var mergedSnapshot = DiscoveryMergeSnapshot(
        mountedCandidates: [],
        liveCandidates: [],
        cachedCandidates: []
    )

    private var selectedTargets: Set<SelectionTarget> = []
    private var selectedPathsByKey: [String: [String]] = [:]
    private var customizedPathSelectionKeys: Set<String> = []
    private var customAddedPathsByKey: [String: [String]] = [:]
    private var manualDraftPathByKey: [String: String] = [:]
    private var extraHintPathsByKey: [String: [String]] = [:]
    private var probeFeedbackByKey: [String: RowProbeFeedback] = [:]
    private var activeProbeKeys: Set<String> = []
    private var serverRowControlsByKey: [String: ServerRowControls] = [:]
    private var pathCheckboxTargetsByControlID: [ObjectIdentifier: (discoveryKey: String, path: String)] = [:]

    private var hostCredentialsByHostKey: [String: HostCredential] = [:]
    private var promptedHostKeys: Set<String> = []
    private var activeCredentialContinuation: CheckedContinuation<HostCredentialDecision, Never>?
    private var isAddingBatch = false
    private var currentTestingDisplayName: String?
    private var batchResult: AssistantBatchAddResult?

    // UI Controls
    private let titleLabel = AppKitUI.makeLabel(
        String(localized: "Add Shares"),
        font: Design.Typography.title,
        singleLine: true
    )
    private let subtitleLabel = AppKitUI.makeLabel(
        String(localized: "Adopt mounted volumes or discover SMB and WebDAV servers on your local network."),
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )

    private let topCardsStack = NSStackView()

    private let scanBannerCard = ThemedSurfaceView(
        fillColor: .cardBackground,
        borderColor: .cardBorder,
        cornerRadius: Design.Radius.control
    )
    private let scanSpinner = NSProgressIndicator()
    private let scanStatusIcon = NSImageView()
    private let scanStatusLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    private let rescanButton = NSButton(title: String(localized: "Rescan"), target: nil, action: nil)

    private let credentialPromptCard = ThemedSurfaceView(
        fillColor: .cardBackground,
        borderColor: .cardBorder,
        cornerRadius: Design.Radius.control
    )
    private let credentialIcon = NSImageView()
    private let credentialTitleLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.sectionHeader,
        singleLine: true
    )
    private let credentialSubtitleLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    private let credentialGuestCheckbox = NSButton(
        checkboxWithTitle: String(localized: "Guest / Anonymous Access"),
        target: nil,
        action: nil
    )
    private let credentialUsernameField = NSTextField()
    private let credentialPasswordField = NSSecureTextField()
    private let credentialSkipButton = NSButton(title: String(localized: "Skip Credentials"), target: nil, action: nil)
    private let credentialContinueButton = NSButton(title: String(localized: "Continue"), target: nil, action: nil)

    private let summaryBannerCard = ThemedSurfaceView(
        fillColor: .cardBackground,
        borderColor: .cardBorder,
        cornerRadius: Design.Radius.control
    )
    private let summaryBannerIcon = NSImageView()
    private let summaryTitleLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.sectionHeader,
        singleLine: true
    )
    private let summarySubtitleLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )

    private let scrollView = NSScrollView()
    private let contentStack = NSStackView()
    private let mountedSection = SettingsSectionView(title: String(localized: "Currently mounted"))
    private let liveSection = SettingsSectionView(title: String(localized: "Discovered now"))
    private let cachedSection = SettingsSectionView(title: String(localized: "Cached"))

    private let footerSpinner = NSProgressIndicator()
    private let footerStatusLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let addSelectedButton = NSButton(title: String(localized: "Add Selected"), target: nil, action: nil)

    private static let lastSeenFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    init(
        viewModel: AppViewModel,
        settleWindowSeconds: TimeInterval = ConfigurationAssistantViewController.defaultSettleWindowSeconds,
        onSharesAdded: (([UUID]) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.settleWindowSeconds = max(0.05, settleWindowSeconds)
        self.onSharesAdded = onSharesAdded
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        self.title = String(localized: "Add Shares")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        eventStreamTask?.cancel()
        settleTask?.cancel()
        refreshMountsTask?.cancel()
        batchAddTask?.cancel()
        for task in probeTasksByKey.values {
            task.cancel()
        }
        tracker?.cancel()
    }

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.setAccessibilityRole(.staticText)
        let headerStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = Design.Spacing.inset
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        configureScanBanner()
        configureCredentialPromptCard()
        configureSummaryBannerCard()
        configureScrollView()
        let separator = AppKitUI.makeSeparator()
        let footer = makeFooter()

        topCardsStack.orientation = .vertical
        topCardsStack.alignment = .leading
        topCardsStack.spacing = Design.Spacing.standard
        topCardsStack.detachesHiddenViews = true
        topCardsStack.translatesAutoresizingMaskIntoConstraints = false
        topCardsStack.addArrangedSubview(scanBannerCard)
        topCardsStack.addArrangedSubview(credentialPromptCard)
        topCardsStack.addArrangedSubview(summaryBannerCard)
        scanBannerCard.widthAnchor.constraint(equalTo: topCardsStack.widthAnchor).isActive = true
        credentialPromptCard.widthAnchor.constraint(equalTo: topCardsStack.widthAnchor).isActive = true
        summaryBannerCard.widthAnchor.constraint(equalTo: topCardsStack.widthAnchor).isActive = true

        root.addSubview(headerStack)
        root.addSubview(topCardsStack)
        root.addSubview(scrollView)
        root.addSubview(separator)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 720),
            root.heightAnchor.constraint(equalToConstant: 580),

            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: Design.Spacing.group),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Design.Spacing.section),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Design.Spacing.section),

            topCardsStack.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: Design.Spacing.wide),
            topCardsStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Design.Spacing.section),
            topCardsStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Design.Spacing.section),

            scrollView.topAnchor.constraint(equalTo: topCardsStack.bottomAnchor, constant: Design.Spacing.wide),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Design.Spacing.group),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Design.Spacing.group),

            separator.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: Design.Spacing.wide),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Design.Spacing.section),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Design.Spacing.section),

            footer.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: Design.Spacing.wide),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Design.Spacing.section),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Design.Spacing.section),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Design.Spacing.card)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lastObservedVolumeRevision = viewModel.volumeRevision
        rebuildSections()
        updateScanBanner()
        updateFooter()
        startScan()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        didTriggerStopOnClose = false
        startTrackingModelChanges(
            in: &tracker,
            viewModel: viewModel,
            includesVolumeChanges: true
        ) { [weak self] in
            self?.handleModelUpdated()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.setAccessibilityTitle(String(localized: "Add Shares"))
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopTrackingModelChanges(in: &tracker)
        cancelBatchAndCredentialPrompt()
        cancelAllDiscoveryAndProbes()
    }

    // MARK: - Testing / Inspection Helpers

    var isScanningForTesting: Bool {
        if case .scanning = scanState { return true }
        return false
    }

    var selectedCountForTesting: Int {
        selectedTargets.count
    }

    var isCredentialPromptVisibleForTesting: Bool {
        !credentialPromptCard.isHidden
    }

    var isAddingForTesting: Bool {
        isAddingBatch
    }

    var isShowingSummaryForTesting: Bool {
        batchResult != nil
    }

    var batchResultForTesting: AssistantBatchAddResult? {
        batchResult
    }

    var summaryHeadlineForTesting: String {
        summaryTitleLabel.stringValue
    }

    var footerStatusForTesting: String {
        footerStatusLabel.stringValue
    }

    func probeFeedbackForTesting(discoveryKey: String) -> (isSuccess: Bool, message: String)? {
        probeFeedbackByKey[discoveryKey].map { ($0.isSuccess, $0.message) }
    }

    func setSharePathForTesting(_ path: String, discoveryKey: String) {
        let parsed = Self.parseSharePathInputList(path)
        setSharePathsForTesting(parsed, discoveryKey: discoveryKey)
    }

    func setSharePathsForTesting(_ paths: [String], discoveryKey: String) {
        let normalized = DiscoveryKey.normalizePathHints(paths)
        customizedPathSelectionKeys.insert(discoveryKey)
        selectedPathsByKey[discoveryKey] = normalized
        if !normalized.isEmpty {
            let existingCustom = customAddedPathsByKey[discoveryKey] ?? []
            customAddedPathsByKey[discoveryKey] = DiscoveryKey.normalizePathHints(existingCustom + normalized)
        }
        manualDraftPathByKey[discoveryKey] = ""
        rebuildSections()
    }

    func addManualPathsForTesting(_ rawInput: String, discoveryKey: String) {
        manualDraftPathByKey[discoveryKey] = rawInput
        if let candidate = candidate(forDiscoveryKey: discoveryKey) {
            commitManualDraftPaths(for: candidate)
        }
    }

    func toggleCandidatePathForTesting(_ path: String, discoveryKey: String, selected: Bool) {
        guard let candidate = candidate(forDiscoveryKey: discoveryKey) else { return }
        setCandidatePathSelected(path, selected: selected, for: candidate)
    }

    func selectedSharePathsForTesting(discoveryKey: String) -> [String] {
        guard let candidate = candidate(forDiscoveryKey: discoveryKey) else {
            return selectedPathsByKey[discoveryKey] ?? []
        }
        return resolvedSharePaths(for: candidate)
    }

    func setDraftPathInputForTesting(_ rawInput: String, discoveryKey: String) {
        manualDraftPathByKey[discoveryKey] = rawInput
        if let controls = serverRowControlsByKey[discoveryKey] {
            controls.pathField.stringValue = rawInput
            controls.addPathButton.isEnabled = !rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        updateFooter()
    }

    func selectServerForTesting(discoveryKey: String, selected: Bool = true) {
        if let candidate = candidate(forDiscoveryKey: discoveryKey) {
            setServerSelection(selected, for: candidate)
        } else {
            let target = SelectionTarget.server(discoveryKey: discoveryKey)
            if selected {
                selectedTargets.insert(target)
            } else {
                selectedTargets.remove(target)
            }
            rebuildSections()
        }
    }

    func selectMountedForTesting(id: String, selected: Bool = true) {
        let target = SelectionTarget.mounted(id: id)
        if selected {
            selectedTargets.insert(target)
        } else {
            selectedTargets.remove(target)
        }
        rebuildSections()
    }

    func probeServerForTesting(discoveryKey: String) {
        guard let candidate = candidate(forDiscoveryKey: discoveryKey) else {
            return
        }
        startProbe(for: candidate)
    }

    @discardableResult
    func addSelectedForTesting() async -> AssistantBatchAddResult? {
        await runBatchAdd()
    }

    func rescanNow() {
        startScan()
    }

    // MARK: - Scan Lifecycle

    private func startScan() {
        cancelScanTasksOnly()
        batchResult = nil
        promptedHostKeys.removeAll()
        wipeTransientCredentials()
        scanGeneration += 1
        let activeGeneration = scanGeneration
        didTriggerStopOnClose = false
        liveServersByKey.removeAll()
        scanState = .scanning
        updateScanBanner()
        updateBannerAndCardVisibility()
        rebuildMergedSnapshot()
        rebuildSections()

        eventStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.viewModel.stopDiscoveryScan()
            guard !Task.isCancelled, self.scanGeneration == activeGeneration else { return }

            async let loadedCache = self.viewModel.loadDiscoveryCacheEntries()
            async let loadedMounts = self.viewModel.discoverActiveMountCandidates()
            let (entries, mounts) = await (loadedCache, loadedMounts)
            guard !Task.isCancelled, self.scanGeneration == activeGeneration else { return }

            self.cachedEntries = entries
            self.mountedCandidates = mounts
            self.rebuildMergedSnapshot()
            self.rebuildSections()

            let stream = self.viewModel.discoveryEvents()
            let listenerTask = Task { @MainActor [weak self] in
                for await event in stream {
                    guard !Task.isCancelled, let self, self.scanGeneration == activeGeneration else { break }
                    await self.handleDiscoveryEvent(event, generation: activeGeneration)
                }
            }

            self.scheduleSettleWindow(for: activeGeneration)
            await self.viewModel.startDiscoveryScan()
            await listenerTask.value
        }
    }

    private func handleDiscoveryEvent(_ event: DiscoveryEvent, generation: Int) async {
        guard scanGeneration == generation else { return }

        switch event {
        case let .found(server):
            let key = server.discoveryKey
            if let existing = liveServersByKey[key] {
                let mergedName = server.instanceName.isEmpty ? existing.instanceName : server.instanceName
                let mergedPaths = DiscoveryKey.normalizePathHints(existing.candidatePaths + server.candidatePaths)
                liveServersByKey[key] = DiscoveredServer(
                    protocolType: existing.protocolType,
                    host: existing.host,
                    port: existing.effectivePort,
                    instanceName: mergedName,
                    candidatePaths: mergedPaths
                )
            } else {
                liveServersByKey[key] = server
            }
            let updatedCache = await viewModel.persistDiscoveryCache(liveServers: Array(liveServersByKey.values))
            guard scanGeneration == generation else { return }
            cachedEntries = updatedCache
            rebuildMergedSnapshot()
            rebuildSections()
            if case .scanning = scanState {
                scheduleSettleWindow(for: generation)
            }

        case let .gone(discoveryKey):
            liveServersByKey.removeValue(forKey: discoveryKey)
            rebuildMergedSnapshot()
            rebuildSections()
            if case .scanning = scanState {
                scheduleSettleWindow(for: generation)
            }

        case let .state(state):
            switch state {
            case .discovering:
                if scanState != .scanning {
                    scanState = .scanning
                    updateScanBanner()
                }
                scheduleSettleWindow(for: generation)
            case let .failed(reason):
                settleTask?.cancel()
                settleTask = nil
                scanState = .failed(reason)
                updateScanBanner()
            case .idle:
                if case .scanning = scanState {
                    settleTask?.cancel()
                    settleTask = nil
                    scanState = .complete
                    updateScanBanner()
                }
            }
        }
    }

    private func scheduleSettleWindow(for generation: Int) {
        settleTask?.cancel()
        let duration = settleWindowSeconds
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self, self.scanGeneration == generation else { return }
            self.settleTask = nil
            if case .scanning = self.scanState {
                self.scanState = .complete
                self.updateScanBanner()
            }
            await self.viewModel.stopDiscoveryScan()
        }
    }

    private func cancelScanTasksOnly() {
        settleTask?.cancel()
        settleTask = nil
        eventStreamTask?.cancel()
        eventStreamTask = nil
    }

    private func cancelAllDiscoveryAndProbes() {
        cancelScanTasksOnly()
        refreshMountsTask?.cancel()
        refreshMountsTask = nil
        for task in probeTasksByKey.values {
            task.cancel()
        }
        probeTasksByKey.removeAll()
        activeProbeKeys.removeAll()
        if case .scanning = scanState {
            scanState = .complete
            updateScanBanner()
        }
        if !didTriggerStopOnClose {
            didTriggerStopOnClose = true
            let vm = viewModel
            Task { @MainActor in
                await vm.stopDiscoveryScan()
            }
        }
    }

    private func cancelBatchAndCredentialPrompt() {
        batchAddTask?.cancel()
        batchAddTask = nil
        if let continuation = activeCredentialContinuation {
            activeCredentialContinuation = nil
            continuation.resume(returning: .skipped)
        }
        credentialPromptCard.isHidden = true
        wipeTransientCredentials()
    }

    private func wipeTransientCredentials() {
        hostCredentialsByHostKey.removeAll()
        credentialUsernameField.stringValue = ""
        credentialPasswordField.stringValue = ""
    }

    // MARK: - Model Updates & Merge

    private func handleModelUpdated() {
        guard batchResult == nil else { return }
        let currentRevision = viewModel.volumeRevision
        if currentRevision != lastObservedVolumeRevision {
            lastObservedVolumeRevision = currentRevision
            refreshMountsTask?.cancel()
            refreshMountsTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let mounts = await self.viewModel.discoverActiveMountCandidates()
                guard !Task.isCancelled else { return }
                self.mountedCandidates = mounts
                self.rebuildMergedSnapshot()
                self.rebuildSections()
            }
        } else {
            rebuildMergedSnapshot()
            rebuildSections()
        }
    }

    private func rebuildMergedSnapshot() {
        let liveWithExtraHints = liveServersByKey.values.map { server in
            let extra = extraHintPathsByKey[server.discoveryKey] ?? []
            return DiscoveredServer(
                protocolType: server.protocolType,
                host: server.host,
                port: server.effectivePort,
                instanceName: server.instanceName,
                candidatePaths: server.candidatePaths + extra
            )
        }
        let cacheWithExtraHints = cachedEntries.map { entry in
            let extra = extraHintPathsByKey[entry.discoveryKey] ?? []
            return DiscoveryCacheEntry(
                protocolType: entry.protocolType,
                host: entry.host,
                port: entry.effectivePort,
                instanceName: entry.instanceName,
                candidatePaths: entry.candidatePaths + extra,
                lastSeen: entry.lastSeen
            )
        }

        mergedSnapshot = DiscoveryMerge.merge(
            mountedCandidates: mountedCandidates,
            liveServers: liveWithExtraHints,
            cachedEntries: cacheWithExtraHints,
            existingShares: viewModel.shares
        )

        // Drop selections whose targets disappeared or became already configured.
        let validMountedIDs = Set(
            mergedSnapshot.mountedCandidates
                .filter(\.isAdoptable)
                .map(\.id)
        )
        let validServerKeys = Set(
            (mergedSnapshot.liveCandidates + mergedSnapshot.cachedCandidates)
                .filter(\.isSelectable)
                .map(\.discoveryKey)
        )
        selectedTargets = selectedTargets.filter { target in
            switch target {
            case let .mounted(id):
                return validMountedIDs.contains(id)
            case let .server(key):
                return validServerKeys.contains(key)
            }
        }

        let configuredKeys = configuredDestinationKeys()
        for candidate in (mergedSnapshot.liveCandidates + mergedSnapshot.cachedCandidates) where candidate.isSelectable {
            let key = candidate.discoveryKey
            if let existingCustom = customAddedPathsByKey[key] {
                customAddedPathsByKey[key] = existingCustom.filter {
                    !isPathConfigured($0, on: candidate, configuredKeys: configuredKeys)
                }
            }
            if let existingSelected = selectedPathsByKey[key] {
                selectedPathsByKey[key] = existingSelected.filter {
                    !isPathConfigured($0, on: candidate, configuredKeys: configuredKeys)
                }
            }
        }

        updateFooter()
    }

    // MARK: - Path & Selection Helpers

    static func parseSharePathInputList(_ raw: String) -> [String] {
        let fragments = raw
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == "\r" })
            .map(String.init)
        return DiscoveryKey.normalizePathHints(fragments)
    }

    private func candidate(forDiscoveryKey key: String) -> DiscoveredServerCandidate? {
        (mergedSnapshot.liveCandidates + mergedSnapshot.cachedCandidates).first { $0.discoveryKey == key }
    }

    private func configuredDestinationKeys() -> Set<String> {
        Set(viewModel.shares.flatMap(\.destinationKeys))
    }

    private func isPathConfigured(
        _ path: String,
        on candidate: DiscoveredServerCandidate,
        configuredKeys: Set<String>? = nil
    ) -> Bool {
        let keys = configuredKeys ?? configuredDestinationKeys()
        let destKey = DiscoveryMerge.canonicalDestinationKey(
            protocolType: candidate.protocolType,
            host: candidate.host,
            port: candidate.effectivePort,
            sharePath: path
        )
        return keys.contains(destKey)
    }

    private func allKnownAvailablePaths(for candidate: DiscoveredServerCandidate) -> [String] {
        let key = candidate.discoveryKey
        let configuredKeys = configuredDestinationKeys()
        let custom = customAddedPathsByKey[key] ?? []
        let merged = DiscoveryKey.normalizePathHints(candidate.availableCandidatePaths + custom)
        return merged.filter { !isPathConfigured($0, on: candidate, configuredKeys: configuredKeys) }
    }

    private func checkedChecklistPaths(for candidate: DiscoveredServerCandidate) -> [String] {
        let key = candidate.discoveryKey
        let available = allKnownAvailablePaths(for: candidate)
        let configuredKeys = configuredDestinationKeys()

        if customizedPathSelectionKeys.contains(key) {
            let stored = selectedPathsByKey[key] ?? []
            return DiscoveryKey.normalizePathHints(stored).filter {
                !isPathConfigured($0, on: candidate, configuredKeys: configuredKeys)
            }
        }

        if selectedTargets.contains(.server(discoveryKey: key)) {
            return available
        }

        return []
    }

    private func resolvedSharePaths(for candidate: DiscoveredServerCandidate) -> [String] {
        let key = candidate.discoveryKey
        let checked = checkedChecklistPaths(for: candidate)
        let draft = Self.parseSharePathInputList(manualDraftPathByKey[key] ?? "")
        return DiscoveryKey.normalizePathHints(checked + draft)
    }

    private func setServerSelection(_ selected: Bool, for candidate: DiscoveredServerCandidate) {
        let key = candidate.discoveryKey
        let target = SelectionTarget.server(discoveryKey: key)
        if selected {
            selectedTargets.insert(target)
            let available = allKnownAvailablePaths(for: candidate)
            let currentChecked = checkedChecklistPaths(for: candidate)
            let draft = Self.parseSharePathInputList(manualDraftPathByKey[key] ?? "")
            if currentChecked.isEmpty && draft.isEmpty && !available.isEmpty {
                customizedPathSelectionKeys.insert(key)
                selectedPathsByKey[key] = available
            }
        } else {
            selectedTargets.remove(target)
            customizedPathSelectionKeys.insert(key)
            selectedPathsByKey[key] = []
        }
        rebuildSections()
    }

    private func setCandidatePathSelected(
        _ path: String,
        selected: Bool,
        for candidate: DiscoveredServerCandidate
    ) {
        let key = candidate.discoveryKey
        let clean = ShareProtocol.normalizeSharePathInput(path)
        guard !clean.isEmpty else { return }

        var updated = checkedChecklistPaths(for: candidate)
        let targetPathKey = ShareConfig.pathKey(for: clean)

        if selected {
            if !updated.contains(where: { ShareConfig.pathKey(for: $0) == targetPathKey }) {
                updated.append(clean)
            }
            customizedPathSelectionKeys.insert(key)
            selectedPathsByKey[key] = DiscoveryKey.normalizePathHints(updated)
            selectedTargets.insert(.server(discoveryKey: key))
        } else {
            updated.removeAll { ShareConfig.pathKey(for: $0) == targetPathKey }
            customizedPathSelectionKeys.insert(key)
            selectedPathsByKey[key] = updated
            let draft = Self.parseSharePathInputList(manualDraftPathByKey[key] ?? "")
            if updated.isEmpty && draft.isEmpty {
                selectedTargets.remove(.server(discoveryKey: key))
            }
        }
        rebuildSections()
    }

    private func commitManualDraftPaths(for candidate: DiscoveredServerCandidate) {
        let key = candidate.discoveryKey
        let rawDraft = manualDraftPathByKey[key] ?? ""
        let parsed = Self.parseSharePathInputList(rawDraft)
        guard !parsed.isEmpty else { return }

        let configuredKeys = configuredDestinationKeys()
        var addedNew: [String] = []
        var alreadyConfigured: [String] = []
        for path in parsed {
            if isPathConfigured(path, on: candidate, configuredKeys: configuredKeys) {
                alreadyConfigured.append(path)
            } else {
                addedNew.append(path)
            }
        }

        manualDraftPathByKey[key] = ""

        if !addedNew.isEmpty {
            let existingCustom = customAddedPathsByKey[key] ?? []
            customAddedPathsByKey[key] = DiscoveryKey.normalizePathHints(existingCustom + addedNew)

            let currentSelected = selectedTargets.contains(.server(discoveryKey: key))
                ? checkedChecklistPaths(for: candidate)
                : (selectedPathsByKey[key] ?? [])
            customizedPathSelectionKeys.insert(key)
            selectedPathsByKey[key] = DiscoveryKey.normalizePathHints(currentSelected + addedNew)
            selectedTargets.insert(.server(discoveryKey: key))
        }

        if !alreadyConfigured.isEmpty {
            let duplicateList = alreadyConfigured.joined(separator: ", ")
            probeFeedbackByKey[key] = RowProbeFeedback(
                isSuccess: false,
                message: String(localized: "Already configured in ShareKeeper: \(duplicateList)")
            )
        } else if probeFeedbackByKey[key]?.isSuccess == false {
            probeFeedbackByKey.removeValue(forKey: key)
        }

        rebuildSections()
    }

    // MARK: - Layout & Section Building

    private func configureScanBanner() {
        scanSpinner.style = .spinning
        scanSpinner.controlSize = .small
        scanSpinner.isDisplayedWhenStopped = false
        scanSpinner.translatesAutoresizingMaskIntoConstraints = false

        scanStatusIcon.translatesAutoresizingMaskIntoConstraints = false
        scanStatusIcon.setContentHuggingPriority(.required, for: .horizontal)
        scanStatusIcon.setAccessibilityHidden(true)

        rescanButton.controlSize = .small
        rescanButton.bezelStyle = .rounded
        rescanButton.target = self
        rescanButton.action = #selector(rescanClicked)
        rescanButton.setContentHuggingPriority(.required, for: .horizontal)
        rescanButton.translatesAutoresizingMaskIntoConstraints = false

        scanBannerCard.addSubview(scanSpinner)
        scanBannerCard.addSubview(scanStatusIcon)
        scanBannerCard.addSubview(scanStatusLabel)
        scanBannerCard.addSubview(rescanButton)

        NSLayoutConstraint.activate([
            scanSpinner.leadingAnchor.constraint(equalTo: scanBannerCard.leadingAnchor, constant: Design.Spacing.gutter),
            scanSpinner.centerYAnchor.constraint(equalTo: scanBannerCard.centerYAnchor),
            scanSpinner.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            scanSpinner.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            scanStatusIcon.centerXAnchor.constraint(equalTo: scanSpinner.centerXAnchor),
            scanStatusIcon.centerYAnchor.constraint(equalTo: scanSpinner.centerYAnchor),
            scanStatusIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            scanStatusIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            scanStatusLabel.leadingAnchor.constraint(equalTo: scanSpinner.trailingAnchor, constant: Design.Spacing.standard),
            scanStatusLabel.topAnchor.constraint(equalTo: scanBannerCard.topAnchor, constant: Design.Spacing.row),
            scanStatusLabel.bottomAnchor.constraint(equalTo: scanBannerCard.bottomAnchor, constant: -Design.Spacing.row),
            scanStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: rescanButton.leadingAnchor, constant: -Design.Spacing.wide),

            rescanButton.trailingAnchor.constraint(equalTo: scanBannerCard.trailingAnchor, constant: -Design.Spacing.gutter),
            rescanButton.centerYAnchor.constraint(equalTo: scanBannerCard.centerYAnchor)
        ])
    }

    private func configureCredentialPromptCard() {
        credentialPromptCard.isHidden = true

        credentialIcon.image = AppKitUI.makeSymbolImage(named: "key.fill", pointSize: Design.Icon.row)
        credentialIcon.contentTintColor = .controlAccentColor
        credentialIcon.translatesAutoresizingMaskIntoConstraints = false
        credentialIcon.setContentHuggingPriority(.required, for: .horizontal)
        credentialIcon.setAccessibilityHidden(true)

        credentialTitleLabel.setAccessibilityRole(.staticText)
        credentialSubtitleLabel.setAccessibilityRole(.staticText)

        credentialGuestCheckbox.controlSize = .small
        credentialGuestCheckbox.target = self
        credentialGuestCheckbox.action = #selector(credentialGuestToggled)
        credentialGuestCheckbox.translatesAutoresizingMaskIntoConstraints = false

        credentialUsernameField.controlSize = .small
        credentialUsernameField.placeholderString = String(localized: "Username")
        credentialUsernameField.setAccessibilityLabel(String(localized: "Username"))
        credentialUsernameField.translatesAutoresizingMaskIntoConstraints = false

        credentialPasswordField.controlSize = .small
        credentialPasswordField.placeholderString = String(localized: "Password")
        credentialPasswordField.setAccessibilityLabel(String(localized: "Password"))
        credentialPasswordField.translatesAutoresizingMaskIntoConstraints = false

        credentialSkipButton.controlSize = .small
        credentialSkipButton.bezelStyle = .rounded
        credentialSkipButton.target = self
        credentialSkipButton.action = #selector(skipCredentialsClicked)
        credentialSkipButton.translatesAutoresizingMaskIntoConstraints = false

        credentialContinueButton.controlSize = .small
        credentialContinueButton.bezelStyle = .rounded
        credentialContinueButton.target = self
        credentialContinueButton.action = #selector(submitCredentialsClicked)
        credentialContinueButton.translatesAutoresizingMaskIntoConstraints = false

        let fieldsRow = NSStackView(views: [credentialUsernameField, credentialPasswordField, credentialGuestCheckbox])
        fieldsRow.orientation = .horizontal
        fieldsRow.alignment = .centerY
        fieldsRow.spacing = Design.Spacing.standard
        fieldsRow.translatesAutoresizingMaskIntoConstraints = false

        let buttonsRow = NSStackView(views: [credentialSkipButton, credentialContinueButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.alignment = .centerY
        buttonsRow.spacing = Design.Spacing.standard
        buttonsRow.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(credentialIcon)
        headerRow.addSubview(credentialTitleLabel)
        headerRow.addSubview(credentialSubtitleLabel)

        NSLayoutConstraint.activate([
            credentialIcon.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            credentialIcon.topAnchor.constraint(equalTo: headerRow.topAnchor, constant: 2),
            credentialIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            credentialIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            credentialTitleLabel.leadingAnchor.constraint(equalTo: credentialIcon.trailingAnchor, constant: Design.Spacing.standard),
            credentialTitleLabel.topAnchor.constraint(equalTo: headerRow.topAnchor),
            credentialTitleLabel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),

            credentialSubtitleLabel.leadingAnchor.constraint(equalTo: credentialTitleLabel.leadingAnchor),
            credentialSubtitleLabel.topAnchor.constraint(equalTo: credentialTitleLabel.bottomAnchor, constant: Design.Spacing.tight),
            credentialSubtitleLabel.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            credentialSubtitleLabel.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),

            credentialUsernameField.widthAnchor.constraint(equalToConstant: 180),
            credentialPasswordField.widthAnchor.constraint(equalToConstant: 180)
        ])

        credentialPromptCard.addSubview(headerRow)
        credentialPromptCard.addSubview(fieldsRow)
        credentialPromptCard.addSubview(buttonsRow)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: credentialPromptCard.topAnchor, constant: Design.Spacing.row),
            headerRow.leadingAnchor.constraint(equalTo: credentialPromptCard.leadingAnchor, constant: Design.Spacing.gutter),
            headerRow.trailingAnchor.constraint(equalTo: credentialPromptCard.trailingAnchor, constant: -Design.Spacing.gutter),

            fieldsRow.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: Design.Spacing.standard),
            fieldsRow.leadingAnchor.constraint(equalTo: credentialTitleLabel.leadingAnchor),
            fieldsRow.trailingAnchor.constraint(lessThanOrEqualTo: credentialPromptCard.trailingAnchor, constant: -Design.Spacing.gutter),

            buttonsRow.topAnchor.constraint(equalTo: fieldsRow.bottomAnchor, constant: Design.Spacing.standard),
            buttonsRow.trailingAnchor.constraint(equalTo: credentialPromptCard.trailingAnchor, constant: -Design.Spacing.gutter),
            buttonsRow.bottomAnchor.constraint(equalTo: credentialPromptCard.bottomAnchor, constant: -Design.Spacing.row)
        ])
    }

    private func configureSummaryBannerCard() {
        summaryBannerCard.isHidden = true

        summaryBannerIcon.translatesAutoresizingMaskIntoConstraints = false
        summaryBannerIcon.setContentHuggingPriority(.required, for: .horizontal)
        summaryBannerIcon.setAccessibilityHidden(true)

        summaryTitleLabel.setAccessibilityRole(.staticText)
        summarySubtitleLabel.setAccessibilityRole(.staticText)

        summaryBannerCard.addSubview(summaryBannerIcon)
        summaryBannerCard.addSubview(summaryTitleLabel)
        summaryBannerCard.addSubview(summarySubtitleLabel)

        NSLayoutConstraint.activate([
            summaryBannerIcon.leadingAnchor.constraint(equalTo: summaryBannerCard.leadingAnchor, constant: Design.Spacing.gutter),
            summaryBannerIcon.topAnchor.constraint(equalTo: summaryBannerCard.topAnchor, constant: Design.Spacing.row + 1),
            summaryBannerIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            summaryBannerIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            summaryTitleLabel.leadingAnchor.constraint(equalTo: summaryBannerIcon.trailingAnchor, constant: Design.Spacing.standard),
            summaryTitleLabel.topAnchor.constraint(equalTo: summaryBannerCard.topAnchor, constant: Design.Spacing.row),
            summaryTitleLabel.trailingAnchor.constraint(equalTo: summaryBannerCard.trailingAnchor, constant: -Design.Spacing.gutter),

            summarySubtitleLabel.leadingAnchor.constraint(equalTo: summaryTitleLabel.leadingAnchor),
            summarySubtitleLabel.topAnchor.constraint(equalTo: summaryTitleLabel.bottomAnchor, constant: Design.Spacing.tight),
            summarySubtitleLabel.trailingAnchor.constraint(equalTo: summaryBannerCard.trailingAnchor, constant: -Design.Spacing.gutter),
            summarySubtitleLabel.bottomAnchor.constraint(equalTo: summaryBannerCard.bottomAnchor, constant: -Design.Spacing.row)
        ])
    }

    private func configureScrollView() {
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = Design.Spacing.card
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.addSubview(contentStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: Design.Spacing.inset),
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: Design.Spacing.tight),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -Design.Spacing.tight),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -Design.Spacing.snug)
        ])
    }

    private func makeFooter() -> NSView {
        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        footerSpinner.style = .spinning
        footerSpinner.controlSize = .small
        footerSpinner.isDisplayedWhenStopped = false
        footerSpinner.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        addSelectedButton.bezelStyle = .rounded
        addSelectedButton.keyEquivalent = "\r"
        addSelectedButton.target = self
        addSelectedButton.action = #selector(addSelectedClicked)
        addSelectedButton.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(footerSpinner)
        footer.addSubview(footerStatusLabel)
        footer.addSubview(cancelButton)
        footer.addSubview(addSelectedButton)

        NSLayoutConstraint.activate([
            footerSpinner.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerSpinner.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerSpinner.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            footerSpinner.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            footerStatusLabel.leadingAnchor.constraint(equalTo: footerSpinner.trailingAnchor, constant: Design.Spacing.snug),
            footerStatusLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -Design.Spacing.wide),

            cancelButton.trailingAnchor.constraint(equalTo: addSelectedButton.leadingAnchor, constant: -Design.Spacing.standard),
            cancelButton.topAnchor.constraint(equalTo: footer.topAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor),

            addSelectedButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            addSelectedButton.topAnchor.constraint(equalTo: footer.topAnchor),
            addSelectedButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor)
        ])

        return footer
    }

    private func updateBannerAndCardVisibility() {
        let showingSummary = batchResult != nil
        scanBannerCard.isHidden = showingSummary
        summaryBannerCard.isHidden = !showingSummary
        rescanButton.isEnabled = !isAddingBatch && activeCredentialContinuation == nil
    }

    private func updateScanBanner() {
        updateBannerAndCardVisibility()
        switch scanState {
        case .idle:
            scanSpinner.stopAnimation(nil)
            scanStatusIcon.isHidden = false
            scanStatusIcon.image = AppKitUI.makeSymbolImage(named: "bonjour", pointSize: Design.Icon.row)
            scanStatusIcon.contentTintColor = .secondaryLabelColor
            scanStatusLabel.textColor = .secondaryLabelColor
            scanStatusLabel.stringValue = String(localized: "Ready to scan your local network.")
            rescanButton.title = String(localized: "Scan")

        case .scanning:
            scanStatusIcon.isHidden = true
            scanSpinner.startAnimation(nil)
            scanStatusLabel.textColor = .labelColor
            let liveCount = mergedSnapshot.liveCandidates.count
            if liveCount == 0 {
                scanStatusLabel.stringValue = String(localized: "Scanning local network for SMB and WebDAV servers…")
            } else {
                scanStatusLabel.stringValue = String(localized: "Scanning local network… \(liveCount) servers found.")
            }
            rescanButton.title = String(localized: "Rescan")

        case .complete:
            scanSpinner.stopAnimation(nil)
            scanStatusIcon.isHidden = false
            scanStatusIcon.image = AppKitUI.makeSymbolImage(named: "checkmark.circle.fill", pointSize: Design.Icon.row)
            scanStatusIcon.contentTintColor = .statusSuccess
            scanStatusLabel.textColor = .secondaryLabelColor
            let liveCount = mergedSnapshot.liveCandidates.count
            if liveCount == 0 {
                scanStatusLabel.stringValue = String(localized: "Scan complete — no live Bonjour servers found.")
            } else {
                scanStatusLabel.stringValue = String(localized: "Scan complete — \(liveCount) live servers discovered.")
            }
            rescanButton.title = String(localized: "Rescan")

        case let .failed(message):
            scanSpinner.stopAnimation(nil)
            scanStatusIcon.isHidden = false
            scanStatusIcon.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: Design.Icon.row)
            scanStatusIcon.contentTintColor = .statusWarning
            scanStatusLabel.textColor = .statusWarning
            scanStatusLabel.stringValue = message
            rescanButton.title = String(localized: "Rescan")
        }
    }

    private func updateSummaryBanner(for result: AssistantBatchAddResult) {
        let hasWarnings = result.pausedCount > 0 || result.outcomes.contains(where: {
            if case .failed = $0.disposition { return true }
            return false
        })
        let symbolName = hasWarnings ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        let tintColor: NSColor = hasWarnings ? .statusWarning : .statusSuccess
        summaryBannerIcon.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: Design.Icon.row)
        summaryBannerIcon.contentTintColor = tintColor
        summaryTitleLabel.textColor = .labelColor
        summaryTitleLabel.stringValue = result.summaryHeadline

        if result.pausedCount > 0 {
            summarySubtitleLabel.stringValue = String(
                localized: "Shares whose connection test failed were added paused so they can be inspected or resumed safely."
            )
        } else {
            summarySubtitleLabel.stringValue = String(
                localized: "Verified shares are active and managed in your Shares list."
            )
        }
        summaryBannerCard.setAccessibilityLabel("\(summaryTitleLabel.stringValue). \(summarySubtitleLabel.stringValue)")
    }

    private func rebuildSections() {
        for subview in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        serverRowControlsByKey.removeAll()
        pathCheckboxTargetsByControlID.removeAll()

        if let batchResult {
            updateSummaryBanner(for: batchResult)
            let summarySection = makeSummarySection(for: batchResult)
            contentStack.addArrangedSubview(summarySection)
            summarySection.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            updateScanBanner()
            updateFooter()
            return
        }

        let mounted = makeMountedSection()
        let live = makeDiscoveredSection(
            title: String(localized: "Discovered now"),
            candidates: mergedSnapshot.liveCandidates,
            emptyMessage: isScanningForTesting
                ? String(localized: "Listening for SMB, WebDAVS, and WebDAV servers…")
                : String(localized: "No live servers discovered on the local network."),
            isStaleSection: false
        )
        let cached = makeDiscoveredSection(
            title: String(localized: "Cached"),
            candidates: mergedSnapshot.cachedCandidates,
            emptyMessage: String(localized: "No offline cached servers from previous scans."),
            isStaleSection: true
        )

        for section in [mounted, live, cached] {
            contentStack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        updateScanBanner()
        updateFooter()
    }

    private func makeSummarySection(for result: AssistantBatchAddResult) -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Summary"))
        if result.outcomes.isEmpty {
            section.addRow(
                AppKitUI.makeLabel(
                    String(localized: "No shares were processed."),
                    font: Design.Typography.secondary,
                    color: .secondaryLabelColor
                )
            )
            return section
        }

        for outcome in result.outcomes {
            section.addRow(
                makeSummaryRow(outcome),
                insets: NSEdgeInsets(
                    top: Design.Spacing.row,
                    left: Design.Spacing.gutter,
                    bottom: Design.Spacing.row,
                    right: Design.Spacing.gutter
                )
            )
        }
        return section
    }

    private func makeSummaryRow(_ outcome: AssistantBatchItemOutcome) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let symbolName: String
        let iconTint: NSColor
        let badgeText: String
        let badgeColor: NSColor
        let detailText: String

        switch outcome.disposition {
        case .addedActive:
            symbolName = "checkmark.circle.fill"
            iconTint = .statusSuccess
            badgeText = String(localized: "Active")
            badgeColor = .statusSuccess
            detailText = outcome.share.destinationSummary

        case let .addedPaused(stage, reason):
            symbolName = stage.symbolName
            iconTint = .statusWarning
            badgeText = String(localized: "Paused")
            badgeColor = .statusWarning
            detailText = String(localized: "\(stage.title) — \(reason)")

        case let .skippedDuplicate(existingDisplayName):
            symbolName = "arrow.triangle.2.circlepath"
            iconTint = .secondaryLabelColor
            badgeText = String(localized: "Already Added")
            badgeColor = .secondaryLabelColor
            detailText = String(localized: "Already configured as “\(existingDisplayName)”.")

        case let .failed(message):
            symbolName = "exclamationmark.triangle.fill"
            iconTint = .statusError
            badgeText = String(localized: "Failed")
            badgeColor = .statusError
            detailText = message
        }

        let iconView = NSImageView()
        iconView.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: Design.Icon.row)
        iconView.contentTintColor = iconTint
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setAccessibilityElement(false)

        let nameLabel = AppKitUI.makeLabel(
            outcome.share.effectiveDisplayName,
            font: Design.Typography.sectionHeader,
            singleLine: true
        )
        nameLabel.setAccessibilityElement(false)

        let protocolBadge = ProtocolBadgeView(protocolType: outcome.share.protocolType)
        protocolBadge.setAccessibilityElement(false)

        let statusBadge = makeBadgePill(
            text: badgeText,
            textColor: badgeColor,
            backgroundColor: .badgeBackground,
            borderColor: .badgeBorder
        )
        statusBadge.setAccessibilityElement(false)

        let detailLabel = AppKitUI.makeLabel(
            detailText,
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        detailLabel.setAccessibilityElement(false)

        row.addSubview(iconView)
        row.addSubview(nameLabel)
        row.addSubview(protocolBadge)
        row.addSubview(statusBadge)
        row.addSubview(detailLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            iconView.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Design.Spacing.standard),
            nameLabel.topAnchor.constraint(equalTo: row.topAnchor),

            protocolBadge.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: Design.Spacing.standard),
            protocolBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            protocolBadge.trailingAnchor.constraint(lessThanOrEqualTo: statusBadge.leadingAnchor, constant: -Design.Spacing.standard),

            statusBadge.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            statusBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: Design.Spacing.tight),
            detailLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            detailLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])

        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel(
            "\(outcome.share.effectiveDisplayName), \(outcome.share.protocolType.displayName), \(badgeText), \(detailText)"
        )
        return row
    }

    private func makeMountedSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Currently mounted"))
        if mergedSnapshot.mountedCandidates.isEmpty {
            section.addRow(
                AppKitUI.makeLabel(
                    String(localized: "No mounted network volumes are currently detected."),
                    font: Design.Typography.secondary,
                    color: .secondaryLabelColor
                )
            )
            return section
        }

        for candidate in mergedSnapshot.mountedCandidates {
            section.addRow(
                makeMountedRow(candidate),
                insets: NSEdgeInsets(
                    top: Design.Spacing.row,
                    left: Design.Spacing.gutter,
                    bottom: Design.Spacing.row,
                    right: Design.Spacing.gutter
                )
            )
        }
        return section
    }

    private func makeMountedRow(_ candidate: ActiveMountCandidate) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let target = SelectionTarget.mounted(id: candidate.id)
        let badgeText = candidate.isAdoptable
            ? String(localized: "Adopt")
            : (candidate.ineligibilityReason?.shortBadge ?? String(localized: "Incomplete"))
        let subtitleText = candidate.isAdoptable
            ? candidate.destinationSummary
            : (candidate.ineligibilityReason?.message ?? candidate.mountPoint.path)

        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(mountedSelectionToggled(_:)))
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.isEnabled = candidate.isAdoptable
        checkbox.state = (candidate.isAdoptable && selectedTargets.contains(target)) ? .on : .off
        checkbox.identifier = NSUserInterfaceItemIdentifier(candidate.id)
        checkbox.setContentHuggingPriority(.required, for: .horizontal)
        checkbox.setAccessibilityLabel("\(candidate.displayName), \(candidate.detectedProtocol.displayName), \(subtitleText), \(badgeText)")

        let nameLabel = AppKitUI.makeLabel(
            candidate.displayName,
            font: Design.Typography.sectionHeader,
            color: candidate.isAdoptable ? .labelColor : .secondaryLabelColor,
            singleLine: true
        )
        nameLabel.setAccessibilityElement(false)

        let protocolBadge = ProtocolBadgeView(protocolType: candidate.detectedProtocol)
        protocolBadge.setAccessibilityElement(false)

        let statusBadge = makeBadgePill(
            text: badgeText,
            textColor: candidate.isAdoptable ? .statusSuccess : .statusWarning,
            backgroundColor: .badgeBackground,
            borderColor: .badgeBorder
        )
        statusBadge.setAccessibilityElement(false)

        let subtitleLabel = AppKitUI.makeLabel(
            subtitleText,
            font: Design.Typography.secondary,
            color: candidate.isAdoptable ? .secondaryLabelColor : .statusWarning
        )
        subtitleLabel.setAccessibilityElement(false)

        row.addSubview(checkbox)
        row.addSubview(nameLabel)
        row.addSubview(protocolBadge)
        row.addSubview(statusBadge)
        row.addSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            checkbox.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: Design.Spacing.snug),
            nameLabel.topAnchor.constraint(equalTo: row.topAnchor),

            protocolBadge.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: Design.Spacing.standard),
            protocolBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            protocolBadge.trailingAnchor.constraint(lessThanOrEqualTo: statusBadge.leadingAnchor, constant: -Design.Spacing.standard),

            statusBadge.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            statusBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

            subtitleLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: Design.Spacing.snug),
            subtitleLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: Design.Spacing.tight),
            subtitleLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])

        return row
    }

    private func makeDiscoveredSection(
        title: String,
        candidates: [DiscoveredServerCandidate],
        emptyMessage: String,
        isStaleSection: Bool
    ) -> SettingsSectionView {
        let section = SettingsSectionView(title: title)
        if candidates.isEmpty {
            section.addRow(
                AppKitUI.makeLabel(
                    emptyMessage,
                    font: Design.Typography.secondary,
                    color: .secondaryLabelColor
                )
            )
            return section
        }

        for candidate in candidates {
            section.addRow(
                makeServerRow(candidate, isStaleSection: isStaleSection),
                insets: NSEdgeInsets(
                    top: Design.Spacing.row,
                    left: Design.Spacing.gutter,
                    bottom: Design.Spacing.row,
                    right: Design.Spacing.gutter
                )
            )
        }
        return section
    }

    private func makeServerRow(
        _ candidate: DiscoveredServerCandidate,
        isStaleSection: Bool
    ) -> NSView {
        let key = candidate.discoveryKey
        let target = SelectionTarget.server(discoveryKey: key)

        let rowStack = NSStackView()
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = Design.Spacing.snug

        let topLine = NSView()
        topLine.translatesAutoresizingMaskIntoConstraints = false

        let badgeText = candidate.isAlreadyConfigured
            ? String(localized: "Already Added")
            : (isStaleSection ? candidate.lastSeenBadgeText(formattedWith: Self.lastSeenFormatter) : nil)

        let currentSelectedPaths = resolvedSharePaths(for: candidate)
        var accessibilityParts: [String] = [
            candidate.displayTitle,
            candidate.protocolType.displayName,
            candidate.destinationSummary(sharePaths: currentSelectedPaths)
        ]
        if let badgeText {
            accessibilityParts.append(badgeText)
        } else if case let .partial(existingNames) = candidate.configurationMatch {
            accessibilityParts.append(
                String(localized: "Already configured: \(existingNames.joined(separator: ", "))")
            )
        }

        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(serverSelectionToggled(_:)))
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.isEnabled = candidate.isSelectable
        checkbox.state = (candidate.isSelectable && selectedTargets.contains(target)) ? .on : .off
        checkbox.identifier = NSUserInterfaceItemIdentifier(key)
        checkbox.setContentHuggingPriority(.required, for: .horizontal)
        checkbox.setAccessibilityLabel(accessibilityParts.joined(separator: ", "))

        let titleColor: NSColor = candidate.isSelectable
            ? (isStaleSection ? .secondaryLabelColor : .labelColor)
            : .secondaryLabelColor
        let nameLabel = AppKitUI.makeLabel(
            candidate.displayTitle,
            font: Design.Typography.sectionHeader,
            color: titleColor,
            singleLine: true
        )
        nameLabel.setAccessibilityElement(false)

        let protocolBadge = ProtocolBadgeView(protocolType: candidate.protocolType)
        protocolBadge.setAccessibilityElement(false)

        topLine.addSubview(checkbox)
        topLine.addSubview(nameLabel)
        topLine.addSubview(protocolBadge)

        var badgeView: NSView?
        if let badgeText {
            let pill = makeBadgePill(
                text: badgeText,
                textColor: candidate.isAlreadyConfigured ? .secondaryLabelColor : .statusWarning,
                backgroundColor: .badgeBackground,
                borderColor: .badgeBorder
            )
            pill.setAccessibilityElement(false)
            topLine.addSubview(pill)
            badgeView = pill
        }

        var subtitleParts: [String] = [candidate.portOverride.map { "\(candidate.host):\($0)" } ?? candidate.host]
        if isStaleSection {
            subtitleParts.append(String(localized: "Cached from previous scan"))
        }
        if case let .partial(existingNames) = candidate.configurationMatch {
            subtitleParts.append(String(localized: "Configured: \(existingNames.joined(separator: ", "))"))
        }

        let subtitleLabel = AppKitUI.makeLabel(
            subtitleParts.joined(separator: " • "),
            font: Design.Typography.secondary,
            color: isStaleSection ? .tertiaryLabelColor : .secondaryLabelColor,
            singleLine: true
        )
        subtitleLabel.setAccessibilityElement(false)
        topLine.addSubview(subtitleLabel)

        var topConstraints: [NSLayoutConstraint] = [
            checkbox.leadingAnchor.constraint(equalTo: topLine.leadingAnchor),
            checkbox.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

            nameLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: Design.Spacing.snug),
            nameLabel.topAnchor.constraint(equalTo: topLine.topAnchor),

            protocolBadge.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: Design.Spacing.standard),
            protocolBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),

            subtitleLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: Design.Spacing.snug),
            subtitleLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: Design.Spacing.tight),
            subtitleLabel.bottomAnchor.constraint(equalTo: topLine.bottomAnchor)
        ]

        if let badgeView {
            topConstraints.append(contentsOf: [
                badgeView.trailingAnchor.constraint(equalTo: topLine.trailingAnchor),
                badgeView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
                protocolBadge.trailingAnchor.constraint(lessThanOrEqualTo: badgeView.leadingAnchor, constant: -Design.Spacing.standard),
                subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeView.leadingAnchor, constant: -Design.Spacing.standard)
            ])
        } else {
            topConstraints.append(contentsOf: [
                protocolBadge.trailingAnchor.constraint(lessThanOrEqualTo: topLine.trailingAnchor),
                subtitleLabel.trailingAnchor.constraint(equalTo: topLine.trailingAnchor)
            ])
        }
        NSLayoutConstraint.activate(topConstraints)
        rowStack.addArrangedSubview(topLine)
        topLine.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        if candidate.isSelectable {
            let availablePaths = allKnownAvailablePaths(for: candidate)
            let checkedKeys = Set(checkedChecklistPaths(for: candidate).map(ShareConfig.pathKey(for:)))

            if !availablePaths.isEmpty {
                let checklistSection = makePathChecklistView(
                    for: candidate,
                    availablePaths: availablePaths,
                    checkedPathKeys: checkedKeys
                )
                rowStack.addArrangedSubview(checklistSection)
                checklistSection.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
            }

            let controlsContainer = NSView()
            controlsContainer.translatesAutoresizingMaskIntoConstraints = false

            let pathTitleText = availablePaths.isEmpty
                ? candidate.protocolType.sharePathLabel
                : String(localized: "Add Path")
            let pathTitle = AppKitUI.makeLabel(
                pathTitleText,
                font: Design.Typography.secondary,
                color: .secondaryLabelColor,
                singleLine: true
            )
            pathTitle.setAccessibilityElement(false)
            pathTitle.setContentHuggingPriority(.required, for: .horizontal)

            let draftText = manualDraftPathByKey[key] ?? ""
            let pathField = NSTextField()
            pathField.controlSize = .small
            pathField.font = Design.Typography.secondary
            pathField.placeholderString = availablePaths.isEmpty
                ? String(localized: "\(candidate.protocolType.sharePathPlaceholder) (comma-separated for multiple)")
                : String(localized: "Add another path (comma-separated supported)")
            pathField.stringValue = draftText
            pathField.delegate = self
            pathField.identifier = NSUserInterfaceItemIdentifier(key)
            pathField.setAccessibilityTitle("\(candidate.displayTitle) \(pathTitleText)")
            pathField.translatesAutoresizingMaskIntoConstraints = false

            let addPathButton = NSButton(
                title: String(localized: "Add"),
                target: self,
                action: #selector(addManualPathClicked(_:))
            )
            addPathButton.controlSize = .small
            addPathButton.bezelStyle = .rounded
            addPathButton.identifier = NSUserInterfaceItemIdentifier(key)
            addPathButton.isEnabled = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            addPathButton.setAccessibilityLabel(String(localized: "Add path to \(candidate.displayTitle)"))
            addPathButton.setContentHuggingPriority(.required, for: .horizontal)
            addPathButton.translatesAutoresizingMaskIntoConstraints = false

            let probeTitle = candidate.protocolType == .smb
                ? String(localized: "List Shares…")
                : String(localized: "Probe Path")
            let probeButton = NSButton(title: probeTitle, target: self, action: #selector(probeServerClicked(_:)))
            probeButton.controlSize = .small
            probeButton.bezelStyle = .rounded
            probeButton.identifier = NSUserInterfaceItemIdentifier(key)
            probeButton.isEnabled = !activeProbeKeys.contains(key)
            probeButton.setAccessibilityLabel("\(probeTitle) for \(candidate.displayTitle)")
            probeButton.setContentHuggingPriority(.required, for: .horizontal)
            probeButton.translatesAutoresizingMaskIntoConstraints = false

            let probeSpinner = NSProgressIndicator()
            probeSpinner.style = .spinning
            probeSpinner.controlSize = .small
            probeSpinner.isDisplayedWhenStopped = false
            probeSpinner.translatesAutoresizingMaskIntoConstraints = false
            if activeProbeKeys.contains(key) {
                probeSpinner.startAnimation(nil)
            }

            controlsContainer.addSubview(pathTitle)
            controlsContainer.addSubview(pathField)
            controlsContainer.addSubview(addPathButton)
            controlsContainer.addSubview(probeButton)
            controlsContainer.addSubview(probeSpinner)

            NSLayoutConstraint.activate([
                pathTitle.leadingAnchor.constraint(equalTo: controlsContainer.leadingAnchor, constant: 22),
                pathTitle.centerYAnchor.constraint(equalTo: pathField.centerYAnchor),

                pathField.leadingAnchor.constraint(equalTo: pathTitle.trailingAnchor, constant: Design.Spacing.standard),
                pathField.topAnchor.constraint(equalTo: controlsContainer.topAnchor),
                pathField.bottomAnchor.constraint(equalTo: controlsContainer.bottomAnchor),
                pathField.widthAnchor.constraint(greaterThanOrEqualToConstant: Design.FieldWidth.minimumText),
                pathField.trailingAnchor.constraint(lessThanOrEqualTo: addPathButton.leadingAnchor, constant: -Design.Spacing.snug),

                addPathButton.trailingAnchor.constraint(equalTo: probeSpinner.leadingAnchor, constant: -Design.Spacing.snug),
                addPathButton.centerYAnchor.constraint(equalTo: pathField.centerYAnchor),

                probeSpinner.trailingAnchor.constraint(equalTo: probeButton.leadingAnchor, constant: -Design.Spacing.snug),
                probeSpinner.centerYAnchor.constraint(equalTo: pathField.centerYAnchor),
                probeSpinner.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
                probeSpinner.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

                probeButton.trailingAnchor.constraint(equalTo: controlsContainer.trailingAnchor),
                probeButton.centerYAnchor.constraint(equalTo: pathField.centerYAnchor)
            ])

            rowStack.addArrangedSubview(controlsContainer)
            controlsContainer.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

            let feedback = probeFeedbackByKey[key]
            let feedbackLabel = AppKitUI.makeLabel(
                feedback?.message ?? "",
                font: Design.Typography.secondary,
                color: (feedback?.isSuccess ?? false) ? .statusSuccess : .statusWarning
            )
            feedbackLabel.isHidden = feedback == nil
            rowStack.addArrangedSubview(feedbackLabel)
            if feedback != nil {
                feedbackLabel.leadingAnchor.constraint(equalTo: rowStack.leadingAnchor, constant: 22).isActive = true
                feedbackLabel.trailingAnchor.constraint(lessThanOrEqualTo: rowStack.trailingAnchor).isActive = true
            }

            serverRowControlsByKey[key] = ServerRowControls(
                discoveryKey: key,
                pathField: pathField,
                addPathButton: addPathButton,
                probeButton: probeButton,
                probeSpinner: probeSpinner,
                feedbackLabel: feedbackLabel
            )
        }

        return rowStack
    }

    private func makePathChecklistView(
        for candidate: DiscoveredServerCandidate,
        availablePaths: [String],
        checkedPathKeys: Set<String>
    ) -> NSView {
        let key = candidate.discoveryKey
        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = Design.Spacing.tight
        wrapper.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let selectedInListCount = availablePaths.filter {
            checkedPathKeys.contains(ShareConfig.pathKey(for: $0))
        }.count
        let headerText: String
        if availablePaths.count > 1 {
            headerText = String(localized: "\(candidate.protocolType.sharePathLabel) (\(selectedInListCount) of \(availablePaths.count) selected)")
        } else {
            headerText = candidate.protocolType.sharePathLabel
        }
        let headerLabel = AppKitUI.makeLabel(
            headerText,
            font: Design.Typography.caption,
            color: .secondaryLabelColor,
            singleLine: true
        )
        headerLabel.setAccessibilityElement(false)
        headerRow.addSubview(headerLabel)

        var headerConstraints: [NSLayoutConstraint] = [
            headerLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor, constant: 22),
            headerLabel.topAnchor.constraint(equalTo: headerRow.topAnchor),
            headerLabel.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor)
        ]

        if availablePaths.count > 1 {
            let selectAllButton = NSButton(
                title: String(localized: "Select All"),
                target: self,
                action: #selector(selectAllPathsClicked(_:))
            )
            selectAllButton.controlSize = .mini
            selectAllButton.bezelStyle = .rounded
            selectAllButton.identifier = NSUserInterfaceItemIdentifier(key)
            selectAllButton.isEnabled = selectedInListCount < availablePaths.count
            selectAllButton.setAccessibilityLabel(String(localized: "Select all paths for \(candidate.displayTitle)"))
            selectAllButton.translatesAutoresizingMaskIntoConstraints = false

            let clearAllButton = NSButton(
                title: String(localized: "Clear"),
                target: self,
                action: #selector(clearAllPathsClicked(_:))
            )
            clearAllButton.controlSize = .mini
            clearAllButton.bezelStyle = .rounded
            clearAllButton.identifier = NSUserInterfaceItemIdentifier(key)
            clearAllButton.isEnabled = selectedInListCount > 0
            clearAllButton.setAccessibilityLabel(String(localized: "Clear selected paths for \(candidate.displayTitle)"))
            clearAllButton.translatesAutoresizingMaskIntoConstraints = false

            headerRow.addSubview(selectAllButton)
            headerRow.addSubview(clearAllButton)

            headerConstraints.append(contentsOf: [
                headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: selectAllButton.leadingAnchor, constant: -Design.Spacing.standard),
                selectAllButton.trailingAnchor.constraint(equalTo: clearAllButton.leadingAnchor, constant: -Design.Spacing.snug),
                selectAllButton.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),
                clearAllButton.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
                clearAllButton.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor)
            ])
        } else {
            headerConstraints.append(
                headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: headerRow.trailingAnchor)
            )
        }

        NSLayoutConstraint.activate(headerConstraints)
        wrapper.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true

        // Arrange checkboxes two-up for compact paths, or single-row for long paths.
        var index = 0
        while index < availablePaths.count {
            let firstPath = availablePaths[index]
            let secondPath: String? = (index + 1 < availablePaths.count
                && firstPath.count <= 24
                && availablePaths[index + 1].count <= 24)
                ? availablePaths[index + 1]
                : nil

            let line = NSStackView()
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = Design.Spacing.card
            line.translatesAutoresizingMaskIntoConstraints = false

            let firstBox = makePathCheckbox(
                path: firstPath,
                discoveryKey: key,
                displayTitle: candidate.displayTitle,
                isChecked: checkedPathKeys.contains(ShareConfig.pathKey(for: firstPath))
            )
            line.addArrangedSubview(firstBox)

            if let secondPath {
                let secondBox = makePathCheckbox(
                    path: secondPath,
                    discoveryKey: key,
                    displayTitle: candidate.displayTitle,
                    isChecked: checkedPathKeys.contains(ShareConfig.pathKey(for: secondPath))
                )
                line.addArrangedSubview(secondBox)
                index += 2
            } else {
                index += 1
            }

            let lineContainer = NSView()
            lineContainer.translatesAutoresizingMaskIntoConstraints = false
            lineContainer.addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: lineContainer.leadingAnchor, constant: 22),
                line.trailingAnchor.constraint(lessThanOrEqualTo: lineContainer.trailingAnchor),
                line.topAnchor.constraint(equalTo: lineContainer.topAnchor),
                line.bottomAnchor.constraint(equalTo: lineContainer.bottomAnchor)
            ])
            wrapper.addArrangedSubview(lineContainer)
            lineContainer.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true
        }

        return wrapper
    }

    private func makePathCheckbox(
        path: String,
        discoveryKey: String,
        displayTitle: String,
        isChecked: Bool
    ) -> NSButton {
        let checkbox = NSButton(
            checkboxWithTitle: path,
            target: self,
            action: #selector(candidatePathCheckboxToggled(_:))
        )
        checkbox.controlSize = .small
        checkbox.font = Design.Typography.secondary
        checkbox.lineBreakMode = .byTruncatingMiddle
        checkbox.state = isChecked ? .on : .off
        checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkbox.setAccessibilityLabel("\(displayTitle) \(path)")
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        pathCheckboxTargetsByControlID[ObjectIdentifier(checkbox)] = (discoveryKey: discoveryKey, path: path)
        return checkbox
    }

    private func makeBadgePill(
        text: String,
        textColor: NSColor,
        backgroundColor: NSColor,
        borderColor: NSColor
    ) -> NSView {
        let pill = ThemedSurfaceView(
            fillColor: backgroundColor,
            borderColor: borderColor,
            cornerRadius: Design.Radius.badge
        )
        let label = AppKitUI.makeLabel(
            text,
            font: Design.Typography.caption,
            color: textColor,
            singleLine: true
        )
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: Design.Spacing.tight),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -Design.Spacing.tight),
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: Design.Spacing.snug),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -Design.Spacing.snug)
        ])
        return pill
    }

    private func updateFooter() {
        let awaitingCredentials = activeCredentialContinuation != nil
        rescanButton.isEnabled = !isAddingBatch && !awaitingCredentials && batchResult == nil

        if awaitingCredentials {
            footerSpinner.stopAnimation(nil)
            cancelButton.isHidden = false
            cancelButton.isEnabled = true
            addSelectedButton.isEnabled = false
            addSelectedButton.keyEquivalent = ""
            credentialContinueButton.keyEquivalent = "\r"
            footerStatusLabel.stringValue = String(localized: "Enter host credentials to continue.")
            return
        }

        credentialContinueButton.keyEquivalent = ""
        addSelectedButton.keyEquivalent = "\r"

        if let batchResult {
            footerSpinner.stopAnimation(nil)
            cancelButton.isHidden = true
            addSelectedButton.title = String(localized: "Done")
            addSelectedButton.isEnabled = true
            footerStatusLabel.stringValue = batchResult.summaryHeadline
            return
        }

        cancelButton.isHidden = false
        cancelButton.isEnabled = true
        addSelectedButton.title = String(localized: "Add Selected")

        if isAddingBatch {
            footerSpinner.startAnimation(nil)
            addSelectedButton.isEnabled = false
            if let currentTestingDisplayName {
                footerStatusLabel.stringValue = String(localized: "Testing “\(currentTestingDisplayName)”…")
            } else {
                footerStatusLabel.stringValue = String(localized: "Adding tested shares…")
            }
            return
        }

        footerSpinner.stopAnimation(nil)
        let selectedMountedCount = mergedSnapshot.mountedCandidates.filter {
            $0.isAdoptable && selectedTargets.contains(.mounted(id: $0.id))
        }.count
        let selectedServers = (mergedSnapshot.liveCandidates + mergedSnapshot.cachedCandidates).filter {
            $0.isSelectable && selectedTargets.contains(.server(discoveryKey: $0.discoveryKey))
        }
        let itemCount = selectedMountedCount + selectedServers.count
        let totalDestinationCount = selectedMountedCount + selectedServers.reduce(0) { sum, candidate in
            sum + max(1, resolvedSharePaths(for: candidate).count)
        }

        addSelectedButton.isEnabled = itemCount > 0
        if itemCount == 0 {
            footerStatusLabel.stringValue = String(localized: "Select mounted volumes or servers to add.")
        } else if totalDestinationCount > itemCount {
            if itemCount == 1 && selectedServers.count == 1 {
                footerStatusLabel.stringValue = String(localized: "1 server selected (\(totalDestinationCount) paths)")
            } else {
                footerStatusLabel.stringValue = String(localized: "\(itemCount) items selected (\(totalDestinationCount) paths)")
            }
        } else {
            footerStatusLabel.stringValue = String(localized: "\(itemCount) items selected")
        }
    }

    // MARK: - Actions

    @objc private func rescanClicked() {
        startScan()
    }

    @objc private func mountedSelectionToggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let target = SelectionTarget.mounted(id: id)
        if sender.state == .on {
            selectedTargets.insert(target)
        } else {
            selectedTargets.remove(target)
        }
        updateFooter()
    }

    @objc private func serverSelectionToggled(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        if let candidate = candidate(forDiscoveryKey: key) {
            setServerSelection(sender.state == .on, for: candidate)
        } else {
            let target = SelectionTarget.server(discoveryKey: key)
            if sender.state == .on {
                selectedTargets.insert(target)
            } else {
                selectedTargets.remove(target)
            }
            updateFooter()
        }
    }

    @objc private func candidatePathCheckboxToggled(_ sender: NSButton) {
        guard let info = pathCheckboxTargetsByControlID[ObjectIdentifier(sender)],
              let candidate = candidate(forDiscoveryKey: info.discoveryKey) else {
            return
        }
        setCandidatePathSelected(info.path, selected: sender.state == .on, for: candidate)
    }

    @objc private func selectAllPathsClicked(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue,
              let candidate = candidate(forDiscoveryKey: key) else {
            return
        }
        let available = allKnownAvailablePaths(for: candidate)
        customizedPathSelectionKeys.insert(key)
        selectedPathsByKey[key] = available
        selectedTargets.insert(.server(discoveryKey: key))
        rebuildSections()
    }

    @objc private func clearAllPathsClicked(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        customizedPathSelectionKeys.insert(key)
        selectedPathsByKey[key] = []
        if Self.parseSharePathInputList(manualDraftPathByKey[key] ?? "").isEmpty {
            selectedTargets.remove(.server(discoveryKey: key))
        }
        rebuildSections()
    }

    @objc private func addManualPathClicked(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue,
              let candidate = candidate(forDiscoveryKey: key) else {
            return
        }
        commitManualDraftPaths(for: candidate)
    }

    @objc private func probeServerClicked(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue,
              let candidate = candidate(forDiscoveryKey: key) else {
            return
        }
        startProbe(for: candidate)
    }

    @objc private func credentialGuestToggled() {
        let isGuest = credentialGuestCheckbox.state == .on
        credentialUsernameField.isEnabled = !isGuest
        credentialPasswordField.isEnabled = !isGuest
    }

    @objc private func submitCredentialsClicked() {
        guard let continuation = activeCredentialContinuation else { return }
        let isGuest = credentialGuestCheckbox.state == .on
        let username = isGuest ? "" : credentialUsernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = isGuest ? "" : credentialPasswordField.stringValue
        activeCredentialContinuation = nil
        credentialPromptCard.isHidden = true
        credentialUsernameField.stringValue = ""
        credentialPasswordField.stringValue = ""
        updateFooter()
        continuation.resume(
            returning: .credentials(
                HostCredential(
                    username: username,
                    password: password,
                    isGuestOrAnonymous: isGuest
                )
            )
        )
    }

    @objc private func skipCredentialsClicked() {
        guard let continuation = activeCredentialContinuation else { return }
        activeCredentialContinuation = nil
        credentialPromptCard.isHidden = true
        credentialUsernameField.stringValue = ""
        credentialPasswordField.stringValue = ""
        updateFooter()
        continuation.resume(returning: .skipped)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              let key = field.identifier?.rawValue else {
            return
        }
        manualDraftPathByKey[key] = field.stringValue
        if let controls = serverRowControlsByKey[key] {
            controls.addPathButton.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        updateFooter()
    }

    private func startProbe(for candidate: DiscoveredServerCandidate) {
        let key = candidate.discoveryKey
        probeTasksByKey[key]?.cancel()
        activeProbeKeys.insert(key)
        probeFeedbackByKey.removeValue(forKey: key)
        rebuildSections()

        let draftPaths = Self.parseSharePathInputList(manualDraftPathByKey[key] ?? "")
        let currentSelectedPaths = resolvedSharePaths(for: candidate)
        let pathsToProbe = draftPaths.isEmpty ? currentSelectedPaths : draftPaths
        let hostKey = DiscoveryKey.canonicalHostKey(candidate.host)

        probeTasksByKey[key] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.activeProbeKeys.remove(key)
                self.probeTasksByKey.removeValue(forKey: key)
            }

            if candidate.protocolType == .smb {
                var cred = self.hostCredentialsByHostKey[hostKey]
                var result = await self.viewModel.enumerateSMBSharePaths(
                    for: candidate.asDiscoveredServer,
                    username: cred.map { $0.isGuestOrAnonymous ? nil : $0.username } ?? nil,
                    password: cred.map { $0.isGuestOrAnonymous ? nil : $0.password } ?? nil,
                    isGuest: cred?.isGuestOrAnonymous ?? false
                )
                guard !Task.isCancelled else { return }

                if case let .failure(stage, _) = result,
                   stage == .authentication || stage == .authorization,
                   let prompted = await self.promptCredentialsOnceIfNeeded(
                       host: candidate.host,
                       displayName: candidate.displayTitle,
                       initialUsername: "",
                       allowsGuest: true
                   ) {
                    cred = prompted
                    result = await self.viewModel.enumerateSMBSharePaths(
                        for: candidate.asDiscoveredServer,
                        username: prompted.isGuestOrAnonymous ? nil : prompted.username,
                        password: prompted.isGuestOrAnonymous ? nil : prompted.password,
                        isGuest: prompted.isGuestOrAnonymous
                    )
                    guard !Task.isCancelled else { return }
                }

                switch result {
                case let .paths(paths):
                    let existingExtra = self.extraHintPathsByKey[key] ?? []
                    self.extraHintPathsByKey[key] = DiscoveryKey.normalizePathHints(existingExtra + paths)
                    self.cachedEntries = await self.viewModel.loadDiscoveryCacheEntries()
                    guard !Task.isCancelled else { return }

                    let configuredKeys = self.configuredDestinationKeys()
                    let availableReturned = paths.filter {
                        !self.isPathConfigured($0, on: candidate, configuredKeys: configuredKeys)
                    }
                    let priorChecked = self.selectedTargets.contains(.server(discoveryKey: key))
                        ? self.checkedChecklistPaths(for: candidate)
                        : []
                    let mergedSelected = DiscoveryKey.normalizePathHints(priorChecked + availableReturned)

                    self.customizedPathSelectionKeys.insert(key)
                    self.selectedPathsByKey[key] = mergedSelected
                    if !mergedSelected.isEmpty {
                        self.selectedTargets.insert(.server(discoveryKey: key))
                    }

                    let alreadyConfiguredCount = paths.count - availableReturned.count
                    let listed = paths.joined(separator: ", ")
                    let feedbackMessage: String
                    if alreadyConfiguredCount > 0 && !availableReturned.isEmpty {
                        feedbackMessage = String(localized: "Found: \(listed) (new paths selected; already configured paths excluded)")
                    } else if alreadyConfiguredCount > 0 {
                        feedbackMessage = String(localized: "Found: \(listed) (already configured in ShareKeeper)")
                    } else {
                        feedbackMessage = String(localized: "Found: \(listed)")
                    }
                    self.probeFeedbackByKey[key] = RowProbeFeedback(isSuccess: true, message: feedbackMessage)
                    self.rebuildMergedSnapshot()
                    self.rebuildSections()

                case .cancelled:
                    self.probeFeedbackByKey[key] = RowProbeFeedback(
                        isSuccess: false,
                        message: String(localized: "Share picker canceled — you can enter share names manually.")
                    )
                    self.rebuildSections()

                case let .failure(_, message):
                    self.probeFeedbackByKey[key] = RowProbeFeedback(
                        isSuccess: false,
                        message: "\(message) " + String(localized: "You can still enter share names manually.")
                    )
                    self.rebuildSections()
                }
            } else {
                let cred = self.hostCredentialsByHostKey[hostKey]
                var draft = candidate.makeDraftConfig(
                    sharePaths: pathsToProbe,
                    username: cred.map { $0.isGuestOrAnonymous ? "" : $0.username } ?? "",
                    isGuestOrAnonymous: cred?.isGuestOrAnonymous ?? candidate.protocolType.defaultGuestMode
                )
                var result = await self.viewModel.testConnection(
                    for: draft,
                    password: cred.map { $0.isGuestOrAnonymous ? "" : $0.password } ?? ""
                )
                guard !Task.isCancelled else { return }

                if !result.success,
                   result.failureStage == .authentication || result.failureStage == .authorization,
                   let prompted = await self.promptCredentialsOnceIfNeeded(
                       host: candidate.host,
                       displayName: candidate.displayTitle,
                       initialUsername: draft.username,
                       allowsGuest: true
                   ) {
                    draft = candidate.makeDraftConfig(
                        sharePaths: pathsToProbe,
                        username: prompted.isGuestOrAnonymous ? "" : prompted.username,
                        isGuestOrAnonymous: prompted.isGuestOrAnonymous
                    )
                    result = await self.viewModel.testConnection(
                        for: draft,
                        password: prompted.isGuestOrAnonymous ? "" : prompted.password
                    )
                    guard !Task.isCancelled else { return }
                }

                if result.success {
                    let cleanPaths = DiscoveryKey.normalizePathHints(pathsToProbe)
                    if !cleanPaths.isEmpty {
                        let existingExtra = self.extraHintPathsByKey[key] ?? []
                        self.extraHintPathsByKey[key] = DiscoveryKey.normalizePathHints(existingExtra + cleanPaths)
                        _ = await self.viewModel.recordDiscoveredPathHints(cleanPaths, for: candidate.asDiscoveredServer)
                        guard !Task.isCancelled else { return }

                        let configuredKeys = self.configuredDestinationKeys()
                        let availableClean = cleanPaths.filter {
                            !self.isPathConfigured($0, on: candidate, configuredKeys: configuredKeys)
                        }
                        let priorChecked = self.selectedTargets.contains(.server(discoveryKey: key))
                            ? self.checkedChecklistPaths(for: candidate)
                            : []
                        self.customizedPathSelectionKeys.insert(key)
                        self.selectedPathsByKey[key] = DiscoveryKey.normalizePathHints(priorChecked + availableClean)
                        if !draftPaths.isEmpty {
                            self.manualDraftPathByKey[key] = ""
                        }
                    }
                    self.selectedTargets.insert(.server(discoveryKey: key))
                    self.probeFeedbackByKey[key] = RowProbeFeedback(isSuccess: true, message: result.message)
                } else {
                    self.probeFeedbackByKey[key] = RowProbeFeedback(
                        isSuccess: false,
                        message: "\(result.message) " + String(localized: "You can edit the paths manually.")
                    )
                }
                self.rebuildMergedSnapshot()
                self.rebuildSections()
            }
        }
    }

    @objc private func cancelClicked() {
        cancelBatchAndCredentialPrompt()
        cancelAllDiscoveryAndProbes()
        onClose?()
        if let sheetParent = presentingViewController {
            sheetParent.dismiss(self)
        } else {
            dismiss(nil)
        }
    }

    @objc private func addSelectedClicked() {
        if batchResult != nil {
            cancelAllDiscoveryAndProbes()
            onClose?()
            if let sheetParent = presentingViewController {
                sheetParent.dismiss(self)
            } else {
                dismiss(nil)
            }
            return
        }
        performPrimaryAddAction()
    }

    private func performPrimaryAddAction() {
        guard !isAddingBatch, batchAddTask == nil else { return }
        batchAddTask = Task { @MainActor [weak self] in
            guard let self else { return nil }
            let result = await self.runBatchAdd()
            self.batchAddTask = nil
            return result
        }
    }

    private func runBatchAdd() async -> AssistantBatchAddResult? {
        guard !isAddingBatch else { return nil }

        let selectedMounted = mergedSnapshot.mountedCandidates.filter {
            $0.isAdoptable && selectedTargets.contains(.mounted(id: $0.id))
        }
        let selectedServers = (mergedSnapshot.liveCandidates + mergedSnapshot.cachedCandidates).filter {
            $0.isSelectable && selectedTargets.contains(.server(discoveryKey: $0.discoveryKey))
        }
        guard !selectedMounted.isEmpty || !selectedServers.isEmpty else {
            return nil
        }

        isAddingBatch = true
        currentTestingDisplayName = nil
        updateBannerAndCardVisibility()
        updateFooter()

        defer {
            isAddingBatch = false
            currentTestingDisplayName = nil
            wipeTransientCredentials()
            updateBannerAndCardVisibility()
            updateFooter()
        }

        var entries: [AssistantBatchEntry] = []

        for candidate in selectedMounted {
            guard !Task.isCancelled else { return nil }
            guard var resolvedShare = candidate.suggestedConfig else { continue }
            let hostKey = DiscoveryKey.canonicalHostKey(resolvedShare.host)
            var password = ""

            if !resolvedShare.isGuestOrAnonymous {
                if let cached = hostCredentialsByHostKey[hostKey] {
                    if cached.isGuestOrAnonymous {
                        resolvedShare.isGuestOrAnonymous = true
                        resolvedShare.username = ""
                    } else {
                        if !cached.username.isEmpty {
                            resolvedShare.username = cached.username
                        }
                        password = cached.password
                    }
                } else if !candidate.usesAppleIDAuth,
                          let prompted = await promptCredentialsOnceIfNeeded(
                              host: resolvedShare.host,
                              displayName: candidate.displayName,
                              initialUsername: resolvedShare.username,
                              allowsGuest: true
                          ) {
                    if prompted.isGuestOrAnonymous {
                        resolvedShare.isGuestOrAnonymous = true
                        resolvedShare.username = ""
                    } else {
                        if !prompted.username.isEmpty {
                            resolvedShare.username = prompted.username
                        }
                        password = prompted.password
                    }
                }
            }
            guard !Task.isCancelled else { return nil }

            currentTestingDisplayName = resolvedShare.effectiveDisplayName
            updateFooter()

            var testResult = await viewModel.testConnection(
                for: resolvedShare,
                password: password,
                existingMountPoint: candidate.mountPoint
            )
            guard !Task.isCancelled else { return nil }

            if !testResult.success,
               testResult.failureStage == .authentication || testResult.failureStage == .authorization,
               let prompted = await promptCredentialsOnceIfNeeded(
                   host: resolvedShare.host,
                   displayName: candidate.displayName,
                   initialUsername: resolvedShare.username,
                   allowsGuest: true
               ) {
                if prompted.isGuestOrAnonymous {
                    resolvedShare.isGuestOrAnonymous = true
                    resolvedShare.username = ""
                    password = ""
                } else {
                    if !prompted.username.isEmpty {
                        resolvedShare.username = prompted.username
                    }
                    password = prompted.password
                }
                testResult = await viewModel.testConnection(
                    for: resolvedShare,
                    password: password,
                    existingMountPoint: candidate.mountPoint
                )
                guard !Task.isCancelled else { return nil }
            }

            entries.append(
                AssistantBatchEntry(
                    share: resolvedShare,
                    password: resolvedShare.isGuestOrAnonymous || password.isEmpty ? nil : password,
                    adoptedMountPoint: candidate.mountPoint,
                    testResult: testResult,
                    isFromCache: false
                )
            )
        }

        for candidate in selectedServers {
            guard !Task.isCancelled else { return nil }
            let sharePaths = resolvedSharePaths(for: candidate)
            let hostKey = DiscoveryKey.canonicalHostKey(candidate.host)
            var cred = hostCredentialsByHostKey[hostKey]
            var username = cred.map { $0.isGuestOrAnonymous ? "" : $0.username } ?? ""
            var isGuest = cred?.isGuestOrAnonymous ?? candidate.protocolType.defaultGuestMode
            var password = cred.map { $0.isGuestOrAnonymous ? "" : $0.password } ?? ""

            var draft = candidate.makeDraftConfig(
                sharePaths: sharePaths,
                username: username,
                isGuestOrAnonymous: isGuest
            )

            currentTestingDisplayName = draft.effectiveDisplayName
            updateFooter()

            var testResult = await viewModel.testConnection(for: draft, password: password)
            guard !Task.isCancelled else { return nil }

            if !testResult.success,
               testResult.failureStage == .authentication || testResult.failureStage == .authorization,
               let prompted = await promptCredentialsOnceIfNeeded(
                   host: candidate.host,
                   displayName: candidate.displayTitle,
                   initialUsername: username,
                   allowsGuest: true
               ) {
                cred = prompted
                username = prompted.isGuestOrAnonymous ? "" : prompted.username
                isGuest = prompted.isGuestOrAnonymous
                password = prompted.isGuestOrAnonymous ? "" : prompted.password
                draft = candidate.makeDraftConfig(
                    sharePaths: sharePaths,
                    username: username,
                    isGuestOrAnonymous: isGuest
                )
                testResult = await viewModel.testConnection(for: draft, password: password)
                guard !Task.isCancelled else { return nil }
            }

            entries.append(
                AssistantBatchEntry(
                    share: draft,
                    password: draft.isGuestOrAnonymous || password.isEmpty ? nil : password,
                    adoptedMountPoint: nil,
                    testResult: testResult,
                    isFromCache: candidate.isStale
                )
            )
        }

        currentTestingDisplayName = nil
        footerStatusLabel.stringValue = String(localized: "Saving shares…")

        let result = await viewModel.addBatchAssistantShares(entries)
        guard !Task.isCancelled else { return nil }

        self.batchResult = result
        cancelAllDiscoveryAndProbes()
        await viewModel.stopDiscoveryScan()
        rebuildSections()
        onSharesAdded?(result.addedShareIDs)
        return result
    }

    private func promptCredentialsOnceIfNeeded(
        host: String,
        displayName: String,
        initialUsername: String,
        allowsGuest: Bool
    ) async -> HostCredential? {
        let hostKey = DiscoveryKey.canonicalHostKey(host)
        if let cached = hostCredentialsByHostKey[hostKey] {
            return cached
        }
        guard !promptedHostKeys.contains(hostKey) else {
            return nil
        }
        promptedHostKeys.insert(hostKey)

        let request = HostCredentialRequest(
            host: host,
            hostKey: hostKey,
            displayName: displayName,
            initialUsername: initialUsername,
            allowsGuest: allowsGuest
        )

        let decision: HostCredentialDecision
        if let handler = credentialPromptHandlerForTesting {
            decision = await handler(request)
        } else {
            decision = await presentInlineCredentialPrompt(for: request)
        }

        if case let .credentials(credential) = decision {
            hostCredentialsByHostKey[hostKey] = credential
            return credential
        }
        return nil
    }

    private func presentInlineCredentialPrompt(for request: HostCredentialRequest) async -> HostCredentialDecision {
        if let existing = activeCredentialContinuation {
            activeCredentialContinuation = nil
            existing.resume(returning: .skipped)
        }

        credentialTitleLabel.stringValue = String(localized: "Credentials for \(request.host)")
        credentialSubtitleLabel.stringValue = String(
            localized: "Enter a username and password once for \(request.host). Saved to Keychain only for added shares."
        )
        credentialGuestCheckbox.isHidden = !request.allowsGuest
        credentialGuestCheckbox.state = .off
        credentialUsernameField.isEnabled = true
        credentialPasswordField.isEnabled = true
        credentialUsernameField.stringValue = request.initialUsername
        credentialPasswordField.stringValue = ""
        credentialPromptCard.isHidden = false
        updateBannerAndCardVisibility()
        updateFooter()

        if let window = view.window {
            if request.initialUsername.isEmpty {
                window.makeFirstResponder(credentialUsernameField)
            } else {
                window.makeFirstResponder(credentialPasswordField)
            }
        }

        return await withCheckedContinuation { continuation in
            self.activeCredentialContinuation = continuation
        }
    }
}
