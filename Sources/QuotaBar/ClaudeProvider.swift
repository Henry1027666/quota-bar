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
        let keychainAccount: String?
    }

    struct CachedQuota: Codable, Equatable, Sendable {
        struct Window: Codable, Equatable, Sendable {
            let title: String
            let used: Double
            let limit: Double
            let resetAt: Date?
        }

        struct Balance: Codable, Equatable, Sendable {
            let label: String
            let amount: Double
            let currency: String
        }

        let plan: String?
        let windows: [Window]
        let balances: [Balance]
        let fetchedAt: Date

        func toSnapshot(account: String?, message: String? = nil) -> ProviderSnapshot {
            ProviderSnapshot(
                kind: .claude,
                plan: plan,
                account: account,
                windows: windows.map { QuotaWindow(title: $0.title, used: $0.used, limit: $0.limit, resetAt: $0.resetAt) },
                balances: balances.map { MoneyBalance(label: $0.label, amount: $0.amount, currency: $0.currency) },
                tokenUsage: nil,
                requestCount: nil,
                updatedAt: fetchedAt,
                message: message
            )
        }

        static func from(_ snapshot: ProviderSnapshot) -> CachedQuota {
            CachedQuota(
                plan: snapshot.plan,
                windows: snapshot.windows.map { Window(title: $0.title, used: $0.used, limit: $0.limit, resetAt: $0.resetAt) },
                balances: snapshot.balances.map { Balance(label: $0.label, amount: $0.amount, currency: $0.currency) },
                fetchedAt: snapshot.updatedAt
            )
        }
    }

    /// 进程内状态缓存（线程安全）：
    /// - 持久化最近一次成功的额度快照（不含任何凭据），避免 429 限流或短暂断网时把额度条清空；
    /// - 对 `/api/oauth/usage` 施加最小拉取间隔（10 分钟）与 429 指数退避（15 → 30 → 60 分钟），
    ///   防止 5 分钟高频轮询触发 Anthropic 严苛限流；
    /// - 当检测到用户重新 `claude auth login` 换了新 token 时自动清零退避立即拉取。
    final class RuntimeState: @unchecked Sendable {
        static let shared = RuntimeState()

        private let lock = NSLock()
        private let cacheURL: URL
        private var cachedQuota: CachedQuota?
        private var cachedCredential: OAuthCredential?
        private var lastTokenFingerprint: String?
        private var nextAllowedUsageFetch: Date = .distantPast
        private var consecutiveRateLimits = 0
        private var failedRefreshToken: String?
        private var nextAllowedRefresh: Date = .distantPast

        static let minUsagePollInterval: TimeInterval = 10 * 60

        init(cacheURL: URL? = nil) {
            if let cacheURL {
                self.cacheURL = cacheURL
            } else {
                let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
                self.cacheURL = base.appendingPathComponent("QuotaBar/claude-quota-cache.json", isDirectory: false)
            }
            if let data = try? Data(contentsOf: self.cacheURL),
               let decoded = try? JSONDecoder().decode(CachedQuota.self, from: data) {
                self.cachedQuota = decoded
            }
        }

        func resolveCredential(_ discovered: OAuthCredential) -> OAuthCredential {
            lock.lock()
            defer { lock.unlock() }
            if let cached = cachedCredential,
               let cachedExp = cached.expiresAt,
               cachedExp.timeIntervalSinceNow > 60 {
                let discExp = discovered.expiresAt ?? .distantPast
                if cachedExp > discExp {
                    return cached
                }
            }
            // 用户在终端重新登录后 token 变化：清零退避状态以便立即拉取
            let fingerprint = String(discovered.accessToken.suffix(16))
            if let last = lastTokenFingerprint, last != fingerprint {
                nextAllowedUsageFetch = .distantPast
                consecutiveRateLimits = 0
                failedRefreshToken = nil
                nextAllowedRefresh = .distantPast
            }
            lastTokenFingerprint = fingerprint
            return discovered
        }

        func rememberRefreshedCredential(_ cred: OAuthCredential) {
            lock.lock()
            cachedCredential = cred
            lastTokenFingerprint = String(cred.accessToken.suffix(16))
            failedRefreshToken = nil
            nextAllowedRefresh = .distantPast
            lock.unlock()
        }

        func canAttemptRefresh(for refreshToken: String, now: Date = Date()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if failedRefreshToken == refreshToken, now < nextAllowedRefresh {
                return false
            }
            return true
        }

        func recordRefreshFailure(for refreshToken: String, now: Date = Date()) {
            lock.lock()
            failedRefreshToken = refreshToken
            nextAllowedRefresh = now.addingTimeInterval(10 * 60)
            lock.unlock()
        }

        func cachedIfThrottled(now: Date = Date()) -> (quota: CachedQuota, isRateLimited: Bool)? {
            lock.lock()
            defer { lock.unlock() }
            guard let quota = cachedQuota, now < nextAllowedUsageFetch else { return nil }
            return (quota, consecutiveRateLimits > 0)
        }

        func lastKnownQuota() -> CachedQuota? {
            lock.lock()
            defer { lock.unlock() }
            return cachedQuota
        }

        func recordUsageSuccess(_ snapshot: ProviderSnapshot, now: Date = Date()) {
            let entry = CachedQuota.from(snapshot)
            lock.lock()
            cachedQuota = entry
            consecutiveRateLimits = 0
            nextAllowedUsageFetch = now.addingTimeInterval(Self.minUsagePollInterval)
            lock.unlock()
            persist(entry)
        }

        @discardableResult
        func recordRateLimit(retryAfterSeconds: TimeInterval?, now: Date = Date()) -> TimeInterval {
            lock.lock()
            consecutiveRateLimits += 1
            let step = min(consecutiveRateLimits - 1, 2)
            let defaultBackoff: TimeInterval = [15 * 60, 30 * 60, 60 * 60][step]
            let wait = max(retryAfterSeconds ?? 0, defaultBackoff)
            nextAllowedUsageFetch = now.addingTimeInterval(wait)
            lock.unlock()
            return wait
        }

        private func persist(_ entry: CachedQuota) {
            guard let data = try? JSONEncoder().encode(entry) else { return }
            do {
                try FileManager.default.createDirectory(
                    at: cacheURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: cacheURL, options: .atomic)
            } catch {
                // 缓存写入失败不影响主流程
            }
        }
    }

    enum FetchUsageError: Error {
        case rateLimited(retryAfter: TimeInterval?)
    }

    func fetch() async throws -> ProviderSnapshot {
        let projectsRoot = ClaudeLocalLogs.defaultProjectsRoot()
        let allDaily = ClaudeLocalLogs.allDailyTokens(projectsRoot: projectsRoot)
        let discovered = discoverCredential()
        let localProfile = discoverLocalProfile()

        guard discovered != nil || !allDaily.isEmpty else {
            throw QuotaError.notAuthenticated("未检测到 Claude Code 登录")
        }

        var snapshot: ProviderSnapshot
        if let rawCred = discovered {
            var cred = RuntimeState.shared.resolveCredential(rawCred)
            let planFallback = Self.formatPlan(subscriptionType: cred.subscriptionType, rateLimitTier: cred.rateLimitTier)
                ?? localProfile.plan

            // 1) 若 accessToken 已过期或即将过期，先尝试刷新并持久化回原存储（文件或钥匙串）
            var tokenExpiredAndUnrefreshed = false
            if let exp = cred.expiresAt, exp.timeIntervalSinceNow < 300 {
                if let refreshToken = cred.refreshToken,
                   RuntimeState.shared.canAttemptRefresh(for: refreshToken) {
                    if let refreshed = await Self.refreshOAuthToken(cred) {
                        RuntimeState.shared.rememberRefreshedCredential(refreshed)
                        cred = refreshed
                    } else {
                        RuntimeState.shared.recordRefreshFailure(for: refreshToken)
                        if exp.timeIntervalSinceNow <= 0 {
                            tokenExpiredAndUnrefreshed = true
                        }
                    }
                } else if exp.timeIntervalSinceNow <= 0 {
                    tokenExpiredAndUnrefreshed = true
                }
            }

            if tokenExpiredAndUnrefreshed {
                // 不再拿已过期 token 反复请求 /api/oauth/usage（避免白白触发 429 限流）
                Log.append("Claude", "accessToken 已过期且刷新失败，等待终端重新 claude auth login")
                let msg = "Claude 登录已过期，请在终端执行 claude auth login"
                if let cached = RuntimeState.shared.lastKnownQuota(), !cached.windows.isEmpty {
                    snapshot = cached.toSnapshot(account: localProfile.email, message: msg)
                } else if !allDaily.isEmpty {
                    snapshot = fallbackLocalSnapshot(plan: planFallback, account: localProfile.email, message: msg)
                } else {
                    throw QuotaError.sessionExpired(msg)
                }
            } else if let throttled = RuntimeState.shared.cachedIfThrottled() {
                // 仍在正常轮询冷却期或 429 退避期内：直接沿用最近一次有效额度，不再高频打接口
                let msg: String? = throttled.isRateLimited
                    ? "额度接口限流冷却中，展示 \(Self.shortTime(throttled.quota.fetchedAt)) 缓存"
                    : nil
                snapshot = throttled.quota.toSnapshot(account: localProfile.email, message: msg)
            } else {
                do {
                    let payload = try await fetchUsage(accessToken: cred.accessToken)
                    snapshot = Self.parseUsageResponse(
                        payload,
                        subscriptionType: cred.subscriptionType,
                        rateLimitTier: cred.rateLimitTier
                    )
                    RuntimeState.shared.recordUsageSuccess(snapshot)
                    Log.append("Claude", "额度接口成功: windows=\(snapshot.windows.count)")
                } catch QuotaError.http(401) {
                    if let refreshToken = cred.refreshToken,
                       RuntimeState.shared.canAttemptRefresh(for: refreshToken),
                       let refreshed = await Self.refreshOAuthToken(cred) {
                        RuntimeState.shared.rememberRefreshedCredential(refreshed)
                        if let payload = try? await fetchUsage(accessToken: refreshed.accessToken) {
                            snapshot = Self.parseUsageResponse(
                                payload,
                                subscriptionType: refreshed.subscriptionType,
                                rateLimitTier: refreshed.rateLimitTier
                            )
                            RuntimeState.shared.recordUsageSuccess(snapshot)
                        } else {
                            snapshot = Self.cachedOrFallback(
                                plan: planFallback, account: localProfile.email,
                                allDaily: allDaily,
                                message: "Claude 登录已过期，请在终端执行 claude auth login"
                            )
                        }
                    } else {
                        if let refreshToken = cred.refreshToken {
                            RuntimeState.shared.recordRefreshFailure(for: refreshToken)
                        }
                        if !allDaily.isEmpty || RuntimeState.shared.lastKnownQuota() != nil {
                            snapshot = Self.cachedOrFallback(
                                plan: planFallback, account: localProfile.email,
                                allDaily: allDaily,
                                message: "Claude 登录已过期，请在终端执行 claude auth login"
                            )
                        } else {
                            throw QuotaError.sessionExpired("Claude Code 登录已过期，请在终端重新登录")
                        }
                    }
                } catch FetchUsageError.rateLimited(let retryAfter) {
                    let wait = RuntimeState.shared.recordRateLimit(retryAfterSeconds: retryAfter)
                    let mins = Int((wait / 60).rounded())
                    Log.append("Claude", "额度接口触发 HTTP 429，退避 \(mins) 分钟")
                    if let cached = RuntimeState.shared.lastKnownQuota(), !cached.windows.isEmpty {
                        snapshot = cached.toSnapshot(
                            account: localProfile.email,
                            message: "额度接口限流中，展示 \(Self.shortTime(cached.fetchedAt)) 缓存（约 \(mins) 分钟后重试）"
                        )
                    } else if !allDaily.isEmpty {
                        snapshot = fallbackLocalSnapshot(
                            plan: planFallback,
                            account: localProfile.email,
                            message: "额度接口触发限流（HTTP 429），约 \(mins) 分钟后自动重试"
                        )
                    } else {
                        throw QuotaError.http(429)
                    }
                } catch {
                    Log.append("Claude", "额度接口失败: \(error.localizedDescription)")
                    if let cached = RuntimeState.shared.lastKnownQuota(), !cached.windows.isEmpty {
                        snapshot = cached.toSnapshot(
                            account: localProfile.email,
                            message: "额度接口暂不可用，展示 \(Self.shortTime(cached.fetchedAt)) 缓存"
                        )
                    } else if !allDaily.isEmpty {
                        snapshot = fallbackLocalSnapshot(
                            plan: planFallback,
                            account: localProfile.email,
                            message: "额度接口暂不可用（\(error.localizedDescription)）"
                        )
                    } else {
                        throw error
                    }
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

    private static func cachedOrFallback(
        plan: String?,
        account: String?,
        allDaily: [DailyTokenUsage],
        message: String
    ) -> ProviderSnapshot {
        if let cached = RuntimeState.shared.lastKnownQuota(), !cached.windows.isEmpty {
            return cached.toSnapshot(account: account, message: message)
        }
        return ProviderSnapshot(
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

    private static func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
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

    private static let keychainService = "Claude Code-credentials"

    /// 按「环境变量 → 凭据文件 → macOS 钥匙串」顺序发现 Claude Code OAuth 凭据。
    private func discoverCredential() -> OAuthCredential? {
        let env = ProcessInfo.processInfo.environment
        if let token = Support.string(env["CLAUDE_CODE_OAUTH_TOKEN"]) {
            return OAuthCredential(
                accessToken: token, refreshToken: nil, expiresAt: nil,
                subscriptionType: nil, rateLimitTier: nil, fileURL: nil, keychainAccount: nil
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
        if let raw = try? Support.run("/usr/bin/security", ["find-generic-password", "-s", Self.keychainService, "-w"]),
           let data = raw.data(using: .utf8),
           let cred = Self.parseCredentialsData(data, fileURL: nil, keychainAccount: Self.discoverKeychainAccount()) {
            return cred
        }

        return nil
    }

    private static func discoverKeychainAccount() -> String {
        if let meta = try? Support.run("/usr/bin/security", ["find-generic-password", "-s", keychainService]) {
            for line in meta.split(separator: "\n") where line.contains("\"acct\"<blob>=") {
                if let start = line.range(of: "=\""), let end = line.lastIndex(of: "\"") {
                    let acct = String(line[start.upperBound..<end])
                    if !acct.isEmpty { return acct }
                }
            }
        }
        return NSUserName()
    }

    /// 解析 Claude Code 凭据 JSON（兼容 `claudeAiOauth` 嵌套结构与扁平结构）。
    static func parseCredentialsData(
        _ data: Data,
        fileURL: URL? = nil,
        keychainAccount: String? = nil
    ) -> OAuthCredential? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
        guard let token = Support.string(oauth["accessToken"] ?? oauth["access_token"]) else { return nil }
        return OAuthCredential(
            accessToken: token,
            refreshToken: Support.string(oauth["refreshToken"] ?? oauth["refresh_token"]),
            expiresAt: Support.date(oauth["expiresAt"] ?? oauth["expires_at"]),
            subscriptionType: Support.string(oauth["subscriptionType"] ?? oauth["subscription_type"]),
            rateLimitTier: Support.string(oauth["rateLimitTier"] ?? oauth["rate_limit_tier"]),
            fileURL: fileURL,
            keychainAccount: keychainAccount
        )
    }

    /// 把刷新后的 token 合并回原始凭据 JSON（保留 scopes、subscriptionType 等其他字段）。
    static func updatingCredentialsJSON(
        _ originalData: Data,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date?
    ) -> Data? {
        guard var root = (try? JSONSerialization.jsonObject(with: originalData)) as? [String: Any] else {
            return nil
        }
        var oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
        oauth["accessToken"] = accessToken
        oauth["refreshToken"] = refreshToken
        if let exp = expiresAt {
            oauth["expiresAt"] = Int(exp.timeIntervalSince1970 * 1000)
        }
        if root["claudeAiOauth"] != nil {
            root["claudeAiOauth"] = oauth
        } else {
            root = oauth
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// 使用 refreshToken 刷新 accessToken，并同步写回原凭据载体（`.credentials.json` 或 macOS 钥匙串），
    /// 避免 Anthropic 轮换 refresh_token 后旧钥匙串项失效导致循环报错。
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
              let newAccess = Support.string(response["access_token"]) else {
            Log.append("Claude", "OAuth refresh_token 刷新失败")
            return nil
        }

        let newRefresh = Support.string(response["refresh_token"]) ?? refreshToken
        let newExpiresAt = Support.number(response["expires_in"]).map { Date().addingTimeInterval($0) }

        if let url = credential.fileURL,
           let raw = try? Data(contentsOf: url),
           let encoded = updatingCredentialsJSON(raw, accessToken: newAccess, refreshToken: newRefresh, expiresAt: newExpiresAt),
           (try? encoded.write(to: url, options: .atomic)) != nil {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else if let account = credential.keychainAccount,
                  let raw = try? Support.run("/usr/bin/security", ["find-generic-password", "-s", keychainService, "-w"]),
                  let rawData = raw.data(using: .utf8),
                  let encoded = updatingCredentialsJSON(rawData, accessToken: newAccess, refreshToken: newRefresh, expiresAt: newExpiresAt),
                  let updatedJSON = String(data: encoded, encoding: .utf8) {
            _ = try? Support.run("/usr/bin/security", [
                "add-generic-password", "-U", "-a", account, "-s", keychainService, "-w", updatedJSON
            ])
        }

        Log.append("Claude", "OAuth token 刷新成功并已写回凭据存储")
        return OAuthCredential(
            accessToken: newAccess,
            refreshToken: newRefresh,
            expiresAt: newExpiresAt,
            subscriptionType: credential.subscriptionType,
            rateLimitTier: credential.rateLimitTier,
            fileURL: credential.fileURL,
            keychainAccount: credential.keychainAccount
        )
    }

    // MARK: - 额度接口与解析

    private func fetchUsage(accessToken: String) async throws -> Any {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/2.1.332", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await Support.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw QuotaError.invalidResponse("未收到有效响应")
        }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw FetchUsageError.rateLimited(retryAfter: retryAfter)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw QuotaError.http(http.statusCode)
        }
        return try JSONSerialization.jsonObject(with: data)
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
