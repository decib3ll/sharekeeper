import Foundation

/// Central secret-safe redactor used by event history persistence, diagnostic reports,
/// and exported history so credentials and secret-shaped tokens are never exposed.
nonisolated enum DiagnosticRedactor {
    private static let redactedPlaceholder = "[REDACTED]"

    // Matches `scheme://userinfo@host` or `//userinfo@host` and strips `userinfo@`.
    private static let urlUserinfoRegex = try? NSRegularExpression(
        pattern: #"(?i)([a-z][a-z0-9+.-]*://|(?<![:\w])//)([^/\s@]+)@"#
    )

    // Matches bare `user:password@host` segments without requiring a URL scheme.
    private static let bareUserPassHostRegex = try? NSRegularExpression(
        pattern: #"(?<![\w/.:])([^\s/:@]+):([^\s/@]+)@(?=[A-Za-z0-9\[])"#
    )

    // Matches `Authorization: Bearer <token>` / `Authorization: Basic <blob>` / `Authorization=...`.
    private static let authorizationHeaderRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(authorization\s*[:=]\s*(?:bearer|basic|digest|token)\s+)([^\s,;\"']+)|\b(authorization\s*[:=]\s*)([^\s,;\"']+)"#
    )
    private static let bearerTokenRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(bearer\s+)([A-Za-z0-9\-._~+/]+=*)"#
    )

    // Matches `Cookie: ...` or `Set-Cookie: ...` header values through end of line.
    private static let cookieHeaderRegex = try? NSRegularExpression(
        pattern: #"(?im)\b((?:set-)?cookie\s*[:=]\s*)([^\r\n]+)"#
    )

    // Matches common secret-shaped key/value pairs in query strings, logs, or JSON fragments.
    private static let secretKeyValueRegex = try? NSRegularExpression(
        pattern: #"(?i)("?(?:password|passwd|pwd|passphrase|token|access_token|refresh_token|id_token|secret|client_secret|api_key|apikey|private_key|session_id|keychain_value|ciphertext)"?\s*(?:=|:)\s*)("[^"]*"|'[^']*'|[^\s&,;}\]]+)"#
    )

    /// Redacts credentials, URL userinfo, headers, and secret-shaped key/value patterns from `text`.
    static func redact(_ text: String, knownSecrets: [String] = []) -> String {
        guard !text.isEmpty else { return text }
        var output = text

        for secret in knownSecrets where !secret.isEmpty {
            output = output.replacingOccurrences(of: secret, with: redactedPlaceholder)
        }

        if let regex = urlUserinfoRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "$1")
        }

        if let regex = bareUserPassHostRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, range: range, withTemplate: "\(redactedPlaceholder)@")
        }

        if let regex = authorizationHeaderRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "$1$3\(redactedPlaceholder)"
            )
        }

        if let regex = bearerTokenRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "$1\(redactedPlaceholder)"
            )
        }

        if let regex = cookieHeaderRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "$1\(redactedPlaceholder)"
            )
        }

        if let regex = secretKeyValueRegex {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: "$1\(redactedPlaceholder)"
            )
        }

        return output
    }

    static func redact(_ entry: LogEntry, knownSecrets: [String] = []) -> LogEntry {
        LogEntry(
            id: entry.id,
            timestamp: entry.timestamp,
            shareName: redact(entry.shareName, knownSecrets: knownSecrets),
            protocolLabel: entry.protocolLabel,
            level: entry.level,
            message: redact(entry.message, knownSecrets: knownSecrets),
            shareID: entry.shareID,
            category: entry.category,
            diagnosticStage: entry.diagnosticStage,
            statusCode: entry.statusCode
        )
    }

    static func redact(_ diagnostic: ConnectionDiagnostic, knownSecrets: [String] = []) -> ConnectionDiagnostic {
        ConnectionDiagnostic(
            shareID: diagnostic.shareID,
            timestamp: diagnostic.timestamp,
            stage: diagnostic.stage,
            statusCode: diagnostic.statusCode,
            summary: redact(diagnostic.summary, knownSecrets: knownSecrets),
            nextStep: redact(diagnostic.nextStep, knownSecrets: knownSecrets),
            isTransient: diagnostic.isTransient
        )
    }

    static func sanitizedHost(for share: ShareConfig) -> String {
        let host = share.sanitizedForTransfer().host
        return redact(host)
    }
}
