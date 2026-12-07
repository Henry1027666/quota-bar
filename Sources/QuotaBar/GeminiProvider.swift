import Foundation

/// Gemini（Gemini CLI + Antigravity）额度与用量统计。
///
/// 自动发现策略（零配置）：
/// 1. **Gemini CLI OAuth 额度**：若存在 `~/.gemini/oauth_creds.json`，调用 Google Cloud Code Assist
///    接口（`v1internal:loadCodeAssist` + `v1internal:retrieveUserQuota`）获取各模型配额窗口、重置时间与套餐档位。
/// 2. **本地 Token 日志**：合并扫描 Antigravity 会话日志（`~/.gemini/antigravity/brain/*/.system_generated/logs/transcript.jsonl`）
///    与 Gemini CLI 会话日志（`~/.gemini/tmp/*/chats/session-*.json[l]`），给出精确的逐小时、逐日、全历史及按模型拆分统计。
///    即使未登录 Gemini CLI，只要本机存在 Antigravity 或 Gemini CLI 日志也会自动展示 Token 活动卡片。
struct GeminiProvider: QuotaProvider {
    let kind = ProviderKind.gemini

    struct OAuthCredential: Equatable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresAt: Date?
        let email: String?
    }

    struct CodeAssistInfo: Equatable, Sendable {
        let projectID: String?
        let planName: String?
    }

    private static let loadCodeAssistURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    private static let retrieveUserQuotaURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!

    func fetch() async throws -> ProviderSnapshot {
        let geminiRoot = GeminiLocalLogs.defaultGeminiRoot()
        let allDaily = GeminiLocalLogs.allDailyTokens(geminiRoot: geminiRoot)
        let credential = discoverOAuthCredential(geminiRoot: geminiRoot)

        guard credential != nil || !allDaily.isEmpty else {
            throw QuotaError.notAuthenticated("未检测到 Gemini CLI 或 Antigravity 登录")
        }

        var snapshot: ProviderSnapshot
        if let cred = credential {
            do {
                let codeAssist = try await fetchCodeAssist(accessToken: cred.accessToken)
                let quotaPayload = try await fetchUserQuota(
                    accessToken: cred.accessToken,
                    projectID: codeAssist.projectID
                )
                let windows = Self.parseQuotaBuckets(quotaPayload)
                snapshot = ProviderSnapshot(
                    kind: .gemini,
                    plan: codeAssist.planName ?? "Gemini CLI",
                    account: cred.email,
                    windows: windows,
                    balances: [],
                    tokenUsage: nil,
                    requestCount: nil,
                    updatedAt: Date(),
                    message: windows.isEmpty ? "服务未返回可展示额度" : nil
                )
            } catch QuotaError.http(401) {
                if !allDaily.isEmpty {
                    snapshot = localOnlySnapshot(geminiRoot: geminiRoot, account: cred.email,
                                                 message: "Gemini CLI 登录已过期，当前仅展示本地日志统计")
                } else {
                    throw QuotaError.sessionExpired("Gemini CLI 登录已过期，请重新运行 gemini 登录")
                }
            } catch {
                if !allDaily.isEmpty {
                    snapshot = localOnlySnapshot(geminiRoot: geminiRoot, account: cred.email,
                                                 message: "Gemini CLI 额度接口暂不可用（\(error.localizedDescription)）")
                } else {
                    throw error
                }
            }
        } else {
            snapshot = localOnlySnapshot(geminiRoot: geminiRoot, account: nil, message: nil)
        }

        if !allDaily.isEmpty {
            let totals = GeminiLocalLogs.tokenTotals(geminiRoot: geminiRoot)
            snapshot.tokenUsage = totals.today
            snapshot.tokenBreakdown = TokenBreakdown(today: totals.today, last7: totals.last7, last30: totals.last30)
            snapshot.dailyTokens = Array(allDaily.suffix(30))
            snapshot.allDailyTokens = allDaily
            snapshot.allTimeTokens = allDaily.reduce(0) { $0 + $1.tokens }
            snapshot.hourlyTokens = GeminiLocalLogs.hourlyTokens(geminiRoot: geminiRoot)
        }
        return snapshot
    }

    private func localOnlySnapshot(geminiRoot: URL, account: String?, message: String?) -> ProviderSnapshot {
        let isAntigravity = GeminiLocalLogs.hasAntigravityTranscripts(geminiRoot: geminiRoot)
        return ProviderSnapshot(
            kind: .gemini,
            plan: isAntigravity ? "Antigravity" : "Gemini CLI",
            account: account,
            windows: [],
            balances: [],
            tokenUsage: nil,
            requestCount: nil,
            updatedAt: Date(),
            message: message
        )
    }

    // MARK: - 凭据发现

    private func discoverOAuthCredential(geminiRoot: URL) -> OAuthCredential? {
        // 1) 传统明文凭据文件 ~/.gemini/oauth_creds.json
        let credsURL = geminiRoot.appendingPathComponent("oauth_creds.json")
        if FileManager.default.fileExists(atPath: credsURL.path),
           let data = try? Data(contentsOf: credsURL),
           let cred = Self.parseOAuthCredentials(data, fallbackEmail: readActiveGoogleAccount(geminiRoot: geminiRoot)) {
            return cred
        }

        // 2) 新版 macOS Gemini CLI 默认将 Google OAuth 凭据写入登录钥匙串 "gemini-cli-oauth"
        if let raw = try? Support.run("/usr/bin/security", ["find-generic-password", "-s", "gemini-cli-oauth", "-w"]),
           let data = raw.data(using: .utf8),
           let cred = Self.parseOAuthCredentials(data, fallbackEmail: readActiveGoogleAccount(geminiRoot: geminiRoot)) {
            return cred
        }

        return nil
    }

    private func readActiveGoogleAccount(geminiRoot: URL) -> String? {
        let url = geminiRoot.appendingPathComponent("google_accounts.json")
        guard let dict = try? Support.dictionary(at: url) else { return nil }
        return Support.string(dict["active"])
    }

    static func parseOAuthCredentials(_ data: Data, fallbackEmail: String? = nil) -> OAuthCredential? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // 新版 Keychain 项可能包裹在 token / credentials 子对象中，兼容扁平与嵌套两种格式
        let container = (root["token"] as? [String: Any])
            ?? (root["credentials"] as? [String: Any])
            ?? root
        guard let accessToken = Support.string(container["access_token"] ?? container["accessToken"]) else { return nil }
        let idToken = Support.string(container["id_token"] ?? container["idToken"])
        let email = idToken.flatMap { Support.jwtClaims($0)?["email"] }.flatMap(Support.string)
            ?? Support.string(container["email"] ?? root["email"])
            ?? fallbackEmail
        return OAuthCredential(
            accessToken: accessToken,
            refreshToken: Support.string(container["refresh_token"] ?? container["refreshToken"]),
            idToken: idToken,
            expiresAt: Support.date(container["expiry_date"] ?? container["expires_at"] ?? container["expiresAt"]),
            email: email
        )
    }

    // MARK: - Cloud Code Assist 接口与解析

    private func fetchCodeAssist(accessToken: String) async throws -> CodeAssistInfo {
        let body = try JSONSerialization.data(withJSONObject: [
            "metadata": ["ideType": "GEMINI_CLI", "pluginType": "GEMINI"]
        ])
        let payload = try await Support.jsonRequest(
            Self.loadCodeAssistURL,
            method: "POST",
            bearer: accessToken,
            body: body,
            timeout: 10
        )
        return Self.parseCodeAssist(payload)
    }

    private func fetchUserQuota(accessToken: String, projectID: String?) async throws -> Any {
        var reqBody: [String: Any] = [:]
        if let projectID, !projectID.isEmpty { reqBody["project"] = projectID }
        let body = try JSONSerialization.data(withJSONObject: reqBody)
        return try await Support.jsonRequest(
            Self.retrieveUserQuotaURL,
            method: "POST",
            bearer: accessToken,
            body: body,
            timeout: 10
        )
    }

    static func parseCodeAssist(_ payload: Any) -> CodeAssistInfo {
        let root = payload as? [String: Any] ?? [:]
        let projectID: String?
        if let str = Support.string(root["cloudaicompanionProject"]) {
            projectID = str
        } else if let obj = root["cloudaicompanionProject"] as? [String: Any] {
            projectID = Support.string(obj["id"] ?? obj["projectId"])
        } else {
            projectID = nil
        }

        let currentTier = root["currentTier"] as? [String: Any]
        let tierName = Support.string(currentTier?["name"] ?? currentTier?["id"])
        return CodeAssistInfo(projectID: projectID, planName: formatTier(tierName))
    }

    /// 解析 `v1internal:retrieveUserQuota` 返回的 `buckets[]`。
    /// 同一模型可能返回多个 bucket（如 REQUESTS / TOKENS），按 modelId 聚合取剩余比例最低者。
    static func parseQuotaBuckets(_ payload: Any) -> [QuotaWindow] {
        let root = payload as? [String: Any] ?? [:]
        guard let buckets = root["buckets"] as? [[String: Any]] else { return [] }

        struct Aggregated {
            let modelID: String
            var remainingFraction: Double
            var resetAt: Date?
        }

        var byModel: [String: Aggregated] = [:]
        for bucket in buckets {
            guard let modelID = Support.string(bucket["modelId"] ?? bucket["model_id"]) else { continue }
            // 接口在满额时可能省略 remainingFraction，默认视为 1.0（已用 0%）
            let rawRemaining = Support.number(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) ?? 1.0
            let remaining = min(max(rawRemaining, 0.0), 1.0)
            let resetAt = Support.date(bucket["resetTime"] ?? bucket["reset_time"])

            if var existing = byModel[modelID] {
                if remaining < existing.remainingFraction {
                    existing.remainingFraction = remaining
                    existing.resetAt = resetAt ?? existing.resetAt
                }
                byModel[modelID] = existing
            } else {
                byModel[modelID] = Aggregated(modelID: modelID, remainingFraction: remaining, resetAt: resetAt)
            }
        }

        return byModel.values
            .sorted { lhs, rhs in
                let lRank = modelSortRank(lhs.modelID)
                let rRank = modelSortRank(rhs.modelID)
                if lRank != rRank { return lRank < rRank }
                return lhs.modelID < rhs.modelID
            }
            .map { item in
                let usedPercent = ((1.0 - item.remainingFraction) * 100.0 * 10).rounded() / 10
                return QuotaWindow(
                    title: formatModelTitle(item.modelID),
                    used: usedPercent,
                    limit: 100,
                    resetAt: item.resetAt
                )
            }
    }

    private static func formatTier(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower.contains("ultra") { return "Gemini Ultra" }
        if lower.contains("enterprise") { return "Gemini Enterprise" }
        if lower.contains("standard") || lower.contains("pro") { return "Gemini Pro" }
        if lower.contains("free") { return "Gemini Free" }
        return raw
    }

    private static func modelSortRank(_ modelID: String) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("pro") { return 0 }
        if lower.contains("flash-lite") { return 2 }
        if lower.contains("flash") { return 1 }
        return 3
    }

    static func formatModelTitle(_ modelID: String) -> String {
        let cleaned = modelID
            .replacingOccurrences(of: "-preview", with: "")
            .replacingOccurrences(of: "-exp", with: "")
        let parts = cleaned.split(separator: "-").map { segment -> String in
            let s = String(segment)
            if s.allSatisfy({ $0.isNumber || $0 == "." }) { return s }
            return s.prefix(1).uppercased() + s.dropFirst()
        }
        return parts.joined(separator: " ")
    }
}
