import Foundation
import os
@testable import ShareKeeper

/// Deterministic `ServiceDiscovering` test double that lets tests control discovery scans
/// and emit Bonjour server/lifecycle events without touching the network.
nonisolated final class TestServiceDiscovering: ServiceDiscovering, @unchecked Sendable {
    private struct State: Sendable {
        var continuations: [UUID: AsyncStream<DiscoveryEvent>.Continuation] = [:]
        var currentState: DiscoveryState = .idle
        var isRunning = false
        var startCount = 0
        var stopCount = 0
        var onStart: (@Sendable () -> [DiscoveryEvent])?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func setOnStart(_ handler: (@Sendable () -> [DiscoveryEvent])?) {
        lock.withLock { $0.onStart = handler }
    }

    func events() -> AsyncStream<DiscoveryEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let initialState = lock.withLock { state -> DiscoveryState in
                state.continuations[id] = continuation
                return state.currentState
            }
            continuation.yield(.state(initialState))
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = $0.continuations.removeValue(forKey: id) }
            }
        }
    }

    func start() async {
        let (initialEvents, continuations) = lock.withLock { state -> ([DiscoveryEvent], [AsyncStream<DiscoveryEvent>.Continuation]) in
            state.startCount += 1
            state.isRunning = true
            state.currentState = .discovering
            var scripted: [DiscoveryEvent] = [.state(.discovering)]
            if let hook = state.onStart {
                let extra = hook()
                scripted.append(contentsOf: extra)
                for event in extra {
                    if case let .state(nextState) = event {
                        state.currentState = nextState
                    }
                }
            }
            return (scripted, Array(state.continuations.values))
        }

        for continuation in continuations {
            for event in initialEvents {
                continuation.yield(event)
            }
        }
    }

    func stop() async {
        let (shouldEmitIdle, continuations) = lock.withLock { state -> (Bool, [AsyncStream<DiscoveryEvent>.Continuation]) in
            state.stopCount += 1
            let wasActive = state.isRunning || state.currentState != .idle
            state.isRunning = false
            state.currentState = .idle
            return (wasActive, Array(state.continuations.values))
        }
        guard shouldEmitIdle else { return }
        for continuation in continuations {
            continuation.yield(.state(.idle))
        }
    }

    func emit(_ event: DiscoveryEvent) {
        let continuations = lock.withLock { state -> [AsyncStream<DiscoveryEvent>.Continuation] in
            if case let .state(nextState) = event {
                state.currentState = nextState
                if nextState == .idle {
                    state.isRunning = false
                }
            }
            return Array(state.continuations.values)
        }
        for continuation in continuations {
            continuation.yield(event)
        }
    }

    func emitFound(_ server: DiscoveredServer) {
        emit(.found(server))
    }

    func emitGone(discoveryKey: String) {
        emit(.gone(discoveryKey: discoveryKey))
    }

    func startCount() -> Int {
        lock.withLock { $0.startCount }
    }

    func stopCount() -> Int {
        lock.withLock { $0.stopCount }
    }

    func isCurrentlyRunning() -> Bool {
        lock.withLock { $0.isRunning }
    }
}
