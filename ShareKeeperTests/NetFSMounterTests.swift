import Darwin
import Foundation
import NetFS
import os
import Testing
@testable import ShareKeeper

private enum MockNetFSBehavior: Sendable {
    case complete(NetFSMountReport)
    case neverComplete
    case fail(Int32)
}

private final class MockNetFSClient: NetFSClient, @unchecked Sendable {
    private struct State: Sendable {
        var behavior: MockNetFSBehavior
        var startCount = 0
        var cancelCount = 0
        var hasStarted = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(behavior: MockNetFSBehavior) {
        self.state = OSAllocatedUnfairLock(initialState: State(behavior: behavior))
    }

    var startCount: Int {
        state.withLock { $0.startCount }
    }

    var cancelCount: Int {
        state.withLock { $0.cancelCount }
    }

    func waitUntilStarted(timeoutSeconds: TimeInterval = 2.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if state.withLock({ $0.hasStarted }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return state.withLock { $0.hasStarted }
    }

    func startMount(
        url: URL,
        username: String?,
        password: String?,
        options: NetFSMountOptions,
        queue: DispatchQueue,
        completion: @escaping @Sendable (NetFSMountReport) -> Void
    ) -> NetFSMountStartResult {
        struct StartPlan {
            let result: NetFSMountStartResult
            let completion: (@Sendable (NetFSMountReport) -> Void)?
            let report: NetFSMountReport?
        }

        let cancel: @Sendable () -> Void = { [state] in
            state.withLock { $0.cancelCount += 1 }
        }

        let plan = state.withLock { current -> StartPlan in
            current.startCount += 1
            current.hasStarted = true
            switch current.behavior {
            case let .fail(status):
                return StartPlan(result: .failed(status), completion: nil, report: nil)
            case let .complete(report):
                return StartPlan(result: .started(cancel: cancel), completion: completion, report: report)
            case .neverComplete:
                return StartPlan(result: .started(cancel: cancel), completion: nil, report: nil)
            }
        }

        if let completion = plan.completion, let report = plan.report {
            queue.async { completion(report) }
        }
        return plan.result
    }
}

struct NetFSMounterTests {
    @Test func matchesLocationsContainingBothSpacesAndPercentEscapes() {
        let mounter = NetFSMounter()
        let share = makeTestShare(host: "nas.local", sharePaths: ["Project Docs Archive"])
        let volume = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Project Docs Archive"),
            remountURL: nil,
            mountFromLocation: "smb://alice@nas.local/Project Docs%20Archive",
            volumeTypeName: "smbfs",
            volumeName: "Project Docs Archive",
            isLocal: false
        )

        #expect(mounter.matchingVolume(for: share, trackedMountPoint: nil, among: [volume]) == volume)
    }

    @Test func matchesPercentEncodedMountFromLocationForSMBAndNFS() {
        let mounter = NetFSMounter()

        let smbShare = makeTestShare(
            displayName: "Project Docs",
            protocolType: .smb,
            host: "192.168.1.50",
            portOverride: 1445,
            sharePaths: ["Project Docs"]
        )
        let smbVolume = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Project Docs"),
            remountURL: nil,
            mountFromLocation: "//alice@192.168.1.50:1445/Project%20Docs",
            volumeTypeName: "smbfs",
            volumeName: "Project Docs",
            isLocal: false
        )
        #expect(mounter.matchingVolume(for: smbShare, trackedMountPoint: nil, among: [smbVolume]) == smbVolume)

        let nfsShare = makeTestShare(
            displayName: "Backups",
            protocolType: .nfs,
            host: "nas.local",
            sharePaths: ["srv/My Backups"],
            isGuestOrAnonymous: true
        )
        let nfsVolume = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/My Backups"),
            remountURL: nil,
            mountFromLocation: "nas.local:/srv/My%20Backups",
            volumeTypeName: "nfs",
            volumeName: "My Backups",
            isLocal: false
        )
        #expect(mounter.matchingVolume(for: nfsShare, trackedMountPoint: nil, among: [nfsVolume]) == nfsVolume)
    }

    @Test func matchesIPv6NFSExportMountFromLocation() {
        let mounter = NetFSMounter()

        let ipv6Share = makeTestShare(
            displayName: "IPv6 NFS",
            protocolType: .nfs,
            host: "[fd00::1]",
            sharePaths: ["srv/backups"],
            isGuestOrAnonymous: true
        )
        let otherIPv6Share = makeTestShare(
            displayName: "Other IPv6 NFS",
            protocolType: .nfs,
            host: "[fd00::2]",
            sharePaths: ["srv/backups"],
            isGuestOrAnonymous: true
        )
        let volume = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/backups"),
            remountURL: nil,
            mountFromLocation: "[fd00::1]:/srv/backups",
            volumeTypeName: "nfs",
            volumeName: "backups",
            isLocal: false
        )

        #expect(mounter.matchingVolume(for: ipv6Share, trackedMountPoint: nil, among: [volume]) == volume)
        #expect(mounter.matchingVolume(for: otherIPv6Share, trackedMountPoint: nil, among: [volume]) == nil)
    }

    @Test func distinguishesExplicitPortConflictsWhileAllowingDefaultPortOmission() {
        let mounter = NetFSMounter()

        let volumeOnCustomPort = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media"),
            remountURL: URL(string: "smb://nas.local:1445/Media"),
            mountFromLocation: "//alice@nas.local:1445/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )
        let truncatedCustomPortSubmount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/media"),
            remountURL: URL(string: "smb://nas.local:1445/route"),
            mountFromLocation: "//alice@nas.local:1445/route/media",
            volumeTypeName: "smbfs",
            volumeName: "media",
            isLocal: false
        )
        let volumeOmittingDefaultPort = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media-Default"),
            remountURL: URL(string: "smb://nas.local/Media"),
            mountFromLocation: "//alice@nas.local/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )

        let share445 = makeTestShare(host: "nas.local", portOverride: nil, sharePaths: ["Media"])
        let share1445 = makeTestShare(host: "nas.local", portOverride: 1445, sharePaths: ["Media"])
        let share2445 = makeTestShare(host: "nas.local", portOverride: 2445, sharePaths: ["Media"])
        let subpathShare445 = makeTestShare(host: "nas.local", portOverride: nil, sharePaths: ["route/media"])
        let subpathShare1445 = makeTestShare(host: "nas.local", portOverride: 1445, sharePaths: ["route/media"])

        #expect(mounter.matchingVolume(for: share1445, trackedMountPoint: nil, among: [volumeOnCustomPort]) == volumeOnCustomPort)
        #expect(mounter.matchingVolume(for: share445, trackedMountPoint: nil, among: [volumeOnCustomPort]) == nil)
        #expect(mounter.matchingVolume(for: share2445, trackedMountPoint: nil, among: [volumeOnCustomPort]) == nil)

        #expect(mounter.matchingVolume(for: subpathShare1445, trackedMountPoint: nil, among: [truncatedCustomPortSubmount]) == truncatedCustomPortSubmount)
        #expect(mounter.matchingVolume(for: subpathShare445, trackedMountPoint: nil, among: [truncatedCustomPortSubmount]) == nil)

        #expect(mounter.matchingVolume(for: share445, trackedMountPoint: nil, among: [volumeOmittingDefaultPort]) == volumeOmittingDefaultPort)
    }

    @Test func avoidsHostSubstringFalsePositivesAndPrefersDetailedMountFromSubpath() {
        let mounter = NetFSMounter()

        let volumeOnDot50 = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media"),
            remountURL: nil,
            mountFromLocation: "//alice@192.168.1.50/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )
        let shareOnDot5 = makeTestShare(host: "192.168.1.5", sharePaths: ["Media"])
        #expect(mounter.matchingVolume(for: shareOnDot5, trackedMountPoint: nil, among: [volumeOnDot50]) == nil)

        let volumeWithTruncatedRemount = MountedVolumeInfo(
            url: URL(fileURLWithPath: "/Volumes/Media"),
            remountURL: URL(string: "smb://nas.local/route"),
            mountFromLocation: "//alice@nas.local/route/other/Media",
            volumeTypeName: "smbfs",
            volumeName: "Media",
            isLocal: false
        )
        let conflictingSubpathShare = makeTestShare(host: "nas.local", sharePaths: ["route/sub/Media"])
        let matchingSubpathShare = makeTestShare(host: "nas.local", sharePaths: ["route/other/Media"])
        #expect(mounter.matchingVolume(for: conflictingSubpathShare, trackedMountPoint: nil, among: [volumeWithTruncatedRemount]) == nil)
        #expect(mounter.matchingVolume(for: matchingSubpathShare, trackedMountPoint: nil, among: [volumeWithTruncatedRemount]) == volumeWithTruncatedRemount)
    }

    @Test func formatsCanceledTimeoutAndNetFSErrorCodes() {
        let mounter = NetFSMounter()

        let canceledText = mounter.formatMountError(ECANCELED)
        #expect(canceledText.contains("\(ECANCELED)"))
        #expect(!canceledText.isEmpty)

        let userCanceledText = mounter.formatMountError(NetFSStatus.userCanceled)
        #expect(userCanceledText.contains("\(NetFSStatus.userCanceled)"))

        let timeoutText = mounter.formatMountError(ETIMEDOUT)
        #expect(timeoutText.contains("\(ETIMEDOUT)"))

        let protoCode = Int32(ENETFSNOPROTOVERSSUPP)
        let protoText = mounter.formatMountError(protoCode)
        #expect(protoText.contains("SMB protocol version"))
        #expect(protoText.contains(String(localized: "\(protoCode)")))

        let restrictedCode = Int32(ENETFSACCOUNTRESTRICTED)
        let restrictedText = mounter.formatMountError(restrictedCode)
        #expect(restrictedText.contains("restricted this account"))
        #expect(restrictedText.contains(String(localized: "\(restrictedCode)")))
    }

    @Test func mountShareHonorsImmediateTaskCancellation() async {
        let mounter = NetFSMounter(nonUITimeoutSeconds: 5.0)
        let url = URL(string: "smb://192.0.2.1/Media")!

        let task = Task {
            await mounter.mountShare(url: url, username: "alice", password: "secret", isGuest: false)
        }
        task.cancel()

        let outcome = await task.value
        #expect(outcome.status == ECANCELED)
        #expect(outcome.mountPoints.isEmpty)
    }

    @Test func mountSharePlumbsCompletionReport() async {
        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        let client = MockNetFSClient(behavior: .complete(NetFSMountReport(status: 0, mountPoints: [mountPoint])))
        let mounter = NetFSMounter(nonUITimeoutSeconds: 1.0, netFSClient: client)

        let outcome = await mounter.mountShare(
            url: URL(string: "smb://192.0.2.1/Media")!,
            username: "alice",
            password: "secret",
            isGuest: false
        )

        #expect(client.startCount == 1)
        #expect(outcome.status == 0)
        #expect(outcome.mountPoints == [mountPoint])
        #expect(client.cancelCount == 0)
    }

    @Test func mountShareTimesOutAndCancelsStuckRequest() async {
        let client = MockNetFSClient(behavior: .neverComplete)
        let mounter = NetFSMounter(nonUITimeoutSeconds: 1.0, netFSClient: client)

        let outcome = await mounter.mountShare(
            url: URL(string: "smb://192.0.2.1/Media")!,
            username: "alice",
            password: "secret",
            isGuest: false
        )

        #expect(client.startCount == 1)
        #expect(outcome.status == ETIMEDOUT)
        #expect(outcome.mountPoints.isEmpty)
        #expect(client.cancelCount == 1)
    }

    @Test func mountShareCancelsStartedRequestWhenTaskIsCanceled() async {
        let client = MockNetFSClient(behavior: .neverComplete)
        let mounter = NetFSMounter(nonUITimeoutSeconds: 5.0, netFSClient: client)

        let task = Task {
            await mounter.mountShare(
                url: URL(string: "smb://192.0.2.1/Media")!,
                username: "alice",
                password: "secret",
                isGuest: false
            )
        }

        let started = await client.waitUntilStarted()
        #expect(started)
        guard started else {
            task.cancel()
            _ = await task.value
            return
        }

        task.cancel()
        let outcome = await task.value

        #expect(outcome.status == ECANCELED)
        #expect(outcome.mountPoints.isEmpty)
        #expect(client.cancelCount == 1)
    }

    @Test func mountShareReturnsSynchronousStartFailureWithoutCanceling() async {
        let client = MockNetFSClient(behavior: .fail(EACCES))
        let mounter = NetFSMounter(nonUITimeoutSeconds: 1.0, netFSClient: client)

        let outcome = await mounter.mountShare(
            url: URL(string: "smb://192.0.2.1/Media")!,
            username: "alice",
            password: "secret",
            isGuest: false
        )

        #expect(client.startCount == 1)
        #expect(outcome.status == EACCES)
        #expect(outcome.mountPoints.isEmpty)
        #expect(client.cancelCount == 0)
    }
}
