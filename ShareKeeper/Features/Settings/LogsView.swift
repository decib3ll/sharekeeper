import AppKit
import SwiftUI

/// Displays the last 50 timestamped mount/disconnect diagnostic events with Copy and Clear actions.
struct LogsView: View {
    @Environment(AppViewModel.self) private var viewModel
    @State private var didCopy = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Recent Mount & Disconnect Events (Last 50)")
                    .font(.headline)

                Spacer()

                Button(didCopy ? String(localized: "Copied") : String(localized: "Copy Logs")) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(viewModel.formattedLogsText(), forType: .string)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                }
                .disabled(viewModel.logs.isEmpty)

                Button("Clear") {
                    Task {
                        await viewModel.clearLogs()
                    }
                }
                .disabled(viewModel.logs.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if viewModel.logs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.alignleft")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No events logged yet.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(viewModel.logs) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Self.timeFormatter.string(from: entry.timestamp))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)

                        Image(systemName: entry.level.symbolName)
                            .foregroundStyle(levelColor(entry.level))
                            .font(.caption)

                        if let protocolLabel = entry.protocolLabel {
                            ProtocolBadge(label: protocolLabel)
                        }

                        Text(entry.shareName)
                            .font(.caption.weight(.semibold))
                            .frame(width: 110, alignment: .leading)
                            .lineLimit(1)

                        Text(entry.message)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 1)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    private func levelColor(_ level: LogEntry.Level) -> Color {
        switch level {
        case .info:
            return .secondary
        case .success:
            return .green
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }
}
