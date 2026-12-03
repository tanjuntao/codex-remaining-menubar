import AppKit
import Foundation

@MainActor
final class UsageViewModel: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var tokenUsage: TokenUsageSnapshot?
    @Published private(set) var tokenUsageError: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasFreshQuotaData = false
    @Published private(set) var needsSignIn = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var codexExecutablePath: String?
    @Published private(set) var geminiSnapshot: GeminiQuotaSnapshot?
    @Published private(set) var isRefreshingGemini = false
    @Published private(set) var hasFreshGeminiQuotaData = false
    @Published private(set) var geminiErrorMessage: String?
    @Published var selectedProvider: UsageProvider {
        didSet {
            guard selectedProvider != oldValue else { return }
            userDefaults.set(selectedProvider.rawValue, forKey: Self.selectedProviderKey)
            Task { await self.refresh() }
        }
    }
    @Published var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            userDefaults.set(menuBarDisplayMode.rawValue, forKey: Self.menuBarDisplayModeKey)
        }
    }

    private let client: any CodexUsageClient
    private let geminiClient: any GeminiUsageClient
    private let cache: UsageCache
    private let userDefaults: UserDefaults
    private var refreshLoop: Task<Void, Never>?
    private static let menuBarDisplayModeKey = "menuBarDisplayMode"
    private static let selectedProviderKey = "selectedUsageProvider"

    var activeIsRefreshing: Bool { selectedProvider == .codex ? isRefreshing : isRefreshingGemini }
    var activeHasFreshQuotaData: Bool { selectedProvider == .codex ? hasFreshQuotaData : hasFreshGeminiQuotaData }
    var activeErrorMessage: String? { selectedProvider == .codex ? errorMessage : geminiErrorMessage }

    var activeMostConstrainedRemainingPercent: Int? {
        selectedProvider == .codex ? snapshot?.mostConstrainedRemainingPercent : geminiSnapshot?.mostConstrainedRemainingPercent
    }

    var activeFetchedAt: Date? { selectedProvider == .codex ? snapshot?.fetchedAt : geminiSnapshot?.fetchedAt }

    var activePlanBadge: String? {
        selectedProvider == .codex ? snapshot?.limits.compactMap(\.planType).first : geminiSnapshot?.planName
    }

    init(
        client: any CodexUsageClient = CodexAppServerClient(),
        geminiClient: any GeminiUsageClient = AntigravityLocalClient(),
        cache: UsageCache = UsageCache(),
        userDefaults: UserDefaults = .standard
    ) {
        self.client = client
        self.geminiClient = geminiClient
        self.cache = cache
        self.userDefaults = userDefaults
        let savedMode = userDefaults.string(forKey: Self.menuBarDisplayModeKey)
        menuBarDisplayMode = MenuBarDisplayMode(rawValue: savedMode ?? "") ?? .iconAndPercentage
        let savedProvider = userDefaults.string(forKey: Self.selectedProviderKey)
        selectedProvider = UsageProvider(rawValue: savedProvider ?? "") ?? .codex
        snapshot = cache.load()
        tokenUsage = cache.loadTokenUsage()
        geminiSnapshot = cache.loadGeminiQuota()

        client.notificationHandler = { [weak self] method, _ in
            guard let self else { return }
            switch method {
            case "account/updated":
                self.hasFreshQuotaData = false
                self.tokenUsage = nil
                self.cache.clearTokenUsage()
                Task { await self.refreshCodex() }
            case "account/rateLimits/updated", "account/login/completed":
                self.hasFreshQuotaData = false
                Task { await self.refreshCodex() }
            default:
                break
            }
        }
    }

    func start() async {
        await refresh()
        refreshLoop?.cancel()
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
    }

    func refresh() async {
        switch selectedProvider {
        case .codex: await refreshCodex()
        case .gemini: await refreshGemini()
        }
    }

    func refreshCodex() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        errorMessage = nil
        tokenUsageError = nil
        defer { isRefreshing = false }

        do {
            try await client.startIfNeeded()
            codexExecutablePath = client.executableURL?.path

            let accountResult = try await client.readAccount()
            let account = accountResult.objectValue?["account"]
            let accountType = account?.objectValue?["type"]?.stringValue
            needsSignIn = account == .null || accountType == "apiKey" || accountType == "amazonBedrock"

            guard !needsSignIn else {
                hasFreshQuotaData = false
                tokenUsage = nil
                cache.clearTokenUsage()
                errorMessage = nil
                return
            }

            // Independent endpoints: either card can update even if the other request fails.
            async let limitsRefresh: Void = refreshLimits()
            async let tokensRefresh: Void = refreshTokenUsage()
            _ = await (limitsRefresh, tokensRefresh)
        } catch {
            hasFreshQuotaData = false
            errorMessage = error.localizedDescription
            tokenUsageError = "暂时无法刷新 Token 用量。"
        }
    }

    func refreshGemini() async {
        guard !isRefreshingGemini else { return }
        isRefreshingGemini = true
        geminiErrorMessage = nil
        defer { isRefreshingGemini = false }

        do {
            let updated = try await geminiClient.fetchQuota()
            geminiSnapshot = updated
            hasFreshGeminiQuotaData = true
            geminiErrorMessage = nil
            cache.saveGeminiQuota(updated)
        } catch {
            hasFreshGeminiQuotaData = false
            geminiErrorMessage = error.localizedDescription
        }
    }

    private func refreshLimits() async {
        do {
            let result = try await client.readRateLimits()
            let updatedSnapshot = try UsageSnapshot(appServerResult: result)
            snapshot = updatedSnapshot
            hasFreshQuotaData = true
            errorMessage = nil
            cache.save(updatedSnapshot)
        } catch {
            hasFreshQuotaData = false
            errorMessage = error.localizedDescription
        }
    }

    private func refreshTokenUsage() async {
        do {
            let result = try await client.readTokenUsage()
            let updated = try TokenUsageSnapshot(appServerResult: result)
            tokenUsage = updated
            cache.saveTokenUsage(updated)
        } catch CodexAppServerClient.ClientError.rpc(let code, let message)
            where code == -32601 || (code == -32600 && message.contains("account/usage/read") && message.contains("unknown variant")) {
            tokenUsageError = "当前 Codex CLI 不支持 Token 统计，请升级后重试。"
        } catch {
            tokenUsageError = error.localizedDescription
        }
    }

    func signIn() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            try await client.startIfNeeded()
            let url = try await client.startChatGPTLogin()
            NSWorkspace.shared.open(url)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        refreshLoop?.cancel()
        refreshLoop = nil
        client.stop()
    }
}
