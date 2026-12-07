import Foundation

/// ZCode（智谱 Z.ai / BigModel GLM Coding Plan）额度与用量统计。
///
/// 凭据自动发现顺序：
/// 1. `~/.zcode/v2/provider_config.json`（优先 `zhipu-coding-plan-api-key` 规则，按 providerId 区分国际站 `api.z.ai` 与中国站 `open.bigmodel.cn`）；
/// 2. 进程环境变量 `ZAI_API_KEY`（国际站）或 `BIGMODEL_API_KEY` / `ZHIPU_API_KEY`（中国站）。
///
/// 接口实测口径（认证头为原始 `Authorization: <apiKey>`，不加 `Bearer` 前缀）：
/// - `GET /api/monitor/usage/quota/limit`：返回 `data.level`（如 `max`/`pro`/`lite`）与 `data.limits[]`：
///   - `TOKENS_LIMIT` + `unit=3, number=5` → 5 小时窗口百分比与 `nextResetTime`（毫秒）；
///   - `TOKENS_LIMIT` + `unit=6, number=1` → 周限额百分比与 `nextResetTime`（毫秒）；
///   - `TIME_LIMIT` + `unit=5, number=1` → 月度工具/MCP 配额（`currentValue / usage`）。
/// - `GET /api/monitor/usage/model-usage?startTime=...&endTime=...`（东八区时间字符串）：
///   - 跨多日区间自动返回按日 `x_time`（`yyyy-MM-dd`）与 `modelDataList[]`（各模型逐日 token）；
///   - 单日区间自动返回逐小时 `x_time`（`yyyy-MM-dd HH:00`）与 `modelDataList[]`（各模型逐小时 token）。
struct ZCodeProvider: QuotaProvider {
    let kind = ProviderKind.zcode

    struct Credential: Equatable, Sendable {
        let apiKey: String
        let baseURL: URL
        let providerLabel: String?
    }

    struct QuotaInfo: Equatable, Sendable {
        let plan: String?
        let windows: [QuotaWindow]
    }

    struct DailyUsageInfo: Equatable, Sendable {
        let today: Int
        let breakdown: TokenBreakdown
        let daily: [DailyTokenUsage]
        let byModel: [ModelTokenSeries]?
        let requestCount: Int?
    }

    struct HourlyUsageInfo: Equatable, Sendable {
        let hourly: [HourlyTokenUsage]
        let byModel: [ModelTokenSeries]?
    }

    static let internationalBaseURL = URL(string: "https://api.z.ai")!
    static let mainlandBaseURL = URL(string: "https://open.bigmodel.cn")!

    func fetch() async throws -> ProviderSnapshot {
        guard let cred = discoverCredential() else {
            throw QuotaError.notAuthenticated("未检测到 ZCode 登录")
        }

        let quotaPayload = try await requestJSON(
            url: cred.baseURL.appendingPathComponent("api/monitor/usage/quota/limit"),
            apiKey: cred.apiKey
        )
        let quota = Self.parseQuotaResponse(quotaPayload)

        let now = Date()
        var dailyInfo: DailyUsageInfo?
        var hourlyInfo: HourlyUsageInfo?
        var usageError: String?

        // 1) 近 30 天逐日 + 按模型拆分
        do {
            let (start, end) = Self.dailyQueryRange(now: now)
            let url = Self.modelUsageURL(base: cred.baseURL, startTime: start, endTime: end)
            let payload = try await requestJSON(url: url, apiKey: cred.apiKey)
            dailyInfo = Self.parseDailyUsage(payload, now: now)
        } catch {
            usageError = "用量趋势暂不可用（\(error.localizedDescription)）"
        }

        // 2) 今日逐小时 + 按模型拆分
        if let (start, end) = Self.todayHourlyQueryRange(now: now) {
            let url = Self.modelUsageURL(base: cred.baseURL, startTime: start, endTime: end)
            if let payload = try? await requestJSON(url: url, apiKey: cred.apiKey) {
                hourlyInfo = Self.parseHourlyUsage(payload, now: now)
            }
        }

        var snapshot = ProviderSnapshot(
            kind: .zcode,
            plan: quota.plan ?? cred.providerLabel ?? "Coding Plan",
            account: nil,
            windows: quota.windows,
            balances: [],
            tokenUsage: dailyInfo?.today,
            requestCount: dailyInfo?.requestCount,
            updatedAt: now,
            message: quota.windows.isEmpty ? (usageError ?? "服务未返回可展示额度") : usageError
        )
        if let dailyInfo {
            snapshot.tokenBreakdown = dailyInfo.breakdown
            snapshot.dailyTokens = dailyInfo.daily
            snapshot.allDailyTokens = dailyInfo.daily
            snapshot.allTimeTokens = dailyInfo.daily.reduce(0) { $0 + $1.tokens }
            snapshot.dailyTokensByModel = dailyInfo.byModel
        }
        if let hourlyInfo {
            snapshot.hourlyTokens = hourlyInfo.hourly
            snapshot.hourlyTokensByModel = hourlyInfo.byModel
        }
        return snapshot
    }

    // MARK: - 凭据发现

    private func discoverCredential() -> Credential? {
        let env = ProcessInfo.processInfo.environment
        let zcodeHome = env["ZCODE_HOME"].flatMap(Support.string)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zcode")

        let configURL = zcodeHome.appendingPathComponent("v2/provider_config.json")
        if FileManager.default.fileExists(atPath: configURL.path),
           let data = try? Data(contentsOf: configURL),
           let cred = Self.parseProviderConfig(data) {
            return cred
        }

        if let key = Support.string(env["ZAI_API_KEY"]) {
            return Credential(apiKey: key, baseURL: Self.internationalBaseURL, providerLabel: "Z.ai Coding Plan")
        }
        if let key = Support.string(env["BIGMODEL_API_KEY"] ?? env["ZHIPU_API_KEY"]) {
            return Credential(apiKey: key, baseURL: Self.mainlandBaseURL, providerLabel: "BigModel Coding Plan")
        }
        return nil
    }

    /// 解析 `~/.zcode/v2/provider_config.json`，优先提取 Coding Plan 凭据并识别区域端点。
    static func parseProviderConfig(_ data: Data) -> Credential? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let config = root["config"] as? [String: Any],
              let rulesContainer = config["providerConfigRules"] as? [String: Any],
              let rules = rulesContainer["providerRules"] as? [[String: Any]] else { return nil }

        var fallback: Credential?
        for rule in rules {
            let providerID = (Support.string(rule["providerId"]) ?? "").lowercased()
            let templateID = (Support.string(rule["templateId"]) ?? "").lowercased()
            let providerName = Support.string(rule["providerName"])
            guard let ruleConfig = rule["config"] as? [String: Any],
                  let access = ruleConfig["access"] as? [String: Any],
                  let apiKey = Support.string(access["apiKey"] ?? access["api_key"]) else { continue }

            let accessType = (Support.string(access["type"]) ?? "").lowercased()
            let combined = "\(providerID) \(templateID) \(providerName?.lowercased() ?? "")"
            let baseURL: URL
            if combined.contains("bigmodel") || combined.contains("cn")
                || (combined.contains("zhipu") && !combined.contains("zai") && !combined.contains("z.ai")) {
                baseURL = mainlandBaseURL
            } else {
                baseURL = internationalBaseURL
            }

            let credential = Credential(apiKey: apiKey, baseURL: baseURL, providerLabel: providerName)
            if accessType.contains("coding-plan") || combined.contains("coding") || providerID == "zai-api" {
                return credential
            }
            if fallback == nil { fallback = credential }
        }
        return fallback
    }

    // MARK: - 请求封装

    private func requestJSON(url: URL, apiKey: String) async throws -> Any {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        let (data, response) = try await Support.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw QuotaError.invalidResponse("未收到有效响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QuotaError.sessionExpired("ZCode 认证失败，请检查 Coding Plan 密钥")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw QuotaError.http(http.statusCode)
        }
        let parsed = try JSONSerialization.jsonObject(with: data)
        if let dict = parsed as? [String: Any],
           let code = Support.number(dict["code"]), Int(code) != 200, Int(code) != 0 {
            let msg = Support.string(dict["msg"] ?? dict["message"]) ?? "接口返回错误码 \(Int(code))"
            if Int(code) == 401 || Int(code) == 403 || Int(code) == 1001 {
                throw QuotaError.sessionExpired(msg)
            }
            throw QuotaError.invalidResponse(msg)
        }
        return parsed
    }

    // MARK: - 额度响应解析

    /// 解析 `/api/monitor/usage/quota/limit` 响应。
    static func parseQuotaResponse(_ payload: Any) -> QuotaInfo {
        let root = payload as? [String: Any] ?? [:]
        let data = (root["data"] as? [String: Any]) ?? root
        let plan = formatPlan(Support.string(data["level"] ?? data["plan"] ?? data["planName"]))

        var windows: [QuotaWindow] = []
        if let rows = data["limits"] as? [[String: Any]] {
            // TOKENS_LIMIT（5 小时 / 周限额）优先排在 TIME_LIMIT（MCP 工具限额）前面
            let sorted = rows.sorted { lhs, rhs in
                let lType = (Support.string(lhs["type"]) ?? "").uppercased()
                let rType = (Support.string(rhs["type"]) ?? "").uppercased()
                if lType == rType {
                    let lUnit = Int(Support.number(lhs["unit"]) ?? 99)
                    let rUnit = Int(Support.number(rhs["unit"]) ?? 99)
                    return lUnit < rUnit
                }
                return lType == "TOKENS_LIMIT"
            }

            for row in sorted {
                let type = (Support.string(row["type"]) ?? "").uppercased()
                let unit = Int(Support.number(row["unit"]) ?? 0)
                let number = Int(Support.number(row["number"]) ?? 0)
                let resetAt = Support.date(Support.firstValue(in: row, keys: ["nextResetTime", "resetTime", "reset_at"]))
                let title = windowTitle(type: type, unit: unit, number: number)

                if type == "TIME_LIMIT",
                   let total = Support.number(row["usage"]), total > 0,
                   let current = Support.number(row["currentValue"]) {
                    windows.append(QuotaWindow(title: title, used: current, limit: total, resetAt: resetAt))
                } else if let pct = Support.firstNumber(in: row, keys: ["percentage", "percent", "utilization"]),
                          pct.isFinite {
                    windows.append(QuotaWindow(title: title, used: pct, limit: 100, resetAt: resetAt))
                }
            }
        }
        return QuotaInfo(plan: plan, windows: windows)
    }

    private static func formatPlan(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "max": return "Coding Plan Max"
        case "pro": return "Coding Plan Pro"
        case "lite": return "Coding Plan Lite"
        case "start", "starter": return "Coding Plan Start"
        default: return "Coding Plan \(raw.capitalized)"
        }
    }

    private static func windowTitle(type: String, unit: Int, number: Int) -> String {
        if type == "TIME_LIMIT" {
            return unit == 5 ? "月度 MCP" : "工具限额"
        }
        switch unit {
        case 3: return number == 5 ? "5 小时" : "\(max(number, 1)) 小时"
        case 4: return number == 7 ? "周限额" : "\(max(number, 1)) 天"
        case 5: return number == 1 ? "月限额" : "\(max(number, 1)) 月"
        case 6: return number == 1 ? "周限额" : "\(max(number, 1)) 周"
        default: return "限额"
        }
    }

    // MARK: - 用量趋势解析（东八区口径）

    private static let east8TimeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private static let queryFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = east8TimeZone
        return f
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = east8TimeZone
        return f
    }()

    private static let hourKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.timeZone = east8TimeZone
        return f
    }()

    private static func dailyQueryRange(now: Date) -> (String, String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = east8TimeZone
        let todayStart = cal.startOfDay(for: now)
        let start = cal.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
        return (queryFormatter.string(from: start), queryFormatter.string(from: now))
    }

    private static func todayHourlyQueryRange(now: Date) -> (String, String)? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = east8TimeZone
        let todayStart = cal.startOfDay(for: now)
        return (queryFormatter.string(from: todayStart), queryFormatter.string(from: now))
    }

    private static func modelUsageURL(base: URL, startTime: String, endTime: String) -> URL {
        var comps = URLComponents(url: base.appendingPathComponent("api/monitor/usage/model-usage"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "startTime", value: startTime),
            URLQueryItem(name: "endTime", value: endTime)
        ]
        return comps.url!
    }

    /// 解析 30 天逐日 `model-usage` 响应（含按模型拆分的 `modelDataList`）。
    static func parseDailyUsage(_ payload: Any, now: Date = Date()) -> DailyUsageInfo? {
        let root = payload as? [String: Any] ?? [:]
        guard let data = (root["data"] as? [String: Any]) ?? (root["x_time"] != nil ? root : nil),
              let xTime = data["x_time"] as? [String],
              let rawTokens = data["tokensUsage"] as? [Any],
              !xTime.isEmpty else { return nil }

        var perDay: [String: Int] = [:]
        for (idx, label) in xTime.enumerated() where idx < rawTokens.count {
            let dayKey = String(label.prefix(10))
            let val = Int(max(0, Support.number(rawTokens[idx]) ?? 0))
            perDay[dayKey, default: 0] += val
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = east8TimeZone
        let todayStart = cal.startOfDay(for: now)
        let last7Start = cal.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
        let last30Start = cal.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
        let todayKey = dayKeyFormatter.string(from: todayStart)
        let last7Key = dayKeyFormatter.string(from: last7Start)
        let last30Key = dayKeyFormatter.string(from: last30Start)

        var today = 0, last7 = 0, last30 = 0
        for (day, tokens) in perDay {
            if day >= last30Key { last30 += tokens }
            if day >= last7Key { last7 += tokens }
            if day == todayKey { today += tokens }
        }

        let daily: [DailyTokenUsage] = (0..<30).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: offset, to: last30Start) else { return nil }
            return DailyTokenUsage(day: day, tokens: perDay[dayKeyFormatter.string(from: day)] ?? 0)
        }

        var modelSeries: [ModelTokenSeries] = []
        if let models = data["modelDataList"] as? [[String: Any]] {
            for item in models {
                guard let name = Support.string(item["modelName"]),
                      let arr = item["tokensUsage"] as? [Any] else { continue }
                var modelPerDay: [String: Int] = [:]
                for (idx, label) in xTime.enumerated() where idx < arr.count {
                    let dayKey = String(label.prefix(10))
                    modelPerDay[dayKey, default: 0] += Int(max(0, Support.number(arr[idx]) ?? 0))
                }
                let points = daily.map { day in
                    DailyTokenUsage(day: day.day, tokens: modelPerDay[dayKeyFormatter.string(from: day.day)] ?? 0)
                }
                let series = ModelTokenSeries(model: name, points: points)
                if series.total > 0 { modelSeries.append(series) }
            }
            modelSeries.sort { $0.total > $1.total }
        }

        let totalUsage = data["totalUsage"] as? [String: Any]
        let reqCount = Support.number(totalUsage?["totalModelCallCount"]).map(Int.init)
        return DailyUsageInfo(
            today: today,
            breakdown: TokenBreakdown(today: today, last7: last7, last30: last30),
            daily: daily,
            byModel: modelSeries.isEmpty ? nil : modelSeries,
            requestCount: reqCount
        )
    }

    /// 解析今日逐小时 `model-usage` 响应（`x_time` 为东八区 `yyyy-MM-dd HH:00`）。
    static func parseHourlyUsage(_ payload: Any, now: Date = Date()) -> HourlyUsageInfo? {
        let root = payload as? [String: Any] ?? [:]
        guard let data = (root["data"] as? [String: Any]) ?? (root["x_time"] != nil ? root : nil),
              let xTime = data["x_time"] as? [String],
              let rawTokens = data["tokensUsage"] as? [Any],
              !xTime.isEmpty else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = east8TimeZone
        let todayKey = dayKeyFormatter.string(from: cal.startOfDay(for: now))

        var perHour: [Date: Int] = [:]
        var orderedHours: [Date] = []
        for (idx, label) in xTime.enumerated() where idx < rawTokens.count {
            guard label.hasPrefix(todayKey), let hour = hourKeyFormatter.date(from: label) else { continue }
            let val = Int(max(0, Support.number(rawTokens[idx]) ?? 0))
            if perHour[hour] == nil { orderedHours.append(hour) }
            perHour[hour, default: 0] += val
        }
        orderedHours.sort()
        guard !orderedHours.isEmpty else { return nil }

        let hourly = orderedHours.map { HourlyTokenUsage(hour: $0, tokens: perHour[$0] ?? 0) }
        var byModel: [ModelTokenSeries] = []
        if let models = data["modelDataList"] as? [[String: Any]] {
            for item in models {
                guard let name = Support.string(item["modelName"]),
                      let arr = item["tokensUsage"] as? [Any] else { continue }
                var modelPerHour: [Date: Int] = [:]
                for (idx, label) in xTime.enumerated() where idx < arr.count {
                    guard label.hasPrefix(todayKey), let hour = hourKeyFormatter.date(from: label) else { continue }
                    modelPerHour[hour, default: 0] += Int(max(0, Support.number(arr[idx]) ?? 0))
                }
                let points = orderedHours.map { DailyTokenUsage(day: $0, tokens: modelPerHour[$0] ?? 0) }
                let series = ModelTokenSeries(model: name, points: points)
                if series.total > 0 { byModel.append(series) }
            }
            byModel.sort { $0.total > $1.total }
        }
        return HourlyUsageInfo(hourly: hourly, byModel: byModel.isEmpty ? nil : byModel)
    }
}
