import AppKit
import SwiftUI

/// Menu bar dropdown showing live share statuses and one-click mount/unmount actions.
struct MenuBarView: View {
    @Environment(AppViewModel.self) private var viewModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            Divider()

            if viewModel.shares.isEmpty {
                emptyStateSection
            } else {
                shareListSection
            }

            Divider()

            footerSection
        }
        .frame(width: 340)
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("ShareKeeper")
                    .font(.headline)
                Text(viewModel.networkSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                Task {
                    await viewModel.mountAll()
                }
            } label: {
                if viewModel.isCheckingAll {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                } else {
                    Label("Mount All", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.shares.isEmpty || viewModel.isCheckingAll)
            .accessibilityLabel(
                viewModel.isCheckingAll
                    ? String(localized: "Mounting all shares")
                    : String(localized: "Mount all shares")
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var emptyStateSection: some View {
        VStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No Network Shares Configured")
                .font(.subheadline.weight(.medium))
            Text("Open Settings to add SMB, FTP, NFS, or WebDAV shares.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button("Open Settings...") {
                openSettingsWindow()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }

    private var shareListSection: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(viewModel.shares) { share in
                    shareRow(share)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: 320)
    }

    private func shareRow(_ share: ShareConfig) -> some View {
        let status = viewModel.status(for: share)

        return HStack(spacing: 10) {
            Button {
                if status.isConnected {
                    viewModel.openInFinder(for: share)
                    dismiss()
                } else {
                    Task {
                        await viewModel.mountShare(share)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    statusIndicator(for: status)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(share.effectiveDisplayName)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            ProtocolBadge(protocolType: share.protocolType)
                        }

                        Text(status.statusText)
                            .font(.caption)
                            .foregroundStyle(status.labelTint)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(rowHelpText(for: share, status: status))

            Button {
                Task {
                    await viewModel.toggleMount(for: share)
                }
            } label: {
                Image(systemName: status.isConnected ? "eject.fill" : "arrow.clockwise")
                    .font(.caption)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(status.isConnecting)
            .help(status.isConnected ? String(localized: "Unmount share") : String(localized: "Connect share"))
            .accessibilityLabel(
                status.isConnected
                    ? String(localized: "Unmount \(share.effectiveDisplayName)")
                    : String(localized: "Connect \(share.effectiveDisplayName)")
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    @ViewBuilder
    private func statusIndicator(for status: MountStatus) -> some View {
        if status.isConnecting {
            ProgressView()
                .controlSize(.small)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: status.symbolName)
                .font(.system(size: 13))
                .foregroundStyle(status.tint)
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        }
    }

    private func rowHelpText(for share: ShareConfig, status: MountStatus) -> String {
        var base = status.isConnected
            ? String(localized: "Open in Finder")
            : String(localized: "Click to connect")
        if let readOnlyNote = share.protocolType.readOnlyNote {
            base += " — \(readOnlyNote)"
        }
        return base
    }

    private var footerSection: some View {
        HStack {
            Button {
                openSettingsWindow()
            } label: {
                Label("Settings...", systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: .command)

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func openSettingsWindow() {
        // Trigger Settings scene and activation before dismissing the MenuBarExtra popover
        // so the SwiftUI environment stays intact while the Settings window opens.
        openSettings()
        NSApp.activate()
        dismiss()
    }
}
