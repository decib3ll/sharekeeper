import AppKit
import Darwin
import Foundation
import os
import Testing
@testable import ShareKeeper

/// End-to-end tests for the Configuration Assistant flow: live Bonjour discovery -> selection
/// -> per-host credential prompts -> per-share connection testing -> active/paused persistence ->
/// offline cache fallback, mounted-volume adoption, SMB server picker probing, and gate serialization.
struct ConfigurationAssistantTests {
    @MainActor
    private final class Fixture {
        let tempDir: TempTestDirectory
        let keychain: TestKeychainStore
        let mounter: TestShareMounting
        let networkProbe: TestNetworkProbe
        let volumes: TestVolumeObserver
        let discoverer: TestServiceDiscovering
        let cacheStore: DiscoveryCacheStore
        let harness: EngineTestHarness
        let viewModel: AppViewModel

        init(name: String, now: Date = Date()) throws {
            let tempDir = try makeTestTempDirectory(name: name)
            self.tempDir = tempDir
            let keychain = TestKeychainStore()
            let mounter = TestShareMounting()
            let networkProbe = TestNetworkProbe()
            let volumes = TestVolumeObserver()
            let discoverer = TestServiceDiscovering()
            let cacheStore = DiscoveryCacheStore(
                applicationSupportDirectory: tempDir.url,
                nowProvider: { now }
            )

            self.keychain = keychain
            self.mounter = mounter
            self.networkProbe = networkProbe
            self.volumes = volumes
            self.discoverer = discoverer
            self.cacheStore = cacheStore

            self.harness = makeEngineHarness(
                tempDir: tempDir,
                keychain: keychain,
                mounter: mounter,
                networkProbe: networkProbe
            )
            self.viewModel = AppViewModel(
                engine: harness.engine,
                volumeMonitor: volumes,
                serviceDiscoverer: discoverer,
                discoveryCacheStore: cacheStore
            )
        }

        func start() async throws {
            viewModel.start()
            try await waitUntil(description: "engine reaches running state") {
                await self.harness.engine.backgroundTaskState().lifecycleState == .running
            }
        }

        func makeAssistant(
            settleWindowSeconds: TimeInterval = 5.0,
            onSharesAdded: (([UUID]) -> Void)? = nil,
            onClose: (() -> Void)? = nil
        ) -> ConfigurationAssistantViewController {
            ConfigurationAssistantViewController(
                viewModel: viewModel,
                settleWindowSeconds: settleWindowSeconds,
                onSharesAdded: onSharesAdded,
                onClose: onClose
            )
        }

        var discoveryCacheFileURL: URL {
            tempDir.url
                .appendingPathComponent("ShareKeeper", isDirectory: true)
                .appendingPathComponent("DiscoveryCache.json", isDirectory: false)
        }

        var sharesFileURL: URL {
            tempDir.url
                .appendingPathComponent("ShareKeeper", isDirectory: true)
                .appendingPathComponent("shares.json", isDirectory: false)
        }

        func teardown(_ assistant: ConfigurationAssistantViewController? = nil) async {
            assistant?.hideForTesting()
            await viewModel.stop()
            tempDir.cleanup()
        }
    }

    @Test @MainActor func liveDiscoveryBatchAddsActiveOnPassAndPausedOnFailure() async throws {
        let fixture = try Fixture(name: "AssistantLiveBatchAdd")
        try await fixture.start()

        let studioNAS = DiscoveredServer(
            protocolType: .smb,
            host: "studio-nas.local",
            port: 445,
            instanceName: "Studio NAS",
            candidatePaths: ["Media"]
        )
        let offlineBox = DiscoveredServer(
            protocolType: .smb,
            host: "offline-box.local",
            port: 445,
            instanceName: "Backup Box",
            candidatePaths: ["Backups"]
        )

        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/Media")],
            forSharePath: "Media"
        )
        fixture.networkProbe.setTCPReachable(false, forHost: "offline-box.local")

        fixture.discoverer.setOnStart {
            [.found(studioNAS), .found(offlineBox)]
        }

        let callbackShareIDs = OSAllocatedUnfairLock(initialState: [UUID]())
        let assistant = fixture.makeAssistant(onSharesAdded: { ids in
            callbackShareIDs.withLock { $0 = ids }
        })
        assistant.showForTesting()

        try await waitUntil(description: "live discovery populates both servers") {
            assistant.mergedSnapshot.liveCandidates.count == 2
        }

        // Cache persistence must write 0600 JSON with zero credentials.
        let cacheURL = fixture.discoveryCacheFileURL
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)

        assistant.selectServerForTesting(discoveryKey: studioNAS.discoveryKey)
        assistant.selectServerForTesting(discoveryKey: offlineBox.discoveryKey)
        #expect(assistant.selectedCountForTesting == 2)

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 2)
        #expect(result.activeCount == 1)
        #expect(result.pausedCount == 1)
        #expect(result.summaryHeadline == "2 shares added · 1 paused (test failed)")
        #expect(assistant.isShowingSummaryForTesting == true)
        #expect(assistant.summaryHeadlineForTesting == "2 shares added · 1 paused (test failed)")
        #expect(assistant.isScanningForTesting == false)
        #expect(fixture.discoverer.isCurrentlyRunning() == false)
        #expect(callbackShareIDs.withLock { $0 } == result.addedShareIDs)

        try await waitUntil(description: "snapshot reflects both persisted shares") {
            fixture.viewModel.shares.count == 2
        }

        let persisted = try await fixture.harness.configStore.loadShares()
        let activeShare = try #require(persisted.first { $0.host == "studio-nas.local" })
        let pausedShare = try #require(persisted.first { $0.host == "offline-box.local" })

        #expect(activeShare.displayName == "Studio NAS · Media")
        #expect(activeShare.isAutoReconnectPaused == false)
        #expect(pausedShare.displayName == "Backup Box · Backups")
        #expect(pausedShare.isAutoReconnectPaused == true)

        let snapshot = await fixture.harness.currentSnapshot()
        #expect(snapshot.statuses[activeShare.id] == .connected(mountPoint: URL(fileURLWithPath: "/Volumes/Media")))
        #expect(snapshot.statuses[pausedShare.id] == .notMounted)
        #expect(snapshot.diagnostics[pausedShare.id]?.stage == .hostReachability)

        if case let .addedPaused(stage, reason) = result.outcomes.first(where: { $0.share.id == pausedShare.id })?.disposition {
            #expect(stage == .hostReachability)
            #expect(reason.isEmpty == false)
        } else {
            Issue.record("Expected addedPaused outcome for unreachable server")
        }

        await fixture.teardown(assistant)
    }

    @Test @MainActor func cachedOfflineServerShowsStaleBadgeAndAddsPausedDraft() async throws {
        let now = Date()
        let fixture = try Fixture(name: "AssistantOfflineCache", now: now)

        let staleEntry = DiscoveryCacheEntry(
            protocolType: .webdavs,
            host: "cloud-cache.local",
            port: 443,
            instanceName: "Home Cloud",
            candidatePaths: ["dav"],
            lastSeen: now.addingTimeInterval(-2 * 86_400)
        )
        try await fixture.cacheStore.saveEntries([staleEntry])
        fixture.networkProbe.setDNSOutcome(.notFound, forHost: "cloud-cache.local")
        try await fixture.start()

        fixture.discoverer.setOnStart {
            [.state(.idle)]
        }

        let assistant = fixture.makeAssistant()
        assistant.showForTesting()

        try await waitUntil(description: "stale cache candidate is loaded into Cached section") {
            assistant.mergedSnapshot.cachedCandidates.count == 1
        }

        let cachedCandidate = try #require(assistant.mergedSnapshot.cachedCandidates.first)
        #expect(cachedCandidate.isStale == true)
        #expect(cachedCandidate.isLive == false)
        #expect(cachedCandidate.isSelectable == true)
        #expect(cachedCandidate.statusBadgeText?.hasPrefix("Last seen ") == true)

        assistant.selectServerForTesting(discoveryKey: cachedCandidate.discoveryKey)
        let result = try #require(await assistant.addSelectedForTesting())

        #expect(result.addedCount == 1)
        #expect(result.activeCount == 0)
        #expect(result.pausedCount == 1)
        #expect(result.summaryHeadline == "1 share added · 1 paused (test failed)")

        let persisted = try await fixture.harness.configStore.loadShares()
        let saved = try #require(persisted.first)
        #expect(saved.protocolType == .webdavs)
        #expect(saved.host == "cloud-cache.local")
        #expect(saved.sharePath == "dav")
        #expect(saved.isAutoReconnectPaused == true)

        let snapshot = await fixture.harness.currentSnapshot()
        #expect(snapshot.statuses[saved.id] == .notMounted)
        #expect(snapshot.diagnostics[saved.id]?.stage == .dnsResolution)

        await fixture.teardown(assistant)
    }

    @Test @MainActor func mountedVolumeAdoptionPreservesActiveMountAndEligibilitySemantics() async throws {
        let fixture = try Fixture(name: "AssistantMountedAdoption")
        let activeMountPoint = URL(fileURLWithPath: "/Volumes/ActiveEdit")
        fixture.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: activeMountPoint,
                remountURL: URL(string: "smb://live-mount.local/ActiveEdit"),
                mountFromLocation: "//alice@live-mount.local/ActiveEdit",
                volumeTypeName: "smbfs",
                volumeName: "ActiveEdit"
            )
        ])

        let liveWebDAV = DiscoveredServer(
            protocolType: .webdav,
            host: "dav.local",
            port: 8080,
            instanceName: "Team DAV",
            candidatePaths: ["files"]
        )
        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/davfiles")],
            forSharePath: "files"
        )
        fixture.discoverer.setOnStart {
            [.found(liveWebDAV)]
        }

        try await fixture.start()
        let assistant = fixture.makeAssistant()
        assistant.credentialPromptHandlerForTesting = { request in
            if request.hostKey == "live-mount.local" {
                return .credentials(
                    .init(username: "alice", password: "mount-password", isGuestOrAnonymous: false)
                )
            }
            return .skipped
        }
        assistant.showForTesting()

        try await waitUntil(description: "mounted and live candidates both appear") {
            assistant.mergedSnapshot.mountedCandidates.count == 1
                && assistant.mergedSnapshot.liveCandidates.count == 1
        }

        let mountedCandidate = try #require(assistant.mergedSnapshot.mountedCandidates.first)
        #expect(mountedCandidate.isAdoptable == true)

        assistant.selectMountedForTesting(id: mountedCandidate.id)
        assistant.selectServerForTesting(discoveryKey: liveWebDAV.discoveryKey)

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 2)
        #expect(result.activeCount == 2)
        #expect(result.pausedCount == 0)
        #expect(result.summaryHeadline == "2 shares added")

        // Adopting the active mount must never unmount or mount its SMB URL.
        let mountURLs = fixture.mounter.recordedMountCalls().map(\.url.absoluteString)
        #expect(mountURLs.contains(where: { $0.contains("live-mount.local") }) == false)
        #expect(fixture.mounter.recordedUnmountCalls().contains(activeMountPoint.standardizedFileURL) == false)

        let persisted = try await fixture.harness.configStore.loadShares()
        let adoptedShare = try #require(persisted.first { $0.host == "live-mount.local" })
        #expect(fixture.keychain.storedPassword(for: adoptedShare.id) == "mount-password")

        let snapshot = await fixture.harness.currentSnapshot()
        #expect(snapshot.statuses[adoptedShare.id] == .connected(mountPoint: activeMountPoint.standardizedFileURL))

        // Re-inspecting mounts reports the newly adopted share as already configured.
        let refreshedMounts = await fixture.viewModel.discoverActiveMountCandidates()
        #expect(refreshedMounts.first?.isAdoptable == false)
        #expect(refreshedMounts.first?.ineligibilityReason == .alreadyConfigured(existingDisplayName: adoptedShare.effectiveDisplayName))

        await fixture.teardown(assistant)
    }

    @Test @MainActor func credentialPromptDeduplicatesPerCanonicalHostAndNeverLeaksSecrets() async throws {
        let secret = "top-secret-42"
        let fixture = try Fixture(name: "AssistantCredentialDedupe")

        let nasSMB = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local",
            port: 445,
            instanceName: "NAS SMB",
            candidatePaths: ["Docs"]
        )
        let nasDAV = DiscoveredServer(
            protocolType: .webdavs,
            host: "NAS.LOCAL.",
            port: 8443,
            instanceName: "NAS WebDAV",
            candidatePaths: ["dav"]
        )

        fixture.mounter.setMountHandler { call in
            if call.username == "alice" && call.password == secret {
                let mountPoint = URL(fileURLWithPath: "/Volumes/\(call.url.lastPathComponent)")
                return MountAttemptOutcome(status: 0, mountPoints: [mountPoint])
            }
            return MountAttemptOutcome(status: EAUTH, mountPoints: [])
        }
        fixture.discoverer.setOnStart {
            [.found(nasSMB), .found(nasDAV)]
        }

        try await fixture.start()
        let assistant = fixture.makeAssistant()

        let requests = OSAllocatedUnfairLock(initialState: [ConfigurationAssistantViewController.HostCredentialRequest]())
        assistant.credentialPromptHandlerForTesting = { request in
            requests.withLock { $0.append(request) }
            return .credentials(
                .init(username: "alice", password: secret, isGuestOrAnonymous: false)
            )
        }

        assistant.showForTesting()
        try await waitUntil(description: "both shares sharing canonical host are discovered") {
            assistant.mergedSnapshot.liveCandidates.count == 2
        }

        assistant.selectServerForTesting(discoveryKey: nasSMB.discoveryKey)
        assistant.selectServerForTesting(discoveryKey: nasDAV.discoveryKey)

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 2)
        #expect(result.activeCount == 2)
        #expect(result.pausedCount == 0)

        let recordedRequests = requests.withLock { $0 }
        #expect(recordedRequests.count == 1)
        #expect(recordedRequests.first?.hostKey == "nas.local")

        let persisted = try await fixture.harness.configStore.loadShares()
        #expect(persisted.count == 2)
        for share in persisted {
            #expect(fixture.keychain.storedPassword(for: share.id) == secret)
        }

        // Neither DiscoveryCache.json nor shares.json may contain credentials or passwords.
        let cacheText = try String(contentsOf: fixture.discoveryCacheFileURL, encoding: .utf8)
        let sharesText = try String(contentsOf: fixture.sharesFileURL, encoding: .utf8)
        #expect(cacheText.contains(secret) == false)
        #expect(sharesText.contains(secret) == false)

        await fixture.teardown(assistant)
    }

    @Test @MainActor func skippedHostCredentialPromptsOnceAndAddsPausedAuthenticationShare() async throws {
        let fixture = try Fixture(name: "AssistantCredentialSkip")
        let lockedA = DiscoveredServer(
            protocolType: .smb,
            host: "locked.local",
            port: 445,
            instanceName: "Locked A",
            candidatePaths: ["PrivateA"]
        )
        let lockedB = DiscoveredServer(
            protocolType: .webdav,
            host: "LOCKED.LOCAL.",
            port: 8080,
            instanceName: "Locked B",
            candidatePaths: ["PrivateB"]
        )

        fixture.mounter.configureMountResult(status: EAUTH, mountPoints: [])
        fixture.discoverer.setOnStart {
            [.found(lockedA), .found(lockedB)]
        }

        try await fixture.start()
        let assistant = fixture.makeAssistant()

        let promptCount = OSAllocatedUnfairLock(initialState: 0)
        assistant.credentialPromptHandlerForTesting = { _ in
            promptCount.withLock { $0 += 1 }
            return .skipped
        }

        assistant.showForTesting()
        try await waitUntil(description: "locked servers are discovered") {
            assistant.mergedSnapshot.liveCandidates.count == 2
        }

        assistant.selectServerForTesting(discoveryKey: lockedA.discoveryKey)
        assistant.selectServerForTesting(discoveryKey: lockedB.discoveryKey)

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(promptCount.withLock { $0 } == 1)
        #expect(result.addedCount == 2)
        #expect(result.activeCount == 0)
        #expect(result.pausedCount == 2)
        #expect(result.summaryHeadline == "2 shares added · 2 paused (test failed)")

        let snapshot = await fixture.harness.currentSnapshot()
        for share in snapshot.shares {
            #expect(share.isAutoReconnectPaused == true)
            #expect(snapshot.diagnostics[share.id]?.stage == .authentication)
            #expect(fixture.keychain.storedPassword(for: share.id) == nil)
        }

        await fixture.teardown(assistant)
    }

    @Test @MainActor func smbSharePickerProbeCapturesSharePathAndUnmountsTemporaryMount() async throws {
        let fixture = try Fixture(name: "AssistantSMBProbe")
        let nas = DiscoveredServer(
            protocolType: .smb,
            host: "picker-nas.local",
            port: 445,
            instanceName: "Picker NAS"
        )
        let tempProbeMount = URL(fileURLWithPath: "/Volumes/Projects")

        fixture.mounter.setMountHandler { call in
            guard call.url.host == "picker-nas.local" else {
                return MountAttemptOutcome(status: ENOENT, mountPoints: [])
            }
            return MountAttemptOutcome(status: 0, mountPoints: [tempProbeMount])
        }
        fixture.discoverer.setOnStart {
            [.found(nas)]
        }

        try await fixture.start()
        let assistant = fixture.makeAssistant()
        assistant.showForTesting()

        try await waitUntil(description: "SMB server appears without candidate path hints") {
            assistant.mergedSnapshot.liveCandidates.count == 1
        }

        assistant.probeServerForTesting(discoveryKey: nas.discoveryKey)

        try await waitUntil(description: "SMB probe selects candidate and records discovered path") {
            assistant.selectedCountForTesting == 1
                && (assistant.mergedSnapshot.liveCandidates.first?.candidatePaths.contains("Projects") ?? false)
        }

        #expect(fixture.mounter.recordedUnmountCalls().contains(tempProbeMount.standardizedFileURL))
        await fixture.teardown(assistant)
    }

    @Test @MainActor func bonjourCandidateWithMultiplePathsSelectsTogglesAndMountsAtOnce() async throws {
        let fixture = try Fixture(name: "AssistantBonjourMultiPath")
        try await fixture.start()

        let studioNAS = DiscoveredServer(
            protocolType: .smb,
            host: "studio-nas.local",
            port: 445,
            instanceName: "Studio NAS",
            candidatePaths: ["Media", "Backups", "Public"]
        )

        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/Media")],
            forSharePath: "Media"
        )
        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/Public")],
            forSharePath: "Public"
        )
        fixture.discoverer.setOnStart {
            [.found(studioNAS)]
        }

        let assistant = fixture.makeAssistant()
        assistant.showForTesting()

        try await waitUntil(description: "SMB server appears with 3 candidate paths") {
            assistant.mergedSnapshot.liveCandidates.first?.availableCandidatePaths == ["Media", "Backups", "Public"]
        }

        assistant.selectServerForTesting(discoveryKey: studioNAS.discoveryKey)
        #expect(assistant.selectedCountForTesting == 1)
        #expect(assistant.selectedSharePathsForTesting(discoveryKey: studioNAS.discoveryKey) == ["Media", "Backups", "Public"])
        #expect(assistant.footerStatusForTesting == "1 server selected (3 paths)")

        assistant.toggleCandidatePathForTesting("Backups", discoveryKey: studioNAS.discoveryKey, selected: false)
        #expect(assistant.selectedSharePathsForTesting(discoveryKey: studioNAS.discoveryKey) == ["Media", "Public"])
        #expect(assistant.footerStatusForTesting == "1 server selected (2 paths)")

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 1)
        #expect(result.activeCount == 1)
        #expect(result.pausedCount == 0)

        let persisted = try await fixture.harness.configStore.loadShares()
        let saved = try #require(persisted.first)
        #expect(saved.sharePaths == ["Media", "Public"])
        #expect(saved.effectiveDisplayName == "Studio NAS (Media, Public)")

        try await waitUntil(description: "reconcile mounts both selected paths for the new share") {
            let snapshot = await fixture.harness.currentSnapshot()
            let mounted = Set(snapshot.connectedMountPoints[saved.id] ?? [])
            return mounted == Set([
                URL(fileURLWithPath: "/Volumes/Media").standardizedFileURL,
                URL(fileURLWithPath: "/Volumes/Public").standardizedFileURL
            ])
        }

        await fixture.teardown(assistant)
    }

    @Test @MainActor func smbSharePickerProbeReturningMultiplePathsSelectsUnconfiguredPathsAndMountsAll() async throws {
        let fixture = try Fixture(name: "AssistantSMBMultiPathProbe")
        let alreadyConfiguredPublic = makeTestShare(
            displayName: "Picker Public",
            protocolType: .smb,
            host: "picker-nas.local",
            sharePaths: ["Public"],
            isGuestOrAnonymous: true
        )
        try await fixture.harness.configStore.saveShares([alreadyConfiguredPublic])
        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/Public")],
            forSharePath: "Public"
        )
        try await fixture.start()

        let nas = DiscoveredServer(
            protocolType: .smb,
            host: "picker-nas.local",
            port: 445,
            instanceName: "Picker NAS"
        )
        let probePublic = URL(fileURLWithPath: "/Volumes/Public")
        let probeMedia = URL(fileURLWithPath: "/Volumes/Media")
        let probeBackups = URL(fileURLWithPath: "/Volumes/Backups")

        fixture.mounter.setMountHandler { call in
            guard call.url.host == "picker-nas.local" else {
                return MountAttemptOutcome(status: ENOENT, mountPoints: [])
            }
            let path = call.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.isEmpty {
                return MountAttemptOutcome(status: 0, mountPoints: [probePublic, probeMedia, probeBackups])
            }
            return MountAttemptOutcome(status: 0, mountPoints: [URL(fileURLWithPath: "/Volumes/\(path)")])
        }
        fixture.discoverer.setOnStart {
            [.found(nas)]
        }

        let assistant = fixture.makeAssistant()
        assistant.showForTesting()

        try await waitUntil(description: "SMB server appears without initial hints") {
            assistant.mergedSnapshot.liveCandidates.count == 1
        }

        assistant.probeServerForTesting(discoveryKey: nas.discoveryKey)

        try await waitUntil(description: "SMB probe returns multiple paths and selects unconfigured ones") {
            let paths = assistant.selectedSharePathsForTesting(discoveryKey: nas.discoveryKey)
            return paths == ["Media", "Backups"] && assistant.selectedCountForTesting == 1
        }

        let feedback = try #require(assistant.probeFeedbackForTesting(discoveryKey: nas.discoveryKey))
        #expect(feedback.isSuccess == true)
        #expect(feedback.message.contains("Media"))
        #expect(feedback.message.contains("Backups"))

        // Only Media & Backups were newly mounted by the probe (Public was already mounted by reconcile),
        // and temporary probe mounts must be unmounted cleanly.
        let unmounted = fixture.mounter.recordedUnmountCalls()
        #expect(unmounted.contains(probeMedia.standardizedFileURL))
        #expect(unmounted.contains(probeBackups.standardizedFileURL))

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 1)
        #expect(result.activeCount == 1)

        let persisted = try await fixture.harness.configStore.loadShares()
        let added = try #require(persisted.first { $0.id != alreadyConfiguredPublic.id })
        #expect(added.sharePaths == ["Media", "Backups"])
        #expect(added.effectiveDisplayName == "Picker NAS (Media, Backups)")

        try await waitUntil(description: "both probed SMB share paths mount") {
            let snapshot = await fixture.harness.currentSnapshot()
            let mounted = Set(snapshot.connectedMountPoints[added.id] ?? [])
            return mounted == Set([
                probeMedia.standardizedFileURL,
                probeBackups.standardizedFileURL
            ])
        }

        await fixture.teardown(assistant)
    }

    @Test @MainActor func manualMultiPathAndWebDAVProbeSelectAndMountMultiplePathsAtOnce() async throws {
        let fixture = try Fixture(name: "AssistantWebDAVMultiPath")
        try await fixture.start()

        let davServer = DiscoveredServer(
            protocolType: .webdav,
            host: "dav.local",
            port: 8080,
            instanceName: "Team DAV"
        )

        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/dav-Common")],
            forSharePath: "dav/Common"
        )
        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/dav-Inbox")],
            forSharePath: "dav/Inbox"
        )
        fixture.mounter.configureMountResult(
            status: 0,
            mountPoints: [URL(fileURLWithPath: "/Volumes/dav-Archive")],
            forSharePath: "dav/Archive"
        )
        fixture.discoverer.setOnStart {
            [.found(davServer)]
        }

        let assistant = fixture.makeAssistant()
        assistant.showForTesting()

        try await waitUntil(description: "WebDAV server appears") {
            assistant.mergedSnapshot.liveCandidates.count == 1
        }

        assistant.addManualPathsForTesting("/dav/Common/", discoveryKey: davServer.discoveryKey)
        #expect(assistant.selectedCountForTesting == 1)
        #expect(assistant.selectedSharePathsForTesting(discoveryKey: davServer.discoveryKey) == ["dav/Common"])

        // Enter multiple comma-separated paths in the draft box and probe them at once.
        assistant.setDraftPathInputForTesting("dav/Inbox, dav/Archive", discoveryKey: davServer.discoveryKey)
        assistant.probeServerForTesting(discoveryKey: davServer.discoveryKey)

        try await waitUntil(description: "WebDAV multi-path probe records and checks drafted subpaths") {
            assistant.selectedSharePathsForTesting(discoveryKey: davServer.discoveryKey)
                == ["dav/Common", "dav/Inbox", "dav/Archive"]
                && assistant.probeFeedbackForTesting(discoveryKey: davServer.discoveryKey)?.isSuccess == true
        }

        // Probed paths should also have been persisted to the discovery cache hints.
        let cached = try await fixture.cacheStore.loadEntries()
        let cachedEntry = try #require(cached.first { $0.discoveryKey == davServer.discoveryKey })
        #expect(cachedEntry.candidatePaths.contains("dav/Inbox"))
        #expect(cachedEntry.candidatePaths.contains("dav/Archive"))

        let result = try #require(await assistant.addSelectedForTesting())
        #expect(result.addedCount == 1)
        #expect(result.activeCount == 1)

        let persisted = try await fixture.harness.configStore.loadShares()
        let saved = try #require(persisted.first)
        #expect(saved.sharePaths == ["dav/Common", "dav/Inbox", "dav/Archive"])
        #expect(saved.effectiveDisplayName == "Team DAV (dav/Common, dav/Inbox, dav/Archive)")

        try await waitUntil(description: "all 3 WebDAV paths mount") {
            let snapshot = await fixture.harness.currentSnapshot()
            let mounted = Set(snapshot.connectedMountPoints[saved.id] ?? [])
            return mounted == Set([
                URL(fileURLWithPath: "/Volumes/dav-Common").standardizedFileURL,
                URL(fileURLWithPath: "/Volumes/dav-Inbox").standardizedFileURL,
                URL(fileURLWithPath: "/Volumes/dav-Archive").standardizedFileURL
            ])
        }

        await fixture.teardown(assistant)
    }

    @Test func reconciliationGateRunExclusiveSerializesWithReconciliationPasses() async throws {
        let gate = ReconciliationGate()
        let passEntered = SignalGate()
        let passRelease = SignalGate()
        let exclusiveEntered = SignalGate()
        let exclusiveRelease = SignalGate()

        let events = OSAllocatedUnfairLock(initialState: [String]())

        let firstPass = Task {
            await gate.run(forceRetry: false, userInitiated: false) { _, _ in
                events.withLock { $0.append("pass1-start") }
                passEntered.signal()
                await passRelease.wait()
                events.withLock { $0.append("pass1-end") }
            }
        }
        await passEntered.wait()

        let exclusiveTask = Task {
            await gate.runExclusive {
                events.withLock { $0.append("exclusive-start") }
                exclusiveEntered.signal()
                await exclusiveRelease.wait()
                events.withLock { $0.append("exclusive-end") }
                return 42
            }
        }

        // Exclusive commit must wait until pass1 exits.
        try? await Task.sleep(for: .milliseconds(30))
        #expect(events.withLock { $0 } == ["pass1-start"])

        passRelease.signal()
        await exclusiveEntered.wait()
        #expect(events.withLock { $0 } == ["pass1-start", "pass1-end", "exclusive-start"])

        // A pass arriving during `runExclusive` must wait rather than returning false immediately.
        let parkedPass = Task {
            await gate.run(forceRetry: true, userInitiated: true) { _, _ in
                events.withLock { $0.append("pass2-run") }
            }
        }
        try await waitUntil(description: "pass2 waits behind active exclusive block") {
            (await gate.state()).waiterCount == 1
        }
        #expect(events.withLock { $0 } == ["pass1-start", "pass1-end", "exclusive-start"])

        exclusiveRelease.signal()
        let exclusiveValue = await exclusiveTask.value
        let firstRan = await firstPass.value
        let secondRan = await parkedPass.value

        #expect(exclusiveValue == 42)
        #expect(firstRan == true)
        #expect(secondRan == true)
        #expect(events.withLock { $0 } == ["pass1-start", "pass1-end", "exclusive-start", "exclusive-end", "pass2-run"])
    }

    @Test @MainActor func scanStopsOnSettleWindowAndImmediatelyOnClose() async throws {
        let fixture = try Fixture(name: "AssistantLifecycle")
        try await fixture.start()

        let assistant = fixture.makeAssistant(settleWindowSeconds: 0.12)
        assistant.showForTesting()

        try await waitUntil(description: "discovery starts when assistant appears") {
            fixture.discoverer.startCount() == 1 && assistant.isScanningForTesting
        }

        try await waitUntil(timeout: .seconds(2), description: "bounded settle window stops live discovery") {
            assistant.isScanningForTesting == false && fixture.discoverer.isCurrentlyRunning() == false
        }

        assistant.rescanNow()
        try await waitUntil(description: "rescan restarts discovery") {
            fixture.discoverer.startCount() == 2 && assistant.isScanningForTesting
        }

        let stopsBeforeClose = fixture.discoverer.stopCount()
        assistant.hideForTesting()
        try await waitUntil(description: "closing sheet stops browser immediately") {
            fixture.discoverer.stopCount() > stopsBeforeClose && fixture.discoverer.isCurrentlyRunning() == false
        }

        await fixture.teardown(assistant)
    }

    @Test func batchSummaryHeadlinePluralizesCountsCleanly() {
        let sampleA = makeTestShare(displayName: "A", host: "a.local", sharePaths: ["A"])
        let sampleB = makeTestShare(displayName: "B", host: "b.local", sharePaths: ["B"])

        let oneActive = AssistantBatchAddResult(outcomes: [
            AssistantBatchItemOutcome(id: sampleA.id, share: sampleA, disposition: .addedActive)
        ])
        let twoActive = AssistantBatchAddResult(outcomes: [
            AssistantBatchItemOutcome(id: sampleA.id, share: sampleA, disposition: .addedActive),
            AssistantBatchItemOutcome(id: sampleB.id, share: sampleB, disposition: .addedActive)
        ])
        let onePaused = AssistantBatchAddResult(outcomes: [
            AssistantBatchItemOutcome(
                id: sampleA.id,
                share: sampleA,
                disposition: .addedPaused(stage: .hostReachability, reason: "Offline")
            )
        ])
        let twoMixed = AssistantBatchAddResult(outcomes: [
            AssistantBatchItemOutcome(id: sampleA.id, share: sampleA, disposition: .addedActive),
            AssistantBatchItemOutcome(
                id: sampleB.id,
                share: sampleB,
                disposition: .addedPaused(stage: .authentication, reason: "Auth failed")
            )
        ])

        #expect(oneActive.summaryHeadline == "1 share added")
        #expect(twoActive.summaryHeadline == "2 shares added")
        #expect(onePaused.summaryHeadline == "1 share added · 1 paused (test failed)")
        #expect(twoMixed.summaryHeadline == "2 shares added · 1 paused (test failed)")
    }
}

@MainActor
private extension ConfigurationAssistantViewController {
    func showForTesting() {
        _ = view
        viewWillAppear()
        viewDidAppear()
    }

    func hideForTesting() {
        viewWillDisappear()
        viewDidDisappear()
    }
}
