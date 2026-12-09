import Foundation
import Testing
@testable import ShareKeeper

struct InstallSourceTests {
    private func detector(existing: Set<String>) -> InstallSourceDetector {
        InstallSourceDetector { existing.contains($0) }
    }

    @Test("Detects stable Homebrew installs on both prefixes")
    func stableCaskroom() {
        #expect(
            detector(existing: ["/opt/homebrew/Caskroom/sharekeeper"])
                .detect(forChannel: .stable) == .homebrew(channel: .stable)
        )
        #expect(
            detector(existing: ["/usr/local/Caskroom/sharekeeper"])
                .detect(forChannel: .stable) == .homebrew(channel: .stable)
        )
    }

    @Test("Detects the beta cask")
    func betaCaskroom() {
        #expect(
            detector(existing: ["/opt/homebrew/Caskroom/sharekeeper@beta"])
                .detect(forChannel: .beta) == .homebrew(channel: .beta)
        )
    }

    @Test("Prefers the cask matching the build's channel when both exist")
    func prefersMatchingChannel() {
        let both: Set<String> = [
            "/opt/homebrew/Caskroom/sharekeeper",
            "/opt/homebrew/Caskroom/sharekeeper@beta"
        ]
        #expect(detector(existing: both).detect(forChannel: .beta) == .homebrew(channel: .beta))
        #expect(detector(existing: both).detect(forChannel: .stable) == .homebrew(channel: .stable))
    }

    @Test("No receipts means a manual install")
    func manual() {
        #expect(detector(existing: []).detect(forChannel: .stable) == .manual)
        #expect(
            detector(existing: ["/opt/homebrew/Cellar/sharekeeper"]).detect(forChannel: .stable) == .manual
        )
    }

    @Test("Homebrew sources carry the exact upgrade command; manual carries none")
    func brewCommands() {
        #expect(InstallSource.homebrew(channel: .stable).brewUpgradeCommand == "brew upgrade --cask sharekeeper")
        #expect(InstallSource.homebrew(channel: .beta).brewUpgradeCommand == "brew upgrade --cask sharekeeper@beta")
        #expect(InstallSource.manual.brewUpgradeCommand == nil)
    }
}

struct UpdateSettingsStoreTests {
    @Test("Defaults are opt-in with no persisted history")
    func defaults() {
        let store = UpdateSettingsStore(defaults: UpdateFixtures.defaultsSuite())
        #expect(!store.automaticChecksEnabled)
        #expect(store.lastCheckDate == nil)
        #expect(store.lastStatusKind == nil)
    }

    @Test("Round-trips toggle, date, and status kind")
    func roundTrip() {
        let store = UpdateSettingsStore(defaults: UpdateFixtures.defaultsSuite())
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        store.automaticChecksEnabled = true
        store.lastCheckDate = date
        store.lastStatusKind = UpdateStatus.upToDateButCaskMayLag.persistedKey

        #expect(store.automaticChecksEnabled)
        #expect(abs((store.lastCheckDate ?? date).timeIntervalSince(date)) < 1)
        #expect(store.lastStatusKind == "upToDateButCaskMayLag")
    }
}

struct UpdateDialogPlanTests {
    private let release = ReleaseInfo(
        version: SemanticVersion("1.2.0")!,
        displayVersion: "v1.2.0",
        url: URL(string: "https://codeberg.org/bell/sharekeeper/releases/tag/v1.2.0")!,
        notes: "Faster remounts.",
        publishedAt: nil,
        sha256: String(repeating: "f", count: 32)
    )

    @Test("Homebrew installs get the exact copyable brew command")
    func homebrewMessaging() {
        let plan = UpdateDialog.plan(for: .available(release), installSource: .homebrew(channel: .stable), buildVersion: "1.1.0 (2)")
        #expect(plan.message.contains("brew upgrade --cask sharekeeper"))
        #expect(plan.primaryAction == .copyCommand)
    }

    @Test("Manual installs get a download action, not a brew command")
    func manualMessaging() {
        let plan = UpdateDialog.plan(for: .available(release), installSource: .manual, buildVersion: "1.1.0 (2)")
        #expect(plan.primaryAction == .download)
        #expect(!plan.message.contains("brew upgrade"))
        #expect(plan.message.contains(release.sha256!))
    }

    @Test("Failure statuses never advertise an update")
    func failureMessaging() {
        for status in [UpdateStatus.networkError, .sourceUnavailable, .upToDate] {
            let plan = UpdateDialog.plan(for: status, installSource: .manual, buildVersion: "1.1.0 (2)")
            #expect(plan.primaryAction == nil)
            #expect(!plan.title.lowercased().contains("update available"))
        }
    }

    @Test("Structured sections travel in the plan and suppress the raw excerpt line")
    func structuredSections() {
        let withSections = ReleaseInfo(
            version: SemanticVersion("1.2.0")!,
            displayVersion: "v1.2.0",
            url: URL(string: "https://codeberg.org/bell/sharekeeper/releases/tag/v1.2.0")!,
            notes: "raw unstructured excerpt",
            publishedAt: nil,
            sha256: nil,
            sections: [
                ReleaseNotesSection(heading: "Features", lines: ["Wake-aware remounts"]),
                ReleaseNotesSection(heading: "Fixes", lines: ["SMB error messaging"])
            ]
        )
        let plan = UpdateDialog.plan(for: .available(withSections), installSource: .manual, buildVersion: "1.1.0 (2)")
        #expect(plan.sections.map(\.heading) == ["Features", "Fixes"])
        #expect(!plan.message.contains("raw unstructured excerpt"))

        // Without sections the truncated excerpt remains the fallback.
        let withoutSections = ReleaseInfo(
            version: SemanticVersion("1.2.0")!,
            displayVersion: "v1.2.0",
            url: withSections.url,
            notes: "raw unstructured excerpt",
            publishedAt: nil,
            sha256: nil
        )
        let fallbackPlan = UpdateDialog.plan(for: .available(withoutSections), installSource: .manual, buildVersion: "1.1.0 (2)")
        #expect(fallbackPlan.sections.isEmpty)
        #expect(fallbackPlan.message.contains("raw unstructured excerpt"))
    }
}
