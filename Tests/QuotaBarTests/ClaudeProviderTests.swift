import Foundation
import Testing
@testable import QuotaBar

@Test func claudeParsesUsageWindowsAndExtraUsage() {
    let payload: [String: Any] = [
        "five_hour": [
            "utilization": 33.5,
            "resets_at": "2026-12-07T15:00:00Z"
        ],
        "seven_day": [
            "utilization": 18.0,
            "resets_at": "2026-12-14T00:00:00Z"
        ],
        "seven_day_sonnet": [
            "utilization": 4.0,
            "resets_at": "2026-12-14T00:00:00Z"
        ],
        "seven_day_opus": NSNull(),
        "extra_usage": [
            "is_enabled": true,
            "monthly_limit": 5000,
            "used_credits": 1250,
            "currency": "USD"
        ]
    ]

    let snapshot = ClaudeProvider.parseUsageResponse(
        payload,
        subscriptionType: "max",
        rateLimitTier: "default_claude_max_5x"
    )
    #expect(snapshot.kind == .claude)
    #expect(snapshot.plan == "Claude Max (5x)")
    #expect(snapshot.planTier == .tokenPlan)
    #expect(snapshot.windows.count == 3)
    #expect(snapshot.windows.contains { $0.title == "5 小时" && $0.used == 33.5 && $0.limit == 100 })
    #expect(snapshot.windows.contains { $0.title == "周限额" && $0.used == 18.0 && $0.limit == 100 })
    #expect(snapshot.windows.contains { $0.title == "Sonnet 周限额" && $0.used == 4.0 })
    #expect(snapshot.balances.contains { $0.label == "Extra Usage" && abs($0.amount - 12.5) < 0.001 && $0.currency == "USD" })
    #expect(snapshot.balances.contains { $0.label == "Extra 剩余" && abs($0.amount - 37.5) < 0.001 })
}

@Test func claudeParsesKeychainCredentials() {
    let json = """
    {
      "claudeAiOauth": {
        "accessToken": "sk-ant-oat01-example",
        "refreshToken": "sk-ant-ort01-example",
        "expiresAt": 1796641709796,
        "subscriptionType": "pro",
        "rateLimitTier": "default_claude_pro"
      }
    }
    """
    let cred = ClaudeProvider.parseCredentialsData(Data(json.utf8))
    #expect(cred != nil)
    #expect(cred?.accessToken == "sk-ant-oat01-example")
    #expect(cred?.refreshToken == "sk-ant-ort01-example")
    #expect(cred?.subscriptionType == "pro")
    #expect(cred?.expiresAt != nil)
}

@Test func claudeLocalLogsDeduplicatesMessagesAndFallsBackToIterations() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("claude-test-\(UUID().uuidString)")
    let projectA = root.appendingPathComponent("project-a")
    let projectB = root.appendingPathComponent("project-b")
    try FileManager.default.createDirectory(at: projectA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projectB, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let cal = Calendar(identifier: .gregorian)
    let now = Date()
    let dayStart = cal.startOfDay(for: now)
    let todayISO = ISO8601DateFormatter().string(from: dayStart.addingTimeInterval(10 * 3600))
    let oldISO = ISO8601DateFormatter().string(from: dayStart.addingTimeInterval(-8 * 86400 + 10 * 3600))

    // 同一 message.id 出现多次流式记录，应只按最大值计入一次；
    // 另一条顶层 token 为 0，真实数据在 iterations[] 中。
    let fileA = [
        #"{"type":"assistant","timestamp":"\#(todayISO)","message":{"id":"msg_1","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":20,"cache_creation_input_tokens":0,"cache_read_input_tokens":100}}}"#,
        #"{"type":"assistant","timestamp":"\#(todayISO)","message":{"id":"msg_1","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":50,"cache_creation_input_tokens":0,"cache_read_input_tokens":100}}}"#,
        #"{"type":"assistant","timestamp":"\#(todayISO)","message":{"id":"msg_iter","model":"claude-opus-5-5","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"iterations":[{"input_tokens":4,"output_tokens":296,"cache_read_input_tokens":700,"cache_creation_input_tokens":0}]}}}"#
    ].joined(separator: "\n")

    // 跨文件重复 msg_1（续写会话），不应重复计入；外加 8 天前的一条记录
    let fileB = [
        #"{"type":"assistant","timestamp":"\#(todayISO)","message":{"id":"msg_1","model":"claude-sonnet-4-5","usage":{"input_tokens":10,"output_tokens":50,"cache_creation_input_tokens":0,"cache_read_input_tokens":100}}}"#,
        #"{"type":"assistant","timestamp":"\#(oldISO)","message":{"id":"msg_old","model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":400,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
    ].joined(separator: "\n")

    try fileA.write(to: projectA.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
    try fileB.write(to: projectB.appendingPathComponent("b.jsonl"), atomically: true, encoding: .utf8)

    let totals = ClaudeLocalLogs.tokenTotals(projectsRoot: root, now: now)
    // msg_1 = 160, msg_iter = 1000 → today = 1160; msg_old = 500 → last30 = 1660
    #expect(totals.today == 1160)
    #expect(totals.last7 == 1160)
    #expect(totals.last30 == 1660)

    let byModel = ClaudeLocalLogs.dailyTokensByModel(projectsRoot: root, days: 30, now: now)
    let map = Dictionary(uniqueKeysWithValues: byModel.map { ($0.model, $0.total) })
    #expect(map["claude-opus-5-5"] == 1000)
    #expect(map["claude-sonnet-4-5"] == 660)
    #expect(byModel.map(\.model) == ["claude-opus-5-5", "claude-sonnet-4-5"])
}
