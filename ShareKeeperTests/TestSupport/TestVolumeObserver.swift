import Foundation
import os
import Testing
@testable import ShareKeeper

/// In-memory `VolumeObserving` double that lets tests emit volume transitions deterministically.
nonisolated final class TestVolumeObserver: VolumeObserving, @unchecked Sendable {
    private struct State: Sendable {
        var continuations: [UUID: AsyncStream<VolumeChange>.Continuation] = [:]
        var emitted: [VolumeChange] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func volumeChanges() -> AsyncStream<VolumeChange> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            let replay = lock.withLock { state -> [VolumeChange] in
                state.continuations[id] = continuation
                return state.emitted
            }
            for change in replay {
                continuation.yield(change)
            }
            continuation.onTermination = { _ in
                self.lock.withLock { $0.continuations[id] = nil }
            }
        }
    }

    func emit(_ change: VolumeChange) {
        let continuations = lock.withLock { state -> [AsyncStream<VolumeChange>.Continuation] in
            state.emitted.append(change)
            return Array(state.continuations.values)
        }
        for continuation in continuations {
            continuation.yield(change)
        }
    }

    func recordedChanges() -> [VolumeChange] {
        lock.withLock { $0.emitted }
    }
}
