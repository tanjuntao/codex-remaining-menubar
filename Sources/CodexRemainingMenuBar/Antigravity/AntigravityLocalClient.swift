import Foundation

@MainActor
protocol GeminiUsageClient: AnyObject {
    func fetchQuota() async throws -> GeminiQuotaSnapshot
}

struct AntigravityHTTPResponse: Equatable, Sendable {
    let statusCode: Int
    let body: Data
}

protocol AntigravityRPCTransport: Sendable {
    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) async throws -> AntigravityHTTPResponse
}

final class LoopbackSelfSignedTLSDelegate: NSObject, URLSessionTaskDelegate {
    static func isLoopbackHost(_ host: String?) -> Bool {
        host == "127.0.0.1" || host == "localhost"
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           Self.isLoopbackHost(space.host), let trust = space.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        // A redirect must never carry the process's CSRF header to another endpoint.
        nil
    }
}

final class LoopbackAntigravityTransport: AntigravityRPCTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        session = URLSession(configuration: configuration, delegate: LoopbackSelfSignedTLSDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) async throws -> AntigravityHTTPResponse {
        guard LoopbackSelfSignedTLSDelegate.isLoopbackHost(url.host),
              url.scheme == "https" || url.scheme == "http",
              url.user == nil, url.password == nil else { throw URLError(.unsupportedURL) }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = headers
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return AntigravityHTTPResponse(statusCode: response.statusCode, body: data)
    }
}

@MainActor
final class AntigravityLocalClient: GeminiUsageClient {
    enum ClientError: LocalizedError, Equatable {
        case antigravityNotRunning
        case languageServerNotReady
        case missingCSRFToken
        case noListeningPort
        case unauthenticated
        case invalidResponse
        case requestFailed(String)

        var errorDescription: String? {
            switch self {
            case .antigravityNotRunning:
                return "没有找到 Google Antigravity 的本地额度服务。请打开 Antigravity 并登录后重新检测。"
            case .languageServerNotReady:
                return "检测到 Antigravity 已打开，但本地额度服务还没就绪。请等 Antigravity 加载完成后重新检测。"
            case .missingCSRFToken:
                return "已找到 Antigravity 本地服务，但它没有提供读取额度所需的令牌。可在 Antigravity 的 Models & Usage 查看额度。"
            case .noListeningPort:
                return "已检测到 Antigravity，但未找到可用的本地服务端口，请稍后刷新重试。"
            case .unauthenticated:
                return "Google Antigravity 尚未登录，请先在 Antigravity 中完成登录后刷新。"
            case .invalidResponse:
                return "Antigravity 本地服务返回了无法识别的额度数据。"
            case let .requestFailed(message):
                return message
            }
        }
    }

    private enum Method: String, CaseIterable {
        case summary = "RetrieveUserQuotaSummary"
        case userStatus = "GetUserStatus"
        case modelConfigs = "GetCommandModelConfigs"

        var path: String { "/exa.language_server_pb.LanguageServerService/\(rawValue)" }

        var body: Data {
            switch self {
            case .summary:
                return Data("{}".utf8)
            case .userStatus, .modelConfigs:
                return Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","ideVersion":"unknown","locale":"en"}}"#.utf8)
            }
        }

        func snapshot(from result: JSONValue) throws -> GeminiQuotaSnapshot {
            switch self {
            case .summary: return try GeminiQuotaSnapshot(retrieveUserQuotaSummary: result)
            case .userStatus, .modelConfigs: return try GeminiQuotaSnapshot(userStatusOrModelConfigs: result)
            }
        }
    }

    private let inspector: any AntigravityProcessInspector
    private let transport: any AntigravityRPCTransport

    init(
        inspector: any AntigravityProcessInspector = SystemAntigravityProcessInspector(),
        transport: any AntigravityRPCTransport = LoopbackAntigravityTransport()
    ) {
        self.inspector = inspector
        self.transport = transport
    }

    func fetchQuota() async throws -> GeminiQuotaSnapshot {
        let processes: [AntigravityServerProcess]
        do {
            processes = try await inspector.listProcesses()
        } catch AntigravityProcessDiscovery.Unavailable.languageServerNotReady {
            throw ClientError.languageServerNotReady
        } catch AntigravityProcessDiscovery.Unavailable.missingCSRFToken {
            throw ClientError.missingCSRFToken
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClientError.requestFailed("无法检测 Antigravity 本地进程，请稍后刷新重试。")
        }
        guard !processes.isEmpty else { throw ClientError.antigravityNotRunning }

        var foundEndpoint = false
        var sawUnauthenticated = false
        var sawInvalidResponse = false
        var lastError = "无法连接 Antigravity 本地服务，请稍后刷新重试。"

        for process in processes {
            try Task.checkCancellation()
            let ports: [Int]
            do {
                ports = try await inspector.listeningPorts(for: process.pid)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard process.httpsServerPort != nil || process.extensionServerPort != nil else { continue }
                ports = []
            }

            let endpoints = AntigravityProcessDiscovery.candidateEndpoints(for: process, listeningPorts: ports)
            let headers = [
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "X-Codeium-Csrf-Token": process.csrfToken
            ]
            foundEndpoint = foundEndpoint || !endpoints.isEmpty

            for endpoint in endpoints {
                for method in Method.allCases {
                    try Task.checkCancellation()
                    guard let url = endpoint.url(for: method.path) else { break }
                    let response: AntigravityHTTPResponse
                    do {
                        response = try await transport.post(url: url, headers: headers, body: method.body, timeout: 5)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Transport errors may include request details. Only surface locally constructed messages.
                        break
                    }

                    let result = try? JSONDecoder().decode(JSONValue.self, from: response.body)
                    let status = response.statusCode
                    if status == 401 || status == 403 || result?.objectValue?["code"]?.stringValue == "unauthenticated" {
                        sawUnauthenticated = true
                        if method == .summary { break }
                    } else if status == 200 {
                        if let result, let snapshot = try? method.snapshot(from: result),
                           !Self.contains(process.csrfToken, in: snapshot) {
                            return snapshot
                        }
                        sawInvalidResponse = true
                    } else {
                        lastError = "Antigravity 本地服务请求失败（HTTP \(status)），请稍后刷新重试。"
                        if method == .summary && ![400, 404, 501].contains(status) { break }
                    }
                }
            }
        }

        if !foundEndpoint { throw ClientError.noListeningPort }
        if sawUnauthenticated { throw ClientError.unauthenticated }
        if sawInvalidResponse { throw ClientError.invalidResponse }
        throw ClientError.requestFailed(lastError)
    }

    private static func contains(_ token: String, in snapshot: GeminiQuotaSnapshot) -> Bool {
        var texts = [snapshot.planName, snapshot.accountEmail]
        for pool in snapshot.pools {
            texts.append(contentsOf: [pool.id, pool.displayName, pool.groupName])
            for window in pool.windows {
                texts.append(contentsOf: [window.id, window.label])
            }
        }
        return texts.contains { $0?.contains(token) == true }
    }
}
