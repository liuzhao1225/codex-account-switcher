@testable import SwitcherCore
import Foundation
import Testing

struct WeeklyUsageNormalizerTests {
    @Test func selectsLongestWeeklyWindowExactFiveHourWindowAndClampsExtremes() throws {
        let reset = Date(timeIntervalSince1970: 1_750_000_000)
        let result = try WeeklyUsageNormalizer.normalize([
            RateLimitWindow(usedPercent: 10, windowDurationMins: 4 * 60, resetsAt: 30),
            RateLimitWindow(usedPercent: 35, windowDurationMins: 5 * 60, resetsAt: 40),
            RateLimitWindow(usedPercent: 20, windowDurationMins: 6 * 60, resetsAt: 45),
            RateLimitWindow(usedPercent: 20, windowDurationMins: 6 * 24 * 60, resetsAt: 20),
            RateLimitWindow(usedPercent: 58, windowDurationMins: 7 * 24 * 60, resetsAt: reset.timeIntervalSince1970),
        ])
        #expect(result.remainingPercent == 42)
        #expect(result.resetsAt == reset)
        #expect(result.fiveHourRemainingPercent == 65)
        #expect(result.fiveHourResetsAt == Date(timeIntervalSince1970: 40))

        // 6–8 day windows are accepted; non-exact 5h windows are ignored.
        for days in [6, 7, 8] {
            let weeklyOnly = try WeeklyUsageNormalizer.normalize([
                RateLimitWindow(usedPercent: 10, windowDurationMins: 4 * 60, resetsAt: 30),
                RateLimitWindow(usedPercent: 20, windowDurationMins: 6 * 60, resetsAt: 45),
                RateLimitWindow(usedPercent: 25, windowDurationMins: days * 24 * 60, resetsAt: 50),
            ])
            #expect(weeklyOnly.remainingPercent == 75)
            #expect(weeklyOnly.fiveHourRemainingPercent == nil)
            #expect(weeklyOnly.fiveHourResetsAt == nil)
        }

        // Clamps extreme and out-of-range percentages safely for both windows.
        for (used, expected) in [(1e100, 0), (-1e100, 100), (-5.0, 100), (125.0, 0)] {
            let clamped = try WeeklyUsageNormalizer.normalize([
                RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: 40),
                RateLimitWindow(usedPercent: used, windowDurationMins: 10_080, resetsAt: 100),
            ])
            #expect(clamped.remainingPercent == expected)
            #expect(clamped.fiveHourRemainingPercent == expected)
        }
    }

    @Test func rejectsShortOnlyWindows() {
        #expect(throws: CodexClientError.weeklyUsageUnavailable) {
            try WeeklyUsageNormalizer.normalize([
                RateLimitWindow(usedPercent: 25, windowDurationMins: 5 * 60, resetsAt: 50),
                RateLimitWindow(usedPercent: 25, windowDurationMins: 24 * 60, resetsAt: 50),
            ])
        }
    }
}
