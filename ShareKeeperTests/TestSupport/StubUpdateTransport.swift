import Foundation
import os
@testable import ShareKeeper

/// Scripted transport for update-check tests. Records requested URLs (call order matters for
/// the Codeberg→GitHub fallback assertions) and replays canned outcomes. No sockets, no sleeps.
nonisolated final class StubUpdateTransport: UpdateTransport, @unchecked Sendable {
    private struct State: Sendable {
        var responses: [String: UpdateFetchOutcome] = [:]
        var requestedURLs: [URL] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init() {
        self.lock = OSAllocatedUnfairLock(initialState: State())
    }

    var requestedURLs: [URL] {
        lock.withLock { $0.requestedURLs }
    }

    func respond(_ outcome: UpdateFetchOutcome, to url: URL) {
        lock.withLock { $0.responses[url.absoluteString] = outcome }
    }

    func get(_ url: URL, timeoutSeconds: TimeInterval) async -> UpdateFetchOutcome {
        lock.withLock { state in
            state.requestedURLs.append(url)
            return state.responses[url.absoluteString] ?? .httpError(statusCode: 404)
        }
    }
}

enum UpdateFixtures {
    /// JSON-escapes free text for embedding in a hand-built JSON string literal.
    static func jsonEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Mirrors the live `codeberg.org/api/v1/repos/.../releases` shape (verified 2026-12-09):
    /// array of objects with `tag_name`, `html_url`, `body`, `draft`, `prerelease`, and a
    /// `published_at` with a numeric offset, plus fields the decoder must ignore. The default
    /// body mirrors the release workflow's notes template (changelog sections followed by
    /// Install/Requirements/Checksums boilerplate).
    static var changelogBody: String {
        """
        ShareKeeper 1.10.0

        ## Features
        - **Wake-aware** remounts with `RetryScheduler` backoff
        - Add `Copy Diagnostic Report` action

        ## Fixes
        - Improve SMB share handling and error messaging
        See the [release page](https://example.com/should-lose-url) for details

        ## Other Changes
        - Prepare 1.10.0 release

        ## Install

        ### Homebrew

        ```sh
        brew install --cask decib3ll/tap/sharekeeper
        ```

        ## Requirements

        - macOS 27.0 or later

        ## Checksums

        See `SHA256SUMS.txt` in the release assets.
        """
    }

    static func forgejoReleases(
        latestTag: String = "v1.10.0",
        olderTag: String = "v1.9.0",
        body: String? = nil
    ) -> Data {
        let escapedBody = jsonEscape(body ?? changelogBody)
        let payload = """
        [
          {
            "id": 1, "tag_name": "v2.0.0-beta.1", "name": "Beta",
            "html_url": "https://codeberg.org/bell/sharekeeper/releases/tag/v2.0.0-beta.1",
            "body": "beta notes", "draft": false, "prerelease": true,
            "published_at": "2026-12-08T10:00:00+01:00",
            "author": {"login": "bell"}, "assets": []
          },
          {
            "id": 2, "tag_name": "v9.9.9", "name": "Draft",
            "html_url": "https://codeberg.org/bell/sharekeeper/releases/tag/v9.9.9",
            "body": "should never surface", "draft": true, "prerelease": false,
            "published_at": "2026-12-09T10:00:00+01:00", "assets": []
          },
          {
            "id": 3, "tag_name": "\(latestTag)", "name": "ShareKeeper \(latestTag)",
            "target_commitish": "90c26e674c6aa892f2a7bceaba8bf3aa49e99305",
            "html_url": "https://codeberg.org/bell/sharekeeper/releases/tag/\(latestTag)",
            "body": "\(escapedBody)",
            "draft": false, "prerelease": false,
            "published_at": "2026-12-07T06:57:18+01:00",
            "created_at": "2026-12-07T06:57:18+01:00",
            "tarball_url": "https://codeberg.org/bell/sharekeeper/archive/\(latestTag).tar.gz",
            "author": {"login": "bell", "avatar_url": "https://codeberg.org/avatars/x"},
            "assets": [
              {"id": 10, "name": "SHA256SUMS.txt", "browser_download_url": "https://codeberg.org/bell/sharekeeper/releases/download/\(latestTag)/SHA256SUMS.txt"}
            ]
          },
          {
            "id": 4, "tag_name": "\(olderTag)", "name": "Older",
            "html_url": "https://codeberg.org/bell/sharekeeper/releases/tag/\(olderTag)",
            "body": "older", "draft": false, "prerelease": false,
            "published_at": "2026-11-20T06:57:18+01:00", "assets": []
          }
        ]
        """
        return Data(payload.utf8)
    }

    /// Mirrors `api.github.com/repos/.../releases/latest` (single object, superset fields).
    static let githubLatestRelease = Data("""
    {
      "url": "https://api.github.com/repos/decib3ll/sharekeeper/releases/470066791",
      "html_url": "https://github.com/decib3ll/sharekeeper/releases/tag/v1.5.0",
      "id": 470066791,
      "tag_name": "v1.5.0",
      "name": "ShareKeeper 1.5.0",
      "body": "Mirror copy.",
      "draft": false,
      "prerelease": false,
      "published_at": "2026-12-01T03:04:05Z",
      "author": {"login": "github-actions[bot]"},
      "assets": []
    }
    """.utf8)

    static let betaManifest = Data("""
    {
      "version": "1.2.0-beta.14",
      "commitSHA": "aabbccddeeff00112233445566778899aabbccdd",
      "buildDate": "2026-12-08T22:30:00Z",
      "url": "https://artifacts.quantumdev.org/repos/raw/forgejo-public/sharekeeper/beta/ShareKeeper-1.2.0-beta.14.zip",
      "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    }
    """.utf8)

    static func betaManifest(
        commitSHA: String,
        version: String = "1.2.0-beta.15",
        buildDate: String = "2026-12-09T00:00:00Z"
    ) -> Data {
        Data("""
        {
          "version": "\(version)",
          "commitSHA": "\(commitSHA)",
          "buildDate": "\(buildDate)",
          "url": "https://artifacts.quantumdev.org/repos/raw/forgejo-public/sharekeeper/beta/ShareKeeper-\(version).zip",
          "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        }
        """.utf8)
    }

    static let malformed = Data("<html>502 Bad Gateway</html>".utf8)
    static let emptyArray = Data("[]".utf8)

    static func defaultsSuite() -> UserDefaults {
        UserDefaults(suiteName: "ShareKeeperTests.\(UUID().uuidString)")!
    }
}
