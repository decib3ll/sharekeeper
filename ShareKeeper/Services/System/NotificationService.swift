import Foundation
import os
import UserNotifications

/// Optional `UNUserNotificationCenter` wrapper with per-share event throttling
/// so flapping networks never spam Notification Center.
actor NotificationService: NotificationManaging {
    private let throttleInterval: TimeInterval
    private var preferences: NotificationPreferences
    private var lastNotificationDates: [String: Date] = [:]

    init(
        preferences: NotificationPreferences = NotificationPreferences(),
        throttleInterval: TimeInterval = 300
    ) {
        self.preferences = preferences
        self.throttleInterval = throttleInterval
    }

    private var hasAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func requestAuthorization() async -> Bool {
        guard hasAppBundle else {
            return false
        }
        let center = UNUserNotificationCenter.current()
        do {
            return try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            AppLog.notifications.error(
                "Notification authorization request failed: \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }

    func authorizationStatus() async -> NotificationAuthorizationStatus {
        guard hasAppBundle else {
            return .denied
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.map(settings.authorizationStatus)
    }

    func updatePreferences(_ preferences: NotificationPreferences) async {
        self.preferences = preferences
    }

    func notify(share: ShareConfig, event: ShareAlertEvent) async {
        guard preferences.isEnabled, hasAppBundle else {
            return
        }

        switch event {
        case .unexpectedDisconnect:
            guard preferences.notifyOnUnexpectedDisconnect else { return }
        case .recovered:
            guard preferences.notifyOnRecovery else { return }
        case .persistentFailure:
            guard preferences.notifyOnPersistentFailure else { return }
        }

        let center = UNUserNotificationCenter.current()
        guard await authorizationStatus().allowsDelivery else {
            return
        }

        let key = "\(share.id.uuidString):\(event.throttleKey)"
        let now = Date()
        if let lastSent = lastNotificationDates[key],
           now.timeIntervalSince(lastSent) < throttleInterval {
            return
        }

        let content = UNMutableNotificationContent()
        content.subtitle = String(localized: "\(share.effectiveDisplayName) (\(share.protocolType.shortBadge))")

        switch event {
        case let .unexpectedDisconnect(reason):
            content.title = String(localized: "Share Disconnected")
            content.body = reason ?? String(localized: "Unexpectedly unmounted by macOS. ShareKeeper will attempt to reconnect.")
            content.sound = .default

        case let .recovered(mountPointName):
            content.title = String(localized: "Share Recovered")
            content.body = String(localized: "Remounted automatically at \(mountPointName).")

        case let .persistentFailure(consecutiveFailures, lastError):
            content.title = String(localized: "Share Mount Failing")
            content.body = String(localized: "Failed \(consecutiveFailures) consecutive attempts: \(lastError)")
            content.sound = .default
        }

        let request = UNNotificationRequest(
            identifier: "org.codeberg.bell.sharekeeper.\(key).\(Int(now.timeIntervalSince1970))",
            content: content,
            trigger: nil
        )

        do {
            try await center.add(request)
            lastNotificationDates[key] = now
            lastNotificationDates = lastNotificationDates.filter {
                now.timeIntervalSince($0.value) < throttleInterval
            }
        } catch {
            // Notification delivery failure must never disrupt mount operations.
            AppLog.notifications.error(
                "Could not deliver notification for \(share.effectiveDisplayName, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    nonisolated private static func map(_ status: UNAuthorizationStatus) -> NotificationAuthorizationStatus {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .authorized:
            return .authorized
        case .provisional:
            return .provisional
        @unknown default:
            return .denied
        }
    }
}
