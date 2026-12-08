import Foundation

/// Abstraction over network path updates, Wi-Fi SSID queries, bounded DNS resolution,
/// and TCP reachability checks so diagnostics can be tested deterministically.
nonisolated protocol NetworkProbing: Sendable {
    func pathUpdates() -> AsyncStream<NetworkSnapshot>
    func currentPathSnapshot() async -> NetworkSnapshot?
    func currentWiFiSSID() -> String?
    func resolveHost(_ host: String, timeoutSeconds: TimeInterval) async -> HostResolutionResult
    func isTCPReachable(host: String, port: UInt16, timeoutSeconds: TimeInterval) async -> Bool
}

extension NetworkProbing {
    func currentPathSnapshot() async -> NetworkSnapshot? {
        nil
    }
}
