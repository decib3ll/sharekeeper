import Foundation

/// Shared utility queue for blocking credential and network-name reads that must not occupy
/// an actor's executor while SecurityAgent or CoreWLAN is waiting on the user or the system.
nonisolated enum ServiceIO {
    static let queue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.service-io",
        qos: .utility,
        attributes: .concurrent
    )

    /// Long enough that a user answering a Keychain prompt is never timed out, short enough
    /// that a wedged CoreWLAN query cannot stall a reconciliation pass.
    static let ssidProbeTimeoutSeconds: TimeInterval = 2.0
}

extension KeychainStoring {
    /// Reads a credential on a utility queue so a SecurityAgent prompt cannot stall the
    /// calling actor. Errors are returned rather than thrown so the hop stays `Never`-failing.
    func loadedPassword(for shareID: UUID) async -> Result<String?, KeychainStoringError> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<String?, KeychainStoringError>, Never>) in
            ServiceIO.queue.async {
                do {
                    continuation.resume(returning: .success(try self.loadPassword(for: shareID)))
                } catch {
                    continuation.resume(returning: .failure(KeychainStoringError(underlying: error)))
                }
            }
        }
    }
}

/// Type-erased Keychain failure that can cross the utility-queue hop.
nonisolated struct KeychainStoringError: Error, LocalizedError, Sendable {
    let underlying: any Error

    var errorDescription: String? {
        underlying.localizedDescription
    }
}

extension NetworkProbing {
    /// Bounded asynchronous form of `currentWiFiSSID()`. A stalled CoreWLAN query resolves to
    /// `nil` (treated as "no SSID known") instead of blocking the caller's executor.
    func currentWiFiSSID(timeoutSeconds: TimeInterval = ServiceIO.ssidProbeTimeoutSeconds) async -> String? {
        let monitor = self
        return await AsyncTimeout.runBlocking(
            seconds: timeoutSeconds,
            on: ServiceIO.queue,
            fallback: nil
        ) {
            monitor.currentWiFiSSID()
        }
    }
}
