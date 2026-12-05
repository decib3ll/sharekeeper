import AppKit
import ServiceManagement
import SwiftUI

/// General preferences covering Launch at Login, background watchdog interval, network status, and app metadata.
struct GeneralSettingsView: View {
    @Environment(AppViewModel.self) private var viewModel

    @State private var launchAtLoginEnabled = false
    @State private var loginItemStatus: SMAppService.Status = .notRegistered
    @State private var launchAtLoginError: String?

    private let developerURL = URL(string: "https://codeberg.org/bell")

    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at Login", isOn: Binding(
                    get: { launchAtLoginEnabled },
                    set: { updateLaunchAtLogin($0) }
                ))

                if loginItemStatus == .requiresApproval {
                    HStack {
                        Label(
                            "Requires approval in System Settings > Login Items.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)

                        Spacer()

                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .controlSize(.small)
                    }
                }

                if let launchAtLoginError {
                    Text(launchAtLoginError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Resilience Watchdog") {
                Picker("Check Interval", selection: Binding(
                    get: { viewModel.preferences.watchdogInterval },
                    set: { newInterval in
                        Task {
                            await viewModel.updateWatchdogInterval(newInterval)
                        }
                    }
                )) {
                    ForEach(WatchdogInterval.allCases) { interval in
                        Text(interval.label).tag(interval)
                    }
                }
                .pickerStyle(.segmented)

                Text("Periodically verifies mounted shares and reconnects dropped or stale volumes, waiting progressively longer between failed attempts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("Network Status:")
                        .foregroundStyle(.secondary)
                    Text(viewModel.networkSummary)
                    Spacer()
                    Button("Mount All") {
                        Task {
                            await viewModel.mountAll()
                        }
                    }
                    .disabled(viewModel.isCheckingAll || viewModel.shares.isEmpty)
                }
            }

            Section("About") {
                LabeledContent("Application", value: "ShareKeeper \(appVersionText)")
                LabeledContent("Developer", value: "belle")

                if let developerURL {
                    LabeledContent("Website") {
                        Link("codeberg.org/bell", destination: developerURL)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshLaunchAtLoginStatus()
        }
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        loginItemStatus = status
        launchAtLoginEnabled = (status == .enabled || status == .requiresApproval)
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginError = String(localized: "Unable to update Login Item: \(error.localizedDescription)")
        }
        refreshLaunchAtLoginStatus()
    }
}
