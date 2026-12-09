import Foundation
import os

/// Checks the canonical Codeberg repository (GitHub mirror as fallback) for a newer stable
/// release, or the OpenArtifact beta channel for a newer rolling build.
///
/// Design notes:
/// - All endpoints are hardcoded constants on allow-listed HTTPS hosts; URLs found inside
///   responses are only kept as the final user-clicked link, and only after host validation.
/// - Payloads are decoded into small DTOs, reduced to an `UpdateStatus`, then dropped; no
///   release list is retained between checks.
/// - Every fetch is bounded by `requestTimeoutSeconds`, with an overall budget so a slow
///   primary source cannot make the fallback push the total past ~5s.
actor UpdateService {
    // MARK: - Endpoints (hardcoded; HTTPS only)

    nonisolated static let codebergReleasesURL = URL(string: "https://codeberg.org/api/v1/repos/bell/sharekeeper/releases")!
    nonisolated static let githubLatestReleaseURL = URL(string: "https://api.github.com/repos/decib3ll/sharekeeper/releases/latest")!
    /// Static manifest published next to the beta zip by `.github/workflows/beta.yml`.
    nonisolated static let betaManifestURL = URL(string: "https://artifacts.quantumdev.org/repos/raw/forgejo-public/sharekeeper/beta/latest-beta.json")!

    nonisolated static let allowedHosts: Set<String> = [
        "codeberg.org",
        "github.com",
        "api.github.com",
        "artifacts.quantumdev.org"
    ]

    // MARK: - Timing policy

    static let requestTimeoutSeconds: TimeInterval = 4.0
    /// Whole-check budget, including the fallback source.
    static let totalBudgetSeconds: TimeInterval = 5.0
    static let automaticCheckInterval: TimeInterval = 24 * 60 * 60
    static let launchDelaySeconds: TimeInterval = 10
    /// Cadence at which the scheduler task wakes to re-evaluate the 24h gate; it performs no
    /// work (and no requests) unless the gate says a daily check is due.
    static let heartbeatSeconds: TimeInterval = 5 * 60

    /// Pure 24h gate: deterministic and clock-injectable for tests.
    nonisolated static func automaticCheckIsDue(
        now: Date,
        lastCheckDate: Date?,
        interval: TimeInterval = automaticCheckInterval
    ) -> Bool {
        guard let lastCheckDate else { return true }
        return now.timeIntervalSince(lastCheckDate) >= interval
    }

    // MARK: - Wire DTOs (decode only what is needed)

    /// Shared shape of Gitea/Forgejo (`codeberg.org/api/v1`) and GitHub release objects.
    nonisolated struct ReleaseDTO: Decodable {
        let tagName: String?
        let htmlURL: String?
        let body: String?
        let prerelease: Bool?
        let draft: Bool?
        let publishedAt: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case body
            case prerelease
            case draft
            case publishedAt = "published_at"
        }
    }

    nonisolated struct BetaManifestDTO: Decodable {
        let version: String?
        let commitSHA: String?
        let buildDate: String?
        let url: String?
        let sha256: String?
    }

    private enum Fetched<Value> {
        case value(Value)
        case networkError
        case unavailable

        var isNetworkError: Bool {
            if case .networkError = self { return true }
            return false
        }
    }

    // MARK: - Dependencies

    private let metadata: AppBuildMetadata
    private let installSource: InstallSource
    private let transport: any UpdateTransport
    private let settings: UpdateSettingsStore
    private let now: @Sendable () -> Date
    private let requestTimeoutSeconds: TimeInterval

    init(
        metadata: AppBuildMetadata = .current,
        installSource: InstallSource = .manual,
        transport: any UpdateTransport = URLSessionUpdateTransport(),
        settings: UpdateSettingsStore = UpdateSettingsStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        requestTimeoutSeconds: TimeInterval = 4.0
    ) {
        self.metadata = metadata
        self.installSource = installSource
        self.transport = transport
        self.settings = settings
        self.now = now
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    /// Current launch context surfaced to the UI (install source drives the action messaging).
    nonisolated var context: (channel: AppBuildMetadata.Channel, installSource: InstallSource) {
        (metadata.channel, installSource)
    }

    // MARK: - Check

    func check(explicit: Bool) async -> UpdateStatus {
        let status = await performCheck()
        settings.lastCheckDate = now()
        settings.lastStatusKind = status.persistedKey
        switch status {
        case let .available(release):
            AppLog.updates.notice("Update check (\(explicit ? "explicit" : "automatic", privacy: .public)) found \(release.displayVersion, privacy: .public).")
        case .networkError:
            AppLog.updates.warning("Update check (\(explicit ? "explicit" : "automatic", privacy: .public)) failed: network unavailable.")
        case .sourceUnavailable:
            AppLog.updates.warning("Update check (\(explicit ? "explicit" : "automatic", privacy: .public)) failed: no source returned usable data.")
        default:
            AppLog.updates.debug("Update check (\(explicit ? "explicit" : "automatic", privacy: .public)) reported no update.")
        }
        return status
    }

    private func performCheck() async -> UpdateStatus {
        switch metadata.channel {
        case .beta:
            return await checkBeta()
        case .stable, .development:
            return await checkStable()
        }
    }

    // MARK: - Stable channel

    private func checkStable() async -> UpdateStatus {
        let budgetDeadline = now().addingTimeInterval(Self.totalBudgetSeconds)

        let codeberg = await fetchCodebergReleases(remainingBefore: budgetDeadline)
        switch codeberg {
        case .value(let releases):
            let candidates = releases
                .filter { $0.draft != true && $0.prerelease != true }
                .compactMap { releaseInfo(from: $0) }
            if let newest = candidates.max(by: { $0.version < $1.version }) {
                return evaluateAgainstCurrent(newest)
            }
            // A well-formed but empty/unusable list is a source problem: try the mirror.
        case .networkError, .unavailable:
            break
        }

        let github = await fetchGithubLatest(remainingBefore: budgetDeadline)
        switch github {
        case .value(let release):
            if let info = releaseInfo(from: release) {
                return evaluateAgainstCurrent(info)
            }
            return classifyFailure(primaryNetworkError: codeberg.isNetworkError, secondaryNetworkError: false)
        case .networkError, .unavailable:
            return classifyFailure(
                primaryNetworkError: codeberg.isNetworkError,
                secondaryNetworkError: github.isNetworkError
            )
        }
    }

    private func fetchCodebergReleases(remainingBefore deadline: Date) async -> Fetched<[ReleaseDTO]> {
        let outcome = await transport.get(Self.codebergReleasesURL, timeoutSeconds: remainingTimeout(before: deadline))
        switch outcome {
        case .networkFailure:
            return .networkError
        case .httpError:
            return .unavailable
        case .success(let data):
            guard let releases = try? JSONDecoder().decode([ReleaseDTO].self, from: data) else {
                AppLog.updates.warning("Could not decode the Codeberg releases payload.")
                return .unavailable
            }
            return .value(releases)
        }
    }

    private func fetchGithubLatest(remainingBefore deadline: Date) async -> Fetched<ReleaseDTO> {
        let outcome = await transport.get(Self.githubLatestReleaseURL, timeoutSeconds: remainingTimeout(before: deadline))
        switch outcome {
        case .networkFailure:
            return .networkError
        case .httpError:
            return .unavailable
        case .success(let data):
            guard let release = try? JSONDecoder().decode(ReleaseDTO.self, from: data) else {
                AppLog.updates.warning("Could not decode the GitHub release payload.")
                return .unavailable
            }
            return .value(release)
        }
    }

    private func releaseInfo(from release: ReleaseDTO) -> ReleaseInfo? {
        guard
            let version = SemanticVersion(release.tagName ?? ""),
            let url = validatedURL(release.htmlURL)
        else {
            return nil
        }
        return ReleaseInfo(
            version: version,
            displayVersion: (release.tagName ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            url: url,
            notes: release.body,
            publishedAt: Self.parseDate(release.publishedAt),
            sha256: Self.zipSHA256(in: release.body),
            sections: ReleaseNotesParser.parse(release.body)
        )
    }

    private func classifyFailure(
        primaryNetworkError: Bool,
        secondaryNetworkError: Bool
    ) -> UpdateStatus {
        primaryNetworkError || secondaryNetworkError ? .networkError : .sourceUnavailable
    }

    // MARK: - Beta channel

    private func checkBeta() async -> UpdateStatus {
        let fetched: Fetched<BetaManifestDTO>
        let outcome = await transport.get(Self.betaManifestURL, timeoutSeconds: requestTimeoutSeconds)
        switch outcome {
        case .networkFailure:
            return .networkError
        case .httpError:
            return .sourceUnavailable
        case .success(let data):
            guard let manifest = try? JSONDecoder().decode(BetaManifestDTO.self, from: data),
                  manifest.version != nil || manifest.commitSHA != nil else {
                AppLog.updates.warning("Could not decode the beta manifest payload.")
                return .sourceUnavailable
            }
            fetched = .value(manifest)
        }

        guard case .value(let manifest) = fetched,
              let versionString = manifest.version, !versionString.isEmpty else {
            return .sourceUnavailable
        }

        let manifestVersion = SemanticVersion(versionString) ?? SemanticVersion(major: 0)
        let manifestCommit = manifest.commitSHA?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfBlank
        let manifestBuildDate = Self.parseDate(manifest.buildDate)
        let currentBuildDate = Self.parseDate(metadata.buildDate)
        let currentVersion = SemanticVersion(metadata.version)

        // Comparison order: commitSHA first, then buildDate, then version. A differing commit
        // SHA alone does not prove "newer", so it only gates out the equal case; date and
        // version (CI run numbers make beta versions lexically monotonic) decide the rest.
        var isNewer = false
        if let manifestCommit, let currentCommit = metadata.commitSHA?.nilIfBlank {
            if manifestCommit.lowercased() != currentCommit.lowercased() {
                if let manifestBuildDate, let currentBuildDate {
                    isNewer = manifestBuildDate > currentBuildDate
                } else if let currentVersion {
                    isNewer = manifestVersion > currentVersion
                }
            }
        } else if let currentVersion {
            isNewer = manifestVersion > currentVersion
        } else if let manifestBuildDate, let currentBuildDate {
            isNewer = manifestBuildDate > currentBuildDate
        }

        guard isNewer else {
            return upToDateOrCaskLag()
        }

        // `url` comes from our own CI manifest on an allow-listed host; refuse others.
        guard let url = validatedURL(manifest.url) else {
            return .sourceUnavailable
        }

        var notesParts: [String] = []
        if let manifestCommit {
            notesParts.append(String(localized: "Build from commit \(String(manifestCommit.prefix(12)))"))
        }
        if let manifestBuildDate {
            notesParts.append(Self.betaBuildDateFormatter.string(from: manifestBuildDate))
        }
        let sha = manifest.sha256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        return .available(ReleaseInfo(
            version: manifestVersion,
            displayVersion: versionString,
            url: url,
            notes: notesParts.isEmpty ? nil : notesParts.joined(separator: " · "),
            publishedAt: manifestBuildDate,
            sha256: (sha?.count == 64 && sha?.allSatisfy(\.isHexDigit) == true) ? sha : nil
        ))
    }

    // MARK: - Shared helpers

    private func evaluateAgainstCurrent(_ release: ReleaseInfo) -> UpdateStatus {
        let current = SemanticVersion(metadata.version) ?? SemanticVersion(major: 0)
        guard release.version > current else {
            return upToDateOrCaskLag()
        }
        return .available(release)
    }

    private func upToDateOrCaskLag() -> UpdateStatus {
        installSource.isHomebrew ? .upToDateButCaskMayLag : .upToDate
    }

    private func remainingTimeout(before deadline: Date) -> TimeInterval {
        let remaining = deadline.timeIntervalSince(now())
        return min(requestTimeoutSeconds, max(0.5, remaining))
    }

    /// Accepts only https URLs on the hardcoded hosts; everything else is `nil`.
    private func validatedURL(_ string: String?) -> URL? {
        guard
            let string,
            let url = URL(string: string),
            url.scheme?.lowercased() == "https",
            let host = url.host?.lowercased(),
            Self.allowedHosts.contains(host)
        else {
            return nil
        }
        return url
    }

    private static func parseDate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    private static let betaBuildDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// Extracts the zip's SHA-256 from free-form release notes when present. Checks for the
    /// `sha  name.zip` checksums-file idiom first, then a lone 64-hex token.
    nonisolated static func zipSHA256(in notes: String?) -> String? {
        guard let notes, !notes.isEmpty else { return nil }
        if let withZip = firstMatch(of: #"([0-9a-fA-F]{64})\s+\S*\.zip"#, in: notes) {
            return withZip
        }
        let hexTokens = allMatches(of: #"(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])"#, in: notes)
        return hexTokens.count == 1 ? hexTokens[0] : nil
    }

    private nonisolated static func firstMatch(of pattern: String, in text: String) -> String? {
        allMatches(of: pattern, in: text).first
    }

    private nonisolated static func allMatches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let group = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
            guard let swiftRange = Range(group, in: text) else { return nil }
            return String(text[swiftRange])
        }
    }
}

private nonisolated extension String {
    var nilIfBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
