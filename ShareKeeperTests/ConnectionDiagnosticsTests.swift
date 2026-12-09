import Foundation
import Security
import Testing
@testable import ShareKeeper

struct ConnectionDiagnosticsTests {
    @Test func everyFailureStageHasNonEmptyTitleBadgeSummaryAndNextStep() {
        for stage in ConnectionFailureStage.allCases {
            #expect(!stage.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.compactBadgeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.symbolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.defaultSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!stage.defaultNextStep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test func classifiesDNSOutcomesAndSkipsTCPProbeWhenDNSFails() async throws {
        let outcomes: [(HostResolutionResult, String)] = [
            (.notFound, "notFound"),
            (.temporaryFailure, "temporaryFailure"),
            (.timedOut, "timedOut"),
            (.invalidHost, "invalidHost")
        ]

        for (outcome, label) in outcomes {
            let tempDir = try makeTestTempDirectory(name: "DiagnosticsDNS-\(label)")
            defer { tempDir.cleanup() }

            let probe = TestNetworkProbe(
                snapshot: NetworkSnapshot(isSatisfied: true, interfaceSignature: "wifi", wifiSSID: "OfficeWiFi"),
                wifiSSID: "OfficeWiFi",
                dnsOutcome: outcome,
                tcpReachable: true
            )
            let harness = makeEngineHarness(tempDir: tempDir, networkProbe: probe)

            let share = makeTestShare(
                displayName: "DNS-\(label)",
                protocolType: .smb,
                host: "missing-\(label).local",
                sharePaths: ["Media"],
                username: "alice"
            )
            #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

            let snapshot = await harness.currentSnapshot()
            let diagnostic = snapshot.diagnostics[share.id]
            #expect(diagnostic?.stage == .dnsResolution)
            #expect(diagnostic?.nextStep.isEmpty == false)
            #expect(snapshot.statuses[share.id] != .connected(mountPoint: URL(fileURLWithPath: "/Volumes/Media")))
            #expect(probe.recordedTCPCheckedHosts().isEmpty)
            #expect(harness.mounter.mountCallsCount() == 0)
        }
    }

    @Test func ordersOfflineNetworkAfterDNSAndBeforeTCPReachability() async throws {
        // Offline with unresolvable host reports DNS or offline cleanly;
        // when DNS resolves (e.g. IP literal) and network is offline, localNetwork wins before TCP probe.
        let tempDir = try makeTestTempDirectory(name: "DiagnosticsOfflineOrder")
        defer { tempDir.cleanup() }

        let offlineSnapshot = NetworkSnapshot(isSatisfied: false, interfaceSignature: "none", wifiSSID: nil)
        let probe = TestNetworkProbe(
            snapshot: offlineSnapshot,
            wifiSSID: nil,
            dnsOutcome: .resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false),
            tcpReachable: true
        )
        let harness = makeEngineHarness(tempDir: tempDir, networkProbe: probe)

        let share = makeTestShare(
            displayName: "OfflineTest",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Media"],
            username: "alice"
        )
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        let snapshot1 = await harness.currentSnapshot()
        #expect(snapshot1.diagnostics[share.id]?.stage == .localNetwork)
        #expect(probe.recordedTCPCheckedHosts().isEmpty)
        #expect(harness.mounter.mountCallsCount() == 0)

        // When network returns online but TCP port is unreachable, hostReachability is reported.
        probe.setSnapshot(NetworkSnapshot(isSatisfied: true, interfaceSignature: "wifi", wifiSSID: "OfficeWiFi"))
        probe.setTCPReachable(false)
        await harness.engine.retryShareNow(id: share.id)

        let snapshot2 = await harness.currentSnapshot()
        let unreachableDiag = snapshot2.diagnostics[share.id]
        #expect(unreachableDiag?.stage == .hostReachability)
        #expect(unreachableDiag?.summary.contains("nas.local") == true)
        #expect(unreachableDiag?.summary.contains("445") == true)
        #expect(probe.recordedTCPCheckedHosts() == ["nas.local"])
        #expect(harness.mounter.mountCallsCount() == 0)
    }

    @Test func classifiesNetFSAuthenticationAuthorizationSharePathProtocolAndConflictCodes() {
        let share = makeTestShare(
            displayName: "NAS",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Media"],
            username: "alice"
        )
        let mounter = NetFSMounter()

        let authCodes: [Int32] = [EAUTH, -6600, -6004, -6005, Int32(errSecAuthFailed)]
        for code in authCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: code == -6004,
                formattedMessage: mounter.formatMountError(code, isGuest: code == -6004),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .authentication)
            #expect(diag.statusCode == code)
            #expect(!diag.nextStep.isEmpty)
        }

        let authzCodes: [Int32] = [EACCES, EPERM, -5999]
        for code in authzCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .authorization)
            #expect(diag.statusCode == code)
        }

        let pathCodes: [Int32] = [ENOENT, -6003, -5998]
        for code in pathCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .sharePath)
            #expect(diag.statusCode == code)
        }

        let protoCodes: [Int32] = [-6000, -5997, -5996]
        for code in protoCodes {
            let diag = DiagnosticClassifier.classifyNetFSFailure(
                status: code,
                isGuest: false,
                formattedMessage: mounter.formatMountError(code, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(diag.stage == .protocolSupport)
            #expect(diag.statusCode == code)
        }

        let conflict = DiagnosticClassifier.classifyNetFSFailure(
            status: EEXIST,
            isGuest: false,
            formattedMessage: mounter.formatMountError(EEXIST, isGuest: false),
            share: share,
            targetPath: "Media"
        )
        #expect(conflict.stage == .mountConflict)
        #expect(conflict.statusCode == EEXIST)

        for cancelCode in [ECANCELED, NetFSStatus.userCanceled] {
            let cancelled = DiagnosticClassifier.classifyNetFSFailure(
                status: cancelCode,
                isGuest: false,
                formattedMessage: mounter.formatMountError(cancelCode, isGuest: false),
                share: share,
                targetPath: "Media"
            )
            #expect(cancelled.stage == .cancelled)
            #expect(cancelled.statusCode == cancelCode)
            #expect(cancelled.isTransient == false)
            #expect(!cancelled.nextStep.isEmpty)
        }
    }

    @Test func clearsDiagnosticOnSuccessfulMountAndManualUnmountAndAvoidsWatchdogDuplicates() async throws {
        let tempDir = try makeTestTempDirectory(name: "DiagnosticsWatchdog")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.configureMountResult(status: ENOENT, mountPoints: [])

        let share = makeTestShare(
            displayName: "Media",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Missing"],
            username: "alice"
        )
        #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)

        let firstSnapshot = await harness.currentSnapshot()
        #expect(firstSnapshot.diagnostics[share.id]?.stage == .sharePath)
        #expect(firstSnapshot.diagnostics[share.id]?.statusCode == ENOENT)

        // Trigger DNS failure once, then run repeated watchdog reconciliations (forceRetry: false);
        // identical watchdog ticks must not spam duplicate diagnostics or events.
        harness.networkProbe.setDNSOutcome(.notFound)
        await harness.engine.reconcileAndMount(forceRetry: true, userInitiated: false)
        let afterFirstDNSSnapshot = await harness.currentSnapshot()
        let dnsDiagLogCount1 = afterFirstDNSSnapshot.logs.filter {
            $0.shareID == share.id && $0.diagnosticStage == .dnsResolution
        }.count
        #expect(afterFirstDNSSnapshot.diagnostics[share.id]?.stage == .dnsResolution)
        #expect(dnsDiagLogCount1 == 1)

        await harness.engine.reconcileAndMount(forceRetry: false, userInitiated: false)
        await harness.engine.reconcileAndMount(forceRetry: false, userInitiated: false)
        let afterWatchdogSnapshot = await harness.currentSnapshot()
        let dnsDiagLogCount2 = afterWatchdogSnapshot.logs.filter {
            $0.shareID == share.id && $0.diagnosticStage == .dnsResolution
        }.count
        #expect(dnsDiagLogCount2 == 1)

        // Fix DNS and mount cleanly -> diagnostic clears.
        harness.networkProbe.setDNSOutcome(.resolved(addresses: ["192.168.1.50"], skippedIPLiteral: false))
        let mountPoint = URL(fileURLWithPath: "/Volumes/Media")
        harness.mounter.configureMountResult(status: 0, mountPoints: [mountPoint])
        await harness.engine.retryShareNow(id: share.id)

        let connectedSnapshot = await harness.currentSnapshot()
        #expect(connectedSnapshot.statuses[share.id] == .connected(mountPoint: mountPoint))
        #expect(connectedSnapshot.diagnostics[share.id] == nil)

        // Pause sets paused diagnostic, then unmount keeps diagnostic cleared.
        #expect(await harness.engine.setAutoReconnectPaused(true, for: share.id) == .success)
        let pausedSnapshot = await harness.currentSnapshot()
        #expect(pausedSnapshot.diagnostics[share.id]?.stage == .paused)

        await harness.engine.unmountShare(id: share.id)
        let unmountedSnapshot = await harness.currentSnapshot()
        #expect(unmountedSnapshot.statuses[share.id] == .disconnected(lastError: nil))
        #expect(unmountedSnapshot.diagnostics[share.id] == nil)
    }

    @Test func setsRetryLimitDiagnosticWhenMaxAttemptsExhausted() async throws {
        let tempDir = try makeTestTempDirectory(name: "DiagnosticsRetryLimit")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        harness.mounter.configureMountResult(status: EAUTH, mountPoints: [])

        let share = makeTestShare(
            displayName: "Limited",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Private"],
            username: "alice",
            retryPolicy: makeTestRetryPolicy(mode: .fixed, fixedIntervalSeconds: 5, maxAttempts: 1)
        )
        #expect(await harness.engine.addOrUpdateShare(share, password: "wrong") == .success)

        // First attempt schedules retry 1; second failure exhausts maxAttempts = 1.
        await harness.engine.performReconciliation(forceRetry: true, userInitiated: false)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.retryStates[share.id]?.isExhausted == true)
        #expect(snapshot.diagnostics[share.id]?.stage == .retryLimit)
        #expect(snapshot.diagnostics[share.id]?.nextStep.contains("Retry Now") == true)
    }

    @Test func diagnosticReportIncludesContextAndRedactsAllSecrets() {
        let shareID = UUID()
        let share = makeTestShare(
            id: shareID,
            displayName: "Work Share",
            protocolType: .smb,
            host: "smb://alice:SuperSecretPassword123@nas.internal:445",
            sharePaths: ["Private"],
            username: "alice"
        )
        let diagnostic = ConnectionDiagnostic(
            shareID: shareID,
            timestamp: Date(timeIntervalSince1970: 1_765_000_000),
            stage: .authentication,
            statusCode: EAUTH,
            summary: "Failed to mount smb://alice:SuperSecretPassword123@nas.internal/Private token=tok_live_987654",
            nextStep: "Re-enter credentials and avoid Authorization: Bearer top_secret_bearer_token",
            isTransient: false
        )
        let sensitiveLog = makeTestLogEntry(
            timestamp: Date(timeIntervalSince1970: 1_765_000_005),
            shareName: "Work Share",
            protocolLabel: "SMB",
            level: .error,
            message: "passphrase=MyPassphrase99 Cookie: session=abc123secret url=https://bob:Pass777@files.example.com/dav",
            shareID: shareID,
            category: .diagnostic,
            diagnosticStage: .authentication,
            statusCode: EAUTH
        )
        let snapshot = MountEngineSnapshot(
            shares: [share],
            statuses: [shareID: .error("Authentication failed password=HiddenSecret!")],
            connectedMountPoints: [:],
            retryStates: [shareID: ShareRetryState(attempt: 1, consecutiveFailures: 1, nextRetryDate: nil, isExhausted: false)],
            diagnostics: [shareID: diagnostic],
            connectionSummaries: [shareID: ShareConnectionSummary(lastConnectedAt: Date(timeIntervalSince1970: 1_764_999_000), lastFailureAt: Date(timeIntervalSince1970: 1_765_000_000))],
            logs: [sensitiveLog],
            persistedHistoryCount: 42,
            preferences: AppPreferences(),
            networkSummary: "Connected (Wi-Fi)",
            isCheckingAll: false
        )

        let report = DiagnosticReportBuilder.buildReport(
            snapshot: snapshot,
            retentionPolicy: .default,
            generatedAt: Date(timeIntervalSince1970: 1_765_000_100),
            appVersion: "1.2.0 (100)",
            osVersion: "macOS 27.0"
        )

        // Expected context
        #expect(report.contains("ShareKeeper Diagnostic Report"))
        #expect(report.contains("App Version: 1.2.0 (100)"))
        #expect(report.contains("OS Version: macOS 27.0"))
        #expect(report.contains("Work Share"))
        #expect(report.contains("Host: nas.internal:445"))
        #expect(report.contains("Account: alice"))
        #expect(report.contains("Diagnostic Stage: Authentication Failed"))
        #expect(report.contains("42 persisted event(s)"))
        #expect(report.contains("deliberately excluded"))
        #expect(report.contains("Unified Logging Subsystem: org.codeberg.bell.sharekeeper"))
        #expect(report.contains("log stream --style compact --level debug"))

        // Secrets must never appear anywhere in the report
        #expect(!report.contains("SuperSecretPassword123"))
        #expect(!report.contains("tok_live_987654"))
        #expect(!report.contains("top_secret_bearer_token"))
        #expect(!report.contains("MyPassphrase99"))
        #expect(!report.contains("abc123secret"))
        #expect(!report.contains("Pass777"))
        #expect(!report.contains("HiddenSecret!"))
        #expect(!report.contains("alice:SuperSecret"))
        #expect(!report.contains("bob:Pass777"))
    }

    @Test func diagnosticReportForFocusedShareScopesShareDetailsAndEventsWhileRedactingSecrets() {
        let focusedID = UUID()
        let otherID = UUID()
        let focusedShare = makeTestShare(
            id: focusedID,
            displayName: "Focused NAS",
            protocolType: .smb,
            host: "focused.local",
            sharePaths: ["Work"],
            username: "alice"
        )
        let otherShare = makeTestShare(
            id: otherID,
            displayName: "Unrelated Backups",
            protocolType: .nfs,
            host: "other.local",
            sharePaths: ["exports/backups"],
            isGuestOrAnonymous: true
        )

        let focusedEvent = makeTestLogEntry(
            timestamp: Date(timeIntervalSince1970: 1_765_000_010),
            shareName: "Focused NAS",
            level: .error,
            message: "Focused auth issue password=FocusedSecret99",
            shareID: focusedID,
            category: .diagnostic,
            diagnosticStage: .authentication,
            statusCode: EAUTH
        )
        let otherEvent = makeTestLogEntry(
            timestamp: Date(timeIntervalSince1970: 1_765_000_020),
            shareName: "Unrelated Backups",
            level: .info,
            message: "Unrelated backup event",
            shareID: otherID,
            category: .connection
        )

        let snapshot = MountEngineSnapshot(
            shares: [focusedShare, otherShare],
            statuses: [
                focusedID: .error("Auth error"),
                otherID: .connected(mountPoint: URL(fileURLWithPath: "/Volumes/backups"))
            ],
            connectedMountPoints: [:],
            retryStates: [:],
            diagnostics: [:],
            connectionSummaries: [:],
            logs: [focusedEvent, otherEvent],
            persistedHistoryCount: 2,
            preferences: AppPreferences(),
            networkSummary: "Online (wifi)",
            isCheckingAll: false
        )

        let report = DiagnosticReportBuilder.buildReport(
            snapshot: snapshot,
            focusShareID: focusedID,
            retentionPolicy: .default,
            generatedAt: Date(timeIntervalSince1970: 1_765_000_100),
            appVersion: "1.2.0 (100)",
            osVersion: "macOS 27.0"
        )

        #expect(report.contains("Focused Share"))
        #expect(report.contains("Configured Shares: 2"))
        #expect(report.contains("Focused NAS"))
        #expect(report.contains("Host: focused.local:445"))
        #expect(report.contains("Focused auth issue"))
        #expect(!report.contains("Unrelated Backups"))
        #expect(!report.contains("Unrelated backup event"))
        #expect(!report.contains("other.local"))
        #expect(!report.contains("FocusedSecret99"))
    }
}
