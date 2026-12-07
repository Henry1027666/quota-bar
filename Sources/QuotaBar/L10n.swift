import Foundation

/// 应用界面语言（支持顶栏与设置页一键切换，持久化到 UserDefaults）。
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case zh
    case en

    static let storageKey = "appLanguage"

    var id: String { rawValue }

    var toggled: AppLanguage { self == .zh ? .en : .zh }

    /// 顶栏一键切换按钮文案：展示目标语言（中文态显示 EN，英文态显示 中）。
    var toggleLabel: String { self == .zh ? "EN" : "中" }

    var displayName: String { self == .zh ? "中文" : "English" }

    var locale: Locale {
        self == .zh ? Locale(identifier: "zh_Hans") : Locale(identifier: "en_US")
    }

    static var current: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: storageKey)
        return raw.flatMap(AppLanguage.init(rawValue:)) ?? .zh
    }
}

/// 界面文案与厂商标签的中英文本地化映射。
enum L10n {
    static func text(_ zh: String, _ en: String, lang: AppLanguage) -> String {
        lang == .zh ? zh : en
    }

    static func switchLanguageHelp(_ lang: AppLanguage) -> String {
        lang == .zh ? "切换到 English" : "Switch to 中文"
    }

    static func periodTitle(_ period: TrendPeriod, lang: AppLanguage) -> String {
        switch (period, lang) {
        case (.daily, .zh): "每日"
        case (.weekly, .zh): "每周"
        case (.monthly, .zh): "每月"
        case (.all, .zh): "累计"
        case (.daily, .en): "Daily"
        case (.weekly, .en): "Weekly"
        case (.monthly, .en): "Monthly"
        case (.all, .en): "All"
        }
    }

    /// 把各厂商内部统一使用的中文额度窗口名翻译为展示文案（保留内部匹配键不变）。
    static func windowTitle(_ raw: String, lang: AppLanguage) -> String {
        guard lang == .en else { return raw }
        switch raw {
        case "5 小时": return "5h"
        case "周限额": return "Weekly"
        case "月限额": return "Monthly"
        case "总限额": return "Total"
        case "主要限额": return "Primary"
        case "次要限额": return "Secondary"
        case "月度 MCP": return "Monthly MCP"
        case "工具限额": return "Tool Quota"
        case "Sonnet 周限额": return "Sonnet Weekly"
        case "Opus 周限额": return "Opus Weekly"
        case "额度", "限额": return "Quota"
        default:
            if raw.hasSuffix(" 小时") { return raw.replacingOccurrences(of: " 小时", with: "h") }
            if raw.hasSuffix(" 天") { return raw.replacingOccurrences(of: " 天", with: "d") }
            if raw.hasSuffix(" 周") { return raw.replacingOccurrences(of: " 周", with: "w") }
            if raw.hasSuffix(" 月") { return raw.replacingOccurrences(of: " 月", with: "mo") }
            if raw.hasSuffix(" 分钟") { return raw.replacingOccurrences(of: " 分钟", with: "m") }
            if raw.hasSuffix(" 秒") { return raw.replacingOccurrences(of: " 秒", with: "s") }
            return raw
        }
    }

    /// 把账户/钱包余额标签翻译为展示文案。
    static func balanceLabel(_ raw: String, lang: AppLanguage) -> String {
        guard lang == .en else { return raw }
        switch raw {
        case "API 余额": return "API Balance"
        case "赠送余额": return "Bonus"
        case "累计消费": return "Total Spend"
        case "今日消费": return "Today Spend"
        case "近30天消费": return "30d Spend"
        case "加油包": return "Booster"
        case "Extra 剩余": return "Extra Left"
        default: return raw
        }
    }

    static func compactTokens(_ value: Int, lang: AppLanguage = AppLanguage.current) -> String {
        value.formatted(.number.notation(.compactName).locale(lang.locale))
    }

    static func monthLabel(_ date: Date, lang: AppLanguage = AppLanguage.current) -> String {
        if lang == .zh {
            return date.formatted(.dateTime.month(.wide).locale(lang.locale))
        }
        return date.formatted(.dateTime.month(.abbreviated).locale(lang.locale))
    }

    static func dayTooltip(_ date: Date, lang: AppLanguage = AppLanguage.current) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().weekday(.abbreviated).locale(lang.locale))
    }
}
