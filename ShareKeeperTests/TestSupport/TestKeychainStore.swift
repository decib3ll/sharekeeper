import Foundation
import os
@testable import ShareKeeper

/// Thread-safe in-memory `KeychainStoring` test double with call counting and failure injection.
nonisolated final class TestKeychainStore: KeychainStoring, @unchecked Sendable {
    enum FailureMode: Error, LocalizedError, Equatable {
        case saveFailed
        case loadFailed
        case deleteFailed

        var errorDescription: String? {
            switch self {
            case .saveFailed:
                return "Simulated Keychain save failure"
            case .loadFailed:
                return "Simulated Keychain load failure"
            case .deleteFailed:
                return "Simulated Keychain delete failure"
            }
        }
    }

    private struct State: Sendable {
        var passwords: [UUID: String]
        var loadCallCount = 0
        var saveCallCount = 0
        var deleteCallCount = 0
        var failOnSave = false
        var failOnLoad = false
        var failOnDelete = false
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(initialPasswords: [UUID: String] = [:]) {
        self.lock = OSAllocatedUnfairLock(initialState: State(passwords: initialPasswords))
    }

    func setFailOnSave(_ fail: Bool) {
        lock.withLock { $0.failOnSave = fail }
    }

    func setFailOnLoad(_ fail: Bool) {
        lock.withLock { $0.failOnLoad = fail }
    }

    func setFailOnDelete(_ fail: Bool) {
        lock.withLock { $0.failOnDelete = fail }
    }

    func seedPassword(_ password: String, for shareID: UUID) {
        lock.withLock { $0.passwords[shareID] = password }
    }

    func storedPassword(for shareID: UUID) -> String? {
        lock.withLock { $0.passwords[shareID] }
    }

    func containsPassword(for shareID: UUID) -> Bool {
        storedPassword(for: shareID) != nil
    }

    func allStoredPasswords() -> [UUID: String] {
        lock.withLock { $0.passwords }
    }

    func loadCallCount() -> Int {
        lock.withLock { $0.loadCallCount }
    }

    func saveCallCount() -> Int {
        lock.withLock { $0.saveCallCount }
    }

    func deleteCallCount() -> Int {
        lock.withLock { $0.deleteCallCount }
    }

    func resetCallCounts() {
        lock.withLock { state in
            state.loadCallCount = 0
            state.saveCallCount = 0
            state.deleteCallCount = 0
        }
    }

    nonisolated func savePassword(_ password: String, for shareID: UUID) throws {
        try lock.withLock { state in
            state.saveCallCount += 1
            if state.failOnSave {
                throw FailureMode.saveFailed
            }
            state.passwords[shareID] = password
        }
    }

    nonisolated func loadPassword(for shareID: UUID) throws -> String? {
        try lock.withLock { state in
            state.loadCallCount += 1
            if state.failOnLoad {
                throw FailureMode.loadFailed
            }
            return state.passwords[shareID]
        }
    }

    nonisolated func deletePassword(for shareID: UUID) throws {
        try lock.withLock { state in
            state.deleteCallCount += 1
            if state.failOnDelete {
                throw FailureMode.deleteFailed
            }
            state.passwords.removeValue(forKey: shareID)
        }
    }
}
