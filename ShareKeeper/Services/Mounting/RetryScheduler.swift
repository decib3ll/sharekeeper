import Foundation

/// Owns per-share backoff state, retry limits, and scheduled retry tasks.
actor RetryScheduler {
    struct FailureRecord: Equatable, Sendable {
        let attempt: Int
        let consecutiveFailures: Int
        let delay: TimeInterval?
        let nextRetryDate: Date?
        let isExhausted: Bool
    }

    private var attempts: [UUID: Int] = [:]
    private var consecutiveFailures: [UUID: Int] = [:]
    private var nextRetryDates: [UUID: Date] = [:]
    private var exhaustedShares: Set<UUID> = []
    private var retryTasks: [UUID: Task<Void, Never>] = [:]

    func recordFailure(
        for shareID: UUID,
        policy: ShareRetryPolicy = .default,
        now: Date = Date()
    ) -> FailureRecord {
        let failures = (consecutiveFailures[shareID] ?? 0) + 1
        consecutiveFailures[shareID] = failures

        let nextAttempt = (attempts[shareID] ?? 0) + 1
        if let maxAttempts = policy.maxAttempts, nextAttempt > maxAttempts {
            exhaustedShares.insert(shareID)
            nextRetryDates.removeValue(forKey: shareID)
            retryTasks[shareID]?.cancel()
            retryTasks.removeValue(forKey: shareID)

            return FailureRecord(
                attempt: attempts[shareID] ?? 0,
                consecutiveFailures: failures,
                delay: nil,
                nextRetryDate: nil,
                isExhausted: true
            )
        }

        exhaustedShares.remove(shareID)
        attempts[shareID] = nextAttempt

        let delay = policy.delay(forAttempt: nextAttempt)
        let nextRetryDate = now.addingTimeInterval(delay)
        nextRetryDates[shareID] = nextRetryDate

        return FailureRecord(
            attempt: nextAttempt,
            consecutiveFailures: failures,
            delay: delay,
            nextRetryDate: nextRetryDate,
            isExhausted: false
        )
    }

    func shouldWait(for shareID: UUID, now: Date = Date()) -> Bool {
        guard let nextRetryDate = nextRetryDates[shareID] else {
            return false
        }
        return now < nextRetryDate
    }

    func shouldSkipAutomaticRetry(for shareID: UUID, now: Date = Date()) -> Bool {
        if exhaustedShares.contains(shareID) {
            return true
        }
        return shouldWait(for: shareID, now: now)
    }

    func clearNextRetryDate(for shareID: UUID) {
        nextRetryDates.removeValue(forKey: shareID)
    }

    func state(for shareID: UUID) -> ShareRetryState? {
        let attempt = attempts[shareID] ?? 0
        let failures = consecutiveFailures[shareID] ?? 0
        let nextRetryDate = nextRetryDates[shareID]
        let isExhausted = exhaustedShares.contains(shareID)

        guard attempt > 0 || failures > 0 || nextRetryDate != nil || isExhausted else {
            return nil
        }

        return ShareRetryState(
            attempt: attempt,
            consecutiveFailures: failures,
            nextRetryDate: nextRetryDate,
            isExhausted: isExhausted
        )
    }

    func setRetryTask(_ task: Task<Void, Never>, for shareID: UUID) {
        retryTasks[shareID]?.cancel()
        retryTasks[shareID] = task
    }

    func reset(for shareID: UUID) {
        attempts.removeValue(forKey: shareID)
        consecutiveFailures.removeValue(forKey: shareID)
        nextRetryDates.removeValue(forKey: shareID)
        exhaustedShares.remove(shareID)
        retryTasks[shareID]?.cancel()
        retryTasks.removeValue(forKey: shareID)
    }

    func resetAll() {
        attempts.removeAll()
        consecutiveFailures.removeAll()
        nextRetryDates.removeAll()
        exhaustedShares.removeAll()
        for task in retryTasks.values {
            task.cancel()
        }
        retryTasks.removeAll()
    }
}
