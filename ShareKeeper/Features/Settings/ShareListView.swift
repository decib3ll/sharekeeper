import SwiftUI

/// Sidebar and detail view for adding, selecting, editing, and removing configured shares.
struct ShareListView: View {
    @Environment(AppViewModel.self) private var viewModel
    @State private var selectedShareID: UUID?
    @State private var draftNewShare: ShareConfig?
    @State private var sharePendingDeletion: ShareConfig?
    @State private var operationError: String?

    var body: some View {
        HSplitView {
            sidebarPane
                .frame(minWidth: 210, idealWidth: 230, maxWidth: 265)

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selectedShareID == nil && draftNewShare == nil {
                selectedShareID = viewModel.shares.first?.id
            }
        }
        .onChange(of: viewModel.shares.map(\.id)) { _, ids in
            if let selectedShareID, !ids.contains(selectedShareID) {
                self.selectedShareID = ids.first
            }
        }
        .alert(
            "Delete Share?",
            isPresented: Binding(
                get: { sharePendingDeletion != nil },
                set: { isPresented in
                    if !isPresented {
                        sharePendingDeletion = nil
                    }
                }
            ),
            presenting: sharePendingDeletion
        ) { share in
            Button("Delete", role: .destructive) {
                Task {
                    let result = await viewModel.deleteShare(share)
                    operationError = result.errorMessage
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { share in
            Text(
                "“\(share.effectiveDisplayName)” will be disconnected and removed from ShareKeeper, including its saved password."
            )
        }
    }

    private var sidebarPane: some View {
        VStack(spacing: 0) {
            List(selection: Binding(
                get: { draftNewShare == nil ? selectedShareID : nil },
                set: { newID in
                    draftNewShare = nil
                    selectedShareID = newID
                    operationError = nil
                }
            )) {
                ForEach(viewModel.shares) { share in
                    sidebarRow(for: share)
                        .tag(share.id)
                }
            }
            // Use inset list style inside TabView Settings windows so AppKit
            // keeps the sidebar strictly below the Settings top toolbar bar.
            .listStyle(.inset)

            Divider()

            HStack(spacing: 4) {
                Button {
                    startNewShareDraft()
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 22)
                }
                .help("Add Share")
                .accessibilityLabel("Add Share")

                Button {
                    requestDeleteSelectedShare()
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 24, height: 22)
                }
                .disabled(selectedShare == nil && draftNewShare == nil)
                .help("Remove Selected Share")
                .accessibilityLabel("Remove Selected Share")

                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if let operationError {
                Text(operationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }
        }
    }

    private func sidebarRow(for share: ShareConfig) -> some View {
        let status = viewModel.status(for: share)

        return HStack(spacing: 8) {
            Image(systemName: status.symbolName)
                .foregroundStyle(status.tint)
                .font(.caption)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(share.effectiveDisplayName)
                        .lineLimit(1)

                    ProtocolBadge(protocolType: share.protocolType)
                }

                Text(share.destinationSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private var detailPane: some View {
        if let draft = draftNewShare {
            ShareEditorView(
                share: draft,
                isNewShare: true,
                onSaved: { savedID in
                    draftNewShare = nil
                    selectedShareID = savedID
                },
                onCancelNew: {
                    draftNewShare = nil
                    selectedShareID = viewModel.shares.first?.id
                }
            )
            .id(draft.id)
        } else if let selectedShare {
            ShareEditorView(
                share: selectedShare,
                isNewShare: false,
                onSaved: { savedID in
                    selectedShareID = savedID
                },
                onCancelNew: nil
            )
            .id(selectedShare.id)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Select or Add a Network Share")
                    .font(.headline)
                Text("Configured SMB, FTP, NFS, and WebDAV shares are kept mounted automatically across drops, sleep/wake cycles, and network switches.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button("Add Share") {
                    startNewShareDraft()
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }

    private var selectedShare: ShareConfig? {
        guard let selectedShareID else { return nil }
        return viewModel.shares.first { $0.id == selectedShareID }
    }

    private func startNewShareDraft() {
        operationError = nil
        draftNewShare = ShareConfig(displayName: String(localized: "New Share"))
    }

    private func requestDeleteSelectedShare() {
        if draftNewShare != nil {
            draftNewShare = nil
            selectedShareID = viewModel.shares.first?.id
            return
        }
        sharePendingDeletion = selectedShare
    }
}
