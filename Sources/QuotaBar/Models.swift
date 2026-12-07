import Foundation
import SwiftUI

enum ProviderKind: String, CaseIterable, Identifiable, Sendable {
    case codex, claude, gemini, kimi, zcode, deepSeek

    var id: String { rawValue }

    var name: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .gemini: "Gemini"
        case .kimi: "Kimi Code"
        case .zcode: "ZCode"
        case .deepSeek: "DeepSeek"
        }
    }

    var tint: Color {
        switch self {
        case .codex: .blue
        case .claude: .orange
        case .gemini: .indigo
        case .kimi: .green
        case .zcode: .purple
        case .deepSeek: .cyan
        }
    }

    /// 各厂商官网额度/订阅页，点击厂商名时跳转。
    var website: URL? {
        switch self {
        case .codex: URL(string: "https://chatgpt.com/usage")
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .gemini: URL(string: "https://aistudio.google.com/usage")
        case .kimi: URL(string: "https://www.kimi.com/settings/subscription?tab=quota&from=kfc_console_upgrade")
        case .zcode: URL(string: "https://z.ai/manage-apikey/subscription")
        case .deepSeek: URL(string: "https://platform.deepseek.com/usage")
        }
    }
}

struct QuotaWindow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let used: Double
    let limit: Double
    let resetAt: Date?

    init(title: String, used: Double, limit: Double, resetAt: Date?) {
        self.id = "\(title)-\(resetAt?.timeIntervalSince1970 ?? 0)"
        self.title = title
        self.used = max(0, used)
        self.limit = max(0, limit)
        self.resetAt = resetAt
    }

    var fraction: Double { limit > 0 ? min(max(used / limit, 0), 1) : 0 }
}

struct MoneyBalance: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let amount: Double
    let currency: String

    init(label: String, amount: Double, currency: String) {
        self.id = "\(label)-\(currency)"
        self.label = label
        self.amount = amount
        self.currency = currency
    }
}

struct DailyCost: Equatable, Sendable {
    let day: Date
    let amount: Double
    let currency: String
}

enum CodexCreditBalance: Equatable, Sendable {
    case limited(Double)
    case unlimited
}

struct ProviderSnapshot: Identifiable, Equatable, Sendable {
    let kind: ProviderKind
    var plan: String?
    var account: String?
    var windows: [QuotaWindow]
    var balances: [MoneyBalance]
    var tokenUsage: Int?
    var requestCount: Int?
    /// Token 用量的按日精确分解（今日/本周/本月），由能给出精确数据的厂商填充
    /// （如 Codex 本地会话日志统计）；nil 时趋势页回退到采样增量估算。
    var tokenBreakdown: TokenBreakdown? = nil
    /// 近期逐日 token 用量（本地日志/逐日接口精确统计，升序，末位为今天）。
    var dailyTokens: [DailyTokenUsage]? = nil
    /// 今日逐小时 token 用量（本地日志/逐小时接口精确统计，到当前小时为止）；
    /// 选中「今日用量」时的曲线图数据。
    var hourlyTokens: [HourlyTokenUsage]? = nil
    /// 近 30 天逐日 token 用量按模型拆分（仅具备模型维度的厂商填充：
    /// Codex 取 turn_context.model，Kimi 取 usage.record.model，DeepSeek 取接口 series[].model）。
    /// 单厂商作用域的曲线图用它绘制「各模型」细线；nil 时该厂商只画总用量一条线。
    var dailyTokensByModel: [ModelTokenSeries]? = nil
    /// 今日逐小时 token 用量按模型拆分（口径同上）。
    var hourlyTokensByModel: [ModelTokenSeries]? = nil
    /// 全历史逐日 token 用量（升序，末位为今天），供累计活动图与自然周/月汇总使用。
    var allDailyTokens: [DailyTokenUsage]? = nil
    /// 全历史 token 用量合计，在 fetch 后台线程预计算，视图层不做文件 IO。
    var allTimeTokens: Int? = nil
    var updatedAt: Date
    var message: String?

    var dailyCosts: [DailyCost] = []
    var codexCreditBalance: CodexCreditBalance? = nil
    var codexResetCount: Int? = nil

    var id: ProviderKind { kind }

    /// 显示优先级：token plan（订阅额度）→ API（按量余额）→ free（免费），free 统一排在最后。
    var planTier: PlanTier {
        let p = plan?.lowercased() ?? ""
        if p.contains("token") || p.contains("coding") || p.contains("plus")
            || p.contains("pro") || p.contains("max") || p.contains("business") {
            return .tokenPlan
        }
        if p.contains("api") { return .api }
        if p.contains("free") { return .free }
        // 未解析到套餐名：存在可用额度（窗口/余额）视为订阅档，否则视为免费。
        if p.isEmpty {
            return (windows.isEmpty && balances.isEmpty) ? .free : .tokenPlan
        }
        return .tokenPlan
    }
}

/// Token 用量按滚动周期的分解：今日 / 近 7 天 / 近 30 天（均含今天）。
struct TokenBreakdown: Equatable, Sendable {
    let today: Int
    let last7: Int
    let last30: Int
}

/// 某自然日的 token 用量（本地日志 / 逐日接口精确统计）。
struct DailyTokenUsage: Equatable, Sendable {
    /// 当日 00:00 本地时间
    let day: Date
    let tokens: Int
}

/// 某小时段的 token 用量（本地日志 / 逐小时接口精确统计）。
struct HourlyTokenUsage: Equatable, Sendable {
    /// 该小时起点（本地时间）
    let hour: Date
    let tokens: Int
}

/// 单个模型的一条 token 用量序列（逐日或逐小时，取决于 samples 里点的粒度）。
///
/// 逐日与逐小时共用同一容器：两者都只是「一段 (时间, token 数) 序列 + 模型名」，
/// 拆成两个几乎相同的类型只会让解析层与图表层各多写一遍泛型代码。
struct ModelTokenSeries: Identifiable, Equatable, Sendable {
    /// 模型标识，直接来自日志/接口，如 "gpt-5.6-sol"、"kimi-code/k3-256k"、"deepseek-flash"。
    let model: String
    /// 升序采样点；逐日序列的 point.day 为该自然日 00:00，逐小时为整点。
    let points: [DailyTokenUsage]

    var id: String { model }

    /// 序列合计，用于图例按用量降序、以及过滤零用量模型。
    var total: Int { points.reduce(0) { $0 + $1.tokens } }
}

/// 面板内厂商卡片的显示档位，rawValue 越小越靠前。
enum PlanTier: Int, Comparable, Sendable {
    case tokenPlan = 0
    case api = 1
    case free = 2

    static func < (lhs: PlanTier, rhs: PlanTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

enum ProviderState: Equatable, Sendable {
    case loading
    case notDetected
    case unavailable(String)
    case ready(ProviderSnapshot)
}

protocol QuotaProvider: Sendable {
    var kind: ProviderKind { get }
    func fetch() async throws -> ProviderSnapshot
}

enum QuotaError: LocalizedError {
    case notAuthenticated(String)
    case invalidResponse(String)
    case http(Int)
    case command(String)
    /// 检测到凭据但登录已失效（如 token 过期且刷新失败），应显示提示而非隐藏卡片。
    case sessionExpired(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated(let message), .invalidResponse(let message),
             .command(let message), .sessionExpired(let message): message
        case .http(let status): "服务返回 HTTP \(status)"
        }
    }
}
