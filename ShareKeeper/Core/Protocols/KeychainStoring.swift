import Foundation

/// Abstraction over credential storage so tests and services remain decoupled from Security.framework.
protocol KeychainStoring: Sendable {
    nonisolated func savePassword(_ password: String, for shareID: UUID) throws
    nonisolated func loadPassword(for shareID: UUID) throws -> String?
    nonisolated func deletePassword(for shareID: UUID) throws
}
