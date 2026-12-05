import SwiftUI

extension MountStatus {
    /// Status color for icons. Kept in the presentation layer so the core model
    /// stays independent of SwiftUI and every screen uses the same semantics.
    var tint: Color {
        switch self {
        case .connected:
            return .green
        case .connecting:
            return .blue
        case .notMounted:
            return .secondary
        case let .disconnected(lastError):
            return lastError == nil ? .secondary : .red
        case .unreachable, .waitingForWiFi:
            return .orange
        case .error:
            return .red
        }
    }

    /// Quieter color for secondary status text so it does not compete with the icon.
    var labelTint: Color {
        switch self {
        case .error, .waitingForWiFi:
            return tint
        case let .disconnected(lastError):
            return lastError == nil ? .secondary : .red
        case .connected, .connecting, .notMounted, .unreachable:
            return .secondary
        }
    }
}
