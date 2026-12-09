import Foundation
import os

/// Outcome of a single bounded HTTP GET, classified so callers can distinguish "offline" from
/// "server answered badly" without leaking `URLSession` types across actor boundaries.
nonisolated enum UpdateFetchOutcome: Equatable, Sendable {
    case success(Data)
    /// The server responded with a non-2xx status.
    case httpError(statusCode: Int)
    /// Connection failure, DNS failure, or timeout.
    case networkFailure
}

/// Minimal GET-only transport seam so `UpdateService` can be tested with a stub.
nonisolated protocol UpdateTransport: Sendable {
    func get(_ url: URL, timeoutSeconds: TimeInterval) async -> UpdateFetchOutcome
}

/// Production transport: anonymous HTTPS GETs through an ephemeral-style session with no
/// cookies, no credential storage, and no identifiers beyond a generic user agent. Every call
/// is double-bounded by `URLRequest.timeoutInterval` and an `AsyncTimeout` backstop because
/// URLSession cannot be relied on to abandon a wedged connection cooperatively.
nonisolated final class URLSessionUpdateTransport: UpdateTransport, @unchecked Sendable {
    /// Shared session: `URLSession` is documented thread-safe. Configuration keeps no
    /// state between launches and sends no cookies or credentials.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    private let userAgent: String

    init(userAgent: String = "ShareKeeper") {
        self.userAgent = userAgent
    }

    func get(_ url: URL, timeoutSeconds: TimeInterval) async -> UpdateFetchOutcome {
        // Defense in depth: endpoints are hardcoded HTTPS constants, but the transport must
        // refuse anything else regardless of caller.
        guard url.scheme?.lowercased() == "https", url.host != nil else {
            AppLog.updates.error("Refused non-HTTPS update request (public=\(url.host ?? "none", privacy: .public))")
            return .networkFailure
        }

        let request: URLRequest = {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = timeoutSeconds
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            return request
        }()

        return await AsyncTimeout.run(
            seconds: timeoutSeconds + 1.0,
            fallback: .networkFailure
        ) {
            do {
                let (data, response) = try await URLSessionUpdateTransport.session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    AppLog.updates.warning("Update fetch returned a non-HTTP response.")
                    return .networkFailure
                }
                guard (200..<300).contains(http.statusCode) else {
                    AppLog.updates.warning("Update fetch failed with HTTP \(http.statusCode, privacy: .public).")
                    return .httpError(statusCode: http.statusCode)
                }
                return .success(data)
            } catch {
                AppLog.updates.debug("Update fetch transport error (public=\(String(describing: type(of: error)), privacy: .public)).")
                return .networkFailure
            }
        }
    }
}
