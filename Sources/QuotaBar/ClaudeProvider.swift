import Foundation

struct ClaudeProvider: QuotaProvider {
    let kind = ProviderKind.claude

    struct OAuthCredential: Equatable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
        let subscriptionType: String?
        let rateLimitTier: String?
        let fileURL: URL?
    }

    func fetch() async throws -> ProviderSnapshot {
        let projectsRoot = ClaudeLocalLogs.defaultProjectsRoot()
        let allDaily = ClaudeLocalLogs.allDailyTokens(projectsRoot: projectsRoot)
        let credential = discoverCredential()
        let localProfile = discoverLocalProfile()

        guard credential != nil || !allDaily.isEmpty else {
            throw QuotaError.notAuthenticated("未检测到 Claude Code 登录")
        }

        var snapshot: ProviderSnapshot
        if var cred = credential {
            if let exp = cred.expiresAt, exp.timeIntervalSinceNow < 300,
               let refreshed = await Self.refreshOAuthToken(cred) {
                cred = refreshed
            }
            do {
                let payload = try await fetchUsage(accessToken: cred.accessToken)
                snapshot = Self.parseUsageResponse(
                    payload,
                    subscriptionType: cred.subscriptionType,
                    rateLimitTier: cred.rateLimitTier
                )
            } catch QuotaError.http(401) {
                if let refreshed = await Self.refreshOAuthToken(cred),
                   let payload = try? await fetchUsage(accessToken: refreshed.accessToken) {
                    snapshot = Self.parseUsageResponse(
                        payload,
                        subscriptionType: refreshed.subscriptionType,
                        rateLimitTier: refreshed.rateLimitTier
                    )
                } else if !allDaily.isEmpty {
                    snapshot = fallbackLocalSnapshot(
                        plan: Self.formatPlan(subscriptionType: cred.subscriptionType, rateLimitTier: cred.rateLimitTier),
                        account: localProfile.email,
                        message: "Claude 登录已过期，当前仅展示本地日志统计"
                    )
                } else {
                    throw QuotaError.sessionExpired("Claude Code 登录已过期，请在终端重新登录")
                }
            } catch QuotaError.http(429) {
                if !allDaily.isEmpty {
                    snapshot = fallbackLocalSnapshot(
                        plan: Self.formatPlan(subscriptionType: cred.subscriptionType, rateLimitTier: cred.rateLimitTier),
                        account: localProfile.email,
                        message: "额度接口触发限流（HTTP 429），稍后自动重试"
                    )
                } else {
                    throw QuotaError.http(429)
                }
            } catch {
                if !allDaily.isEmpty {
                    snapshot = fallbackLocalSnapshot(
                        plan: Self.formatPlan(subscriptionType: cred.subscriptionType, rateLimitTier: cred.rateLimitTier),
                        account: localProfile.email,
                        message: "额度接口暂不可用（\(error.localizedDescription)）"
                    )
                } else {
                    throw error
                }
            }
        } else {
            // 未读取到独立 CLI 的 OAuth 凭据（例如使用 Claude Desktop），展示账号信息与本地精确 Token 统计
            snapshot = fallbackLocalSnapshot(
                plan: localProfile.plan ?? "Claude Code",
                account: localProfile.email,
                message: nil
            )
        }
        if snapshot.account == nil { snapshot.account = localProfile.email }

        if !allDaily.isEmpty {
            let totals = ClaudeLocalLogs.tokenTotals(projectsRoot: projectsRoot)
            snapshot.tokenUsage = totals.today
            snapshot.tokenBreakdown = TokenBreakdown(today: totals.today, last7: totals.last7, last30: totals.last30)
            snapshot.dailyTokens = Array(allDaily.suffix(30))
            snapshot.allDailyTokens = allDaily
            snapshot.allTimeTokens = allDaily.reduce(0) { $0 + $1.tokens }
            snapshot.hourlyTokens = ClaudeLocalLogs.hourlyTokens(projectsRoot: projectsRoot)
        }
        return snapshot
    }

    private func fallbackLocalSnapshot(plan: String?, account: String?, message: String?) -> ProviderSnapshot {
        ProviderSnapshot(
            kind: .claude,
            plan: plan ?? "Claude Code",
            account: account,
            windows: [],
            balances: [],
            tokenUsage: nil,
            requestCount: nil,
            updatedAt: Date(),
            message: message
        )
    }

    /// 读取 `~/.claude.json` 中的非敏感账号元数据（邮箱与计费档位），供仅本地日志模式补齐账户卡片。
    private func discoverLocalProfile() -> (email: String?, plan: String?) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["oauthAccount"] as? [String: Any] else { return (nil, nil) }
        let email = Support.string(oauth["emailAddress"] ?? oauth["email"])
        let billing = Support.string(oauth["billingType"])
        let plan: String?
        if let billing {
            let lower = billing.lowercased()
            if lower.contains("max") { plan = "Claude Max" }
            else if lower.contains("pro") { plan = "Claude Pro" }
            else if lower.contains("team") { plan = "Claude Team" }
            else if lower.contains("enterprise") { plan = "Claude Enterprise" }
            else { plan = nil }
        } else {
            plan = nil
        }
        return (email, plan)
    }

    // MARK: - 凭据发现

    /// 按「环境变量 → 凭据文件 → macOS 钥匙串」顺序发现 Claude Code OAuth 凭据。
    private func discoverCredential() -> OAuthCredential? {
        let env = ProcessInfo.processInfo.environment
        if let token = Support.string(env["CLAUDE_CODE_OAUTH_TOKEN"]) {
            return OAuthCredential(
                accessToken: token, refreshToken: nil, expiresAt: nil,
                subscriptionType: nil, rateLimitTier: nil, fileURL: nil
            )
        }

        let configDir = env["CLAUDE_CONFIG_DIR"].flatMap(Support.string)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let fileURL = configDir.appendingPathComponent(".credentials.json")
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           let cred = Self.parseCredentialsData(data, fileURL: fileURL) {
            return cred
        }

        // macOS 上 Claude Code 默认将凭据存入登录钥匙串 "Claude Code-credentials"
        if let raw = try? Support.run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
           let data = raw.data(using: .utf8),
           let cred = Self.parseCredentialsData(data, fileURL: nil) {
            return cred
        }

        return nil
    }

    /// 解析 Claude Code 凭据 JSON（兼容 `claudeAiOauth` 嵌套结构与扁平结构）。
    static func parseCredentialsData(_ data: Data, fileURL: URL? = nil) -> OAuthCredential? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
        guard let token = Support.string(oauth["accessToken"] ?? oauth["access_token"]) else { return nil }
        return OAuthCredential(
            accessToken: token,
            refreshToken: Support.string(oauth["refreshToken"] ?? oauth["refresh_token"]),
            expiresAt: Support.date(oauth["expiresAt"] ?? oauth["expires_at"]),
            subscriptionType: Support.string(oauth["subscriptionType"] ?? oauth["subscription_type"]),
            rateLimitTier: Support.string(oauth["rateLimitTier"] ?? oauth["rate_limit_tier"]),
            fileURL: fileURL
        )
    }

    /// 使用 refreshToken 刷新 accessToken；若凭据来自文件则原子写回（保持 600 权限）。
    private static func refreshOAuthToken(_ credential: OAuthCredential) async -> OAuthCredential? {
        guard let refreshToken = credential.refreshToken else { return nil }
        let payload: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let response = try? await Support.jsonRequest(
                  URL(string: "https://console.anthropic.com/v1/oauth/token")!,
                  method: "POST",
                  body: body,
                  timeout: 8
              ) as? [String: Any],
              let newAccess = Support.string(response["access_token"]) else { return nil }

        let newRefresh = Support.string(response["refresh_token"]) ?? refreshToken
        let newExpiresAt = Support.number(response["expires_in"]).map { Date().addingTimeInterval($0) }

        if let url = credential.fileURL,
           let raw = try? Data(contentsOf: url),
           var root = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] {
            var oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
            oauth["accessToken"] = newAccess
            oauth["refreshToken"] = newRefresh
            if let exp = newExpiresAt { oauth["expiresAt"] = Int(exp.timeIntervalSince1970 * 1000) }
            if root["claudeAiOauth"] != nil { root["claudeAiOauth"] = oauth } else { root = oauth }
            if let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
               (try? encoded.write(to: url, options: .atomic)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }

        return OAuthCredential(
            accessToken: newAccess,
            refreshToken: newRefresh,
            expiresAt: newExpiresAt,
            subscriptionType: credential.subscriptionType,
            rateLimitTier: credential.rateLimitTier,
            fileURL: credential.fileURL
        )
    }

    // MARK: - 额度接口与解析

    private func fetchUsage(accessToken: String) async throws -> Any {
        try await Support.jsonRequest(
            URL(string: "https://api.anthropic.com/api/oauth/usage")!,
            bearer: accessToken,
            headers: [
                "anthropic-beta": "oauth-2025-04-20",
                "User-Agent": "claude-code/2.1.0"
            ],
            timeout: 10
        )
    }

    /// 解析 `https://api.anthropic.com/api/oauth/usage` 响应。
    static func parseUsageResponse(
        _ payload: Any,
        subscriptionType: String? = nil,
        rateLimitTier: String? = nil
    ) -> ProviderSnapshot {
        let root = payload as? [String: Any] ?? [:]
        var windows: [QuotaWindow] = []

        let definitions: [(key: String, title: String)] = [
            ("five_hour", "5 小时"),
            ("seven_day", "周限额"),
            ("seven_day_sonnet", "Sonnet 周限额"),
            ("seven_day_opus", "Opus 周限额")
        ]
        for (key, title) in definitions {
            guard let row = root[key] as? [String: Any],
                  let utilization = Support.firstNumber(in: row, keys: ["utilization", "used_percent", "percent"]),
                  utilization.isFinite else { continue }
            let resetAt = Support.date(Support.firstValue(in: row, keys: ["resets_at", "reset_at", "resetsAt", "resetAt"]))
            windows.append(QuotaWindow(title: title, used: utilization, limit: 100, resetAt: resetAt))
        }

        var balances: [MoneyBalance] = []
        if let extra = root["extra_usage"] as? [String: Any],
           Support.bool(extra["is_enabled"]) == true {
            let currency = Support.string(extra["currency"])?.uppercased() ?? "USD"
            if let usedCents = Support.number(extra["used_credits"]), usedCents.isFinite {
                balances.append(MoneyBalance(label: "Extra Usage", amount: usedCents / 100.0, currency: currency))
            }
            if let limitCents = Support.number(extra["monthly_limit"]), limitCents.isFinite, limitCents > 0 {
                let usedCents = Support.number(extra["used_credits"]) ?? 0
                let remaining = max(limitCents - usedCents, 0) / 100.0
                balances.append(MoneyBalance(label: "Extra 剩余", amount: remaining, currency: currency))
            }
        }

        let plan = formatPlan(subscriptionType: subscriptionType, rateLimitTier: rateLimitTier)
        return ProviderSnapshot(
            kind: .claude,
            plan: plan,
            account: nil,
            windows: windows,
            balances: balances,
            tokenUsage: nil,
            requestCount: nil,
            updatedAt: Date(),
            message: windows.isEmpty && balances.isEmpty ? "服务未返回可展示额度" : nil
        )
    }

    static func formatPlan(subscriptionType: String?, rateLimitTier: String?) -> String? {
        if let tier = rateLimitTier?.lowercased() {
            if tier.contains("max_20x") { return "Claude Max (20x)" }
            if tier.contains("max_5x") { return "Claude Max (5x)" }
        }
        guard let sub = subscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty else {
            return nil
        }
        switch sub.lowercased() {
        case "pro": return "Claude Pro"
        case "max": return "Claude Max"
        case "team": return "Claude Team"
        case "enterprise": return "Claude Enterprise"
        case "free": return "Free"
        default: return sub.capitalized
        }
    }
}
