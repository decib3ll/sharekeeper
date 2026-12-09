import Foundation
import Testing
@testable import ShareKeeper

/// Deterministic update-check tests: stub transport, injected clock, no live network, no sleeps.
struct UpdateServiceTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeService(
        channel: AppBuildMetadata.Channel = .stable,
        version: String = "1.0.0",
        commitSHA: String? = nil,
        buildDate: String? = nil,
        installSource: InstallSource = .manual,
        transport: StubUpdateTransport,
        now: Date = UpdateServiceTests.fixedNow
    ) async -> (UpdateService, UpdateSettingsStore) {
        let metadata = AppBuildMetadata(
            version: version,
            build: "1",
            channel: channel,
            commitSHA: commitSHA,
            ref: channel == .stable ? "v\(version)" : "main",
            buildDate: buildDate
        )
        let settings = UpdateSettingsStore(defaults: UpdateFixtures.defaultsSuite())
        let service = UpdateService(
            metadata: metadata,
            installSource: installSource,
            transport: transport,
            settings: settings,
            now: { now }
        )
        return (service, settings)
    }

    // MARK: - Stable channel

    @Test("Newest non-prerelease, non-draft tag wins over string order")
    func stablePicksNewestTag() async {
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.forgejoReleases(latestTag: "v1.10.0")), to: UpdateService.codebergReleasesURL)
        let (service, _) = await makeService(version: "1.9.0", transport: transport)

        let status = await service.check(explicit: true)
        guard case .available(let release) = status else {
            Issue.record("Expected .available, got \(status)")
            return
        }
        #expect(release.version == SemanticVersion("1.10.0"))
        #expect(release.displayVersion == "v1.10.0")
        #expect(release.url.absoluteString == "https://codeberg.org/bell/sharekeeper/releases/tag/v1.10.0")
        #expect(release.publishedAt != nil)
        // Prerelease v2.0.0-beta.1 and draft v9.9.9 must never surface.
        #expect(release.version < SemanticVersion("2.0.0-beta.1")!)
        // Only Codeberg was consulted.
        #expect(transport.requestedURLs == [UpdateService.codebergReleasesURL])

        // Changelog sections are parsed; Install/Requirements/Checksums are excluded.
        #expect(release.sections.map(\.heading) == ["Features", "Fixes", "Other Changes"])
        #expect(
            release.sections[0].lines == [
                "Wake-aware remounts with RetryScheduler backoff",
                "Add Copy Diagnostic Report action"
            ]
        )
        #expect(release.sections[1].lines.contains("See the release page for details"))
        #expect(!release.sections.flatMap(\.lines).contains { $0.contains("brew install") })
    }

    @Test("Codeberg network failure falls back to the GitHub mirror")
    func stableFallsBackToGithub() async {
        let transport = StubUpdateTransport()
        transport.respond(.networkFailure, to: UpdateService.codebergReleasesURL)
        transport.respond(.success(UpdateFixtures.githubLatestRelease), to: UpdateService.githubLatestReleaseURL)
        let (service, _) = await makeService(version: "1.0.0", transport: transport)

        let status = await service.check(explicit: true)
        guard case .available(let release) = status else {
            Issue.record("Expected .available, got \(status)")
            return
        }
        #expect(release.version == SemanticVersion("1.5.0"))
        #expect(release.url.host == "github.com")
        #expect(transport.requestedURLs == [
            UpdateService.codebergReleasesURL,
            UpdateService.githubLatestReleaseURL
        ])
    }

    @Test("Malformed Codeberg payload falls back to GitHub")
    func stableFallbackOnMalformedPayload() async {
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.malformed), to: UpdateService.codebergReleasesURL)
        transport.respond(.success(UpdateFixtures.githubLatestRelease), to: UpdateService.githubLatestReleaseURL)
        let (service, _) = await makeService(version: "1.0.0", transport: transport)

        if case .available = await service.check(explicit: true) {
            // expected
        } else {
            Issue.record("Expected fallback to GitHub to produce an available update")
        }
    }

    @Test("Both sources failing at the network layer reports .networkError")
    func stableBothNetworkFailures() async {
        let transport = StubUpdateTransport()
        transport.respond(.networkFailure, to: UpdateService.codebergReleasesURL)
        transport.respond(.networkFailure, to: UpdateService.githubLatestReleaseURL)
        let (service, _) = await makeService(transport: transport)

        #expect(await service.check(explicit: true) == .networkError)
    }

    @Test("Empty releases list plus malformed mirror reports .sourceUnavailable")
    func stableEmptyAndMalformed() async {
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.emptyArray), to: UpdateService.codebergReleasesURL)
        transport.respond(.httpError(statusCode: 503), to: UpdateService.githubLatestReleaseURL)
        let (service, _) = await makeService(transport: transport)

        #expect(await service.check(explicit: true) == .sourceUnavailable)
    }

    @Test("Up to date with a manual install is .upToDate; with Homebrew, the cask may lag")
    func upToDateVersusCaskLag() async {
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.forgejoReleases(latestTag: "v1.0.0", olderTag: "v0.9.0", body: "current")), to: UpdateService.codebergReleasesURL)

        let (manualService, _) = await makeService(version: "1.0.0", transport: transport)
        #expect(await manualService.check(explicit: true) == .upToDate)

        let homebrewTransport = StubUpdateTransport()
        homebrewTransport.respond(.success(UpdateFixtures.forgejoReleases(latestTag: "v1.0.0", olderTag: "v0.9.0", body: "current")), to: UpdateService.codebergReleasesURL)
        let (brewService, _) = await makeService(
            version: "1.0.0",
            installSource: .homebrew(channel: .stable),
            transport: homebrewTransport
        )
        #expect(await brewService.check(explicit: true) == .upToDateButCaskMayLag)
    }

    @Test("Installed version ahead of the newest tag stays .upToDate")
    func aheadOfTagIsUpToDate() async {
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.forgejoReleases(latestTag: "v1.0.0", olderTag: "v0.9.0", body: "old")), to: UpdateService.codebergReleasesURL)
        let (service, _) = await makeService(version: "1.1.0", transport: transport)
        #expect(await service.check(explicit: true) == .upToDate)
    }

    @Test("Release URLs on unexpected hosts are rejected")
    func rejectsOffAllowlistReleaseURL() async {
        let payload = Data("""
        [
          {
            "tag_name": "v3.0.0",
            "html_url": "https://evil.example.com/download",
            "body": "nope",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-12-08T00:00:00Z"
          }
        ]
        """.utf8)
        let transport = StubUpdateTransport()
        transport.respond(.success(payload), to: UpdateService.codebergReleasesURL)
        transport.respond(.httpError(statusCode: 404), to: UpdateService.githubLatestReleaseURL)
        let (service, _) = await makeService(transport: transport)

        #expect(await service.check(explicit: true) == .sourceUnavailable)
    }

    @Test("Zip SHA-256 is extracted from release notes when present")
    func extractsZipSHA256() {
        let hex = String(repeating: "ab", count: 32)
        #expect(UpdateService.zipSHA256(in: "\(hex)  ShareKeeper.zip") == hex)
        #expect(UpdateService.zipSHA256(in: "notes with \(hex) alone") == hex)
        // Two ambiguous bare tokens: refuse to guess.
        #expect(UpdateService.zipSHA256(in: "a \(hex) b \(hex.replacingOccurrences(of: "ab", with: "cd")) c") == nil)
        #expect(UpdateService.zipSHA256(in: "no checksums here") == nil)
        #expect(UpdateService.zipSHA256(in: nil) == nil)
    }

    @Test("Release notes excerpt is truncated for display")
    func notesAreTruncated() async {
        let longBody = String(repeating: "Long notes. ", count: 60)
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.forgejoReleases(latestTag: "v2.0.0", body: longBody)), to: UpdateService.codebergReleasesURL)
        let (service, _) = await makeService(version: "1.0.0", transport: transport)

        guard case .available(let release) = await service.check(explicit: true) else {
            Issue.record("Expected .available")
            return
        }
        #expect((release.notes?.count ?? 0) <= ReleaseInfo.notesCharacterLimit + 1)
        #expect(release.notes?.hasPrefix("Long notes.") == true)
    }

    // MARK: - Beta channel

    @Test("Beta manifest with the running commit is up to date")
    func betaCommitMatch() async {
        let commit = "aabbccddeeff00112233445566778899aabbccdd"
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.betaManifest(commitSHA: commit)), to: UpdateService.betaManifestURL)
        let (service, _) = await makeService(
            channel: .beta,
            version: "1.2.0-beta.15",
            commitSHA: commit,
            transport: transport
        )
        #expect(await service.check(explicit: false) == .upToDate)
    }

    @Test("Beta manifest with a newer commit is an update; SHA is carried")
    func betaNewerCommitAvailable() async {
        let transport = StubUpdateTransport()
        transport.respond(
            .success(UpdateFixtures.betaManifest(commitSHA: "deadbeef00001111222233334444555566667777")),
            to: UpdateService.betaManifestURL
        )
        let (service, _) = await makeService(
            channel: .beta,
            version: "1.2.0-beta.14",
            commitSHA: "aabbccddeeff00112233445566778899aabbccdd",
            buildDate: "2026-12-08T22:30:00Z",
            transport: transport
        )

        let status = await service.check(explicit: false)
        guard case .available(let release) = status else {
            Issue.record("Expected .available, got \(status)")
            return
        }
        #expect(release.displayVersion == "1.2.0-beta.15")
        #expect(release.url.absoluteString.contains("ShareKeeper-1.2.0-beta.15.zip"))
        #expect(release.sha256 == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(release.notes?.contains("deadbeef") == true)
    }

    @Test("Beta manifest with an older build date is not newer")
    func betaOlderBuildNotAvailable() async {
        let transport = StubUpdateTransport()
        transport.respond(
            .success(UpdateFixtures.betaManifest(
                commitSHA: "0000000000000000000000000000000000000001",
                version: "1.2.0-beta.13",
                buildDate: "2026-12-01T00:00:00Z"
            )),
            to: UpdateService.betaManifestURL
        )
        let (service, _) = await makeService(
            channel: .beta,
            version: "1.2.0-beta.14",
            commitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            buildDate: "2026-12-08T22:30:00Z",
            transport: transport
        )
        #expect(await service.check(explicit: false) == .upToDate)
    }

    @Test("Beta compares buildDate before falling back to version when commit differs")
    func betaBuildDateBeforeVersion() async {
        let transport = StubUpdateTransport()
        // Newer build date but equal-ish version: date wins (available).
        transport.respond(
            .success(UpdateFixtures.betaManifest(
                commitSHA: "9999999999999999999999999999999999999999",
                version: "1.2.0-beta.9",
                buildDate: "2026-12-10T00:00:00Z"
            )),
            to: UpdateService.betaManifestURL
        )
        let (service, _) = await makeService(
            channel: .beta,
            version: "1.2.0-beta.14",
            commitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            buildDate: "2026-12-08T22:30:00Z",
            transport: transport
        )
        if case .available = await service.check(explicit: false) {
            // expected
        } else {
            Issue.record("Newer buildDate should win over lower version suffix")
        }
    }

    @Test("Beta homebrew installs see the cask-lag note when current")
    func betaHomebrewCaskLag() async {
        let commit = "aabbccddeeff00112233445566778899aabbccdd"
        let transport = StubUpdateTransport()
        transport.respond(.success(UpdateFixtures.betaManifest(commitSHA: commit)), to: UpdateService.betaManifestURL)
        let (service, _) = await makeService(
            channel: .beta,
            version: "1.2.0-beta.15",
            commitSHA: commit,
            installSource: .homebrew(channel: .beta),
            transport: transport
        )
        #expect(await service.check(explicit: false) == .upToDateButCaskMayLag)
    }

    @Test("Beta transport failures classify like stable")
    func betaFailureClassification() async {
        let networkTransport = StubUpdateTransport()
        networkTransport.respond(.networkFailure, to: UpdateService.betaManifestURL)
        let (networkService, _) = await makeService(channel: .beta, commitSHA: "aa", transport: networkTransport)
        #expect(await networkService.check(explicit: true) == .networkError)

        let httpTransport = StubUpdateTransport()
        httpTransport.respond(.httpError(statusCode: 404), to: UpdateService.betaManifestURL)
        let (httpService, _) = await makeService(channel: .beta, commitSHA: "aa", transport: httpTransport)
        #expect(await httpService.check(explicit: true) == .sourceUnavailable)

        let garbageTransport = StubUpdateTransport()
        garbageTransport.respond(.success(UpdateFixtures.malformed), to: UpdateService.betaManifestURL)
        let (garbageService, _) = await makeService(channel: .beta, commitSHA: "aa", transport: garbageTransport)
        #expect(await garbageService.check(explicit: true) == .sourceUnavailable)
    }

    // MARK: - Persistence and scheduling gate

    @Test("Check persists only the date and status kind")
    func persistsSummaryFields() async {
        let transport = StubUpdateTransport()
        transport.respond(.networkFailure, to: UpdateService.codebergReleasesURL)
        transport.respond(.networkFailure, to: UpdateService.githubLatestReleaseURL)
        let (service, settings) = await makeService(transport: transport)

        #expect(await service.check(explicit: true) == .networkError)
        #expect(settings.lastCheckDate == Self.fixedNow)
        #expect(settings.lastStatusKind == "networkError")
    }

    @Test("Automatic checks run at most once per 24h")
    func automaticCheckGate() {
        let now = Self.fixedNow
        #expect(UpdateService.automaticCheckIsDue(now: now, lastCheckDate: nil))
        #expect(!UpdateService.automaticCheckIsDue(now: now, lastCheckDate: now.addingTimeInterval(-1)))
        #expect(!UpdateService.automaticCheckIsDue(now: now, lastCheckDate: now.addingTimeInterval(-23 * 3600)))
        #expect(UpdateService.automaticCheckIsDue(now: now, lastCheckDate: now.addingTimeInterval(-24 * 3600)))
        #expect(UpdateService.automaticCheckIsDue(now: now, lastCheckDate: now.addingTimeInterval(-30 * 3600)))
    }

    // MARK: - Endpoints

    @Test("Endpoints are hardcoded HTTPS on the allow-listed hosts")
    func endpointsHardcoded() {
        #expect(UpdateService.allowedHosts.isSuperset(of: [
            UpdateService.codebergReleasesURL.host!,
            UpdateService.githubLatestReleaseURL.host!,
            UpdateService.betaManifestURL.host!
        ]))
        for url in [UpdateService.codebergReleasesURL, UpdateService.githubLatestReleaseURL, UpdateService.betaManifestURL] {
            #expect(url.scheme == "https")
        }
    }
}
