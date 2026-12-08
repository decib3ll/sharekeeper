import Foundation
import Testing
@testable import ShareKeeper

struct RetrySchedulerTests {
    @Test func exhaustionFollowsPolicyAndResetClearsAllState() async {
        let scheduler = RetryScheduler()
        let shareID = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let policy = makeTestRetryPolicy(mode: .fixed, fixedIntervalSeconds: 10, maxAttempts: 2)

        let first = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(first.attempt == 1)
        #expect(first.delay == 10)
        #expect(first.nextRetryDate == now.addingTimeInterval(10))
        #expect(first.isExhausted == false)
        #expect(await scheduler.shouldWait(for: shareID, now: now))
        #expect(await scheduler.shouldWait(for: shareID, now: now.addingTimeInterval(10)) == false)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now))

        let second = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(second.attempt == 2)
        #expect(second.isExhausted == false)

        let third = await scheduler.recordFailure(for: shareID, policy: policy, now: now)
        #expect(third.isExhausted)
        #expect(third.delay == nil)
        #expect(third.nextRetryDate == nil)
        #expect(await scheduler.state(for: shareID)?.isExhausted == true)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now))

        await scheduler.clearNextRetryDate(for: shareID)
        #expect(await scheduler.state(for: shareID)?.nextRetryDate == nil)
        #expect(await scheduler.state(for: shareID)?.isExhausted == true)

        await scheduler.reset(for: shareID)
        #expect(await scheduler.state(for: shareID) == nil)
        #expect(await scheduler.shouldSkipAutomaticRetry(for: shareID, now: now) == false)
    }
}
