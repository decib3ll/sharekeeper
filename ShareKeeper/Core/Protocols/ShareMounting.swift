import Foundation

/// Metadata describing an active mounted network volume discovered via `FileManager`.
nonisolated struct MountedVolumeInfo: Sendable {
    let url: URL
    let remountURL: URL?
    let mountFromLocation: String?
    let volumeTypeName: String?
    let volumeName: String?

    /// Returns whether this mounted volume belongs to the requested protocol family.
    func matchesProtocol(_ protocolType: ShareProtocol) -> Bool {
        let lowerType = volumeTypeName?.lowercased() ?? ""
        let lowerScheme = remountURL?.scheme?.lowercased() ?? ""
        let lowerFrom = mountFromLocation?.lowercased() ?? ""

        switch protocolType {
        case .smb:
            return lowerType.contains("smb")
                || lowerScheme == "smb"
                || lowerScheme == "cifs"
                || lowerFrom.hasPrefix("//")
        case .ftp:
            return lowerType.contains("ftp")
                || lowerScheme == "ftp"
                || lowerFrom.hasPrefix("ftp://")
        case .nfs:
            return lowerType.contains("nfs")
                || lowerScheme == "nfs"
                || (lowerFrom.contains(":/") && !lowerFrom.contains("://"))
        case .webdav, .webdavs:
            return lowerType.contains("webdav")
                || lowerScheme == "http"
                || lowerScheme == "https"
                || lowerFrom.hasPrefix("http://")
                || lowerFrom.hasPrefix("https://")
        }
    }
}

/// Result returned by a single `NetFSMountURLSync` invocation.
nonisolated struct MountAttemptOutcome: Sendable {
    let status: Int32
    let mountPoints: [URL]
}

/// Protocol abstracting native macOS network filesystem discovery, mounting, responsiveness checks, and unmounting.
protocol ShareMounting: Sendable {
    nonisolated func discoverMountedNetworkVolumes() async -> [MountedVolumeInfo]
    nonisolated func matchingVolume(
        for share: ShareConfig,
        trackedMountPoint: URL?,
        among volumes: [MountedVolumeInfo]
    ) -> MountedVolumeInfo?
    nonisolated func isMountResponsive(at url: URL, timeoutSeconds: TimeInterval) async -> Bool
    nonisolated func mountShare(
        url: URL,
        username: String?,
        password: String?,
        isGuest: Bool
    ) async -> MountAttemptOutcome
    nonisolated func unmountVolume(at url: URL, forceOnFailure: Bool) async -> Bool
    nonisolated func formatMountError(_ status: Int32, isGuest: Bool) -> String
}
