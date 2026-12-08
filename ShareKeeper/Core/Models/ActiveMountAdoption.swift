import Foundation

/// Explains why an active network mount cannot be adopted into ShareKeeper.
nonisolated enum ActiveMountIneligibilityReason: Equatable, Hashable, Sendable {
    case alreadyConfigured(existingDisplayName: String)
    case missingProtocolDetails
    case missingHost
    case missingRequiredPath(protocolType: ShareProtocol)
    case invalidConfiguration

    var message: String {
        switch self {
        case let .alreadyConfigured(existingDisplayName):
            return String(localized: "Already configured in ShareKeeper as “\(existingDisplayName)”.")
        case .missingProtocolDetails:
            return String(localized: "Cannot adopt: could not determine whether this WebDAV mount uses HTTP or HTTPS, or its server address.")
        case .missingHost:
            return String(localized: "Cannot adopt: server host could not be determined from this mount.")
        case let .missingRequiredPath(protocolType):
            return String(localized: "Cannot adopt: required \(protocolType.sharePathLabel.lowercased()) could not be determined from this mount.")
        case .invalidConfiguration:
            return String(localized: "Cannot adopt: required connection details could not be determined.")
        }
    }

    var shortBadge: String {
        switch self {
        case .alreadyConfigured:
            return String(localized: "Already Added")
        case .missingProtocolDetails, .missingHost, .missingRequiredPath, .invalidConfiguration:
            return String(localized: "Incomplete")
        }
    }
}

/// Active network volume inspected for potential one-at-a-time adoption into ShareKeeper.
nonisolated struct ActiveMountCandidate: Identifiable, Equatable, Hashable, Sendable {
    var id: String {
        mountPoint.standardizedFileURL.path
    }

    let volume: MountedVolumeInfo
    let detectedProtocol: ShareProtocol
    let suggestedConfig: ShareConfig?
    let ineligibilityReason: ActiveMountIneligibilityReason?
    let usesAppleIDAuth: Bool

    init(
        volume: MountedVolumeInfo,
        detectedProtocol: ShareProtocol,
        suggestedConfig: ShareConfig?,
        ineligibilityReason: ActiveMountIneligibilityReason?,
        usesAppleIDAuth: Bool = false
    ) {
        self.volume = volume
        self.detectedProtocol = detectedProtocol
        self.suggestedConfig = suggestedConfig
        self.ineligibilityReason = ineligibilityReason
        self.usesAppleIDAuth = usesAppleIDAuth
    }

    var mountPoint: URL {
        volume.url
    }

    var isAdoptable: Bool {
        suggestedConfig != nil && ineligibilityReason == nil
    }

    var displayName: String {
        let candidates = [volume.volumeName, mountPoint.lastPathComponent]
        for raw in candidates {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return suggestedConfig?.effectiveDisplayName ?? mountPoint.path
    }

    var destinationSummary: String {
        suggestedConfig?.destinationSummary ?? mountPoint.path
    }
}

/// Inspects mounted network volumes, extracts connection details for supported protocols,
/// detects duplicates against configured shares, and explains non-adoptable mounts.
nonisolated enum ActiveMountInspector {
    private struct ParsedSourceDetails {
        var host: String?
        var portOverride: UInt16?
        var sharePath: String?
        var username: String?
        var explicitGuest: Bool = false
        var usesAppleIDAuth: Bool = false
    }

    static func inspect(
        volumes: [MountedVolumeInfo],
        existingShares: [ShareConfig],
        trackedMountPoints: [UUID: [URL]],
        mounter: any ShareMounting
    ) -> [ActiveMountCandidate] {
        let inspected = volumes.compactMap { volume in
            inspectVolume(
                volume,
                existingShares: existingShares,
                trackedMountPoints: trackedMountPoints,
                mounter: mounter
            )
        }

        return inspected.sorted { lhs, rhs in
            if lhs.isAdoptable != rhs.isAdoptable {
                return lhs.isAdoptable && !rhs.isAdoptable
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.mountPoint.path < rhs.mountPoint.path
        }
    }

    static func inspectVolume(
        _ volume: MountedVolumeInfo,
        existingShares: [ShareConfig],
        trackedMountPoints: [UUID: [URL]],
        mounter: any ShareMounting
    ) -> ActiveMountCandidate? {
        guard volume.isLocal != true else {
            return nil
        }

        guard let protocolResolution = detectProtocol(for: volume) else {
            return nil
        }

        let detectedProtocol = protocolResolution.protocolType
        if protocolResolution.indeterminateWebDAVScheme {
            let duplicate = findDuplicateShare(
                for: volume,
                candidateConfig: nil,
                existingShares: existingShares,
                trackedMountPoints: trackedMountPoints,
                mounter: mounter
            )
            let reason: ActiveMountIneligibilityReason = duplicate.map {
                .alreadyConfigured(existingDisplayName: $0.effectiveDisplayName)
            } ?? .missingProtocolDetails

            return ActiveMountCandidate(
                volume: volume,
                detectedProtocol: detectedProtocol,
                suggestedConfig: nil,
                ineligibilityReason: reason
            )
        }

        let fromRemount = volume.remountURL.flatMap { parseURL($0, protocolType: detectedProtocol) }
        let fromLocation = volume.mountFromLocation.flatMap { parseMountFromLocation($0, protocolType: detectedProtocol) }

        let rawHost = firstNonEmpty(fromRemount?.host, fromLocation?.host) ?? ""
        let cleanedHost = ShareProtocol.normalizeHostInput(rawHost)

        let portOverride = fromRemount?.portOverride ?? fromLocation?.portOverride
        let normalizedPath = preferredSharePath(fromRemount?.sharePath, fromLocation?.sharePath) ?? ""

        let rawUsername = firstNonEmpty(fromRemount?.username, fromLocation?.username) ?? ""
        let explicitGuest = (fromRemount?.explicitGuest ?? false) || (fromLocation?.explicitGuest ?? false)
        let detectedAppleIDAuth = (fromRemount?.usesAppleIDAuth ?? false) || (fromLocation?.usesAppleIDAuth ?? false)

        let isGuest: Bool
        let resolvedUsername: String
        if explicitGuest {
            isGuest = true
            resolvedUsername = ""
        } else if rawUsername.isEmpty {
            isGuest = detectedAppleIDAuth ? false : detectedProtocol.defaultGuestMode
            resolvedUsername = ""
        } else {
            isGuest = false
            resolvedUsername = rawUsername
        }
        let usesAppleIDAuth = detectedAppleIDAuth && resolvedUsername.isEmpty && !isGuest

        let failureReason: ActiveMountIneligibilityReason?
        let candidateConfig: ShareConfig?

        if cleanedHost.isEmpty {
            failureReason = .missingHost
            candidateConfig = nil
        } else if detectedProtocol.requiresSharePath && normalizedPath.isEmpty {
            failureReason = .missingRequiredPath(protocolType: detectedProtocol)
            candidateConfig = nil
        } else {
            let display = [volume.volumeName, volume.url.lastPathComponent]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""

            let built = ShareConfig(
                displayName: display.isEmpty ? cleanedHost : display,
                protocolType: detectedProtocol,
                host: cleanedHost,
                portOverride: portOverride,
                sharePath: normalizedPath,
                username: resolvedUsername,
                isGuestOrAnonymous: isGuest
            )

            if built.isValidConfiguration {
                failureReason = nil
                candidateConfig = built
            } else {
                failureReason = .invalidConfiguration
                candidateConfig = nil
            }
        }

        let duplicate = findDuplicateShare(
            for: volume,
            candidateConfig: candidateConfig,
            existingShares: existingShares,
            trackedMountPoints: trackedMountPoints,
            mounter: mounter
        )

        let finalReason: ActiveMountIneligibilityReason?
        if let duplicate {
            finalReason = .alreadyConfigured(existingDisplayName: duplicate.effectiveDisplayName)
        } else {
            finalReason = failureReason
        }

        return ActiveMountCandidate(
            volume: volume,
            detectedProtocol: detectedProtocol,
            suggestedConfig: candidateConfig,
            ineligibilityReason: finalReason,
            usesAppleIDAuth: usesAppleIDAuth
        )
    }

    // MARK: - Duplicate Detection

    private static func findDuplicateShare(
        for volume: MountedVolumeInfo,
        candidateConfig: ShareConfig?,
        existingShares: [ShareConfig],
        trackedMountPoints: [UUID: [URL]],
        mounter: any ShareMounting
    ) -> ShareConfig? {
        if let candidateConfig {
            let candidateKeys = Set(candidateConfig.destinationKeys)
            if let keyMatch = existingShares.first(where: {
                !Set($0.destinationKeys).isDisjoint(with: candidateKeys)
            }) {
                return keyMatch
            }
        }

        let standardizedMount = volume.url.standardizedFileURL
        if let trackedMatch = existingShares.first(where: { share in
            (trackedMountPoints[share.id] ?? []).contains {
                $0.standardizedFileURL == standardizedMount
            }
        }) {
            return trackedMatch
        }

        if let volumeMatch = existingShares.first(where: { share in
            !share.isServerRoot && share.normalizedSharePaths.contains { path in
                mounter.matchingVolume(
                    for: share,
                    sharePath: path,
                    trackedMountPoint: nil,
                    among: [volume]
                ) != nil
            }
        }) {
            return volumeMatch
        }

        return nil
    }

    // MARK: - Protocol & Metadata Parsing

    private static func detectProtocol(
        for volume: MountedVolumeInfo
    ) -> (protocolType: ShareProtocol, indeterminateWebDAVScheme: Bool)? {
        if let scheme = volume.remountURL?.scheme?.lowercased(),
           let proto = protocolForScheme(scheme),
           volume.matchesProtocol(proto) {
            return (proto, false)
        }

        if let fromLocation = volume.mountFromLocation,
           let schemeRange = fromLocation.range(of: "://") {
            let scheme = String(fromLocation[..<schemeRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let proto = protocolForScheme(scheme),
               volume.matchesProtocol(proto) {
                return (proto, false)
            }
        }

        if volume.matchesProtocol(.smb) {
            return (.smb, false)
        }
        if volume.matchesProtocol(.nfs) {
            return (.nfs, false)
        }
        if volume.matchesProtocol(.ftp) {
            return (.ftp, false)
        }
        if volume.matchesProtocol(.webdav) {
            return (.webdav, true)
        }

        return nil
    }

    private static func protocolForScheme(_ scheme: String) -> ShareProtocol? {
        switch scheme {
        case "smb", "cifs":
            return .smb
        case "ftp":
            return .ftp
        case "nfs":
            return .nfs
        case "http":
            return .webdav
        case "https":
            return .webdavs
        default:
            return nil
        }
    }

    private static func parseURL(_ url: URL, protocolType: ShareProtocol) -> ParsedSourceDetails? {
        if let scheme = url.scheme?.lowercased(),
           let schemeProto = protocolForScheme(scheme) {
            let sameFamily = (schemeProto == protocolType)
                || (protocolType == .webdav && schemeProto == .webdavs)
                || (protocolType == .webdavs && schemeProto == .webdav)
            guard sameFamily else { return nil }
        }

        var details = ParsedSourceDetails()
        if let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            details.host = host
        }

        if let port = url.port, port > 0, port <= Int(UInt16.max) {
            let resolvedPort = UInt16(port)
            if resolvedPort != protocolType.defaultPort {
                details.portOverride = resolvedPort
            }
        }

        let path = ShareProtocol.normalizeSharePathInput(url.path)
        if !path.isEmpty {
            details.sharePath = path
        }

        if let rawUser = url.user?.trimmingCharacters(in: .whitespacesAndNewlines), !rawUser.isEmpty {
            let cleanUser = (rawUser.removingPercentEncoding ?? rawUser)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let hasEmptyPassword = components?.password?.isEmpty ?? false
            if isAppleIDPrincipal(cleanUser) {
                details.usesAppleIDAuth = true
            } else if isGuestSentinel(username: cleanUser, hasEmptyPasswordColon: hasEmptyPassword, protocolType: protocolType) {
                details.explicitGuest = true
            } else {
                details.username = cleanUser
            }
        }

        return details
    }

    private static func parseMountFromLocation(
        _ rawLocation: String,
        protocolType: ShareProtocol
    ) -> ParsedSourceDetails? {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.contains("://") {
            if let parsedURL = URL(string: trimmed), parsedURL.host != nil {
                return parseURL(parsedURL, protocolType: protocolType)
            }
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let parsedURL = URL(string: encoded),
               parsedURL.host != nil {
                return parseURL(parsedURL, protocolType: protocolType)
            }
        }

        if protocolType == .nfs {
            return parseNFSExport(trimmed)
        }

        if protocolType == .smb, trimmed.hasPrefix("//") {
            return parseSMBUNC(trimmed, protocolType: protocolType)
        }

        return nil
    }

    private static func parseNFSExport(_ raw: String) -> ParsedSourceDetails? {
        let hostPart: String
        let pathPart: String

        if raw.hasPrefix("["), let closeBracket = raw.firstIndex(of: "]") {
            let afterBracket = raw[raw.index(after: closeBracket)...]
            guard afterBracket.hasPrefix(":") else { return nil }
            hostPart = String(raw[...closeBracket])
            pathPart = String(afterBracket.dropFirst())
        } else if let colonIndex = raw.firstIndex(of: ":") {
            hostPart = String(raw[..<colonIndex])
            pathPart = String(raw[raw.index(after: colonIndex)...])
        } else {
            return nil
        }

        let cleanHost = ShareProtocol.normalizeHostInput(hostPart)
        guard !cleanHost.isEmpty else { return nil }

        let decodedPath = pathPart.removingPercentEncoding ?? pathPart
        let cleanPath = ShareProtocol.normalizeSharePathInput(decodedPath)

        return ParsedSourceDetails(
            host: cleanHost,
            portOverride: nil,
            sharePath: cleanPath.isEmpty ? nil : cleanPath,
            username: nil,
            explicitGuest: false
        )
    }

    private static func parseSMBUNC(_ raw: String, protocolType: ShareProtocol) -> ParsedSourceDetails? {
        let withoutSlashes = String(raw.dropFirst(2))
        guard !withoutSlashes.isEmpty else { return nil }

        let authority: String
        let rawPath: String
        if let slashIndex = withoutSlashes.firstIndex(of: "/") {
            authority = String(withoutSlashes[..<slashIndex])
            rawPath = String(withoutSlashes[withoutSlashes.index(after: slashIndex)...])
        } else {
            authority = withoutSlashes
            rawPath = ""
        }

        var username: String?
        var explicitGuest = false
        var usesAppleIDAuth = false
        let hostPort: String
        if let atIndex = authority.lastIndex(of: "@") {
            let userInfo = String(authority[..<atIndex])
            hostPort = String(authority[authority.index(after: atIndex)...])

            let rawUser: String
            let hasEmptyPasswordColon: Bool
            if let colonIndex = userInfo.firstIndex(of: ":") {
                rawUser = String(userInfo[..<colonIndex])
                let rawPass = String(userInfo[userInfo.index(after: colonIndex)...])
                hasEmptyPasswordColon = rawPass.isEmpty
            } else {
                rawUser = userInfo
                hasEmptyPasswordColon = false
            }

            let decodedUser = (rawUser.removingPercentEncoding ?? rawUser)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !decodedUser.isEmpty {
                if isAppleIDPrincipal(decodedUser) {
                    usesAppleIDAuth = true
                } else if isGuestSentinel(
                    username: decodedUser,
                    hasEmptyPasswordColon: hasEmptyPasswordColon,
                    protocolType: protocolType
                ) {
                    explicitGuest = true
                } else {
                    username = decodedUser
                }
            }
        } else {
            hostPort = authority
        }

        let cleanHost = ShareProtocol.normalizeHostInput(hostPort)
        guard !cleanHost.isEmpty else { return nil }

        var portOverride: UInt16?
        if let inlinePort = ShareProtocol.extractInlinePort(from: hostPort),
           inlinePort != protocolType.defaultPort {
            portOverride = inlinePort
        }

        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let cleanPath = ShareProtocol.normalizeSharePathInput(decodedPath)

        return ParsedSourceDetails(
            host: cleanHost,
            portOverride: portOverride,
            sharePath: cleanPath.isEmpty ? nil : cleanPath,
            username: username,
            explicitGuest: explicitGuest,
            usesAppleIDAuth: usesAppleIDAuth
        )
    }

    private static func isAppleIDPrincipal(_ username: String) -> Bool {
        let lower = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("com.apple.idms.appleid.") || lower == "com.apple.idms.appleid"
    }

    private static func isGuestSentinel(
        username: String,
        hasEmptyPasswordColon: Bool,
        protocolType: ShareProtocol
    ) -> Bool {
        let lower = username.lowercased()
        switch protocolType {
        case .smb:
            return lower == "guest" || (username == "GUEST" && hasEmptyPasswordColon)
        case .ftp:
            return lower == "anonymous" || lower == "guest"
        case .nfs, .webdav, .webdavs:
            return lower == "guest" || lower == "anonymous"
        }
    }

    private static func preferredSharePath(_ remountPath: String?, _ locationPath: String?) -> String? {
        let cleanRemount = remountPath
            .map { ShareProtocol.normalizeSharePathInput($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let cleanLocation = locationPath
            .map { ShareProtocol.normalizeSharePathInput($0) }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch (cleanRemount, cleanLocation) {
        case let (.some(remount), .some(location)):
            let lowerRemount = remount.lowercased()
            let lowerLocation = location.lowercased()
            // Some macOS mount reports truncate `remountURL` to the parent share root
            // (`route`) while `mountFromLocation` keeps the mounted subpath (`route/media`).
            if lowerLocation.hasPrefix(lowerRemount + "/") {
                return location
            }
            if lowerRemount.hasPrefix(lowerLocation + "/") {
                return remount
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

    private static func firstNonEmpty(_ lhs: String?, _ rhs: String?) -> String? {
        if let lhs, !lhs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return lhs
        }
        if let rhs, !rhs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return rhs
        }
        return nil
    }
}
