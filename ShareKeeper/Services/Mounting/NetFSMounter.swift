import AppKit
import Darwin
import Foundation
import NetFS
import os

/// Concrete `ShareMounting` implementation backed by macOS `NetFS`, `FileManager`, and POSIX `lstat`/`unmount`.
nonisolated struct NetFSMounter: ShareMounting {
    private static let ioQueue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.netfs-io",
        qos: .utility,
        attributes: .concurrent
    )

    static let defaultNonUITimeoutSeconds: TimeInterval = 30.0
    static let defaultUnmountTimeoutSeconds: TimeInterval = 10.0

    private static let volumeResourceKeys: [URLResourceKey] = [
        .volumeURLForRemountingKey,
        .volumeMountFromLocationKey,
        .volumeTypeNameKey,
        .volumeNameKey,
        .volumeIsLocalKey
    ]

    private static let volumeResourceKeySet = Set(volumeResourceKeys)

    private let nonUITimeoutSeconds: TimeInterval
    private let unmountTimeoutSeconds: TimeInterval
    private let netFSClient: any NetFSClient

    init(
        nonUITimeoutSeconds: TimeInterval = NetFSMounter.defaultNonUITimeoutSeconds,
        unmountTimeoutSeconds: TimeInterval = NetFSMounter.defaultUnmountTimeoutSeconds,
        netFSClient: any NetFSClient = SystemNetFSClient()
    ) {
        self.nonUITimeoutSeconds = nonUITimeoutSeconds
        self.unmountTimeoutSeconds = unmountTimeoutSeconds
        self.netFSClient = netFSClient
    }

    private final class TimeoutWorkBox: @unchecked Sendable {
        let item: DispatchWorkItem

        init(block: @escaping @Sendable () -> Void) {
            self.item = DispatchWorkItem(block: block)
        }

        func cancel() {
            item.cancel()
        }
    }

    private struct AsyncMountState: Sendable {
        var completed = false
        var started = false
        var cancelRequest: (@Sendable () -> Void)?
        var pendingCancelStatus: Int32?
        var continuation: CheckedContinuation<MountAttemptOutcome, Never>?
        var timeoutBox: TimeoutWorkBox?
    }

    private enum GracefulUnmountOutcome: Sendable {
        case unmounted
        case failed
        case timedOut
    }

    func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] {
        // Resource-value reads can block indefinitely on a wedged network mount.
        // Bound discovery so the watchdog and menu UI always make progress.
        await AsyncTimeout.runBlocking(
            seconds: 4.0,
            on: Self.ioQueue,
            fallback: [MountedVolumeInfo]()
        ) {
            guard let urls = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: Self.volumeResourceKeys,
                options: []
            ) else {
                return []
            }

            return urls.compactMap { url -> MountedVolumeInfo? in
                let values = try? url.resourceValues(forKeys: Self.volumeResourceKeySet)
                if values?.volumeIsLocal == true {
                    return nil
                }
                let info = MountedVolumeInfo(
                    url: url.standardizedFileURL,
                    remountURL: values?.volumeURLForRemounting,
                    mountFromLocation: values?.volumeMountFromLocation,
                    volumeTypeName: values?.volumeTypeName,
                    volumeName: values?.volumeName,
                    isLocal: values?.volumeIsLocal
                )
                let isSupportedNetworkVolume = ShareProtocol.allCases.contains {
                    info.matchesProtocol($0)
                }
                return isSupportedNetworkVolume ? info : nil
            }
        }
    }

    func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        matchingVolume(
            for: share,
            sharePath: share.normalizedSharePath,
            trackedMountPoint: trackedMountPoint,
            among: volumes
        )
    }

    func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        let expectedHost = share.normalizedHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let expectedPort = share.effectivePort
        let expectedPath = ShareProtocol.normalizeSharePathInput(sharePath)

        if let trackedMountPoint {
            let standardizedTracked = trackedMountPoint.standardizedFileURL
            if let trackedMatch = volumes.first(where: {
                $0.url.standardizedFileURL == standardizedTracked &&
                $0.matchesProtocol(share.protocolType)
            }) {
                return trackedMatch
            }
        }

        return volumes.first { volume in
            guard volume.matchesProtocol(share.protocolType) else {
                return false
            }

            if let remountURL = volume.remountURL,
               urlMatches(
                   remountURL,
                   expectedHost: expectedHost,
                   expectedPort: expectedPort,
                   expectedPath: expectedPath,
                   expectedProtocol: share.protocolType
               ) {
                return true
            }

            if let fromLocation = volume.mountFromLocation,
               mountFromLocationMatches(
                   fromLocation,
                   expectedHost: expectedHost,
                   expectedPort: expectedPort,
                   expectedPath: expectedPath,
                   expectedProtocol: share.protocolType
               ) {
                return true
            }

            if !expectedPath.isEmpty {
                let terminal = ShareConfig.terminalSegment(of: expectedPath)
                let urlMatchesName = volume.url.lastPathComponent.caseInsensitiveCompare(terminal) == .orderedSame
                let volNameMatches = volume.volumeName?.caseInsensitiveCompare(terminal) == .orderedSame
                if (urlMatchesName || volNameMatches) && !expectedHost.isEmpty {
                    guard reportedHostAndPortMatch(
                        for: volume,
                        expectedHost: expectedHost,
                        expectedPort: expectedPort,
                        protocolType: share.protocolType
                    ) else {
                        return false
                    }

                    // Do not fall back to terminal name when the OS explicitly reports a
                    // conflicting share/subpath (unless the reported path is only the parent share).
                    let reportedPath = reportedSharePath(for: volume, protocolType: share.protocolType)
                    if let reportedPath, !reportedPath.isEmpty {
                        let lowerExpected = expectedPath.lowercased()
                        let lowerReported = reportedPath.lowercased()
                        return lowerExpected == lowerReported || lowerExpected.hasPrefix(lowerReported + "/")
                    }
                    return true
                }
            }

            return false
        }
    }

    private func reportedHostAndPortMatch(
        for volume: MountedVolumeInfo,
        expectedHost: String,
        expectedPort: UInt16,
        protocolType: ShareProtocol
    ) -> Bool {
        if let remountURL = volume.remountURL,
           let remountHost = remountURL.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
           !remountHost.isEmpty {
            if let remountPort = remountURL.port, remountPort > 0, remountPort != Int(expectedPort) {
                return false
            }
            if hostsMatch(remountHost, expectedHost) {
                return true
            }
        }

        if let rawLocation = volume.mountFromLocation,
           let parsed = parseLocationEndpoint(rawLocation, protocolType: protocolType) {
            if let locationPort = parsed.port, locationPort > 0, locationPort != expectedPort {
                return false
            }
            return hostsMatch(parsed.host, expectedHost)
        }

        return false
    }

    private func reportedSharePath(for volume: MountedVolumeInfo, protocolType: ShareProtocol) -> String? {
        let remountPath = volume.remountURL
            .map { ShareProtocol.normalizeSharePathInput($0.path) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let locationPath = volume.mountFromLocation
            .flatMap { parseLocationEndpoint($0, protocolType: protocolType)?.path }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch (remountPath, locationPath) {
        case let (.some(remount), .some(location)):
            // Some macOS mount reports truncate `remountURL` to the parent share root
            // (`route`) while `mountFromLocation` keeps the mounted subpath (`route/media`).
            let lowerRemount = remount.lowercased()
            let lowerLocation = location.lowercased()
            if lowerLocation.hasPrefix(lowerRemount + "/") {
                return location
            }
            return remount
        case let (.some(remount), .none):
            return remount
        case let (.none, .some(location)):
            return location
        case (.none, .none):
            return nil
        }
    }

    func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval = 2.0) async -> Bool {
        let path = url.standardizedFileURL.path
        return await AsyncTimeout.runBlocking(
            seconds: timeoutSeconds,
            on: Self.ioQueue,
            fallback: false
        ) {
            var info = Darwin.stat()
            let result = path.withCString { cPath in
                Darwin.lstat(cPath, &info)
            }
            return result == 0
        }
    }

    func mountShare(
        url: URL,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> MountAttemptOutcome {
        let cleanedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let isSMBRoot = url.scheme?.caseInsensitiveCompare("smb") == .orderedSame && cleanedPath.isEmpty
        let timeoutSeconds: TimeInterval? = isSMBRoot ? nil : nonUITimeoutSeconds
        let netFSClient = self.netFSClient

        let state = OSAllocatedUnfairLock(initialState: AsyncMountState())

        @Sendable func finish(with outcome: MountAttemptOutcome) {
            let action = state.withLock { current -> (CheckedContinuation<MountAttemptOutcome, Never>?, TimeoutWorkBox?) in
                guard !current.completed else {
                    return (nil, nil)
                }
                current.completed = true
                let continuation = current.continuation
                current.continuation = nil
                let box = current.timeoutBox
                current.timeoutBox = nil
                current.cancelRequest = nil
                return (continuation, box)
            }
            action.1?.cancel()
            action.0?.resume(returning: outcome)
        }

        @Sendable func abortMount(status: Int32) {
            let action = state.withLock {
                current -> (
                    continuation: CheckedContinuation<MountAttemptOutcome, Never>?,
                    timeoutBox: TimeoutWorkBox?,
                    cancelRequest: (@Sendable () -> Void)?
                ) in
                guard !current.completed else {
                    return (nil, nil, nil)
                }
                current.pendingCancelStatus = status
                guard current.started else {
                    return (nil, nil, nil)
                }
                current.completed = true
                let continuation = current.continuation
                current.continuation = nil
                let box = current.timeoutBox
                current.timeoutBox = nil
                let cancelRequest = current.cancelRequest
                current.cancelRequest = nil
                return (continuation, box, cancelRequest)
            }
            action.timeoutBox?.cancel()
            action.cancelRequest?()
            action.continuation?.resume(returning: MountAttemptOutcome(status: status, mountPoints: []))
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let earlyCancelStatus: Int32? = state.withLock { current in
                    if current.completed {
                        return current.pendingCancelStatus ?? ECANCELED
                    }
                    if Task.isCancelled {
                        current.completed = true
                        return ECANCELED
                    }
                    if let pending = current.pendingCancelStatus {
                        current.completed = true
                        return pending
                    }
                    current.continuation = continuation
                    return nil
                }

                if let earlyCancelStatus {
                    continuation.resume(returning: MountAttemptOutcome(status: earlyCancelStatus, mountPoints: []))
                    return
                }

                if let timeoutSeconds, timeoutSeconds > 0 {
                    let box = TimeoutWorkBox {
                        abortMount(status: ETIMEDOUT)
                    }
                    let shouldSchedule = state.withLock { current -> Bool in
                        guard !current.completed else { return false }
                        current.timeoutBox = box
                        return true
                    }
                    if shouldSchedule {
                        Self.ioQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: box.item)
                    }
                }

                Self.ioQueue.async {
                    let preStart = state.withLock { current -> (cancelStatus: Int32?, alreadyFinished: Bool) in
                        if current.completed {
                            return (nil, true)
                        }
                        if let pending = current.pendingCancelStatus {
                            return (pending, false)
                        }
                        return (nil, false)
                    }
                    if preStart.alreadyFinished {
                        return
                    }
                    if let preStartCancel = preStart.cancelStatus {
                        finish(with: MountAttemptOutcome(status: preStartCancel, mountPoints: []))
                        return
                    }

                    let startResult = netFSClient.startMount(
                        url: url,
                        username: username,
                        password: password,
                        options: NetFSMountOptions(
                            allowUI: isSMBRoot,
                            isGuest: isGuest,
                            allowLoopback: Self.isLoopbackHost(url.host)
                        ),
                        queue: Self.ioQueue
                    ) { report in
                        finish(with: MountAttemptOutcome(status: report.status, mountPoints: report.mountPoints))
                    }

                    let cancelRequest: (@Sendable () -> Void)?
                    switch startResult {
                    case let .failed(status):
                        finish(with: MountAttemptOutcome(status: status, mountPoints: []))
                        return
                    case let .started(cancel):
                        cancelRequest = cancel
                    }

                    let postStart = state.withLock {
                        current -> (
                            continuation: CheckedContinuation<MountAttemptOutcome, Never>?,
                            timeoutBox: TimeoutWorkBox?,
                            cancelStatus: Int32?,
                            cancelRequest: (@Sendable () -> Void)?
                        ) in
                        if current.completed {
                            let box = current.timeoutBox
                            current.timeoutBox = nil
                            return (nil, box, nil, nil)
                        }
                        if let pending = current.pendingCancelStatus {
                            current.completed = true
                            let continuation = current.continuation
                            current.continuation = nil
                            let box = current.timeoutBox
                            current.timeoutBox = nil
                            return (continuation, box, pending, cancelRequest)
                        }
                        current.started = true
                        current.cancelRequest = cancelRequest
                        return (nil, nil, nil, nil)
                    }

                    postStart.timeoutBox?.cancel()
                    if let cancelStatus = postStart.cancelStatus {
                        postStart.cancelRequest?()
                        postStart.continuation?.resume(returning: MountAttemptOutcome(status: cancelStatus, mountPoints: []))
                    }
                }
            }
        } onCancel: {
            abortMount(status: ECANCELED)
        }
    }

    func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        let gracefulOutcome = await AsyncTimeout.runBlocking(
            seconds: unmountTimeoutSeconds,
            on: Self.ioQueue,
            fallback: GracefulUnmountOutcome.timedOut
        ) {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: standardizedURL)
                return GracefulUnmountOutcome.unmounted
            } catch {
                return GracefulUnmountOutcome.failed
            }
        }

        switch gracefulOutcome {
        case .unmounted:
            return true
        case .timedOut:
            // The graceful request is abandoned, not cancelled. Never escalate to a
            // forced unmount while it may still be flushing data; report failure and
            // let the caller retry.
            return false
        case .failed:
            break
        }

        guard forceOnFailure else {
            return false
        }

        return await AsyncTimeout.runBlocking(
            seconds: unmountTimeoutSeconds,
            on: Self.ioQueue,
            fallback: false
        ) {
            let result = standardizedURL.path.withCString { cPath in
                Darwin.unmount(cPath, MNT_FORCE)
            }
            return result == 0
        }
    }

    func formatMountError(_ status: Int32, isGuest: Bool = false) -> String {
        switch status {
        case EACCES, EPERM:
            return String(localized: "Authentication failed or permission denied (\(status))")
        case EAUTH:
            if isGuest {
                return String(localized: "Authentication failed. The server rejected guest access (\(status))")
            }
            return String(localized: "Invalid username or password (\(status))")
        case ENETDOWN, ENETUNREACH:
            return String(localized: "Network is unreachable (\(status))")
        case EHOSTDOWN, EHOSTUNREACH:
            return String(localized: "Server is unreachable (\(status))")
        case ECONNREFUSED:
            return String(localized: "Connection refused by server (\(status))")
        case ETIMEDOUT:
            return String(localized: "Connection timed out (\(status))")
        case ECANCELED:
            return String(localized: "Mount operation was canceled (\(status))")
        case NetFSStatus.userCanceled:
            return String(localized: "Mount canceled by user (\(status))")
        case ENOENT:
            return String(localized: "Share or export path not found on server (\(status))")
        case EEXIST:
            return String(localized: "Share is already mounted (\(status))")
        case -6000:
            return String(localized: "Unsupported or unavailable protocol endpoint (\(status))")
        case -6003:
            return String(localized: "No shares are available on this server, or the requested share does not exist (\(status))")
        case -6004:
            return String(localized: "The server does not allow guest access (\(status))")
        case -6005:
            return String(localized: "The server closed the authentication session (\(status))")
        case -6600:
            return String(localized: "Authentication failed inside macOS NetFS (\(status)). Check the username, password, and the server's SMB settings.")
        case -6602:
            return String(localized: "The server refused to mount this share (\(status))")
        case Int32(ENETFSACCOUNTRESTRICTED):
            return String(localized: "The server restricted this account. Guest access may be disabled, or the account may be blocked (\(status))")
        case Int32(ENETFSNOSHARESAVAIL):
            return String(localized: "The server has no shares available (\(status))")
        case Int32(ENETFSNOAUTHMECHSUPP):
            return String(localized: "No compatible authentication mechanism is available (\(status))")
        case Int32(ENETFSNOPROTOVERSSUPP):
            return String(localized: "The server requires an unsupported SMB protocol version (\(status))")
        case Int32(ENETFSPWDNEEDSCHANGE):
            return String(localized: "The server requires this password to be changed (\(status))")
        case Int32(ENETFSPWDPOLICY):
            return String(localized: "The password does not meet the server's password policy (\(status))")
        case Int32(errSecAuthFailed):
            return String(localized: "Authentication rejected by server (\(status))")
        default:
            if let cMessage = strerror(status) {
                let text = String(cString: cMessage)
                if !text.isEmpty && !text.localizedCaseInsensitiveContains("Unknown error") {
                    return "\(text) (\(status))"
                }
            }
            return String(localized: "NetFS error code \(status)")
        }
    }

    // MARK: - NetFS Helpers

    private static func isLoopbackHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let normalized = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        if normalized == "localhost"
            || normalized == "localhost."
            || normalized == "::1"
            || normalized == "0:0:0:0:0:0:0:1" {
            return true
        }
        var ipv4 = in_addr()
        if normalized.withCString({ Darwin.inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return (UInt32(bigEndian: ipv4.s_addr) >> 24) == 127
        }
        return false
    }

    // MARK: - Volume Matching Helpers

    private func urlMatches(
        _ url: URL,
        expectedHost: String,
        expectedPort: UInt16,
        expectedPath: String,
        expectedProtocol: ShareProtocol
    ) -> Bool {
        guard let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty,
              hostsMatch(host, expectedHost) else {
            return false
        }

        if let port = url.port, port > 0, port != Int(expectedPort) {
            return false
        }

        if let scheme = url.scheme?.lowercased() {
            switch expectedProtocol {
            case .smb:
                guard scheme == "smb" || scheme == "cifs" else { return false }
            case .ftp:
                guard scheme == "ftp" else { return false }
            case .nfs:
                guard scheme == "nfs" else { return false }
            case .webdav, .webdavs:
                guard scheme == "http" || scheme == "https" else { return false }
            }
        }

        let actualPath = ShareProtocol.normalizeSharePathInput(url.path)
        if expectedPath.isEmpty {
            // A server-root configuration represents whichever share(s) macOS
            // mounted from that server.
            return true
        }
        return actualPath.caseInsensitiveCompare(expectedPath) == .orderedSame
    }

    private func mountFromLocationMatches(
        _ rawLocation: String,
        expectedHost: String,
        expectedPort: UInt16,
        expectedPath: String,
        expectedProtocol: ShareProtocol
    ) -> Bool {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }

        if trimmed.contains("://"), let parsedURL = parseURLWithFallback(trimmed) {
            return urlMatches(
                parsedURL,
                expectedHost: expectedHost,
                expectedPort: expectedPort,
                expectedPath: expectedPath,
                expectedProtocol: expectedProtocol
            )
        }

        guard let parsed = parseLocationEndpoint(trimmed, protocolType: expectedProtocol) else {
            return false
        }

        if let port = parsed.port, port > 0, port != expectedPort {
            return false
        }

        guard hostsMatch(parsed.host, expectedHost) else {
            return false
        }
        if expectedPath.isEmpty {
            return true
        }
        return parsed.path.caseInsensitiveCompare(expectedPath) == .orderedSame
    }

    private func parseURLWithFallback(_ raw: String) -> URL? {
        // NetFS can report locations that mix raw and percent-encoded path components.
        // Allow `%` (keep existing escapes), `#` (fragments), and brackets (IPv6 literals)
        // while encoding raw spaces and other invalid characters.
        let allowed = CharacterSet.urlFragmentAllowed
            .union(CharacterSet(charactersIn: "%#[]"))
        if let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
           let parsed = URL(string: encoded),
           parsed.host != nil {
            return parsed
        }
        if let parsed = URL(string: raw), parsed.host != nil {
            return parsed
        }
        return nil
    }

    private func parseLocationEndpoint(
        _ rawLocation: String,
        protocolType: ShareProtocol
    ) -> (host: String, port: UInt16?, path: String)? {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if trimmed.contains("://"), let url = parseURLWithFallback(trimmed),
           let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
           !host.isEmpty {
            let port = url.port.flatMap { ($0 > 0 && $0 <= Int(UInt16.max)) ? UInt16($0) : nil }
            let path = ShareProtocol.normalizeSharePathInput(url.path)
            return (host: host, port: port, path: path)
        }

        // Handle NFS export form (`host:/export/path` or `[fd00::1]:/export/path`).
        if protocolType == .nfs {
            let hostPart: String
            let pathPart: String
            if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
                let afterBracket = trimmed[trimmed.index(after: closeBracket)...]
                guard afterBracket.hasPrefix(":") else { return nil }
                hostPart = String(trimmed[...closeBracket])
                pathPart = String(afterBracket.dropFirst())
            } else if let colonIndex = trimmed.firstIndex(of: ":") {
                hostPart = String(trimmed[..<colonIndex])
                pathPart = String(trimmed[trimmed.index(after: colonIndex)...])
            } else {
                return nil
            }
            let cleanHost = ShareProtocol.normalizeHostInput(hostPart)
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard !cleanHost.isEmpty else { return nil }
            let decodedPath = pathPart.removingPercentEncoding ?? pathPart
            let cleanPath = ShareProtocol.normalizeSharePathInput(decodedPath)
            return (host: cleanHost, port: nil, path: cleanPath)
        }

        // Handle SMB UNC form (`//user@host:port/share` or `//user@host/Project%20Docs`).
        var normalized = trimmed
        if normalized.hasPrefix("//") {
            normalized = String(normalized.dropFirst(2))
        }
        let authority: String
        let rawPath: String
        if let slashIndex = normalized.firstIndex(of: "/") {
            authority = String(normalized[..<slashIndex])
            rawPath = String(normalized[normalized.index(after: slashIndex)...])
        } else {
            authority = normalized
            rawPath = ""
        }

        let hostPort: String
        if let atIndex = authority.lastIndex(of: "@") {
            hostPort = String(authority[authority.index(after: atIndex)...])
        } else {
            hostPort = authority
        }

        let cleanHost = ShareProtocol.normalizeHostInput(hostPort)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !cleanHost.isEmpty else {
            return nil
        }

        let port = ShareProtocol.extractInlinePort(from: hostPort)
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let cleanPath = ShareProtocol.normalizeSharePathInput(decodedPath)
        return (host: cleanHost, port: port, path: cleanPath)
    }

    private func hostsMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame {
            return true
        }
        // Strip `.local` suffix mismatches when comparing Bonjour hostnames vs reported names.
        let lhsBase = lhs.lowercased().hasSuffix(".local") ? String(lhs.dropLast(6)) : lhs
        let rhsBase = rhs.lowercased().hasSuffix(".local") ? String(rhs.dropLast(6)) : rhs
        return !lhsBase.isEmpty && lhsBase.caseInsensitiveCompare(rhsBase) == .orderedSame
    }
}
