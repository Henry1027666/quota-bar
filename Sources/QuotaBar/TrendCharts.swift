import Charts
import SwiftUI

/// Token 活动口径：近 30 天逐日、近 12 周逐周、近 12 个月逐月、全历史点阵。
enum TrendPeriod: String, CaseIterable, Identifiable {
    case daily, weekly, monthly, all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .daily: "每日"
        case .weekly: "每周"
        case .monthly: "每月"
        case .all: "累计"
        }
    }

    var days: Int {
        switch self {
        case .daily: 30
        case .weekly: 84
        case .monthly: 365
        case .all: 0
        }
    }
}

private var activityCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.firstWeekday = 2
    return calendar
}

func activityDateRange(startingAt date: Date, unit: Calendar.Component,
                       calendar: Calendar? = nil) -> String {
    let calendar = calendar ?? activityCalendar
    guard let interval = calendar.dateInterval(of: unit, for: date) else { return "" }
    let dateFormat = Date.FormatStyle(date: .abbreviated, time: .omitted, calendar: calendar,
                                      timeZone: calendar.timeZone)
    if unit == .day {
        let timeFormat = dateFormat.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        return "\(interval.start.formatted(timeFormat)) – \(interval.end.formatted(timeFormat))"
    }
    let last = calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.start
    return "\(interval.start.formatted(dateFormat)) – \(last.formatted(dateFormat))"
}

/// 把逐日序列按自然周（周一起）或自然月聚合，其余口径保持原序列。
func aggregateDailyTokens(_ points: [DailyTokenUsage], period: TrendPeriod) -> [DailyTokenUsage] {
    guard period == .weekly || period == .monthly else { return points }
    let cal = activityCalendar
    let component: Calendar.Component = period == .weekly ? .weekOfYear : .month
    var totals: [Date: Int] = [:]
    for point in points {
        guard let start = cal.dateInterval(of: component, for: point.day)?.start else { continue }
        totals[start, default: 0] += point.tokens
    }
    return totals.keys.sorted().map { DailyTokenUsage(day: $0, tokens: totals[$0] ?? 0) }
}

/// 点阵按连续自然日对齐，纳入所有厂商可用的最早与最新日期。
func contributionWeeks(from first: Date, through last: Date) -> [[Date?]] {
    let calendar = Calendar(identifier: .gregorian)
    let days = (calendar.dateComponents([.day], from: first, to: last).day ?? 0) + 1
    guard days > 0 else { return [] }
    let leading = (calendar.component(.weekday, from: first) + 5) % 7
    let cells = Array(repeating: nil as Date?, count: leading) + (0..<days).map {
        calendar.date(byAdding: .day, value: $0, to: first)
    }
    return stride(from: 0, to: cells.count, by: 7).map { start in
        let week = Array(cells[start..<min(start + 7, cells.count)])
        return week + Array(repeating: nil, count: 7 - week.count)
    }
}

/// 一个厂商的逐日 token 序列（综合趋势图 / 点阵图用）。
struct ProviderTrend: Identifiable {
    let kind: ProviderKind
    let days: [DailyTokenUsage]

    var id: ProviderKind { kind }
}

/// 厂商或模型的 Token 序列。
struct ChartSeries: Identifiable {
    /// 序列显示名（图例与悬停气泡用）。总用量用厂商名，模型用模型名。
    let name: String
    /// 该序列的采样点（逐日或逐小时，与同一张图内其他序列同轴）。
    let points: [DailyTokenUsage]
    let color: Color
    /// true 表示这是总用量序列（不代表某个模型）。
    let isPrimary: Bool

    var id: String { name }

    /// 合计，用于图例排序与零用量过滤。
    var total: Int { points.reduce(0) { $0 + $1.tokens } }

    /// 复制一份并改写 isPrimary：无模型维度时把总量当作唯一的分段来画。
    func replacingPrimary(_ value: Bool) -> ChartSeries {
        ChartSeries(name: name, points: points, color: color, isPrimary: value)
    }
}

/// 模型曲线配色：以厂商品牌色为基准，在 HSB 空间沿「亮度 / 饱和度 / 色相」三个方向
/// 拉开差距，保证同色系观感下相邻模型仍可区分。索引超出预设长度时循环取用。
func modelTint(_ base: Color, index: Int) -> Color {
    // 预设档位：亮度优先拉开，其次色相偏移（避免整组曲线同色难辨）
    let variants: [(brightness: Double, saturation: Double, hueShift: Double)] = [
        (1.0, 0.72, 0.0),
        (0.72, 0.95, 0.05),
        (1.0, 0.42, -0.06),
        (0.55, 0.85, 0.11),
        (0.88, 0.55, 0.17),
        (0.42, 0.9, -0.11)
    ]
    let v = variants[index % variants.count]
    let ns = NSColor(base).usingColorSpace(.deviceRGB) ?? .systemBlue
    var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
    ns.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
    // 色相环绕到 [0,1)，亮度钳制到可见区间（纯黑/纯白曲线都不可辨）
    let newHue = (hue + CGFloat(v.hueShift)).truncatingRemainder(dividingBy: 1)
    let wrappedHue = newHue < 0 ? newHue + 1 : newHue
    let newBri = min(max(bri * CGFloat(v.brightness), 0.35), 1.0)
    let newSat = min(max(sat * CGFloat(v.saturation), 0.25), 1.0)
    return Color(hue: Double(wrappedHue), saturation: Double(newSat),
                 brightness: Double(newBri), opacity: 1)
}

extension ProviderState {
    var tier: PlanTier {
        if case .ready(let snapshot) = self { return snapshot.planTier }
        return .free
    }

    var snapshot: ProviderSnapshot? {
        if case .ready(let snapshot) = self { return snapshot }
        return nil
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// 可见厂商按「token plan → API → free」排序，free 统一排最下方；同档保持稳定顺序。
/// 菜单栏面板的厂商切换器按此顺序展示。
func sortedVisibleKinds(states: [ProviderKind: ProviderState]) -> [ProviderKind] {
    let visible = ProviderKind.allCases.filter {
        guard let state = states[$0] else { return false }
        if case .notDetected = state { return false }
        return true
    }
    return visible.sorted { lhs, rhs in
        let lt = states[lhs]?.tier ?? .free
        let rt = states[rhs]?.tier ?? .free
        if lt != rt { return lt < rt }
        return lhs.rawValue < rhs.rawValue
    }
}

/// 今日 / 自然周（周一起）/ 自然月 / 全历史累计 Token 汇总。
/// 优先使用同一条全历史逐日序列计算；没有精确日志时才回退到快照或采样增量。
@MainActor
func tokenDeltas(kinds: [ProviderKind], states: [ProviderKind: ProviderState],
                 now: Date = Date()) -> (today: Int, week: Int, month: Int, all: Int)? {
    var cal = Calendar(identifier: .gregorian)
    cal.firstWeekday = 2
    let dayStart = cal.startOfDay(for: now)
    let weekStart = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? dayStart
    let monthStart = cal.dateInterval(of: .month, for: now)?.start ?? dayStart
    var today = 0, week = 0, month = 0, all = 0, found = false

    for kind in kinds {
        guard case .ready(let snapshot) = states[kind] else { continue }
        if let daily = snapshot.allDailyTokens, !daily.isEmpty {
            found = true
            for point in daily {
                all += point.tokens
                if point.day >= monthStart { month += point.tokens }
                if point.day >= weekStart { week += point.tokens }
                if point.day >= dayStart { today += point.tokens }
            }
            continue
        }
        if let breakdown = snapshot.tokenBreakdown {
            found = true
            today += breakdown.today
            week += breakdown.last7
            month += breakdown.last30
        } else if snapshot.tokenUsage != nil {
            found = true
            today += Int(UsageHistory.shared.delta(kind: kind, key: "tokens", since: dayStart, now: now) ?? 0)
            week += Int(UsageHistory.shared.delta(kind: kind, key: "tokens", since: weekStart, now: now) ?? 0)
            month += Int(UsageHistory.shared.delta(kind: kind, key: "tokens", since: monthStart, now: now) ?? 0)
        }
        if let total = snapshot.allTimeTokens {
            found = true
            all += total
        } else if snapshot.tokenUsage != nil {
            all += UsageHistory.shared.dailyDeltas(kind: kind, key: "tokens", days: 365, now: now)
                .reduce(0) { $0 + $1.tokens }
        }
    }
    return found ? (today, week, month, all) : nil
}

/// 同名余额合并展示，保持首次出现的顺序。
func displayBalances(
    kind: ProviderKind,
    snapshot: ProviderSnapshot,
    includeRecentConsumption: Bool = false,
    separator: String = " / "
) -> [(label: String, text: String)] {
    var order: [String] = []
    var grouped: [String: [MoneyBalance]] = [:]
    for balance in snapshot.balances {
        if kind == .deepSeek, !includeRecentConsumption, balance.label == "近30天消费" { continue }
        if grouped[balance.label] == nil { order.append(balance.label) }
        grouped[balance.label, default: []].append(balance)
    }
    return order.map { label in
        (label, grouped[label]!.map(balanceText).joined(separator: separator))
    }
}

func balanceText(_ balance: MoneyBalance) -> String {
    let locale = AppLanguage.current.locale
    if balance.currency.lowercased() == "credits" {
        return "\(balance.amount.formatted(.number.precision(.fractionLength(0...2)).locale(locale))) credits"
    }
    return "\(balance.currency) \(balance.amount.formatted(.number.precision(.fractionLength(2)).locale(locale)))"
}

struct QuotaRow: View {
    let window: QuotaWindow
    let tint: Color
    var compact = false
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L10n.windowTitle(window.title, lang: appLanguage))
                    .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 2)
                if !compact, let resetAt = window.resetAt {
                    Group {
                        if appLanguage == .zh {
                            Text("重置 \(resetAt, style: .relative)")
                        } else {
                            Text("Resets \(resetAt, style: .relative)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(L10n.text("重置时间 \(resetAt.formatted())", "Resets at \(resetAt.formatted())", lang: appLanguage))
                }

                let percent = (1 - window.fraction).formatted(.percent.precision(.fractionLength(0)))
                let remainText = L10n.text("剩余 \(percent)", "\(percent) left", lang: appLanguage)
                Text(compact ? percent : remainText)
                    .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
                    .fixedSize()
                    .monospacedDigit()
                    .accessibilityLabel(remainText)
            }

            CapsuleTrack(fraction: 1 - window.fraction, tint: progressTint)
                .accessibilityHidden(true)
        }
    }

    private var progressTint: Color {
        if window.fraction >= 0.9 { return .red }
        if window.fraction >= 0.7 { return .orange }
        return tint
    }
}

/// 胶囊进度条：浅色轨道 + 品牌色填充，比系统 ProgressView 更饱满。
private struct CapsuleTrack: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(tint)
                    .frame(width: fraction > 0 ? max(6, geo.size.width * fraction) : 0)
            }
        }
        .frame(height: 6)
        .animation(reduceMotion ? nil : AppMotion.progress, value: fraction)
    }
}

/// Token 活动图：口径由面板的分段控件选择，切换时固定图表高度，避免布局抖动。
struct TrendChartPager: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let kinds: [ProviderKind]
    /// 取厂商最新快照（UsageTrendData 需要快照里的逐日/逐小时精确数据）。
    let snapshot: (ProviderKind) -> ProviderSnapshot?
    var chartHeight: CGFloat = 96
    /// 当前活动统计口径，由面板分段控件驱动。
    @Binding var period: TrendPeriod
    /// 刷新令牌（store.lastRefreshedAt）：快照更新后重新加载趋势。
    var reloadToken: Date? = nil
    var fitAllHistory = false

    /// nil = 加载中。趋势数据在后台线程解析（日志文件量大），加载期间显示占位。
    @State private var dailyTrends: [ProviderTrend]?
    @State private var loadedPeriod: TrendPeriod?
    @State private var loadedKinds: [ProviderKind] = []
    /// 单厂商作用域下的「总用量 + 各模型」曲线组（总览作用域恒为 nil，不参与渲染）。
    @State private var dailySeries: [ChartSeries]?

    private var displayedPeriod: TrendPeriod { loadedPeriod ?? period }
    private var displayedKinds: [ProviderKind] { loadedKinds.isEmpty ? kinds : loadedKinds }

    /// 是否单厂商作用域：此时曲线图展开到「总用量 + 各模型」。
    private var isSingleProvider: Bool { displayedKinds.count == 1 }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                if displayedPeriod != .all || fitAllHistory {
                    ForEach(legendEntries.prefix(3)) { entry in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(entry.color)
                                .frame(width: 7, height: 7)
                            Text(entry.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if legendEntries.count > 3 {
                        Text("+\(legendEntries.count - 3)")
                    }
                }
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(height: 16)

            Group {
                if let dailySeries, isSingleProvider {
                    if dailySeries.isEmpty {
                        chartPlaceholder(L10n.text("该时段无用量数据", "No usage in this period", lang: AppLanguage.current))
                    } else if displayedPeriod == .all && !fitAllHistory {
                        MultiSeriesContributionGrid(series: dailySeries, cellSize: gridCellSize)
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.98, anchor: .bottom))
                            )
                    } else {
                        MultiSeriesTrendChart(
                            series: fitAllHistory && displayedPeriod == .all ? dailySeries.filter(\.isPrimary) : dailySeries,
                            tint: displayedKinds[0].tint, xUnit: chartXUnit
                        )
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.98, anchor: .bottom))
                            )
                    }
                } else if let dailyTrends {
                    if dailyTrends.isEmpty {
                        chartPlaceholder(L10n.text("该时段无用量数据", "No usage in this period", lang: AppLanguage.current))
                    } else if displayedPeriod == .all && !fitAllHistory {
                        ContributionGrid(trends: dailyTrends, cellSize: gridCellSize)
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.98, anchor: .bottom))
                            )
                    } else {
                        // 与单厂商图同口径：各厂商按品牌色堆叠成柱，柱高为当日总量
                        MultiSeriesTrendChart(series: overviewStackedSeries,
                                              tint: dailyTrends.first?.kind.tint ?? .accentColor,
                                              xUnit: chartXUnit)
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.98, anchor: .bottom))
                            )
                    }
                } else {
                    chartPlaceholder(L10n.text("加载中…", "Loading…", lang: AppLanguage.current))
                }
            }
            .frame(height: chartHeight)
            // 切口径时新旧图表交叉淡入淡出
            .animation(reduceMotion ? nil : AppMotion.chart, value: displayedPeriod)
            .animation(reduceMotion ? nil : AppMotion.chart, value: displayedKinds)
        }
        .task(id: reloadID) {
            await reload()
        }
    }

    /// 触发趋势重载的条件组合：周期、厂商范围、快照刷新时间。
    private var reloadID: String {
        "\(period.title)-\(kinds.map(\.rawValue).joined())-\(reloadToken?.timeIntervalSince1970 ?? 0)"
    }

    private func dailyLoadDays(endingOn end: Date) -> Int {
        guard period == .weekly || period == .monthly else { return period.days }
        let cal = activityCalendar
        let component: Calendar.Component = period == .weekly ? .weekOfYear : .month
        guard let currentStart = cal.dateInterval(of: component, for: end)?.start,
              let firstDay = cal.date(byAdding: component, value: -11, to: currentStart) else {
            return period.days
        }
        let dayEnd = cal.startOfDay(for: end)
        return (cal.dateComponents([.day], from: firstDay, to: dayEnd).day ?? 0) + 1
    }

    /// 后台加载当前周期的厂商趋势序列（UsageTrendData 内部已把文件 IO 放到非主线程）。
    /// 单厂商作用域额外加载模型维度，组装成「总用量 + 各模型」曲线组。
    private func reload() async {
        let end = Date()
        let requestedPeriod = period
        let requestedKinds = kinds
        let binning: TrendPeriod = fitAllHistory && requestedPeriod == .all ? .monthly : requestedPeriod
        let loadDays = dailyLoadDays(endingOn: end)
        if requestedKinds.count == 1, let kind = requestedKinds.first {
            var totals: [DailyTokenUsage]
            var byModel: [ModelTokenSeries]
            if requestedPeriod == .all {
                totals = await UsageTrendData.allDaily(kind: kind, snapshot: snapshot(kind)) ?? []
                byModel = fitAllHistory ? [] : await UsageTrendData.dailyByModel(
                    kind: kind, days: 365, endingOn: end, snapshot: snapshot(kind)
                ) ?? []
            } else {
                totals = await UsageTrendData.daily(
                    kind: kind, days: loadDays, endingOn: end, snapshot: snapshot(kind)
                ) ?? []
                byModel = await UsageTrendData.dailyByModel(
                    kind: kind, days: loadDays, endingOn: end, snapshot: snapshot(kind)
                ) ?? []
            }
            guard !Task.isCancelled else { return }
            totals = aggregateDailyTokens(totals, period: binning)
            byModel = byModel.map {
                ModelTokenSeries(model: $0.model, points: aggregateDailyTokens($0.points, period: binning))
            }
            let series = buildSeries(kind: kind, totalPoints: totals.map { ($0.day, $0.tokens) },
                                     modelSeries: byModel)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : AppMotion.chart) {
                dailySeries = series
                loadedPeriod = requestedPeriod
                loadedKinds = requestedKinds
            }
            return
        }
        var result: [ProviderTrend] = []
        for kind in requestedKinds {
            guard !Task.isCancelled else { return }
            let days: [DailyTokenUsage]?
            if requestedPeriod == .all {
                days = await UsageTrendData.allDaily(kind: kind, snapshot: snapshot(kind))
            } else {
                days = await UsageTrendData.daily(
                    kind: kind, days: loadDays, endingOn: end, snapshot: snapshot(kind)
                )
            }
            if let days {
                result.append(ProviderTrend(kind: kind, days: aggregateDailyTokens(days, period: binning)))
            }
        }
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : AppMotion.chart) {
            dailyTrends = result
            loadedPeriod = requestedPeriod
            loadedKinds = requestedKinds
        }
    }

    /// 组装单厂商曲线组：第 0 条是总用量（粗线、品牌色），其后为各模型（细线、色阶）。
    /// 总用量与模型合计理论上相等；两者都为空时返回空数组（交由占位文案处理）。
    private func buildSeries(kind: ProviderKind, totalPoints: [(Date, Int)],
                             modelSeries: [ModelTokenSeries]) -> [ChartSeries] {
        var series: [ChartSeries] = []
        let totalSum = totalPoints.reduce(0) { $0 + $1.1 }
        if totalSum > 0 || !modelSeries.isEmpty {
            series.append(ChartSeries(
                name: kind.name,
                points: totalPoints.map { DailyTokenUsage(day: $0.0, tokens: $0.1) },
                color: kind.tint,
                isPrimary: true
            ))
        }
        for (index, model) in modelSeries.enumerated() where model.total > 0 {
            series.append(ChartSeries(
                name: model.model,
                points: model.points,
                color: modelTint(kind.tint, index: index),
                isPrimary: false
            ))
        }
        return series
    }

    private var chartXUnit: Calendar.Component {
        if fitAllHistory && displayedPeriod == .all { return .month }
        return switch displayedPeriod {
        case .weekly: .weekOfYear
        case .monthly: .month
        default: .day
        }
    }

    private var gridCellSize: CGFloat {
        let reserved = 14 + 4 + 6 * ContributionGrid.defaultCellSpacing + 8
        return max((chartHeight - reserved) / 7, 1)
    }

    /// 图例条目：单厂商作用域用各模型，否则用各厂商；都只列实际有数据的序列。
    /// 单厂商时通常排除总量条目——它已由堆叠柱高表达，图例重复列出反而误导。
    /// 例外：该厂商没有模型维度时（图上画的就是总量那根柱），图例保留它，否则图例会空。
    private var legendEntries: [ChartSeries] {
        if isSingleProvider {
            let all = dailySeries ?? []
            let models = all.filter { !$0.isPrimary }
            return models.isEmpty ? all : models
        }
        let kinds = dailyTrends?.map(\.kind) ?? []
        return kinds.map { ChartSeries(name: $0.name, points: [], color: $0.tint, isPrimary: true) }
    }

    /// 总览作用域的「总量 + 各厂商」堆叠柱序列：第 0 条为每日合计（不参与绘制，
    /// 只进悬停气泡），其后为各厂商分段（品牌色）。口径与单厂商图的「总量 + 各模型」一致。
    private var overviewStackedSeries: [ChartSeries] {
        var perDay: [Date: Int] = [:]
        for trend in dailyTrends ?? [] {
            for item in trend.days { perDay[item.day, default: 0] += item.tokens }
        }
        var series: [ChartSeries] = []
        let totalPoints = perDay.keys.sorted()
            .map { DailyTokenUsage(day: $0, tokens: perDay[$0] ?? 0) }
        if !totalPoints.isEmpty {
            series.append(ChartSeries(name: L10n.text("总用量", "Total", lang: AppLanguage.current),
                                      points: totalPoints,
                                      color: .accentColor, isPrimary: true))
        }
        for trend in dailyTrends ?? [] {
            series.append(ChartSeries(name: trend.kind.name, points: trend.days,
                                      color: trend.kind.tint, isPrimary: false))
        }
        return series
    }

    private func chartPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 全历史点阵贡献图（GitHub 风格）：七行为周一到周日、逐周一列，
/// 颜色深浅表示当日各厂商 token 合计；悬停格子浮出气泡显示当日明细。
/// 宽度超出可视区时横向滚动，默认滚到最新（右侧）。
struct ContributionGrid: View {
    let trends: [ProviderTrend]
    @State private var hoverDay: Date?
    @State private var hoverColumn = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let defaultCellSize: CGFloat = 10
    static let defaultCellSpacing: CGFloat = 3
    /// 格子边长：默认 10；由图表区高度传入时可随窗口等比伸缩
    var cellSize: CGFloat = Self.defaultCellSize
    private let cellSpacing: CGFloat = Self.defaultCellSpacing
    private var columnWidth: CGFloat { cellSize + cellSpacing }
    private let monthLabelHeight: CGFloat = 14

    /// 逐日合计（当日 00:00 → tokens）
    private var totals: [Date: Int] {
        var result: [Date: Int] = [:]
        for trend in trends {
            for item in trend.days { result[item.day, default: 0] += item.tokens }
        }
        return result
    }

    /// 逐周列：每列 7 个单元（周一到周日，nil 为首周起始日之前的占位空格）。
    private var weeks: [[Date?]] {
        guard let first = trends.compactMap({ $0.days.first?.day }).min(),
              let last = trends.compactMap({ $0.days.last?.day }).max() else { return [] }
        return contributionWeeks(from: first, through: last)
    }

    /// 月份标签：某列包含当月 1 号时，在该列上方显示月份。
    private var monthLabels: [(column: Int, text: String)] {
        let cal = Calendar(identifier: .gregorian)
        return weeks.enumerated().compactMap { index, week in
            for case let day? in week where cal.component(.day, from: day) == 1 {
                return (index, L10n.monthLabel(day))
            }
            return nil
        }
    }

    var body: some View {
        let totals = self.totals
        let maxTokens = totals.values.max() ?? 0
        let weeks = self.weeks
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 4) {
                    // 月份标签行
                    ZStack(alignment: .topLeading) {
                        Color.clear.frame(
                            width: CGFloat(weeks.count) * columnWidth,
                            height: monthLabelHeight
                        )
                        ForEach(monthLabels, id: \.column) { label in
                            Text(label.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                                .offset(x: CGFloat(label.column) * columnWidth)
                        }
                    }

                    HStack(spacing: cellSpacing) {
                        ForEach(Array(weeks.enumerated()), id: \.offset) { column, week in
                            VStack(spacing: cellSpacing) {
                                ForEach(Array(week.enumerated()), id: \.offset) { _, cell in
                                    if let day = cell {
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .fill(color(for: totals[day] ?? 0, max: maxTokens))
                                            .frame(width: cellSize, height: cellSize)
                                            .scaleEffect(!reduceMotion && hoverDay == day ? 1.16 : 1)
                                            .onHover { hovering in
                                                if hovering {
                                                    hoverDay = day
                                                    hoverColumn = column
                                                } else if hoverDay == day {
                                                    hoverDay = nil
                                                }
                                            }
                                    } else {
                                        Color.clear.frame(width: cellSize, height: cellSize)
                                    }
                                }
                            }
                            .id(column)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 8)
                .overlay(alignment: .topLeading) {
                    if let hoverDay {
                        tooltip(for: hoverDay)
                            .offset(x: tooltipX, y: monthLabelHeight + 4)
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.96))
                            )
                            .allowsHitTesting(false)
                    }
                }
            }
            .scrollIndicators(.visible, axes: .horizontal)
            .onAppear { proxy.scrollTo(weeks.count - 1, anchor: .trailing) }
            .onChange(of: weeks.count) { _, count in
                proxy.scrollTo(count - 1, anchor: .trailing)
            }
        }
        .frame(maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverDay)
    }

    /// 气泡跟随悬停格子的列：格子中心水平对齐，并在网格内钳制。
    private var tooltipX: CGFloat {
        let gridWidth = CGFloat(weeks.count) * columnWidth
        let centerX = CGFloat(hoverColumn) * columnWidth + cellSize / 2 + 2
        return min(max(centerX - 61, 0), max(gridWidth - 122, 0))
    }

    private func color(for tokens: Int, max maxTokens: Int) -> Color {
        guard tokens > 0, maxTokens > 0 else { return Color.primary.opacity(0.05) }
        switch Double(tokens) / Double(maxTokens) {
        case ..<0.25: return .accentColor.opacity(0.25)
        case ..<0.5: return .accentColor.opacity(0.45)
        case ..<0.75: return .accentColor.opacity(0.7)
        default: return .accentColor
        }
    }

    private func tooltip(for day: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.dayTooltip(day))
                .fontWeight(.semibold)
            ForEach(trends) { trend in
                HStack(spacing: 4) {
                    Circle().fill(trend.kind.tint).frame(width: 5, height: 5)
                    Text(trend.kind.name)
                    Spacer()
                    Text((trend.days.first { $0.day == day }?.tokens ?? 0)
                        .formatted(.number.notation(.compactName)))
                        .monospacedDigit()
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 122)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }
}

// MARK: - 单厂商堆叠柱图（各模型堆叠，总量只在悬停气泡显示）

/// 单厂商逐日图：各模型**堆叠**成柱，柱高即当日总量。
///
/// 为什么不用「总量曲线 + 各模型曲线」：当某个模型占绝对多数（如 DeepSeek 单一模型 100%）时，
/// 总量曲线与该模型曲线完全重合，两条线互相遮挡，既看不出总量也看不出模型占比。
/// 堆叠柱天然规避这个问题——总量由柱高表达（不再单独画一条线），各模型由堆叠分段表达，
/// 占比一眼可见；具体总量值在悬停气泡里给出。
///
/// 堆叠顺序：按合计**升序**——用量最少的画在柱底，最多的堆到柱顶。
/// 柱底固定是最小用量那一层，柱顶由最大用量模型决定，跨日期比较时形态更稳定。
///
/// series 里 isPrimary 的那条（总量）**不参与绘制**，只用于气泡里的总量显示。
/// 例外：若该厂商没有模型维度（modelSeries 为空，如尚未解析出模型的历史数据），
/// 则退回「画总量一根柱」，否则图表会整个空白。
struct MultiSeriesTrendChart: View {
    let series: [ChartSeries]
    let tint: Color
    var xUnit: Calendar.Component = .day
    private let tooltipWidth: CGFloat = 208
    @State private var hoverDay: Date?
    @State private var hoverX: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 总量序列（气泡里显示；无模型时退回作为唯一的柱）。
    private var totalSeries: ChartSeries? { series.first { $0.isPrimary } }
    /// 参与堆叠的模型序列，按合计升序（少量在柱底）。无模型维度时退回总量那一根柱。
    private var modelSeries: [ChartSeries] {
        let models = series.filter { !$0.isPrimary }
        if models.isEmpty {
            return totalSeries.map { [$0.replacingPrimary(false)] } ?? []
        }
        return models.sorted { $0.total < $1.total }
    }

    var body: some View {
        GeometryReader { geo in
            Chart {
                ForEach(modelSeries) { item in
                    barMarks(for: item)
                }
                if let hoverDay {
                    RuleMark(x: .value("日期", hoverDay, unit: xUnit))
                        .foregroundStyle(.secondary.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartLegend(.hidden)
            .chartYScale(domain: 0...yUpperBound)
            .chartForegroundStyleScale(
                domain: modelSeries.map(\.name),
                range: modelSeries.map(\.color)
            )
            .chartXAxis {
                // 日期轴标签随宽度与当前日/周/月粒度自动疏密
                AxisMarks(values: .automatic) { _ in
                    AxisValueLabel(format: .dateTime.month(.defaultDigits).day())
                }
            }
            .chartYAxis {
                // token 轴：紧凑格式（如 1.2亿）+ 浅色网格线，便于对柱高读数
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                    AxisValueLabel {
                        if let tokens = value.as(Int.self) {
                            Text(L10n.compactTokens(tokens))
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                // plotFrame 是 Anchor<CGRect>，需经 GeometryProxy 解析成实际坐标
                GeometryReader { overlayGeo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let plotFrame = proxy.plotFrame else { return }
                                let rect = overlayGeo[plotFrame]
                                hoverX = location.x
                                let date: Date? = rect.contains(location)
                                    ? proxy.value(atX: location.x - rect.minX) : nil
                                hoverDay = date.flatMap { activityCalendar.dateInterval(of: xUnit, for: $0)?.start }
                                    .flatMap { allDays.contains($0) ? $0 : nil }
                            case .ended:
                                hoverDay = nil
                            }
                        }
                }
            }
            .overlay(alignment: .topLeading) {
                if let hoverDay {
                    tooltip(for: hoverDay)
                        .offset(x: min(max(hoverX - tooltipWidth / 2, 0), max(geo.size.width - tooltipWidth, 0)), y: 0)
                        .transition(
                            reduceMotion ? .identity : .opacity
                                .combined(with: .scale(scale: 0.96))
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverDay)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverX)
        .environment(\.calendar, activityCalendar)
    }

    /// 纵轴上界：按**单日各模型合计**（即真实柱高）取最大值，再留 12% 留白避免柱子贴顶。
    /// 不能取「单个模型的最大值」——堆叠后柱高是同日各模型之和，用单模型最大值会让柱顶被裁切。
    private var yUpperBound: Double {
        var maxPerDay = 0
        for day in allDays {
            maxPerDay = max(maxPerDay, totalTokens(on: day, in: modelSeries))
        }
        return maxPerDay > 0 ? Double(maxPerDay) * 1.12 : 1
    }

    /// 所有出现过的日期（并集，升序），供纵轴范围与柱区间判定复用。
    private var allDays: [Date] {
        var seen: Set<Date> = []
        var result: [Date] = []
        for item in modelSeries {
            for point in item.points where !seen.contains(point.day) {
                seen.insert(point.day)
                result.append(point.day)
            }
        }
        return result.sorted()
    }

    /// 某日期在给定序列集合下的合计。
    private func totalTokens(on day: Date, in items: [ChartSeries]) -> Int {
        items.reduce(0) { sum, item in
            sum + (item.points.first { $0.day == day }?.tokens ?? 0)
        }
    }

    /// 单个模型的堆叠柱段：同一自然日的各模型自动堆叠，柱高即合计。
    @ChartContentBuilder
    private func barMarks(for item: ChartSeries) -> some ChartContent {
        ForEach(item.points, id: \.day) { point in
            BarMark(
                x: .value("日期", point.day, unit: xUnit),
                y: .value("Tokens", point.tokens),
                width: .ratio(0.6)
            )
            .foregroundStyle(by: .value("序列", item.name))
            .accessibilityLabel(activityDateRange(startingAt: point.day, unit: xUnit))
            // 悬停时聚焦当天：当天柱子全不透明，其余日期淡化
            .opacity(hoverDay == nil || hoverDay == point.day ? 1 : 0.35)
        }
    }

    /// 悬停气泡：总量置顶（图上不再画，只在这里给具体值），其下为各模型分段。
    private func tooltip(for day: Date) -> some View {
        let total = totalSeries?.points.first { $0.day == day }?.tokens
            ?? modelSeries.reduce(0) { $0 + ($1.points.first { $0.day == day }?.tokens ?? 0) }
        return VStack(alignment: .leading, spacing: 3) {
            Text(activityDateRange(startingAt: day, unit: xUnit))
                .fontWeight(.semibold)
            HStack(spacing: 4) {
                Text(L10n.text("总用量", "Total", lang: AppLanguage.current))
                Spacer()
                Text(L10n.compactTokens(total))
                    .monospacedDigit()
                    .fontWeight(.semibold)
            }
            Divider().opacity(0.4)
            ForEach(modelSeries) { item in
                HStack(spacing: 4) {
                    Rectangle().fill(item.color).frame(width: 5, height: 5)
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text((item.points.first { $0.day == day }?.tokens ?? 0)
                        .formatted(.number.notation(.compactName)))
                        .monospacedDigit()
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: tooltipWidth)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }
}

/// 单厂商逐小时堆叠柱图：口径与 MultiSeriesTrendChart 完全相同（含无模型维度时退回总量柱），
/// 只是横轴单位为小时。
struct MultiSeriesHourlyChart: View {
    let series: [ChartSeries]
    let tint: Color
    @State private var hoverHour: Date?
    @State private var hoverX: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 总量序列（气泡里显示；无模型时退回作为唯一的柱）。
    private var totalSeries: ChartSeries? { series.first { $0.isPrimary } }
    /// 参与堆叠的模型序列，按合计升序（少量在柱底，与逐日图一致）。无模型维度时退回总量柱。
    private var modelSeries: [ChartSeries] {
        let models = series.filter { !$0.isPrimary }
        if models.isEmpty {
            return totalSeries.map { [$0.replacingPrimary(false)] } ?? []
        }
        return models.sorted { $0.total < $1.total }
    }

    var body: some View {
        GeometryReader { geo in
            Chart {
                ForEach(modelSeries) { item in
                    barMarks(for: item)
                }
                if let hoverHour {
                    RuleMark(x: .value("时间", hoverHour, unit: .hour))
                        .foregroundStyle(.secondary.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartLegend(.hidden)
            .chartXAxis {
                // 小时轴：标签随宽度自动疏密（如 0时 6时 12时 18时）
                AxisMarks(values: .automatic) { _ in
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .chartYAxis {
                // token 轴：紧凑格式（如 1.2亿）+ 浅色网格线，与逐日图一致
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                    AxisValueLabel {
                        if let tokens = value.as(Int.self) {
                            Text(L10n.compactTokens(tokens))
                        }
                    }
                }
            }
            .chartYScale(domain: 0...yUpperBound)
            .chartForegroundStyleScale(
                domain: modelSeries.map(\.name),
                range: modelSeries.map(\.color)
            )
            .chartOverlay { proxy in
                // plotFrame 是 Anchor<CGRect>，需经 GeometryProxy 解析成实际坐标
                GeometryReader { overlayGeo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                // 与逐日图一致：按柱子所占横向区间判定，而非最近数据点
                                guard let plotFrame = proxy.plotFrame else { return }
                                let rect = overlayGeo[plotFrame]
                                hoverX = location.x
                                hoverHour = hour(atX: location.x - rect.origin.x, width: rect.width)
                            case .ended:
                                hoverHour = nil
                            }
                        }
                }
            }
            .overlay(alignment: .topLeading) {
                if let hoverHour {
                    tooltip(for: hoverHour)
                        .offset(x: min(max(hoverX - 60, 0), max(geo.size.width - 122, 0)), y: 0)
                        .transition(
                            reduceMotion ? .identity : .opacity
                                .combined(with: .scale(scale: 0.96))
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverHour)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverX)
    }

    /// 纵轴上界：按**单小时各模型合计**（柱高）取最大值并留 12% 留白（与逐日图口径一致）。
    private var yUpperBound: Double {
        var maxPerHour = 0
        for hour in allHours {
            maxPerHour = max(maxPerHour, totalTokens(on: hour))
        }
        return maxPerHour > 0 ? Double(maxPerHour) * 1.12 : 1
    }

    /// 所有出现过的小时（并集，升序）。
    private var allHours: [Date] {
        var seen: Set<Date> = []
        var result: [Date] = []
        for item in modelSeries {
            for point in item.points where !seen.contains(point.day) {
                seen.insert(point.day)
                result.append(point.day)
            }
        }
        return result.sorted()
    }

    private func totalTokens(on hour: Date) -> Int {
        modelSeries.reduce(0) { sum, item in
            sum + (item.points.first { $0.day == hour }?.tokens ?? 0)
        }
    }

    /// 由绘图区内的 x 坐标反解所属小时：按柱宽等分区间判定。
    private func hour(atX x: CGFloat, width: CGFloat) -> Date? {
        let hours = allHours
        guard !hours.isEmpty, width > 0 else { return nil }
        let slot = width / CGFloat(hours.count)
        guard slot > 0 else { return nil }
        let index = Int(floor(x / slot))
        guard index >= 0, index < hours.count else {
            return index < 0 ? hours.first : hours.last
        }
        return hours[index]
    }

    /// 单个模型的堆叠柱段（按小时分桶）。
    @ChartContentBuilder
    private func barMarks(for item: ChartSeries) -> some ChartContent {
        ForEach(item.points, id: \.day) { point in
            BarMark(
                x: .value("时间", point.day, unit: .hour),
                y: .value("Tokens", point.tokens),
                width: .ratio(0.6)
            )
            .foregroundStyle(by: .value("序列", item.name))
            .opacity(hoverHour == nil || hoverHour == point.day ? 1 : 0.35)
        }
    }

    private func tooltip(for hour: Date) -> some View {
        let total = totalSeries?.points.first { $0.day == hour }?.tokens
            ?? modelSeries.reduce(0) { $0 + ($1.points.first { $0.day == hour }?.tokens ?? 0) }
        return VStack(alignment: .leading, spacing: 3) {
            Text(hour.formatted(.dateTime.month(.wide).day().hour()))
                .fontWeight(.semibold)
            HStack(spacing: 4) {
                Text(L10n.text("总用量", "Total", lang: AppLanguage.current))
                Spacer()
                Text(L10n.compactTokens(total))
                    .monospacedDigit()
                    .fontWeight(.semibold)
            }
            Divider().opacity(0.4)
            ForEach(modelSeries) { item in
                HStack(spacing: 4) {
                    Rectangle().fill(item.color).frame(width: 5, height: 5)
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text((item.points.first { $0.day == hour }?.tokens ?? 0)
                        .formatted(.number.notation(.compactName)))
                        .monospacedDigit()
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 122)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }
}

/// 单厂商全历史点阵图：格子深浅按当日**总用量**着色（与总览一致，便于横向比较），
/// 悬停气泡列出当天总量 + 各模型明细。
struct MultiSeriesContributionGrid: View {
    let series: [ChartSeries]
    @State private var hoverDay: Date?
    @State private var hoverColumn = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let defaultCellSize: CGFloat = 10
    static let defaultCellSpacing: CGFloat = 3
    /// 格子边长：默认 10；由图表区高度传入时可随窗口等比伸缩
    var cellSize: CGFloat = Self.defaultCellSize
    private let cellSpacing: CGFloat = Self.defaultCellSpacing
    private var columnWidth: CGFloat { cellSize + cellSpacing }
    private let monthLabelHeight: CGFloat = 14

    /// 总用量序列（第 0 条）的逐日值；点阵用它的日期轴与着色。
    private var primary: ChartSeries? { series.first { $0.isPrimary } ?? series.first }

    private var totals: [Date: Int] {
        var result: [Date: Int] = [:]
        for item in primary?.points ?? [] { result[item.day] = item.tokens }
        return result
    }

    private var days: [DailyTokenUsage] { primary?.points ?? [] }

    private var weeks: [[Date?]] {
        guard let first = days.first?.day, let last = days.last?.day else { return [] }
        return contributionWeeks(from: first, through: last)
    }

    private var monthLabels: [(column: Int, text: String)] {
        let cal = Calendar(identifier: .gregorian)
        return weeks.enumerated().compactMap { index, week in
            for case let day? in week where cal.component(.day, from: day) == 1 {
                return (index, L10n.monthLabel(day))
            }
            return nil
        }
    }

    var body: some View {
        let totals = self.totals
        let maxTokens = totals.values.max() ?? 0
        let weeks = self.weeks
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 4) {
                    ZStack(alignment: .topLeading) {
                        Color.clear.frame(
                            width: CGFloat(weeks.count) * columnWidth,
                            height: monthLabelHeight
                        )
                        ForEach(monthLabels, id: \.column) { label in
                            Text(label.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                                .offset(x: CGFloat(label.column) * columnWidth)
                        }
                    }

                    HStack(spacing: cellSpacing) {
                        ForEach(Array(weeks.enumerated()), id: \.offset) { column, week in
                            VStack(spacing: cellSpacing) {
                                ForEach(Array(week.enumerated()), id: \.offset) { _, cell in
                                    if let day = cell {
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                            .fill(color(for: totals[day] ?? 0, max: maxTokens))
                                            .frame(width: cellSize, height: cellSize)
                                            .scaleEffect(!reduceMotion && hoverDay == day ? 1.16 : 1)
                                            .onHover { hovering in
                                                if hovering {
                                                    hoverDay = day
                                                    hoverColumn = column
                                                } else if hoverDay == day {
                                                    hoverDay = nil
                                                }
                                            }
                                    } else {
                                        Color.clear.frame(width: cellSize, height: cellSize)
                                    }
                                }
                            }
                            .id(column)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 8)
                .overlay(alignment: .topLeading) {
                    if let hoverDay {
                        tooltip(for: hoverDay)
                            .offset(x: tooltipX, y: monthLabelHeight + 4)
                            .transition(
                                reduceMotion ? .identity : .opacity
                                    .combined(with: .scale(scale: 0.96))
                            )
                            .allowsHitTesting(false)
                    }
                }
            }
            .scrollIndicators(.visible, axes: .horizontal)
            .onAppear { proxy.scrollTo(weeks.count - 1, anchor: .trailing) }
            .onChange(of: weeks.count) { _, count in
                proxy.scrollTo(count - 1, anchor: .trailing)
            }
        }
        .frame(maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.hover, value: hoverDay)
    }

    private var tooltipX: CGFloat {
        let gridWidth = CGFloat(weeks.count) * columnWidth
        let centerX = CGFloat(hoverColumn) * columnWidth + cellSize / 2 + 2
        return min(max(centerX - 61, 0), max(gridWidth - 122, 0))
    }

    private func color(for tokens: Int, max maxTokens: Int) -> Color {
        guard tokens > 0, maxTokens > 0 else { return Color.primary.opacity(0.05) }
        switch Double(tokens) / Double(maxTokens) {
        case ..<0.25: return .accentColor.opacity(0.25)
        case ..<0.5: return .accentColor.opacity(0.45)
        case ..<0.75: return .accentColor.opacity(0.7)
        default: return .accentColor
        }
    }

    private func tooltip(for day: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.dayTooltip(day))
                .fontWeight(.semibold)
            ForEach(series) { item in
                HStack(spacing: 4) {
                    Circle().fill(item.color).frame(width: 5, height: 5)
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text((item.points.first { $0.day == day }?.tokens ?? 0)
                        .formatted(.number.notation(.compactName)))
                        .monospacedDigit()
                        .fontWeight(item.isPrimary ? .semibold : .regular)
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 122)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }
}
