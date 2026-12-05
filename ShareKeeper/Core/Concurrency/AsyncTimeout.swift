import Foundation
import os

/// Bounds an operation that may block in kernel or framework code where cooperative
/// task cancellation cannot interrupt the work. The caller receives the fallback at
/// the deadline; the abandoned operation is allowed to finish on its own thread.
nonisolated enum AsyncTimeout {
    static func run<T: Sendable>(
        seconds: TimeInterval,
        fallback: T,
        operation: @Sendable @escaping () async -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let resolved = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ value: T) {
                let shouldResume = resolved.withLock { alreadyResolved -> Bool in
                    if alreadyResolved {
                        return false
                    }
                    alreadyResolved = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            Task.detached(priority: .utility) {
                let value = await operation()
                finish(value)
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
                finish(fallback)
            }
        }
    }
}
