import Foundation
import Network
import os
import Testing
@testable import ShareKeeper

// MARK: - Test Doubles

nonisolated private final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    enum FailureMode: Error, LocalizedError {
        case saveFailed
        case loadFailed
        case deleteFailed

        var errorDescription: String? {
            switch self {
            case .saveFailed:
                return "Simulated Keychain save failure"
            case .loadFailed:
                return "Simulated Keychain load failure"
            case .deleteFailed:
                return "Simulated Keychain delete failure"
            }
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: (passwords: [UUID: String](), failOnSave: false, failOnLoad: false, failOnDelete: false))

    func setFailOnSave(_ shouldFail: Bool) {
        lock.withLock { $0.failOnSave = shouldFail }
    }

    func storedPassword(for shareID: UUID) -> String? {
        lock.withLock { $0.passwords[shareID] }
    }

    nonisolated func savePassword(_ password: String, for shareID: UUID) throws {
        try lock.withLock { state in
            if state.failOnSave {
                throw FailureMode.saveFailed
            }
            state.passwords[shareID] = password
        }
    }

    nonisolated func loadPassword(for shareID: UUID) throws -> String? {
        try lock.withLock { state in
            if state.failOnLoad {
                throw FailureMode.loadFailed
            }
            return state.passwords[shareID]
        }
    }

    nonisolated func deletePassword(for shareID: UUID) throws {
        try lock.withLock { state in
            if state.failOnDelete {
                throw FailureMode.deleteFailed
            }
            state.passwords.removeValue(forKey: shareID)
        }
    }
}

nonisolated private final class MockNotificationManager: NotificationManaging, @unchecked Sendable {
    func requestAuthorization() async -> Bool { true }
    func authorizationStatus() async -> NotificationAuthorizationStatus { .authorized }
    func updatePreferences(_ preferences: NotificationPreferences) async {}
    func notify(share: ShareConfig, event: ShareAlertEvent) async {}
}

nonisolated private final class MockShareMounting: ShareMounting, @unchecked Sendable {
    struct MountCall: Equatable, Sendable {
        let url: URL
        let username: String?
        let password: String?
        let isGuest: Bool
    }

    private struct State: Sendable {
        var volumes: [MountedVolumeInfo] = []
        var responsivePaths: Set<String> = []
        var defaultResponsive = true
        var mountCalls: [MountCall] = []
        var unmountCalls: [URL] = []
        var mountStatus: Int32 = 0
        var mountedPointsOnMount: [URL] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let delegate = NetFSMounter()

    func setVolumes(_ volumes: [MountedVolumeInfo]) {
        lock.withLock { $0.volumes = volumes }
    }

    func setDefaultResponsive(_ responsive: Bool) {
        lock.withLock { $0.defaultResponsive = responsive }
    }

    func setResponsive(_ responsive: Bool, for mountPoint: URL) {
        let path = mountPoint.standardizedFileURL.path
        lock.withLock { state in
            if responsive {
                state.responsivePaths.insert(path)
            } else {
                state.responsivePaths.remove(path)
                state.defaultResponsive = false
            }
        }
    }

    func configureMountResult(status: Int32, mountPoints: [URL]) {
        lock.withLock { state in
            state.mountStatus = status
            state.mountedPointsOnMount = mountPoints
        }
    }

    func recordedMountCalls() -> [MountCall] {
        lock.withLock { $0.mountCalls }
    }

    func recordedUnmountCalls() -> [URL] {
        lock.withLock { $0.unmountCalls }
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

    nonisolated func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval) async -> Bool {
        let path = url.standardizedFileURL.path
        return lock.withLock { state in
            if state.responsivePaths.contains(path) {
                return true
            }
            return state.defaultResponsive
        }
    }

    nonisolated func mountShare(
        url: URL,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> MountAttemptOutcome {
        lock.withLock { state in
            state.mountCalls.append(MountCall(url: url, username: username, password: password, isGuest: isGuest))
            if state.mountStatus == 0 {
                for mountPoint in state.mountedPointsOnMount {
                    let alreadyPresent = state.volumes.contains { $0.url.standardizedFileURL == mountPoint.standardizedFileURL }
                    if !alreadyPresent {
                        state.volumes.append(
                            MountedVolumeInfo(
                                url: mountPoint,
                                remountURL: url,
                                mountFromLocation: url.absoluteString,
                                volumeTypeName: nil,
                                volumeName: mountPoint.lastPathComponent,
                                isLocal: false
                            )
                        )
                    }
                }
            }
            return MountAttemptOutcome(status: state.mountStatus, mountPoints: state.mountedPointsOnMount)
        }
    }

    nonisolated func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        lock.withLock { state in
            state.unmountCalls.append(url.standardizedFileURL)
            state.volumes.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
            return true
        }
    }

    nonisolated func formatMountError(_ status: Int32, isGuest: Bool) -> String {
        delegate.formatMountError(status, isGuest: isGuest)
    }
}

nonisolated private final class LoopbackTCPServer: @unchecked Sendable {
    private let listener: NWListener
    let port: UInt16

    init() async throws {
        let queue = DispatchQueue(label: "sharekeeper.tests.loopback")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.newConnectionHandler = { connection in
                connection.cancel()
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume, let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    }
                case let .failed(error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
    }
}

// MARK: - Helper Factory

nonisolated private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareKeeperTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

nonisolated private func makeEngineHarness(
    tempDir: URL,
    keychain: InMemoryKeychainStore = InMemoryKeychainStore(),
    mounter: MockShareMounting = MockShareMounting()
) -> (engine: MountEngine, configStore: ConfigStore, keychain: InMemoryKeychainStore, mounter: MockShareMounting) {
    let configStore = ConfigStore(applicationSupportDirectory: tempDir)
    let engine = MountEngine(
        configStore: configStore,
        keychain: keychain,
        mounter: mounter,
        networkMonitor: NetworkMonitor(),
        notificationManager: MockNotificationManager()
    )
    return (engine, configStore, keychain, mounter)
}

// MARK: - Active Mount Detection & Inspection Tests

struct ActiveMountInspectionTests {
    @Test func excludesLocalAndUnsupportedMounts() {
        let localSMB = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/LocalDisk"),
            remountURL: URL(string: "smb://nas.local/Media"),
            mountFromLocation: "//nas.local/Media",
            volumeTypeName: "smbfs",
            volumeName: "LocalDisk",
            isLocal: true
        )
        let afpMount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/TimeMachine"),
            remountURL: URL(string: "afp://nas.local/TimeMachine"),
            mountFromLocation: "afp://nas.local/TimeMachine",
            volumeTypeName: "afpfs",
            volumeName: "TimeMachine",
            isLocal: false
        )
        // FUSE/SSHFS often reports `user@host:/path` in mountFromLocation which must not falsely match NFS.
        let sshfsMount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/SSHFS"),
            remountURL: nil,
            mountFromLocation: "alice@server.example.com:/home/alice",
            volumeTypeName: "macfuse",
            volumeName: "SSHFS",
            isLocal: false
        )
        let validSMB = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media"),
            remountURL: URL(string: "smb://alice@nas.local/Media"),
            mountFromLocation: "//alice@nas.local/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )

        let candidates = ActiveMountInspector.inspect(
            volumes: [localSMB, afpMount, sshfsMount, validSMB],
            existingShares: [],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )

        #expect(candidates.count == 1)
        #expect(candidates.first?.mountPoint.path == "/Volumes/Media")
        #expect(candidates.first?.detectedProtocol == .smb)
        #expect(candidates.first?.isAdoptable == true)
    }

    @Test func parsesSupportedProtocolsAndConnectionDetails() {
        let smbUNC = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Project Docs"),
            remountURL: nil,
            mountFromLocation: "//alice@192.168.1.50:1445/Project%20Docs",
            volumeTypeName: "smbfs",
            volumeName: "Project Docs",
            isLocal: false
        )
        let smbGuest = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Public"),
            remountURL: URL(string: "smb://GUEST:@nas.local/Public"),
            mountFromLocation: "//GUEST:@nas.local/Public",
            volumeTypeName: "smbfs",
            volumeName: "Public",
            isLocal: false
        )
        let nfsIPv6 = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Backups"),
            remountURL: nil,
            mountFromLocation: "[fd00::1]:/srv/backups",
            volumeTypeName: "nfs",
            volumeName: "Backups",
            isLocal: false
        )
        let ftpAnonymous = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Pub"),
            remountURL: URL(string: "ftp://anonymous@ftp.example.com:2121/pub/releases"),
            mountFromLocation: nil,
            volumeTypeName: "ftp",
            volumeName: "Pub",
            isLocal: false
        )
        let webdavHTTPS = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Nextcloud"),
            remountURL: URL(string: "https://bob@cloud.example.com:8443/remote.php/dav/files/bob"),
            mountFromLocation: nil,
            volumeTypeName: "webdav",
            volumeName: "Nextcloud",
            isLocal: false
        )

        let candidates = ActiveMountInspector.inspect(
            volumes: [smbUNC, smbGuest, nfsIPv6, ftpAnonymous, webdavHTTPS],
            existingShares: [],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )

        #expect(candidates.count == 5)

        let smbCandidate = candidates.first { $0.mountPoint.path == "/Volumes/Project Docs" }
        #expect(smbCandidate?.suggestedConfig?.protocolType == .smb)
        #expect(smbCandidate?.suggestedConfig?.host == "192.168.1.50")
        #expect(smbCandidate?.suggestedConfig?.portOverride == 1445)
        #expect(smbCandidate?.suggestedConfig?.sharePath == "Project Docs")
        #expect(smbCandidate?.suggestedConfig?.username == "alice")
        #expect(smbCandidate?.suggestedConfig?.isGuestOrAnonymous == false)

        let guestCandidate = candidates.first { $0.mountPoint.path == "/Volumes/Public" }
        #expect(guestCandidate?.suggestedConfig?.isGuestOrAnonymous == true)
        #expect(guestCandidate?.suggestedConfig?.username == "")

        let nfsCandidate = candidates.first { $0.mountPoint.path == "/Volumes/Backups" }
        #expect(nfsCandidate?.suggestedConfig?.protocolType == .nfs)
        #expect(nfsCandidate?.suggestedConfig?.host == "[fd00::1]")
        #expect(nfsCandidate?.suggestedConfig?.sharePath == "srv/backups")
        #expect(nfsCandidate?.suggestedConfig?.isGuestOrAnonymous == true)

        let ftpCandidate = candidates.first { $0.mountPoint.path == "/Volumes/Pub" }
        #expect(ftpCandidate?.suggestedConfig?.protocolType == .ftp)
        #expect(ftpCandidate?.suggestedConfig?.portOverride == 2121)
        #expect(ftpCandidate?.suggestedConfig?.sharePath == "pub/releases")
        #expect(ftpCandidate?.suggestedConfig?.isGuestOrAnonymous == true)

        let davCandidate = candidates.first { $0.mountPoint.path == "/Volumes/Nextcloud" }
        #expect(davCandidate?.suggestedConfig?.protocolType == .webdavs)
        #expect(davCandidate?.suggestedConfig?.portOverride == 8443)
        #expect(davCandidate?.suggestedConfig?.sharePath == "remote.php/dav/files/bob")
        #expect(davCandidate?.suggestedConfig?.username == "bob")
        #expect(davCandidate?.suggestedConfig?.isGuestOrAnonymous == false)
        #expect(davCandidate?.usesAppleIDAuth == false)
    }

    @Test func clearsInternalAppleIDPrincipalAndFlagsAppleIDAuth() {
        let appleIDUNC = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/MacStudio"),
            remountURL: URL(string: "smb://com.apple.idms.appleid.prd.000899-10-da1c5753-eb16-42f2-9d65-9ca12c12d868@studio.local/MacStudio"),
            mountFromLocation: "//com.apple.idms.appleid.prd.000899-10-da1c5753-eb16-42f2-9d65-9ca12c12d868@studio.local/MacStudio",
            volumeTypeName: "smbfs",
            volumeName: "MacStudio",
            isLocal: false
        )
        let appleIDMountFromOnly = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Shared"),
            remountURL: nil,
            mountFromLocation: "//COM.APPLE.IDMS.APPLEID.PRD.001122-33@mini.local/Shared",
            volumeTypeName: "smbfs",
            volumeName: "Shared",
            isLocal: false
        )

        let candidates = ActiveMountInspector.inspect(
            volumes: [appleIDUNC, appleIDMountFromOnly],
            existingShares: [],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )

        #expect(candidates.count == 2)
        for candidate in candidates {
            #expect(candidate.isAdoptable == true)
            #expect(candidate.usesAppleIDAuth == true)
            #expect(candidate.suggestedConfig?.username == "")
            #expect(candidate.suggestedConfig?.isGuestOrAnonymous == false)
        }
    }

    @Test func explainsIneligibleIncompleteAndDuplicateMounts() {
        let existing = ShareConfig(
            displayName: "Existing Media",
            protocolType: .smb,
            host: "nas",
            sharePath: "Media",
            username: "alice"
        )
        let existingServerRoot = ShareConfig(
            displayName: "NAS Root",
            protocolType: .smb,
            host: "other-nas.local",
            sharePath: ""
        )

        let duplicateViaLocalAlias = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media"),
            remountURL: URL(string: "smb://nas.local/Media"),
            mountFromLocation: "//nas.local/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )
        let namedShareUnderServerRoot = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Backups"),
            remountURL: URL(string: "smb://other-nas.local/Backups"),
            mountFromLocation: "//other-nas.local/Backups",
            volumeTypeName: "smbfs",
            volumeName: "Backups",
            isLocal: false
        )
        let indeterminateWebDAV = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/WebDAV"),
            remountURL: nil,
            mountFromLocation: nil,
            volumeTypeName: "webdav",
            volumeName: "WebDAV",
            isLocal: false
        )
        let missingHostSMB = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/NoHost"),
            remountURL: nil,
            mountFromLocation: nil,
            volumeTypeName: "smbfs",
            volumeName: "NoHost",
            isLocal: false
        )
        let missingPathNFS = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/EmptyNFS"),
            remountURL: URL(string: "nfs://files.local/"),
            mountFromLocation: nil,
            volumeTypeName: "nfs",
            volumeName: "EmptyNFS",
            isLocal: false
        )

        let candidates = ActiveMountInspector.inspect(
            volumes: [
                duplicateViaLocalAlias,
                namedShareUnderServerRoot,
                indeterminateWebDAV,
                missingHostSMB,
                missingPathNFS
            ],
            existingShares: [existing, existingServerRoot],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )

        let dup = candidates.first { $0.mountPoint.path == "/Volumes/Media" }
        #expect(dup?.isAdoptable == false)
        #expect(dup?.ineligibilityReason == .alreadyConfigured(existingDisplayName: "Existing Media"))

        let serverRootChild = candidates.first { $0.mountPoint.path == "/Volumes/Backups" }
        #expect(serverRootChild?.isAdoptable == true)

        let dav = candidates.first { $0.mountPoint.path == "/Volumes/WebDAV" }
        #expect(dav?.isAdoptable == false)
        #expect(dav?.ineligibilityReason == .missingProtocolDetails)
        #expect(dav?.ineligibilityReason?.message.isEmpty == false)

        let noHost = candidates.first { $0.mountPoint.path == "/Volumes/NoHost" }
        #expect(noHost?.isAdoptable == false)
        #expect(noHost?.ineligibilityReason == .missingHost)

        let emptyNFS = candidates.first { $0.mountPoint.path == "/Volumes/EmptyNFS" }
        #expect(emptyNFS?.isAdoptable == false)
        #expect(emptyNFS?.ineligibilityReason == .missingRequiredPath(protocolType: .nfs))
    }
}

// MARK: - MountEngine Adoption, Credentials, Persistence, and Reconnect Tests

struct MountEngineAdoptionTests {
    @Test func adoptActiveMountSavesAndReconnectsWithoutInterruptingActiveMount() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let activeVolume = MountedVolumeInfo(
            url: mountPoint,
            remountURL: URL(string: "smb://127.0.0.1:\(server.port)/Media"),
            mountFromLocation: "//alice@127.0.0.1:\(server.port)/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )

        let (engine, configStore, keychain, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.setVolumes([activeVolume])

        let discovered = await engine.discoverActiveMountCandidates()
        #expect(discovered.count == 1)
        let candidate = try #require(discovered.first)
        #expect(candidate.isAdoptable == true)

        let config = try #require(candidate.suggestedConfig)
        #expect(config.portOverride == server.port)
        #expect(config.username == "alice")

        let result = await engine.adoptShare(config, password: "secret-password", adoptedMountPoint: mountPoint)
        #expect(result == .success)

        // Adoption must NOT mount or unmount the already-active share.
        #expect(mounter.recordedMountCalls().isEmpty)
        #expect(mounter.recordedUnmountCalls().isEmpty)

        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.shares == [config])
        #expect(snapshot.statuses[config.id] == .connected(mountPoint: mountPoint))

        let persistedShares = try await configStore.loadShares()
        #expect(persistedShares == [config])
        #expect(keychain.storedPassword(for: config.id) == "secret-password")

        // Once adopted, an unexpected unmount triggers automatic reconnection using stored credentials.
        mounter.setVolumes([])
        mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await engine.handleWorkspaceUnmount(at: mountPoint)

        let mountCalls = mounter.recordedMountCalls()
        #expect(mountCalls.count == 1)
        #expect(mountCalls.first?.url == config.mountURL)
        #expect(mountCalls.first?.username == "alice")
        #expect(mountCalls.first?.password == "secret-password")
        #expect(mountCalls.first?.isGuest == false)

        let reconnectedSnapshot = await engine.currentSnapshot()
        #expect(reconnectedSnapshot.statuses[config.id] == .connected(mountPoint: mountPoint))
    }

    @Test func adoptWhenMountDisappearsSavesAndReconcilesAsRegularShare() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/DroppedShare")
        let (engine, configStore, keychain, mounter) = makeEngineHarness(tempDir: tempDir)
        // Mount disappeared before Save was clicked.
        mounter.setVolumes([])
        mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        let share = ShareConfig(
            displayName: "DroppedShare",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePath: "DroppedShare",
            username: "alice",
            isGuestOrAnonymous: false
        )

        let stillActive = await engine.isMountStillActive(at: mountPoint, protocolType: .smb)
        #expect(stillActive == false)

        let result = await engine.adoptShare(share, password: "pw", adoptedMountPoint: mountPoint)
        #expect(result == .success)

        let persisted = try await configStore.loadShares()
        #expect(persisted == [share])
        #expect(keychain.storedPassword(for: share.id) == "pw")

        // Should reconnect automatically via regular reconciliation because the mount was gone.
        let mountCalls = mounter.recordedMountCalls()
        #expect(mountCalls.count == 1)
        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.statuses[share.id] == .connected(mountPoint: mountPoint))
    }

    @Test func adoptRequiresPasswordUnlessGuestAndHandlesGuestCleanly() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (engine, configStore, keychain, mounter) = makeEngineHarness(tempDir: tempDir)
        let smbMount = URL(fileURLWithPath: "/Volumes/Docs")
        let nfsMount = URL(fileURLWithPath: "/Volumes/Exports")
        mounter.setVolumes([
            MountedVolumeInfo(
                url: smbMount,
                remountURL: URL(string: "smb://nas.local/Docs"),
                mountFromLocation: "//nas.local/Docs",
                volumeTypeName: "smbfs",
                volumeName: "Docs",
                isLocal: false
            ),
            MountedVolumeInfo(
                url: nfsMount,
                remountURL: URL(string: "nfs://nas.local/exports/shared"),
                mountFromLocation: "nas.local:/exports/shared",
                volumeTypeName: "nfs",
                volumeName: "Exports",
                isLocal: false
            )
        ])

        let authShare = ShareConfig(
            displayName: "Docs",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Docs",
            username: "alice",
            isGuestOrAnonymous: false
        )

        let missingPassResult = await engine.adoptShare(authShare, password: "", adoptedMountPoint: smbMount)
        #expect(missingPassResult == .passwordRequired)
        #expect(try await configStore.loadShares().isEmpty)
        #expect(keychain.storedPassword(for: authShare.id) == nil)

        let guestNFS = ShareConfig(
            displayName: "Exports",
            protocolType: .nfs,
            host: "nas.local",
            sharePath: "exports/shared",
            username: "",
            isGuestOrAnonymous: true
        )

        let nfsResult = await engine.adoptShare(guestNFS, password: nil, adoptedMountPoint: nfsMount)
        #expect(nfsResult == .success)
        #expect(try await configStore.loadShares() == [guestNFS])
        #expect(keychain.storedPassword(for: guestNFS.id) == nil)
    }

    @Test func adoptRejectsDuplicatesAndRollsBackKeychainOnPersistenceFailure() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = InMemoryKeychainStore()
        let mounter = MockShareMounting()
        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        mounter.setVolumes([
            MountedVolumeInfo(
                url: mountPoint,
                remountURL: URL(string: "smb://nas.local/Media"),
                mountFromLocation: "//nas.local/Media",
                volumeTypeName: "smbfs",
                volumeName: "Media",
                isLocal: false
            )
        ])

        let (engine, _, _, _) = makeEngineHarness(tempDir: tempDir, keychain: keychain, mounter: mounter)
        let first = ShareConfig(
            displayName: "Media",
            protocolType: .smb,
            host: "nas.local",
            sharePath: "Media",
            username: "alice"
        )
        #expect(await engine.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint) == .success)

        let duplicateAlias = ShareConfig(
            displayName: "Media Copy",
            protocolType: .smb,
            host: "nas",
            sharePath: "Media",
            username: "alice"
        )
        let duplicateResult = await engine.adoptShare(duplicateAlias, password: "pw", adoptedMountPoint: mountPoint)
        #expect(duplicateResult == .duplicate(existingDisplayName: "Media"))

        // Keychain failure blocks persistence.
        let failingKeychain = InMemoryKeychainStore()
        failingKeychain.setFailOnSave(true)
        let dir2 = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let (engine2, store2, _, _) = makeEngineHarness(tempDir: dir2, keychain: failingKeychain, mounter: mounter)
        let credFailure = await engine2.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint)
        if case .credentialFailure = credFailure {
            // Expected
        } else {
            Issue.record("Expected credentialFailure, got \(credFailure)")
        }
        #expect(try await store2.loadShares().isEmpty)

        // Persistence failure rolls back Keychain write.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("block".utf8).write(to: blockingFile)
        let rollbackKeychain = InMemoryKeychainStore()
        let (engine3, _, _, _) = makeEngineHarness(tempDir: blockingFile, keychain: rollbackKeychain, mounter: mounter)
        let persistFailure = await engine3.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint)
        if case .persistenceFailure = persistFailure {
            // Expected
        } else {
            Issue.record("Expected persistenceFailure, got \(persistFailure)")
        }
        #expect(rollbackKeychain.storedPassword(for: first.id) == nil)
    }

    @Test func testConnectionDoesNotRemountActiveMountEvenWhenUnresponsive() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let (engine, _, _, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.setVolumes([
            MountedVolumeInfo(
                url: mountPoint,
                remountURL: URL(string: "smb://127.0.0.1:\(server.port)/Media"),
                mountFromLocation: "//127.0.0.1:\(server.port)/Media",
                volumeTypeName: "smbfs",
                volumeName: "Media",
                isLocal: false
            )
        ])

        let share = ShareConfig(
            displayName: "Media",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePath: "Media",
            username: "alice"
        )

        mounter.setResponsive(true, for: mountPoint)
        let responsiveResult = await engine.testConnection(
            for: share,
            password: "pw",
            trackedMountPointOverride: mountPoint
        )
        #expect(responsiveResult.success == true)
        #expect(mounter.recordedMountCalls().isEmpty)

        mounter.setResponsive(false, for: mountPoint)
        let staleResult = await engine.testConnection(
            for: share,
            password: "pw",
            trackedMountPointOverride: mountPoint
        )
        #expect(staleResult.success == false)
        #expect(mounter.recordedMountCalls().isEmpty)
    }

    @Test func appViewModelExposesActiveMountDiscoveryAndAdoptionState() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mountPoint = URL(fileURLWithPath: "/Volumes/WebDAVFiles")
        let (engine, _, keychain, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.setVolumes([
            MountedVolumeInfo(
                url: mountPoint,
                remountURL: URL(string: "http://dav.local:8080/remote.php/dav"),
                mountFromLocation: nil,
                volumeTypeName: "webdav",
                volumeName: "WebDAVFiles",
                isLocal: false
            )
        ])

        let viewModel = await MainActor.run { AppViewModel(engine: engine) }
        let candidates = await viewModel.discoverActiveMountCandidates()
        #expect(candidates.count == 1)

        let candidate = try #require(candidates.first)
        let config = try #require(candidate.suggestedConfig)
        #expect(config.protocolType == .webdav)
        #expect(config.portOverride == 8080)
        #expect(config.isGuestOrAnonymous == false)

        let activeBefore = await viewModel.isMountStillActive(at: mountPoint, protocolType: .webdav)
        #expect(activeBefore == true)

        let result = await viewModel.adoptShare(config, password: "dav-secret", adoptedMountPoint: mountPoint)
        #expect(result == .success)
        #expect(keychain.storedPassword(for: config.id) == "dav-secret")
        #expect(mounter.recordedMountCalls().isEmpty)

        // Subsequent discovery marks the newly adopted share as already configured.
        let postAdoptionCandidates = await viewModel.discoverActiveMountCandidates()
        #expect(postAdoptionCandidates.first?.isAdoptable == false)
        #expect(postAdoptionCandidates.first?.ineligibilityReason == .alreadyConfigured(existingDisplayName: "WebDAVFiles"))

        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.shares == [config])
        #expect(snapshot.statuses[config.id] == .connected(mountPoint: mountPoint))
    }
}
