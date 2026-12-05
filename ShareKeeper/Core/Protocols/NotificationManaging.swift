import Foundation

/// High-level alert events emitted by `MountEngine` for optional user notifications.
nonisolated enum ShareAlertEvent: Hashable, Sendable {
    case unexpectedDisconnect(reason: String?)
    case recovered(mountPointName: String)
    case persistentFailure(consecutiveFailures: Int, lastError: String)

    var throttleKey: String {
        switch self {
        case .unexpectedDisconnect:
            return "disconnect"
        case .recovered:
            return "recovery"
        case .persistentFailure:
            return "persistent_failure"
        }
    }
}

/// The current OS-level notification permission, independent of the app preference.
nonisolated enum NotificationAuthorizationStatus: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional

    var allowsDelivery: Bool {
        self == .authorized || self == .provisional
    }
}

/// Abstraction managing user notification authorization, delivery, and flapping throttling.
protocol NotificationManaging: Sendable {
    nonisolated func requestAuthorization() async -> Bool
    nonisolated func authorizationStatus() async -> NotificationAuthorizationStatus
    nonisolated func updatePreferences(_ preferences: NotificationPreferences) async
    nonisolated func notify(share: ShareConfig, event: ShareAlertEvent) async
}
