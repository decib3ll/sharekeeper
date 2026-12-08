import Foundation

/// Persistent definition of a network share (with one or more share/subpath entries on
/// the same host and credentials) kept mounted by ShareKeeper.
nonisolated struct ShareConfig: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var displayName: String
    var protocolType: ShareProtocol
    var host: String
    var portOverride: UInt16?
    var sharePaths: [String]
    var username: String
    var isGuestOrAnonymous: Bool
    var wifiSSIDFilter: String?

    /// Primary share/export path (or empty string when targeting the server root).
    var sharePath: String {
        get { sharePaths.first ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if sharePaths.isEmpty {
                if !trimmed.isEmpty {
                    sharePaths = [newValue]
                }
            } else {
                sharePaths[0] = newValue
                if sharePaths.count == 1 && trimmed.isEmpty {
                    sharePaths = []
                }
            }
        }
    }

    init(
        id: UUID = UUID(),
        displayName: String = "",
        protocolType: ShareProtocol = .smb,
        host: String = "",
        portOverride: UInt16? = nil,
        sharePath: String = "",
        sharePaths: [String]? = nil,
        username: String = "",
        isGuestOrAnonymous: Bool = false,
        wifiSSIDFilter: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.protocolType = protocolType
        self.host = host
        self.portOverride = portOverride
        if let sharePaths {
            self.sharePaths = sharePaths
        } else {
            let trimmed = sharePath.trimmingCharacters(in: .whitespacesAndNewlines)
            self.sharePaths = trimmed.isEmpty ? [] : [sharePath]
        }
        self.username = username
        self.isGuestOrAnonymous = isGuestOrAnonymous
        self.wifiSSIDFilter = wifiSSIDFilter
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case protocolType
        case host
        case portOverride
        case sharePath
        case sharePaths
        case username
        case isGuestOrAnonymous
        case wifiSSIDFilter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        protocolType = try container.decodeIfPresent(ShareProtocol.self, forKey: .protocolType) ?? .smb
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        portOverride = try container.decodeIfPresent(UInt16.self, forKey: .portOverride)
        if let decodedPaths = try container.decodeIfPresent([String].self, forKey: .sharePaths) {
            sharePaths = decodedPaths
        } else {
            let legacyPath = try container.decodeIfPresent(String.self, forKey: .sharePath) ?? ""
            let trimmed = legacyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            sharePaths = trimmed.isEmpty ? [] : [legacyPath]
        }
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        isGuestOrAnonymous = try container.decodeIfPresent(Bool.self, forKey: .isGuestOrAnonymous) ?? false
        wifiSSIDFilter = try container.decodeIfPresent(String.self, forKey: .wifiSSIDFilter)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(protocolType, forKey: .protocolType)
        try container.encode(host, forKey: .host)
        try container.encodeIfPresent(portOverride, forKey: .portOverride)
        try container.encode(sharePath, forKey: .sharePath)
        try container.encode(sharePaths, forKey: .sharePaths)
        try container.encode(username, forKey: .username)
        try container.encode(isGuestOrAnonymous, forKey: .isGuestOrAnonymous)
        try container.encodeIfPresent(wifiSSIDFilter, forKey: .wifiSSIDFilter)
    }

    /// Clean hostname/IP without scheme, credentials, path, or `:port` suffix.
    var normalizedHost: String {
        ShareProtocol.normalizeHostInput(host)
    }

    /// Effective TCP port: explicit override, inline `:port`, or the protocol's default port.
    var effectivePort: UInt16 {
        if let portOverride, portOverride > 0 {
            return portOverride
        }
        if let inlinePort = ShareProtocol.extractInlinePort(from: host) {
            return inlinePort
        }
        return protocolType.defaultPort
    }

    /// Deduplicated, trimmed share/export paths while keeping nested subpaths intact.
    /// Empty when targeting the server root.
    var normalizedSharePaths: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in sharePaths {
            let clean = ShareProtocol.normalizeSharePathInput(raw)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }

    /// Clean primary share name or remote path without leading/trailing slashes.
    var normalizedSharePath: String {
        normalizedSharePaths.first ?? ""
    }

    /// True when the configuration targets the server itself rather than named share paths.
    /// For SMB this asks macOS to mount the server root or show its share picker.
    var isServerRoot: Bool {
        normalizedSharePaths.isEmpty
    }

    /// Canonical list of target paths to reconcile (`[""]` for server root).
    var targetPaths: [String] {
        normalizedSharePaths.isEmpty ? [""] : normalizedSharePaths
    }

    /// True when two or more non-empty entries in `sharePaths` normalize to the same destination path.
    var hasDuplicateSharePaths: Bool {
        let nonEmptyCount = sharePaths
            .map { ShareProtocol.normalizeSharePathInput($0) }
            .filter { !$0.isEmpty }
            .count
        return nonEmptyCount > normalizedSharePaths.count
    }

    static func pathKey(for sharePath: String) -> String {
        ShareProtocol.normalizeSharePathInput(sharePath).lowercased()
    }

    static func terminalSegment(of sharePath: String) -> String {
        ShareProtocol.normalizeSharePathInput(sharePath)
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
    }

    func destinationKey(forSharePath path: String) -> String {
        [
            protocolType.rawValue,
            normalizedHost
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .lowercased(),
            String(effectivePort),
            Self.pathKey(for: path)
        ].joined(separator: "|")
    }

    /// Individual destination keys for every configured path on this share.
    var destinationKeys: [String] {
        targetPaths.map { destinationKey(forSharePath: $0) }
    }

    /// Stable identity for the network destination(s), ignoring display name and credentials.
    var destinationKey: String {
        destinationKeys.joined(separator: ",")
    }

    /// Compact `host/path` summary used in sidebars and placeholders.
    var destinationSummary: String {
        let host = normalizedHost
        let paths = normalizedSharePaths
        if !host.isEmpty && paths.count == 1 {
            return "\(host)/\(paths[0])"
        }
        if !host.isEmpty && paths.count > 1 {
            return "\(host) (\(paths.joined(separator: ", ")))"
        }
        return host.isEmpty ? String(localized: "New Share") : host
    }

    /// Final path component used as a fallback volume name check for the primary path.
    var terminalShareSegment: String {
        Self.terminalSegment(of: normalizedSharePath)
    }

    var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalized optional Wi-Fi SSID filter, or `nil` when active on any network.
    var trimmedWiFiSSID: String? {
        guard let raw = wifiSSIDFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    /// Human-readable label displayed across the menu bar, notifications, and logs.
    var effectiveDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let cleanHost = normalizedHost
        let paths = normalizedSharePaths
        if !cleanHost.isEmpty && paths.count == 1 {
            return "\(cleanHost)/\(paths[0])"
        }
        if !cleanHost.isEmpty && paths.count > 1 {
            return "\(cleanHost) (\(paths.joined(separator: ", ")))"
        }
        return cleanHost.isEmpty ? String(localized: "Untitled Share") : cleanHost
    }

    func mountURL(forSharePath path: String) -> URL? {
        protocolType.buildMountURL(
            host: host,
            port: effectivePort,
            sharePath: path
        )
    }

    /// Percent-encoded mount URLs for all configured paths (or the server-root URL when empty).
    var mountURLs: [URL] {
        let paths = targetPaths
        let urls = paths.compactMap { mountURL(forSharePath: $0) }
        guard urls.count == paths.count else {
            return []
        }
        return urls
    }

    /// Percent-encoded primary mount URL without embedded credentials (passed via NetFS directly).
    var mountURL: URL? {
        mountURLs.first
    }

    var isValidConfiguration: Bool {
        !mountURLs.isEmpty
    }
}
