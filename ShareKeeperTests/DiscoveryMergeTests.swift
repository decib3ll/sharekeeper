import Foundation
import Testing
@testable import ShareKeeper

struct DiscoveryMergeTests {
    @Test func dedupesConfiguredDestinationsUsingCanonicalKeys() {
        let configured = ShareConfig(
            displayName: "Main NAS Media",
            protocolType: .smb,
            host: "nas.local.",
            sharePath: "/Media/"
        )
        let rootConfigured = ShareConfig(
            displayName: "Archive Server",
            protocolType: .smb,
            host: "archive.local",
            sharePath: ""
        )

        let liveAlreadyConfiguredWithHint = DiscoveredServer(
            protocolType: .smb,
            host: "NAS.LOCAL",
            port: 445,
            instanceName: "Main NAS",
            candidatePaths: ["media"]
        )
        let livePartialWithUnconfiguredHint = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local",
            port: 445,
            instanceName: "Main NAS",
            candidatePaths: ["Media", "Backups"]
        )
        let liveRootAlreadyConfigured = DiscoveredServer(
            protocolType: .smb,
            host: "archive.local",
            port: 445,
            instanceName: "Archive"
        )
        let liveFreshServer = DiscoveredServer(
            protocolType: .webdavs,
            host: "cloud.local",
            port: 443,
            instanceName: "Cloud DAV",
            candidatePaths: ["dav"]
        )

        let mergedExact = DiscoveryMerge.merge(
            mountedCandidates: [],
            liveServers: [liveAlreadyConfiguredWithHint, liveRootAlreadyConfigured, liveFreshServer],
            cachedEntries: [],
            existingShares: [configured, rootConfigured]
        )

        #expect(mergedExact.liveCandidates.map(\.displayTitle) == ["Cloud DAV", "Archive", "Main NAS"])
        #expect(mergedExact.liveCandidates[0].isSelectable == true)
        #expect(mergedExact.liveCandidates[0].isAlreadyConfigured == false)

        #expect(mergedExact.liveCandidates[1].isAlreadyConfigured == true)
        #expect(mergedExact.liveCandidates[1].statusBadgeText == "Already Added")
        #expect(mergedExact.liveCandidates[1].isSelectable == false)

        #expect(mergedExact.liveCandidates[2].isAlreadyConfigured == true)
        #expect(mergedExact.liveCandidates[2].statusBadgeText == "Already Added")

        let mergedPartial = DiscoveryMerge.merge(
            mountedCandidates: [],
            liveServers: [livePartialWithUnconfiguredHint],
            cachedEntries: [],
            existingShares: [configured]
        )
        #expect(mergedPartial.liveCandidates.count == 1)
        #expect(mergedPartial.liveCandidates[0].isSelectable == true)
        #expect(mergedPartial.liveCandidates[0].availableCandidatePaths == ["Backups"])
        #expect(mergedPartial.liveCandidates[0].configurationMatch == .partial(existingDisplayNames: ["Main NAS Media"]))
    }

    @Test func liveServersSupersedeMatchingCacheEntriesAndStaleBadgesFormatCleanly() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let offlineRecentDate = now.addingTimeInterval(-3_600)
        let offlineOlderDate = now.addingTimeInterval(-86_400)
        let expiredDate = now.addingTimeInterval(-DiscoveryCacheStore.defaultTTLSeconds - 10)

        let liveNas = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local",
            port: 445,
            instanceName: "Live NAS"
        )
        let staleNasSameKey = DiscoveryCacheEntry(
            protocolType: .smb,
            host: "nas.local.",
            port: 445,
            instanceName: "Old NAS Name",
            lastSeen: offlineRecentDate
        )
        let offlineRecent = DiscoveryCacheEntry(
            protocolType: .webdav,
            host: "dav-recent.local",
            port: 8080,
            instanceName: "Recent DAV",
            candidatePaths: ["files"],
            lastSeen: offlineRecentDate
        )
        let offlineOlder = DiscoveryCacheEntry(
            protocolType: .smb,
            host: "office-nas.local",
            port: 445,
            instanceName: "Office NAS",
            lastSeen: offlineOlderDate
        )
        let expiredEntry = DiscoveryCacheEntry(
            protocolType: .smb,
            host: "retired-nas.local",
            port: 445,
            instanceName: "Retired NAS",
            lastSeen: expiredDate
        )

        let merged = DiscoveryMerge.merge(
            mountedCandidates: [],
            liveServers: [liveNas],
            cachedEntries: [offlineOlder, staleNasSameKey, offlineRecent, expiredEntry],
            existingShares: [],
            now: now
        )

        #expect(merged.liveCandidates.map(\.discoveryKey) == ["smb|nas.local|445"])
        #expect(merged.cachedCandidates.map(\.discoveryKey) == [
            "webdav|dav-recent.local|8080",
            "smb|office-nas.local|445"
        ])

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        let recentCached = merged.cachedCandidates[0]
        #expect(recentCached.isStale == true)
        #expect(recentCached.isLive == false)
        #expect(recentCached.lastSeenBadgeText(formattedWith: formatter) == "Last seen \(formatter.string(from: offlineRecentDate))")
        #expect(recentCached.statusBadgeText?.hasPrefix("Last seen ") == true)
    }

    @Test func mountedCandidatesPreserveOrderAndSuggestedDraftUsesInstanceAndPath() {
        let mountedURL = URL(fileURLWithPath: "/Volumes/Projects")
        let configuredShare = ShareConfig(
            displayName: "Projects",
            protocolType: .smb,
            host: "files.local",
            sharePath: "Projects"
        )
        let adoptableMounted = ActiveMountCandidate(
            volume: MountedVolumeInfo(
                url: mountedURL,
                remountURL: URL(string: "smb://files.local/Projects"),
                volumeTypeName: "smbfs",
                volumeName: "Projects",
                isLocal: false
            ),
            detectedProtocol: .smb,
            suggestedConfig: configuredShare,
            ineligibilityReason: nil
        )
        let alreadyAddedMounted = ActiveMountCandidate(
            volume: MountedVolumeInfo(
                url: URL(fileURLWithPath: "/Volumes/Backups"),
                remountURL: URL(string: "smb://files.local/Backups"),
                volumeTypeName: "smbfs",
                volumeName: "Backups",
                isLocal: false
            ),
            detectedProtocol: .smb,
            suggestedConfig: nil,
            ineligibilityReason: .alreadyConfigured(existingDisplayName: "Backups")
        )

        let liveDuplicateA = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local",
            port: 445,
            instanceName: "",
            candidatePaths: ["Media"]
        )
        let liveDuplicateB = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local.",
            port: 445,
            instanceName: "Synology NAS",
            candidatePaths: ["Photos"]
        )

        let merged = DiscoveryMerge.merge(
            mountedCandidates: [adoptableMounted, alreadyAddedMounted],
            liveServers: [liveDuplicateA, liveDuplicateB],
            cachedEntries: [],
            existingShares: []
        )

        #expect(merged.mountedCandidates == [adoptableMounted, alreadyAddedMounted])
        #expect(merged.liveCandidates.count == 1)
        #expect(merged.liveCandidates[0].candidatePaths == ["Media", "Photos"])

        let draft = merged.liveCandidates[0].makeDraftConfig(sharePath: "/Photos/")
        #expect(draft.displayName == "Synology NAS · Photos")
        #expect(draft.host == "nas.local")
        #expect(draft.portOverride == nil)
        #expect(draft.sharePath == "Photos")

        let rootDraft = merged.liveCandidates[0].makeDraftConfig(sharePath: "")
        #expect(rootDraft.displayName == "Synology NAS")

        let twoPathDraft = merged.liveCandidates[0].makeDraftConfig(sharePaths: ["/Media/", "Backups"])
        #expect(twoPathDraft.displayName == "Synology NAS (Media, Backups)")
        #expect(twoPathDraft.sharePaths == ["Media", "Backups"])
        #expect(merged.liveCandidates[0].destinationSummary(sharePaths: ["Media", "Backups"]) == "nas.local (Media, Backups)")

        let fourPathName = DiscoveryMerge.suggestedDisplayName(
            instanceName: "Synology NAS",
            host: "nas.local",
            sharePaths: ["Media", "Backups", "Public", "Archive"]
        )
        #expect(fourPathName == "Synology NAS (Media, Backups +2)")
    }

    @Test func testServiceDiscoveringEmitsScriptedEventsAndTracksLifecycle() async {
        let discoverer = TestServiceDiscovering()
        let sample = DiscoveredServer(
            protocolType: .smb,
            host: "nas.local",
            port: 445,
            instanceName: "Sample NAS"
        )
        discoverer.setOnStart {
            [.found(sample)]
        }

        let collector = Task { () -> [DiscoveryEvent] in
            var received: [DiscoveryEvent] = []
            for await event in discoverer.events() {
                received.append(event)
                if event == .state(.idle), received.count >= 4 {
                    break
                }
            }
            return received
        }

        try? await Task.sleep(for: .milliseconds(20))
        await discoverer.start()
        await discoverer.stop()

        let events = await collector.value
        #expect(events.contains(.state(.discovering)))
        #expect(events.contains(.found(sample)))
        #expect(events.contains(.state(.idle)))
        #expect(discoverer.startCount() == 1)
        #expect(discoverer.stopCount() == 1)
        #expect(discoverer.isCurrentlyRunning() == false)
    }
}
