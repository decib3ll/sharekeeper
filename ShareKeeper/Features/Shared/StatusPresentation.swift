import AppKit

extension MountStatus {
    /// Status color for icons. Uses Asset Catalog colors calibrated for Light, Dark,
    /// and High Contrast appearances while keeping the core model independent of AppKit.
    var tint: NSColor {
        switch self {
        case .connected:
            return .statusSuccess
        case .connecting:
            return .statusConnecting
        case .notMounted:
            return .secondaryLabelColor
        case let .disconnected(lastError):
            return lastError == nil ? .secondaryLabelColor : .statusError
        case .unreachable, .waitingForWiFi:
            return .statusWarning
        case .error:
            return .statusError
        }
    }

    /// Quieter color for secondary status text so it does not compete with the icon.
    var labelTint: NSColor {
        switch self {
        case .error, .waitingForWiFi:
            return tint
        case let .disconnected(lastError):
            return lastError == nil ? .secondaryLabelColor : .statusError
        case .connected, .connecting, .notMounted, .unreachable:
            return .secondaryLabelColor
        }
    }
}
