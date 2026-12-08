import Foundation
import Testing
@testable import ShareKeeper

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

        let multiShare = makeMultiPathShare(
            displayName: "Media & Music",
            sharePaths: [" /route/media/ ", "route/music", "ROUTE/MEDIA"]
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

        let existingMulti = makeMultiPathShare(
            displayName: "NAS",
            sharePaths: ["route/media", "route/music"]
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

        let share = makeMultiPathShare(
            displayName: "Multi",
            sharePaths: ["route1/media", "route2/media", "route1/music"]
        )

        let volumes = [route1Media, route2Media, truncatedMusic]
        #expect(mounter.matchingVolume(for: share, sharePath: "route1/media", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/media")
        #expect(mounter.matchingVolume(for: share, sharePath: "route2/media", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/media-1")
        #expect(mounter.matchingVolume(for: share, sharePath: "route1/music", trackedMountPoint: nil, among: volumes)?.url.path == "/Volumes/music")
        #expect(mounter.matchingVolume(for: share, sharePath: "route2/music", trackedMountPoint: nil, among: volumes) == nil)
    }

    @Test func mountEngineMountsRecoversEditsAndUnmountsMultiPathShare() async throws {
        let tempDir = try makeTestTempDirectory(name: "MultiPathLifecycle")
        defer { tempDir.cleanup() }

        let mediaMount = URL(fileURLWithPath: "/Volumes/media")
        let musicMount = URL(fileURLWithPath: "/Volumes/music")
        let backupsMount = URL(fileURLWithPath: "/Volumes/backups")

        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.configureMountResult(status: 0, mountPoints: [mediaMount], forSharePath: "route/media")
        harness.mounter.configureMountResult(status: 0, mountPoints: [musicMount], forSharePath: "route/music")
        harness.mounter.configureMountResult(status: 0, mountPoints: [backupsMount], forSharePath: "route/backups")

        let share = makeMultiPathShare(
            displayName: "NAS",
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["route/media", "route/music"]
        )

        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        let initialCalls = harness.mounter.recordedMountCalls()
        #expect(initialCalls.count == 2)
        #expect(initialCalls.map(\.url.path) == ["/route/media", "/route/music"])

        let snapshot1 = await harness.currentSnapshot()
        #expect(snapshot1.statuses[share.id] == .connected(mountPoint: mediaMount))
        #expect(snapshot1.connectedMountPoints[share.id] == [mediaMount, musicMount])

        // Unexpected unmount of ONLY /Volumes/music must remount only route/music.
        let currentVolumes = await harness.mounter.discoverMountedNetworkVolumes()
        harness.mounter.setVolumes(currentVolumes.filter { $0.url.standardizedFileURL != musicMount })
        await harness.engine.handleWorkspaceUnmount(at: musicMount)

        let afterRecoveryCalls = harness.mounter.recordedMountCalls()
        #expect(afterRecoveryCalls.count == 3)
        #expect(afterRecoveryCalls.last?.url.path == "/route/music")

        // Editing paths to replace route/music with route/backups unmounts only /Volumes/music
        // and keeps /Volumes/media mounted without remounting it.
        var editedShare = share
        editedShare.sharePaths = ["route/media", "route/backups"]
        #expect(await harness.engine.addOrUpdateShare(editedShare, password: nil) == .success)

        #expect(harness.mounter.recordedUnmountCalls() == [musicMount])
        let afterEditCalls = harness.mounter.recordedMountCalls()
        #expect(afterEditCalls.count == 4)
        #expect(afterEditCalls.last?.url.path == "/route/backups")

        let snapshot2 = await harness.currentSnapshot()
        #expect(snapshot2.connectedMountPoints[share.id] == [mediaMount, backupsMount])

        // Unmounting the multi-path share unmounts all active mount points.
        await harness.engine.unmountShare(id: share.id)
        let unmounted = harness.mounter.recordedUnmountCalls()
        #expect(unmounted.contains(mediaMount))
        #expect(unmounted.contains(backupsMount))
        let snapshot3 = await harness.currentSnapshot()
        #expect(snapshot3.statuses[share.id] == .disconnected(lastError: nil))
        #expect(snapshot3.connectedMountPoints[share.id] == nil)
    }

    @Test func adoptMultiPathShareAdoptsAllAlreadyMountedPathsAndTestsCleanly() async throws {
        let tempDir = try makeTestTempDirectory(name: "AdoptMultiPath")
        defer { tempDir.cleanup() }

        let mediaMount = URL(fileURLWithPath: "/Volumes/media")
        let musicMount = URL(fileURLWithPath: "/Volumes/music")
        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: mediaMount,
                remountURL: URL(string: "smb://nas.local:1445/route/media"),
                mountFromLocation: "//alice@nas.local:1445/route/media",
                volumeName: "media"
            ),
            makeMountedVolume(
                mountPoint: musicMount,
                remountURL: URL(string: "smb://nas.local:1445/route/music"),
                mountFromLocation: "//alice@nas.local:1445/route/music",
                volumeName: "music"
            )
        ])

        let share = makeMultiPathShare(
            displayName: "NAS",
            host: "nas.local",
            portOverride: 1445,
            sharePaths: ["route/media", "route/music"]
        )

        let adoptResult = await harness.engine.adoptShare(
            share,
            password: "pw",
            adoptedMountPoint: mediaMount
        )
        #expect(adoptResult == .success)
        #expect(harness.mounter.recordedMountCalls().isEmpty)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.statuses[share.id] == .connected(mountPoint: mediaMount))
        #expect(snapshot.connectedMountPoints[share.id] == [mediaMount, musicMount])

        let testResult = await harness.engine.testConnection(
            for: share,
            password: "pw",
            trackedMountPointOverride: mediaMount
        )
        #expect(testResult.success == true)
        #expect(harness.mounter.recordedMountCalls().isEmpty)
    }
}
