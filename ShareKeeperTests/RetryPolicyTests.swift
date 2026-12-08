import Foundation
import Testing
@testable import ShareKeeper

struct RetryPolicyTests {
    @Test func clampsDelaysAndAttemptsAndComputesSchedules() {
        let standard = ShareRetryPolicy.default
        #expect(standard.mode == .standard)
        #expect((1...6).map { Int(standard.delay(forAttempt: $0)) } == [5, 15, 30, 60, 60, 60])

        let exponential = makeTestRetryPolicy(mode: .exponential, initialDelaySeconds: 2, maxDelaySeconds: 20)
        #expect((1...6).map { Int(exponential.delay(forAttempt: $0)) } == [2, 4, 8, 16, 20, 20])

        let fixed = makeTestRetryPolicy(mode: .fixed, fixedIntervalSeconds: 12)
        #expect(fixed.delay(forAttempt: 1) == 12)
        #expect(fixed.delay(forAttempt: 9) == 12)

        let clamped = ShareRetryPolicy(
            mode: .exponential,
            initialDelaySeconds: 0,
            maxDelaySeconds: 99_999,
            fixedIntervalSeconds: -5,
            maxAttempts: 1_000
        )
        #expect(clamped.initialDelaySeconds == 1)
        #expect(clamped.maxDelaySeconds == 3_600)
        #expect(clamped.fixedIntervalSeconds == 1)
        #expect(clamped.maxAttempts == 99)

        let inverted = makeTestRetryPolicy(mode: .exponential, initialDelaySeconds: 30, maxDelaySeconds: 10)
        #expect(inverted.maxDelaySeconds == 30)
    }

    @Test func summariesDescribeModeAndAttemptLimit() {
        #expect(ShareRetryPolicy.default.summaryDescription.contains("5s"))
        #expect(
            makeTestRetryPolicy(mode: .fixed, fixedIntervalSeconds: 45, maxAttempts: 2)
                .summaryDescription
                .contains("45s")
        )
        #expect(makeTestRetryPolicy(maxAttempts: 2).summaryDescription.contains("2 retries"))
        #expect(
            makeTestRetryPolicy(mode: .exponential, initialDelaySeconds: 5, maxDelaySeconds: 40)
                .summaryDescription
                .contains("40s")
        )
    }

    @Test func decodesLegacyPoliciesAndRoundTripsShareFields() throws {
        let legacy = try JSONDecoder().decode(ShareRetryPolicy.self, from: Data("{}".utf8))
        #expect(legacy == .default)

        let custom = ShareRetryPolicy(
            mode: .exponential,
            initialDelaySeconds: 3,
            maxDelaySeconds: 90,
            fixedIntervalSeconds: 12,
            maxAttempts: 7
        )
        let encodedPolicy = try JSONEncoder().encode(custom)
        #expect(try JSONDecoder().decode(ShareRetryPolicy.self, from: encodedPolicy) == custom)

        let share = makePausedShare(
            displayName: "Paused",
            retryPolicy: custom
        )
        let roundTripped = try JSONDecoder().decode(
            ShareConfig.self,
            from: JSONEncoder().encode(share)
        )
        #expect(roundTripped.isAutoReconnectPaused)
        #expect(roundTripped.retryPolicy == custom)
    }
}
