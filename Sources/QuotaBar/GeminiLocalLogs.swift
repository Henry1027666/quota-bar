import Foundation

/// Gemini（Gemini CLI + Antigravity）本地会话日志的 token 统计。
///
/// 合并扫描 `~/.gemini` 下的两个互补来源：
/// 1. **Antigravity 会话日志**：`~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl`
///    每条 `type == "PLANNER_RESPONSE"` 事件记录了 `created_at`、`model`、`input_tokens`、
///    `cache_read_tokens`、`output_tokens`（实测三者互不重叠，之和即为本轮总 token）。
///    刻意跳过 `transcript_full.jsonl` 以免与 `transcript.jsonl` 重复计数。
/// 2. **Gemini CLI 会话日志**：`~/.gemini/tmp/<project_hash>/chats/session-*.json`（及 `.jsonl`）
///    每条消息带有 `timestamp`、`model` 和 `tokens`（`input + cached + output + thoughts + tool` 或 `total`）。
///
/// 按文件 `mtime + size` 做内存与磁盘缓存（`LogParseCache`），未变化的文件不重读。
enum GeminiLocalLogs {
    struct TokenTotals: Equatable, Sendable {
        var today = 0
        var last7 = 0
        var last30 = 0
    }

    /// model 字段缺失时的兜底名称（仅影响模型细分，不影响总量口径）。
    static let unknownModel = "未知模型"

    /// 默认 Gemini 根目录：优先 `GEMINI_HOME`，否则 `~/.gemini`。
    static func defaultGeminiRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        environment["GEMINI_HOME"].flatMap(Support.string)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    }

    /// path → (mtime, size, 逐模型每小时 token 数)
    private nonisolated(unsafe) static var cache: [String: (mtime: Date, size: UInt64, perHourByModel: [String: [String: Int]])] = [:]
    private static let lock = NSLock()
    /// 解析结果磁盘缓存：重启后免全量重新解析
    private static let diskCache = LogParseCache<[String: [String: Int]]>(name: "gemini")

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH"
        return f
    }()

    /// 统计今日 / 近 7 天 / 近 30 天（滚动窗口，均含今天）的 token 用量。
    static func tokenTotals(geminiRoot: URL, now: Date = Date()) -> TokenTotals {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        let last7Start = cal.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let last30Start = cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let last30Key = dayFormatter.string(from: last30Start)
        let last7Key = dayFormatter.string(from: last7Start)
        let todayKey = dayFormatter.string(from: dayStart)

        var totals = TokenTotals()
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: last30Start) {
            for perHour in perHourTokens(file).values {
                for (hourKey, tokens) in perHour {
                    let day = String(hourKey.prefix(10))
                    guard day >= last30Key else { continue }
                    totals.last30 += tokens
                    if day >= last7Key { totals.last7 += tokens }
                    if day == todayKey { totals.today += tokens }
                }
            }
        }
        return totals
    }

    /// 最近 days 天（含今天）的逐日 token 数，按本地自然日升序，无记录的日期为 0。
    static func dailyTokens(geminiRoot: URL, days: Int, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perDay: [String: Int] = [:]
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: firstDay) {
            for perHour in perHourTokens(file).values {
                for (hourKey, tokens) in perHour {
                    let day = String(hourKey.prefix(10))
                    guard day >= firstKey else { continue }
                    perDay[day, default: 0] += tokens
                }
            }
        }
        return (0..<days).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: offset, to: firstDay) else { return nil }
            return DailyTokenUsage(day: day, tokens: perDay[dayFormatter.string(from: day)] ?? 0)
        }
    }

    /// 全历史逐日 token 数，从最早有记录的日期铺到今天，中间无记录的日期补 0。
    static func allDailyTokens(geminiRoot: URL, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        var perDay: [String: Int] = [:]
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: .distantPast) {
            for perHour in perHourTokens(file).values {
                for (hourKey, tokens) in perHour {
                    perDay[String(hourKey.prefix(10)), default: 0] += tokens
                }
            }
        }
        guard let firstKey = perDay.keys.min(),
              let firstDay = dayFormatter.date(from: firstKey) else { return [] }
        let days = (cal.dateComponents([.day], from: firstDay, to: dayStart).day ?? 0) + 1
        return (0..<max(days, 0)).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: offset, to: firstDay) else { return nil }
            return DailyTokenUsage(day: day, tokens: perDay[dayFormatter.string(from: day)] ?? 0)
        }
    }

    /// 某天（默认今天）的逐小时 token 用量；今天只返回到当前小时，历史日期返回完整 24 小时。
    static func hourlyTokens(geminiRoot: URL, on day: Date = Date(), now: Date = Date()) -> [HourlyTokenUsage] {
        hourlySeries(from: hourlyTotals(geminiRoot: geminiRoot, on: day), on: day, now: now)
    }

    /// 最近 days 天（含今天）的逐日 token 用量，按模型拆分（升序，无记录日期补 0）。
    static func dailyTokensByModel(geminiRoot: URL, days: Int, now: Date = Date()) -> [ModelTokenSeries] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perModelPerDay: [String: [String: Int]] = [:]
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: firstDay) {
            for (model, perHour) in perHourTokens(file) {
                for (hourKey, tokens) in perHour {
                    let day = String(hourKey.prefix(10))
                    guard day >= firstKey else { continue }
                    perModelPerDay[model, default: [:]][day, default: 0] += tokens
                }
            }
        }
        return perModelPerDay.compactMap { model, perDay in
            let points = (0..<days).compactMap { offset -> DailyTokenUsage? in
                guard let day = cal.date(byAdding: .day, value: offset, to: firstDay) else { return nil }
                return DailyTokenUsage(day: day, tokens: perDay[dayFormatter.string(from: day)] ?? 0)
            }
            let series = ModelTokenSeries(model: model, points: points)
            return series.total > 0 ? series : nil
        }
        .sorted { $0.total > $1.total }
    }

    /// 某天（默认今天）的逐小时 token 用量，按模型拆分；只返回该天有数据的模型，按合计降序。
    static func hourlyTokensByModel(geminiRoot: URL, on day: Date = Date(), now: Date = Date()) -> [ModelTokenSeries] {
        let dayStart = Calendar(identifier: .gregorian).startOfDay(for: day)
        let dayKey = dayFormatter.string(from: dayStart)
        var perModel: [String: [Int: Int]] = [:]
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: dayStart) {
            for (model, perHour) in perHourTokens(file) {
                for (key, tokens) in perHour where key.hasPrefix(dayKey) {
                    guard let hour = Int(key.suffix(2)) else { continue }
                    perModel[model, default: [:]][hour, default: 0] += tokens
                }
            }
        }
        return perModel.compactMap { model, perHour -> ModelTokenSeries? in
            let points = hourlySeries(from: perHour, on: day, now: now).map {
                DailyTokenUsage(day: $0.hour, tokens: $0.tokens)
            }
            let series = ModelTokenSeries(model: model, points: points)
            return series.total > 0 ? series : nil
        }
        .sorted { $0.total > $1.total }
    }

    /// 检测是否存在 Antigravity 会话日志（用于区分纯 Antigravity 与 Gemini CLI 套餐文案）。
    static func hasAntigravityTranscripts(geminiRoot: URL) -> Bool {
        !antigravityTranscriptFiles(geminiRoot: geminiRoot, modifiedSince: .distantPast).isEmpty
    }

    private static func hourlyTotals(geminiRoot: URL, on day: Date) -> [Int: Int] {
        let dayStart = Calendar(identifier: .gregorian).startOfDay(for: day)
        let dayKey = dayFormatter.string(from: dayStart)
        var perHour: [Int: Int] = [:]
        for file in logFiles(geminiRoot: geminiRoot, modifiedSince: dayStart) {
            for modelPerHour in perHourTokens(file).values {
                for (key, tokens) in modelPerHour where key.hasPrefix(dayKey) {
                    guard let hour = Int(key.suffix(2)) else { continue }
                    perHour[hour, default: 0] += tokens
                }
            }
        }
        return perHour
    }

    private static func hourlySeries(from perHour: [Int: Int], on day: Date, now: Date) -> [HourlyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: day)
        let isToday = dayFormatter.string(from: dayStart) == dayFormatter.string(from: now)
        let lastHour = isToday ? cal.component(.hour, from: now) : 23
        return (0...lastHour).compactMap { hour in
            cal.date(byAdding: .hour, value: hour, to: dayStart).map {
                HourlyTokenUsage(hour: $0, tokens: perHour[hour] ?? 0)
            }
        }
    }

    // MARK: - 文件发现

    private static func logFiles(geminiRoot: URL, modifiedSince startDate: Date) -> [URL] {
        antigravityTranscriptFiles(geminiRoot: geminiRoot, modifiedSince: startDate)
            + geminiCLIChatFiles(geminiRoot: geminiRoot, modifiedSince: startDate)
    }

    /// Antigravity: `~/.gemini/antigravity/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`
    private static func antigravityTranscriptFiles(geminiRoot: URL, modifiedSince startDate: Date) -> [URL] {
        let brainRoot = geminiRoot.appendingPathComponent("antigravity/brain")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: brainRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for convDir in entries {
            let transcript = convDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard FileManager.default.fileExists(atPath: transcript.path) else { continue }
            let mtime = (try? transcript.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime, mtime < startDate { continue }
            files.append(transcript)
        }
        return files
    }

    /// Gemini CLI: `~/.gemini/tmp/<project_hash>/chats/session-*.json[l]`
    private static func geminiCLIChatFiles(geminiRoot: URL, modifiedSince startDate: Date) -> [URL] {
        let tmpRoot = geminiRoot.appendingPathComponent("tmp")
        guard let enumerator = FileManager.default.enumerator(
            at: tmpRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            guard url.deletingLastPathComponent().lastPathComponent == "chats",
                  url.pathExtension == "json" || url.pathExtension == "jsonl" else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime, mtime < startDate { continue }
            files.append(url)
        }
        return files
    }

    // MARK: - 单文件解析与缓存

    private static func perHourTokens(_ url: URL) -> [String: [String: Int]] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? UInt64 else { return [:] }
        lock.lock()
        if let cached = cache[url.path], cached.mtime == mtime, cached.size == size {
            lock.unlock()
            return cached.perHourByModel
        }
        lock.unlock()

        if let value = diskCache.value(for: url.path, mtime: mtime, size: size) {
            lock.lock()
            cache[url.path] = (mtime, size, value)
            lock.unlock()
            return value
        }

        let perHourByModel: [String: [String: Int]]
        if url.lastPathComponent == "transcript.jsonl" {
            perHourByModel = parseAntigravityTranscript(at: url)
        } else if url.pathExtension == "jsonl" {
            perHourByModel = parseGeminiCLIJSONL(at: url)
        } else {
            perHourByModel = parseGeminiCLISessionJSON(at: url, fallbackDate: mtime)
        }

        lock.lock()
        cache[url.path] = (mtime, size, perHourByModel)
        lock.unlock()
        diskCache.insert(perHourByModel, for: url.path, mtime: mtime, size: size)
        return perHourByModel
    }

    /// 解析 Antigravity `transcript.jsonl` 中的 `PLANNER_RESPONSE` 行。
    private static func parseAntigravityTranscript(at url: URL) -> [String: [String: Int]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var perHourByModel: [String: [String: Int]] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true)
        where line.contains("\"PLANNER_RESPONSE\"") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "PLANNER_RESPONSE",
                  let ts = Support.date(obj["created_at"]) else { continue }
            let input = max(0, Support.number(obj["input_tokens"]) ?? 0)
            let cached = max(0, Support.number(obj["cache_read_tokens"]) ?? 0)
            let output = max(0, Support.number(obj["output_tokens"]) ?? 0)
            let total = Int(input + cached + output)
            guard total > 0 else { continue }
            let model = Support.string(obj["model"]) ?? unknownModel
            let hour = hourFormatter.string(from: ts)
            perHourByModel[model, default: [:]][hour, default: 0] += total
        }
        return perHourByModel
    }

    /// 解析 Gemini CLI 的 `session-*.json`（支持 `messages[].tokens` 以及顶层 `usage_metadata`）。
    private static func parseGeminiCLISessionJSON(at url: URL, fallbackDate: Date) -> [String: [String: Int]] {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var perHourByModel: [String: [String: Int]] = [:]
        let defaultModel = Support.string(root["model"]) ?? unknownModel
        let sessionTime = Support.date(root["lastUpdated"] ?? root["startTime"]) ?? fallbackDate

        if let messages = root["messages"] as? [[String: Any]], !messages.isEmpty {
            for msg in messages {
                guard let tokensDict = (msg["tokens"] as? [String: Any])
                    ?? (msg["usageMetadata"] as? [String: Any])
                    ?? (msg["usage_metadata"] as? [String: Any]) else { continue }
                let total = extractGeminiCLITokens(tokensDict)
                guard total > 0 else { continue }
                let ts = Support.date(msg["timestamp"] ?? msg["createdAt"]) ?? sessionTime
                let model = Support.string(msg["model"]) ?? defaultModel
                perHourByModel[model, default: [:]][hourFormatter.string(from: ts), default: 0] += total
            }
        } else if let meta = (root["usage_metadata"] as? [String: Any])
            ?? (root["usageMetadata"] as? [String: Any]) {
            let total = extractGeminiCLITokens(meta)
            if total > 0 {
                perHourByModel[defaultModel, default: [:]][hourFormatter.string(from: sessionTime), default: 0] += total
            }
        }
        return perHourByModel
    }

    /// 解析 Gemini CLI 的 `.jsonl` 逐行会话记录。
    private static func parseGeminiCLIJSONL(at url: URL) -> [String: [String: Int]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var perHourByModel: [String: [String: Int]] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true)
        where line.contains("token") || line.contains("usage") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tokensDict = (obj["tokens"] as? [String: Any])
                    ?? (obj["usageMetadata"] as? [String: Any])
                    ?? (obj["usage_metadata"] as? [String: Any]),
                  let ts = Support.date(obj["timestamp"] ?? obj["created_at"]) else { continue }
            let total = extractGeminiCLITokens(tokensDict)
            guard total > 0 else { continue }
            let model = Support.string(obj["model"]) ?? unknownModel
            perHourByModel[model, default: [:]][hourFormatter.string(from: ts), default: 0] += total
        }
        return perHourByModel
    }

    private static func extractGeminiCLITokens(_ dict: [String: Any]) -> Int {
        if let total = Support.firstNumber(in: dict, keys: ["total", "totalTokenCount", "total_token_count"]),
           total > 0 {
            return Int(total)
        }
        let parts = [
            "input", "promptTokenCount", "prompt_token_count",
            "output", "candidatesTokenCount", "candidates_token_count",
            "cached", "cachedContentTokenCount", "cached_content_token_count",
            "thoughts", "thoughtsTokenCount", "thoughts_token_count",
            "tool", "toolUsePromptTokenCount"
        ]
        var sum = 0.0
        for key in parts {
            if let v = Support.number(dict[key]), v > 0 { sum += v }
        }
        return Int(sum)
    }
}
