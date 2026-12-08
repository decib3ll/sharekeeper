import Foundation

/// Supported network filesystem protocols mounted natively via macOS NetFS.
nonisolated enum ShareProtocol: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case smb
    case ftp
    case nfs
    case webdav
    case webdavs

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smb:
            return String(localized: "SMB")
        case .ftp:
            return String(localized: "FTP")
        case .nfs:
            return String(localized: "NFS")
        case .webdav:
            return String(localized: "WebDAV (HTTP)")
        case .webdavs:
            return String(localized: "WebDAVS (HTTPS)")
        }
    }

    var shortBadge: String {
        switch self {
        case .smb:
            return "SMB"
        case .ftp:
            return "FTP"
        case .nfs:
            return "NFS"
        case .webdav:
            return "DAV"
        case .webdavs:
            return "DAVS"
        }
    }

    var urlScheme: String {
        switch self {
        case .smb:
            return "smb"
        case .ftp:
            return "ftp"
        case .nfs:
            return "nfs"
        case .webdav:
            return "http"
        case .webdavs:
            return "https"
        }
    }

    var defaultPort: UInt16 {
        switch self {
        case .smb:
            return 445
        case .ftp:
            return 21
        case .nfs:
            return 2049
        case .webdav:
            return 80
        case .webdavs:
            return 443
        }
    }

    var requiresSharePath: Bool {
        switch self {
        case .nfs:
            return true
        case .smb, .ftp, .webdav, .webdavs:
            // SMB servers can expose a mountable root; when they don't, macOS
            // presents its share picker for the server-only URL.
            return false
        }
    }

    var sharePathLabel: String {
        switch self {
        case .smb:
            return String(localized: "Share Name")
        case .nfs:
            return String(localized: "Export Path")
        case .ftp, .webdav, .webdavs:
            return String(localized: "Remote Path")
        }
    }

    var sharePathPluralLabel: String {
        switch self {
        case .smb:
            return String(localized: "Share Names")
        case .nfs:
            return String(localized: "Export Paths")
        case .ftp, .webdav, .webdavs:
            return String(localized: "Remote Paths")
        }
    }

    var sharePathPlaceholder: String {
        switch self {
        case .smb:
            return String(localized: "Media")
        case .ftp:
            return String(localized: "/pub (optional)")
        case .nfs:
            return "/exports/media"
        case .webdav, .webdavs:
            return "/remote.php/dav/files/user"
        }
    }

    /// Optional advisory note surfaced in the editor and menu bar tooltips.
    var readOnlyNote: String? {
        switch self {
        case .ftp:
            return String(localized: "macOS mounts native FTP volumes as read-only by OS design.")
        case .smb, .nfs, .webdav, .webdavs:
            return nil
        }
    }

    var defaultGuestMode: Bool {
        self == .nfs
    }

    /// Builds a percent-encoded mount URL without embedded credentials.
    func buildMountURL(host: String, port: UInt16?, sharePath: String) -> URL? {
        let cleanedHost = Self.normalizeHostInput(host)
        guard !cleanedHost.isEmpty else {
            return nil
        }

        let normalizedPath = Self.normalizeSharePathInput(sharePath)
        if requiresSharePath && normalizedPath.isEmpty {
            return nil
        }

        var components = URLComponents()
        components.scheme = urlScheme

        // Preserve bracketed IPv6 literals or auto-bracket raw IPv6 addresses so URLComponents validates cleanly.
        if cleanedHost.contains(":") && !cleanedHost.hasPrefix("[") {
            components.host = "[\(cleanedHost)]"
        } else {
            components.host = cleanedHost
        }

        let resolvedPort = port.flatMap { $0 > 0 ? $0 : nil } ?? defaultPort
        if resolvedPort != defaultPort {
            components.port = Int(resolvedPort)
        }

        if normalizedPath.isEmpty {
            components.path = "/"
        } else {
            components.path = "/" + normalizedPath
        }

        return components.url
    }

    /// Normalizes a user-supplied host/URL string down to its bare hostname, IPv4, or bracketed IPv6 literal.
    static func normalizeHostInput(_ rawHost: String) -> String {
        var cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "smb://",
            "cifs://",
            "ftp://",
            "nfs://",
            "https://",
            "http://",
            "//"
        ]
        for prefix in prefixes where cleaned.lowercased().hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count))
            break
        }

        if let slashIndex = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIndex])
        }

        if let atIndex = cleaned.lastIndex(of: "@") {
            cleaned = String(cleaned[cleaned.index(after: atIndex)...])
        }

        if cleaned.hasPrefix("[") {
            if let closeBracket = cleaned.firstIndex(of: "]") {
                return String(cleaned[...closeBracket])
            }
            return cleaned
        }

        let colonCount = cleaned.reduce(into: 0) { count, character in
            if character == ":" { count += 1 }
        }
        if colonCount == 1,
           let colonIndex = cleaned.lastIndex(of: ":"),
           let parsedPort = UInt16(cleaned[cleaned.index(after: colonIndex)...]),
           parsedPort > 0 {
            return String(cleaned[..<colonIndex])
        }

        return cleaned
    }

    /// Extracts an optional `:port` embedded directly in a host field, if present.
    static func extractInlinePort(from rawHost: String) -> UInt16? {
        var cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "smb://",
            "cifs://",
            "ftp://",
            "nfs://",
            "https://",
            "http://",
            "//"
        ]
        for prefix in prefixes where cleaned.lowercased().hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count))
            break
        }

        if let slashIndex = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIndex])
        }

        if let atIndex = cleaned.lastIndex(of: "@") {
            cleaned = String(cleaned[cleaned.index(after: atIndex)...])
        }

        if cleaned.hasPrefix("[") {
            guard let closeBracket = cleaned.firstIndex(of: "]") else {
                return nil
            }
            let remainder = cleaned[cleaned.index(after: closeBracket)...]
            if remainder.hasPrefix(":"), let parsed = UInt16(remainder.dropFirst()), parsed > 0 {
                return parsed
            }
            return nil
        }

        let colonCount = cleaned.reduce(into: 0) { count, character in
            if character == ":" { count += 1 }
        }
        if colonCount == 1,
           let colonIndex = cleaned.lastIndex(of: ":"),
           let parsed = UInt16(cleaned[cleaned.index(after: colonIndex)...]),
           parsed > 0 {
            return parsed
        }

        return nil
    }

    /// Returns `true` when the raw host includes a malformed or out-of-range `:port` suffix.
    static func hasInvalidInlinePort(in rawHost: String) -> Bool {
        var cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "smb://",
            "cifs://",
            "ftp://",
            "nfs://",
            "https://",
            "http://",
            "//"
        ]
        for prefix in prefixes where cleaned.lowercased().hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count))
            break
        }

        if let slashIndex = cleaned.firstIndex(of: "/") {
            cleaned = String(cleaned[..<slashIndex])
        }

        if let atIndex = cleaned.lastIndex(of: "@") {
            cleaned = String(cleaned[cleaned.index(after: atIndex)...])
        }

        if cleaned.hasPrefix("[") {
            guard let closeBracket = cleaned.firstIndex(of: "]") else {
                return true
            }
            let remainder = cleaned[cleaned.index(after: closeBracket)...]
            guard !remainder.isEmpty else {
                return false
            }
            guard remainder.hasPrefix(":"),
                  let parsed = UInt16(remainder.dropFirst()),
                  parsed > 0 else {
                return true
            }
            return false
        }

        let colonCount = cleaned.reduce(into: 0) { count, character in
            if character == ":" { count += 1 }
        }
        if colonCount == 1, let colonIndex = cleaned.lastIndex(of: ":") {
            let portText = cleaned[cleaned.index(after: colonIndex)...]
            guard let parsed = UInt16(portText), parsed > 0 else {
                return true
            }
        }
        return false
    }

    /// Normalizes a share/export path while keeping nested subpaths intact.
    static func normalizeSharePathInput(_ rawPath: String) -> String {
        rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
