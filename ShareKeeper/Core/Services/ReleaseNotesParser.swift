import Foundation

/// Extracts the changelog sections from release-note bodies produced by the ShareKeeper
/// release workflow (`## Features`, `## Fixes`, `## Other Changes`, followed by the
/// Install/Requirements/Checksums boilerplate we deliberately ignore).
///
/// Everything here is untrusted display text from the hosting service: the parser flattens
/// Markdown to plain lines, caps the payload it keeps, and never emits URLs or markup.
nonisolated enum ReleaseNotesParser {
    /// Section headings treated as changelog (case-insensitive).
    static let changelogHeadings: Set<String> = [
        "features", "fixes", "bug fixes", "improvements", "changes", "other changes"
    ]

    static let maximumSections = 4
    static let maximumLinesPerSection = 8
    static let maximumLineLength = 160

    static func parse(_ body: String?) -> [ReleaseNotesSection] {
        guard let body, !body.isEmpty else { return [] }

        var sections: [ReleaseNotesSection] = []
        var currentHeading: String?
        var currentLines: [String] = []
        var insideCodeFence = false

        func closeSection() {
            guard let heading = currentHeading, !currentLines.isEmpty else { return }
            sections.append(ReleaseNotesSection(heading: heading, lines: currentLines))
            currentLines = []
        }

        for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            // Skip fenced blocks entirely (install snippets, checksums).
            if line.hasPrefix("```") {
                insideCodeFence.toggle()
                continue
            }
            if insideCodeFence { continue }

            if line.hasPrefix("##") {
                closeSection()
                let heading = clean(line.trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
                currentHeading = heading.isEmpty ? nil : heading
                continue
            }

            guard currentHeading != nil, !line.isEmpty else { continue }

            let cleaned = clean(line)
            guard !cleaned.isEmpty else { continue }
            currentLines.append(String(cleaned.prefix(maximumLineLength)))
        }
        closeSection()

        return sections
            .filter { changelogHeadings.contains($0.heading.lowercased()) }
            .prefix(maximumSections)
            .map { section in
                ReleaseNotesSection(heading: section.heading, lines: Array(section.lines.prefix(maximumLinesPerSection)))
            }
    }

    /// Flattens the Markdown constructs that appear in changelog bodies to plain text.
    private static func clean(_ line: String) -> String {
        var text = line
        // Drop list markers and blockquote prefixes.
        for prefix in ["- ", "* ", "+ ", "> "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        text = text.trimmingCharacters(in: .whitespaces)
        // Emphasis/code spans: keep the inner word.
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "`", with: "")
        // Links: keep the label, discard the URL.
        text = replacingLinksWithLabels(in: text)
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func replacingLinksWithLabels(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)"#) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }
}
