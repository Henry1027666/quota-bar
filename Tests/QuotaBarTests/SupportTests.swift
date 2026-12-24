import Foundation
import Testing
@testable import QuotaBar

@Test func parsesQuotaWindowsAndDates() throws {
    let payload: [String: Any] = [
        "limits": [
            ["name": "five_hour", "used": 24, "limit": 100, "reset_at": "2026-09-04T12:00:00Z"],
            ["name": "weekly", "percent": 51, "resets_at": "2026-09-08T12:00:00Z"]
        ]
    ]
    let windows = Support.parseGenericWindows(payload)
    #expect(windows.contains { $0.title == "5 小时" && $0.used == 24 })
    #expect(windows.contains { $0.title == "周限额" && $0.used == 51 })
}

@Test func parsesMillisecondsTimestamp() {
    let date = Support.date(1_788_528_000_000 as Double)
    #expect(date != nil)
    #expect(date!.timeIntervalSince1970 == 1_788_528_000)
}

@Test func kimiShowsWeeklyQuotaAlongsideFiveHourWindow() {
    // 顶层 usage 的 resetTime 已过期或在一周内时，仍应解析为周限额。
    let body: [String: Any] = [
        "usage": ["limit": 100, "used": 98, "resetTime": "2026-09-08T05:51:13Z"],
        "limits": [
            [
                "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                "detail": ["limit": 100, "used": 50, "resetTime": "2026-09-04T12:51:13Z"]
            ]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.contains { $0.title == "周限额" && $0.used == 98 && $0.limit == 100 })
    #expect(windows.contains { $0.title == "5 小时" && $0.used == 50 && $0.limit == 100 })
    #expect(windows.count == 2)
}

@Test func kimiShowsMonthlyQuotaWhenResetIsFarEnough() {
    // 顶层 usage 的 resetTime 超过 10 天后，应动态解析为月限额。
    let reset = Date().addingTimeInterval(30 * 86_400)
    let body: [String: Any] = [
        "usage": ["limit": 100, "used": 98, "resetTime": ISO8601DateFormatter().string(from: reset)],
        "limits": [
            [
                "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                "detail": ["limit": 100, "used": 50, "resetTime": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))]
            ]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.contains { $0.title == "月限额" && $0.used == 98 && $0.limit == 100 })
    #expect(windows.contains { $0.title == "5 小时" && $0.used == 50 && $0.limit == 100 })
    #expect(windows.count == 2)
}

@Test func kimiDoesNotDuplicateMonthlyWindowFromLimits() {
    // limits 数组已返回月限额时，顶层 usage 不再重复添加同周期窗口。
    let reset = Date().addingTimeInterval(30 * 86_400)
    let body: [String: Any] = [
        "usage": ["limit": 100, "used": 98, "resetTime": ISO8601DateFormatter().string(from: reset)],
        "limits": [
            [
                "window": ["duration": 1, "timeUnit": "TIME_UNIT_MONTH"],
                "detail": ["limit": 100, "used": 20, "resetTime": ISO8601DateFormatter().string(from: reset)]
            ]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.map(\.title) == ["月限额"])
    #expect(windows.first?.used == 20)
}

@Test func kimiParsesUsagesDictionaryDirectly() {
    // usages 字典明确给出 limit_5h 与 limit_month_total，应直接解析为 5 小时 + 月限额。
    let body: [String: Any] = [
        "usage": ["limit": "100", "remaining": "100", "resetTime": "2026-12-29T01:16:43Z"],
        "limits": [
            [
                "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                "detail": ["limit": "100", "used": "41", "remaining": "59", "resetTime": "2026-12-24T03:16:43Z"]
            ]
        ],
        "usages": [
            "limit_5h": ["used_ratio": 0.4142, "reset_time": "2026-12-24T03:16:42Z"],
            "limit_month_total": ["used_ratio": 0.1103, "reset_time": "2027-01-12T00:00:00Z"]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.map(\.title) == ["5 小时", "月限额"])
    #expect(windows.first { $0.title == "5 小时" }?.used == 41.42)
    #expect(windows.first { $0.title == "月限额" }?.used == 11.03)
    #expect(windows.first { $0.title == "月限额" }?.limit == 100)
    // 顶层 usage 与 limits 中的同周期窗口不再重复出现
    #expect(windows.count == 2)
}

@Test func kimiPrefersMonthTotalOverMonthCode() {
    // 同时存在 limit_month_total 与 limit_month_code 时，只展示一个月限额，且优先取 total。
    let body: [String: Any] = [
        "usages": [
            "limit_5h": ["used_ratio": 0.5, "reset_time": "2026-12-24T03:16:42Z"],
            "limit_month_total": ["used_ratio": 0.1103, "reset_time": "2027-01-12T00:00:00Z"],
            "limit_month_code": ["used_ratio": 0.9999, "reset_time": "2027-01-12T00:00:00Z"]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.map(\.title) == ["5 小时", "月限额"])
    #expect(windows.first { $0.title == "月限额" }?.used == 11.03)
}

@Test func deepSeekParsesByApiKeyUsage() {
    // DeepSeek 用量页改版后的 by_api_key 接口结构（实测）：
    // summary → 充值余额/累计消费；amount → series[].buckets[].usage 逐日求和；
    // cost → data[].series[].buckets[].cost 逐日求和。
    let summary: [String: Any] = [
        "code": 0, "data": ["biz_code": 0, "biz_data": [
            "bonus_wallets": [["balance": "0", "currency": "USD"]],
            "normal_wallets": [["balance": "0E-16", "currency": "USD"],
                               ["balance": "20.5045226600000000", "currency": "CNY"]],
            "total_costs": [["amount": "0", "currency": "USD"],
                            ["amount": "519.4954773400000000", "currency": "CNY"]]
        ]]
    ]
    let amount: [String: Any] = [
        "code": 0, "data": ["biz_code": 0, "biz_data": [
            "bucket": 86400,
            "series": [[
                "api_key": ["name": "qingyao-copilot"],
                "buckets": [
                    ["time": 1786204800, "usage": ["PROMPT_CACHE_HIT_TOKEN": 100, "PROMPT_CACHE_MISS_TOKEN": 200, "REQUEST": 5, "RESPONSE_TOKEN": 300]],
                    ["time": 1786291200, "usage": ["PROMPT_CACHE_HIT_TOKEN": 0, "PROMPT_CACHE_MISS_TOKEN": 50, "REQUEST": 2, "RESPONSE_TOKEN": 100]]
                ]
            ]]
        ]]
    ]
    let cost: [String: Any] = [
        "code": 0, "data": ["biz_code": 0, "biz_data": [
            "data": [["currency": "CNY", "series": [[
                "api_key": ["name": "qingyao-copilot"],
                "buckets": [
                    ["cost": "1.5", "time": 1786204800],
                    ["cost": "2.25", "time": 1786291200],
                    ["cost": "0.75", "time": todayStartUTC]
                ]
            ]]], ["currency": "USD", "series": [[
                "buckets": [["cost": "2.0", "time": todayStartUTC]]
            ]]]]
        ]]
    ]
    let payload: [String: Any] = [
        "/api/v0/users/get_user_summary": summary,
        "/api/v0/usage/by_api_key/amount": amount,
        "/api/v0/usage/by_api_key/cost": cost,
    ]
    let web = DeepSeekProvider.parseWebPayload(payload)
    #expect(web != nil)
    #expect(web?.requestCount == 7)
    #expect(web?.tokenUsage == 750)
    // 逐日 bucket 保留：day1 = 100+200+300，day2 = 0+50+100
    let day1 = east8DayKey(Date(timeIntervalSince1970: 1786204800))
    let day2 = east8DayKey(Date(timeIntervalSince1970: 1786291200))
    #expect(web?.dailyTokens[day1] == 600)
    #expect(web?.dailyTokens[day2] == 150)
    #expect(web?.balances.contains { $0.label == "累计消费" && abs($0.amount - 519.49) < 0.01 } == true)
    #expect(web?.balances.contains { $0.label == "今日消费" && abs($0.amount - 0.75) < 0.01 } == true)
    #expect(web?.balances.contains { $0.label == "近30天消费" && abs($0.amount - 4.50) < 0.01 } == true)
    #expect(web?.dailyCosts.filter { $0.currency == "CNY" }.map(\.amount) == [1.5, 2.25, 0.75])
    #expect(web?.dailyCosts.filter { $0.currency == "USD" }.map(\.amount) == [2.0])
    #expect(web?.balances.contains { $0.label == "近30天消费" && $0.currency == "USD" && $0.amount == 2 } == true)
    // 充值余额与官方 API 余额重复，不重复展示；零值赠送余额也不显示
    #expect(web?.balances.contains { $0.label == "充值余额" } == false)
    #expect(web?.balances.contains { $0.label == "赠送余额" } == false)
}

@Test func deepSeekPeriodStatsFromDailyBuckets() {
    let now = Date()
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let dayStart = cal.startOfDay(for: now)

    let daily: [String: Int] = [
        east8DayKey(dayStart): 100,                                         // 今天
        east8DayKey(dayStart.addingTimeInterval(-8 * 86400)): 50,           // 8 天前：近30天含、近7天不含
        east8DayKey(dayStart.addingTimeInterval(-40 * 86400)): 9999         // 40 天前：都不含
    ]
    let stats = DeepSeekProvider.periodStats(daily, now: now)
    #expect(stats.today == 100)
    #expect(stats.breakdown.last7 == 100)
    #expect(stats.breakdown.last30 == 150)
    #expect(stats.daily.count == 30)
    #expect(stats.daily.last?.tokens == 100)
    #expect(stats.daily.reduce(0) { $0 + $1.tokens } == 150)   // 8 天前的 50 也在近 30 天窗口内
}

/// 东八区 "yyyy-MM-dd"，与 DeepSeekProvider 的 bucket day key 口径一致。
private func east8DayKey(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    f.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
    return f.string(from: date)
}

/// 东八区「今天 00:00」的 epoch（与 DeepSeek 用量接口 tz=28800 口径一致）。
private var todayStartUTC: TimeInterval {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let start = cal.startOfDay(for: Date())
    return start.timeIntervalSince1970
}

@Test func kimiParsesFiveHourWindowWhenQuotaExhausted() {
    // 额度用满时接口只返回 remaining 不返回 used：5 小时窗口仍应显示，used 由 limit-remaining 推算。
    let body: [String: Any] = [
        "usage": ["limit": 100, "used": 100, "resetTime": "2026-09-08T05:51:13Z"],
        "limits": [
            [
                "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                "detail": ["limit": 100, "remaining": 100, "resetTime": "2026-09-07T05:51:13Z"]
            ]
        ]
    ]
    let windows = KimiProvider.parseKimiWindows(body)
    #expect(windows.contains { $0.title == "周限额" && $0.used == 100 && $0.limit == 100 })
    #expect(windows.contains { $0.title == "5 小时" && $0.used == 0 && $0.limit == 100 })
    #expect(windows.count == 2)
}

@Test func kimiParsesBoosterWalletBalance() {
    // 实测 boosterWallet.balance 结构：amount/amountLeft 以 1e-8 元为单位（UNIT_CURRENCY）。
    let body: [String: Any] = [
        "boosterWallet": [
            "balance": ["amount": 20_000_000_000, "amountLeft": 5_149_500_900, "unit": "UNIT_CURRENCY"],
            "topupLimit": ["currency": "CNY"]
        ]
    ]
    let balances = KimiProvider.parseBalances(body)
    #expect(balances.count == 1)
    #expect(balances.first?.label == "加油包")
    #expect(balances.first?.currency == "CNY")
    #expect(balances.first?.amount == 51.495009)
}

@Test func planTierOrdersTokenPlanApiFree() {
    func snapshot(plan: String?, windows: [QuotaWindow] = [], balances: [MoneyBalance] = []) -> ProviderSnapshot {
        ProviderSnapshot(
            kind: .kimi, plan: plan, account: nil, windows: windows, balances: balances,
            tokenUsage: nil, requestCount: nil, updatedAt: Date(), message: nil
        )
    }
    let window = QuotaWindow(title: "周限额", used: 50, limit: 100, resetAt: nil)
    #expect(snapshot(plan: "Token Plan", windows: [window]).planTier == .tokenPlan)
    #expect(snapshot(plan: "API").planTier == .api)
    #expect(snapshot(plan: "Free").planTier == .free)
    #expect(snapshot(plan: nil, windows: [window]).planTier == .tokenPlan)
    #expect(snapshot(plan: nil).planTier == .free)
    // 三档排序关系：tokenPlan < api < free
    #expect(PlanTier.tokenPlan < PlanTier.api)
    #expect(PlanTier.api < PlanTier.free)
}

/// DeepSeek 模型维度：接口 series[] 按 model × api_key 展开，需按 model 分桶而非拍平。
@Test func deepSeekSplitsUsageByModel() {
    // 用「今天」的东八区零点做 bucket 时间，确保落在 periodStats 的近 30 天窗口内
    let bucketTime = todayStartUTC
    let amount: [String: Any] = [
        "code": 0, "data": ["biz_code": 0, "biz_data": [
            "bucket": 86400,
            "models": ["deepseek-chat", "deepseek-reasoner"],
            "series": [
                // 同一模型的两个 api_key：必须合并到同一个模型桶
                ["api_key": ["name": "key-a"], "model": "deepseek-chat",
                 "buckets": [["time": bucketTime, "usage": [
                    "PROMPT_CACHE_HIT_TOKEN": 100, "PROMPT_CACHE_MISS_TOKEN": 200,
                    "REQUEST": 5, "RESPONSE_TOKEN": 300]]]],
                ["api_key": ["name": "key-b"], "model": "deepseek-chat",
                 "buckets": [["time": bucketTime, "usage": [
                    "PROMPT_CACHE_HIT_TOKEN": 10, "PROMPT_CACHE_MISS_TOKEN": 20,
                    "REQUEST": 1, "RESPONSE_TOKEN": 30]]]],
                ["api_key": ["name": "key-a"], "model": "deepseek-reasoner",
                 "buckets": [["time": bucketTime, "usage": [
                    "PROMPT_CACHE_HIT_TOKEN": 0, "PROMPT_CACHE_MISS_TOKEN": 40,
                    "REQUEST": 2, "RESPONSE_TOKEN": 60]]]]
            ]
        ]]
    ]
    let payload: [String: Any] = ["/api/v0/usage/by_api_key/amount": amount]
    let web = DeepSeekProvider.parseWebPayload(payload)
    #expect(web != nil)
    // 总量口径不变（各模型求和）
    #expect(web?.tokenUsage == 760)
    #expect(web?.requestCount == 8)

    let day = east8DayKey(Date(timeIntervalSince1970: TimeInterval(bucketTime)))
    let byModel = web?.dailyTokensByModel ?? [:]
    // 同一模型的两个 key 合并：600 + 60
    #expect(byModel["deepseek-chat"]?[day] == 660)
    #expect(byModel["deepseek-reasoner"]?[day] == 100)
    // 模型之和 = 逐日总量
    let modelTotal = byModel.values.reduce(0) { $0 + $1.values.reduce(0, +) }
    let dailyTotal = (web?.dailyTokens ?? [:]).values.reduce(0, +)
    #expect(modelTotal == dailyTotal)

    // 组装成图表序列：过滤零用量、按合计降序
    let stats = DeepSeekProvider.periodStats(web?.dailyTokens ?? [:])
    let series = DeepSeekProvider.dailyModelSeries(byModel, days: stats.daily.map(\.day))
    #expect(series?.count == 2)
    #expect(series?.first?.model == "deepseek-chat")
    #expect(series?.first?.total == 660)
    #expect(series?.reduce(0) { $0 + $1.total } == dailyTotal)
}

/// 缺 model 字段的 series 归入 unknownModel，总量不变。
@Test func deepSeekModelFallsBackToUnknown() {
    let amount: [String: Any] = [
        "code": 0, "data": ["biz_code": 0, "biz_data": [
            "series": [["api_key": ["name": "k"], "buckets": [[
                "time": todayStartUTC,
                "usage": ["PROMPT_CACHE_HIT_TOKEN": 0, "PROMPT_CACHE_MISS_TOKEN": 70,
                          "REQUEST": 1, "RESPONSE_TOKEN": 30]]]]]
        ]]
    ]
    let web = DeepSeekProvider.parseWebPayload(["/api/v0/usage/by_api_key/amount": amount])
    #expect(web?.tokenUsage == 100)
    let day1 = east8DayKey(Date(timeIntervalSince1970: TimeInterval(todayStartUTC)))
    #expect(web?.dailyTokensByModel[CodexLocalLogs.unknownModel]?[day1] == 100)
}

@Test func kimiReadsMembershipFromAccountResponse() {
    #expect(KimiProvider.planName(in: ["user_level_name": "Allegretto"]) == "Allegretto")
    #expect(KimiProvider.planName(in: ["data": ["userInfo": ["userLevelName": "Moderato"]]]) == "Moderato")
    #expect(KimiProvider.planName(in: ["usage": ["limit": 100]]) == nil)
}

@Test func codexReadsAvailableResetCardsAndSubscriptionCredits() {
    let snapshot = CodexProvider.subscriptionSnapshot(payload: [
        "credits": ["balance": "0.00", "unlimited": false],
        "rate_limit_reset_credits": ["available_count": 2, "applicable_available_count": 1]
    ], token: "")
    #expect(snapshot.codexCreditBalance == .limited(0))
    #expect(snapshot.codexResetCount == 2)

    let missing = CodexProvider.subscriptionSnapshot(payload: [:], token: "")
    #expect(missing.codexCreditBalance == nil)
    #expect(missing.codexResetCount == nil)
}

@Test func kimiReadsSnakeCaseWalletFromCurrentUsageResponse() {
    let balances = KimiProvider.parseBalances([
        "booster_wallet": ["balance": ["amountLeft": "125000000"]]
    ])
    #expect(balances == [MoneyBalance(label: "加油包", amount: 1.25, currency: "CNY")])
}

@Test func codexUsesDurationToNameQuotaWindows() {
    let week = ["used_percent": 23, "limit_window_seconds": 604_800]
    let fiveHours = ["used_percent": 7, "limit_window_seconds": 18_000]
    let weeklyOnly = CodexProvider.subscriptionSnapshot(payload: [
        "rate_limit": ["primary_window": week]
    ], token: "")
    #expect(weeklyOnly.windows.map(\.title) == ["周限额"])

    let both = CodexProvider.subscriptionSnapshot(payload: [
        "rate_limit": ["primary_window": week, "secondary_window": fiveHours]
    ], token: "")
    #expect(both.windows.map(\.title) == ["周限额", "5 小时"])
    #expect(both.windows.map(\.used) == [23, 7])
}
