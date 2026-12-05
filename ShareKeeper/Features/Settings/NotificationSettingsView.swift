import AppKit
import SwiftUI

/// Granular opt-in notification preferences with system permission handling.
struct NotificationSettingsView: View {
    @Environment(AppViewModel.self) private var viewModel
    @State private var permissionDeniedWarning = false
    @State private var authorizationStatus: NotificationAuthorizationStatus = .notDetermined

    private var notifications: NotificationPreferences {
        viewModel.preferences.notifications
    }

    var body: some View {
        Form {
            Section("Alerts") {
                Toggle("Enable Notifications", isOn: Binding(
                    get: { notifications.isEnabled },
                    set: { newValue in
                        var updated = notifications
                        updated.isEnabled = newValue
                        applyPreferences(updated, requestedEnable: newValue)
                    }
                ))

                if permissionDeniedWarning {
                    HStack(spacing: 8) {
                        Label(
                            "Notifications are not authorized in macOS System Settings.",
                            systemImage: "bell.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)

                        Spacer()

                        if authorizationStatus == .notDetermined {
                            Button("Request Permission") {
                                Task {
                                    _ = await viewModel.requestNotificationAuthorization()
                                    await refreshAuthorizationWarning()
                                }
                            }
                            .controlSize(.small)
                        } else {
                            Button("Open Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Event Types") {
                Toggle("Notify on unexpected disconnect", isOn: Binding(
                    get: { notifications.notifyOnUnexpectedDisconnect },
                    set: { newValue in
                        var updated = notifications
                        updated.notifyOnUnexpectedDisconnect = newValue
                        applyPreferences(updated, requestedEnable: false)
                    }
                ))

                Toggle("Notify on automatic recovery / remount", isOn: Binding(
                    get: { notifications.notifyOnRecovery },
                    set: { newValue in
                        var updated = notifications
                        updated.notifyOnRecovery = newValue
                        applyPreferences(updated, requestedEnable: false)
                    }
                ))

                Toggle("Notify on persistent mount failure (after 3 consecutive failures)", isOn: Binding(
                    get: { notifications.notifyOnPersistentFailure },
                    set: { newValue in
                        var updated = notifications
                        updated.notifyOnPersistentFailure = newValue
                        applyPreferences(updated, requestedEnable: false)
                    }
                ))
            }
            .disabled(!notifications.isEnabled)

            Section {
                Text("Duplicate alerts for the same share and event type are automatically throttled (5-minute cooldown) so flapping networks never flood Notification Center.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: notifications.isEnabled) {
            await refreshAuthorizationWarning()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await refreshAuthorizationWarning()
            }
        }
    }

    private func applyPreferences(_ updated: NotificationPreferences, requestedEnable: Bool) {
        permissionDeniedWarning = false
        Task {
            let applied = await viewModel.updateNotificationPreferences(updated)
            if requestedEnable && !applied.isEnabled {
                permissionDeniedWarning = true
            } else {
                await refreshAuthorizationWarning()
            }
        }
    }

    private func refreshAuthorizationWarning() async {
        let status = await viewModel.notificationAuthorizationStatus()
        authorizationStatus = status
        permissionDeniedWarning = notifications.isEnabled && !status.allowsDelivery
    }
}
