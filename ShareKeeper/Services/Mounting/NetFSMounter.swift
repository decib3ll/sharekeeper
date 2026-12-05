import AppKit
import Darwin
import Foundation
import NetFS

/// Concrete `ShareMounting` implementation backed by macOS `NetFS`, `FileManager`, and POSIX `lstat`/`unmount`.
nonisolated struct NetFSMounter: ShareMounting {
    func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo] {
        // Resource-value reads can block indefinitely on a wedged network mount.
        // Bound discovery so the watchdog and menu UI always make progress.
        await AsyncTimeout.run(seconds: 4.0, fallback: [MountedVolumeInfo]()) {
            await Task.detached(priority: .utility) {
                let keys: [URLResourceKey] = [
                    .volumeURLForRemountingKey,
                    .volumeMountFromLocationKey,
                    .volumeTypeNameKey,
                    .volumeNameKey
                ]

                guard let urls = FileManager.default.mountedVolumeURLs(
                    includingResourceValuesForKeys: keys,
                    options: []
                ) else {
                    return []
                }

                return urls.compactMap { url -> MountedVolumeInfo? in
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    let info = MountedVolumeInfo(
                        url: url.standardizedFileURL,
                        remountURL: values?.volumeURLForRemounting,
                        mountFromLocation: values?.volumeMountFromLocation,
                        volumeTypeName: values?.volumeTypeName,
                        volumeName: values?.volumeName
                    )
                    let isSupportedNetworkVolume = ShareProtocol.allCases.contains {
                        info.matchesProtocol($0)
                    }
                    return isSupportedNetworkVolume ? info : nil
                }
            }.value
        }
    }

    func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo? {
        let expectedHost = share.normalizedHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let expectedPath = share.normalizedSharePath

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
                let terminal = share.terminalShareSegment
                let urlMatchesName = volume.url.lastPathComponent.caseInsensitiveCompare(terminal) == .orderedSame
                let volNameMatches = volume.volumeName?.caseInsensitiveCompare(terminal) == .orderedSame
                if (urlMatchesName || volNameMatches) && !expectedHost.isEmpty {
                    let fromContainsHost = volume.mountFromLocation?.localizedCaseInsensitiveContains(expectedHost) ?? false
                    let remountContainsHost = volume.remountURL?.host?.localizedCaseInsensitiveCompare(expectedHost) == .orderedSame
                    return fromContainsHost || remountContainsHost
                }
            }

            return false
        }
    }

    func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval = 2.0) async -> Bool {
        let path = url.standardizedFileURL.path
        return await AsyncTimeout.run(seconds: timeoutSeconds, fallback: false) {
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
        password: String?
    ) async -> MountAttemptOutcome {
        await Task.detached(priority: .utility) {
            let openOptions = NSMutableDictionary()
            openOptions[kNAUIOptionKey] = kNAUIOptionNoUI
            openOptions[kNetFSAllowSubMountsKey] = true

            let mountOptions = NSMutableDictionary()
            mountOptions[kNetFSSoftMountKey] = true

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

            return MountAttemptOutcome(status: status, mountPoints: mountedURLs)
        }.value
    }

    func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool {
        let standardizedURL = url.standardizedFileURL
        return await Task.detached(priority: .utility) {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: standardizedURL)
                return true
            } catch {
                guard forceOnFailure else {
                    return false
                }
                let result = standardizedURL.path.withCString { cPath in
                    Darwin.unmount(cPath, MNT_FORCE)
                }
                return result == 0
            }
        }.value
    }

    func formatMountError(_ status: Int32) -> String {
        switch status {
        case EACCES, EPERM:
            return String(localized: "Authentication failed or permission denied (\(status))")
        case EAUTH:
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
            return String(localized: "Share URL invalid or server unreachable (\(status))")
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
            return actualPath.isEmpty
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
            return pathPart.isEmpty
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
