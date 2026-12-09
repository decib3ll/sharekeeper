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

/// Combined presentation for a share's mount status, diagnostic stage, pause state, and retry countdown.
struct ShareStatusPresentation {
    let symbolName: String
    let iconTint: NSColor
    let labelTint: NSColor
    let statusText: String
    let compactDiagnosticBadge: String?
    let diagnosticTooltip: String?
    let isRetryAction: Bool

    init(
        share: ShareConfig,
        status: MountStatus,
        mountPoints: [URL],
        retryState: ShareRetryState?,
        diagnostic: ConnectionDiagnostic? = nil,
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
            self.compactDiagnosticBadge = nil
            self.diagnosticTooltip = nil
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
            self.compactDiagnosticBadge = nil
            self.diagnosticTooltip = nil
            self.statusText = status.statusText
            return
        }

        if let diagnostic {
            self.diagnosticTooltip = String(
                localized: "\(diagnostic.stage.title): \(diagnostic.summary)\nNext step: \(diagnostic.nextStep)"
            )
        } else {
            self.diagnosticTooltip = nil
        }

        if share.isAutoReconnectPaused {
            self.symbolName = "pause.circle.fill"
            self.iconTint = .secondaryLabelColor
            self.labelTint = .secondaryLabelColor
            self.compactDiagnosticBadge = ConnectionFailureStage.paused.compactBadgeText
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
                self.compactDiagnosticBadge = ConnectionFailureStage.retryLimit.compactBadgeText
                if let diagnostic, diagnostic.stage != .retryLimit, diagnostic.stage != .paused, diagnostic.stage != .unknown {
                    self.statusText = String(localized: "\(diagnostic.stage.compactBadgeText) • Retry limit reached (\(retryState.attempt))")
                } else {
                    self.statusText = String(localized: "\(status.statusText) • Retry limit reached (\(retryState.attempt))")
                }
                return
            }

            if let diagnostic, diagnostic.stage != .paused, diagnostic.stage != .retryLimit, diagnostic.stage != .unknown {
                self.symbolName = diagnostic.stage.symbolName
                self.iconTint = Self.iconTint(for: diagnostic.stage, fallback: status.tint)
                self.labelTint = Self.labelTint(for: diagnostic.stage, fallback: status.labelTint)
                self.compactDiagnosticBadge = diagnostic.stage.compactBadgeText
            } else {
                self.symbolName = status.symbolName
                self.iconTint = status.tint
                self.labelTint = status.labelTint
                self.compactDiagnosticBadge = diagnostic?.stage.compactBadgeText
            }

            let prefixText: String
            if let diagnostic, diagnostic.stage != .paused, diagnostic.stage != .retryLimit, diagnostic.stage != .unknown {
                prefixText = diagnostic.stage.compactBadgeText
            } else {
                prefixText = status.statusText
            }

            if let nextRetryDate = retryState.nextRetryDate {
                let remaining = max(0, Int(ceil(nextRetryDate.timeIntervalSince(now))))
                if remaining > 0 {
                    if let maxAttempts = share.retryPolicy.maxAttempts {
                        self.statusText = String(localized: "\(prefixText) • Retry \(retryState.attempt)/\(maxAttempts) in \(remaining)s")
                    } else {
                        self.statusText = String(localized: "\(prefixText) • Retrying in \(remaining)s")
                    }
                } else {
                    self.statusText = String(localized: "\(prefixText) • Retrying soon")
                }
                return
            }

            self.statusText = prefixText
            return
        }

        if let diagnostic {
            self.symbolName = diagnostic.stage.symbolName
            self.iconTint = Self.iconTint(for: diagnostic.stage, fallback: status.tint)
            self.labelTint = Self.labelTint(for: diagnostic.stage, fallback: status.labelTint)
            self.compactDiagnosticBadge = diagnostic.stage.compactBadgeText
            self.statusText = diagnostic.stage == .unknown ? status.statusText : diagnostic.stage.compactBadgeText
            return
        }

        self.symbolName = status.symbolName
        self.iconTint = status.tint
        self.labelTint = status.labelTint
        self.compactDiagnosticBadge = nil
        self.statusText = status.statusText
    }

    private static func iconTint(for stage: ConnectionFailureStage, fallback: NSColor) -> NSColor {
        switch stage {
        case .paused, .cancelled:
            return .secondaryLabelColor
        case .wifiFilter, .dnsResolution, .localNetwork, .hostReachability, .mountConflict:
            return .statusWarning
        case .configuration, .authentication, .authorization, .sharePath, .protocolSupport, .retryLimit, .unknown:
            return .statusError
        }
    }

    private static func labelTint(for stage: ConnectionFailureStage, fallback: NSColor) -> NSColor {
        switch stage {
        case .paused, .cancelled:
            return .secondaryLabelColor
        case .wifiFilter, .dnsResolution, .localNetwork, .hostReachability, .mountConflict:
            return .statusWarning
        case .configuration, .authentication, .authorization, .sharePath, .protocolSupport, .retryLimit, .unknown:
            return .statusError
        }
    }
}
