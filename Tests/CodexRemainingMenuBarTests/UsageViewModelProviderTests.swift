import Foundation
import Testing
@testable import CodexRemainingMenuBar

@MainActor
struct UsageViewModelProviderTests {
    @Test func switchingRefreshesAndRemembersSelectionAndDisplayMode() async throws {
        let fixture = try ProviderFixture()
        defer { fixture.cleanUp() }
        let model = fixture.makeModel()

        #expect(model.selectedProvider == .codex)
        await model.refresh()
        #expect(fixture.codex.limitRequests == 1)
        #expect(fixture.gemini.requests == 0)
        #expect(model.activeMostConstrainedRemainingPercent == 80)
        #expect(model.activePlanBadge == "plus")

        model.selectedProvider = .gemini
        let geminiFinished = try await waitUntil { model.geminiSnapshot != nil && !model.isRefreshingGemini }
        try #require(geminiFinished)
        #expect(fixture.codex.limitRequests == 1)
        #expect(fixture.gemini.requests == 1)
        #expect(model.activeHasFreshQuotaData)
        #expect(model.activeMostConstrainedRemainingPercent == 64)
        #expect(model.activePlanBadge == "Google AI Pro")
        #expect(model.activeFetchedAt == fixture.gemini.result.fetchedAt)

        model.menuBarDisplayMode = .percentageOnly
        let restored = fixture.makeModel()
        #expect(restored.selectedProvider == .gemini)
        #expect(restored.menuBarDisplayMode == .percentageOnly)
        #expect(restored.geminiSnapshot == fixture.gemini.result)
        #expect(restored.snapshot == model.snapshot)
        #expect(restored.tokenUsage == model.tokenUsage)
        #expect(!restored.activeHasFreshQuotaData)

        model.selectedProvider = .codex
        let codexFinished = try await waitUntil { fixture.codex.limitRequests == 2 && !model.isRefreshing }
        #expect(codexFinished)
        #expect(model.activeMostConstrainedRemainingPercent == 80)
        #expect(fixture.defaults.string(forKey: "selectedUsageProvider") == "codex")
    }

    @Test func refreshFailuresAndCacheClearingAreIndependent() async throws {
        let fixture = try ProviderFixture()
        defer { fixture.cleanUp() }
        fixture.defaults.set("gemini", forKey: "selectedUsageProvider")
        let model = fixture.makeModel()

        await model.refreshCodex()
        await model.refresh()
        let codexSnapshot = try #require(fixture.cache.load())
        let tokenUsage = try #require(fixture.cache.loadTokenUsage())
        #expect(fixture.cache.loadGeminiQuota() == fixture.gemini.result)

        fixture.gemini.error = .antigravityNotRunning
        await model.refresh()
        #expect(model.activeErrorMessage == fixture.gemini.error?.localizedDescription)
        #expect(!model.activeHasFreshQuotaData)
        #expect(!model.activeIsRefreshing)
        #expect(model.geminiSnapshot == fixture.gemini.result)
        #expect(fixture.cache.loadGeminiQuota() == fixture.gemini.result)
        #expect(model.hasFreshQuotaData)
        #expect(model.snapshot == codexSnapshot)
        #expect(model.tokenUsage == tokenUsage)

        fixture.codex.error = .requestTimedOut
        await model.refreshCodex()
        #expect(!model.hasFreshQuotaData)
        #expect(model.activeErrorMessage == fixture.gemini.error?.localizedDescription)

        fixture.gemini.error = nil
        await model.refresh()
        #expect(model.activeHasFreshQuotaData)
        #expect(model.activeErrorMessage == nil)
        #expect(model.errorMessage == fixture.codex.error?.localizedDescription)
        let refreshedTokenUsage = try #require(model.tokenUsage)
        #expect(refreshedTokenUsage.summary == tokenUsage.summary)
        fixture.cache.clearGeminiQuota()
        #expect(fixture.cache.loadGeminiQuota() == nil)
        #expect(fixture.cache.load() == codexSnapshot)
        #expect(fixture.cache.loadTokenUsage() == refreshedTokenUsage)
    }

    @Test(arguments: ["account/updated", "account/rateLimits/updated", "account/login/completed"])
    func codexNotificationsRefreshCodexWhileGeminiIsSelected(method: String) async throws {
        let fixture = try ProviderFixture()
        defer { fixture.cleanUp() }
        fixture.defaults.set("gemini", forKey: "selectedUsageProvider")
        let model = fixture.makeModel()
        await model.refresh()

        fixture.codex.notificationHandler?(method, nil)

        let codexFinished = try await waitUntil { model.hasFreshQuotaData && !model.isRefreshing }
        #expect(codexFinished)
        #expect(fixture.codex.limitRequests == 1)
        #expect(fixture.gemini.requests == 1)
        #expect(model.selectedProvider == .gemini)
        #expect(model.activeHasFreshQuotaData)
        #expect(model.activeMostConstrainedRemainingPercent == 64)
    }

    @Test func geminiMenuBarPresentationHonorsFreshnessErrorsAndDisplayMode() {
        func presentation(
            _ mode: MenuBarDisplayMode = .iconAndPercentage,
            fresh: Bool = false,
            refreshing: Bool = false,
            error: String? = nil
        ) -> MenuBarStatusPresentation {
            .make(provider: .gemini, remainingPercent: 64, isRefreshing: refreshing,
                  errorMessage: error, displayMode: mode, hasFreshQuotaData: fresh)
        }

        #expect(presentation(fresh: true) == .init(iconName: "sparkles", title: " 64%", toolTip: "Gemini 剩余额度 64%"))
        #expect(presentation(.iconOnly, fresh: true).title == "")
        #expect(presentation(.percentageOnly, fresh: true).iconName == nil)
        #expect(presentation(refreshing: true) == .init(iconName: "arrow.triangle.2.circlepath", title: " …", toolTip: "正在读取 Gemini Usage"))
        #expect(presentation() == .init(iconName: "sparkles", title: " —", toolTip: "Gemini Usage"))
        #expect(presentation(error: "额度读取失败") == .init(iconName: "exclamationmark.triangle", title: " !", toolTip: "额度读取失败"))
        #expect(UsageProvider.gemini.fullUsageURL?.absoluteString == "https://one.google.com/ai")
        #expect(UsageProvider.codex.fullUsageURL?.absoluteString == "https://chatgpt.com/codex/settings/usage")
    }

    private func waitUntil(_ predicate: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }
}

@MainActor
private struct ProviderFixture {
    let codex = ProviderCodexClient()
    let gemini: ProviderGeminiClient
    let defaults: UserDefaults
    let cache: UsageCache
    private let suiteName: String
    private let directory: URL

    init() throws {
        let suiteName = "UsageViewModelProviderTests.\(UUID().uuidString)"
        self.suiteName = suiteName
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        cache = UsageCache(directory: directory)
        let result: JSONValue = .object([
            "plan": .object(["name": .string("Google AI Pro")]),
            "quotas": .array([.object(["remainingFraction": .number(0.64)])])
        ])
        gemini = ProviderGeminiClient(result: try GeminiQuotaSnapshot(
            retrieveUserQuotaSummary: result, fetchedAt: Date(timeIntervalSince1970: 10)
        ))
    }

    func makeModel() -> UsageViewModel {
        UsageViewModel(client: codex, geminiClient: gemini, cache: cache, userDefaults: defaults)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class ProviderCodexClient: CodexUsageClient {
    var notificationHandler: CodexAppServerClient.NotificationHandler?
    var executableURL: URL? { nil }
    var error: CodexAppServerClient.ClientError?
    private(set) var limitRequests = 0

    func startIfNeeded() async throws {}
    func readAccount() async throws -> JSONValue { .object(["account": .object(["type": .string("chatgpt")])]) }
    func readTokenUsage() async throws -> JSONValue { .object(["summary": .object(["lifetimeTokens": .integer(1)])]) }
    func startChatGPTLogin() async throws -> URL { throw CodexAppServerClient.ClientError.invalidResponse }
    func stop() {}

    func readRateLimits() async throws -> JSONValue {
        limitRequests += 1
        if let error { throw error }
        return .object(["rateLimits": .object([
            "planType": .string("plus"),
            "primary": .object([
                "usedPercent": .integer(20), "windowDurationMins": .integer(300), "resetsAt": .integer(1_800_000_000)
            ])
        ])])
    }
}

@MainActor
private final class ProviderGeminiClient: GeminiUsageClient {
    let result: GeminiQuotaSnapshot
    var error: AntigravityLocalClient.ClientError?
    private(set) var requests = 0

    init(result: GeminiQuotaSnapshot) { self.result = result }

    func fetchQuota() async throws -> GeminiQuotaSnapshot {
        requests += 1
        if let error { throw error }
        return result
    }
}
