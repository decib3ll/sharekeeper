import Foundation

/// Result of adding, updating, or deleting a share. Persistence and credential
/// failures are returned to the UI instead of only being written to the log.
nonisolated enum ShareMutationResult: Equatable, Sendable {
    case success
    case duplicate(existingDisplayName: String)
    case passwordRequired
    case credentialFailure(String)
    case persistenceFailure(String)

    var errorMessage: String? {
        switch self {
        case .success:
            return nil
        case let .duplicate(existingDisplayName):
            return String(localized: "A share already uses this destination: “\(existingDisplayName)”.")
        case .passwordRequired:
            return String(localized: "Enter a password or enable Guest / Anonymous Access before saving.")
        case let .credentialFailure(message):
            return String(localized: "The password could not be saved: \(message)")
        case let .persistenceFailure(message):
            return String(localized: "The configuration could not be saved: \(message)")
        }
    }
}

/// Password load result that distinguishes "no password stored" from a Keychain failure.
nonisolated struct CredentialLoadResult: Equatable, Sendable {
    let password: String
    let errorMessage: String?
}
