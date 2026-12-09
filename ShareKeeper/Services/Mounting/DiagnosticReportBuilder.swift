import Foundation

/// Pure formatter producing a secret-safe support diagnostic report from current ShareKeeper state.
nonisolated enum DiagnosticReportBuilder {
    static func currentAppVersionString(bundle: Bundle = .main) -> String {
        let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let buildVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (shortVersion, buildVersion) {
        case let (short?, build?) where !short.isEmpty && !build.isEmpty:
            return "\(short) (\(build))"
        case let (short?, _) where !short.isEmpty:
            return short
        case let (_, build?) where !build.isEmpty:
            return build
        default:
            return "1.0"
        }
    }

    static func currentOSVersionString() -> String {
        "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    static func buildReport(
        snapshot: MountEngineSnapshot,
        focusShareID: UUID? = nil,
        retentionPolicy: EventHistoryRetentionPolicy = .default,
        generatedAt: Date = Date(),
        appVersion: String = currentAppVersionString(),
        osVersion: String = currentOSVersionString()
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = []
        lines.append("ShareKeeper Diagnostic Report")
        lines.append("============================")
        lines.append("Generated: \(formatter.string(from: generatedAt))")
        lines.append("App Version: \(appVersion)")
        lines.append("OS Version: \(osVersion)")
        lines.append("Network: \(DiagnosticRedactor.redact(snapshot.networkSummary))")
        lines.append("Configured Shares: \(snapshot.shares.count)")
        lines.append(
            "History: \(snapshot.logs.count) in-memory event(s), \(snapshot.persistedHistoryCount) persisted event(s) "
            + "(retention: \(retentionPolicy.maxFileSizeBytes / (1024 * 1024)) MB/file, "
            + "up to \(retentionPolicy.maxRotatedFiles) rotated files, \(retentionPolicy.maxAgeDays) days)"
        )
        lines.append("Privacy Notice: Passwords, passphrases, Keychain secrets, and URL userinfo are deliberately excluded.")
        lines.append("Unified Logging Subsystem: \(AppLog.subsystem)")
        lines.append(
            "Live Unified Logs: log stream --style compact --level debug "
            + "--predicate 'subsystem == \"\(AppLog.subsystem)\"'"
        )
        lines.append("")

        let sharesToDescribe: [ShareConfig]
        if let focusShareID, let focused = snapshot.shares.first(where: { $0.id == focusShareID }) {
            sharesToDescribe = [focused]
            lines.append("Focused Share")
            lines.append("-------------")
        } else {
            sharesToDescribe = snapshot.shares
            lines.append("Shares")
            lines.append("------")
        }

        if sharesToDescribe.isEmpty {
            lines.append("(No shares configured)")
        } else {
            for share in sharesToDescribe {
                let sanitized = share.sanitizedForTransfer()
                let status = snapshot.statuses[share.id] ?? .notMounted
                let diagnostic = snapshot.diagnostics[share.id].map { DiagnosticRedactor.redact($0) }
                let summary = snapshot.connectionSummaries[share.id]
                let retryState = snapshot.retryStates[share.id]
                let pathsText = sanitized.normalizedSharePaths.isEmpty
                    ? "(server root)"
                    : sanitized.normalizedSharePaths.map { DiagnosticRedactor.redact($0) }.joined(separator: ", ")
                let accountDescription = sanitized.isGuestOrAnonymous
                    ? "Guest / Anonymous"
                    : (sanitized.trimmedUsername.isEmpty ? "(no username)" : DiagnosticRedactor.redact(sanitized.trimmedUsername))

                lines.append("• \(DiagnosticRedactor.redact(sanitized.effectiveDisplayName)) [\(sanitized.protocolType.displayName)]")
                lines.append("  Host: \(DiagnosticRedactor.sanitizedHost(for: share)):\(sanitized.effectivePort)")
                lines.append("  Paths: \(pathsText)")
                lines.append("  Account: \(accountDescription)")
                if let ssid = sanitized.trimmedWiFiSSID {
                    lines.append("  Wi-Fi Filter: \(DiagnosticRedactor.redact(ssid))")
                }
                lines.append("  Auto-Reconnect: \(sanitized.isAutoReconnectPaused ? "Paused" : "Active")")
                lines.append("  Status: \(DiagnosticRedactor.redact(status.statusText))")

                if let retryState {
                    let retryNext = retryState.nextRetryDate.map { formatter.string(from: $0) } ?? "none"
                    lines.append(
                        "  Retry State: attempt \(retryState.attempt), "
                        + "consecutive failures \(retryState.consecutiveFailures), "
                        + "exhausted=\(retryState.isExhausted), nextRetry=\(retryNext)"
                    )
                }

                if let diagnostic {
                    let codeSuffix = diagnostic.statusCode.map { " (status \($0))" } ?? ""
                    lines.append("  Diagnostic Stage: \(diagnostic.stage.title)\(codeSuffix)")
                    lines.append("  Diagnostic Summary: \(diagnostic.summary)")
                    lines.append("  Next Step: \(diagnostic.nextStep)")
                }

                if let summary {
                    if let connectedAt = summary.lastConnectedAt {
                        lines.append("  Last Connected: \(formatter.string(from: connectedAt))")
                    }
                    if let failureAt = summary.lastFailureAt {
                        lines.append("  Last Failure: \(formatter.string(from: failureAt))")
                    }
                    if let disconnectAt = summary.lastDisconnectAt {
                        lines.append("  Last Disconnect: \(formatter.string(from: disconnectAt))")
                    }
                }
            }
        }

        lines.append("")
        lines.append("Recent In-Memory Events (\(snapshot.logs.count))")
        lines.append("-------------------------------")

        let filteredEvents: [LogEntry]
        if let focusShareID, let focused = snapshot.shares.first(where: { $0.id == focusShareID }) {
            let focusedName = focused.effectiveDisplayName
            let matching = snapshot.logs.filter { $0.shareID == focusShareID || $0.shareName == focusedName }
            filteredEvents = matching.isEmpty ? snapshot.logs : matching
        } else {
            filteredEvents = snapshot.logs
        }

        if filteredEvents.isEmpty {
            lines.append("(No recent events)")
        } else {
            for entry in filteredEvents {
                let safeEntry = DiagnosticRedactor.redact(entry)
                let proto = safeEntry.protocolLabel.map { " [\($0)]" } ?? ""
                let stage = safeEntry.diagnosticStage.map { " [stage=\($0.rawValue)]" } ?? ""
                let code = safeEntry.statusCode.map { " [code=\($0)]" } ?? ""
                lines.append(
                    "[\(formatter.string(from: safeEntry.timestamp))] "
                    + "[\(safeEntry.level.rawValue.uppercased())]\(proto)\(stage)\(code) "
                    + "[\(safeEntry.shareName)] \(safeEntry.message)"
                )
            }
        }

        return DiagnosticRedactor.redact(lines.joined(separator: "\n"))
    }
}
