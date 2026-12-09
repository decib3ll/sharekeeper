import Foundation

/// Which visual state the menu bar icon represents. Precedence: a share that needs attention
/// outranks paused-only, which outranks the plain connected glyph.
nonisolated enum MenuBarIconState: Equatable, Sendable {
    case empty
    case attention(needsAttention: Int, mounted: Int, total: Int)
    case pausedOnly(paused: Int, mounted: Int, total: Int)
    case connected(total: Int)
}

/// Menu-bar-specific presentation derived from the app's shared observable state.
extension AppViewModel {
    var menuBarIconState: MenuBarIconState {
        let total = shares.count
        guard total > 0 else { return .empty }

        let mountedCount = shares.filter { status(for: $0).isConnected }.count
        let pausedShares = shares.filter(\.isAutoReconnectPaused)
        let attentionCount = shares.filter { share in
            !share.isAutoReconnectPaused && !(status(for: share).isConnected)
        }.count

        if attentionCount > 0 {
            return .attention(needsAttention: attentionCount, mounted: mountedCount, total: total)
        }
        if !pausedShares.isEmpty {
            return .pausedOnly(paused: pausedShares.count, mounted: mountedCount, total: total)
        }
        return .connected(total: total)
    }

    /// All symbols below are present on the macOS 27 SDK (verified via `NSImage(systemSymbolName:)`).
    var menuBarSymbolName: String {
        switch menuBarIconState {
        case .empty:
            return "externaldrive"
        case .attention:
            return "externaldrive.badge.exclamationmark"
        case .pausedOnly:
            return "pause.circle"
        case .connected:
            return "externaldrive.connected.to.line.below"
        }
    }

    var menuBarAccessibilityLabel: String {
        switch menuBarIconState {
        case .empty:
            return String(localized: "ShareKeeper")
        case let .attention(needsAttention, mounted, total):
            return String(
                localized: "ShareKeeper (\(mounted) of \(total) mounted, \(needsAttention) need attention)"
            )
        case let .pausedOnly(paused, mounted, total):
            return String(localized: "ShareKeeper (\(mounted) of \(total) mounted, \(paused) paused)")
        case let .connected(total):
            return String(localized: "ShareKeeper (\(total) of \(total) mounted)")
        }
    }
}
