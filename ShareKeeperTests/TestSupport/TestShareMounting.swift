import Foundation
import os
@testable import ShareKeeper

/// Configurable `ShareMounting` test double backed by `NetFSMounter` matching and error formatting.
nonisolated final class TestShareMounting: ShareMounting, @unchecked Sendable {
    struct MountCall: Equatable, Sendable {
        let url: URL
        let username: String?
        let password: String?
        let isGuest: Bool
    }

    private struct State: Sendable {
        var volumes: [MountedVolumeInfo] = []
        var responsivePaths: Set<String> = []
        var unresponsivePaths: Set<String> = []
        var defaultResponsive = true
        var mountCalls: [MountCall] = []
        var unmountCalls: [URL] = []
        var mountStatus: Int32 = 0
        var mountedPointsOnMount: [URL] = []
        var perPathResults: [String: (status: Int32, mountPoints: [URL])] = [:]
        var mountHandler: (@Sendable (MountCall) -> MountAttemptOutcome?)?
        var unmountSucceeds = true
        var discoveryCallCount = 0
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
                state.unresponsivePaths.remove(path)
            } else {
                state.responsivePaths.remove(path)
                state.unresponsivePaths.insert(path)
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

    func setMountHandler(_ handler: (@Sendable (MountCall) -> MountAttemptOutcome?)?) {
        lock.withLock { $0.mountHandler = handler }
    }

    func setUnmountSucceeds(_ succeeds: Bool) {
        lock.withLock { $0.unmountSucceeds = succeeds }
    }

    func recordedMountCalls() -> [MountCall] {
        lock.withLock { $0.mountCalls }
    }

    func mountCallsCount() -> Int {
        lock.withLock { $0.mountCalls.count }
    }

    func recordedUnmountCalls() -> [URL] {
        lock.withLock { $0.unmountCalls }
    }

    func unmountCallsCount() -> Int {
        lock.withLock { $0.unmountCalls.count }
    }

    func discoveryCallCount() -> Int {
        lock.withLock { $0.discoveryCallCount }
    }

    nonisolated func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] {
        lock.withLock { state in
            state.discoveryCallCount += 1
            return state.volumes
        }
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
            if state.unresponsivePaths.contains(path) {
                return false
            }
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
        let call = MountCall(url: url, username: username, password: password, isGuest: isGuest)
        let handler = lock.withLock { state -> (@Sendable (MountCall) -> MountAttemptOutcome?)? in
            state.mountCalls.append(call)
            return state.mountHandler
        }
        let customOutcome = handler?(call)

        return lock.withLock { state in
            let pathKey = ShareConfig.pathKey(for: url.path)
            let resolved: (status: Int32, mountPoints: [URL])
            if let customOutcome {
                resolved = (status: customOutcome.status, mountPoints: customOutcome.mountPoints)
            } else {
                resolved = state.perPathResults[pathKey]
                    ?? (status: state.mountStatus, mountPoints: state.mountedPointsOnMount)
            }

            if resolved.status == 0 {
                for mountPoint in resolved.mountPoints {
                    let alreadyPresent = state.volumes.contains {
                        $0.url.standardizedFileURL == mountPoint.standardizedFileURL
                    }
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
            guard state.unmountSucceeds else {
                return false
            }
            state.volumes.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
            return true
        }
    }

    nonisolated func formatMountError(_ status: Int32, isGuest: Bool) -> String {
        delegate.formatMountError(status, isGuest: isGuest)
    }
}
