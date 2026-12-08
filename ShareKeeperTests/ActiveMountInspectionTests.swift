import Foundation
import Testing
@testable import ShareKeeper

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
        let existing = makeTestShare(
            displayName: "Existing Media",
            protocolType: .smb,
            host: "nas",
            sharePaths: ["Media"],
            username: "alice"
        )
        let existingServerRoot = makeTestShare(
            displayName: "NAS Root",
            protocolType: .smb,
            host: "other-nas.local",
            sharePaths: [""]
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
