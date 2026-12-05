import Foundation
import os

/// Bounds an operation that may block in kernel or framework code where cooperative
/// task cancellation cannot interrupt the work. The caller receives the fallback at
/// the deadline; the abandoned operation is allowed to finish on its own thread.
nonisolated enum AsyncTimeout {
    private static let timeoutQueue = DispatchQueue(
        label: "org.codeberg.bell.sharekeeper.async-timeout",
        qos: .utility,
        attributes: .concurrent
    )

    private final class TimeoutWorkBox: @unchecked Sendable {
        let item: DispatchWorkItem
        init(block: @escaping @Sendable () -> Void) {
            self.item = DispatchWorkItem(block: block)
        }
        func cancel() {
            item.cancel()
        }
    }

    static func run<T: Sendable>(
        seconds: TimeInterval,
        fallback: T,
        operation: @Sendable @escaping () async -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock<(resolved: Bool, timeoutBox: TimeoutWorkBox?)>(
                initialState: (false, nil)
            )

            @Sendable func finish(_ value: T) {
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
                if result.shouldResume {
                    continuation.resume(returning: value)
                }
            }

            let timeoutBox = TimeoutWorkBox {
                finish(fallback)
            }
            state.withLock { $0.timeoutBox = timeoutBox }
            timeoutQueue.asyncAfter(deadline: .now() + seconds, execute: timeoutBox.item)

            Task.detached(priority: .utility) {
                let value = await operation()
                finish(value)
            }
        }
    }

    static func runBlocking<T: Sendable>(
        seconds: TimeInterval,
        on queue: DispatchQueue,
        fallback: T,
        operation: @Sendable @escaping () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock<(resolved: Bool, timeoutBox: TimeoutWorkBox?)>(
                initialState: (false, nil)
            )

            @Sendable func finish(_ value: T) {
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
                if result.shouldResume {
                    continuation.resume(returning: value)
                }
            }

            let timeoutBox = TimeoutWorkBox {
                finish(fallback)
            }
            state.withLock { $0.timeoutBox = timeoutBox }
            timeoutQueue.asyncAfter(deadline: .now() + seconds, execute: timeoutBox.item)

            queue.async {
                let value = operation()
                finish(value)
            }
        }
    }
}
