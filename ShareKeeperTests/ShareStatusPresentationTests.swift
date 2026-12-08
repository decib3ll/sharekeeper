import Foundation
import Testing
@testable import ShareKeeper

struct ShareStatusPresentationTests {
    @Test func presentsPauseCountdownAndLimitStates() {
        let pausedShare = makePausedShare(displayName: "Media", sharePaths: ["Media"])
        let paused = ShareStatusPresentation(
            share: pausedShare,
            status: .disconnected(lastError: nil),
            mountPoints: [],
            retryState: nil
        )
        #expect(paused.statusText == "Auto-reconnect paused")
        #expect(paused.symbolName == "pause.circle.fill")
        #expect(paused.isRetryAction == false)

        let activeShare = makeTestShare(displayName: "Media", sharePaths: ["Media"])
        let now = Date(timeIntervalSince1970: 1_000)
        let retryState = ShareRetryState(
            attempt: 2,
            consecutiveFailures: 2,
            nextRetryDate: now.addingTimeInterval(12),
            isExhausted: false
        )
        let countdown = ShareStatusPresentation(
            share: activeShare,
            status: .unreachable,
            mountPoints: [],
            retryState: retryState,
            now: now
        )
        #expect(countdown.statusText == "Unreachable • Retrying in 12s")
        #expect(countdown.isRetryAction)

        let limitedShare = makeTestShare(
            displayName: "Media",
            sharePaths: ["Media"],
            retryPolicy: makeTestRetryPolicy(maxAttempts: 5)
        )
        let limited = ShareStatusPresentation(
            share: limitedShare,
            status: .unreachable,
            mountPoints: [],
            retryState: retryState,
            now: now
        )
        #expect(limited.statusText == "Unreachable • Retry 2/5 in 12s")

        let exhausted = ShareStatusPresentation(
            share: activeShare,
            status: .error("failed"),
            mountPoints: [],
            retryState: ShareRetryState(
                attempt: 4,
                consecutiveFailures: 4,
                nextRetryDate: nil,
                isExhausted: true
            ),
            now: now
        )
        #expect(exhausted.statusText == "Error — failed • Retry limit reached (4)")
    }
}
