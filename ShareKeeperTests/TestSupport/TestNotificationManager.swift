import Foundation
import os
@testable import ShareKeeper

/// Thread-safe `NotificationManaging` test double recording authorization calls,
/// preference updates, and delivered alert events.
nonisolated final class TestNotificationManager: NotificationManaging, @unchecked Sendable {
    struct RecordedEvent: Equatable, Sendable {
        let share: ShareConfig
        let event: ShareAlertEvent
    }

    private struct State: Sendable {
        var authorizationStatus: NotificationAuthorizationStatus
        var requestAuthorizationResult: Bool
        var requestAuthorizationCallCount = 0
        var updatedPreferences: [NotificationPreferences] = []
        var sentEvents: [RecordedEvent] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(
        authorizationStatus: NotificationAuthorizationStatus = .authorized,
        requestAuthorizationResult: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                authorizationStatus: authorizationStatus,
                requestAuthorizationResult: requestAuthorizationResult
            )
        )
    }

    func setAuthorizationStatus(_ status: NotificationAuthorizationStatus) {
        lock.withLock { $0.authorizationStatus = status }
    }

    func setRequestAuthorizationResult(_ granted: Bool) {
        lock.withLock { $0.requestAuthorizationResult = granted }
    }

    func requestAuthCallCount() -> Int {
        lock.withLock { $0.requestAuthorizationCallCount }
    }

    func recordedPreferenceUpdates() -> [NotificationPreferences] {
        lock.withLock { $0.updatedPreferences }
    }

    func recordedEvents() -> [RecordedEvent] {
        lock.withLock { $0.sentEvents }
    }

    nonisolated func requestAuthorization() async -> Bool {
        lock.withLock { state in
            state.requestAuthorizationCallCount += 1
            return state.requestAuthorizationResult
        }
    }

    nonisolated func authorizationStatus() async -> NotificationAuthorizationStatus {
        lock.withLock { $0.authorizationStatus }
    }

    nonisolated func updatePreferences(_ preferences: NotificationPreferences) async {
        lock.withLock { $0.updatedPreferences.append(preferences) }
    }

    nonisolated func notify(share: ShareConfig, event: ShareAlertEvent) async {
        lock.withLock { $0.sentEvents.append(RecordedEvent(share: share, event: event)) }
    }
}
