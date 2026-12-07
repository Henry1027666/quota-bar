import Foundation
import Testing
@testable import QuotaBar

@Test func geminiParsesCodeAssistAndQuotaBuckets() {
    let codeAssistPayload: [String: Any] = [
        "cloudaicompanionProject": "proj-12345",
        "currentTier": ["id": "standard-tier", "name": "Gemini Code Assist Standard"]
    ]
    let info = GeminiProvider.parseCodeAssist(codeAssistPayload)
    #expect(info.projectID == "proj-12345")
    #expect(info.planName == "Gemini Pro")

    let quotaPayload: [String: Any] = [
        "buckets": [
            [
                "modelId": "gemini-2.5-flash",
                "tokenType": "REQUESTS",
                "remainingFraction": 0.9,
                "resetTime": "2026-12-08T00:00:00Z"
            ],
            [
                "modelId": "gemini-3-pro-preview",
                "tokenType": "REQUESTS",
                "remainingFraction": 0.76,
                "resetTime": "2026-12-08T00:00:00Z"
            ],
            // 同一模型多个 bucket 时取剩余比例较低者（已用比例较高者）
            [
                "modelId": "gemini-3-pro-preview",
                "tokenType": "TOKENS",
                "remainingFraction": 0.60,
                "resetTime": "2026-12-08T00:00:00Z"
            ]
        ]
    ]
    let windows = GeminiProvider.parseQuotaBuckets(quotaPayload)
    #expect(windows.count == 2)
    // Pro 排在 Flash 前面
    #expect(windows[0].title == "Gemini 3 Pro" && windows[0].used == 40.0 && windows[0].limit == 100)
    #expect(windows[1].title == "Gemini 2.5 Flash" && windows[1].used == 10.0 && windows[1].limit == 100)
}

@Test func geminiLocalLogsMergesAntigravityAndGeminiCLISessions() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gemini-test-\(UUID().uuidString)")
    let brainLogs = root.appendingPathComponent("antigravity/brain/conv-1/.system_generated/logs")
    let cliChats = root.appendingPathComponent("tmp/proj-hash/chats")
    try FileManager.default.createDirectory(at: brainLogs, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: cliChats, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date()
    let dayStart = Calendar(identifier: .gregorian).startOfDay(for: now)
    let todayISO = ISO8601DateFormatter().string(from: dayStart.addingTimeInterval(10 * 3600))
    let oldISO = ISO8601DateFormatter().string(from: dayStart.addingTimeInterval(-9 * 86400 + 10 * 3600))

    // Antigravity transcript.jsonl（input + cache_read + output 互不重叠）
    let transcript = [
        #"{"step_index":0,"type":"USER_INPUT","created_at":"\#(todayISO)"}"#,
        #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"\#(todayISO)","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":2000,"output_tokens":500}"#
    ].joined(separator: "\n")
    try transcript.write(to: brainLogs.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
    // transcript_full.jsonl 必须被忽略，防止重复计数
    try transcript.write(to: brainLogs.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)

    // Gemini CLI session-*.json
    let cliSession = """
    {
      "sessionId": "sess-1",
      "messages": [
        {
          "timestamp": "\(todayISO)",
          "model": "gemini-2.5-pro",
          "tokens": { "input": 400, "cached": 100, "output": 200, "thoughts": 50 }
        },
        {
          "timestamp": "\(oldISO)",
          "model": "gemini-2.5-pro",
          "tokens": { "total": 1000 }
        }
      ]
    }
    """
    try cliSession.write(to: cliChats.appendingPathComponent("session-2026-12-07.json"), atomically: true, encoding: .utf8)

    let totals = GeminiLocalLogs.tokenTotals(geminiRoot: root, now: now)
    // 今天：Antigravity 3500 + CLI 750 = 4250；9 天前：1000
    #expect(totals.today == 4250)
    #expect(totals.last7 == 4250)
    #expect(totals.last30 == 5250)

    let byModel = GeminiLocalLogs.dailyTokensByModel(geminiRoot: root, days: 30, now: now)
    let map = Dictionary(uniqueKeysWithValues: byModel.map { ($0.model, $0.total) })
    #expect(map["gemini-4-neon-high"] == 3500)
    #expect(map["gemini-2.5-pro"] == 1750)
    #expect(byModel.map(\.model) == ["gemini-4-neon-high", "gemini-2.5-pro"])
}

@Test func geminiParsesKeychainNestedOAuthCredentials() {
    let nested = """
    {
      "token": {
        "accessToken": "ya29.example",
        "refreshToken": "1//refresh",
        "expiresAt": 1796641709796
      }
    }
    """
    let cred = GeminiProvider.parseOAuthCredentials(Data(nested.utf8), fallbackEmail: "dev@example.com")
    #expect(cred?.accessToken == "ya29.example")
    #expect(cred?.refreshToken == "1//refresh")
    #expect(cred?.email == "dev@example.com")
}
