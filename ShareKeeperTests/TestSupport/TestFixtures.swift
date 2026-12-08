import Foundation
#if canImport(Darwin)
import Darwin
#endif
@testable import ShareKeeper

/// Permission-based filesystem assertions behave differently for uid 0, where
/// owner-only deny bits do not prevent access.
nonisolated let supportsPOSIXPermissionTests = getuid() != 0

nonisolated func makeTestShare(
    id: UUID = UUID(),
    displayName: String = "Media",
    protocolType: ShareProtocol = .smb,
    host: String = "nas.local",
    portOverride: UInt16? = nil,
    sharePaths: [String] = ["Media"],
    username: String = "alice",
    isGuestOrAnonymous: Bool = false,
    wifiSSIDFilter: String? = nil,
    isAutoReconnectPaused: Bool = false,
    retryPolicy: ShareRetryPolicy = .default
) -> ShareConfig {
    ShareConfig(
        id: id,
        displayName: displayName,
        protocolType: protocolType,
        host: host,
        portOverride: portOverride,
        sharePaths: sharePaths,
        username: username,
        isGuestOrAnonymous: isGuestOrAnonymous,
        wifiSSIDFilter: wifiSSIDFilter,
        isAutoReconnectPaused: isAutoReconnectPaused,
        retryPolicy: retryPolicy
    )
}

nonisolated func makePausedShare(
    id: UUID = UUID(),
    displayName: String = "PausedShare",
    protocolType: ShareProtocol = .smb,
    host: String = "nas.local",
    portOverride: UInt16? = nil,
    sharePaths: [String] = ["Media"],
    username: String = "alice",
    isGuestOrAnonymous: Bool = false,
    retryPolicy: ShareRetryPolicy = .default
) -> ShareConfig {
    makeTestShare(
        id: id,
        displayName: displayName,
        protocolType: protocolType,
        host: host,
        portOverride: portOverride,
        sharePaths: sharePaths,
        username: username,
        isGuestOrAnonymous: isGuestOrAnonymous,
        isAutoReconnectPaused: true,
        retryPolicy: retryPolicy
    )
}

nonisolated func makeMultiPathShare(
    id: UUID = UUID(),
    displayName: String = "NAS",
    protocolType: ShareProtocol = .smb,
    host: String = "nas.local",
    portOverride: UInt16? = nil,
    sharePaths: [String] = ["route/media", "route/music"],
    username: String = "alice",
    isGuestOrAnonymous: Bool = false,
    isAutoReconnectPaused: Bool = false,
    retryPolicy: ShareRetryPolicy = .default
) -> ShareConfig {
    makeTestShare(
        id: id,
        displayName: displayName,
        protocolType: protocolType,
        host: host,
        portOverride: portOverride,
        sharePaths: sharePaths,
        username: username,
        isGuestOrAnonymous: isGuestOrAnonymous,
        isAutoReconnectPaused: isAutoReconnectPaused,
        retryPolicy: retryPolicy
    )
}

nonisolated func makeTestRetryPolicy(
    mode: RetryBackoffMode = .standard,
    initialDelaySeconds: Int = 5,
    maxDelaySeconds: Int = 300,
    fixedIntervalSeconds: Int = 30,
    maxAttempts: Int? = nil
) -> ShareRetryPolicy {
    ShareRetryPolicy(
        mode: mode,
        initialDelaySeconds: initialDelaySeconds,
        maxDelaySeconds: maxDelaySeconds,
        fixedIntervalSeconds: fixedIntervalSeconds,
        maxAttempts: maxAttempts
    )
}

nonisolated func makeMountedVolume(
    mountPoint: URL = URL(fileURLWithPath: "/Volumes/Media"),
    remountURL: URL? = URL(string: "smb://nas.local/Media"),
    mountFromLocation: String? = "//nas.local/Media",
    volumeTypeName: String? = "smbfs",
    volumeName: String? = nil,
    isLocal: Bool? = false
) -> MountedVolumeInfo {
    MountedVolumeInfo(
        url: mountPoint,
        remountURL: remountURL,
        mountFromLocation: mountFromLocation,
        volumeTypeName: volumeTypeName,
        volumeName: volumeName ?? mountPoint.lastPathComponent,
        isLocal: isLocal
    )
}

nonisolated func makeTestLogEntry(
    id: UUID = UUID(),
    timestamp: Date = Date(timeIntervalSince1970: 1_765_000_000),
    shareName: String = "Media",
    protocolLabel: String? = "SMB",
    level: LogEntry.Level = .info,
    message: String = "Test event",
    shareID: UUID? = nil,
    category: LogCategory? = nil,
    diagnosticStage: ConnectionFailureStage? = nil,
    statusCode: Int32? = nil
) -> LogEntry {
    LogEntry(
        id: id,
        timestamp: timestamp,
        shareName: shareName,
        protocolLabel: protocolLabel,
        level: level,
        message: message,
        shareID: shareID,
        category: category,
        diagnosticStage: diagnosticStage,
        statusCode: statusCode
    )
}

nonisolated func makeTestDocument(
    exportedAt: Date = Date(timeIntervalSince1970: 1_796_733_296),
    appVersion: String = "1.2.3",
    shares: [ShareConfig] = [makeTestShare()],
    preferences: AppPreferences? = nil,
    credentialEnvelope: ConfigurationCredentialEnvelope? = nil
) -> ConfigurationDocument {
    ConfigurationDocument(
        exportedAt: exportedAt,
        appVersion: appVersion,
        shares: shares,
        preferences: preferences,
        credentialEnvelope: credentialEnvelope
    )
}

nonisolated func makeDisconnectedShareSnapshot(
    share: ShareConfig = makeTestShare(),
    status: MountStatus = .disconnected(lastError: "Connection failed"),
    diagnostic: ConnectionDiagnostic? = nil,
    retryState: ShareRetryState? = nil
) -> MountEngineSnapshot {
    MountEngineSnapshot(
        shares: [share],
        statuses: [share.id: status],
        connectedMountPoints: [:],
        retryStates: retryState.map { [share.id: $0] } ?? [:],
        diagnostics: diagnostic.map { [share.id: $0] } ?? [:],
        connectionSummaries: [:],
        logs: [],
        persistedHistoryCount: 0,
        preferences: AppPreferences(),
        networkSummary: "Online (wifi)",
        isCheckingAll: false
    )
}
