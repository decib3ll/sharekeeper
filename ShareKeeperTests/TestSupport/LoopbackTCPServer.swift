import Foundation
import Network
import os

/// Ephemeral localhost TCP listener for real `NetworkMonitor` integration tests.
nonisolated final class LoopbackTCPServer: @unchecked Sendable {
    private let listener: NWListener
    let port: UInt16

    private let stateLock = OSAllocatedUnfairLock<(isFinished: Bool, continuation: CheckedContinuation<Void, Never>?)>(
        initialState: (false, nil)
    )

    init() async throws {
        let queue = DispatchQueue(label: "sharekeeper.tests.loopback")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let lockBox = stateLock

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.newConnectionHandler = { connection in
                connection.cancel()
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume, let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    }
                case let .failed(error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                    let pending = lockBox.withLock { state -> CheckedContinuation<Void, Never>? in
                        state.isFinished = true
                        let cont = state.continuation
                        state.continuation = nil
                        return cont
                    }
                    pending?.resume()
                case .cancelled:
                    let pending = lockBox.withLock { state -> CheckedContinuation<Void, Never>? in
                        state.isFinished = true
                        let cont = state.continuation
                        state.continuation = nil
                        return cont
                    }
                    pending?.resume()
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
    }

    func stopAndWait() async {
        await withCheckedContinuation { continuation in
            let alreadyFinished = stateLock.withLock { state -> Bool in
                if state.isFinished {
                    return true
                }
                state.continuation = continuation
                return false
            }
            listener.cancel()
            if alreadyFinished {
                continuation.resume()
            }
        }
    }
}
