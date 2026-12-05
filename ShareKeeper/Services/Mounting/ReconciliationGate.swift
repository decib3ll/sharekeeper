import Foundation

/// Serializes reconciliation passes and coalesces requests that arrive while one is
/// already running. This prevents several snapshots from flipping `isCheckingAll`
/// while another pass is still mounting shares.
actor ReconciliationGate {
    private var isRunning = false
    private var hasPendingRequest = false
    private var pendingForceRetry = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run(
        forceRetry: Bool,
        operation: @Sendable @escaping (Bool) async -> Void
    ) async {
        if isRunning {
            hasPendingRequest = true
            pendingForceRetry = pendingForceRetry || forceRetry
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
            return
        }

        isRunning = true
        var force = forceRetry
        repeat {
            hasPendingRequest = false
            await operation(force)
            force = pendingForceRetry
            pendingForceRetry = false
        } while hasPendingRequest

        isRunning = false
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume()
        }
    }
}
