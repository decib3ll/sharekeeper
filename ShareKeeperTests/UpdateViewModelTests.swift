import Foundation
import Testing
@testable import ShareKeeper

/// ViewModel-level update wiring: explicit checks, badge folding, persistence, and the
/// auto-check gate — all deterministic through the stub transport and suite-scoped defaults.
struct UpdateViewModelTests {
    @MainActor
    private func makeViewModel(
        tempName: String,
        transport: StubUpdateTransport,
        installSource: InstallSource = .manual
    ) throws -> (AppViewModel, UpdateSettingsStore, TempTestDirectory) {
        let tempDir = try makeTestTempDirectory(name: tempName)
        let harness = makeEngineHarness(tempDir: tempDir)
        let settings = UpdateSettingsStore(defaults: UpdateFixtures.defaultsSuite())
        let metadata = AppBuildMetadata(version: "1.0.0", build: "1", channel: .stable)
        let service = UpdateService(
            metadata: metadata,
            installSource: installSource,
            transport: transport,
            settings: settings,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let viewModel = AppViewModel(
            engine: harness.engine,
            volumeMonitor: nil,
            updateService: service,
            updateSettings: settings
        )
        return (viewModel, settings, tempDir)
    }

    @MainActor
    @Test("An explicit check returns the status without touching the passive badge")
    func explicitCheckDoesNotSetBadge() async throws {
        let transport = StubUpdateTransport()
        transport.respond(
            .success(UpdateFixtures.forgejoReleases(latestTag: "v1.2.0", olderTag: "v0.9.0", body: "Newer things")),
            to: UpdateService.codebergReleasesURL
        )
        let (viewModel, _, tempDir) = try makeViewModel(tempName: "UpdateExplicit", transport: transport)
        defer { tempDir.cleanup() }

        let status = await viewModel.checkForUpdates()
        guard case .available(let release) = status else {
            Issue.record("Expected .available, got \(String(describing: status))")
            return
        }
        #expect(release.displayVersion == "v1.2.0")
        #expect(viewModel.availableUpdate == nil, "Only automatic checks feed the badge")
        #expect(viewModel.lastUpdateCheckDate != nil)
    }

    @MainActor
    @Test("Badge is only cleared by a successful check, never by failures")
    func badgeFolding() throws {
        let transport = StubUpdateTransport()
        let (viewModel, _, tempDir) = try makeViewModel(tempName: "UpdateBadge", transport: transport)
        defer { tempDir.cleanup() }

        let release = ReleaseInfo(
            version: SemanticVersion("1.2.0")!,
            displayVersion: "v1.2.0",
            url: UpdateService.codebergReleasesURL,
            notes: nil,
            publishedAt: nil,
            sha256: nil
        )
        viewModel.applyAutomaticCheckResult(.available(release))
        #expect(viewModel.availableUpdate?.displayVersion == "v1.2.0")

        viewModel.applyAutomaticCheckResult(.networkError)
        #expect(viewModel.availableUpdate?.displayVersion == "v1.2.0", "Failures keep the last known state")

        viewModel.applyAutomaticCheckResult(.upToDate)
        #expect(viewModel.availableUpdate == nil)
    }

    @MainActor
    @Test("The auto-check toggle persists and survives a new ViewModel")
    func togglePersists() throws {
        let transport = StubUpdateTransport()
        let (viewModel, settings, tempDir) = try makeViewModel(tempName: "UpdateToggle", transport: transport)
        defer { tempDir.cleanup() }

        #expect(!viewModel.automaticUpdateChecksEnabled, "Opt-in by default")
        #expect(settings.automaticChecksEnabled == false)

        viewModel.setAutomaticUpdateChecksEnabled(true)
        #expect(viewModel.automaticUpdateChecksEnabled)
        #expect(settings.automaticChecksEnabled)

        let revived = AppViewModel(
            engine: makeEngineHarness(tempDir: tempDir).engine,
            volumeMonitor: nil,
            updateSettings: settings
        )
        #expect(revived.automaticUpdateChecksEnabled, "Restored from persisted defaults")
    }

    @MainActor
    @Test("Fresh launch with auto-check OFF performs no update requests through start/stop")
    func startStopLeavesNoRequests() async throws {
        let transport = StubUpdateTransport()
        let (viewModel, _, tempDir) = try makeViewModel(tempName: "UpdateLifecycle", transport: transport)
        defer { tempDir.cleanup() }

        // Start twice: the second call must not double-schedule, and stop must cancel cleanly.
        viewModel.start()
        viewModel.start()
        await viewModel.stop()
        await viewModel.stop()

        #expect(transport.requestedURLs.isEmpty)
    }

    @MainActor
    @Test("Install source is surfaced to the UI for action messaging")
    func exposesInstallSource() throws {
        let transport = StubUpdateTransport()
        let (viewModel, _, tempDir) = try makeViewModel(
            tempName: "UpdateContext",
            transport: transport,
            installSource: .homebrew(channel: .beta)
        )
        defer { tempDir.cleanup() }

        #expect(viewModel.hasUpdateService)
        #expect(viewModel.updateContext?.installSource == .homebrew(channel: .beta))
        #expect(viewModel.updateContext?.channel == .stable)
    }
}
