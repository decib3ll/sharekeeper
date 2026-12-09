import Foundation

/// Canonical host normalization and `protocol|host|port` identity shared across live
/// Bonjour discovery, persisted `DiscoveryCache.json`, and merge/deduplication logic.
nonisolated enum DiscoveryKey {
    /// Normalizes a discovered or configured host by stripping schemes, ports, brackets,
    /// and trailing Bonjour root dots while preserving IPv6 brackets in `normalizeHost`.
    static func normalizeHost(_ rawHost: String) -> String {
        var cleaned = ShareProtocol.normalizeHostInput(rawHost)
        if cleaned.hasSuffix("."), !cleaned.hasPrefix("[") {
            cleaned.removeLast()
        }
        return cleaned
    }

    /// Canonical lowercase host key used for identity comparison (`protocol|host|port`).
    static func canonicalHostKey(_ rawHost: String) -> String {
        var key = normalizeHost(rawHost)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        if key.hasSuffix(".") {
            key.removeLast()
        }
        return key
    }

    static func make(protocolType: ShareProtocol, host: String, port: UInt16?) -> String {
        let resolvedPort = port.flatMap { $0 > 0 ? $0 : nil } ?? protocolType.defaultPort
        return "\(protocolType.rawValue)|\(canonicalHostKey(host))|\(resolvedPort)"
    }

    /// Deduplicates and normalizes candidate share paths while preserving order.
    static func normalizePathHints(_ rawPaths: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawPaths {
            let clean = ShareProtocol.normalizeSharePathInput(raw)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }
}

/// A file-sharing server discovered via Bonjour on the local network.
nonisolated struct DiscoveredServer: Identifiable, Codable, Equatable, Hashable, Sendable {
    let protocolType: ShareProtocol
    let host: String
    let port: UInt16
    let instanceName: String
    let candidatePaths: [String]

    init(
        protocolType: ShareProtocol,
        host: String,
        port: UInt16? = nil,
        instanceName: String,
        candidatePaths: [String] = []
    ) {
        self.protocolType = protocolType
        self.host = DiscoveryKey.normalizeHost(host)
        self.port = port.flatMap { $0 > 0 ? $0 : nil } ?? protocolType.defaultPort
        self.instanceName = instanceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.candidatePaths = DiscoveryKey.normalizePathHints(candidatePaths)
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

/// Lifecycle state of local-network Bonjour browsing.
nonisolated enum DiscoveryState: Equatable, Sendable {
    case idle
    case discovering
    case failed(String)
}

/// Event yielded by `ServiceDiscovering` while a scan is active.
nonisolated enum DiscoveryEvent: Equatable, Sendable {
    case found(DiscoveredServer)
    case gone(discoveryKey: String)
    case state(DiscoveryState)
}

/// Abstraction over local-network service discovery so `MountEngine`/UI and tests
/// stay decoupled from `NetServiceBrowser` and `NetService`.
nonisolated protocol ServiceDiscovering: Sendable {
    func events() -> AsyncStream<DiscoveryEvent>
    func start() async
    func stop() async
}
