import Foundation
import os
@testable import ShareKeeper

/// Deterministic in-memory `NetworkProbing` test double with configurable snapshots,
/// Wi-Fi SSID, DNS/TCP outcomes, call recording, and optional async hooks.
nonisolated final class TestNetworkProbe: NetworkProbing, @unchecked Sendable {
    struct TCPProbe: Equatable, Sendable {
        let host: String
        let port: UInt16
    }

    private struct State: Sendable {
        var snapshot: NetworkSnapshot
        var wifiSSID: String?
        var dnsOutcome: HostResolutionResult
        var perHostDNSOutcomes: [String: HostResolutionResult] = [:]
        var tcpReachable: Bool
        var perHostTCPReachable: [String: Bool] = [:]
        var respectsIPLiterals: Bool
        var resolvedHosts: [String] = []
        var tcpCheckedHosts: [String] = []
        var tcpProbes: [TCPProbe] = []
        var resolveHostHook: (@Sendable (String) async -> Void)?
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let streamContinuations = OSAllocatedUnfairLock(
        initialState: [UUID: AsyncStream<NetworkSnapshot>.Continuation]()
    )

    init(
        snapshot: NetworkSnapshot = NetworkSnapshot(
            isSatisfied: true,
            interfaceSignature: "wifi",
            wifiSSID: nil
        ),
        wifiSSID: String? = nil,
        dnsOutcome: HostResolutionResult = .resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false),
        tcpReachable: Bool = true,
        respectsIPLiterals: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                snapshot: snapshot,
                wifiSSID: wifiSSID,
                dnsOutcome: dnsOutcome,
                tcpReachable: tcpReachable,
                respectsIPLiterals: respectsIPLiterals
            )
        )
    }

    func setSnapshot(_ snapshot: NetworkSnapshot) {
        lock.withLock { $0.snapshot = snapshot }
        let continuations = streamContinuations.withLock { Array($0.values) }
        for continuation in continuations {
            continuation.yield(snapshot)
        }
    }

    func setWiFiSSID(_ ssid: String?) {
        lock.withLock { $0.wifiSSID = ssid }
    }

    func setDNSOutcome(_ outcome: HostResolutionResult) {
        lock.withLock { $0.dnsOutcome = outcome }
    }

    func setDNSOutcome(_ outcome: HostResolutionResult?, forHost host: String) {
        let key = Self.normalizeHostKey(host)
        lock.withLock { state in
            if let outcome {
                state.perHostDNSOutcomes[key] = outcome
            } else {
                state.perHostDNSOutcomes.removeValue(forKey: key)
            }
        }
    }

    func setTCPReachable(_ reachable: Bool) {
        lock.withLock { $0.tcpReachable = reachable }
    }

    func setTCPReachable(_ reachable: Bool?, forHost host: String) {
        let key = Self.normalizeHostKey(host)
        lock.withLock { state in
            if let reachable {
                state.perHostTCPReachable[key] = reachable
            } else {
                state.perHostTCPReachable.removeValue(forKey: key)
            }
        }
    }

    func setResolveHostHook(_ hook: (@Sendable (String) async -> Void)?) {
        lock.withLock { $0.resolveHostHook = hook }
    }

    func recordedResolvedHosts() -> [String] {
        lock.withLock { $0.resolvedHosts }
    }

    func recordedTCPCheckedHosts() -> [String] {
        lock.withLock { $0.tcpCheckedHosts }
    }

    func recordedTCPProbes() -> [TCPProbe] {
        lock.withLock { $0.tcpProbes }
    }

    nonisolated func pathUpdates() -> AsyncStream<NetworkSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let initial = lock.withLock { state -> NetworkSnapshot in
                // Register before publishing so `setSnapshot()` cannot land in the
                // gap between reading the initial value and subscribing.
                streamContinuations.withLock { $0[id] = continuation }
                return state.snapshot
            }
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                self?.streamContinuations.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }

    nonisolated func currentPathSnapshot() async -> NetworkSnapshot? {
        lock.withLock { $0.snapshot }
    }

    nonisolated func currentWiFiSSID() -> String? {
        lock.withLock { $0.wifiSSID }
    }

    nonisolated func resolveHost(_ host: String, timeoutSeconds: TimeInterval) async -> HostResolutionResult {
        let hook = lock.withLock { state -> (@Sendable (String) async -> Void)? in
            state.resolvedHosts.append(host)
            return state.resolveHostHook
        }
        if let hook {
            await hook(host)
        }

        let stripped = Self.stripBrackets(host)
        let key = stripped.lowercased()
        return lock.withLock { state in
            if let override = state.perHostDNSOutcomes[key] {
                return override
            }
            if state.respectsIPLiterals, NetworkMonitor.isIPLiteral(stripped) {
                return .resolved(addresses: [stripped], skippedIPLiteral: true)
            }
            return state.dnsOutcome
        }
    }

    nonisolated func isTCPReachable(host: String, port: UInt16, timeoutSeconds: TimeInterval) async -> Bool {
        let key = Self.normalizeHostKey(host)
        return lock.withLock { state in
            state.tcpCheckedHosts.append(host)
            state.tcpProbes.append(TCPProbe(host: host, port: port))
            return state.perHostTCPReachable[key] ?? state.tcpReachable
        }
    }

    private nonisolated static func stripBrackets(_ host: String) -> String {
        host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    private nonisolated static func normalizeHostKey(_ host: String) -> String {
        stripBrackets(host).lowercased()
    }
}
