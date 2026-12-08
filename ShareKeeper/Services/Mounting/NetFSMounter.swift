import AppKit
import Darwin
import Foundation
import NetFS

/// Concrete `ShareMounting` implementation backed by macOS `NetFS`, `FileManager`, and POSIX `lstat`/`unmount`.
nonisolated struct NetFSMounter: ShareMounting {
    private static let ioQueue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.netfs-io",
        qos: .utility,
        attributes: .concurrent
    )

    private static let volumeResourceKeys: [URLResourceKey] = [
        .volumeURLForRemountingKey,
        .volumeMountFromLocationKey,
        .volumeTypeNameKey,
        .volumeNameKey,
        .volumeIsLocalKey
    ]

    private static let volumeResourceKeySet = Set(volumeResourceKeys)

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
               urlMatches(remountURL, expectedHost: expectedHost, expectedPath: expectedPath, expectedProtocol: share.protocolType) {
                return true
            }

            if let fromLocation = volume.mountFromLocation,
               mountFromLocationMatches(fromLocation, expectedHost: expectedHost, expectedPath: expectedPath, expectedProtocol: share.protocolType) {
                return true
            }

            if !expectedPath.isEmpty {
                let terminal = ShareConfig.terminalSegment(of: expectedPath)
                let urlMatchesName = volume.url.lastPathComponent.caseInsensitiveCompare(terminal) == .orderedSame
                let volNameMatches = volume.volumeName?.caseInsensitiveCompare(terminal) == .orderedSame
                if (urlMatchesName || volNameMatches) && !expectedHost.isEmpty {
                    let fromContainsHost = volume.mountFromLocation?.localizedCaseInsensitiveContains(expectedHost) ?? false
                    let remountContainsHost = volume.remountURL?.host?.localizedCaseInsensitiveCompare(expectedHost) == .orderedSame
                    guard fromContainsHost || remountContainsHost else {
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

    private func reportedSharePath(for volume: MountedVolumeInfo, protocolType: ShareProtocol) -> String? {
        if let remountPath = volume.remountURL.map({ ShareProtocol.normalizeSharePathInput($0.path) }),
           !remountPath.isEmpty {
            return remountPath
        }
        guard let rawLocation = volume.mountFromLocation?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLocation.isEmpty else {
            return nil
        }
        if rawLocation.contains("://"), let url = URL(string: rawLocation) {
            let path = ShareProtocol.normalizeSharePathInput(url.path)
            return path.isEmpty ? nil : path
        }
        if protocolType == .nfs, let colonRange = rawLocation.range(of: ":") {
            let path = ShareProtocol.normalizeSharePathInput(String(rawLocation[colonRange.upperBound...]))
            return path.isEmpty ? nil : path
        }
        var normalized = rawLocation
        if normalized.hasPrefix("//") {
            normalized = String(normalized.dropFirst(2))
        }
        if let atIndex = normalized.firstIndex(of: "@") {
            normalized = String(normalized[normalized.index(after: atIndex)...])
        }
        let parts = normalized.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count > 1 {
            let path = ShareProtocol.normalizeSharePathInput(String(parts[1]))
            return path.isEmpty ? nil : path
        }
        return nil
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
        await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                let cleanedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let isSMBRoot = url.scheme?.caseInsensitiveCompare("smb") == .orderedSame && cleanedPath.isEmpty

                let openOptions = NSMutableDictionary()
                // A server-only SMB URL has no mountable root on most servers. Letting
                // NetFS show its standard share picker is the only way to complete that
                // mount; named shares still use NoUI so background retries stay silent.
                openOptions[kNAUIOptionKey] = isSMBRoot ? kNAUIOptionAllowUI : kNAUIOptionNoUI
                if isGuest {
                    openOptions[kNetFSUseGuestKey] = true
                }

                let mountOptions = NSMutableDictionary()
                mountOptions[kNetFSSoftMountKey] = true
                mountOptions[kNetFSAllowSubMountsKey] = true

                let cfUser: CFString? = username.flatMap { trimmed -> CFString? in
                    let clean = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
                    return clean.isEmpty ? nil : (clean as CFString)
                }
                let cfPass: CFString? = password.flatMap { $0.isEmpty ? nil : ($0 as CFString) }

                var mountPointsUnmanaged: Unmanaged<CFArray>?
                let status = NetFSMountURLSync(
                    url as CFURL,
                    nil,
                    cfUser,
                    cfPass,
                    openOptions as CFMutableDictionary,
                    mountOptions as CFMutableDictionary,
                    &mountPointsUnmanaged
                )

                var mountedURLs: [URL] = []
                if let cfArray = mountPointsUnmanaged?.takeRetainedValue() as? [Any] {
                    for item in cfArray {
                        if let path = item as? String {
                            mountedURLs.append(URL(fileURLWithPath: path).standardizedFileURL)
                        } else if let url = item as? URL {
                            mountedURLs.append(url.standardizedFileURL)
                        }
                    }
                }

                continuation.resume(returning: MountAttemptOutcome(status: status, mountPoints: mountedURLs))
            }
        }
    }

    func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                do {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: standardizedURL)
                    continuation.resume(returning: true)
                } catch {
                    guard forceOnFailure else {
                        continuation.resume(returning: false)
                        return
                    }
                    let result = standardizedURL.path.withCString { cPath in
                        Darwin.unmount(cPath, MNT_FORCE)
                    }
                    continuation.resume(returning: result == 0)
                }
            }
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
        case -5999:
            return String(localized: "The server restricted this account. Guest access may be disabled, or the account may be blocked (\(status))")
        case -5998:
            return String(localized: "The server has no shares available (\(status))")
        case -5997:
            return String(localized: "No compatible authentication mechanism is available (\(status))")
        case -5996:
            return String(localized: "The server requires an unsupported SMB protocol version (\(status))")
        case -5045:
            return String(localized: "The server requires this password to be changed (\(status))")
        case -5046:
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

    // MARK: - Volume Matching Helpers

    private func urlMatches(
        _ url: URL,
        expectedHost: String,
        expectedPath: String,
        expectedProtocol: ShareProtocol
    ) -> Bool {
        guard let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty,
              hostsMatch(host, expectedHost) else {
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
        expectedPath: String,
        expectedProtocol: ShareProtocol
    ) -> Bool {
        if rawLocation.contains("://"), let parsedURL = URL(string: rawLocation) {
            return urlMatches(
                parsedURL,
                expectedHost: expectedHost,
                expectedPath: expectedPath,
                expectedProtocol: expectedProtocol
            )
        }

        // Handle SMB UNC form (`//user@host/share`) and NFS export form (`host:/export/path`).
        if expectedProtocol == .nfs, let colonRange = rawLocation.range(of: ":") {
            let hostPart = String(rawLocation[..<colonRange.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let pathPart = ShareProtocol.normalizeSharePathInput(String(rawLocation[colonRange.upperBound...]))
            return hostsMatch(hostPart, expectedHost)
                && pathPart.caseInsensitiveCompare(expectedPath) == .orderedSame
        }

        var normalized = rawLocation
        if normalized.hasPrefix("//") {
            normalized = String(normalized.dropFirst(2))
        }
        if let atIndex = normalized.firstIndex(of: "@") {
            normalized = String(normalized[normalized.index(after: atIndex)...])
        }

        let parts = normalized.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let hostPart = parts.first else {
            return false
        }
        let cleanHost = ShareProtocol.normalizeHostInput(String(hostPart))
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let pathPart = parts.count > 1
            ? ShareProtocol.normalizeSharePathInput(String(parts[1]))
            : ""

        guard hostsMatch(cleanHost, expectedHost) else {
            return false
        }
        if expectedPath.isEmpty {
            return true
        }
        return pathPart.caseInsensitiveCompare(expectedPath) == .orderedSame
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
