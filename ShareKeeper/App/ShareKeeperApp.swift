import SwiftUI

/// Menu bar entry point and Settings scene for ShareKeeper.
@main
struct ShareKeeperApp: App {
    @State private var dependencies = AppDependencies()

    var body: some Scene {
        MenuBarExtra(
            dependencies.appViewModel.menuBarAccessibilityLabel,
            systemImage: dependencies.appViewModel.menuBarSymbolName
        ) {
            MenuBarView()
                .environment(dependencies.appViewModel)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(dependencies.appViewModel)
        }
    }
}
