import Foundation

struct CodexProvider: QuotaProvider {
    let kind = ProviderKind.codex

    func fetch() async throws -> ProviderSnapshot {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap(Support.string)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let authURL = home.appendingPathComponent("auth.json")
        let auth = FileManager.default.fileExists(atPath: authURL.path)
            ? try Support.dictionary(at: authURL) : [:]
        let tokens = auth["tokens"] as? [String: Any]
        let accessToken = Support.string(tokens?["access_token"] ?? auth["access_token"])
        let apiKey = Support.string(ProcessInfo.processInfo.environment["OPENAI_API_KEY"])
            ?? Support.string(auth["OPENAI_API_KEY"] ?? auth["openai_api_key"])

        var result: ProviderSnapshot
        if let accessToken {
            var headers: [String: String] = ["User-Agent": "codex-cli"]
            if let accountID = Support.string(tokens?["account_id"] ?? auth["account_id"]) {
                headers["ChatGPT-Account-Id"] = accountID
            }
            let payload = try await Support.jsonRequest(
                URL(string: "https://chatgpt.com/backend-api/wham/usage")!,
                bearer: accessToken,
                headers: headers
            )
            result = Self.subscriptionSnapshot(payload: payload, token: accessToken)
            if let apiKey, let balance = try? await fetchAPIBalance(apiKey) {
                result.balances.append(balance)
            }
        } else if let apiKey {
            let balance = try await fetchAPIBalance(apiKey)
            result = ProviderSnapshot(
                kind: kind, plan: "API", account: nil, windows: [], balances: [balance],
                tokenUsage: nil, requestCount: nil, updatedAt: Date(), message: nil
            )
        } else {
            throw QuotaError.notAuthenticated("未检测到 Codex 登录")
        }

        // Codex 接口不返回 token 计数，本地会话日志提供逐小时、逐日与全历史精确统计。
        // 文件解析只在 provider 的后台任务执行，视图层直接读取快照。
        let sessions = home.appendingPathComponent("sessions")
        let totals = CodexLocalLogs.tokenTotals(sessionsRoot: sessions)
        let allDaily = CodexLocalLogs.allDailyTokens(sessionsRoot: sessions)
        if !allDaily.isEmpty {
            result.tokenUsage = totals.today
            result.tokenBreakdown = TokenBreakdown(today: totals.today, last7: totals.last7, last30: totals.last30)
            result.dailyTokens = Array(allDaily.suffix(30))
            result.allDailyTokens = allDaily
            result.allTimeTokens = allDaily.reduce(0) { $0 + $1.tokens }
            result.hourlyTokens = CodexLocalLogs.hourlyTokens(sessionsRoot: sessions)
        }
        return result
    }

    static func subscriptionSnapshot(payload: Any, token: String) -> ProviderSnapshot {
        let root = payload as? [String: Any] ?? [:]
        let rate = (root["rate_limit"] as? [String: Any]) ?? (root["rateLimit"] as? [String: Any]) ?? [:]
        var windows: [QuotaWindow] = []
        for (snakeKey, camelKey, fallback) in [
            ("primary_window", "primaryWindow", "主要限额"),
            ("secondary_window", "secondaryWindow", "次要限额")
        ] {
            guard let row = (rate[snakeKey] ?? rate[camelKey]) as? [String: Any] else { continue }
            let title = Self.windowTitle(row) ?? fallback
            let usedPercent = Support.firstNumber(in: row, keys: ["used_percent", "usedPercent", "percent", "utilization"]) ?? 0
            let resetAt = Support.date(Support.firstValue(in: row, keys: ["reset_at", "resetAt", "resets_at", "resetsAt"]))
            windows.append(QuotaWindow(title: title, used: usedPercent, limit: 100, resetAt: resetAt))
        }
        if let extras = root["additional_rate_limits"] {
            windows += Support.parseGenericWindows(extras, preferredLabels: ["week": "周限额", "five": "5 小时"])
        }
        let claims = Support.jwtClaims(token)
        let auth = claims?["https://api.openai.com/auth"] as? [String: Any]
        let profile = claims?["https://api.openai.com/profile"] as? [String: Any]
        let credits = root["credits"] as? [String: Any]
        let creditBalance: CodexCreditBalance?
        if Support.bool(credits?["unlimited"]) == true {
            creditBalance = .unlimited
        } else if let balance = Support.number(credits?["balance"]), balance.isFinite {
            creditBalance = .limited(balance)
        } else {
            creditBalance = nil
        }

        let resets = root["rate_limit_reset_credits"] as? [String: Any]
        let resetCount = Support.number(resets?["available_count"])
            .flatMap { $0 >= 0 ? Int(exactly: $0) : nil }

        return ProviderSnapshot(
            kind: .codex,
            plan: Support.firstString(in: root, keys: ["plan_type", "planName", "plan"]) ?? Support.string(auth?["chatgpt_plan_type"]),
            account: Support.string(profile?["email"] ?? claims?["email"]),
            windows: windows,
            balances: [],
            tokenUsage: nil,
            requestCount: nil,
            updatedAt: Date(),
            message: windows.isEmpty ? "服务未返回可展示额度" : nil,
            codexCreditBalance: creditBalance,
            codexResetCount: resetCount
        )
    }

    private static func windowTitle(_ row: [String: Any]) -> String? {
        let duration = Support.firstNumber(in: row, keys: ["limit_window_seconds", "limitWindowSeconds"])
            ?? Support.firstNumber(in: row, keys: ["window_duration_mins", "windowDurationMins"]).map { $0 * 60 }
        guard let duration, let seconds = Int(exactly: duration), seconds > 0 else { return nil }
        let day = 86_400
        switch seconds {
        case 7 * day: return "周限额"
        case 28 * day, 29 * day, 30 * day, 31 * day: return "月限额"
        case _ where seconds.isMultiple(of: day): return "\(seconds / day) 天"
        case _ where seconds.isMultiple(of: 3_600): return "\(seconds / 3_600) 小时"
        case _ where seconds.isMultiple(of: 60): return "\(seconds / 60) 分钟"
        default: return "\(seconds) 秒"
        }
    }

    private func fetchAPIBalance(_ apiKey: String) async throws -> MoneyBalance {
        let payload = try await Support.jsonRequest(
            URL(string: "https://api.openai.com/v1/dashboard/billing/credit_grants")!,
            bearer: apiKey,
            timeout: 4
        )
        let root = payload as? [String: Any] ?? [:]
        guard let total = Support.firstNumber(in: root, keys: ["total_available", "total_granted"]),
              let used = Support.firstNumber(in: root, keys: ["total_used"]),
              total.isFinite, used.isFinite else {
            throw QuotaError.invalidResponse("未获取 API 余额")
        }
        return MoneyBalance(label: "API 余额", amount: max(total - used, 0), currency: "USD")
    }
}
