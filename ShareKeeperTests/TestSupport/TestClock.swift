import Foundation
import os

/// Thread-safe controllable clock for deterministic timestamp, rotation, and retention tests.
nonisolated final class TestClock: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Date>

    init(initialDate: Date = Date(timeIntervalSince1970: 1_765_000_000)) {
        self.lock = OSAllocatedUnfairLock(initialState: initialDate)
    }

    var now: Date {
        lock.withLock { $0 }
    }

    /// Returns a `@Sendable` closure suitable for `EventHistoryStore(nowProvider:)`.
    var provider: @Sendable () -> Date {
        { [self] in self.now }
    }

    func set(_ date: Date) {
        lock.withLock { $0 = date }
    }

    @discardableResult
    func advance(by seconds: TimeInterval) -> Date {
        lock.withLock { date in
            date = date.addingTimeInterval(seconds)
            return date
        }
    }

    @discardableResult
    func advance(days: Int) -> Date {
        advance(by: TimeInterval(days) * 24 * 60 * 60)
    }
}
