import Foundation

/// Codex 本地会话日志（~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl）的 token 统计。
///
/// Codex 的用量接口只返回窗口百分比、不返回 token 计数；但本地会话日志中每轮对话
/// 都会产生一条 `token_count` 事件，`payload.info.last_token_usage.total_tokens`
/// 是该轮的精确增量。按事件时间戳归并到本地自然小时，即可得出逐小时 / 逐日 /
/// 今日 / 近 7 天 / 近 30 天各级口径的用量。
///
/// 旧日志会被 Codex 压缩为 `.jsonl.zst`（约一周前的会话），更早的还会移入
/// `~/.codex/archived_sessions/`（扁平目录，日期取自文件名）；两者都会扫描，
/// 压缩文件用项目内置的 zstd 解压器解开（随包编译，不依赖系统 zstd 命令）。
///
/// 模型维度：`token_count` 自身不带模型名，但每一轮对话前会写入一条 `turn_context`
/// 记录（`payload.model`）。因此顺序扫描文件、把「最近一次见到的 turn_context.model」
/// 作为后续 token_count 的归属模型即可。实测 314 个会话文件中 turn_context 无缺失；
/// 若个别文件确实缺失（或 token_count 出现在首个 turn_context 之前），归入 unknownModel，
/// 仍然计入总量，只是细分曲线里显示为「未知模型」。
///
/// 日志量大（数百 MB），按文件 mtime+size 做内存缓存，未变化的文件不重读。
enum CodexLocalLogs {
    struct TokenTotals: Equatable, Sendable {
        var today = 0
        var last7 = 0
        var last30 = 0
    }

    /// turn_context 缺失时的兜底模型名（仅影响模型细分，不影响总量口径）。
    static let unknownModel = "未知模型"

    /// path → (mtime, size, 逐模型每小时 token 数)
    private nonisolated(unsafe) static var cache: [String: (mtime: Date, size: UInt64, perHourByModel: [String: [String: Int]])] = [:]
    private static let lock = NSLock()
    /// 解析结果磁盘缓存：重启后免全量重新解压/解析，只有新增/变化的文件才重新读
    private static let diskCache = LogParseCache<[String: [String: Int]]>(name: "codex")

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

    /// 统计今日 / 近 7 天 / 近 30 天（滚动窗口，均含今天）的 token 用量。sessionsRoot 为 ~/.codex/sessions。
    static func tokenTotals(sessionsRoot: URL, now: Date = Date()) -> TokenTotals {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        let last7Start = cal.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let last30Start = cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let last30Key = dayFormatter.string(from: last30Start)
        let last7Key = dayFormatter.string(from: last7Start)
        let todayKey = dayFormatter.string(from: dayStart)

        var totals = TokenTotals()
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: last30Key) {
            // 逐模型展开：同一小时可能跨多个模型，需把各模型的该小时用量相加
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
    static func dailyTokens(sessionsRoot: URL, days: Int, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perDay: [String: Int] = [:]
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: firstKey) {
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
    static func allDailyTokens(sessionsRoot: URL, now: Date = Date()) -> [DailyTokenUsage] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        var perDay: [String: Int] = [:]
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: "") {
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
    static func hourlyTokens(sessionsRoot: URL, on day: Date = Date(), now: Date = Date()) -> [HourlyTokenUsage] {
        let perHour = hourlyTotals(sessionsRoot: sessionsRoot, on: day)
        return hourlySeries(from: perHour, on: day, now: now)
    }

    /// 最近 days 天（含今天）的逐日 token 用量，按模型拆分（升序，无记录日期补 0）。
    /// 只返回窗口内有数据的模型，按合计降序。
    static func dailyTokensByModel(sessionsRoot: URL, days: Int, now: Date = Date()) -> [ModelTokenSeries] {
        let cal = Calendar(identifier: .gregorian)
        let dayStart = cal.startOfDay(for: now)
        guard let firstDay = cal.date(byAdding: .day, value: -(days - 1), to: dayStart) else { return [] }
        let firstKey = dayFormatter.string(from: firstDay)

        var perModelPerDay: [String: [String: Int]] = [:]
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: firstKey) {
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
    static func hourlyTokensByModel(sessionsRoot: URL, on day: Date = Date(), now: Date = Date()) -> [ModelTokenSeries] {
        let dayStart = Calendar(identifier: .gregorian).startOfDay(for: day)
        let dayKey = dayFormatter.string(from: dayStart)
        var perModel: [String: [Int: Int]] = [:]
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: dayKey) {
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

    /// 某天各小时的合计 token 数（跨模型求和）。
    private static func hourlyTotals(sessionsRoot: URL, on day: Date) -> [Int: Int] {
        let dayKey = dayFormatter.string(from: Calendar(identifier: .gregorian).startOfDay(for: day))
        var perHour: [Int: Int] = [:]
        for file in sessionFiles(sessionsRoot: sessionsRoot, since: dayKey) {
            for modelPerHour in perHourTokens(file).values {
                for (key, tokens) in modelPerHour where key.hasPrefix(dayKey) {
                    guard let hour = Int(key.suffix(2)) else { continue }
                    perHour[hour, default: 0] += tokens
                }
            }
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

    /// sessions 主目录按 YYYY/MM/DD 组织（本地日期），归档目录为扁平结构、日期在文件名里。
    /// 两处都只挑 rollout 日志（.jsonl 或 Codex 压缩产生的 .jsonl.zst），按文件名去重。
    private static func sessionFiles(sessionsRoot: URL, since startKey: String) -> [URL] {
        var files: [URL] = []
        var seen = Set<String>()

        if let enumerator = FileManager.default.enumerator(
            at: sessionsRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator
            where url.pathExtension == "jsonl" || url.lastPathComponent.hasSuffix(".jsonl.zst") {
                // 路径形如 .../sessions/2026/09/30/rollout-xxx.jsonl[.zst]
                let day = url.deletingLastPathComponent().lastPathComponent
                let month = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                let year = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                let key = "\(year)-\(month)-\(day)"
                guard key.count == 10, key >= startKey else { continue }
                if seen.insert(url.lastPathComponent).inserted { files.append(url) }
            }
        }

        // 归档目录：~/.codex/archived_sessions/rollout-YYYY-MM-DDTHH-MM-SS-*.jsonl.zst
        let archivedRoot = sessionsRoot.deletingLastPathComponent().appendingPathComponent("archived_sessions")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: archivedRoot.path) {
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl.zst") {
                let key = String(name.dropFirst("rollout-".count).prefix(10))
                guard key.count == 10, key >= startKey else { continue }
                if seen.insert(name).inserted {
                    files.append(archivedRoot.appendingPathComponent(name))
                }
            }
        }
        return files
    }

    /// 读取日志文本；`.jsonl.zst` 用内置的 zstd 解压器解开（与 DSHLogZstd 同一实现，
    /// 随包编译、不依赖系统 zstd 命令——从 Finder 启动的 GUI 进程 PATH 里没有 Homebrew）。
    private static func logText(_ url: URL) -> String? {
        guard url.lastPathComponent.hasSuffix(".zst") else {
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return DSHLogZstd.decompressText(at: url)
    }

    /// 单文件的「模型 → 每小时 token 数」，带 mtime+size 缓存。
    ///
    /// 必须单次顺序扫描：模型归属依赖前文出现的 turn_context，分行过滤会丢掉这个上下文。
    /// 只解析同时含 `token_count` 或 `turn_context` 的行，其余行（占日志绝大多数）快速跳过。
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

        // 内存未命中 → 查磁盘缓存（重启后的热路径）
        if let value = diskCache.value(for: url.path, mtime: mtime, size: size) {
            lock.lock()
            cache[url.path] = (mtime, size, value)
            lock.unlock()
            return value
        }

        var perHourByModel: [String: [String: Int]] = [:]
        var currentModel = unknownModel
        if let text = logText(url) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                // turn_context：记录本轮的模型名，供后续 token_count 归属
                if line.contains("\"turn_context\"") {
                    if let data = line.data(using: .utf8),
                       let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       event["type"] as? String == "turn_context",
                       let payload = event["payload"] as? [String: Any],
                       let model = payload["model"] as? String, !model.isEmpty {
                        currentModel = model
                    }
                    continue
                }
                guard line.contains("\"type\":\"token_count\"") else { continue }
                guard let data = line.data(using: .utf8),
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let payload = event["payload"] as? [String: Any],
                      let info = payload["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any],
                      let total = Support.number(last["total_tokens"]),
                      let ts = Support.date(event["timestamp"]) else { continue }
                perHourByModel[currentModel, default: [:]][hourFormatter.string(from: ts), default: 0] += Int(total)
            }
        }

        lock.lock()
        cache[url.path] = (mtime, size, perHourByModel)
        lock.unlock()
        diskCache.insert(perHourByModel, for: url.path, mtime: mtime, size: size)
        return perHourByModel
    }
}
