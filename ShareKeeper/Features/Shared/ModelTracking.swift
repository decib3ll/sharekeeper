import AppKit
import Observation

/// Shared plumbing so every Settings pane observes `AppViewModel` the same way: subscribe when
/// the pane becomes visible, unsubscribe when it leaves, and always render on the way in.
///
/// Hidden tabs therefore do no work — no table reloads, no active-mount rediscovery — which is
/// the whole point of an on-demand Settings window.
@MainActor
extension NSViewController {
    /// Starts tracking if a tracker is not already running.
    /// - Parameters:
    ///   - tracker: The pane's tracker storage, read and written on the main actor.
    ///   - viewModel: The observable source.
    ///   - includesVolumeChanges: Also tracks `volumeRevision`, for panes that show live mounts.
    ///   - handler: Invoked on the main actor for every observed change while visible.
    func startTrackingModelChanges(
        in tracker: inout ObservationTracker?,
        viewModel: AppViewModel,
        includesVolumeChanges: Bool = false,
        handler: @escaping @MainActor () -> Void
    ) {
        guard tracker == nil else { return }
        tracker = ObservationTracker(
            read: { [weak viewModel] in
                _ = viewModel?.snapshot
                if includesVolumeChanges {
                    _ = viewModel?.volumeRevision
                }
            },
            onChange: handler
        )
    }

    /// Stops tracking and releases the Observation registration.
    func stopTrackingModelChanges(in tracker: inout ObservationTracker?) {
        tracker?.cancel()
        tracker = nil
    }

    /// Starts a `didBecomeActive` subscription if one is not already running, for panes that
    /// show external system state (authorization, login items) the user can change in another
    /// app and bring back with a switch away and an activation.
    func startTrackingAppActivation(
        in task: inout Task<Void, Never>?,
        handler: @escaping @MainActor () async -> Void
    ) {
        guard task == nil else { return }
        task = Task { @MainActor in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification
            ) {
                guard !Task.isCancelled else { break }
                await handler()
            }
        }
    }

    /// Cancels an activation subscription started by `startTrackingAppActivation`.
    func stopTrackingAppActivation(in task: inout Task<Void, Never>?) {
        task?.cancel()
        task = nil
    }
}
