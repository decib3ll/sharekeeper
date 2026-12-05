import CoreLocation
import CoreWLAN
import Foundation
import Network
import os

nonisolated struct NetworkSnapshot: Equatable, Sendable {
    let isSatisfied: Bool
    let interfaceSignature: String
    let wifiSSID: String?

    var summaryDescription: String {
        if !isSatisfied {
            return String(localized: "Offline")
        }
        if let wifiSSID, !wifiSSID.isEmpty {
            return String(localized: "Online (Wi-Fi: \(wifiSSID))")
        }
        if interfaceSignature.isEmpty {
            return String(localized: "Online")
        }
        return String(localized: "Online (\(interfaceSignature))")
    }
}

/// Result of resolving the active Wi-Fi SSID on macOS 14+ (which gates SSID access behind Location permission).
enum WiFiSSIDLookupOutcome: Equatable, Sendable {
    case found(String)
    case permissionDenied
    case unavailable
}

/// Main-actor helper that requests macOS Location authorization when needed to read the active Wi-Fi SSID.
@MainActor
final class WiFiSSIDResolver: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var authorizationContinuation: CheckedContinuation<CLAuthorizationStatus, Never>?
    private var authorizationTimeoutTask: Task<Void, Never>?

    override init() {
        super.init()
        manager.delegate = self
    }

    func resolveCurrentSSID() async -> WiFiSSIDLookupOutcome {
        if let direct = NetworkMonitor.currentWiFiSSID(), !direct.isEmpty {
            return .found(direct)
        }

        let status = manager.authorizationStatus
        switch status {
        case .notDetermined:
            let updatedStatus = await requestWhenInUseAuthorization()
            if updatedStatus == .denied || updatedStatus == .restricted {
                return .permissionDenied
            }
            if let ssid = NetworkMonitor.currentWiFiSSID(), !ssid.isEmpty {
                return .found(ssid)
            }
            return .unavailable

        case .denied, .restricted:
            return .permissionDenied

        case .authorizedAlways, .authorizedWhenInUse:
            return .unavailable

        @unknown default:
            return .unavailable
        }
    }

    private func requestWhenInUseAuthorization() async -> CLAuthorizationStatus {
        guard authorizationContinuation == nil else {
            return manager.authorizationStatus
        }

        return await withCheckedContinuation { continuation in
            authorizationContinuation = continuation

            authorizationTimeoutTask?.cancel()
            authorizationTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled,
                      let self,
                      let continuation = self.authorizationContinuation else {
                    return
                }
                self.authorizationContinuation = nil
                self.authorizationTimeoutTask = nil
                continuation.resume(returning: self.manager.authorizationStatus)
            }

            manager.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.authorizationContinuation else { return }
            guard status != .notDetermined else { return }
            self.authorizationTimeoutTask?.cancel()
            self.authorizationTimeoutTask = nil
            self.authorizationContinuation = nil
            continuation.resume(returning: status)
        }
    }
}

/// Monitors OS network interface transitions via `NWPathMonitor` and runs fast TCP reachability probes.
nonisolated final class NetworkMonitor: Sendable {
    private let queue = DispatchQueue(label: "org.codeberg.bell.sharekeeper.network-monitor", qos: .utility)

    /// Streams network path and interface transitions using `NWPathMonitor`.
    func pathUpdates() -> AsyncStream<NetworkSnapshot> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let interfaces = path.availableInterfaces
                    .map { "\($0.name):\($0.type.label)" }
                    .sorted()
                    .joined(separator: ",")

                let ssid = Self.currentWiFiSSID()
                let snapshot = NetworkSnapshot(
                    isSatisfied: path.status == .satisfied,
                    interfaceSignature: interfaces,
                    wifiSSID: ssid
                )
                continuation.yield(snapshot)
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: queue)
        }
    }

    /// Queries the active Wi-Fi interface SSID when available.
    /// Note: On macOS 14+, CoreWLAN returns `nil` unless Location Services permission is granted.
    static func currentWiFiSSID() -> String? {
        CWWiFiClient.shared().interface()?.ssid()
    }

    func currentWiFiSSID() -> String? {
        Self.currentWiFiSSID()
    }

    /// Fast, non-blocking TCP reachability probe bounded by a strict timeout.
    func isTCPReachable(
        host: String,
        port: UInt16,
        timeoutSeconds: TimeInterval = 2.0
    ) async -> Bool {
        await Self.isTCPReachable(host: host, port: port, timeoutSeconds: timeoutSeconds)
    }

    static func isTCPReachable(
        host: String,
        port: UInt16,
        timeoutSeconds: TimeInterval = 2.0
    ) async -> Bool {
        let sanitizedHost = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        guard !sanitizedHost.isEmpty,
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            return false
        }

        return await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(sanitizedHost),
                port: nwPort,
                using: .tcp
            )
            let probeQueue = DispatchQueue(
                label: "org.codeberg.bell.sharekeeper.tcp-probe",
                qos: .utility
            )
            let resolved = OSAllocatedUnfairLock(initialState: false)
            let timeoutTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

            @Sendable func finish(_ isReachable: Bool) {
                let shouldResume = resolved.withLock { alreadyResolved -> Bool in
                    if alreadyResolved {
                        return false
                    }
                    alreadyResolved = true
                    return true
                }
                guard shouldResume else {
                    return
                }
                let timeoutTask = timeoutTaskBox.withLock { task -> Task<Void, Never>? in
                    let current = task
                    task = nil
                    return current
                }
                timeoutTask?.cancel()
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: isReachable)
            }

            let timeoutTask = Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                finish(false)
            }
            timeoutTaskBox.withLock { $0 = timeoutTask }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                case .setup, .preparing, .waiting:
                    break
                @unknown default:
                    break
                }
            }

            connection.start(queue: probeQueue)
        }
    }
}

private extension NWInterface.InterfaceType {
    nonisolated var label: String {
        switch self {
        case .wifi:
            return "wifi"
        case .wiredEthernet:
            return "ethernet"
        case .cellular:
            return "cellular"
        case .loopback:
            return "loopback"
        case .other:
            return "other"
        @unknown default:
            return "unknown"
        }
    }
}
