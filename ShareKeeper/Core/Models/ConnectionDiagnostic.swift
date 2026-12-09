import Foundation
import Security

/// Classifies where a mount or pre-mount check was blocked or failed.
nonisolated enum ConnectionFailureStage: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case configuration
    case wifiFilter
    case dnsResolution
    case localNetwork
    case hostReachability
    case authentication
    case authorization
    case sharePath
    case protocolSupport
    case mountConflict
    case paused
    case retryLimit
    case cancelled
    case unknown

    var title: String {
        switch self {
        case .configuration:
            return String(localized: "Invalid Configuration")
        case .wifiFilter:
            return String(localized: "Wi-Fi Filter")
        case .dnsResolution:
            return String(localized: "DNS Resolution")
        case .localNetwork:
            return String(localized: "Local Network Offline")
        case .hostReachability:
            return String(localized: "Server Unreachable")
        case .authentication:
            return String(localized: "Authentication Failed")
        case .authorization:
            return String(localized: "Access Denied")
        case .sharePath:
            return String(localized: "Share Path Not Found")
        case .protocolSupport:
            return String(localized: "Unsupported Protocol")
        case .mountConflict:
            return String(localized: "Mount Conflict")
        case .paused:
            return String(localized: "Auto-Reconnect Paused")
        case .retryLimit:
            return String(localized: "Retry Limit Reached")
        case .cancelled:
            return String(localized: "Mount Canceled")
        case .unknown:
            return String(localized: "Mount Error")
        }
    }

    var compactBadgeText: String {
        switch self {
        case .configuration:
            return String(localized: "Invalid config")
        case .wifiFilter:
            return String(localized: "Wrong Wi-Fi")
        case .dnsResolution:
            return String(localized: "DNS failed")
        case .localNetwork:
            return String(localized: "Offline")
        case .hostReachability:
            return String(localized: "Unreachable")
        case .authentication:
            return String(localized: "Auth failed")
        case .authorization:
            return String(localized: "Access denied")
        case .sharePath:
            return String(localized: "Share not found")
        case .protocolSupport:
            return String(localized: "Unsupported protocol")
        case .mountConflict:
            return String(localized: "Already mounted")
        case .paused:
            return String(localized: "Paused")
        case .retryLimit:
            return String(localized: "Retry limit")
        case .cancelled:
            return String(localized: "Canceled")
        case .unknown:
            return String(localized: "Error")
        }
    }

    var symbolName: String {
        switch self {
        case .configuration:
            return "slider.horizontal.3"
        case .wifiFilter:
            return "wifi.exclamationmark"
        case .dnsResolution:
            return "network.slash"
        case .localNetwork:
            return "wifi.slash"
        case .hostReachability:
            return "server.rack"
        case .authentication:
            return "key.slash"
        case .authorization:
            return "lock.shield"
        case .sharePath:
            return "folder.badge.questionmark"
        case .protocolSupport:
            return "arrow.left.arrow.right.square"
        case .mountConflict:
            return "externaldrive.badge.checkmark"
        case .paused:
            return "pause.circle.fill"
        case .retryLimit:
            return "exclamationmark.arrow.circlepath"
        case .cancelled:
            return "xmark.circle"
        case .unknown:
            return "exclamationmark.triangle.fill"
        }
    }

    var defaultSummary: String {
        switch self {
        case .configuration:
            return String(localized: "The share configuration has an invalid host, port, or required share path.")
        case .wifiFilter:
            return String(localized: "The active Wi-Fi network does not match this share's required SSID.")
        case .dnsResolution:
            return String(localized: "The server hostname could not be resolved via DNS.")
        case .localNetwork:
            return String(localized: "This Mac appears to be offline or has no usable network interface.")
        case .hostReachability:
            return String(localized: "The server did not respond to a TCP connection check.")
        case .authentication:
            return String(localized: "The server rejected the username, password, or guest authentication.")
        case .authorization:
            return String(localized: "The server denied permission to mount this share.")
        case .sharePath:
            return String(localized: "The requested share name or export path was not found on the server.")
        case .protocolSupport:
            return String(localized: "The server does not support the configured protocol or SMB version.")
        case .mountConflict:
            return String(localized: "A volume for this share is already mounted or conflicts with an existing mount point.")
        case .paused:
            return String(localized: "Automatic reconnect is paused for this share.")
        case .retryLimit:
            return String(localized: "Automatic retries stopped after reaching the configured retry limit.")
        case .cancelled:
            return String(localized: "The mount operation was canceled before it completed.")
        case .unknown:
            return String(localized: "Mounting failed with an unexpected NetFS error.")
        }
    }

    var defaultNextStep: String {
        switch self {
        case .configuration:
            return String(localized: "Fix the share configuration and use Test Connection.")
        case .wifiFilter:
            return String(localized: "Join the configured Wi-Fi network, grant Location access, or change the Wi-Fi filter.")
        case .dnsResolution:
            return String(localized: "Check the hostname spelling or try the server's IP address.")
        case .localNetwork:
            return String(localized: "Reconnect Wi-Fi or Ethernet, check your VPN, or wait for the network to return.")
        case .hostReachability:
            return String(localized: "Verify the server is online, the port is correct, and firewall or VPN rules allow the connection.")
        case .authentication:
            return String(localized: "Re-enter credentials, verify the username, check Keychain access, or enable Guest/Anonymous if supported.")
        case .authorization:
            return String(localized: "Verify the account has permission to access this share, re-enter credentials, or check Keychain access.")
        case .sharePath:
            return String(localized: "Verify the share name or NFS/WebDAV export path, and confirm the account can access it.")
        case .protocolSupport:
            return String(localized: "Verify the protocol, port, and SMB version, or try WebDAVS or another supported protocol.")
        case .mountConflict:
            return String(localized: "Use the existing mounted volume or unmount it before retrying.")
        case .paused:
            return String(localized: "Resume automatic reconnect, or click Retry Now to mount manually.")
        case .retryLimit:
            return String(localized: "Click Retry Now to attempt reconnecting, or adjust the retry limit in Automatic Reconnect.")
        case .cancelled:
            return String(localized: "No action is needed. Try mounting again when ready.")
        case .unknown:
            return String(localized: "Copy the diagnostic report and check the server-side logs.")
        }
    }
}

/// Bounded per-share diagnostic describing the current failure or paused/retry-limit state.
nonisolated struct ConnectionDiagnostic: Codable, Equatable, Hashable, Sendable {
    let shareID: UUID
    let timestamp: Date
    let stage: ConnectionFailureStage
    let statusCode: Int32?
    let summary: String
    let nextStep: String
    let isTransient: Bool

    init(
        shareID: UUID,
        timestamp: Date = Date(),
        stage: ConnectionFailureStage,
        statusCode: Int32? = nil,
        summary: String,
        nextStep: String,
        isTransient: Bool
    ) {
        self.shareID = shareID
        self.timestamp = timestamp
        self.stage = stage
        self.statusCode = statusCode
        self.summary = summary.isEmpty ? stage.defaultSummary : summary
        self.nextStep = nextStep.isEmpty ? stage.defaultNextStep : nextStep
        self.isTransient = isTransient
    }

    func hasSameCause(as other: ConnectionDiagnostic) -> Bool {
        shareID == other.shareID
            && stage == other.stage
            && statusCode == other.statusCode
            && summary == other.summary
            && nextStep == other.nextStep
            && isTransient == other.isTransient
    }
}

/// Bounded per-share connection timestamps hydrated from persisted history and updated live.
nonisolated struct ShareConnectionSummary: Codable, Equatable, Hashable, Sendable {
    var lastConnectedAt: Date?
    var lastFailureAt: Date?
    var lastDisconnectAt: Date?
    var lastDiagnostic: ConnectionDiagnostic?

    init(
        lastConnectedAt: Date? = nil,
        lastFailureAt: Date? = nil,
        lastDisconnectAt: Date? = nil,
        lastDiagnostic: ConnectionDiagnostic? = nil
    ) {
        self.lastConnectedAt = lastConnectedAt
        self.lastFailureAt = lastFailureAt
        self.lastDisconnectAt = lastDisconnectAt
        self.lastDiagnostic = lastDiagnostic
    }
}

/// Distinct DNS resolution outcomes returned by `NetworkProbing.resolveHost`.
nonisolated enum HostResolutionResult: Equatable, Sendable {
    case resolved(addresses: [String], skippedIPLiteral: Bool)
    case notFound
    case temporaryFailure
    case timedOut
    case invalidHost

    var isResolved: Bool {
        if case .resolved = self {
            return true
        }
        return false
    }
}

/// Structural failure classifier based on pre-mount check outcomes and NetFS/POSIX status codes.
nonisolated enum DiagnosticClassifier {
    static func classifyConfigurationFailure(
        for share: ShareConfig,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let trimmedHost = share.normalizedHost
        let summary: String
        if trimmedHost.isEmpty {
            summary = String(localized: "No server host or IP address is configured.")
        } else if ShareProtocol.hasInvalidInlinePort(in: share.host) {
            summary = String(localized: "The port number in the host field is invalid.")
        } else if share.protocolType.requiresSharePath && share.normalizedSharePath.isEmpty {
            summary = String(localized: "\(share.protocolType.displayName) requires a share or export path.")
        } else {
            summary = String(localized: "Could not build a valid \(share.protocolType.displayName) mount URL.")
        }

        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .configuration,
            statusCode: nil,
            summary: summary,
            nextStep: ConnectionFailureStage.configuration.defaultNextStep,
            isTransient: false
        )
    }

    static func classifyWiFiFilterMismatch(
        for share: ShareConfig,
        requiredSSID: String,
        currentSSID: String?,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let summary: String
        if let currentSSID, !currentSSID.isEmpty {
            summary = String(localized: "Connected to Wi-Fi “\(currentSSID)”, but this share requires “\(requiredSSID)”.")
        } else {
            summary = String(localized: "Waiting for Wi-Fi “\(requiredSSID)” (current network name could not be determined).")
        }

        let nextStep = String(localized: "Join “\(requiredSSID)”, grant Location access for ShareKeeper if needed, or change the Wi-Fi filter.")

        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .wifiFilter,
            statusCode: nil,
            summary: summary,
            nextStep: nextStep,
            isTransient: true
        )
    }

    static func classifyDNSFailure(
        _ outcome: HostResolutionResult,
        for share: ShareConfig,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let host = share.normalizedHost.isEmpty ? share.host : share.normalizedHost
        let summary: String
        let nextStep: String
        let isTransient: Bool

        switch outcome {
        case .notFound:
            summary = String(localized: "Host “\(host)” could not be found via DNS.")
            nextStep = String(localized: "Check the hostname spelling or try the server's IP address.")
            isTransient = false
        case .temporaryFailure:
            summary = String(localized: "Temporary DNS failure while resolving “\(host)”.")
            nextStep = String(localized: "Wait a moment for DNS to recover, or try the server's IP address.")
            isTransient = true
        case .timedOut:
            summary = String(localized: "DNS resolution for “\(host)” timed out.")
            nextStep = String(localized: "Check your DNS and network connection, or try the server's IP address.")
            isTransient = true
        case .invalidHost:
            summary = String(localized: "Hostname “\(host)” is not a valid host or IP address.")
            nextStep = String(localized: "Correct the hostname or enter the server's IP address.")
            isTransient = false
        case .resolved:
            summary = ConnectionFailureStage.dnsResolution.defaultSummary
            nextStep = ConnectionFailureStage.dnsResolution.defaultNextStep
            isTransient = true
        }

        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .dnsResolution,
            statusCode: nil,
            summary: summary,
            nextStep: nextStep,
            isTransient: isTransient
        )
    }

    static func classifyLocalNetworkOffline(
        for share: ShareConfig,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .localNetwork,
            statusCode: nil,
            summary: String(localized: "Network connectivity is offline or no usable interface is available."),
            nextStep: ConnectionFailureStage.localNetwork.defaultNextStep,
            isTransient: true
        )
    }

    static func classifyHostUnreachable(
        for share: ShareConfig,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let host = share.normalizedHost.isEmpty ? share.host : share.normalizedHost
        let port = share.effectivePort
        let summary = String(localized: "Could not reach \(share.protocolType.displayName) server \(host):\(port).")
        let nextStep = String(localized: "Verify the server is online, port \(port) is correct, and firewall or VPN rules allow the connection.")

        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .hostReachability,
            statusCode: nil,
            summary: summary,
            nextStep: nextStep,
            isTransient: true
        )
    }

    static func classifyNetFSFailure(
        status: Int32,
        isGuest: Bool,
        formattedMessage: String,
        share: ShareConfig,
        targetPath: String?,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let pathPrefix: String
        if let targetPath, !targetPath.isEmpty, share.targetPaths.count > 1 {
            pathPrefix = "\(targetPath): "
        } else {
            pathPrefix = ""
        }

        switch status {
        case ECANCELED, NetFSStatus.userCanceled:
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .cancelled,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: ConnectionFailureStage.cancelled.defaultNextStep,
                isTransient: false
            )

        case EAUTH, -6600, -6004, -6005, -5045, -5046, Int32(errSecAuthFailed):
            let nextStep: String
            if status == -6004 || (isGuest && status == EAUTH) {
                nextStep = String(localized: "Disable Guest/Anonymous access and enter Registered User credentials, or enable guest access on the server.")
            } else if status == -5045 || status == -5046 {
                nextStep = String(localized: "Update the account password on the server to meet its policy, then save the new password in ShareKeeper.")
            } else {
                nextStep = ConnectionFailureStage.authentication.defaultNextStep
            }
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .authentication,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: nextStep,
                isTransient: false
            )

        case EACCES, EPERM, -5999, -6602:
            let nextStep = isGuest
                ? String(localized: "Confirm guest access is permitted on this share, or switch to a registered account.")
                : ConnectionFailureStage.authorization.defaultNextStep
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .authorization,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: nextStep,
                isTransient: false
            )

        case ENOENT, -6003, -5998:
            let pathNote = (targetPath.map { !$0.isEmpty } == true) ? " (\(targetPath ?? ""))" : ""
            let nextStep = String(localized: "Verify the share name or NFS/WebDAV export path\(pathNote), and confirm the account can access it.")
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .sharePath,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: nextStep,
                isTransient: false
            )

        case -6000, -5997, -5996:
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .protocolSupport,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: ConnectionFailureStage.protocolSupport.defaultNextStep,
                isTransient: false
            )

        case EEXIST:
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .mountConflict,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: ConnectionFailureStage.mountConflict.defaultNextStep,
                isTransient: false
            )

        case ENETDOWN, ENETUNREACH:
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .localNetwork,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: ConnectionFailureStage.localNetwork.defaultNextStep,
                isTransient: true
            )

        case EHOSTDOWN, EHOSTUNREACH, ECONNREFUSED, ETIMEDOUT:
            let host = share.normalizedHost.isEmpty ? share.host : share.normalizedHost
            let port = share.effectivePort
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .hostReachability,
                statusCode: status,
                summary: "\(pathPrefix)\(formattedMessage) (\(share.protocolType.displayName) \(host):\(port))",
                nextStep: String(localized: "Verify the server is online, port \(port) is correct, and firewall or VPN rules allow the connection."),
                isTransient: true
            )

        default:
            return ConnectionDiagnostic(
                shareID: share.id,
                timestamp: now,
                stage: .unknown,
                statusCode: status,
                summary: pathPrefix + formattedMessage,
                nextStep: ConnectionFailureStage.unknown.defaultNextStep,
                isTransient: true
            )
        }
    }

    static func pausedDiagnostic(
        for share: ShareConfig,
        underlyingReason: String? = nil,
        statusCode: Int32? = nil,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let summary: String
        if let underlyingReason, !underlyingReason.isEmpty {
            summary = String(localized: "Automatic reconnect is paused. Last status: \(underlyingReason)")
        } else {
            summary = ConnectionFailureStage.paused.defaultSummary
        }
        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .paused,
            statusCode: statusCode,
            summary: summary,
            nextStep: ConnectionFailureStage.paused.defaultNextStep,
            isTransient: false
        )
    }

    static func retryLimitDiagnostic(
        for share: ShareConfig,
        attemptCount: Int,
        underlying: ConnectionDiagnostic,
        now: Date = Date()
    ) -> ConnectionDiagnostic {
        let summary = String(localized: "Stopped retrying after \(attemptCount) attempt(s): \(underlying.summary)")
        return ConnectionDiagnostic(
            shareID: share.id,
            timestamp: now,
            stage: .retryLimit,
            statusCode: underlying.statusCode,
            summary: summary,
            nextStep: String(localized: "Click Retry Now to reconnect immediately, or fix the underlying issue (\(underlying.nextStep))"),
            isTransient: false
        )
    }
}
