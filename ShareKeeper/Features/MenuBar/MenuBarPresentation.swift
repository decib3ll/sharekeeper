import Foundation

/// Menu-bar-specific presentation derived from the app's shared observable state.
extension AppViewModel {
    var hasDisconnectedShare: Bool {
        shares.contains { share in
            !(statuses[share.id]?.isConnected ?? false)
        }
    }

    var menuBarSymbolName: String {
        if shares.isEmpty {
            return "externaldrive"
        }
        return hasDisconnectedShare
            ? "externaldrive.badge.exclamationmark"
            : "externaldrive.connected.to.line.below"
    }

    var menuBarAccessibilityLabel: String {
        if shares.isEmpty {
            return "ShareKeeper"
        }
        let connectedCount = shares.filter { status(for: $0).isConnected }.count
        return String(localized: "ShareKeeper (\(connectedCount) of \(shares.count) mounted)")
    }
}
