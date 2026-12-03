import Foundation
import Testing
@testable import CodexRemainingMenuBar

struct GeminiQuotaSnapshotTests {
    @Test func groupedSummaryClassifiesPoolsAndParsesWindows() throws {
        let result = try json("""
        {
          "accountEmail": "fixture@example.test",
          "plan": {"name":"TIER_UNSPECIFIED","tierId":"FALLBACK"},
          "planInfo": {"name":" ","planName":"Google AI Pro"},
          "groups": [
            {"id":"claude-gpt","displayName":"Gemini, Claude and GPT","buckets":[{"remainingFraction":0.01}]},
            {"id":"google","displayName":"Google Models","buckets":[{"remainingFraction":0.95}]},
            {"groupId":"GEMINI_PRO","displayName":"Gemini Pro","groupName":"Pro","buckets":[
              {"window":{"name":"FIVE_HOUR_ROLLING"},"remaining":{"remainingFraction":72},
               "resetTime":"1970-01-01T00:00:01.500Z"},
              {"window":{"durationSeconds":604800},"remaining":8,"limit":10,"resetTime":2},
              {"window":{"durationSeconds":86400},"remainingFraction":1.5},
              {"window":{"durationSeconds":7200},"remainingFraction":-0.2},
              {"window":{"durationSeconds":900},"remainingFraction":135},
              {"displayName":"自定义窗口","remainingFraction":0.666,"resetTime":"1970-01-01T00:00:03Z"},
              {}
            ]},
            {"displayName":"Empty","buckets":[{"resetTime":" "}]}
          ]
        }
        """)
        let fetchedAt = Date(timeIntervalSince1970: 10)
        let snapshot = try GeminiQuotaSnapshot(retrieveUserQuotaSummary: result, fetchedAt: fetchedAt)

        #expect(snapshot.fetchedAt == fetchedAt)
        #expect(snapshot.planName == "Google AI Pro")
        #expect(snapshot.accountEmail == "fixture@example.test")
        #expect(snapshot.geminiPools.map(\.displayName) == ["Gemini Pro", "Google Models"])
        #expect(snapshot.otherPools.map(\.id) == ["claude-gpt"])
        let pro = try #require(snapshot.geminiPools.first)
        #expect(pro.groupName == "Pro")
        #expect(pro.windows.map(\.remainingPercent) == [72, 80, 2, 0, 100, 67])
        #expect(pro.windows.map(\.usedPercent) == [28, 20, 98, 100, 0, 33])
        #expect(pro.windows.map(\.durationMinutes) == [300, 10_080, 1_440, 120, 15, nil])
        #expect(pro.windows.map(\.label) == ["5 小时窗口", "每周窗口", "1 天窗口", "2 小时窗口", "15 分钟窗口", "自定义窗口"])
        #expect(pro.windows.map(\.resetsAt) == [
            Date(timeIntervalSince1970: 1.5), Date(timeIntervalSince1970: 2),
            nil, nil, nil, Date(timeIntervalSince1970: 3)
        ])
    }

    @Test func summaryDefaultsOmittedFractionToZeroWhenResetTimeIsPresent() throws {
        let result = try json(#"{"groups":[{"buckets":[{"window":{"name":"WEEKLY"},"resetTime":0}]}]}"#)
        let snapshot = try GeminiQuotaSnapshot(retrieveUserQuotaSummary: result)
        let pool = try #require(snapshot.geminiPools.first)
        let window = try #require(pool.windows.first)
        #expect(pool.displayName == "Gemini Models")
        #expect(window.remainingPercent == 0)
        #expect(window.durationMinutes == 10_080)
        #expect(window.resetsAt == Date(timeIntervalSince1970: 0))
    }

    @Test func flatSummaryFallsBackWhenGroupsAreEmpty() throws {
        let result = try json("""
        {
          "groups": [],
          "email":"fixture@example.test",
          "planInfo":{"tier":"GOOGLE_ONE"},
          "quotas":[
            {"remainingFraction":20,"quotaType":"QUOTA_TYPE_WEEKLY","resetTime":3},
            {"remaining":1,"limit":2,"quotaType":"QUOTA_TYPE_FIVE_HOUR"},
            {"remainingFraction":0.3,"quotaType":"OTHER"},
            {"remaining":0,"limit":0}
          ]
        }
        """)
        let snapshot = try GeminiQuotaSnapshot(retrieveUserQuotaSummary: result)
        let pool = try #require(snapshot.geminiPools.first)
        #expect(snapshot.planName == "GOOGLE_ONE")
        #expect(snapshot.accountEmail == "fixture@example.test")
        #expect(pool.id == "gemini")
        #expect(pool.windows.map(\.label) == ["每周窗口", "5 小时窗口", "当前额度"])
        #expect(pool.windows.map(\.remainingPercent) == [20, 50, 30])
        #expect(snapshot.mostConstrainedRemainingPercent == 20)
    }

    @Test func userStatusOrdersGeminiAndDeduplicatesModelIDsAndLabels() throws {
        let result = try json("""
        {
          "userStatus": {
            "email":"fixture@example.test",
            "userTier":{"name":"TIER_UNSPECIFIED"},
            "planStatus":{"planInfo":{"planName":"","displayName":"AI Ultra","tierName":"Ignored"}},
            "cascadeModelConfigData":{"clientModelConfigs":[
              {"label":"Gemini Flash","quotaInfo":{"remainingFraction":0.6}},
              {"label":"Gemini Pro","modelOrAlias":{"model":"MODEL_GEMINI_PRO"},"quotaInfo":{"remainingFraction":45}},
              {"label":"Pro Alias","modelId":"model_gemini_pro","quotaInfo":{"remainingFraction":0}},
              {"label":"gemini pro","modelId":"duplicate_label","quotaInfo":{"remainingFraction":0}},
              {"label":"Gemini Carbon","quotaInfo":{"remainingFraction":0.7}},
              {"label":"Claude","modelId":"GEMINI_CLAUDE","quotaInfo":{"resetTime":"1970-01-01T00:00:04Z"}},
              {"label":"GPT","quotaInfo":{"remainingFraction":0.02}},
              {"label":"Gemini No Quota"},
              {"label":"Empty Quota","quotaInfo":{}},
              {"label":"","quotaInfo":{"remainingFraction":0.1}}
            ]}
          }
        }
        """)
        let snapshot = try GeminiQuotaSnapshot(userStatusOrModelConfigs: result)
        #expect(snapshot.planName == "AI Ultra")
        #expect(snapshot.accountEmail == "fixture@example.test")
        #expect(snapshot.geminiPools.map(\.displayName) == ["Gemini Carbon", "Gemini Pro", "Gemini Flash"])
        #expect(snapshot.geminiPools.map(\.id) == ["gemini carbon", "MODEL_GEMINI_PRO", "gemini flash"])
        #expect(snapshot.otherPools.map(\.displayName) == ["Claude", "GPT"])
        #expect(snapshot.otherPools.first?.windows.first?.remainingPercent == 0)
        #expect(snapshot.otherPools.first?.windows.first?.resetsAt == Date(timeIntervalSince1970: 4))
        #expect(snapshot.mostConstrainedRemainingPercent == 45)
    }

    @Test func topLevelModelConfigsFallBackToOtherPools() throws {
        let result = try json("""
        {"clientModelConfigs":[
          {"label":"GPT","quotaInfo":{"remainingFraction":0.35}},
          {"label":"Claude","quotaInfo":{"resetTime":7}}
        ]}
        """)
        let snapshot = try GeminiQuotaSnapshot(userStatusOrModelConfigs: result)
        #expect(snapshot.geminiPools.isEmpty)
        #expect(snapshot.otherPools.map(\.displayName) == ["Claude", "GPT"])
        #expect(snapshot.otherPools.first?.windows.first?.resetsAt == Date(timeIntervalSince1970: 7))
        #expect(snapshot.mostConstrainedRemainingPercent == 0)
    }

    @Test func decodedQuotaWindowClampsOutOfRangeCachedFractions() throws {
        let source = #"{"id":"gemini-quota","label":"当前额度","remainingFraction":1e100}"#
        let window = try JSONDecoder().decode(QuotaWindow.self, from: Data(source.utf8))
        #expect(window.remainingFraction == 1)
        #expect(window.remainingPercent == 100)
    }

    @Test func parsersRejectInvalidRootsAndMissingQuota() throws {
        #expect(throws: GeminiQuotaParsingError.invalidRoot) {
            try GeminiQuotaSnapshot(retrieveUserQuotaSummary: .array([]))
        }
        #expect(throws: GeminiQuotaParsingError.invalidRoot) {
            try GeminiQuotaSnapshot(userStatusOrModelConfigs: .null)
        }
        #expect(throws: GeminiQuotaParsingError.noQuotaData) {
            try GeminiQuotaSnapshot(retrieveUserQuotaSummary: json(#"{"groups":[{"buckets":[{}]}]}"#))
        }
        #expect(throws: GeminiQuotaParsingError.noQuotaData) {
            try GeminiQuotaSnapshot(userStatusOrModelConfigs: json(#"{"clientModelConfigs":[{"label":"Gemini","quotaInfo":{"resetTime":null}}]}"#))
        }
    }

    private func json(_ source: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(source.utf8))
    }
}
