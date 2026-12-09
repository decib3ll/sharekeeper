import Foundation
import Testing
@testable import ShareKeeper

private func v(_ text: String) -> SemanticVersion {
    guard let version = SemanticVersion(text) else {
        Issue.record("Expected \(text) to parse as a semantic version")
        return SemanticVersion(major: -1)
    }
    return version
}

struct SemanticVersionTests {
    @Test("Numeric components compare numerically, not lexically")
    func numericOrdering() {
        #expect(v("1.10.0") > v("1.9.0"))
        #expect(v("1.2.10") > v("1.2.9"))
        #expect(v("2.0.0") > v("1.99.99"))
        #expect(v("0.0.0") < v("0.0.1"))
    }

    @Test("Missing minor/patch components default to zero")
    func partialVersions() {
        #expect(v("1") == v("1.0.0"))
        #expect(v("1.2") == v("1.2.0"))
        #expect(v("1.2") < v("1.2.1"))
    }

    @Test("Leading v-tags parse identically")
    func tagPrefix() {
        #expect(v("v1.10.0") == v("1.10.0"))
        #expect(v("V1.2.3-beta.4") == v("1.2.3-beta.4"))
    }

    @Test("Prereleases rank below their final release, numerically among themselves")
    func prereleaseOrdering() {
        #expect(v("1.2.0-beta.1") < v("1.2.0"))
        #expect(v("1.2.0-beta.2") < v("1.2.0-beta.10"))
        #expect(v("1.2.0-alpha") < v("1.2.0-beta"))
        #expect(v("1.2.0-beta.14") > v("1.2.0-beta.13"))
        // Core version still wins over prerelease suffixes.
        #expect(v("2.0.0-beta.1") > v("1.99.99"))
        #expect(v("1.2.1-beta") > v("1.2.0"))
        #expect(v("1.2.0") > v("1.2.0-beta.99"))
    }

    @Test("Build metadata is ignored for precedence")
    func buildMetadata() {
        #expect(v("1.2.3+build.9") == v("1.2.3"))
        #expect(v("1.2.3-beta.1+build") == v("1.2.3-beta.1"))
    }

    @Test("Invalid version strings fail to parse instead of comparing as text")
    func invalidInput() {
        #expect(SemanticVersion("") == nil)
        #expect(SemanticVersion("latest") == nil)
        #expect(SemanticVersion("1.2.x") == nil)
        #expect(SemanticVersion("1.2.3.4") == nil)
        #expect(SemanticVersion("v") == nil)
        #expect(SemanticVersion("1.2-") == nil)
        #expect(SemanticVersion("01.2.3") != nil) // numeric with a leading zero still parses
    }

    @Test("Sorting a mixed list is total")
    func sorting() {
        let versions = ["1.9.0", "1.10.0", "1.2.0-beta.2", "1.2.0", "1.2.0-beta.10", "0.9.9"]
            .compactMap(SemanticVersion.init)
        let sorted = versions.sorted()
        #expect(sorted.map(\.description) == [
            "0.9.9",
            "1.2.0-beta.2",
            "1.2.0-beta.10",
            "1.2.0",
            "1.9.0",
            "1.10.0"
        ])
    }

    @Test("Description round-trips parsed versions")
    func roundTrip() {
        for text in ["1.2.3", "0.0.1", "1.2.0-beta.14", "10.20.30-alpha.1.2"] {
            let version = SemanticVersion(text)
            #expect(version.map(\.description) == text)
        }
    }
}
