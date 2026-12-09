import Foundation

/// Metadata describing an active mounted network volume discovered via `FileManager`.
nonisolated struct MountedVolumeInfo: Equatable, Hashable, Sendable {
    let url: URL
    let remountURL: URL?
    let mountFromLocation: String?
    let volumeTypeName: String?
    let volumeName: String?
    let isLocal: Bool?

    init(
        url: URL,
        remountURL: URL? = nil,
        mountFromLocation: String? = nil,
        volumeTypeName: String? = nil,
        volumeName: String? = nil,
        isLocal: Bool? = nil
    ) {
        self.url = url.standardizedFileURL
        self.remountURL = remountURL
        self.mountFromLocation = mountFromLocation
        self.volumeTypeName = volumeTypeName
        self.volumeName = volumeName
        self.isLocal = isLocal
    }

    /// Returns whether this mounted volume belongs to the requested protocol family.
    func matchesProtocol(_ protocolType: ShareProtocol) -> Bool {
        if isLocal == true {
            return false
        }

        let lowerType = volumeTypeName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let lowerScheme = remountURL?.scheme?.lowercased() ?? ""
        let lowerFrom = mountFromLocation?.lowercased() ?? ""

        switch protocolType {
        case .smb:
            let typeMatches = lowerType.contains("smb") || lowerType.contains("cifs")
            let allowsHeuristic = lowerType.isEmpty || typeMatches
            return typeMatches
                || (allowsHeuristic && (lowerScheme == "smb" || lowerScheme == "cifs" || lowerFrom.hasPrefix("//")))
        case .ftp:
            let typeMatches = lowerType.contains("ftp")
            let allowsHeuristic = lowerType.isEmpty || typeMatches
            return typeMatches
                || (allowsHeuristic && (lowerScheme == "ftp" || lowerFrom.hasPrefix("ftp://")))
        case .nfs:
            let typeMatches = lowerType.contains("nfs")
            let allowsHeuristic = lowerType.isEmpty || typeMatches
            return typeMatches
                || (allowsHeuristic && (lowerScheme == "nfs" || (lowerFrom.contains(":/") && !lowerFrom.contains("://"))))
        case .webdav, .webdavs:
            let typeMatches = lowerType.contains("webdav")
            let allowsHeuristic = lowerType.isEmpty || typeMatches
            return typeMatches
                || (allowsHeuristic && (lowerScheme == "http" || lowerScheme == "https" || lowerFrom.hasPrefix("http://") || lowerFrom.hasPrefix("https://")))
        }
    }
}

/// Result returned by a single `NetFSMountURLAsync` mount attempt.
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
    nonisolated func matchingVolume(
        for share: ShareConfig,
        sharePath: String,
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
