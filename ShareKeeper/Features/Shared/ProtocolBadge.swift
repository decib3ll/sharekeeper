import SwiftUI

/// Compact protocol pill shared by the menu bar, share list, and log rows.
struct ProtocolBadge: View {
    private let label: String
    private let badgeAccessibilityLabel: String

    init(protocolType: ShareProtocol) {
        self.label = protocolType.shortBadge
        self.badgeAccessibilityLabel = protocolType.displayName
    }

    init(label: String, accessibilityLabel: String? = nil) {
        self.label = label
        self.badgeAccessibilityLabel = accessibilityLabel ?? label
    }

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.secondary.opacity(0.16))
            )
            .foregroundStyle(.secondary)
            .accessibilityLabel(badgeAccessibilityLabel)
    }
}
