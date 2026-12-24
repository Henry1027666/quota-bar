import Foundation

struct KimiProvider: QuotaProvider {
    let kind = ProviderKind.kimi

    func fetch() async throws -> ProviderSnapshot {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".kimi-code/credentials/kimi-code.json"),
            home.appendingPathComponent(".kimi/credentials/kimi-code.json")
        ]
        let credentials = candidates.compactMap { url -> (URL, [String: Any])? in
            guard FileManager.default.fileExists(atPath: url.path),
                  let value = try? Support.dictionary(at: url) else { return nil }
            return (url, value)
        }.sorted {
            let lhs = Support.date($0.1["expires_at"] ?? $0.1["expiresAt"]) ?? .distantPast
            let rhs = Support.date($1.1["expires_at"] ?? $1.1["expiresAt"]) ?? .distantPast
            return lhs > rhs
        }
        guard !credentials.isEmpty else {
            throw QuotaError.notAuthenticated("未检测到 Kimi Code 登录")
        }

        for (url, credential) in credentials {
            guard let token = Support.string(credential["access_token"] ?? credential["accessToken"]) else { continue }
            // access_token 已过期或即将过期：先用 refresh_token 刷新（Kimi CLI 亦是此机制）。
            var effectiveToken = token
            if Self.isExpiring(credential), let refreshed = await Self.refreshCredential(at: url) {
                effectiveToken = refreshed
            }
            do {
                return withLocalTokenStats(try await fetchSnapshot(token: effectiveToken, credentialURL: url))
            } catch QuotaError.http(401) {
                // 401：刷新后再试一次
                if let refreshed = await Self.refreshCredential(at: url) {
                    do {
                        return withLocalTokenStats(try await fetchSnapshot(token: refreshed, credentialURL: url))
                    } catch QuotaError.http(401) {
                        continue
                    }
                }
                continue
            }
        }

        // 存在凭据但全部失效：显示「登录已过期」卡片，而不是从面板中悄悄隐藏。
        throw QuotaError.sessionExpired("Kimi 登录已过期，请重新登录")
    }

    /// access_token 是否已过期或在 5 分钟缓冲期内即将过期。
    private static func isExpiring(_ credential: [String: Any]) -> Bool {
        guard let exp = Support.number(credential["expires_at"] ?? credential["expiresAt"]) else { return false }
        return exp - Date().timeIntervalSince1970 < 300
    }

    /// Kimi 接口不返回 token 计数，本地会话日志提供逐小时、逐日与全历史精确统计。
    private func withLocalTokenStats(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kimi-code/sessions")
        let totals = KimiCodeLocalLogs.tokenTotals(sessionsRoot: root)
        let allDaily = KimiCodeLocalLogs.allDailyTokens(sessionsRoot: root)
        guard !allDaily.isEmpty else { return snapshot }
        var result = snapshot
        result.tokenUsage = totals.today
        result.tokenBreakdown = TokenBreakdown(today: totals.today, last7: totals.last7, last30: totals.last30)
        result.dailyTokens = Array(allDaily.suffix(30))
        result.allDailyTokens = allDaily
        result.allTimeTokens = allDaily.reduce(0) { $0 + $1.tokens }
        result.hourlyTokens = KimiCodeLocalLogs.hourlyTokens(sessionsRoot: root)
        return result
    }

    /// 用 refresh_token 刷新 access_token 并原子写回凭据文件（保持 600 权限）；成功返回新 token。
    private static func refreshCredential(at url: URL) async -> String? {
        guard let data = try? Data(contentsOf: url),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let refreshToken = Support.string(dict["refresh_token"]) else { return nil }
        var request = URLRequest(url: URL(string: "https://auth.kimi.com/api/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // urlQueryAllowed 包含 &/=/+，直接用于 form value 会拆坏表单，需剔除后编码。
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
        let encodedToken = refreshToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? refreshToken
        let form = "client_id=17e5f671-d194-4dfb-9706-5516cb48c098&grant_type=refresh_token&refresh_token=\(encodedToken)"
        request.httpBody = Data(form.utf8)
        guard let (data, response) = try? await Support.session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let newToken = Support.string(result["access_token"]) else { return nil }
        dict["access_token"] = newToken
        if let newRefresh = Support.string(result["refresh_token"]) { dict["refresh_token"] = newRefresh }
        if let expiresIn = Support.number(result["expires_in"]) {
            dict["expires_at"] = Date().timeIntervalSince1970 + expiresIn
        }
        if let payload = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) {
            if (try? payload.write(to: url, options: .atomic)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        return newToken
    }

    private func fetchSnapshot(token: String, credentialURL: URL) async throws -> ProviderSnapshot {
        let headers = kimiHeaders(home: credentialURL.deletingLastPathComponent().deletingLastPathComponent())
        let payload = try await Support.jsonRequest(
            URL(string: "https://api.kimi.com/coding/v1/usages")!,
            bearer: token,
            headers: headers
        )
        let root = payload as? [String: Any] ?? [:]
        let body = (root["data"] as? [String: Any]) ?? root
        let windows = Self.parseKimiWindows(body)
        var balances = Self.parseBalances(body)
        if let balance = await fetchPlatformBalance() {
            balances.append(balance)
        }
        let user = (body["userInfo"] as? [String: Any]) ?? (body["user"] as? [String: Any])
        var plan = Self.planName(in: root)
        if plan == nil,
           let profile = try? await Support.jsonRequest(
               URL(string: "https://api.kimi.com/coding/v1/me")!,
               bearer: token,
               headers: headers,
               timeout: 4
           ) as? [String: Any] {
            plan = Self.planName(in: profile)
        }

        return ProviderSnapshot(
            kind: kind,
            plan: plan,
            account: user.flatMap { Support.firstString(in: $0, keys: ["email", "nickname", "username"]) },
            windows: windows,
            balances: balances,
            tokenUsage: intValue(in: body, keys: ["token_usage", "total_tokens", "tokens_used"]),
            requestCount: intValue(in: body, keys: ["request_count", "requests", "total_requests"]),
            updatedAt: Date(),
            message: windows.isEmpty && balances.isEmpty ? "服务未返回可展示额度" : nil
        )
    }

    private func fetchPlatformBalance() async -> MoneyBalance? {
        let environment = ProcessInfo.processInfo.environment
        guard let apiKey = Support.string(environment["MOONSHOT_API_KEY"]) else { return nil }

        let international = environment["MOONSHOT_API_REGION"] == "international"
        let url = international
            ? URL(string: "https://api.moonshot.ai/v1/users/me/balance")!
            : URL(string: "https://api.moonshot.cn/v1/users/me/balance")!
        guard let response = try? await Support.jsonRequest(url, bearer: apiKey, timeout: 4) as? [String: Any],
              Support.bool(response["status"]) ?? (Support.number(response["code"]) == 0),
              let data = response["data"] as? [String: Any],
              let amount = Support.number(data["available_balance"]),
              amount.isFinite else { return nil }
        return MoneyBalance(label: "API 余额", amount: amount, currency: international ? "USD" : "CNY")
    }

    static func planName(in response: [String: Any]) -> String? {
        let body = (response["data"] as? [String: Any]) ?? response
        let user = (body["userInfo"] as? [String: Any]) ?? (body["user"] as? [String: Any]) ?? [:]
        let keys = ["plan_name", "planName", "user_level_name", "userLevelName", "membership", "tier"]
        return Support.firstString(in: body, keys: keys) ?? Support.firstString(in: user, keys: keys)
    }

    /// 解析加油包（Extra Usage）余额。
    /// 实测 boosterWallet.balance.unit = UNIT_CURRENCY，以 1e-8 元为最小单位
    /// （如 amount=20000000000 → ¥200，amountLeft=5149500900 → ¥51.50，符合充值上限 ¥10,000）。
    static func parseBalances(_ body: [String: Any]) -> [MoneyBalance] {
        let extra = (body["extra_usage"] as? [String: Any]) ?? (body["extraUsage"] as? [String: Any])
        let extraCents = extra.flatMap { Support.firstNumber(in: $0, keys: ["balance_cents", "balanceCents"]) }
        let boosterWallet = (body["booster_wallet"] as? [String: Any]) ?? (body["boosterWallet"] as? [String: Any])
        let boosterBalance = boosterWallet?["balance"] as? [String: Any]
        let boosterYuan = boosterBalance
            .flatMap { Support.firstNumber(in: $0, keys: ["amountLeft", "amount_left"]) }
            .map { $0 * 1e-8 }
        let currency = extra.flatMap { Support.firstString(in: $0, keys: ["currency"]) }
            ?? (boosterWallet?["topupLimit"] as? [String: Any]).flatMap { Support.firstString(in: $0, keys: ["currency"]) }
            ?? "CNY"
        var balances: [MoneyBalance] = []
        if let boosterYuan { balances.append(MoneyBalance(label: "加油包", amount: boosterYuan, currency: currency)) }
        if let extraCents { balances.append(MoneyBalance(label: "Extra Usage", amount: extraCents / 100, currency: currency)) }
        return balances
    }

    private func kimiHeaders(home: URL) -> [String: String] {
        let device = (try? String(contentsOf: home.appendingPathComponent("device_id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        return ["X-Msh-Platform": "kimi_cli", "X-Msh-Version": "quota-bar", "X-Msh-Device-Id": device]
    }

    /// Kimi 接口返回结构（实测）：
    /// - `usages` 字典：明确的周期额度，如 `limit_5h` / `limit_week` / `limit_month_total` / `limit_month_code`，
    ///   每项含 `used_ratio`（0~1）与 `reset_time`，是判断周期最可靠的数据源。
    /// - `limits` 数组：各时间窗口，如 `[{ "window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"}, "detail": {"limit": 100, "used": 11, "resetTime": ...} }]`（300 分钟 → 5 小时）
    /// - 顶层 `usage`：周期性套餐额度（周/月限额），如 `{ "limit": 100, "used": 98, "resetTime": "下周一/下月" }`
    /// 注意：额度用满时接口可能不再返回 `detail.used`，只返回 `remaining`，需用 limit - remaining 推算。
    /// 解析优先级：usages → limits → 顶层 usage；同周期窗口不重复添加。
    static func parseKimiWindows(_ body: [String: Any]) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []

        // 1) usages 字典：明确的周期额度（limit_5h / limit_week / limit_month_total 等）
        let usageWindows: [QuotaWindow]
        if let usages = body["usages"] as? [String: Any] {
            usageWindows = Self.parseUsages(usages)
            windows += usageWindows
        } else {
            usageWindows = []
        }

        // 2) limits 数组：具体时间窗口（300 分钟 → 5 小时等），补充 usages 未覆盖的窗口
        if let rows = body["limits"] as? [[String: Any]] {
            for row in rows {
                let window = row["window"] as? [String: Any]
                let detail = row["detail"] as? [String: Any]
                guard let detail, let used = usedAmount(in: detail),
                      let limit = Support.firstNumber(in: detail, keys: ["limit", "total"]), limit > 0 else { continue }
                let duration = Support.firstNumber(in: window ?? [:], keys: ["duration"]) ?? 0
                let timeUnit = Support.firstString(in: window ?? [:], keys: ["timeUnit", "time_unit"])?.lowercased() ?? ""
                let title = Self.windowTitle(duration: duration, timeUnit: timeUnit)
                let reset = Support.date(Support.firstValue(in: detail, keys: ["resetTime", "reset_time", "resets_at"]))
                if !windows.contains(where: { $0.title == title }) {
                    windows.append(QuotaWindow(title: title, used: used, limit: limit, resetAt: reset))
                }
            }
        }

        // 3) 顶层 usage：兜底周期性套餐额度，仅在 usages 未返回任何窗口时补充。
        if usageWindows.isEmpty,
           let usage = body["usage"] as? [String: Any],
           let used = usedAmount(in: usage),
           let limit = Support.firstNumber(in: usage, keys: ["limit", "total"]), limit > 0 {
            let reset = Support.date(Support.firstValue(in: usage, keys: ["resetTime", "reset_time", "resets_at"]))
            let title = Self.periodicTitle(resetAt: reset)
            if !windows.contains(where: { $0.title == title }) {
                windows.append(QuotaWindow(title: title, used: used, limit: limit, resetAt: reset))
            }
        }

        // 4) 兜底：以上结构都没有时，尝试通用解析
        if windows.isEmpty {
            windows = Support.parseGenericWindows(body, preferredLabels: [
                "five": "5 小时", "5h": "5 小时", "week": "周限额", "month": "月限额"
            ])
        }

        var seen = Set<String>()
        return windows.filter { seen.insert("\($0.title)-\($0.resetAt?.timeIntervalSince1970 ?? 0)").inserted }
    }

    /// `usages` 字典键到窗口标题的映射，按优先级排列；同标题只取第一个命中的键。
    /// 例如同时存在 limit_month_total 与 limit_month_code 时，优先展示 total。
    private static let usageWindowKeys: [(key: String, title: String)] = [
        ("limit_5h", "5 小时"),
        ("limit_week", "周限额"),
        ("limit_weekly", "周限额"),
        ("limit_month_total", "月限额"),
        ("limit_month_code", "月限额"),
        ("limit_month", "月限额")
    ]

    /// 解析 usages 字典：used_ratio 为 0~1 的已用比例，统一转成百分比窗口。
    private static func parseUsages(_ usages: [String: Any]) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []
        var claimedTitles = Set<String>()
        for (key, title) in usageWindowKeys {
            guard !claimedTitles.contains(title),
                  let row = usages[key] as? [String: Any],
                  let ratio = Support.firstNumber(in: row, keys: ["used_ratio", "usedRatio"]),
                  ratio.isFinite else { continue }
            let reset = Support.date(Support.firstValue(in: row, keys: ["reset_time", "resetTime", "reset_at"]))
            let used = min(max(ratio * 100, 0), 100)
            windows.append(QuotaWindow(title: title, used: used, limit: 100, resetAt: reset))
            claimedTitles.insert(title)
        }
        return windows
    }

    /// 顶层 usage 未携带 window 时长，按 resetTime 距离当前时间的远近推断周期：
    /// 超过 10 天视为月限额，否则视为周限额；resetTime 缺失或已过期时默认周限额。
    private static func periodicTitle(resetAt: Date?) -> String {
        guard let resetAt else { return "周限额" }
        let interval = resetAt.timeIntervalSince(Date())
        return interval > 10 * 86_400 ? "月限额" : "周限额"
    }

    /// 从额度明细提取已用量：优先 used/usage；额度用满时接口可能只返回 remaining，此时用 limit - remaining 推算。
    private static func usedAmount(in detail: [String: Any]) -> Double? {
        if let used = Support.firstNumber(in: detail, keys: ["used", "usage"]) { return used }
        if let limit = Support.firstNumber(in: detail, keys: ["limit", "total"]),
           let remaining = Support.firstNumber(in: detail, keys: ["remaining", "left"]) {
            return limit - remaining
        }
        return nil
    }

    private static func windowTitle(duration: Double, timeUnit: String) -> String {
        if timeUnit.contains("month") { return "月限额" }
        if timeUnit.contains("week") { return "周限额" }
        if timeUnit.contains("day") {
            if duration >= 28 { return "月限额" }
            if duration == 7 { return "周限额" }
            return "\(Int(duration)) 天"
        }
        if timeUnit.contains("minute"), duration == 300 { return "5 小时" }
        if timeUnit.contains("hour"), duration == 5 { return "5 小时" }
        if timeUnit.contains("minute") { return "\(Int(duration)) 分钟" }
        if timeUnit.contains("hour") { return "\(Int(duration)) 小时" }
        return "额度"
    }

    private func intValue(in dictionary: [String: Any], keys: [String]) -> Int? {
        Support.firstNumber(in: dictionary, keys: keys).map(Int.init)
    }
}

struct DeepSeekProvider: QuotaProvider {
    let kind = ProviderKind.deepSeek

    func fetch() async throws -> ProviderSnapshot {
        // 唯一凭据来源：DSH（DeepSeek Harness）的本地登录态。
        // 用户在 DSH 里登录后即可自动统计，本应用不再要求单独登录。
        guard let dshToken = DSHDeepSeekAccount.token() else {
            throw QuotaError.notAuthenticated("未检测到 DeepSeek 登录（请在 DeepSeek Harness 中登录）")
        }

        var balances: [MoneyBalance] = []
        var dailyCosts: [DailyCost] = []

        // 账户与用量统计：全部走 platform.deepseek.com 的 /api/v0 接口。
        var tokenUsage: Int?
        var requestCount: Int?
        var tokenBreakdown: TokenBreakdown?
        var dailyTokens: [DailyTokenUsage]?
        var hourlyTokens: [HourlyTokenUsage]?
        /// 逐日 / 逐小时序列的模型维度（单厂商曲线图用）
        var dailyByModel: [ModelTokenSeries]?
        var hourlyByModel: [ModelTokenSeries]?
        var message: String?
        do {
            Log.append("DS", "使用 DSH 账户凭据拉取用量接口")
            let web = try await fetchWebUsage(dshToken: dshToken)
            applyWeb(web, to: &balances, &tokenUsage, &requestCount)
            dailyCosts = web.dailyCosts
            // amount 接口返回近 30 天逐日 bucket + 今日逐小时 bucket：
            // 卡片展示今日值，并补齐精确周期分解与逐日/逐小时趋势。
            if !web.dailyTokens.isEmpty {
                let stats = Self.periodStats(web.dailyTokens)
                tokenUsage = stats.today
                tokenBreakdown = stats.breakdown
                dailyTokens = stats.daily
                // 模型维度：按同一条近 30 天日期轴铺成逐日序列（缺失日期补 0），
                // 与 dailyTokens 口径一致，供单厂商曲线图叠加各模型细线。
                dailyByModel = Self.dailyModelSeries(
                    web.dailyTokensByModel, days: stats.daily.map(\.day)
                )
            }
            if !web.hourlyTokens.isEmpty {
                hourlyTokens = web.hourlyTokens
                hourlyByModel = Self.hourlyModelSeries(
                    web.hourlyTokensByModel, hours: web.hourlyTokens.map(\.hour)
                )
            }
            Log.append("DS", "用量接口成功: balances=\(web.balances.count) tokens=\(String(describing: web.tokenUsage)) req=\(String(describing: web.requestCount))")
            if web.isEmpty { message = "网页用量接口未返回数据" }
        } catch let QuotaError.sessionExpired(msg) {
            Log.append("DS", "用量接口 → 登录过期: \(msg)")
            message = msg
        } catch {
            Log.append("DS", "用量接口 → 失败: \(error.localizedDescription)")
            message = "用量统计不可用（\(error.localizedDescription)）"
        }

        // DSH 本地日志补齐平台接口看不到的 provider，以及平台近 30 天之前的全历史。
        var allDailyTokens = dailyTokens
        let dshRoot = DSHSessionLogs.sessionsRoot()
        if let dsh = Self.collectDSHUsage(root: dshRoot, days: 365, now: Date()) {
            Log.append("DS", "DSH 其它 provider 用量: today=\(dsh.today) tokens, 历史 \(dsh.allDaily.count) 天, 模型 \(dsh.byModel?.count ?? 0) 个")
            tokenUsage = (tokenUsage ?? 0) + dsh.today
            tokenBreakdown = Self.mergeBreakdown(tokenBreakdown, dsh.breakdown)
            allDailyTokens = Self.mergeDaily(allDailyTokens, dsh.allDaily)
            dailyTokens = Self.mergeDaily(dailyTokens, dsh.daily)
            dailyByModel = Self.mergeModelSeries(dailyByModel, dsh.byModel)
            // 逐小时序列：平台侧只有今天有数，DSH 侧也补上今天的逐小时
            if !dsh.hourly.isEmpty, let existing = hourlyTokens {
                hourlyTokens = Self.mergeHourly(existing, dsh.hourly)
            } else if hourlyTokens == nil, dsh.today > 0 {
                hourlyTokens = dsh.hourly
            }
        }

        var snapshot = ProviderSnapshot(
            kind: kind, plan: "API", account: nil, windows: [], balances: balances,
            tokenUsage: tokenUsage, requestCount: requestCount, updatedAt: Date(),
            message: message ?? (balances.isEmpty ? "服务未返回余额" : nil)
        )
        snapshot.dailyCosts = dailyCosts
        snapshot.tokenBreakdown = tokenBreakdown
        snapshot.dailyTokens = dailyTokens
        snapshot.hourlyTokens = hourlyTokens
        snapshot.dailyTokensByModel = dailyByModel
        snapshot.hourlyTokensByModel = hourlyByModel
        snapshot.allDailyTokens = allDailyTokens
        snapshot.allTimeTokens = allDailyTokens?.reduce(0) { $0 + $1.tokens }
        return snapshot
    }

    // MARK: - DSH 其它 provider 用量合并

    /// DSH 用量的一次采集结果（按日口径，与平台的日序列同轴）。
    struct DSHUsage {
        let today: Int
        let breakdown: TokenBreakdown
        let daily: [DailyTokenUsage]
        let allDaily: [DailyTokenUsage]
        let byModel: [ModelTokenSeries]?
        let hourly: [HourlyTokenUsage]
    }

    /// 读 DSH 本地会话日志：非官方 provider 全时段计入；官方 provider 只计入
    /// 平台 30 天覆盖之外的历史（`includeOfficialBefore` = 今天-29 天起点），
    /// 窗口内仍由平台接口统计，避免重复。得到近 days 天逐日用量、
    /// 今日/近7天/近30天合计（不含官方，与平台互补不重叠）、今日逐小时、以及模型维度。
    /// 无数据时返回 nil（不影响平台口径）。
    static func collectDSHUsage(root: URL, days: Int, now: Date) -> DSHUsage? {
        guard let breakdown = DSHSessionLogs.tokenTotals(root: root, now: now) else { return nil }
        let cal = Calendar(identifier: .gregorian)
        let officialCutoff = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now))
        let daily = DSHSessionLogs.dailyTokens(
            root: root, days: days, includeOfficialBefore: officialCutoff, now: now)
        let allDaily = DSHSessionLogs.allDailyTokens(
            root: root, includeOfficialBefore: officialCutoff, now: now)
        guard allDaily.contains(where: { $0.tokens > 0 }) else { return nil }
        let byModel = DSHSessionLogs.dailyTokensByModel(
            root: root, days: days, includeOfficialBefore: officialCutoff, now: now)
        let hourly = DSHSessionLogs.hourlyTokens(root: root, on: now, now: now)
        return DSHUsage(
            today: breakdown.today,
            breakdown: breakdown,
            daily: daily,
            allDaily: allDaily,
            byModel: byModel.isEmpty ? nil : byModel,
            hourly: hourly
        )
    }

    /// 逐小时序列相加（同小时相加，按时间升序）。
    static func mergeHourly(_ lhs: [HourlyTokenUsage], _ rhs: [HourlyTokenUsage]) -> [HourlyTokenUsage] {
        var merged: [Date: Int] = [:]
        for item in lhs { merged[item.hour] = item.tokens }
        for item in rhs { merged[item.hour, default: 0] += item.tokens }
        return merged.keys.sorted().map { HourlyTokenUsage(hour: $0, tokens: merged[$0] ?? 0) }
    }

    /// 两个来源的周期分解相加（任一侧缺失时取另一侧）。
    static func mergeBreakdown(_ lhs: TokenBreakdown?, _ rhs: TokenBreakdown) -> TokenBreakdown {
        guard let lhs else { return rhs }
        return TokenBreakdown(
            today: lhs.today + rhs.today,
            last7: lhs.last7 + rhs.last7,
            last30: lhs.last30 + rhs.last30
        )
    }

    /// 逐日序列相加：以两侧日期轴的并集重铺，同一天相加。任一侧缺失时取另一侧。
    static func mergeDaily(_ lhs: [DailyTokenUsage]?, _ rhs: [DailyTokenUsage]) -> [DailyTokenUsage] {
        guard let lhs, !lhs.isEmpty else { return rhs }
        var merged: [Date: Int] = [:]
        // 先铺较长的轴（平台侧固定 30 天），保证日期顺序与覆盖范围稳定
        let (long, short) = lhs.count >= rhs.count ? (lhs, rhs) : (rhs, lhs)
        for item in long { merged[item.day] = item.tokens }
        for item in short { merged[item.day, default: 0] += item.tokens }
        return merged.keys.sorted().map { DailyTokenUsage(day: $0, tokens: merged[$0] ?? 0) }
    }

    /// 模型序列相加：同名模型跨来源合并，按合计降序。任一侧缺失时取另一侧。
    static func mergeModelSeries(_ lhs: [ModelTokenSeries]?, _ rhs: [ModelTokenSeries]?) -> [ModelTokenSeries]? {
        switch (lhs, rhs) {
        case (nil, nil): return nil
        case (let l?, nil): return l
        case (nil, let r?): return r
        case (let l?, let r?):
            var byName: [String: [Date: Int]] = [:]
            for series in l + r {
                for point in series.points {
                    byName[series.model, default: [:]][point.day, default: 0] += point.tokens
                }
            }
            let merged = byName.compactMap { model, perDay -> ModelTokenSeries? in
                let points = perDay.keys.sorted().map { DailyTokenUsage(day: $0, tokens: perDay[$0] ?? 0) }
                let series = ModelTokenSeries(model: model, points: points)
                return series.total > 0 ? series : nil
            }
            .sorted { $0.total > $1.total }
            return merged.isEmpty ? nil : merged
        }
    }

    private func applyWeb(_ web: WebUsage, to balances: inout [MoneyBalance],
                          _ tokenUsage: inout Int?, _ requestCount: inout Int?) {
        balances.append(contentsOf: web.balances)
        tokenUsage = web.tokenUsage
        requestCount = web.requestCount
    }

    /// 把「模型 → 东八区 day key → tokens」铺成与 dailyTokens 同轴的逐日序列。
    /// 只保留窗口内有数据的模型，按合计降序；无数据返回 nil。
    static func dailyModelSeries(_ byModel: [String: [String: Int]], days: [Date]) -> [ModelTokenSeries]? {
        guard !byModel.isEmpty, !days.isEmpty else { return nil }
        let series = byModel.compactMap { model, perDay -> ModelTokenSeries? in
            let points = days.map { day in
                DailyTokenUsage(day: day, tokens: perDay[dayKeyFormatter.string(from: day)] ?? 0)
            }
            let series = ModelTokenSeries(model: model, points: points)
            return series.total > 0 ? series : nil
        }
        .sorted { $0.total > $1.total }
        return series.isEmpty ? nil : series
    }

    /// 把「模型 → 小时 epoch → tokens」铺成与 hourlyTokens 同轴的逐小时序列。
    static func hourlyModelSeries(_ byModel: [String: [Int: Int]], hours: [Date]) -> [ModelTokenSeries]? {
        guard !byModel.isEmpty, !hours.isEmpty else { return nil }
        let series = byModel.compactMap { model, perHour -> ModelTokenSeries? in
            let points = hours.map { hour in
                DailyTokenUsage(day: hour, tokens: perHour[Int(hour.timeIntervalSince1970)] ?? 0)
            }
            let series = ModelTokenSeries(model: model, points: points)
            return series.total > 0 ? series : nil
        }
        .sorted { $0.total > $1.total }
        return series.isEmpty ? nil : series
    }

    // MARK: - 网页端用量（platform.deepseek.com，需登录态）

    private static let endpointSummary = "/api/v0/users/get_user_summary"
    private static let endpointAmount = "/api/v0/usage/by_api_key/amount"
    private static let endpointCost = "/api/v0/usage/by_api_key/cost"

    struct WebUsage: Sendable {
        var balances: [MoneyBalance] = []
        var dailyCosts: [DailyCost] = []
        var tokenUsage: Int?
        var requestCount: Int?
        /// 逐日 token 数（东八区 "yyyy-MM-dd" → tokens），来自 amount 接口的逐日 bucket。
        var dailyTokens: [String: Int] = [:]
        /// 逐日 token 数按模型拆分（模型名 → 东八区 "yyyy-MM-dd" → tokens）。
        /// 接口的 series[] 本就按 model × api_key 展开，旧实现直接拍平求和丢掉了这个维度。
        var dailyTokensByModel: [String: [String: Int]] = [:]
        /// 今日逐小时 token 数（范围缩到一天时 amount 接口自动返回 3600s bucket，实测）。
        var hourlyTokens: [HourlyTokenUsage] = []
        /// 今日逐小时 token 数按模型拆分（模型名 → 小时起点 epoch → tokens）。
        var hourlyTokensByModel: [String: [Int: Int]] = [:]
        var isEmpty: Bool { balances.isEmpty && tokenUsage == nil && requestCount == nil }
    }

    /// 解析内嵌会话收集的三个接口响应体（键为 endpoint path）。
    static func parseWebPayload(_ payload: [String: Any]) -> WebUsage? {
        var result = WebUsage()
        if let summary = payload[endpointSummary] {
            parseSummary(summary, into: &result)
        }
        if let amount = payload[endpointAmount] {
            parseAmount(amount, into: &result)
        }
        if let cost = payload[endpointCost] {
            parseCost(cost, into: &result)
        }
        return result.isEmpty ? nil : result
    }

    /// 用 DSH 账户凭据拉取三接口。
    ///
    /// 注意：DSH 的 token 不是 JWT，也不能走 `Authorization: Bearer`
    /// （实测返回 `code 40003 invalid token`），必须用它自己的自定义头 `x-dsh-auth-token`
    /// （对齐 DSH `@deepseek-ai/dsh-deepseek-account-platform` 的 accountHeaders()）。
    private func fetchWebUsage(dshToken: String) async throws -> WebUsage {
        try await fetchUsageEndpoints(auth: { request in
            request.setValue(dshToken, forHTTPHeaderField: "x-dsh-auth-token")
        })
    }

    /// 三个 /api/v0 接口的共同拉取逻辑，认证方式由 auth 闭包注入。
    /// 数据口径与平台「用量信息」页一致（by_api_key 接口，按东八区每天一个 bucket，共 30 天）。
    private func fetchUsageEndpoints(auth: (inout URLRequest) -> Void) async throws -> WebUsage {
        let base = "https://platform.deepseek.com/api/v0"
        let range = Self.usageRange()
        let tz = 8 * 3600

        func get(_ url: URL) async throws -> Any {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            // 网页接口由华为 WAF 反爬：非浏览器请求会被 "Request Blocked" 拦截，
            // 需带上浏览器 User-Agent + 同源 Referer/Origin 才能通过。
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("https://platform.deepseek.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://platform.deepseek.com", forHTTPHeaderField: "Origin")
            auth(&request)
            let (data, response) = try await Support.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw QuotaError.invalidResponse("未收到有效响应")
            }
            Log.append("DS", "后台GET \(url.path) → HTTP \(http.statusCode)")
            guard (200..<300).contains(http.statusCode) else {
                let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
                Log.append("DS", "后台GET失败 HTTP \(http.statusCode) body: \(snippet)")
                // HTTP 层 401/403 同样是登录态失效（WAF/网关可能直接拦截），与 code 40002/40003 同等处理。
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw QuotaError.sessionExpired("DeepSeek 登录已过期，请在 DeepSeek Harness 中重新登录")
                }
                throw QuotaError.http(http.statusCode)
            }
            let parsed = try JSONSerialization.jsonObject(with: data)
            if let dict = parsed as? [String: Any] {
                Log.append("DS", "后台GET \(url.path) code=\(dict["code"] ?? "?")")
            }
            return parsed
        }

        var result = WebUsage()

        // 1) 账户摘要：充值余额 / 赠送余额 / 累计消费
        let summary = try await get(URL(string: "\(base)/users/get_user_summary")!)
        try ensureWebSuccess(summary)
        Self.parseSummary(summary, into: &result)

        // 2) Token/请求用量（近 30 天）
        let amount = try await get(URL(string: "\(base)/usage/by_api_key/amount?start=\(Int(range.start))&end=\(Int(range.end))&tz=\(tz)")!)
        try ensureWebSuccess(amount)
        Self.parseAmount(amount, into: &result)

        // 3) 每日费用（近 30 天）；todayStart 复用上面已算好的区间，避免跨零点两次计算口径不一致
        let cost = try await get(URL(string: "\(base)/usage/by_api_key/cost?start=\(Int(range.start))&end=\(Int(range.end))&tz=\(tz)")!)
        try ensureWebSuccess(cost)
        Self.parseCost(cost, into: &result, todayStart: range.end - 86400)

        // 4) 今日逐小时用量：范围缩到一天时接口自动返回 3600s 逐小时 bucket（实测）
        let hourly = try await get(URL(string: "\(base)/usage/by_api_key/amount?start=\(Int(range.end - 86400))&end=\(Int(range.end))&tz=\(tz)")!)
        try ensureWebSuccess(hourly)
        Self.parseHourly(hourly, into: &result)

        return result
    }

    // MARK: - 解析

    /// get_user_summary：赠送余额（非零）/ 累计消费（total_costs CNY）。
    /// 充值余额（normal_wallets）也在这里取，作为「API 余额」展示——
    /// 原先该值来自 api.deepseek.com 的 API key 接口，现已统一到 DSH 凭据这一条路径。
    private static func parseSummary(_ json: Any, into result: inout WebUsage) {
        guard let biz = bizData(json) else { return }
        // 充值余额（normal_wallets，通常为 CNY；USD 常为 0E-16 这种极小值，按非零过滤）
        if let (balance, currency) = firstNonZeroWallet(biz["normal_wallets"]) {
            result.balances.append(MoneyBalance(label: "API 余额", amount: balance, currency: currency))
        }
        if let (bonus, currency) = firstNonZeroWallet(biz["bonus_wallets"]) {
            result.balances.append(MoneyBalance(label: "赠送余额", amount: bonus, currency: currency))
        }
        // 累计消费：CNY 总额（0 也显示，属核心指标）
        if let total = walletAmount(biz["total_costs"], currency: "CNY", key: "amount", includeZero: true) {
            result.balances.append(MoneyBalance(label: "累计消费", amount: total, currency: "CNY"))
        }
    }

    /// by_api_key/amount：series[].buckets[].usage 逐日求和（近 30 天请求数 / Tokens），
    /// 并按 bucket 的 time（东八区逐日 bucket）保留逐日 token 数，供精确周期统计与趋势图。
    /// 同时按 series[].model 分桶，保留模型维度（单厂商曲线图用）。
    private static func parseAmount(_ json: Any, into result: inout WebUsage) {
        guard let biz = bizData(json),
              let series = biz["series"] as? [[String: Any]] else { return }
        var requests = 0
        var tokens = 0
        for item in series {
            // series 每项对应一个 model × api_key 组合；缺 model 时归入 unknownModel
            let model = (item["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? CodexLocalLogs.unknownModel
            for bucket in (item["buckets"] as? [[String: Any]] ?? []) {
                guard let usage = bucket["usage"] as? [String: Any] else { continue }
                requests += Int(Support.firstNumber(in: usage, keys: ["REQUEST"]) ?? 0)
                let bucketTokens = Int(Support.firstNumber(in: usage, keys: ["PROMPT_CACHE_HIT_TOKEN"]) ?? 0)
                    + Int(Support.firstNumber(in: usage, keys: ["PROMPT_CACHE_MISS_TOKEN"]) ?? 0)
                    + Int(Support.firstNumber(in: usage, keys: ["RESPONSE_TOKEN", "COMPLETION_TOKEN"]) ?? 0)
                tokens += bucketTokens
                if let t = Support.firstNumber(in: bucket, keys: ["time"]) {
                    let day = dayKeyFormatter.string(from: Date(timeIntervalSince1970: t))
                    result.dailyTokens[day, default: 0] += bucketTokens
                    result.dailyTokensByModel[model, default: [:]][day, default: 0] += bucketTokens
                }
            }
        }
        result.requestCount = requests
        result.tokenUsage = tokens
    }

    /// by_api_key/amount 的今日范围响应（bucket=3600）：逐小时 token 数。
    /// bucket.time 是东八区整点 epoch，直接作为该小时的起始时刻。
    /// 同时按 series[].model 分桶，保留模型维度。
    private static func parseHourly(_ json: Any, into result: inout WebUsage) {
        guard let biz = bizData(json),
              let series = biz["series"] as? [[String: Any]] else { return }
        var perHour: [Int: Int] = [:]
        for item in series {
            let model = (item["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? CodexLocalLogs.unknownModel
            for bucket in (item["buckets"] as? [[String: Any]] ?? []) {
                guard let usage = bucket["usage"] as? [String: Any],
                      let t = Support.firstNumber(in: bucket, keys: ["time"]) else { continue }
                let tokens = Int(Support.firstNumber(in: usage, keys: ["PROMPT_CACHE_HIT_TOKEN"]) ?? 0)
                    + Int(Support.firstNumber(in: usage, keys: ["PROMPT_CACHE_MISS_TOKEN"]) ?? 0)
                    + Int(Support.firstNumber(in: usage, keys: ["RESPONSE_TOKEN", "COMPLETION_TOKEN"]) ?? 0)
                perHour[Int(t), default: 0] += tokens
                result.hourlyTokensByModel[model, default: [:]][Int(t), default: 0] += tokens
            }
        }
        result.hourlyTokens = perHour.keys.sorted().map {
            HourlyTokenUsage(hour: Date(timeIntervalSince1970: TimeInterval($0)), tokens: perHour[$0] ?? 0)
        }
    }

    /// bucket 日期口径：接口按 tz=28800 逐日分桶，day key 统一用东八区格式化。
    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        return f
    }()

    /// 从逐日 token 表（东八区 day key）得出 今日 / 近 7 天 / 近 30 天（滚动窗口，含今天）
    /// 合计与近 7 天逐日序列。bucket 覆盖正好就是近 30 天，与滚动口径完全对齐。
    static func periodStats(
        _ dailyTokens: [String: Int], now: Date = Date()
    ) -> (today: Int, breakdown: TokenBreakdown, daily: [DailyTokenUsage]) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let dayStart = cal.startOfDay(for: now)
        let last7Start = cal.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let last30Start = cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let todayKey = dayKeyFormatter.string(from: dayStart)
        let last7Key = dayKeyFormatter.string(from: last7Start)
        let last30Key = dayKeyFormatter.string(from: last30Start)

        var today = 0, last7 = 0, last30 = 0
        for (day, tokens) in dailyTokens {
            if day >= last30Key { last30 += tokens }
            if day >= last7Key { last7 += tokens }
            if day == todayKey { today += tokens }
        }
        let firstDay = cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let daily = (0..<30).compactMap { offset -> DailyTokenUsage? in
            guard let day = cal.date(byAdding: .day, value: offset, to: firstDay) else { return nil }
            return DailyTokenUsage(day: day, tokens: dailyTokens[dayKeyFormatter.string(from: day)] ?? 0)
        }
        return (today, TokenBreakdown(today: today, last7: last7, last30: last30), daily)
    }

    /// by_api_key/cost：data[].series[].buckets[].cost 逐日求和（今日消费 + 近 30 天消费）。
    /// todayStart 为东八区「今天 00:00」的 epoch；传 nil 时按当前时间推算（测试与独立解析用）。
    private static func parseCost(_ json: Any, into result: inout WebUsage, todayStart: TimeInterval? = nil) {
        guard let biz = bizData(json),
              let data = biz["data"] as? [[String: Any]] else { return }
        let today = Date(timeIntervalSince1970: todayStart ?? (usageRange().end - 86400))
        let grouped = Dictionary(grouping: data) {
            Support.firstString(in: $0, keys: ["currency"])?.nilIfEmpty ?? "CNY"
        }

        for currency in grouped.keys.sorted() {
            var amounts: [Date: Double] = [:]
            for entry in grouped[currency, default: []] {
                for item in (entry["series"] as? [[String: Any]] ?? []) {
                    for bucket in (item["buckets"] as? [[String: Any]] ?? []) {
                        guard let time = Support.firstNumber(in: bucket, keys: ["time"]), time.isFinite,
                              let amount = Support.firstNumber(in: bucket, keys: ["cost", "amount"]),
                              amount.isFinite else { continue }
                        amounts[Date(timeIntervalSince1970: time), default: 0] += amount
                    }
                }
            }
            let days = amounts.keys.sorted()
            result.dailyCosts += days.map { DailyCost(day: $0, amount: amounts[$0, default: 0], currency: currency) }
            let total = days.reduce(0) { $0 + amounts[$1, default: 0] }
            result.balances.append(MoneyBalance(label: "今日消费", amount: amounts[today, default: 0], currency: currency))
            result.balances.append(MoneyBalance(label: "近30天消费", amount: total, currency: currency))
        }
    }

    /// 页面默认口径：东八区「今天 00:00」到「明天 00:00」为 end，向前 30 天为 start。
    private static func usageRange() -> (start: TimeInterval, end: TimeInterval) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let todayStart = cal.startOfDay(for: Date())
        let end = todayStart.addingTimeInterval(86400)
        let start = end.addingTimeInterval(-30 * 86400)
        return (start.timeIntervalSince1970, end.timeIntervalSince1970)
    }

    /// 在 wallets/costs 数组中取指定币种的值；includeZero 为 true 时金额 0 也返回。
    private static func walletAmount(_ value: Any?, currency: String, key: String, includeZero: Bool = false) -> Double? {
        guard let rows = value as? [[String: Any]] else { return nil }
        for row in rows {
            guard (Support.firstString(in: row, keys: ["currency"]) ?? "").uppercased() == currency else { continue }
            if let amount = Support.firstNumber(in: row, keys: [key]), includeZero || amount > 0 {
                return amount
            }
        }
        return nil
    }

    /// 取第一个非零余额的钱包（币种 + 金额）。
    private static func firstNonZeroWallet(_ value: Any?) -> (Double, String)? {
        guard let rows = value as? [[String: Any]] else { return nil }
        for row in rows {
            if let amount = Support.firstNumber(in: row, keys: ["balance"]), amount > 0 {
                return (amount, Support.firstString(in: row, keys: ["currency"]) ?? "CNY")
            }
        }
        return nil
    }
    private static func bizData(_ json: Any) -> [String: Any]? {
        let dict = json as? [String: Any] ?? [:]
        if let biz = dict["biz_data"] as? [String: Any] { return biz }
        if let d = dict["data"] as? [String: Any], let biz = d["biz_data"] as? [String: Any] { return biz }
        if let d = dict["data"] as? [[String: Any]], let first = d.first { return first }
        return dict.isEmpty ? nil : dict
    }

    /// 网页接口 code != 0 时抛错：40002/40003 视为登录态失效。
    private func ensureWebSuccess(_ json: Any) throws {
        let dict = json as? [String: Any] ?? [:]
        if let code = Support.firstNumber(in: dict, keys: ["code"]), Int(code) != 0 {
            if Int(code) == 40002 || Int(code) == 40003 {
                throw QuotaError.sessionExpired("DeepSeek 登录已过期，请在 DeepSeek Harness 中重新登录")
            }
            throw QuotaError.invalidResponse("DeepSeek 网页接口错误（code \(Int(code))）")
        }
    }
}
