import Foundation
import Testing
@testable import CodexRemainingMenuBar

struct AntigravityDiscoveryTests {
    @Test func psOutputRequiresAffinityAndNonemptyCSRFAndPrefersAppPaths() {
        let processes = AntigravityProcessDiscovery.parseProcesses(from: """
          804 /opt/language_server_macos_x64 --app_data_dir=antigravity --csrf_token='fixture-alt' --https_server_port=-1
          150 /Applications/Antigravity.app/Contents/Resources/bin/language_server_macos_arm --csrf_token "fixture-app" --extension_server_port=42001 --https_server_port 42002
          210 /Applications/Antigravity.app/Contents/Resources/bin/language_server --csrf_token=fixture-first --extension_server_port 0
          901 /Applications/Other.app/Contents/Resources/bin/language_server --csrf_token=fixture-unrelated
          999 /Applications/Antigravity.app/Contents/MacOS/Antigravity --csrf_token=fixture-main
          420 /opt/language_server --app_data_dir antigravity --csrf_token ""
          421 /opt/language_server --app_data_dir antigravity --csrf_token --https_server_port 44001
          -13 /opt/language_server --app_data_dir antigravity --csrf_token=fixture-bad-pid
        """)
        #expect(processes.map(\.pid) == [210, 150, 804])
        #expect(processes.map(\.csrfToken) == ["fixture-first", "fixture-app", "fixture-alt"])
        #expect(processes.map(\.extensionServerPort) == [nil, 42001, nil])
        #expect(processes.map(\.httpsServerPort) == [nil, 42002, nil])
    }

    @Test func lsofOutputKeepsOnlyAcceptedListeningTCPBindings() {
        let ports = AntigravityProcessDiscovery.parseListeningPorts(from: """
        COMMAND  PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        lang_srv 150 user  10u IPv4 0x0 0t0 TCP 127.0.0.1:42003 (LISTEN)
        lang_srv 150 user  11u IPv6 0x0 0t0 TCP [::1]:42002 (LISTEN)
        lang_srv 150 user  12u IPv4 0x0 0t0 TCP localhost:42000 (LISTEN)
        lang_srv 150 user  13u IPv4 0x0 0t0 TCP *:42001 (LISTEN)
        lang_srv 150 user  14u IPv4 0x0 0t0 TCP *:42001 (LISTEN)
        lang_srv 150 user  15u IPv4 0x0 0t0 TCP 192.0.2.1:42004 (LISTEN)
        lang_srv 150 user  16u IPv4 0x0 0t0 TCP 127.0.0.1:42005 (ESTABLISHED)
        lang_srv 150 user  17u IPv4 0x0 0t0 UDP 127.0.0.1:42006 (LISTEN)
        lang_srv 150 user  18u IPv4 0x0 0t0 TCP *:65536 (LISTEN)
        lang_srv 150 user  19u IPv4 0x0 0t0 TCP *:0 (LISTEN)
        """)
        #expect(ports == [42000, 42001, 42002, 42003])
    }

    @Test func endpointOrderingDeduplicatesSchemeAndPortPairs() throws {
        let process = server(https: 42003, extensionPort: 42002)
        let endpoints = AntigravityProcessDiscovery.candidateEndpoints(
            for: process, listeningPorts: [42001, 42002, 42003, 42003, 0]
        )
        #expect(endpoints.map { "\($0.scheme):\($0.port)" } == [
            "https:42003", "https:42001", "http:42002", "https:42002", "http:42001", "http:42003"
        ])
        let url = try #require(endpoints.first?.url(for: "/example"))
        #expect(url.absoluteString == "https://127.0.0.1:42003/example")
        #expect(LoopbackSelfSignedTLSDelegate.isLoopbackHost("127.0.0.1"))
        #expect(LoopbackSelfSignedTLSDelegate.isLoopbackHost("localhost"))
        #expect(!LoopbackSelfSignedTLSDelegate.isLoopbackHost("localhost.example.test"))
    }
}

@MainActor
struct AntigravityLocalClientTests {
    @Test func summarySuccessStopsEndpointAndMethodFallback() async throws {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)], ports: [42004])
        let transport = FixtureRPCTransport([.success(response("""
        {"quotas":[{"remainingFraction":0.72}]}
        """))])
        let snapshot = try await AntigravityLocalClient(inspector: inspector, transport: transport).fetchQuota()
        #expect(snapshot.mostConstrainedRemainingPercent == 72)
        let requests = await transport.requests
        #expect(requests.map(\.method) == ["RetrieveUserQuotaSummary"])
        let request = try #require(requests.first)
        #expect(request.url.port == 42003)
        #expect(request.body == Data("{}".utf8))
        #expect(request.timeout == 5)
    }

    @Test(arguments: [200, 400, 404, 501])
    func summaryFallbackKeepsSameEndpointAndAuthenticatesEveryMethod(status: Int) async throws {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)], ports: [42004])
        let transport = FixtureRPCTransport([
            .success(response("{}", status: status)),
            .success(response(#"{"userStatus":{}}"#)),
            .success(response(#"{"clientModelConfigs":[{"label":"Gemini Pro","quotaInfo":{"remainingFraction":0.62}}]}"#))
        ])
        let snapshot = try await AntigravityLocalClient(inspector: inspector, transport: transport).fetchQuota()

        #expect(snapshot.mostConstrainedRemainingPercent == 62)
        let requests = await transport.requests
        #expect(requests.map(\.method) == ["RetrieveUserQuotaSummary", "GetUserStatus", "GetCommandModelConfigs"])
        #expect(requests.allSatisfy { request in
            request.url.scheme == "https" && request.url.host == "127.0.0.1" && request.url.port == 42003
                && request.headers["Content-Type"] == "application/json"
                && request.headers["Connect-Protocol-Version"] == "1"
                && request.headers["X-Codeium-Csrf-Token"] == "fixture-csrf"
        })
        let metadata = Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","ideVersion":"unknown","locale":"en"}}"#.utf8)
        #expect(requests.dropFirst().allSatisfy { $0.body == metadata })
    }

    @Test func connectionFailureMovesToNextEndpointAndUserStatusCanSucceed() async throws {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)], ports: [42004])
        let transport = FixtureRPCTransport([
            .failure(.transport), .success(response("{}", status: 404)),
            .success(response(#"{"userStatus":{"cascadeModelConfigData":{"clientModelConfigs":[{"label":"Gemini","quotaInfo":{"remainingFraction":0.34}}]}}}"#))
        ])
        let snapshot = try await AntigravityLocalClient(inspector: inspector, transport: transport).fetchQuota()

        #expect(snapshot.mostConstrainedRemainingPercent == 34)
        let requests = await transport.requests
        #expect(requests.map { $0.url.port } == [42003, 42004, 42004])
        #expect(requests.map(\.method) == ["RetrieveUserQuotaSummary", "RetrieveUserQuotaSummary", "GetUserStatus"])
    }

    @Test func advertisedPortsSurviveLsofFailureAndNextProcessUsesItsOwnToken() async throws {
        let inspector = FixtureProcessInspector(
            processes: [server(pid: 310, https: 42003), server(pid: 309, https: 42004, token: "fixture-second-csrf")],
            failsPortInspection: true
        )
        let transport = FixtureRPCTransport([
            .success(response("{}", status: 403)),
            .success(response(#"{"quotas":[{"remainingFraction":0.55}]}"#))
        ])
        let snapshot = try await AntigravityLocalClient(inspector: inspector, transport: transport).fetchQuota()

        #expect(snapshot.mostConstrainedRemainingPercent == 55)
        let requests = await transport.requests
        #expect(requests.map { $0.headers["X-Codeium-Csrf-Token"] } == ["fixture-csrf", "fixture-second-csrf"])
    }

    @Test func distinguishesNoProcessAndNoPortBeforeSendingRequests() async {
        let transport = FixtureRPCTransport([])
        let noProcess = AntigravityLocalClient(inspector: FixtureProcessInspector(processes: []), transport: transport)
        await #expect(throws: AntigravityLocalClient.ClientError.antigravityNotRunning) { try await noProcess.fetchQuota() }
        let noPort = AntigravityLocalClient(
            inspector: FixtureProcessInspector(processes: [server()], failsPortInspection: true), transport: transport
        )
        await #expect(throws: AntigravityLocalClient.ClientError.noListeningPort) { try await noPort.fetchQuota() }
        let requests = await transport.requests
        #expect(requests.isEmpty)
    }

    @Test(arguments: [401, 403, 400])
    func authenticationFailureTakesPriorityOverUnparseableQuota(status: Int) async {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)])
        let transport = FixtureRPCTransport([
            .success(response("{}")),
            .success(response(status == 400 ? #"{"code":"unauthenticated"}"# : "{}", status: status)),
            .success(response("{}", status: 404))
        ])
        let client = AntigravityLocalClient(inspector: inspector, transport: transport)
        await #expect(throws: AntigravityLocalClient.ClientError.unauthenticated) { try await client.fetchQuota() }
    }

    @Test func unrecognizedHTTP200ReturnsInvalidResponse() async {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)])
        let transport = FixtureRPCTransport([
            .success(response("not-json")), .success(response("{}", status: 404)), .failure(.transport)
        ])
        let client = AntigravityLocalClient(inspector: inspector, transport: transport)
        await #expect(throws: AntigravityLocalClient.ClientError.invalidResponse) { try await client.fetchQuota() }
    }

    @Test func aTokenEchoedInQuotaFieldsDoesNotReachTheSnapshot() async {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)])
        let transport = FixtureRPCTransport([
            .success(response(#"{"accountEmail":"fixture-csrf@example.test","quotas":[{"remainingFraction":0.9}]}"#)),
            .success(response("{}", status: 404)),
            .success(response("{}", status: 404))
        ])
        let client = AntigravityLocalClient(inspector: inspector, transport: transport)
        await #expect(throws: AntigravityLocalClient.ClientError.invalidResponse) { try await client.fetchQuota() }
    }

    @Test func failuresDoNotExposeRequestOrResponseDetails() async {
        let inspector = FixtureProcessInspector(processes: [server(https: 42003)])
        let transport = FixtureRPCTransport([.success(response(#"{"message":"fixture-csrf"}"#, status: 503))])
        let client = AntigravityLocalClient(inspector: inspector, transport: transport)
        do {
            _ = try await client.fetchQuota()
            Issue.record("Expected a request failure")
        } catch let error as AntigravityLocalClient.ClientError {
            guard case .requestFailed(let message) = error else {
                Issue.record("Expected requestFailed, received \(error)")
                return
            }
            #expect(message.contains("HTTP 503"))
            #expect(!message.contains("fixture-csrf"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

private func server(
    pid: Int32 = 310, https: Int? = nil, extensionPort: Int? = nil, token: String = "fixture-csrf"
) -> AntigravityServerProcess {
    AntigravityServerProcess(
        pid: pid, csrfToken: token, extensionServerPort: extensionPort,
        httpsServerPort: https, commandLine: "Antigravity.app/language_server"
    )
}

private struct FixtureProcessInspector: AntigravityProcessInspector {
    let processes: [AntigravityServerProcess]
    var ports: [Int] = []
    var failsPortInspection = false

    func listProcesses() async throws -> [AntigravityServerProcess] { processes }
    func listeningPorts(for pid: Int32) async throws -> [Int] {
        if failsPortInspection { throw FixtureFailure.transport }
        return ports
    }
}

private enum FixtureFailure: Error { case transport, unexpectedRequest }

private actor FixtureRPCTransport: AntigravityRPCTransport {
    struct Request: Sendable {
        let url: URL
        let headers: [String: String]
        let body: Data
        let timeout: TimeInterval
        var method: String { url.lastPathComponent }
    }

    private var responses: [Result<AntigravityHTTPResponse, FixtureFailure>]
    private(set) var requests: [Request] = []

    init(_ responses: [Result<AntigravityHTTPResponse, FixtureFailure>]) { self.responses = responses }

    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) async throws -> AntigravityHTTPResponse {
        requests.append(Request(url: url, headers: headers, body: body, timeout: timeout))
        guard !responses.isEmpty else { throw FixtureFailure.unexpectedRequest }
        return try responses.removeFirst().get()
    }
}

private func response(_ body: String, status: Int = 200) -> AntigravityHTTPResponse {
    AntigravityHTTPResponse(statusCode: status, body: Data(body.utf8))
}
