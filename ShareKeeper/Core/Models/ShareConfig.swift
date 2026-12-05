import Foundation

/// Persistent definition of a network share kept mounted by ShareKeeper.
nonisolated struct ShareConfig: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var displayName: String
    var protocolType: ShareProtocol
    var host: String
    var portOverride: UInt16?
    var sharePath: String
    var username: String
    var isGuestOrAnonymous: Bool
    var wifiSSIDFilter: String?

    init(
        id: UUID = UUID(),
        displayName: String = "",
        protocolType: ShareProtocol = .smb,
        host: String = "",
        portOverride: UInt16? = nil,
        sharePath: String = "",
        username: String = "",
        isGuestOrAnonymous: Bool = false,
        wifiSSIDFilter: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.protocolType = protocolType
        self.host = host
        self.portOverride = portOverride
        self.sharePath = sharePath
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
        sharePath = try container.decodeIfPresent(String.self, forKey: .sharePath) ?? ""
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        isGuestOrAnonymous = try container.decodeIfPresent(Bool.self, forKey: .isGuestOrAnonymous) ?? false
        wifiSSIDFilter = try container.decodeIfPresent(String.self, forKey: .wifiSSIDFilter)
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

    /// Clean share name or remote path without leading/trailing slashes.
    var normalizedSharePath: String {
        ShareProtocol.normalizeSharePathInput(sharePath)
    }

    /// True when the configuration targets the server itself rather than a named share.
    /// For SMB this asks macOS to mount the server root or show its share picker.
    var isServerRoot: Bool {
        normalizedSharePath.isEmpty
    }

    /// Stable identity for the network destination, ignoring display name and credentials.
    var destinationKey: String {
        [
            protocolType.rawValue,
            normalizedHost
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .lowercased(),
            String(effectivePort),
            normalizedSharePath.lowercased()
        ].joined(separator: "|")
    }

    /// Compact `host/path` summary used in sidebars and placeholders.
    var destinationSummary: String {
        let host = normalizedHost
        let path = normalizedSharePath
        if !host.isEmpty && !path.isEmpty {
            return "\(host)/\(path)"
        }
        return host.isEmpty ? String(localized: "New Share") : host
    }

    /// Final path component used as a fallback volume name check.
    var terminalShareSegment: String {
        normalizedSharePath
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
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
        let cleanPath = normalizedSharePath
        if !cleanHost.isEmpty && !cleanPath.isEmpty {
            return "\(cleanHost)/\(cleanPath)"
        }
        return cleanHost.isEmpty ? String(localized: "Untitled Share") : cleanHost
    }

    /// Percent-encoded mount URL without embedded credentials (passed via NetFS directly).
    var mountURL: URL? {
        protocolType.buildMountURL(
            host: host,
            port: effectivePort,
            sharePath: sharePath
        )
    }

    var isValidConfiguration: Bool {
        mountURL != nil
    }
}
