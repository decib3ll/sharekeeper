import Foundation

/// Build provenance injected into `Info.plist` by CI and surfaced in Settings → General.
nonisolated struct AppBuildMetadata: Equatable, Sendable {
    nonisolated enum Channel: String, CaseIterable, Equatable, Sendable {
        case stable
        case beta
        case development

        static func normalized(rawValue: String?) -> Channel {
            let normalized = rawValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            switch normalized {
            case "stable", "release":
                return .stable
            case "beta", "pre-release", "prerelease":
                return .beta
            case "development", "dev", "local":
                return .development
            default:
                return .development
            }
        }

        var displayName: String {
            switch self {
            case .stable:
                return String(localized: "Stable")
            case .beta:
                return String(localized: "Beta")
            case .development:
                return String(localized: "Development")
            }
        }
    }

    nonisolated static let repositoryURL = URL(string: "https://codeberg.org/bell/sharekeeper")

    let version: String
    let build: String
    let channel: Channel
    let commitSHA: String?
    let ref: String?
    let buildDate: String?

    static var current: AppBuildMetadata {
        current(bundle: .main)
    }

    static func current(bundle: Bundle) -> AppBuildMetadata {
        func string(forKey key: String) -> String? {
            guard let value = bundle.object(forInfoDictionaryKey: key) as? String else {
                return nil
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        return AppBuildMetadata(
            version: string(forKey: "CFBundleShortVersionString") ?? "1.0.0",
            build: string(forKey: "CFBundleVersion") ?? "1",
            channel: Channel.normalized(rawValue: string(forKey: "ShareKeeperChannel")),
            commitSHA: string(forKey: "ShareKeeperCommitSHA"),
            ref: string(forKey: "ShareKeeperRef"),
            buildDate: string(forKey: "ShareKeeperBuildDate")
        )
    }

    init(
        version: String,
        build: String,
        channel: Channel,
        commitSHA: String? = nil,
        ref: String? = nil,
        buildDate: String? = nil
    ) {
        self.version = version
        self.build = build
        self.channel = channel
        self.commitSHA = commitSHA?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.buildDate = buildDate?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    var appVersionText: String {
        "\(version) (\(build))"
    }

    var shortCommitHash: String? {
        guard let commitSHA else { return nil }
        return String(commitSHA.prefix(7))
    }

    var isTaggedRelease: Bool {
        guard let ref else { return false }
        return channel == .stable && ref.lowercased().hasPrefix("v")
    }

    /// Primary human-readable provenance shown next to the version.
    var provenanceText: String? {
        switch channel {
        case .stable:
            return isTaggedRelease ? ref : shortCommitHash.map { String(localized: "commit \($0)") }
        case .beta:
            var parts = [ref.map { String(localized: "source \($0)") }]
            if let shortCommitHash {
                parts.append(String(localized: "commit \(shortCommitHash)"))
            }
            let value = parts.compactMap { $0 }.joined(separator: " · ")
            return value.isEmpty ? nil : value
        case .development:
            return shortCommitHash.map { String(localized: "commit \($0)") }
        }
    }

    var aboutDetailText: String {
        var lines = ["ShareKeeper \(appVersionText)"]
        if let provenanceText {
            lines.append(provenanceText)
        }
        if let buildDate {
            lines.append(String(localized: "Built \(buildDate)"))
        }
        return lines.joined(separator: " · ")
    }

    /// Link destination for the channel/source row.
    var provenanceURL: URL? {
        if isTaggedRelease, let ref, let repositoryURL = Self.repositoryURL {
            return repositoryURL
                .appendingPathComponent("releases/tag", isDirectory: true)
                .appendingPathComponent(ref)
        }
        if let commitSHA, let repositoryURL = Self.repositoryURL {
            return repositoryURL
                .appendingPathComponent("commit", isDirectory: true)
                .appendingPathComponent(commitSHA)
        }
        if let ref, let repositoryURL = Self.repositoryURL {
            return repositoryURL
                .appendingPathComponent("src/branch", isDirectory: true)
                .appendingPathComponent(ref)
        }
        return Self.repositoryURL
    }

    var provenanceLinkTitle: String {
        switch channel {
        case .stable:
            return ref ?? shortCommitHash ?? "repository"
        case .beta:
            if let ref, let shortCommitHash {
                return "\(ref) · \(shortCommitHash)"
            }
            return ref ?? shortCommitHash ?? "repository"
        case .development:
            return shortCommitHash ?? "development build"
        }
    }
}

private nonisolated extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
