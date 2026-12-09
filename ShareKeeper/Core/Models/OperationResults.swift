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

/// Result of probing an SMB server root (`smb://host/`) via NetFS so the user can pick
/// shares in the native macOS share picker and capture their share names.
nonisolated enum SMBShareEnumerationResult: Equatable, Sendable {
    case paths([String])
    case cancelled
    case failure(stage: ConnectionFailureStage, message: String)
}

/// Tested share draft or adoption candidate submitted to `MountEngine.addBatchAssistantShares`.
nonisolated struct AssistantBatchEntry: Equatable, Sendable {
    let share: ShareConfig
    let password: String?
    let adoptedMountPoint: URL?
    let testResult: ConnectionTestResult
    let isFromCache: Bool

    init(
        share: ShareConfig,
        password: String?,
        adoptedMountPoint: URL? = nil,
        testResult: ConnectionTestResult,
        isFromCache: Bool = false
    ) {
        self.share = share
        self.password = password
        self.adoptedMountPoint = adoptedMountPoint
        self.testResult = testResult
        self.isFromCache = isFromCache
    }
}

/// Disposition recorded for each item in a Configuration Assistant batch-add operation.
nonisolated enum AssistantBatchItemDisposition: Equatable, Sendable {
    case addedActive
    case addedPaused(stage: ConnectionFailureStage, reason: String)
    case skippedDuplicate(existingDisplayName: String)
    case failed(message: String)
}

/// Per-share outcome reported in the Configuration Assistant batch-add summary.
nonisolated struct AssistantBatchItemOutcome: Identifiable, Equatable, Sendable {
    let id: UUID
    let share: ShareConfig
    let disposition: AssistantBatchItemDisposition

    var wasAdded: Bool {
        switch disposition {
        case .addedActive, .addedPaused:
            return true
        case .skippedDuplicate, .failed:
            return false
        }
    }

    var isPaused: Bool {
        if case .addedPaused = disposition {
            return true
        }
        return false
    }
}

/// Aggregated result of a Configuration Assistant batch-add pass.
nonisolated struct AssistantBatchAddResult: Equatable, Sendable {
    let outcomes: [AssistantBatchItemOutcome]

    var addedShareIDs: [UUID] {
        outcomes.filter(\.wasAdded).map(\.share.id)
    }

    var addedCount: Int {
        outcomes.filter(\.wasAdded).count
    }

    var activeCount: Int {
        outcomes.filter {
            if case .addedActive = $0.disposition { return true }
            return false
        }.count
    }

    var pausedCount: Int {
        outcomes.filter(\.isPaused).count
    }

    var summaryHeadline: String {
        if pausedCount == 0 {
            return String(localized: "\(addedCount) shares added")
        }
        return String(localized: "\(addedCount) shares added · \(pausedCount) paused (test failed)")
    }
}
