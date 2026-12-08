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

/// Combined presentation for a share's mount status, pause state, and retry countdown.
struct ShareStatusPresentation {
    let symbolName: String
    let iconTint: NSColor
    let labelTint: NSColor
    let statusText: String
    let isRetryAction: Bool

    init(
        share: ShareConfig,
        status: MountStatus,
        mountPoints: [URL],
        retryState: ShareRetryState?,
        now: Date = Date()
    ) {
        let isFailureStatus: Bool = {
            switch status {
            case .unreachable, .error:
                return true
            case let .disconnected(lastError):
                return lastError != nil
            case .connected, .connecting, .notMounted, .waitingForWiFi:
                return false
            }
        }()
        self.isRetryAction = !status.isConnected && !status.isConnecting && (retryState != nil || isFailureStatus)

        if status.isConnected {
            self.symbolName = status.symbolName
            self.iconTint = status.tint
            self.labelTint = status.labelTint
            let baseText: String
            if mountPoints.count > 1 {
                let names = mountPoints.map(\.lastPathComponent).joined(separator: ", ")
                baseText = String(localized: "Connected (\(names))")
            } else {
                baseText = status.statusText
            }
            self.statusText = share.isAutoReconnectPaused
                ? String(localized: "\(baseText) • Auto-reconnect paused")
                : baseText
            return
        }

        if status.isConnecting {
            self.symbolName = status.symbolName
            self.iconTint = status.tint
            self.labelTint = status.labelTint
            self.statusText = status.statusText
            return
        }

        if share.isAutoReconnectPaused {
            self.symbolName = "pause.circle.fill"
            self.iconTint = .secondaryLabelColor
            self.labelTint = .secondaryLabelColor
            switch status {
            case .notMounted:
                self.statusText = String(localized: "Auto-reconnect paused")
            case let .disconnected(lastError) where lastError == nil:
                self.statusText = String(localized: "Auto-reconnect paused")
            default:
                self.statusText = String(localized: "Paused • \(status.statusText)")
            }
            return
        }

        if let retryState {
            if retryState.isExhausted {
                self.symbolName = "exclamationmark.triangle.fill"
                self.iconTint = .statusError
                self.labelTint = .statusError
                self.statusText = String(localized: "\(status.statusText) • Retry limit reached (\(retryState.attempt))")
                return
            }

            self.symbolName = status.symbolName
            self.iconTint = status.tint
            self.labelTint = status.labelTint

            if let nextRetryDate = retryState.nextRetryDate {
                let remaining = max(0, Int(ceil(nextRetryDate.timeIntervalSince(now))))
                if remaining > 0 {
                    if let maxAttempts = share.retryPolicy.maxAttempts {
                        self.statusText = String(localized: "\(status.statusText) • Retry \(retryState.attempt)/\(maxAttempts) in \(remaining)s")
                    } else {
                        self.statusText = String(localized: "\(status.statusText) • Retrying in \(remaining)s")
                    }
                } else {
                    self.statusText = String(localized: "\(status.statusText) • Retrying soon")
                }
                return
            }

            self.statusText = status.statusText
            return
        }

        self.symbolName = status.symbolName
        self.iconTint = status.tint
        self.labelTint = status.labelTint
        self.statusText = status.statusText
    }
}
