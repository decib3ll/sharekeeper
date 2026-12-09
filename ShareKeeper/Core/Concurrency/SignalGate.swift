import Foundation
import os

/// A one-shot signal between a suspending task and whoever resumes it.
///
/// Unlike a polling loop (`while flag { try? await Task.sleep(...) }`), a waiter is parked and
/// resumed exactly once, and cancellation wakes it instead of leaving it spinning. Used by
/// `ObservationTracker` and by reconciliation coalescing.
nonisolated final class SignalGate: Sendable {
    private let lock = OSAllocatedUnfairLock<(
        isCancelled: Bool,
        hasSignal: Bool,
        parked: CheckedContinuation<Void, Never>?
    )>(initialState: (false, false, nil))

    var isCancelled: Bool {
        lock.withLock { $0.isCancelled }
    }

    /// Whether a signal has been recorded but not yet consumed.
    var hasSignal: Bool {
        lock.withLock { $0.hasSignal }
    }

    /// Records that the awaited condition happened. Resumes a parked waiter immediately.
    func signal() {
        let parked = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.hasSignal = true
            let value = state.parked
            state.parked = nil
            return value
        }
        parked?.resume()
    }

    /// Suspends until `signal()` or `cancel()` happens, whichever comes first.
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { state -> Bool in
                if state.isCancelled {
                    return true
                }
                if state.hasSignal {
                    state.hasSignal = false
                    return true
                }
                state.parked = continuation
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    /// Wakes the waiter and marks it cancelled; later `wait()` calls return immediately.
    func cancel() {
        let parked = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.isCancelled = true
            let value = state.parked
            state.parked = nil
            return value
        }
        parked?.resume()
    }
}
