import SwiftUI

/// Main Preferences window organized with Shares first, followed by General, Notifications, and Logs.
struct SettingsView: View {
    var body: some View {
        TabView {
            ShareListView()
                .tabItem {
                    Label("Shares", systemImage: "externaldrive.connected.to.line.below")
                }

            GeneralSettingsView()
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            NotificationSettingsView()
                .tabItem {
                    Label("Notifications", systemImage: "bell.badge")
                }

            LogsView()
                .tabItem {
                    Label("Logs", systemImage: "doc.text.magnifyingglass")
                }
        }
        .frame(minWidth: 720, minHeight: 490)
    }
}
