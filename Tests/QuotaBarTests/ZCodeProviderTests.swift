import Foundation
import Testing
@testable import QuotaBar

@Test func zcodeParsesProviderConfigForCodingPlan() {
    let json = """
    {
      "schemaVersion": 1,
      "config": {
        "providerConfigRules": {
          "providerRules": [
            {
              "providerId": "zai-standard-api",
              "templateId": "zai-standard-api",
              "providerName": "Z.ai API",
              "config": { "access": { "type": "api-key", "apiKey": "std-key" } }
            },
            {
              "providerId": "zai-api",
              "templateId": "zai-api",
              "providerName": "Z.ai Coding Plan",
              "config": { "access": { "type": "zhipu-coding-plan-api-key", "apiKey": "coding-key" } }
            }
          ]
        }
      }
    }
    """
    let cred = ZCodeProvider.parseProviderConfig(Data(json.utf8))
    #expect(cred?.apiKey == "coding-key")
    #expect(cred?.baseURL == ZCodeProvider.internationalBaseURL)
    #expect(cred?.providerLabel == "Z.ai Coding Plan")
}

@Test func zcodeDetectsMainlandBigModelEndpoint() {
    let json = """
    {
      "config": {
        "providerConfigRules": {
          "providerRules": [
            {
              "providerId": "bigmodel-coding",
              "templateId": "bigmodel",
              "providerName": "BigModel Coding Plan",
              "config": { "access": { "type": "zhipu-coding-plan-api-key", "apiKey": "cn-key" } }
            }
          ]
        }
      }
    }
    """
    let cred = ZCodeProvider.parseProviderConfig(Data(json.utf8))
    #expect(cred?.apiKey == "cn-key")
    #expect(cred?.baseURL == ZCodeProvider.mainlandBaseURL)
}

@Test func zcodeParsesQuotaLimitsPayload() {
    let payload: [String: Any] = [
        "code": 200,
        "msg": "Operation successful",
        "data": [
            "level": "max",
            "limits": [
                [
                    "type": "TIME_LIMIT",
                    "unit": 5,
                    "number": 1,
                    "usage": 4000,
                    "currentValue": 10,
                    "remaining": 3990,
                    "percentage": 1,
                    "nextResetTime": 1_798_744_305_984
                ],
                [
                    "type": "TOKENS_LIMIT",
                    "unit": 3,
                    "number": 5,
                    "percentage": 53,
                    "nextResetTime": 1_796_641_709_796
                ],
                [
                    "type": "TOKENS_LIMIT",
                    "unit": 6,
                    "number": 1,
                    "percentage": 100,
                    "nextResetTime": 1_796_970_655_999
                ]
            ]
        ],
        "success": true
    ]
    let info = ZCodeProvider.parseQuotaResponse(payload)
    #expect(info.plan == "Coding Plan Max")
    #expect(info.windows.count == 3)
    #expect(info.windows[0].title == "5 小时" && info.windows[0].used == 53 && info.windows[0].limit == 100)
    #expect(info.windows[1].title == "周限额" && info.windows[1].used == 100 && info.windows[1].limit == 100)
    #expect(info.windows[2].title == "月度 MCP" && info.windows[2].used == 10 && info.windows[2].limit == 4000)
}

@Test func zcodeParsesDailyAndHourlyModelUsage() throws {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 19, minute: 0)))

    let dailyPayload: [String: Any] = [
        "code": 200,
        "data": [
            "x_time": ["2026-11-30", "2026-12-06", "2026-12-07"],
            "tokensUsage": [500, 1000, 2500],
            "totalUsage": ["totalModelCallCount": 42],
            "modelDataList": [
                ["modelName": "GLM-5.3", "tokensUsage": [500, 900, 2000]],
                ["modelName": "GLM-5.4", "tokensUsage": [0, 100, 500]]
            ]
        ]
    ]
    let daily = try #require(ZCodeProvider.parseDailyUsage(dailyPayload, now: now))
    #expect(daily.today == 2500)
    #expect(daily.breakdown.last7 == 3500)
    #expect(daily.breakdown.last30 == 4000)
    #expect(daily.requestCount == 42)
    #expect(daily.byModel?.map(\.model) == ["GLM-5.3", "GLM-5.4"])

    let hourlyPayload: [String: Any] = [
        "code": 200,
        "data": [
            "x_time": ["2026-12-06 23:00", "2026-12-07 10:00", "2026-12-07 11:00"],
            "tokensUsage": [999, 300, 700],
            "modelDataList": [
                ["modelName": "GLM-5.3", "tokensUsage": [999, 200, 700]],
                ["modelName": "GLM-5.4", "tokensUsage": [0, 100, 0]]
            ]
        ]
    ]
    let hourly = try #require(ZCodeProvider.parseHourlyUsage(hourlyPayload, now: now))
    #expect(hourly.hourly.count == 2)
    #expect(hourly.hourly.map(\.tokens) == [300, 700])
    #expect(hourly.byModel?.map(\.model) == ["GLM-5.3", "GLM-5.4"])
}
