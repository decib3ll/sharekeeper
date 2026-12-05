import Foundation

/// Owns exponential-backoff state and retry tasks for share mount attempts.
actor RetryScheduler {
    struct FailureRecord: Equatable, Sendable {
        let attempt: Int
        let consecutiveFailures: Int
        let delay: TimeInterval
        let nextRetryDate: Date
    }

    private static let schedule: [TimeInterval] = [5, 15, 30, 60]

    private var attempts: [UUID: Int] = [:]
    private var consecutiveFailures: [UUID: Int] = [:]
    private var nextRetryDates: [UUID: Date] = [:]
    private var retryTasks: [UUID: Task<Void, Never>] = [:]

    func recordFailure(for shareID: UUID) -> FailureRecord {
        let attempt = (attempts[shareID] ?? 0) + 1
        attempts[shareID] = attempt

        let failures = (consecutiveFailures[shareID] ?? 0) + 1
        consecutiveFailures[shareID] = failures

        let scheduleIndex = min(attempt - 1, Self.schedule.count - 1)
        let delay = Self.schedule[scheduleIndex]
        let nextRetryDate = Date().addingTimeInterval(delay)
        nextRetryDates[shareID] = nextRetryDate

        return FailureRecord(
            attempt: attempt,
            consecutiveFailures: failures,
            delay: delay,
            nextRetryDate: nextRetryDate
        )
    }

    func shouldWait(for shareID: UUID, now: Date = Date()) -> Bool {
        guard let nextRetryDate = nextRetryDates[shareID] else {
            return false
        }
        return now < nextRetryDate
    }

    func setRetryTask(_ task: Task<Void, Never>, for shareID: UUID) {
        retryTasks[shareID]?.cancel()
        retryTasks[shareID] = task
    }

    func reset(for shareID: UUID) {
        attempts.removeValue(forKey: shareID)
        consecutiveFailures.removeValue(forKey: shareID)
        nextRetryDates.removeValue(forKey: shareID)
        retryTasks[shareID]?.cancel()
        retryTasks.removeValue(forKey: shareID)
    }

    func resetAll() {
        attempts.removeAll()
        consecutiveFailures.removeAll()
        nextRetryDates.removeAll()
        for task in retryTasks.values {
            task.cancel()
        }
        retryTasks.removeAll()
    }
}
