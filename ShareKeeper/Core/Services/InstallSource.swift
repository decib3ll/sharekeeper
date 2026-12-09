import Foundation

/// How this running copy of ShareKeeper was installed. Drives the update messaging: a Homebrew
/// install is upgraded with `brew upgrade --cask …`, a manual install downloads a new zip.
nonisolated enum InstallSource: Equatable, Sendable {
    nonisolated enum CaskChannel: String, Equatable, Sendable {
        case stable
        case beta

        var caskName: String {
            switch self {
            case .stable: return "sharekeeper"
            case .beta: return "sharekeeper@beta"
            }
        }
    }

    case homebrew(channel: CaskChannel)
    case manual

    /// Exact command to show (and copy) for a Homebrew install. Never executed by the app.
    var brewUpgradeCommand: String? {
        switch self {
        case let .homebrew(channel):
            return "brew upgrade --cask \(channel.caskName)"
        case .manual:
            return nil
        }
    }

    var isHomebrew: Bool {
        if case .homebrew = self { return true }
        return false
    }
}

/// Detects the install source by stat-ing Homebrew's Caskroom receipts. Read-only (`fileExists`
/// is a `stat` under the hood) and cheap, so the app computes it once per launch and injects
/// the value; tests inject a stub probe.
nonisolated struct InstallSourceDetector: Sendable {
    /// All Caskroom roots Homebrew uses on Apple Silicon and Intel.
    static let caskroomRoots = [
        "/opt/homebrew/Caskroom",
        "/usr/local/Caskroom"
    ]

    static let stableCaskDirectories = Self.caskroomRoots.map { "\($0)/sharekeeper" }
    static let betaCaskDirectories = Self.caskroomRoots.map { "\($0)/sharekeeper@beta" }

    private let fileExists: @Sendable (String) -> Bool

    init(fileExists: (@Sendable (String) -> Bool)? = nil) {
        if let fileExists {
            self.fileExists = fileExists
        } else {
            self.fileExists = { path in
                FileManager.default.fileExists(atPath: path)
            }
        }
    }

    /// Prefers the cask matching the build's own channel: a beta build installed via
    /// `sharekeeper@beta` is reported as a Homebrew beta install even if a stale stable
    /// receipt also exists on disk.
    func detect(forChannel channel: AppBuildMetadata.Channel) -> InstallSource {
        let preferred: [String]
        let other: [String]
        switch channel {
        case .beta:
            preferred = Self.betaCaskDirectories
            other = Self.stableCaskDirectories
        case .stable, .development:
            preferred = Self.stableCaskDirectories
            other = Self.betaCaskDirectories
        }

        if preferred.contains(where: fileExists) {
            return .homebrew(channel: preferred == Self.betaCaskDirectories ? .beta : .stable)
        }
        if other.contains(where: fileExists) {
            return .homebrew(channel: other == Self.betaCaskDirectories ? .beta : .stable)
        }
        return .manual
    }
}
