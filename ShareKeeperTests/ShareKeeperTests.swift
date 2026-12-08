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
        var perPathResults: [String: (status: Int32, mountPoints: [URL])] = [:]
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

    func configureMountResult(status: Int32, mountPoints: [URL], forSharePath sharePath: String) {
        let key = ShareConfig.pathKey(for: sharePath)
        lock.withLock { state in
            state.perPathResults[key] = (status: status, mountPoints: mountPoints)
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

    nonisolated func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        delegate.matchingVolume(
            for: share,
            sharePath: sharePath,
            trackedMountPoint: trackedMountPoint,
            among: volumes
        )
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
            let pathKey = ShareConfig.pathKey(for: url.path)
            let resolved = state.perPathResults[pathKey]
                ?? (status: state.mountStatus, mountPoints: state.mountedPointsOnMount)

            if resolved.status == 0 {
                for mountPoint in resolved.mountPoints {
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
            return MountAttemptOutcome(status: resolved.status, mountPoints: resolved.mountPoints)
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
// MARK: - Multi-Path Share & Submount Tests

struct MultiPathShareTests {
    @Test func shareConfigDecodesLegacySharePathAndMultiPathArray() throws {
        let legacyJSON = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "displayName": "Legacy",
            "protocolType": "smb",
            "host": "nas.local",
            "sharePath": "route/media",
            "username": "alice",
            "isGuestOrAnonymous": false
        }
        """
        let legacyDecoded = try JSONDecoder().decode(ShareConfig.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.sharePaths == ["route/media"])
        #expect(legacyDecoded.sharePath == "route/media")
        #expect(legacyDecoded.mountURLs.map(\.absoluteString) == ["smb://nas.local/route/media"])

        let multiShare = ShareConfig(
            displayName: "Media & Music",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: [" /route/media/ ", "route/music", "ROUTE/MEDIA"],
            username: "alice"
        )
        #expect(multiShare.hasDuplicateSharePaths == true)
        #expect(multiShare.normalizedSharePaths == ["route/media", "route/music"])
        #expect(multiShare.destinationKeys == [
            "smb|nas.local|445|route/media",
            "smb|nas.local|445|route/music"
        ])
        #expect(multiShare.mountURLs.map(\.absoluteString) == [
            "smb://nas.local/route/media",
            "smb://nas.local/route/music"
        ])

        let encoded = try JSONEncoder().encode(multiShare)
        let roundTripped = try JSONDecoder().decode(ShareConfig.self, from: encoded)
        #expect(roundTripped.sharePaths == multiShare.sharePaths)
        #expect(roundTripped.mountURLs == multiShare.mountURLs)
    }

    @Test func activeMountInspectorDistinguishesMultipleSubpathsOnSameHost() {
        let mediaSubmount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/media"),
            // Simulate macOS truncating remountURL to the share root while keeping subpath in mountFromLocation.
            remountURL: URL(string: "smb://alice@nas.local/route"),
            mountFromLocation: "//alice@nas.local/route/media",
            volumeTypeName: "smbfs",
            volumeName: "media",
            isLocal: false
        )
        let musicSubmount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/music"),
            remountURL: URL(string: "smb://alice@nas.local/route"),
            mountFromLocation: "//alice@nas.local/route/music",
            volumeTypeName: "smbfs",
            volumeName: "music",
            isLocal: false
        )
        let backupsSubmount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/backups"),
            remountURL: URL(string: "smb://alice@nas.local/route/backups"),
            mountFromLocation: "//alice@nas.local/route/backups",
            volumeTypeName: "smbfs",
            volumeName: "backups",
            isLocal: false
        )

        let existingMulti = ShareConfig(
            displayName: "NAS",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["route/media", "route/music"],
            username: "alice"
        )

        let freshCandidates = ActiveMountInspector.inspect(
            volumes: [mediaSubmount, musicSubmount, backupsSubmount],
            existingShares: [],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )
        #expect(freshCandidates.count == 3)
        #expect(freshCandidates.allSatisfy { $0.isAdoptable })
        #expect(freshCandidates.first { $0.mountPoint.path == "/Volumes/media" }?.suggestedConfig?.sharePath == "route/media")
        #expect(freshCandidates.first { $0.mountPoint.path == "/Volumes/music" }?.suggestedConfig?.sharePath == "route/music")
        #expect(freshCandidates.first { $0.mountPoint.path == "/Volumes/backups" }?.suggestedConfig?.sharePath == "route/backups")

        let partialExistingCandidates = ActiveMountInspector.inspect(
            volumes: [mediaSubmount, musicSubmount, backupsSubmount],
            existingShares: [existingMulti],
            trackedMountPoints: [:],
            mounter: NetFSMounter()
        )
        #expect(partialExistingCandidates.first { $0.mountPoint.path == "/Volumes/media" }?.ineligibilityReason == .alreadyConfigured(existingDisplayName: "NAS"))
        #expect(partialExistingCandidates.first { $0.mountPoint.path == "/Volumes/music" }?.ineligibilityReason == .alreadyConfigured(existingDisplayName: "NAS"))
        #expect(partialExistingCandidates.first { $0.mountPoint.path == "/Volumes/backups" }?.isAdoptable == true)
    }

    @Test func netFSMounterMatchesNestedSubpathsWithoutTerminalSegmentCollisions() {
        let mounter = NetFSMounter()
        let route1Media = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/media"),
            remountURL: URL(string: "smb://nas.local/route1/media"),
            mountFromLocation: "//nas.local/route1/media",
            volumeTypeName: "smbfs",
            volumeName: "media",
            isLocal: false
        )
        let route2Media = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/media-1"),
            remountURL: URL(string: "smb://nas.local/route2/media"),
            mountFromLocation: "//nas.local/route2/media",
            volumeTypeName: "smbfs",
            volumeName: "media",
            isLocal: false
        )
        let truncatedMusic = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/music"),
            remountURL: URL(string: "smb://nas.local/route1"),
            mountFromLocation: "//nas.local/route1",
            volumeTypeName: "smbfs",
            volumeName: "music",
            isLocal: false
        )

        let share = ShareConfig(
            displayName: "Multi",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["route1/media", "route2/media", "route1/music"]
        )

        let volumes = [route1Media, route2Media, truncatedMusic]
        #expect(mounter.matchingVolume(for: share, sharePath: "route1/media", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/media")
        #expect(mounter.matchingVolume(for: share, sharePath: "route2/media", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/media-1")
        #expect(mounter.matchingVolume(for: share, sharePath: "route1/music", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/music")
        #expect(mounter.matchingVolume(for: share, sharePath: "route2/music", trackedMountPoint: nil, among: volumes) == nil)
    }

    @Test func mountEngineMountsRecoversEditsAndUnmountsMultiPathShare() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mediaMount = URL(fileURLWithPath: "/Volumes/media")
        let musicMount = URL(fileURLWithPath: "/Volumes/music")
        let backupsMount = URL(fileURLWithPath: "/Volumes/backups")

        let (engine, _, _, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.configureMountResult(status: 0, mountPoints: [mediaMount], forSharePath: "route/media")
        mounter.configureMountResult(status: 0, mountPoints: [musicMount], forSharePath: "route/music")
        mounter.configureMountResult(status: 0, mountPoints: [backupsMount], forSharePath: "route/backups")

        let share = ShareConfig(
            displayName: "NAS",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePaths: ["route/media", "route/music"],
            username: "alice"
        )

        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)

        let initialCalls = mounter.recordedMountCalls()
        #expect(initialCalls.count == 2)
        #expect(initialCalls.map(\.url.path) == ["/route/media", "/route/music"])

        let snapshot1 = await engine.currentSnapshot()
        #expect(snapshot1.statuses[share.id] == .connected(mountPoint: mediaMount))
        #expect(snapshot1.connectedMountPoints[share.id] == [mediaMount, musicMount])

        // Unexpected unmount of ONLY /Volumes/music must remount only route/music.
        let currentVolumes = await mounter.discoverMountedNetworkVolumes()
        mounter.setVolumes(currentVolumes.filter { $0.url.standardizedFileURL != musicMount })
        await engine.handleWorkspaceUnmount(at: musicMount)

        let afterRecoveryCalls = mounter.recordedMountCalls()
        #expect(afterRecoveryCalls.count == 3)
        #expect(afterRecoveryCalls.last?.url.path == "/route/music")

        // Editing paths to replace route/music with route/backups unmounts only /Volumes/music
        // and keeps /Volumes/media mounted without remounting it.
        var editedShare = share
        editedShare.sharePaths = ["route/media", "route/backups"]
        #expect(await engine.addOrUpdateShare(editedShare, password: nil) == .success)

        #expect(mounter.recordedUnmountCalls() == [musicMount])
        let afterEditCalls = mounter.recordedMountCalls()
        #expect(afterEditCalls.count == 4)
        #expect(afterEditCalls.last?.url.path == "/route/backups")

        let snapshot2 = await engine.currentSnapshot()
        #expect(snapshot2.connectedMountPoints[share.id] == [mediaMount, backupsMount])

        // Unmounting the multi-path share unmounts all active mount points.
        await engine.unmountShare(id: share.id)
        let unmounted = mounter.recordedUnmountCalls()
        #expect(unmounted.contains(mediaMount))
        #expect(unmounted.contains(backupsMount))
        let snapshot3 = await engine.currentSnapshot()
        #expect(snapshot3.statuses[share.id] == .disconnected(lastError: nil))
        #expect(snapshot3.connectedMountPoints[share.id] == nil)
    }

    @Test func adoptMultiPathShareAdoptsAllAlreadyMountedPathsAndTestsCleanly() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mediaMount = URL(fileURLWithPath: "/Volumes/media")
        let musicMount = URL(fileURLWithPath: "/Volumes/music")
        let (engine, _, _, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.setVolumes([
            MountedVolumeInfo(
                url: mediaMount,
                remountURL: URL(string: "smb://127.0.0.1:\(server.port)/route/media"),
                mountFromLocation: "//alice@127.0.0.1:\(server.port)/route/media",
                volumeTypeName: "smbfs",
                volumeName: "media",
                isLocal: false
            ),
            MountedVolumeInfo(
                url: musicMount,
                remountURL: URL(string: "smb://127.0.0.1:\(server.port)/route/music"),
                mountFromLocation: "//alice@127.0.0.1:\(server.port)/route/music",
                volumeTypeName: "smbfs",
                volumeName: "music",
                isLocal: false
            )
        ])

        let share = ShareConfig(
            displayName: "NAS",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePaths: ["route/media", "route/music"],
            username: "alice"
        )

        let adoptResult = await engine.adoptShare(share, password: "pw", adoptedMountPoint: mediaMount)
        #expect(adoptResult == .success)
        #expect(mounter.recordedMountCalls().isEmpty)

        let snapshot = await engine.currentSnapshot()
        #expect(snapshot.statuses[share.id] == .connected(mountPoint: mediaMount))
        #expect(snapshot.connectedMountPoints[share.id] == [mediaMount, musicMount])

        let testResult = await engine.testConnection(for: share, password: "pw", trackedMountPointOverride: mediaMount)
        #expect(testResult.success == true)
        #expect(mounter.recordedMountCalls().isEmpty)
    }
}

// MARK: - Per-Share Reconnect Controls

struct RetryPolicyConfigurationTests {
    @Test func clampsDelaysAndAttemptsAndComputesSchedules() {
        let standard = ShareRetryPolicy.default
        #expect(standard.mode == .standard)
        #expect((1...6).map { Int(standard.delay(forAttempt: $0)) } == [5, 15, 30, 60, 60, 60])

        let exponential = ShareRetryPolicy(mode: .exponential, initialDelaySeconds: 2, maxDelaySeconds: 20)
        #expect((1...6).map { Int(exponential.delay(forAttempt: $0)) } == [2, 4, 8, 16, 20, 20])

        let fixed = ShareRetryPolicy(mode: .fixed, fixedIntervalSeconds: 12)
        #expect(fixed.delay(forAttempt: 1) == 12)
        #expect(fixed.delay(forAttempt: 9) == 12)

        let clamped = ShareRetryPolicy(
            mode: .exponential,
            initialDelaySeconds: 0,
            maxDelaySeconds: 99_999,
            fixedIntervalSeconds: -5,
            maxAttempts: 1_000
        )
        #expect(clamped.initialDelaySeconds == 1)
        #expect(clamped.maxDelaySeconds == 3_600)
        #expect(clamped.fixedIntervalSeconds == 1)
        #expect(clamped.maxAttempts == 99)

        let inverted = ShareRetryPolicy(mode: .exponential, initialDelaySeconds: 30, maxDelaySeconds: 10)
        #expect(inverted.maxDelaySeconds == 30)
    }

    @Test func summariesDescribeModeAndAttemptLimit() {
        #expect(ShareRetryPolicy.default.summaryDescription.contains("5s"))
        #expect(
            ShareRetryPolicy(mode: .fixed, fixedIntervalSeconds: 45, maxAttempts: 2)
                .summaryDescription
                .contains("45s")
        )
        #expect(ShareRetryPolicy(maxAttempts: 2).summaryDescription.contains("2 retries"))
        #expect(
            ShareRetryPolicy(mode: .exponential, initialDelaySeconds: 5, maxDelaySeconds: 40)
                .summaryDescription
                .contains("40s")
        )
    }

    @Test func decodesLegacyPoliciesAndRoundTripsShareFields() throws {
        let legacy = try JSONDecoder().decode(ShareRetryPolicy.self, from: Data("{}".utf8))
        #expect(legacy == .default)

        let custom = ShareRetryPolicy(
            mode: .exponential,
            initialDelaySeconds: 3,
            maxDelaySeconds: 90,
            fixedIntervalSeconds: 12,
            maxAttempts: 7
        )
        let encodedPolicy = try JSONEncoder().encode(custom)
        #expect(try JSONDecoder().decode(ShareRetryPolicy.self, from: encodedPolicy) == custom)

        let share = ShareConfig(
            displayName: "Paused",
            host: "nas.local",
            sharePath: "Media",
            isAutoReconnectPaused: true,
            retryPolicy: custom
        )
        let roundTripped = try JSONDecoder().decode(
            ShareConfig.self,
            from: JSONEncoder().encode(share)
        )
        #expect(roundTripped.isAutoReconnectPaused)
        #expect(roundTripped.retryPolicy == custom)
    }
}

struct RetrySchedulerControlTests {
    @Test func exhaustionFollowsPolicyAndResetClearsAllState() async {
        let scheduler = RetryScheduler()
        let shareID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let policy = ShareRetryPolicy(mode: .fixed, fixedIntervalSeconds: 10, maxAttempts: 2)

        let first = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(first.attempt == 1)
        #expect(first.delay == 10)
        #expect(first.nextRetryDate == now.addingTimeInterval(10))
        #expect(first.isExhausted == false)
        #expect(await scheduler.shouldWait(for: shareID, now: now))
        #expect(await scheduler.shouldWait(for: shareID, now: now.addingTimeInterval(10)) == false)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now))

        let second = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(second.attempt == 2)
        #expect(second.isExhausted == false)

        let third = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(third.isExhausted)
        #expect(third.delay == nil)
        #expect(third.nextRetryDate == nil)
        #expect(await scheduler.state(for: shareID)?.isExhausted == true)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now))

        await scheduler.clearNextRetryDate(for: shareID)
        #expect(await scheduler.state(for: shareID)?.nextRetryDate == nil)
        #expect(await scheduler.state(for: shareID)?.isExhausted == true)

        await scheduler.reset(for: shareID)
        #expect(await scheduler.state(for: shareID) == nil)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now) == false)
    }
}

struct ReconnectControlEngineTests {
    @Test func pausedShareSkipsAutomaticReconnectButManualActionsStillMount() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/PausedShare")
        let (engine, configStore, _, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        let share = ShareConfig(
            displayName: "PausedShare",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePath: "PausedShare",
            username: "alice",
            isAutoReconnectPaused: true
        )

        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)
        #expect(mounter.recordedMountCalls().isEmpty)
        #expect(await engine.currentSnapshot().statuses[share.id] == .notMounted)

        // Explicit Mount All is a user action and should mount a paused share
        // without changing the saved pause preference.
        await engine.mountAll()
        #expect(mounter.recordedMountCalls().count == 1)
        #expect(await engine.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(try await configStore.loadShares().first?.isAutoReconnectPaused == true)

        // Pause is persisted and an unexpected unmount does not auto-reconnect.
        await engine.setAutoReconnectPaused(true, for: share.id)
        mounter.setVolumes([])
        await engine.handleWorkspaceUnmount(at: mountPoint)
        #expect(mounter.recordedMountCalls().count == 1)
        #expect(await engine.currentSnapshot().statuses[share.id] == .disconnected(lastError: "Dropped by macOS"))

        // Retry Immediately bypasses the pause.
        await engine.retryShareNow(id: share.id)
        #expect(mounter.recordedMountCalls().count == 2)
        #expect(await engine.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))

        // Resuming automatic reconnect clears the manual-unmount guard and mounts.
        await engine.unmountShare(id: share.id)
        #expect(await engine.currentSnapshot().statuses[share.id] == .disconnected(lastError: nil))
        await engine.setAutoReconnectPaused(false, for: share.id)
        #expect(mounter.recordedMountCalls().count == 3)
        #expect(try await configStore.loadShares().first?.isAutoReconnectPaused == false)
    }

    @Test func retryLimitExhaustsAutomaticRetriesUntilManualRetry() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try await LoopbackTCPServer()
        defer { server.stop() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Limited")
        let (engine, _, _, mounter) = makeEngineHarness(tempDir: tempDir)
        mounter.configureMountResult(status: -1, mountPoints: [])

        let share = ShareConfig(
            displayName: "Limited",
            protocolType: .smb,
            host: "127.0.0.1",
            portOverride: server.port,
            sharePath: "Limited",
            username: "alice",
            retryPolicy: ShareRetryPolicy(mode: .fixed, fixedIntervalSeconds: 60, maxAttempts: 1)
        )

        #expect(await engine.addOrUpdateShare(share, password: "pw") == .success)
        #expect(await engine.currentSnapshot().retryStates[share.id]?.attempt == 1)
        #expect(await engine.currentSnapshot().retryStates[share.id]?.isExhausted == false)

        // Force the next automatic attempt immediately rather than waiting 60s.
        await engine.performScheduledRetry(for: share.id)
        let exhaustedState = await engine.currentSnapshot().retryStates[share.id]
        #expect(exhaustedState?.attempt == 1)
        #expect(exhaustedState?.isExhausted == true)
        #expect(exhaustedState?.nextRetryDate == nil)

        // Retry Immediately resets the exhausted backoff and succeeds.
        mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await engine.retryShareNow(id: share.id)
        #expect(await engine.currentSnapshot().statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(await engine.currentSnapshot().retryStates[share.id] == nil)
    }
}

struct ReconnectStatusPresentationTests {
    @Test func presentsPauseCountdownAndLimitStates() {
        let pausedShare = ShareConfig(
            displayName: "Media",
            host: "nas.local",
            sharePath: "Media",
            isAutoReconnectPaused: true
        )
        let paused = ShareStatusPresentation(
            share: pausedShare,
            status: .disconnected(lastError: nil),
            mountPoints: [],
            retryState: nil
        )
        #expect(paused.statusText == "Auto-reconnect paused")
        #expect(paused.symbolName == "pause.circle.fill")
        #expect(paused.isRetryAction == false)

        let activeShare = ShareConfig(displayName: "Media", host: "nas.local", sharePath: "Media")
        let now = Date(timeIntervalSince1970: 1_000)
        let retryState = ShareRetryState(
            attempt: 2,
            consecutiveFailures: 2,
            nextRetryDate: now.addingTimeInterval(12),
            isExhausted: false
        )
        let countdown = ShareStatusPresentation(
            share: activeShare,
            status: .unreachable,
            mountPoints: [],
            retryState: retryState,
            now: now
        )
        #expect(countdown.statusText == "Unreachable • Retrying in 12s")
        #expect(countdown.isRetryAction)

        let limitedShare = ShareConfig(
            displayName: "Media",
            host: "nas.local",
            sharePath: "Media",
            retryPolicy: ShareRetryPolicy(maxAttempts: 5)
        )
        let limited = ShareStatusPresentation(
            share: limitedShare,
            status: .unreachable,
            mountPoints: [],
            retryState: retryState,
            now: now
        )
        #expect(limited.statusText == "Unreachable • Retry 2/5 in 12s")

        let exhausted = ShareStatusPresentation(
            share: activeShare,
            status: .error("failed"),
            mountPoints: [],
            retryState: ShareRetryState(
                attempt: 4,
                consecutiveFailures: 4,
                nextRetryDate: nil,
                isExhausted: true
            ),
            now: now
        )
        #expect(exhausted.statusText == "Error — failed • Retry limit reached (4)")
    }
}

