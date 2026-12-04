import Foundation
import Testing
@testable import QuotaBar

@MainActor
@Test func tokenSummaryUsesCalendarWeekMonthAndAllHistory() {
    var cal = Calendar(identifier: .gregorian)
    cal.firstWeekday = 2
    func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        cal.startOfDay(for: cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!)
    }
    let now = day(2026, 12, 4)
    let points = [
        DailyTokenUsage(day: day(2026, 10, 31), tokens: 20),
        DailyTokenUsage(day: day(2026, 11, 25), tokens: 30),
        DailyTokenUsage(day: day(2026, 11, 30), tokens: 40),
        DailyTokenUsage(day: now, tokens: 100)
    ]
    var snapshot = ProviderSnapshot(
        kind: .codex,
        plan: nil,
        account: nil,
        windows: [],
        balances: [],
        tokenUsage: 100,
        requestCount: nil,
        updatedAt: now,
        message: nil
    )
    snapshot.allDailyTokens = points
    snapshot.allTimeTokens = 190

    let summary = tokenDeltas(kinds: [.codex], states: [.codex: .ready(snapshot)], now: now)
    #expect(summary?.today == 100)
    #expect(summary?.week == 140, "11/30 周一与 12/4 属于同一个自然周")
    #expect(summary?.month == 100, "12 月只包含 12/4")
    #expect(summary?.all == 190)

    let weekly = aggregateDailyTokens(points, period: .weekly)
    #expect(weekly.map(\.tokens) == [20, 30, 140])
    let monthly = aggregateDailyTokens(points, period: .monthly)
    #expect(monthly.map(\.tokens) == [20, 70, 100])
    #expect(TrendPeriod.allCases.map(\.title) == ["每日", "每周", "每月", "累计"])
}
