import Foundation
import Testing
@testable import ShareKeeper

struct ReleaseNotesParserTests {
    @Test("Changelog headings are kept in document order; boilerplate is dropped")
    func knownSections() {
        let sections = ReleaseNotesParser.parse(UpdateFixtures.changelogBody)
        #expect(sections.map(\.heading) == ["Features", "Fixes", "Other Changes"])
    }

    @Test("Markdown noise is flattened to plain text")
    func flattening() {
        let sections = ReleaseNotesParser.parse(UpdateFixtures.changelogBody)
        let features = sections[0]
        #expect(features.lines[0] == "Wake-aware remounts with RetryScheduler backoff")
        let fixes = sections[1]
        #expect(fixes.lines.contains("See the release page for details"))
        // No asterisks, backticks, or URLs survive.
        for section in sections {
            for line in section.lines {
                #expect(!line.contains("**"))
                #expect(!line.contains("`"))
                #expect(!line.contains("http"))
            }
        }
    }

    @Test("Code-fenced blocks (install snippets) are skipped entirely")
    func codeFences() {
        let sections = ReleaseNotesParser.parse(UpdateFixtures.changelogBody)
        #expect(sections.flatMap(\.lines).allSatisfy { !$0.contains("brew install") })
    }

    @Test("Only allow-listed headings surface")
    func headingAllowList() {
        let body = """
        ## Security
        - CVE fix

        ## Install
        - brew
        """
        #expect(ReleaseNotesParser.parse(body).isEmpty)
    }

    @Test("Bodies without headings or empty bodies produce no sections")
    func unstructured() {
        #expect(ReleaseNotesParser.parse(nil).isEmpty)
        #expect(ReleaseNotesParser.parse("").isEmpty)
        #expect(ReleaseNotesParser.parse("Just a sentence with no headings.").isEmpty)
    }

    @Test("Section, line, and per-line caps bound retained data")
    func caps() {
        var body = ""
        for section in 1...8 {
            body += "## Fixes\n"
            for line in 1...12 {
                body += "- line \(section).\(line)\n"
            }
        }
        let sections = ReleaseNotesParser.parse(body)
        #expect(sections.count == ReleaseNotesParser.maximumSections)
        #expect(sections.allSatisfy { $0.lines.count <= ReleaseNotesParser.maximumLinesPerSection })

        let longLine = "## Features\n- " + String(repeating: "x", count: 500)
        #expect(ReleaseNotesParser.parse(longLine)[0].lines[0].count == ReleaseNotesParser.maximumLineLength)
    }
}
