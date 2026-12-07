import Foundation

/// Claude Code 本地会话日志（`~/.claude/projects/<project>/*.jsonl`）的 token 统计。
///
/// Claude Code 的用量接口只返回窗口利用率、不返回 token 计数；但本地会话日志中每条
/// `type == "assistant"` 事件都带有 `message.model` 和 `message.usage`。
///
/// 实测去重与口径规则：
/// - 同一轮流式输出会产生多条共享相同 `message.id` 的记录（例如 thinking / tool_use / text 块），
///   且跨会话续写时同一个 `message.id` 也可能出现在多个 `.jsonl` 文件中。因此必须以
///   `message.id`（缺失时回退 `requestId` 或 `uuid`）为键做**全局去重**，每条消息取最大 token 数。
/// - 计费口径为 `input_tokens + output_tokens + cache_creation_input_tokens + cache_read_input_tokens`。
/// - 新版 Claude Code 偶尔会出现顶层四项全为 0、真实计数落在 `usage.iterations[]` 中的记录；
///   此时回退对 `iterations[]` 各项求和，避免漏算。
/// - 按文件 `mtime + size` 做内存与磁盘缓存（`LogParseCache`），未变化的文件不重读。
enum ClaudeLocalLogs {
    struct TokenTotals: Equatable, Sendable {
        var today = 0
        var last7 = 0
        var last30 = 0
    }

    struct MessageUsage: Codable, Equatable, Sendable {
        let hour: String
        let model: String
        let tokens: Int
    }

    /// model 字段缺失时的兜底名称（仅影响模型细分，不影响总量口径）。
    static let unknownModel = "未知模型"

    /// 默认项目日志根目录：优先 `CLAUDE_CONFIG_DIR/projects`，否则 `~/.claude/projects`。
    static func defaultProjectsRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let base = environment["CLAUDE_CONFIG_DIR"].flatMap(Support.string)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        return base.appendingPathComponent("projects")
    }

    /// path → (mtime, size, messageID → MessageUsage)
    private nonisolated(unsafe) static var cache: [String: (mtime: Date, size: UInt64, messages: [String: MessageUsage])] = [:]
    private static let lock = NSLock()
    /// 解析结果磁盘缓存：重启后免全量重新解析
    private static let diskCache = LogParseCache<[String: MessageUsage]>(name: "claude")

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
    static func tokenTotals(projectsRoot: URL, now: Date = Date()) -> TokenTotals {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        let last7Start = cal.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let last30Start = cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let last30Key = dayFormatter.string(from: last30Start)
        let last7Key = dayFormatter.string(from: last7Start)
        let todayKey = dayFormatter.string(from: dayStart)

        var totals = TokenTotals()
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: last30Start).values {
            let day = String(usage.hour.prefix(10))
            guard day >= last30Key else { continue }
            totals.last30 += usage.tokens
            if day >= last7Key { totals.last7 += usage.tokens }
            if day == todayKey { totals.today += usage.tokens }
        }
        return totals
    }

    /// 最近 days 天（含今天）的逐日 token 数，按本地自然日升序，无记录的日期为 0。
    static func dailyTokens(projectsRoot: URL, days: Int, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perDay: [String: Int] = [:]
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: firstDay).values {
            let day = String(usage.hour.prefix(10))
            guard day >= firstKey else { continue }
            perDay[day, default: 0] += usage.tokens
        }
        return (0..<days).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: offset, to: firstDay) else { return nil }
            return DailyTokenUsage(day: day, tokens: perDay[dayFormatter.string(from: day)] ?? 0)
        }
    }

    /// 全历史逐日 token 数，从最早有记录的日期铺到今天，中间无记录的日期补 0。
    static func allDailyTokens(projectsRoot: URL, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        var perDay: [String: Int] = [:]
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: .distantPast).values {
            perDay[String(usage.hour.prefix(10)), default: 0] += usage.tokens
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
    static func hourlyTokens(projectsRoot: URL, on day: Date = Date(), now: Date = Date()) -> [HourlyTokenUsage] {
        hourlySeries(from: hourlyTotals(projectsRoot: projectsRoot, on: day), on: day, now: now)
    }

    /// 最近 days 天（含今天）的逐日 token 用量，按模型拆分（升序，无记录日期补 0）。
    static func dailyTokensByModel(projectsRoot: URL, days: Int, now: Date = Date()) -> [ModelTokenSeries] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perModelPerDay: [String: [String: Int]] = [:]
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: firstDay).values {
            let day = String(usage.hour.prefix(10))
            guard day >= firstKey else { continue }
            perModelPerDay[usage.model, default: [:]][day, default: 0] += usage.tokens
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
    static func hourlyTokensByModel(projectsRoot: URL, on day: Date = Date(), now: Date = Date()) -> [ModelTokenSeries] {
        let dayStart = Calendar(identifier: .gregorian).startOfDay(for: day)
        let dayKey = dayFormatter.string(from: dayStart)
        var perModel: [String: [Int: Int]] = [:]
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: dayStart).values
        where usage.hour.hasPrefix(dayKey) {
            guard let hour = Int(usage.hour.suffix(2)) else { continue }
            perModel[usage.model, default: [:]][hour, default: 0] += usage.tokens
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

    /// 某天各小时的合计 token 数（跨模型求和）。
    private static func hourlyTotals(projectsRoot: URL, on day: Date) -> [Int: Int] {
        let dayStart = Calendar(identifier: .gregorian).startOfDay(for: day)
        let dayKey = dayFormatter.string(from: dayStart)
        var perHour: [Int: Int] = [:]
        for usage in deduplicatedMessages(projectsRoot: projectsRoot, modifiedSince: dayStart).values
        where usage.hour.hasPrefix(dayKey) {
            guard let hour = Int(usage.hour.suffix(2)) else { continue }
            perHour[hour, default: 0] += usage.tokens
        }
        return perHour
    }

    /// 把「小时 → token 数」铺成 0 点到 lastHour 的完整序列（今天截到当前小时）。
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

    /// 跨文件全局按 messageID 去重，同一条消息保留 token 数最大的记录。
    private static func deduplicatedMessages(projectsRoot: URL, modifiedSince startDate: Date) -> [String: MessageUsage] {
        var merged: [String: MessageUsage] = [:]
        for file in sessionFiles(projectsRoot: projectsRoot, modifiedSince: startDate) {
            for (msgID, usage) in perMessageTokens(file) {
                if let existing = merged[msgID], existing.tokens >= usage.tokens { continue }
                merged[msgID] = usage
            }
        }
        return merged
    }

    /// 枚举 `~/.claude/projects` 下所有 `.jsonl`（含子代理日志）；按 mtime 剪枝。
    private static func sessionFiles(projectsRoot: URL, modifiedSince startDate: Date) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: projectsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime, mtime < startDate { continue }
            files.append(url)
        }
        return files
    }

    /// 单文件的「messageID → MessageUsage」，带 mtime+size 内存与磁盘缓存。
    private static func perMessageTokens(_ url: URL) -> [String: MessageUsage] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? UInt64 else { return [:] }
        lock.lock()
        if let cached = cache[url.path], cached.mtime == mtime, cached.size == size {
            lock.unlock()
            return cached.messages
        }
        lock.unlock()

        if let value = diskCache.value(for: url.path, mtime: mtime, size: size) {
            lock.lock()
            cache[url.path] = (mtime, size, value)
            lock.unlock()
            return value
        }

        var messages: [String: MessageUsage] = [:]
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true)
            where line.contains("\"usage\"") && line.contains("\"assistant\"") {
                guard let data = line.data(using: .utf8),
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      event["type"] as? String == "assistant",
                      let message = event["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any],
                      let ts = Support.date(event["timestamp"]) else { continue }
                let tokens = Self.extractTotalTokens(from: usage)
                guard tokens > 0 else { continue }
                let model = Support.string(message["model"])
                    ?? Support.string(event["requestedModel"])
                    ?? unknownModel
                let msgID = Support.string(message["id"])
                    ?? Support.string(event["requestId"])
                    ?? Support.string(event["uuid"])
                    ?? "\(url.lastPathComponent)-\(ts.timeIntervalSince1970)-\(tokens)"
                let hour = hourFormatter.string(from: ts)
                let candidate = MessageUsage(hour: hour, model: model, tokens: tokens)
                if let existing = messages[msgID], existing.tokens >= candidate.tokens { continue }
                messages[msgID] = candidate
            }
        }

        lock.lock()
        cache[url.path] = (mtime, size, messages)
        lock.unlock()
        diskCache.insert(messages, for: url.path, mtime: mtime, size: size)
        return messages
    }

    /// 提取单条消息的总 token 数：优先顶层四项之和，顶层全为 0 时回退 `iterations[]` 之和。
    static func extractTotalTokens(from usage: [String: Any]) -> Int {
        let top = sumTokenFields(usage)
        if top > 0 { return top }
        guard let iterations = usage["iterations"] as? [[String: Any]] else { return 0 }
        return iterations.reduce(0) { $0 + sumTokenFields($1) }
    }

    private static func sumTokenFields(_ dict: [String: Any]) -> Int {
        let keys = [
            "input_tokens",
            "output_tokens",
            "cache_creation_input_tokens",
            "cache_read_input_tokens"
        ]
        return Int(keys.reduce(0.0) { $0 + max(0, Support.number(dict[$1]) ?? 0) })
    }
}
