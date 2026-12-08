import Foundation

/// Per-share automatic retry backoff strategy.
nonisolated enum RetryBackoffMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// ShareKeeper's default progressive schedule (5s, 15s, 30s, 60s).
    case standard
    /// Custom exponential backoff starting at `initialDelaySeconds` and doubling up to `maxDelaySeconds`.
    case exponential
    /// Constant interval between retry attempts (`fixedIntervalSeconds`).
    case fixed

    var displayName: String {
        switch self {
        case .standard:
            return String(localized: "Default (Progressive)")
        case .exponential:
            return String(localized: "Exponential Backoff")
        case .fixed:
            return String(localized: "Fixed Interval")
        }
    }
}

/// Customizable per-share retry timing and attempt limits.
nonisolated struct ShareRetryPolicy: Equatable, Hashable, Codable, Sendable {
    static let standardScheduleSeconds = [5, 15, 30, 60]
    static let minimumDelaySeconds = 1
    static let maximumDelaySeconds = 3600
    static let minimumMaxAttempts = 1
    static let maximumMaxAttempts = 99

    var mode: RetryBackoffMode
    var initialDelaySeconds: Int
    var maxDelaySeconds: Int
    var fixedIntervalSeconds: Int
    /// Maximum automatic retry attempts after a failure, or `nil` for unlimited.
    var maxAttempts: Int?

    init(
        mode: RetryBackoffMode = .standard,
        initialDelaySeconds: Int = 5,
        maxDelaySeconds: Int = 300,
        fixedIntervalSeconds: Int = 30,
        maxAttempts: Int? = nil
    ) {
        self.mode = mode
        let clampedInitial = Self.clampedDelay(initialDelaySeconds)
        self.initialDelaySeconds = clampedInitial
        self.maxDelaySeconds = max(clampedInitial, Self.clampedDelay(maxDelaySeconds))
        self.fixedIntervalSeconds = Self.clampedDelay(fixedIntervalSeconds)
        self.maxAttempts = maxAttempts.map(Self.clampedAttempts)
    }

    static let `default` = ShareRetryPolicy()

    private enum CodingKeys: String, CodingKey {
        case mode
        case initialDelaySeconds
        case maxDelaySeconds
        case fixedIntervalSeconds
        case maxAttempts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedMode = try container.decodeIfPresent(RetryBackoffMode.self, forKey: .mode) ?? .standard
        let decodedInitial = try container.decodeIfPresent(Int.self, forKey: .initialDelaySeconds) ?? 5
        let decodedMax = try container.decodeIfPresent(Int.self, forKey: .maxDelaySeconds) ?? 300
        let decodedFixed = try container.decodeIfPresent(Int.self, forKey: .fixedIntervalSeconds) ?? 30
        let decodedAttempts = try container.decodeIfPresent(Int.self, forKey: .maxAttempts)

        self.init(
            mode: decodedMode,
            initialDelaySeconds: decodedInitial,
            maxDelaySeconds: decodedMax,
            fixedIntervalSeconds: decodedFixed,
            maxAttempts: decodedAttempts
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(initialDelaySeconds, forKey: .initialDelaySeconds)
        try container.encode(maxDelaySeconds, forKey: .maxDelaySeconds)
        try container.encode(fixedIntervalSeconds, forKey: .fixedIntervalSeconds)
        try container.encodeIfPresent(maxAttempts, forKey: .maxAttempts)
    }

    static func clampedDelay(_ seconds: Int) -> Int {
        min(max(seconds, minimumDelaySeconds), maximumDelaySeconds)
    }

    static func clampedAttempts(_ attempts: Int) -> Int {
        min(max(attempts, minimumMaxAttempts), maximumMaxAttempts)
    }

    /// Computes the retry delay in seconds for a 1-based retry attempt number.
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let normalizedAttempt = max(attempt, 1)
        switch mode {
        case .standard:
            let index = min(normalizedAttempt - 1, Self.standardScheduleSeconds.count - 1)
            return TimeInterval(Self.standardScheduleSeconds[index])

        case .exponential:
            let initial = Self.clampedDelay(initialDelaySeconds)
            let maximum = max(initial, Self.clampedDelay(maxDelaySeconds))
            var current = initial
            if normalizedAttempt > 1 {
                for _ in 1..<normalizedAttempt {
                    if current >= maximum {
                        current = maximum
                        break
                    }
                    current = min(maximum, current * 2)
                }
            }
            return TimeInterval(current)

        case .fixed:
            return TimeInterval(Self.clampedDelay(fixedIntervalSeconds))
        }
    }

    /// Human-readable summary of the configured retry schedule for Settings UI.
    var summaryDescription: String {
        let limitSuffix: String
        if let maxAttempts {
            let clamped = Self.clampedAttempts(maxAttempts)
            limitSuffix = clamped == 1
                ? String(localized: " (stops after 1 retry)")
                : String(localized: " (stops after \(clamped) retries)")
        } else {
            limitSuffix = String(localized: " until connected")
        }

        switch mode {
        case .standard:
            return String(localized: "Retries at 5s, 15s, 30s, then every 60s\(limitSuffix).")
        case .exponential:
            let initial = Self.clampedDelay(initialDelaySeconds)
            let maximum = max(initial, Self.clampedDelay(maxDelaySeconds))
            var preview: [Int] = []
            var step = initial
            for _ in 0..<4 {
                preview.append(step)
                if step >= maximum {
                    break
                }
                step = min(maximum, step * 2)
            }
            let previewText = preview.map { "\($0)s" }.joined(separator: ", ")
            if preview.last == maximum {
                return String(localized: "Retries at \(previewText), repeating at \(maximum)s\(limitSuffix).")
            }
            return String(localized: "Retries starting at \(previewText) up to \(maximum)s\(limitSuffix).")
        case .fixed:
            let interval = Self.clampedDelay(fixedIntervalSeconds)
            return String(localized: "Retries every \(interval)s\(limitSuffix).")
        }
    }
}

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
    var isAutoReconnectPaused: Bool
    var retryPolicy: ShareRetryPolicy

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
        wifiSSIDFilter: String? = nil,
        isAutoReconnectPaused: Bool = false,
        retryPolicy: ShareRetryPolicy = .default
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
        self.isAutoReconnectPaused = isAutoReconnectPaused
        self.retryPolicy = retryPolicy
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
        case isAutoReconnectPaused
        case retryPolicy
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
        isAutoReconnectPaused = try container.decodeIfPresent(Bool.self, forKey: .isAutoReconnectPaused) ?? false
        retryPolicy = try container.decodeIfPresent(ShareRetryPolicy.self, forKey: .retryPolicy) ?? .default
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
        try container.encode(isAutoReconnectPaused, forKey: .isAutoReconnectPaused)
        try container.encode(retryPolicy, forKey: .retryPolicy)
    }

    /// Clean hostname/IP without scheme, credentials, path, or `:port` suffix.
    var normalizedHost: String {
        ShareProtocol.normalizeHostInput(host)
    }

    /// Copy safe for configuration transfer: strips URL schemes, embedded credentials,
    /// paths, and inline ports from `host`, preserving an inline port as `portOverride`.
    func sanitizedForTransfer() -> ShareConfig {
        var copy = self
        let inlinePort = ShareProtocol.extractInlinePort(from: host)
        copy.host = normalizedHost
        if copy.portOverride == nil, let inlinePort {
            copy.portOverride = inlinePort
        }
        return copy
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
