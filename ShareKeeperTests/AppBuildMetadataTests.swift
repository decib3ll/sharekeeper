import Foundation
import Testing
@testable import ShareKeeper

struct AppBuildMetadataTests {
    @Test func stableTaggedBuildLinksToCodebergRelease() {
        let metadata = AppBuildMetadata(
            version: "1.2.3",
            build: "18",
            channel: .stable,
            commitSHA: "0123456789abcdef0123456789abcdef01234567",
            ref: "v1.2.3",
            buildDate: "2026-12-08T12:00:00Z"
        )

        #expect(metadata.channel.displayName == "Stable")
        #expect(metadata.isTaggedRelease)
        #expect(metadata.provenanceText == "v1.2.3")
        #expect(metadata.provenanceLinkTitle == "v1.2.3")
        #expect(
            metadata.provenanceURL?.absoluteString
                == "https://codeberg.org/bell/sharekeeper/releases/tag/v1.2.3"
        )
        #expect(metadata.aboutDetailText.contains("ShareKeeper 1.2.3 (18)"))
        #expect(metadata.aboutDetailText.contains("Built 2026-12-08T12:00:00Z"))
    }

    @Test func betaBuildShowsBranchAndShortCommitProvenance() {
        let metadata = AppBuildMetadata(
            version: "1.3.0",
            build: "42",
            channel: .beta,
            commitSHA: "abcdef1234567890",
            ref: "main"
        )

        #expect(metadata.channel.displayName == "Beta")
        #expect(metadata.shortCommitHash == "abcdef1")
        #expect(metadata.provenanceText == "source main · commit abcdef1")
        #expect(metadata.provenanceLinkTitle == "main · abcdef1")
        #expect(
            metadata.provenanceURL?.absoluteString
                == "https://codeberg.org/bell/sharekeeper/commit/abcdef1234567890"
        )
        #expect(!metadata.isTaggedRelease)
    }

    @Test func developmentBuildWithoutCIProvenanceRemainsIdentifiable() {
        let metadata = AppBuildMetadata(
            version: "1.0.0",
            build: "1",
            channel: .development
        )

        #expect(metadata.channel.displayName == "Development")
        #expect(metadata.provenanceText == nil)
        #expect(metadata.provenanceURL == AppBuildMetadata.repositoryURL)
        #expect(metadata.aboutDetailText == "ShareKeeper 1.0.0 (1)")
    }

    @Test func testBundleDefaultsToDevelopmentProvenance() {
        let metadata = AppBuildMetadata.current(bundle: .main)
        #expect(!metadata.version.isEmpty)
        #expect(metadata.channel == .development)
    }

    @Test func channelAliasesNormalize() {
        #expect(AppBuildMetadata.Channel.normalized(rawValue: "RELEASE") == .stable)
        #expect(AppBuildMetadata.Channel.normalized(rawValue: "pre-release") == .beta)
        #expect(AppBuildMetadata.Channel.normalized(rawValue: "local") == .development)
        #expect(AppBuildMetadata.Channel.normalized(rawValue: "unexpected") == .development)
        #expect(AppBuildMetadata.Channel.normalized(rawValue: nil) == .development)
    }
}
