import Foundation
import Testing
@testable import ShareKeeper

struct MountEngineAdoptionTests {
    @Test func adoptActiveMountSavesAndReconnectsWithoutInterruptingActiveMount() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptActiveMount")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let activeVolume = makeMountedVolume(
            mountPoint: mountPoint,
            remountURL: URL(string: "smb://nas.local:1445/Media"),
            mountFromLocation: "//alice@nas.local:1445/Media"
        )

        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.setVolumes([activeVolume])

        let discovered = await harness.engine.discoverActiveMountCandidates()
        #expect(discovered.count == 1)
        let candidate = try #require(discovered.first)
        #expect(candidate.isAdoptable == true)

        let config = try #require(candidate.suggestedConfig)
        #expect(config.portOverride == 1445)
        #expect(config.username == "alice")

        let result = await harness.engine.adoptShare(
            config,
            password: "secret-password",
            adoptedMountPoint: mountPoint
        )
        #expect(result == .success)

        // Adoption must NOT mount or unmount the already-active share.
        #expect(harness.mounter.recordedMountCalls().isEmpty)
        #expect(harness.mounter.recordedUnmountCalls().isEmpty)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares == [config])
        #expect(snapshot.statuses[config.id] == .connected(mountPoint: mountPoint))

        let persistedShares = try await harness.configStore.loadShares()
        #expect(persistedShares == [config])
        #expect(harness.keychain.storedPassword(for: config.id) == "secret-password")

        // Once adopted, an unexpected unmount triggers automatic reconnection using stored credentials.
        harness.mounter.setVolumes([])
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await harness.engine.handleWorkspaceUnmount(at: mountPoint)

        let mountCalls = harness.mounter.recordedMountCalls()
        #expect(mountCalls.count == 1)
        #expect(mountCalls.first?.url == config.mountURL)
        #expect(mountCalls.first?.username == "alice")
        #expect(mountCalls.first?.password == "secret-password")
        #expect(mountCalls.first?.isGuest == false)
        #expect(harness.networkProbe.recordedTCPCheckedHosts() == ["nas.local"])

        let reconnectedSnapshot = await harness.currentSnapshot()
        #expect(reconnectedSnapshot.statuses[config.id] == .connected(mountPoint: mountPoint))
    }

    @Test func adoptWhenMountDisappearsSavesAndReconcilesAsRegularShare() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptMissingMount")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/DroppedShare")
        let harness = makeEngineHarness(tempDir: tempDir)
        // Mount disappeared before Save was clicked.
        harness.mounter.setVolumes([])
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])

        let share = makeTestShare(
            displayName: "DroppedShare",
            protocolType: .smb,
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["DroppedShare"],
            username: "alice",
            isGuestOrAnonymous: false
        )

        let stillActive = await harness.engine.isMountStillActive(at: mountPoint, protocolType: .smb)
        #expect(stillActive == false)

        let result = await harness.engine.adoptShare(share, password: "pw", adoptedMountPoint: mountPoint)
        #expect(result == .success)

        let persisted = try await harness.configStore.loadShares()
        #expect(persisted == [share])
        #expect(harness.keychain.storedPassword(for: share.id) == "pw")

        // Should reconnect automatically via regular reconciliation because the mount was gone.
        let mountCalls = harness.mounter.recordedMountCalls()
        #expect(mountCalls.count == 1)
        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.statuses[share.id] == .connected(mountPoint: mountPoint))
    }

    @Test func adoptRequiresPasswordUnlessGuestAndHandlesGuestCleanly() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptCredentials")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let smbMount = URL(fileURLWithPath: "/Volumes/Docs")
        let nfsMount = URL(fileURLWithPath: "/Volumes/Exports")
        harness.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: smbMount,
                remountURL: URL(string: "smb://nas.local/Docs"),
                mountFromLocation: "//nas.local/Docs",
                volumeTypeName: "smbfs"
            ),
            makeMountedVolume(
                mountPoint: nfsMount,
                remountURL: URL(string: "nfs://nas.local/exports/shared"),
                mountFromLocation: "nas.local:/exports/shared",
                volumeTypeName: "nfs"
            )
        ])

        let authShare = makeTestShare(
            displayName: "Docs",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Docs"],
            username: "alice",
            isGuestOrAnonymous: false
        )

        let missingPassResult = await harness.engine.adoptShare(
            authShare,
            password: "",
            adoptedMountPoint: smbMount
        )
        #expect(missingPassResult == .passwordRequired)
        #expect(try await harness.configStore.loadShares().isEmpty)
        #expect(harness.keychain.storedPassword(for: authShare.id) == nil)

        let guestNFS = makeTestShare(
            displayName: "Exports",
            protocolType: .nfs,
            host: "nas.local",
            sharePaths: ["exports/shared"],
            username: "",
            isGuestOrAnonymous: true
        )

        let nfsResult = await harness.engine.adoptShare(guestNFS, password: nil, adoptedMountPoint: nfsMount)
        #expect(nfsResult == .success)
        #expect(try await harness.configStore.loadShares() == [guestNFS])
        #expect(harness.keychain.storedPassword(for: guestNFS.id) == nil)
    }

    @Test func adoptRejectsDuplicatesAndRollsBackKeychainOnPersistenceFailure() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptRollback")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let volume = makeMountedVolume(
            mountPoint: mountPoint,
            remountURL: URL(string: "smb://nas.local/Media"),
            mountFromLocation: "//nas.local/Media"
        )

        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.setVolumes([volume])

        let first = makeTestShare(
            displayName: "Media",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Media"],
            username: "alice"
        )
        #expect(await harness.engine.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint) == .success)

        let duplicateAlias = makeTestShare(
            displayName: "Media Copy",
            protocolType: .smb,
            host: "nas",
            sharePaths: ["Media"],
            username: "alice"
        )
        let duplicateResult = await harness.engine.adoptShare(
            duplicateAlias,
            password: "pw",
            adoptedMountPoint: mountPoint
        )
        #expect(duplicateResult == .duplicate(existingDisplayName: "Media"))

        // Keychain failure blocks persistence.
        let dir2 = try makeTestTempDirectory(name: "AdoptKeychainFailure")
        defer { dir2.cleanup() }
        let failingKeychain = TestKeychainStore()
        failingKeychain.setFailOnSave(true)
        let harness2 = makeEngineHarness(tempDir: dir2, keychain: failingKeychain, mounter: harness.mounter)
        let credFailure = await harness2.engine.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint)
        if case .credentialFailure = credFailure {
            // Expected
        } else {
            Issue.record("Expected credentialFailure, got \(credFailure)")
        }
        #expect(try await harness2.configStore.loadShares().isEmpty)

        // Persistence failure rolls back Keychain write.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("block".utf8).write(to: blockingFile)
        let rollbackDir = TempTestDirectory(url: blockingFile)
        let harness3 = makeEngineHarness(tempDir: rollbackDir, mounter: harness.mounter)
        let persistFailure = await harness3.engine.adoptShare(first, password: "pw", adoptedMountPoint: mountPoint)
        if case .persistenceFailure = persistFailure {
            // Expected
        } else {
            Issue.record("Expected persistenceFailure, got \(persistFailure)")
        }
        #expect(harness3.keychain.storedPassword(for: first.id) == nil)
    }

    @Test func testConnectionDoesNotRemountActiveMountEvenWhenUnresponsive() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptTestConnection")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: mountPoint,
                remountURL: URL(string: "smb://nas.local:1445/Media"),
                mountFromLocation: "//nas.local:1445/Media"
            )
        ])

        let share = makeTestShare(
            displayName: "Media",
            protocolType: .smb,
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["Media"],
            username: "alice"
        )

        harness.mounter.setResponsive(true, for: mountPoint)
        let responsiveResult = await harness.engine.testConnection(
            for: share,
            password: "pw",
            trackedMountPointOverride: mountPoint
        )
        #expect(responsiveResult.success == true)
        #expect(harness.mounter.recordedMountCalls().isEmpty)

        harness.mounter.setResponsive(false, for: mountPoint)
        let staleResult = await harness.engine.testConnection(
            for: share,
            password: "pw",
            trackedMountPointOverride: mountPoint
        )
        #expect(staleResult.success == false)
        #expect(harness.mounter.recordedMountCalls().isEmpty)
    }

    @Test func appViewModelExposesActiveMountDiscoveryAndAdoptionState() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptViewModel")
        defer { tempDir.cleanup() }

        let mountPoint = URL(fileURLWithPath: "/Volumes/WebDAVFiles")
        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: mountPoint,
                remountURL: URL(string: "http://dav.local:8080/remote.php/dav"),
                mountFromLocation: nil,
                volumeTypeName: "webdav"
            )
        ])

        let viewModel = await MainActor.run { harness.makeViewModel() }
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
        #expect(harness.keychain.storedPassword(for: config.id) == "dav-secret")
        #expect(harness.mounter.recordedMountCalls().isEmpty)

        // Subsequent discovery marks the newly adopted share as already configured.
        let postAdoptionCandidates = await viewModel.discoverActiveMountCandidates()
        #expect(postAdoptionCandidates.first?.isAdoptable == false)
        #expect(postAdoptionCandidates.first?.ineligibilityReason == .alreadyConfigured(existingDisplayName: "WebDAVFiles"))

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares == [config])
        #expect(snapshot.statuses[config.id] == .connected(mountPoint: mountPoint))
    }
}
