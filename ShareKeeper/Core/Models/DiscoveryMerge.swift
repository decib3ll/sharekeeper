import Foundation

/// Indicates whether a discovered server candidate came from a live Bonjour scan or the
/// persisted offline cache.
nonisolated enum DiscoverySource: Equatable, Hashable, Sendable {
    case live
    case cached(lastSeen: Date)
}

/// Describes whether a discovered server's destination(s) already exist in `ShareConfig`.
nonisolated enum DiscoveryConfigurationMatch: Equatable, Hashable, Sendable {
    /// All known target destinations on this server are already configured in ShareKeeper.
    case exact(existingDisplayName: String)
    /// At least one other share on this host/protocol/port is configured, though additional
    /// shares on the same server may still be added.
    case partial(existingDisplayNames: [String])
}

/// Unified, pure representation of a discovered or cached network server merged against
/// configured shares.
nonisolated struct DiscoveredServerCandidate: Identifiable, Equatable, Hashable, Sendable {
    let source: DiscoverySource
    let protocolType: ShareProtocol
    let host: String
    let port: UInt16
    let instanceName: String
    let candidatePaths: [String]
    let availableCandidatePaths: [String]
    let configurationMatch: DiscoveryConfigurationMatch?

    var id: String { discoveryKey }

    var discoveryKey: String {
        DiscoveryKey.make(protocolType: protocolType, host: host, port: port)
    }

    var effectivePort: UInt16 {
        port > 0 ? port : protocolType.defaultPort
    }

    var portOverride: UInt16? {
        effectivePort != protocolType.defaultPort ? effectivePort : nil
    }

    var displayTitle: String {
        instanceName.isEmpty ? host : instanceName
    }

    var isLive: Bool {
        if case .live = source {
            return true
        }
        return false
    }

    var isStale: Bool {
        if case .cached = source {
            return true
        }
        return false
    }

    var lastSeenDate: Date? {
        if case let .cached(lastSeen) = source {
            return lastSeen
        }
        return nil
    }

    var isAlreadyConfigured: Bool {
        if case .exact = configurationMatch {
            return true
        }
        return false
    }

    var isSelectable: Bool {
        !isAlreadyConfigured
    }

    var defaultSharePath: String {
        availableCandidatePaths.first ?? ""
    }

    var statusBadgeText: String? {
        if case .exact = configurationMatch {
            return String(localized: "Already Added")
        }
        if case let .cached(lastSeen) = source {
            return DiscoveryMerge.lastSeenBadge(for: lastSeen)
        }
        return nil
    }

    func lastSeenBadgeText(formattedWith formatter: DateFormatter? = nil) -> String? {
        guard case let .cached(lastSeen) = source else {
            return nil
        }
        return DiscoveryMerge.lastSeenBadge(for: lastSeen, formattedWith: formatter)
    }

    func destinationSummary(sharePath: String? = nil) -> String {
        if let sharePath {
            let clean = ShareProtocol.normalizeSharePathInput(sharePath)
            return destinationSummary(sharePaths: clean.isEmpty ? [] : [clean])
        }
        return destinationSummary(sharePaths: defaultSharePath.isEmpty ? [] : [defaultSharePath])
    }

    func destinationSummary(sharePaths: [String]) -> String {
        let hostPart = portOverride.map { "\(host):\($0)" } ?? host
        let cleanPaths = DiscoveryKey.normalizePathHints(sharePaths)
        if cleanPaths.isEmpty {
            return hostPart
        }
        if cleanPaths.count == 1 {
            return "\(hostPart)/\(cleanPaths[0])"
        }
        return "\(hostPart) (\(cleanPaths.joined(separator: ", ")))"
    }

    func makeDraftConfig(
        sharePath: String,
        displayNameOverride: String? = nil,
        username: String = "",
        isGuestOrAnonymous: Bool = false
    ) -> ShareConfig {
        let clean = ShareProtocol.normalizeSharePathInput(sharePath)
        return makeDraftConfig(
            sharePaths: clean.isEmpty ? [] : [clean],
            displayNameOverride: displayNameOverride,
            username: username,
            isGuestOrAnonymous: isGuestOrAnonymous
        )
    }

    func makeDraftConfig(
        sharePaths: [String],
        displayNameOverride: String? = nil,
        username: String = "",
        isGuestOrAnonymous: Bool = false
    ) -> ShareConfig {
        let normalizedPaths = DiscoveryKey.normalizePathHints(sharePaths)
        let trimmedOverride = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmedOverride.isEmpty
            ? DiscoveryMerge.suggestedDisplayName(
                instanceName: instanceName,
                host: host,
                sharePaths: normalizedPaths
            )
            : trimmedOverride
        return ShareConfig(
            displayName: resolvedName,
            protocolType: protocolType,
            host: host,
            portOverride: portOverride,
            sharePaths: normalizedPaths,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            isGuestOrAnonymous: isGuestOrAnonymous
        )
    }

    var asDiscoveredServer: DiscoveredServer {
        DiscoveredServer(
            protocolType: protocolType,
            host: host,
            port: effectivePort,
            instanceName: instanceName,
            candidatePaths: candidatePaths
        )
    }
}

/// Sectioned discovery snapshot powering the Configuration Assistant sheet.
nonisolated struct DiscoveryMergeSnapshot: Equatable, Sendable {
    let mountedCandidates: [ActiveMountCandidate]
    let liveCandidates: [DiscoveredServerCandidate]
    let cachedCandidates: [DiscoveredServerCandidate]

    var isEmpty: Bool {
        mountedCandidates.isEmpty && liveCandidates.isEmpty && cachedCandidates.isEmpty
    }
}

/// Pure, Bonjour-free merge, deduplication, stale-badge, and draft-building logic.
nonisolated enum DiscoveryMerge {
    private static let defaultLastSeenFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// Merges active mounted candidates, live Bonjour discoveries, cached entries, and
    /// configured shares into the three Configuration Assistant sections.
    ///
    /// - Existing `mountedCandidates` keep their exact adoption eligibility and order.
    /// - Live servers deduplicate by `protocol|host|port` and supersede cached entries.
    /// - Expired cache entries (`now - lastSeen >= ttlSeconds`) are excluded when `ttlSeconds`
    ///   is provided.
    static func merge(
        mountedCandidates: [ActiveMountCandidate],
        liveServers: [DiscoveredServer],
        cachedEntries: [DiscoveryCacheEntry],
        existingShares: [ShareConfig],
        now: Date = Date(),
        ttlSeconds: TimeInterval = DiscoveryCacheStore.defaultTTLSeconds
    ) -> DiscoveryMergeSnapshot {
        let configuredIndex = ConfiguredIndex(shares: existingShares)

        var liveByKey: [String: DiscoveredServer] = [:]
        for server in liveServers {
            let key = server.discoveryKey
            if let existing = liveByKey[key] {
                let mergedName = server.instanceName.isEmpty ? existing.instanceName : server.instanceName
                let mergedPaths = DiscoveryKey.normalizePathHints(existing.candidatePaths + server.candidatePaths)
                liveByKey[key] = DiscoveredServer(
                    protocolType: existing.protocolType,
                    host: existing.host,
                    port: existing.effectivePort,
                    instanceName: mergedName,
                    candidatePaths: mergedPaths
                )
            } else {
                liveByKey[key] = server
            }
        }

        let liveCandidates = liveByKey.values
            .map { server in
                makeCandidate(
                    source: .live,
                    protocolType: server.protocolType,
                    host: server.host,
                    port: server.effectivePort,
                    instanceName: server.instanceName,
                    candidatePaths: server.candidatePaths,
                    configuredIndex: configuredIndex
                )
            }
            .sorted(by: compareLiveCandidates)

        let liveKeys = Set(liveByKey.keys)
        var cachedByKey: [String: DiscoveryCacheEntry] = [:]
        for entry in cachedEntries {
            let key = entry.discoveryKey
            guard !liveKeys.contains(key) else { continue }
            guard now.timeIntervalSince(entry.lastSeen) < ttlSeconds else { continue }
            if let existing = cachedByKey[key] {
                if entry.lastSeen >= existing.lastSeen {
                    cachedByKey[key] = entry
                }
            } else {
                cachedByKey[key] = entry
            }
        }

        let cachedCandidates = cachedByKey.values
            .map { entry in
                makeCandidate(
                    source: .cached(lastSeen: entry.lastSeen),
                    protocolType: entry.protocolType,
                    host: entry.host,
                    port: entry.effectivePort,
                    instanceName: entry.instanceName,
                    candidatePaths: entry.candidatePaths,
                    configuredIndex: configuredIndex
                )
            }
            .sorted(by: compareCachedCandidates)

        return DiscoveryMergeSnapshot(
            mountedCandidates: mountedCandidates,
            liveCandidates: liveCandidates,
            cachedCandidates: cachedCandidates
        )
    }

    static func canonicalDestinationKey(
        protocolType: ShareProtocol,
        host: String,
        port: UInt16?,
        sharePath: String
    ) -> String {
        let serverKey = DiscoveryKey.make(protocolType: protocolType, host: host, port: port)
        return "\(serverKey)|\(ShareConfig.pathKey(for: sharePath))"
    }

    static func suggestedDisplayName(
        instanceName: String,
        host: String,
        sharePath: String
    ) -> String {
        let clean = ShareProtocol.normalizeSharePathInput(sharePath)
        return suggestedDisplayName(
            instanceName: instanceName,
            host: host,
            sharePaths: clean.isEmpty ? [] : [clean]
        )
    }

    static func suggestedDisplayName(
        instanceName: String,
        host: String,
        sharePaths: [String]
    ) -> String {
        let trimmedInstance = instanceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverLabel = trimmedInstance.isEmpty ? DiscoveryKey.normalizeHost(host) : trimmedInstance
        let cleanPaths = DiscoveryKey.normalizePathHints(sharePaths)
        guard !cleanPaths.isEmpty else {
            return serverLabel
        }
        if cleanPaths.count == 1 {
            return "\(serverLabel) · \(cleanPaths[0])"
        }
        if cleanPaths.count <= 3 {
            return "\(serverLabel) (\(cleanPaths.joined(separator: ", ")))"
        }
        let head = cleanPaths.prefix(2).joined(separator: ", ")
        return "\(serverLabel) (\(head) +\(cleanPaths.count - 2))"
    }

    static func lastSeenBadge(
        for date: Date,
        formattedWith formatter: DateFormatter? = nil
    ) -> String {
        let formatted = (formatter ?? defaultLastSeenFormatter).string(from: date)
        return String(localized: "Last seen \(formatted)")
    }

    // MARK: - Private Helpers

    private struct ConfiguredIndex {
        let byDestinationKey: [String: ShareConfig]
        let byServerKey: [String: [ShareConfig]]

        init(shares: [ShareConfig]) {
            var destMap: [String: ShareConfig] = [:]
            var serverMap: [String: [ShareConfig]] = [:]

            for share in shares {
                let serverKey = DiscoveryKey.make(
                    protocolType: share.protocolType,
                    host: share.normalizedHost,
                    port: share.effectivePort
                )
                serverMap[serverKey, default: []].append(share)

                for path in share.targetPaths {
                    let destKey = DiscoveryMerge.canonicalDestinationKey(
                        protocolType: share.protocolType,
                        host: share.normalizedHost,
                        port: share.effectivePort,
                        sharePath: path
                    )
                    if destMap[destKey] == nil {
                        destMap[destKey] = share
                    }
                }
            }

            self.byDestinationKey = destMap
            self.byServerKey = serverMap
        }
    }

    private static func makeCandidate(
        source: DiscoverySource,
        protocolType: ShareProtocol,
        host: String,
        port: UInt16,
        instanceName: String,
        candidatePaths: [String],
        configuredIndex: ConfiguredIndex
    ) -> DiscoveredServerCandidate {
        let serverKey = DiscoveryKey.make(protocolType: protocolType, host: host, port: port)
        let normalizedHints = DiscoveryKey.normalizePathHints(candidatePaths)

        var availablePaths: [String] = []
        var exactMatchesForHints: [ShareConfig] = []

        for path in normalizedHints {
            let destKey = canonicalDestinationKey(
                protocolType: protocolType,
                host: host,
                port: port,
                sharePath: path
            )
            if let match = configuredIndex.byDestinationKey[destKey] {
                exactMatchesForHints.append(match)
            } else {
                availablePaths.append(path)
            }
        }

        let match: DiscoveryConfigurationMatch?
        if !normalizedHints.isEmpty {
            if availablePaths.isEmpty, let firstMatch = exactMatchesForHints.first {
                match = .exact(existingDisplayName: firstMatch.effectiveDisplayName)
            } else if let onServer = configuredIndex.byServerKey[serverKey], !onServer.isEmpty {
                match = .partial(existingDisplayNames: deduplicatedDisplayNames(onServer))
            } else {
                match = nil
            }
        } else {
            let rootDestKey = "\(serverKey)|"
            if let rootMatch = configuredIndex.byDestinationKey[rootDestKey] {
                match = .exact(existingDisplayName: rootMatch.effectiveDisplayName)
            } else if let onServer = configuredIndex.byServerKey[serverKey], !onServer.isEmpty {
                match = .partial(existingDisplayNames: deduplicatedDisplayNames(onServer))
            } else {
                match = nil
            }
        }

        return DiscoveredServerCandidate(
            source: source,
            protocolType: protocolType,
            host: host,
            port: port,
            instanceName: instanceName,
            candidatePaths: normalizedHints,
            availableCandidatePaths: availablePaths,
            configurationMatch: match
        )
    }

    private static func deduplicatedDisplayNames(_ shares: [ShareConfig]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for share in shares {
            let name = share.effectiveDisplayName
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    private static func compareLiveCandidates(
        lhs: DiscoveredServerCandidate,
        rhs: DiscoveredServerCandidate
    ) -> Bool {
        if lhs.isSelectable != rhs.isSelectable {
            return lhs.isSelectable && !rhs.isSelectable
        }
        let titleOrder = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
        if titleOrder != .orderedSame {
            return titleOrder == .orderedAscending
        }
        return lhs.discoveryKey < rhs.discoveryKey
    }

    private static func compareCachedCandidates(
        lhs: DiscoveredServerCandidate,
        rhs: DiscoveredServerCandidate
    ) -> Bool {
        if lhs.isSelectable != rhs.isSelectable {
            return lhs.isSelectable && !rhs.isSelectable
        }
        let lhsDate = lhs.lastSeenDate ?? .distantPast
        let rhsDate = rhs.lastSeenDate ?? .distantPast
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        let titleOrder = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
        if titleOrder != .orderedSame {
            return titleOrder == .orderedAscending
        }
        return lhs.discoveryKey < rhs.discoveryKey
    }
}
