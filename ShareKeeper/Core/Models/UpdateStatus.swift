import Foundation

/// One parsed changelog section from release notes (e.g. "Features" plus its bullets).
/// Display-only: the heading and lines are untrusted text from the hosting service and are
/// never rendered as markup, used to build URLs, or retained past the update dialog.
nonisolated struct ReleaseNotesSection: Equatable, Sendable {
    let heading: String
    let lines: [String]
}

/// A newer ShareKeeper build the user could install.
///
/// `notes` is the first excerpt of release-notes text from the hosting service. It is
/// untrusted display data: it is never rendered as attributed/markup content, never used to
/// build URLs, and dropped once the check completes unless surfaced in the update dialog.
nonisolated struct ReleaseInfo: Equatable, Sendable {
    let version: SemanticVersion
    /// Version exactly as the release source wrote it (e.g. `1.2.0` or `1.2.0-beta.14`).
    let displayVersion: String
    /// Canonical release page or artifact URL. Always an allow-listed HTTPS host.
    let url: URL
    /// Truncated release notes for display only.
    let notes: String?
    let publishedAt: Date?
    /// SHA-256 of the app zip when the release source advertises one.
    let sha256: String?
    /// Structured changelog sections when the notes use the release template headings;
    /// empty otherwise, in which case `notes` is the display fallback.
    let sections: [ReleaseNotesSection]

    static let notesCharacterLimit = 300

    init(
        version: SemanticVersion,
        displayVersion: String,
        url: URL,
        notes: String?,
        publishedAt: Date?,
        sha256: String?,
        sections: [ReleaseNotesSection] = []
    ) {
        self.version = version
        self.displayVersion = displayVersion
        self.url = url
        self.notes = notes.flatMap { raw in
            let excerpt = Self.truncate(raw)
            return excerpt.isEmpty ? nil : excerpt
        }
        self.publishedAt = publishedAt
        self.sha256 = sha256
        self.sections = sections
    }

    static func truncate(_ text: String) -> String {
        let folded = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard folded.count > notesCharacterLimit else { return folded }
        return String(folded.prefix(notesCharacterLimit)) + "…"
    }
}

/// Outcome of one update check. Value-semantic and `Sendable` so the engine actor can hand it
/// to `@MainActor` UI without shared mutable state.
nonisolated enum UpdateStatus: Equatable, Sendable {
    /// Installed version is at or ahead of every known release.
    case upToDate
    /// A newer release exists.
    case available(ReleaseInfo)
    /// Installed version matches the newest tag, but the Homebrew cask is published in a
    /// separate pipeline and may not have caught up yet.
    case upToDateButCaskMayLag
    /// The request failed for network reasons (offline, DNS, timeout).
    case networkError
    /// The network worked but no update source returned usable data (HTTP error, bad payload).
    case sourceUnavailable

    /// Stable identifier persisted in `UserDefaults`; never stores payload contents.
    var persistedKey: String {
        switch self {
        case .upToDate:
            return "upToDate"
        case .available:
            return "available"
        case .upToDateButCaskMayLag:
            return "upToDateButCaskMayLag"
        case .networkError:
            return "networkError"
        case .sourceUnavailable:
            return "sourceUnavailable"
        }
    }

    init?(persistedKey: String) {
        switch persistedKey {
        case "upToDate":
            self = .upToDate
        case "available":
            // The payload is intentionally not persisted; only its kind is.
            return nil
        case "upToDateButCaskMayLag":
            self = .upToDateButCaskMayLag
        case "networkError":
            self = .networkError
        case "sourceUnavailable":
            self = .sourceUnavailable
        default:
            return nil
        }
    }
}
