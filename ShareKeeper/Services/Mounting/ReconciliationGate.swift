import Foundation

/// Serializes reconciliation passes and coalesces requests that arrive while one is
/// already running. This prevents several snapshots from flipping `isCheckingAll`
/// while another pass is still mounting shares.
actor ReconciliationGate {
    private var isRunning = false
    private var isExclusiveActive = false
    private var hasPendingRequest = false
    private var pendingForceRetry = false
    private var pendingUserInitiated = false
    private var waiters: [SignalGate] = []

    /// Runs `operation`, merging any request that arrives while a pass is in flight.
    /// - Returns: `true` when this caller executed the work, `false` when its request was
    ///   folded into another caller's pass or it was cancelled while waiting.
    @discardableResult
    func run(
        forceRetry: Bool,
        userInitiated: Bool,
        operation: @Sendable @escaping (Bool, Bool) async -> Void
    ) async -> Bool {
        while isRunning {
            if isExclusiveActive {
                let gate = SignalGate()
                waiters.append(gate)
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    gate.cancel()
                }
                if Task.isCancelled {
                    return false
                }
                continue
            }

            hasPendingRequest = true
            pendingForceRetry = pendingForceRetry || forceRetry
            pendingUserInitiated = pendingUserInitiated || userInitiated
            let gate = SignalGate()
            waiters.append(gate)
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                // A cancelled caller must not stay parked until the pass owner finishes.
                gate.cancel()
            }
            return false
        }

        isRunning = true
        var force = forceRetry
        var userInitiatedPass = userInitiated
        repeat {
            hasPendingRequest = false
            await operation(force, userInitiatedPass)
            force = pendingForceRetry
            userInitiatedPass = pendingUserInitiated
            pendingForceRetry = false
            pendingUserInitiated = false
        } while hasPendingRequest

        isRunning = false
        let pendingWaiters = waiters
        waiters.removeAll()
        for gate in pendingWaiters {
            gate.signal()
        }
        return true
    }

    /// Runs `operation` exclusively with respect to reconciliation passes, waiting for any
    /// in-flight pass to complete first and holding new passes until `operation` returns.
    func runExclusive<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        while isRunning {
            let gate = SignalGate()
            waiters.append(gate)
            await gate.wait()
        }

        isRunning = true
        isExclusiveActive = true
        let result = await operation()
        isExclusiveActive = false
        isRunning = false

        let pendingWaiters = waiters
        waiters.removeAll()
        for gate in pendingWaiters {
            gate.signal()
        }
        return result
    }

    /// Current gate occupancy, for diagnostics and tests.
    func state() -> (isRunning: Bool, waiterCount: Int, hasPendingRequest: Bool) {
        (isRunning, waiters.count, hasPendingRequest)
    }
}
