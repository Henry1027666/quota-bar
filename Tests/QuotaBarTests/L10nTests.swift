import Foundation
import Testing
@testable import QuotaBar

@Test func appLanguageTogglesCleanly() {
    #expect(AppLanguage.zh.toggled == .en)
    #expect(AppLanguage.en.toggled == .zh)
    #expect(AppLanguage.zh.toggleLabel == "EN")
    #expect(AppLanguage.en.toggleLabel == "中")
}

@Test func l10nTranslatesWindowTitlesAndBalanceLabels() {
    #expect(L10n.windowTitle("5 小时", lang: .en) == "5h")
    #expect(L10n.windowTitle("周限额", lang: .en) == "Weekly")
    #expect(L10n.windowTitle("月度 MCP", lang: .en) == "Monthly MCP")
    #expect(L10n.windowTitle("3 天", lang: .en) == "3d")
    #expect(L10n.windowTitle("5 小时", lang: .zh) == "5 小时")

    #expect(L10n.balanceLabel("API 余额", lang: .en) == "API Balance")
    #expect(L10n.balanceLabel("累计消费", lang: .en) == "Total Spend")
    #expect(L10n.balanceLabel("加油包", lang: .en) == "Booster")
    #expect(L10n.balanceLabel("API 余额", lang: .zh) == "API 余额")

    #expect(L10n.periodTitle(.daily, lang: .en) == "Daily")
    #expect(L10n.periodTitle(.weekly, lang: .en) == "Weekly")
    #expect(L10n.periodTitle(.monthly, lang: .en) == "Monthly")
    #expect(L10n.periodTitle(.all, lang: .en) == "All")
}
