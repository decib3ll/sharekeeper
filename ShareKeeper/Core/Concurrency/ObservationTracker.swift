import Foundation
import Observation

/// Bridges `Observation` changes to a `@MainActor` handler for consumers that are not views.
///
/// AppKit automatically re-runs the layout/draw methods of views that read `@Observable`
/// state, which covers view controllers. Items that live outside a view hierarchy — the
/// shared `NSStatusItem` button — need an explicit registration, and this is the one place
/// that does it so the app keeps a single change mechanism.
///
/// The first observation is registered synchronously in `init`, so a change made immediately
/// after subscribing cannot be missed. `cancel()` is safe to call from a nonisolated `deinit`.
@MainActor
final class ObservationTracker {
    private let gate = SignalGate()
    private let read: @MainActor () -> Void
    private let onChange: @MainActor () -> Void
    private var loopTask: Task<Void, Never>?

    /// - Parameters:
    ///   - read: Reads the observable state that should wake `onChange`. Runs on the main actor.
    ///   - onChange: Invoked once per observed change (coalesced while the loop is busy).
    init(
        read: @escaping @MainActor () -> Void,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.read = read
        self.onChange = onChange
        register()
        startLoop()
    }

    /// Stops tracking and lets the parked loop finish. Safe from any isolation domain.
    nonisolated func cancel() {
        gate.cancel()
    }

    private func register() {
        let gate = self.gate
        withObservationTracking {
            read()
        } onChange: {
            // `onChange` is `@Sendable` and runs off the main actor; hop back before waking.
            Task { @MainActor in
                gate.signal()
            }
        }
    }

    private func startLoop() {
        loopTask = Task { @MainActor [weak self, gate] in
            while let self, !gate.isCancelled {
                await gate.wait()
                guard !gate.isCancelled, !Task.isCancelled else { return }
                self.onChange()
                self.register()
            }
        }
    }
}
