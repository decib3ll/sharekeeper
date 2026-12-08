import Foundation
import os
import Security
import Testing
@testable import ShareKeeper

// MARK: - Test Doubles

nonisolated private final class DiagnosticsKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [UUID: String]())

    func savePassword(_ password: String, for shareID: UUID) throws {
        lock.withLock { $0[shareID] = password }
    }

    func loadPassword(for shareID: UUID) throws -> String? {
        lock.withLock { $0[shareID] }
    }

    func deletePassword(for shareID: UUID) throws {
        lock.withLock { _ = $0.removeValue(forKey: shareID) }
    }
}

nonisolated private final class DiagnosticsNotificationManager: NotificationManaging, @unchecked Sendable {
    func requestAuthorization() async -> Bool { true }
    func authorizationStatus() async -> NotificationAuthorizationStatus { .authorized }
    func updatePreferences(_ preferences: NotificationPreferences) async {}
    func notify(share: ShareConfig, event: ShareAlertEvent) async {}
}

nonisolated private final class MockNetworkProbe: NetworkProbing, @unchecked Sendable {
    private struct State: Sendable {
        var snapshot: NetworkSnapshot
        var wifiSSID: String?
        var dnsOutcome: HostResolutionResult
        var tcpReachable: Bool
        var resolvedHosts: [String] = []
        var tcpCheckedHosts: [String] = []
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let streamContinuations = OSAllocatedUnfairLock(initialState: [UUID: AsyncStream<NetworkSnapshot>.Continuation]())

    init(
        snapshot: NetworkSnapshot = NetworkSnapshot(isSatisfied: true, interfaceSignature: "wifi", wifiSSID: "OfficeWiFi"),
        wifiSSID: String? = "OfficeWiFi",
        dnsOutcome: HostResolutionResult = .resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false),
        tcpReachable: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                snapshot: snapshot,
                wifiSSID: wifiSSID,
                dnsOutcome: dnsOutcome,
                tcpReachable: tcpReachable
            )
        )
    }

    func setDNSOutcome(_ outcome: HostResolutionResult) {
        lock.withLock { $0.dnsOutcome = outcome }
    }

    func setTCPReachable(_ reachable: Bool) {
        lock.withLock { $0.tcpReachable = reachable }
    }

    func setWiFiSSID(_ ssid: String?) {
        lock.withLock { $0.wifiSSID = ssid }
    }

    func setSnapshot(_ snapshot: NetworkSnapshot) {
        lock.withLock { $0.snapshot = snapshot }
        let continuations = streamContinuations.withLock { Array($0.values) }
        for continuation in continuations {
            continuation.yield(snapshot)
        }
    }

    func recordedResolvedHosts() -> [String] {
        lock.withLock { $0.resolvedHosts }
    }

    func recordedTCPCheckedHosts() -> [String] {
        lock.withLock { $0.tcpCheckedHosts }
    }

    nonisolated func pathUpdates() -> AsyncStream<NetworkSnapshot> {
        let id = UUID()
        let initial = lock.withLock { $0.snapshot }
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            streamContinuations.withLock { $0[id] = continuation }
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                self?.streamContinuations.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }

    nonisolated func currentPathSnapshot() async -> NetworkSnapshot? {
        lock.withLock { $0.snapshot }
    }

    nonisolated func currentWiFiSSID() -> String? {
        lock.withLock { $0.wifiSSID }
    }

    nonisolated func resolveHost(_ host: String, timeoutSeconds: TimeInterval) async -> HostResolutionResult {
        lock.withLock { state in
            state.resolvedHosts.append(host)
            return state.dnsOutcome
        }
    }

    nonisolated func isTCPReachable(host: String, port: UInt16, timeoutSeconds: TimeInterval) async -> Bool {
        lock.withLock { state in
            state.tcpCheckedHosts.append(host)
            return state.tcpReachable
        }
    }
}

nonisolated private final class DiagnosticsShareMounter: ShareMounting, @unchecked Sendable {
    private struct State: Sendable {
        var volumes: [MountedVolumeInfo] = []
        var mountStatus: Int32 = 0
        var mountedPointsOnMount: [URL] = []
        var mountCallCount = 0
        var unmountCallCount = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let delegate = NetFSMounter()

    func configureMountResult(status: Int32, mountPoints: [URL]) {
        lock.withLock { state in
            state.mountStatus = status
            state.mountedPointsOnMount = mountPoints
        }
    }

    func setVolumes(_ volumes: [MountedVolumeInfo]) {
        lock.withLock { $0.volumes = volumes }
    }

    func mountCallsCount() -> Int {
        lock.withLock { $0.mountCallCount }
    }

    nonisolated func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] {
        lock.withLock { $0.volumes }
    }

    nonisolated func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        delegate.matchingVolume(for: share, trackedMountPoint: trackedMountPoint, among: volumes)
    }

    nonisolated func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        delegate.matchingVolume(for: share, sharePath: sharePath, trackedMountPoint: trackedMountPoint, among: volumes)
    }

    nonisolated func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval) async -> Bool {
        true
    }

    nonisolated func mountShare(
        url: URL,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> MountAttemptOutcome {
        lock.withLock { state in
            state.mountCallCount += 1
            if state.mountStatus == 0 {
                for mountPoint in state.mountedPointsOnMount {
                    state.volumes.append(
                        MountedVolumeInfo(
                            url: mountPoint,
                            remountURL: url,
                            mountFromLocation: url.absoluteString,
                            volumeTypeName: "smbfs",
                            volumeName: mountPoint.lastPathComponent,
                            isLocal: false
                        )
                    )
                }
            }
            return MountAttemptOutcome(status: state.mountStatus, mountPoints: state.mountedPointsOnMount)
        }
    }

    nonisolated func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        lock.withLock { state in
            state.unmountCallCount += 1
            state.volumes.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
            return true
        }
    }

    nonisolated func formatMountError(_ status: Int32, isGuest: Bool) -> String {
        delegate.formatMountError(status, isGuest: isGuest)
    }
}

nonisolated private func makeDiagnosticsTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareKeeperDiagnosticsTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

nonisolated private func makeDiagnosticsEngine(
    tempDir: URL,
    probe: MockNetworkProbe = MockNetworkProbe(),
    mounter: DiagnosticsShareMounter = DiagnosticsShareMounter(),
    keychain: DiagnosticsKeychainStore = DiagnosticsKeychainStore(),
    historyStore: any EventHistoryStoring = InMemoryEventHistoryStore()
) -> (engine: MountEngine, probe: MockNetworkProbe, mounter: DiagnosticsShareMounter, keychain: DiagnosticsKeychainStore) {
    let configStore = ConfigStore(applicationSupportDirectory: tempDir)
    let engine = MountEngine(
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkMonitor: probe,
        notificationManager: DiagnosticsNotificationManager(),
        eventHistoryStore: historyStore
    )
    return (engine, probe, mounter, keychain)
}

// MARK: - Tests

struct ConnectionDiagnosticsTests {
    @Test func everyFailureStageHasNonEmptyTitleBadgeSummaryAndNextStep() {
        for stage in ConnectionFailureStage.allCases {
            #expect(!stage.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.compactBadgeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.symbolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.defaultSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.defaultNextStep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test func realNetworkMonitorSkipsIPLiteralsAndRejectsInvalidHost() async {
        let monitor = NetworkMonitor()

        let ipv4 = await monitor.resolveHost("127.0.0.1", timeoutSeconds: 1.0)
        #expect(ipv4 == .resolved(addresses: ["127.0.0.1"], skippedIPLiteral: true))

        let ipv6 = await monitor.resolveHost("::1", timeoutSeconds: 1.0)
        #expect(ipv6 == .resolved(addresses: ["::1"], skippedIPLiteral: true))

        let bracketedIPv6 = await monitor.resolveHost("[fe80::1]", timeoutSeconds: 1.0)
        #expect(bracketedIPv6 == .resolved(addresses: ["fe80::1"], skippedIPLiteral: true))

        let empty = await monitor.resolveHost("   ", timeoutSeconds: 1.0)
        #expect(empty == .invalidHost)

        let badChars = await monitor.resolveHost("bad host name!", timeoutSeconds: 1.0)
        #expect(badChars == .invalidHost)
    }

    @Test func classifiesDNSOutcomesAndSkipsTCPProbeWhenDNSFails() async throws {
        let outcomes: [(HostResolutionResult, String)] = [
            (.notFound, "notFound"),
            (.temporaryFailure, "temporaryFailure"),
            (.timedOut, "timedOut"),
            (.invalidHost, "invalidHost")
        ]

        for (outcome, label) in outcomes {
            let tempDir = try makeDiagnosticsTempDir()
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let probe = MockNetworkProbe(dnsOutcome: outcome, tcpReachable: true)
            let (engine, _, mounter, _) = makeDiagnosticsEngine(tempDir: tempDir, probe: probe)

            let share = ShareConfig(
                displayName: "DNS-\(label)",
                protocolType: .smb,
                host: "missing-\(label).local",
                sharePath: "Media",
                username: "alice"
            )
            #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)

            let snapshot = await engine.currentSnapshot()
            let diagnostic = snapshot.diagnostics[share.id]
            #expect(diagnostic?.stage == .dnsResolution)
            #expect(diagnostic?.nextStep.isEmpty == false)
            #expect(snapshot.statuses[share.id] != .connected(mountPoint: URL(fileURLWithPath: "/Volumes/Media")))
            #expect(probe.recordedTCPCheckedHosts().isEmpty)
            #expect(mounter.mountCallsCount() == 0)
        }
    }

    @Test func ordersOfflineNetworkAfterDNSAndBeforeTCPReachability() async throws {
        // Offline with unresolvable host reports DNS or offline cleanly;
        // when DNS resolves (e.g. IP literal) and network is offline, localNetwork wins before TCP probe.
        let tempDir = try makeDiagnosticsTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let offlineSnapshot = NetworkSnapshot(isSatisfied: false, interfaceSignature: "none", wifiSSID: nil)
        let probe = MockNetworkProbe(
            snapshot: offlineSnapshot,
            dnsOutcome: .resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false),
            tcpReachable: true
        )
        let (engine, _, mounter, _) = makeDiagnosticsEngine(tempDir: tempDir, probe: probe)

        let share = ShareConfig(
            displayName: "OfflineTest",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Media",
            username: "alice"
        )
        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)

        let snapshot1 = await engine.currentSnapshot()
        #expect(snapshot1.diagnostics[share.id]?.stage == .localNetwork)
        #expect(probe.recordedTCPCheckedHosts().isEmpty)
        #expect(mounter.mountCallsCount() == 0)

        // When network returns online but TCP port is unreachable, hostReachability is reported.
        probe.setSnapshot(NetworkSnapshot(isSatisfied: true, interfaceSignature: "wifi", wifiSSID: "OfficeWiFi"))
        probe.setTCPReachable(false)
        await engine.retryShareNow(id: share.id)

        let snapshot2 = await engine.currentSnapshot()
        let unreachableDiag = snapshot2.diagnostics[share.id]
        #expect(unreachableDiag?.stage == .hostReachability)
        #expect(unreachableDiag?.summary.contains("nas.local") == true)
        #expect(unreachableDiag?.summary.contains("445") == true)
        #expect(probe.recordedTCPCheckedHosts() == ["nas.local"])
        #expect(mounter.mountCallsCount() == 0)
    }

    @Test func classifiesNetFSAuthenticationAuthorizationSharePathProtocolAndConflictCodes() {
        let share = ShareConfig(
            displayName: "NAS",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Media",
            username: "alice"
        )
        let mounter = NetFSMounter()

        let authCodes: [Int32] = [EAUTH, -6600, -6004, -6005, Int32(errSecAuthFailed)]
        for code in authCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: code == -6004,
                formattedMessage: mounter.formatMountError(code, isGuest: code == -6004),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .authentication)
            #expect(diag.statusCode == code)
            #expect(!diag.nextStep.isEmpty)
        }

        let authzCodes: [Int32] = [EACCES, EPERM, -5999]
        for code in authzCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .authorization)
            #expect(diag.statusCode == code)
        }

        let pathCodes: [Int32] = [ENOENT, -6003, -5998]
        for code in pathCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .sharePath)
            #expect(diag.statusCode == code)
        }

        let protoCodes: [Int32] = [-6000, -5997, -5996]
        for code in protoCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .protocolSupport)
            #expect(diag.statusCode == code)
        }

        let conflict = DiagnosticClassifier.classifyNetFSFailure(
            status: EEXIST,
            isGuest: false,
            formattedMessage: mounter.formatMountError(EEXIST, isGuest: false),
            share: share,
            targetPath: "Media"
        )
        #expect(conflict.stage == .mountConflict)
        #expect(conflict.statusCode == EEXIST)
    }

    @Test func clearsDiagnosticOnSuccessfulMountAndManualUnmountAndAvoidsWatchdogDuplicates() async throws {
        let tempDir = try makeDiagnosticsTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (engine, probe, mounter, _) = makeDiagnosticsEngine(tempDir: tempDir)
        mounter.configureMountResult(status: ENOENT, mountPoints: [])

        let share = ShareConfig(
            displayName: "Media",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Missing",
            username: "alice"
        )
        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)

        let firstSnapshot = await engine.currentSnapshot()
        #expect(firstSnapshot.diagnostics[share.id]?.stage == .sharePath)
        #expect(firstSnapshot.diagnostics[share.id]?.statusCode == ENOENT)

        // Trigger DNS failure once, then run repeated watchdog reconciliations (forceRetry: false);
        // identical watchdog ticks must not spam duplicate diagnostics or events.
        probe.setDNSOutcome(.notFound)
        await engine.reconcileAndMount(forceRetry: true, userInitiated: false)
        let afterFirstDNSSnapshot = await engine.currentSnapshot()
        let dnsDiagLogCount1 = afterFirstDNSSnapshot.logs.filter {
            $0.shareID == share.id && $0.diagnosticStage == .dnsResolution
        }.count
        #expect(afterFirstDNSSnapshot.diagnostics[share.id]?.stage == .dnsResolution)
        #expect(dnsDiagLogCount1 == 1)

        await engine.reconcileAndMount(forceRetry: false, userInitiated: false)
        await engine.reconcileAndMount(forceRetry: false, userInitiated: false)
        let afterWatchdogSnapshot = await engine.currentSnapshot()
        let dnsDiagLogCount2 = afterWatchdogSnapshot.logs.filter {
            $0.shareID == share.id && $0.diagnosticStage == .dnsResolution
        }.count
        #expect(dnsDiagLogCount2 == 1)

        // Fix DNS and mount cleanly -> diagnostic clears.
        probe.setDNSOutcome(.resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false))
        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await engine.retryShareNow(id: share.id)

        let connectedSnapshot = await engine.currentSnapshot()
        #expect(connectedSnapshot.statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(connectedSnapshot.diagnostics[share.id] == nil)

        // Pause sets paused diagnostic, then unmount keeps diagnostic cleared.
        #expect(await engine.setAutoReconnectPaused(true, for: share.id) == .success)
        let pausedSnapshot = await engine.currentSnapshot()
        #expect(pausedSnapshot.diagnostics[share.id]?.stage == .paused)

        await engine.unmountShare(id: share.id)
        let unmountedSnapshot = await engine.currentSnapshot()
        #expect(unmountedSnapshot.statuses[share.id] == .disconnected(lastError: nil))
        #expect(unmountedSnapshot.diagnostics[share.id] == nil)
    }

    @Test func setsRetryLimitDiagnosticWhenMaxAttemptsExhausted() async throws {
        let tempDir = try makeDiagnosticsTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (engine, _, mounter, _) = makeDiagnosticsEngine(tempDir: tempDir)
        mounter.configureMountResult(status: EAUTH, mountPoints: [])

        let share = ShareConfig(
            displayName: "Limited",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Private",
            username: "alice",
            retryPolicy: ShareRetryPolicy(mode: .fixed, fixedIntervalSeconds: 5, maxAttempts: 1)
        )
        #expect(await engine.addOrUpdateShare(share, password: "wrong") == .success)

        // First attempt schedules retry 1; second failure exhausts maxAttempts = 1.
        await engine.performReconciliation(forceRetry: true, userInitiated: false)

        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.retryStates[share.id]?.isExhausted == true)
        #expect(snapshot.diagnostics[share.id]?.stage == .retryLimit)
        #expect(snapshot.diagnostics[share.id]?.nextStep.contains("Retry Now") == true)
    }

    @Test func diagnosticReportIncludesContextAndRedactsAllSecrets() {
        let shareID = UUID()
        let share = ShareConfig(
            id: shareID,
            displayName: "Work Share",
            protocolType: .smb,
            host: "smb://alice:SuperSecretPassword123@nas.internal:445",
            sharePaths: ["Private"],
            username: "alice"
        )
        let diagnostic = ConnectionDiagnostic(
            shareID: shareID,
            timestamp: Date(timeIntervalSince1970: 1_765_000_000),
            stage: .authentication,
            statusCode: EAUTH,
            summary: "Failed to mount smb://alice:SuperSecretPassword123@nas.internal/Private token=tok_live_987654",
            nextStep: "Re-enter credentials and avoid Authorization: Bearer top_secret_bearer_token",
            isTransient: false
        )
        let sensitiveLog = LogEntry(
            timestamp: Date(timeIntervalSince1970: 1_765_000_005),
            shareName: "Work Share",
            protocolLabel: "SMB",
            level: .error,
            message: "passphrase=MyPassphrase99 Cookie: session=abc123secret url=https://bob:Pass777@files.example.com/dav",
            shareID: shareID,
            category: .diagnostic,
            diagnosticStage: .authentication,
            statusCode: EAUTH
        )
        let snapshot = MountEngineSnapshot(
            shares: [share],
            statuses: [shareID: .error("Authentication failed password=HiddenSecret!")],
            connectedMountPoints: [:],
            retryStates: [shareID: ShareRetryState(attempt: 1, consecutiveFailures: 1, nextRetryDate: nil, isExhausted: false)],
            diagnostics: [shareID: diagnostic],
            connectionSummaries: [shareID: ShareConnectionSummary(lastConnectedAt: Date(timeIntervalSince1970: 1_764_999_000), lastFailureAt: Date(timeIntervalSince1970: 1_765_000_000))],
            logs: [sensitiveLog],
            persistedHistoryCount: 42,
            preferences: AppPreferences(),
            networkSummary: "Connected (Wi-Fi)",
            isCheckingAll: false
        )

        let report = DiagnosticReportBuilder.buildReport(
            snapshot: snapshot,
            retentionPolicy: .default,
            generatedAt: Date(timeIntervalSince1970: 1_765_000_100),
            appVersion: "1.2.0 (100)",
            osVersion: "macOS 27.0"
        )

        // Expected context
        #expect(report.contains("ShareKeeper Diagnostic Report"))
        #expect(report.contains("App Version: 1.2.0 (100)"))
        #expect(report.contains("OS Version: macOS 27.0"))
        #expect(report.contains("Work Share"))
        #expect(report.contains("Host: nas.internal:445"))
        #expect(report.contains("Account: alice"))
        #expect(report.contains("Diagnostic Stage: Authentication Failed"))
        #expect(report.contains("42 persisted event(s)"))
        #expect(report.contains("deliberately excluded"))

        // Secrets must never appear anywhere in the report
        #expect(!report.contains("SuperSecretPassword123"))
        #expect(!report.contains("tok_live_987654"))
        #expect(!report.contains("top_secret_bearer_token"))
        #expect(!report.contains("MyPassphrase99"))
        #expect(!report.contains("abc123secret"))
        #expect(!report.contains("Pass777"))
        #expect(!report.contains("HiddenSecret!"))
        #expect(!report.contains("alice:SuperSecret"))
        #expect(!report.contains("bob:Pass777"))
    }
}
