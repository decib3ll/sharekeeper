import Foundation

/// Persisted local-network discovery cache entry stored in `DiscoveryCache.json`.
/// Stores only server metadata and discovered path hints — never credentials.
nonisolated struct DiscoveryCacheEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    let protocolType: ShareProtocol
    let host: String
    let port: UInt16
    var instanceName: String
    var candidatePaths: [String]
    var lastSeen: Date

    init(
        protocolType: ShareProtocol,
        host: String,
        port: UInt16? = nil,
        instanceName: String,
        candidatePaths: [String] = [],
        lastSeen: Date
    ) {
        self.protocolType = protocolType
        self.host = DiscoveryKey.normalizeHost(host)
        self.port = port.flatMap { $0 > 0 ? $0 : nil } ?? protocolType.defaultPort
        self.instanceName = instanceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.candidatePaths = DiscoveryKey.normalizePathHints(candidatePaths)
        self.lastSeen = lastSeen
    }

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

    func destinationKey(forSharePath path: String) -> String {
        [
            protocolType.rawValue,
            DiscoveryKey.canonicalHostKey(host),
            String(effectivePort),
            ShareConfig.pathKey(for: path)
        ].joined(separator: "|")
    }
}

/// Persists discovered servers to `~/Library/Application Support/ShareKeeper/DiscoveryCache.json`
/// with atomic `0600` writes, `protocol|host|port` deduplication, and 30-day TTL pruning on load.
actor DiscoveryCacheStore {
    static let defaultTTLSeconds: TimeInterval = 30 * 24 * 60 * 60

    private let directoryURL: URL
    private let cacheFileURL: URL
    private let fileManager: FileManager
    private let ttlSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default,
        ttlSeconds: TimeInterval = DiscoveryCacheStore.defaultTTLSeconds,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileManager = fileManager
        self.ttlSeconds = max(0, ttlSeconds)
        self.nowProvider = nowProvider

        let baseDir = applicationSupportDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)

        let appDir = baseDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        self.directoryURL = appDir
        self.cacheFileURL = appDir.appendingPathComponent("DiscoveryCache.json", isDirectory: false)
    }

    /// Loads non-expired cached entries, pruning entries unseen for `ttlSeconds` (30 days by
    /// default) and deduplicating by `protocol|host|port`.
    func loadEntries() throws -> [DiscoveryCacheEntry] {
        guard fileManager.fileExists(atPath: cacheFileURL.path) else {
            return []
        }

        let data: Data
        do {
            data = try Data(contentsOf: cacheFileURL)
        } catch {
            throw ConfigStoreError.readFailed(
                fileName: cacheFileURL.lastPathComponent,
                reason: error.localizedDescription
            )
        }

        let decoded: [DiscoveryCacheEntry]
        do {
            decoded = try decoder.decode([DiscoveryCacheEntry].self, from: data)
        } catch {
            let backupURL = try? quarantineCorruptFile(at: cacheFileURL)
            throw ConfigStoreError.corruptedFile(
                fileName: cacheFileURL.lastPathComponent,
                backupURL: backupURL,
                reason: error.localizedDescription
            )
        }

        let now = nowProvider()
        let cleaned = deduplicateAndPrune(decoded, now: now)
        if cleaned != decoded {
            try? saveEntries(cleaned)
        }
        return cleaned
    }

    /// Overwrites cache entries matching each live `DiscoveredServer` (by `protocol|host|port`)
    /// and refreshes `lastSeen`, preserving non-matching cached entries that have not expired.
    @discardableResult
    func upsertLiveServers(_ servers: [DiscoveredServer]) throws -> [DiscoveryCacheEntry] {
        let now = nowProvider()
        var existing: [DiscoveryCacheEntry]
        do {
            existing = try loadEntries()
        } catch ConfigStoreError.corruptedFile {
            existing = []
        }

        var byKey: [String: DiscoveryCacheEntry] = Dictionary(
            uniqueKeysWithValues: existing.map { ($0.discoveryKey, $0) }
        )

        for server in servers {
            let entry = DiscoveryCacheEntry(
                protocolType: server.protocolType,
                host: server.host,
                port: server.effectivePort,
                instanceName: server.instanceName,
                candidatePaths: server.candidatePaths,
                lastSeen: now
            )
            byKey[entry.discoveryKey] = entry
        }

        let sorted = sortEntries(Array(byKey.values))
        try saveEntries(sorted)
        return sorted
    }

    /// Records path hints discovered during an interactive share picker / probe for a server
    /// without storing any credentials or mount details beyond the path strings.
    @discardableResult
    func recordPathHints(_ paths: [String], for server: DiscoveredServer) throws -> [DiscoveryCacheEntry] {
        let normalizedPaths = DiscoveryKey.normalizePathHints(paths)
        guard !normalizedPaths.isEmpty else {
            return (try? loadEntries()) ?? []
        }

        let now = nowProvider()
        var existing: [DiscoveryCacheEntry]
        do {
            existing = try loadEntries()
        } catch ConfigStoreError.corruptedFile {
            existing = []
        }

        var byKey: [String: DiscoveryCacheEntry] = Dictionary(
            uniqueKeysWithValues: existing.map { ($0.discoveryKey, $0) }
        )
        let current = byKey[server.discoveryKey]
        let mergedPaths = DiscoveryKey.normalizePathHints(
            (current?.candidatePaths ?? server.candidatePaths) + normalizedPaths
        )
        let updated = DiscoveryCacheEntry(
            protocolType: server.protocolType,
            host: server.host,
            port: server.effectivePort,
            instanceName: server.instanceName.isEmpty ? (current?.instanceName ?? "") : server.instanceName,
            candidatePaths: mergedPaths,
            lastSeen: now
        )
        byKey[updated.discoveryKey] = updated

        let sorted = sortEntries(Array(byKey.values))
        try saveEntries(sorted)
        return sorted
    }

    func saveEntries(_ entries: [DiscoveryCacheEntry]) throws {
        let normalized = sortEntries(deduplicateAndPrune(entries, now: nowProvider()))
        let data: Data
        do {
            data = try encoder.encode(normalized)
        } catch {
            throw ConfigStoreError.encodingFailed(fileName: cacheFileURL.lastPathComponent)
        }
        try write(data, to: cacheFileURL)
    }

    func clear() throws {
        guard fileManager.fileExists(atPath: cacheFileURL.path) else { return }
        try fileManager.removeItem(at: cacheFileURL)
    }

    // MARK: - Private

    private func deduplicateAndPrune(_ entries: [DiscoveryCacheEntry], now: Date) -> [DiscoveryCacheEntry] {
        var byKey: [String: DiscoveryCacheEntry] = [:]
        for entry in entries {
            guard !isExpired(entry, now: now) else { continue }
            let key = entry.discoveryKey
            if let existing = byKey[key] {
                if entry.lastSeen >= existing.lastSeen {
                    byKey[key] = entry
                }
            } else {
                byKey[key] = entry
            }
        }
        return sortEntries(Array(byKey.values))
    }

    private func isExpired(_ entry: DiscoveryCacheEntry, now: Date) -> Bool {
        let age = now.timeIntervalSince(entry.lastSeen)
        return age >= ttlSeconds
    }

    private func sortEntries(_ entries: [DiscoveryCacheEntry]) -> [DiscoveryCacheEntry] {
        entries.sorted { lhs, rhs in
            if lhs.lastSeen != rhs.lastSeen {
                return lhs.lastSeen > rhs.lastSeen
            }
            let titleOrder = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.discoveryKey < rhs.discoveryKey
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        } catch {
            throw ConfigStoreError.directoryCreationFailed(reason: error.localizedDescription)
        }

        do {
            try data.write(to: url, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw ConfigStoreError.writeFailed(
                fileName: url.lastPathComponent,
                reason: error.localizedDescription
            )
        }
    }

    private func quarantineCorruptFile(at url: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: nowProvider())
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = url.deletingLastPathComponent()
            .appendingPathComponent("\(base).corrupt-\(stamp).json", isDirectory: false)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(base).corrupt-\(stamp)-\(suffix).json", isDirectory: false)
            suffix += 1
        }
        try fileManager.moveItem(at: url, to: candidate)
        return candidate
    }
}
