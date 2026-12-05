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

/// Main-actor helper that lazily initializes `CLLocationManager` only when requesting
/// macOS Location authorization to read the active Wi-Fi SSID.
@MainActor
final class WiFiSSIDResolver: NSObject, CLLocationManagerDelegate {
    private var manager: CLLocationManager?
    private var authorizationContinuation: CheckedContinuation<CLAuthorizationStatus, Never>?
    private var authorizationTimeoutTask: Task<Void, Never>?

    func resolveCurrentSSID() async -> WiFiSSIDLookupOutcome {
        if let direct = NetworkMonitor.currentWiFiSSID(), !direct.isEmpty {
            return .found(direct)
        }

        let locationManager = ensureLocationManager()
        defer { releaseLocationManagerIfIdle() }

        let status = locationManager.authorizationStatus
        switch status {
        case .notDetermined:
            let updatedStatus = await requestWhenInUseAuthorization(using: locationManager)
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

    private func ensureLocationManager() -> CLLocationManager {
        if let manager {
            return manager
        }
        let created = CLLocationManager()
        created.delegate = self
        manager = created
        return created
    }

    private func releaseLocationManagerIfIdle() {
        guard authorizationContinuation == nil else { return }
        manager?.delegate = nil
        manager = nil
    }

    private func requestWhenInUseAuthorization(using locationManager: CLLocationManager) async -> CLAuthorizationStatus {
        guard authorizationContinuation == nil else {
            return locationManager.authorizationStatus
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
                let currentStatus = self.manager?.authorizationStatus ?? .notDetermined
                self.authorizationContinuation = nil
                self.authorizationTimeoutTask = nil
                self.releaseLocationManagerIfIdle()
                continuation.resume(returning: currentStatus)
            }

            locationManager.requestWhenInUseAuthorization()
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
            self.releaseLocationManagerIfIdle()
            continuation.resume(returning: status)
        }
    }
}

/// Monitors OS network interface transitions via `NWPathMonitor` and runs fast TCP reachability probes.
nonisolated final class NetworkMonitor: Sendable {
    private final class TimeoutWorkBox: @unchecked Sendable {
        let item: DispatchWorkItem
        init(block: @escaping @Sendable () -> Void) {
            self.item = DispatchWorkItem(block: block)
        }
        func cancel() {
            item.cancel()
        }
    }

    private static let probeQueue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.tcp-probe",
        qos: .utility,
        attributes: .concurrent
    )

    private let queue = DispatchQueue(label: "org.codeberg.bell.sharekeeper.network-monitor", qos: .utility)

    /// Streams network path and interface transitions using `NWPathMonitor`.
    func pathUpdates() -> AsyncStream<NetworkSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            let lastSnapshotBox = OSAllocatedUnfairLock<NetworkSnapshot?>(initialState: nil)
            monitor.pathUpdateHandler = { path in
                let isSatisfied = path.status == .satisfied
                let interfaces = path.availableInterfaces
                    .map { "\($0.name):\($0.type.label)" }
                    .sorted()
                    .joined(separator: ",")

                let ssid = (isSatisfied && path.usesInterfaceType(.wifi)) ? Self.currentWiFiSSID() : nil
                let snapshot = NetworkSnapshot(
                    isSatisfied: isSatisfied,
                    interfaceSignature: interfaces,
                    wifiSSID: ssid
                )
                let changed = lastSnapshotBox.withLock { last -> Bool in
                    guard snapshot != last else { return false }
                    last = snapshot
                    return true
                }
                if changed {
                    continuation.yield(snapshot)
                }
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
            let state = OSAllocatedUnfairLock<(resolved: Bool, timeoutBox: TimeoutWorkBox?)>(
                initialState: (false, nil)
            )

            @Sendable func finish(_ isReachable: Bool) {
                let result = state.withLock { current -> (shouldResume: Bool, box: TimeoutWorkBox?) in
                    if current.resolved {
                        return (false, nil)
                    }
                    current.resolved = true
                    let box = current.timeoutBox
                    current.timeoutBox = nil
                    return (true, box)
                }
                result.box?.cancel()
                guard result.shouldResume else {
                    return
                }
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: isReachable)
            }

            let timeoutBox = TimeoutWorkBox {
                finish(false)
            }
            state.withLock { $0.timeoutBox = timeoutBox }
            probeQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutBox.item)

            connection.stateUpdateHandler = { connState in
                switch connState {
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
