import Foundation

/// A semantic version (`MAJOR.MINOR.PATCH` with an optional `-prerelease` suffix and `+build`
/// metadata) used to compare ShareKeeper releases. Ordering follows SemVer 2.0 rules: numeric
/// components compare numerically (so `1.10.0 > 1.9.0`), and a release always outranks its own
/// prereleases. Parsing is strict; anything that is not a version is `nil`, so no caller ever
/// falls back to string comparison.
nonisolated struct SemanticVersion: Sendable, Equatable, Comparable, CustomStringConvertible, LosslessStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    /// Dot-separated prerelease identifiers (`["beta", "12"]`), or `nil` for a final release.
    let prereleaseIdentifiers: [String]?

    init(major: Int, minor: Int = 0, patch: Int = 0, prereleaseIdentifiers: [String]? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prereleaseIdentifiers = prereleaseIdentifiers?.isEmpty == true ? nil : prereleaseIdentifiers
    }

    /// Parses a version string, tolerating a leading `v`/`V` (release tags) and surrounding
    /// whitespace. Returns `nil` when the text is not a semantic version.
    init?(_ text: String) {
        guard let parsed = Self.parse(text) else { return nil }
        self = parsed
    }

    var description: String {
        var text = "\(major).\(minor).\(patch)"
        if let prereleaseIdentifiers {
            text += "-" + prereleaseIdentifiers.joined(separator: ".")
        }
        return text
    }

    var isPrerelease: Bool { prereleaseIdentifiers != nil }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let leftCore = (lhs.major, lhs.minor, lhs.patch)
        let rightCore = (rhs.major, rhs.minor, rhs.patch)
        if leftCore != rightCore {
            return leftCore < rightCore
        }
        switch (lhs.prereleaseIdentifiers, rhs.prereleaseIdentifiers) {
        case (nil, nil):
            return false
        case (nil, .some):
            // A final release outranks its prereleases.
            return false
        case (.some, nil):
            return true
        case let (.some(left), .some(right)):
            return prereleaseIsLower(left, right)
        }
    }

    private static func prereleaseIsLower(_ lhs: [String], _ rhs: [String]) -> Bool {
        for (left, right) in zip(lhs, rhs) {
            if left == right { continue }
            let leftNumber = Int(left)
            let rightNumber = Int(right)
            switch (leftNumber, rightNumber) {
            case let (left?, right?):
                return left < right
            case (.some, nil):
                // Numeric identifiers always rank below alphanumeric ones.
                return true
            case (nil, .some):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return lhs.count < rhs.count
    }

    private static func parse(_ text: String) -> SemanticVersion? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var body = Substring(trimmed)
        if body.first == "v" || body.first == "V" {
            body = body.dropFirst()
        }

        // Drop build metadata (`+build`); it does not affect precedence.
        if let plus = body.firstIndex(of: "+") {
            body = body[..<plus]
        }

        var prerelease: [String]?
        if let dash = body.firstIndex(of: "-") {
            let suffix = body[body.index(after: dash)...]
            guard !suffix.isEmpty else { return nil }
            let identifiers = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !identifiers.isEmpty, identifiers.allSatisfy(isValidPrereleaseIdentifier) else { return nil }
            prerelease = identifiers
            body = body[..<dash]
        }

        let components = body.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, components.count <= 3 else { return nil }

        var numbers: [Int] = []
        numbers.reserveCapacity(components.count)
        for component in components {
            guard isNumeric(component), let value = Int(component) else { return nil }
            numbers.append(value)
        }

        return SemanticVersion(
            major: numbers[0],
            minor: numbers.count > 1 ? numbers[1] : 0,
            patch: numbers.count > 2 ? numbers[2] : 0,
            prereleaseIdentifiers: prerelease
        )
    }

    private static func isNumeric(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isValidPrereleaseIdentifier(_ identifier: String) -> Bool {
        guard !identifier.isEmpty else { return false }
        return identifier.allSatisfy { character in
            (character.isASCII && character.isLetter) || (character.isASCII && character.isNumber) || character == "-"
        }
    }
}
