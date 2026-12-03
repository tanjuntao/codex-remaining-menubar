import Foundation
import Testing
@testable import CodexRemainingMenuBar

@MainActor
struct AntigravityCLIClientTests {
    @Test func fallsBackToStructuredUsageWhenDesktopHasNoCSRFToken() async throws {
        let executable = URL(fileURLWithPath: "/fixture/agy")
        let commands = CommandLog()
        let cli = AntigravityCLIClient(locateExecutable: { executable }) { url, arguments, _, limit in
            #expect(url == executable)
            await commands.record(arguments)
            #expect(limit <= 1_048_576)
            return arguments == ["--version"] ? Data("1.5.22\n".utf8) : report
        }
        let desktop = DesktopQuotaStub(result: .failure(.missingCSRFToken))
        let snapshot = try await AntigravityQuotaClient(desktop: desktop, cli: cli).fetchQuota()

        #expect(snapshot.source == .cli)
        #expect(snapshot.accountEmail == nil)
        #expect(snapshot.planName == nil)
        #expect(snapshot.geminiPools.map(\.displayName) == ["Gemini Models", "Gemini 4 Argon"])
        #expect(snapshot.geminiPools.first?.windows.map(\.remainingPercent) == [87, 96])
        #expect(snapshot.geminiPools.first?.windows.map(\.durationMinutes) == [10_080, 300])
        #expect(snapshot.geminiPools.first?.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(snapshot.otherPools.first?.mostConstrainedRemainingPercent == 0)
        #expect(snapshot.mostConstrainedRemainingPercent == 87)
        #expect(await commands.calls == [["--version"], ["-p", "/usage", "--output-format", "json", "--print-timeout", "85s"]])
    }

    @Test func successfulDesktopReadDoesNotStartTheCLI() async throws {
        let snapshot = try GeminiQuotaSnapshot(retrieveUserQuotaSummary: .object([
            "quotas": .array([.object(["remainingFraction": .number(0.71)])])
        ]))
        let cli = AntigravityCLIClient(locateExecutable: {
            Issue.record("A successful desktop refresh should not look up the CLI")
            return nil
        })
        let reader = AntigravityQuotaClient(desktop: DesktopQuotaStub(result: .success(snapshot)), cli: cli)

        #expect(try await reader.fetchQuota() == snapshot)
    }

    @Test func missingCLIPreservesTheDesktopError() async {
        let reader = AntigravityQuotaClient(
            desktop: DesktopQuotaStub(result: .failure(.missingCSRFToken)),
            cli: AntigravityCLIClient(locateExecutable: { nil })
        )
        await #expect(throws: AntigravityLocalClient.ClientError.missingCSRFToken) {
            try await reader.fetchQuota()
        }
    }

    @Test(arguments: ["1.1.10", "1.1", "unknown", "1.1.11-dev"])
    func olderOrUnknownCLIOnlyRunsTheVersionCheck(version: String) async {
        let executable = URL(fileURLWithPath: "/fixture/agy")
        let commands = CommandLog()
        let cli = AntigravityCLIClient(locateExecutable: { executable }) { _, arguments, _, _ in
            await commands.record(arguments)
            return Data(version.utf8)
        }

        await #expect(throws: AntigravityCLIClient.ReportError.unsupportedVersion) {
            try await cli.fetchQuota(using: executable)
        }
        #expect(await commands.calls == [["--version"]])
        #expect(AntigravityCLIClient.supportsUsageReport(Data("1.1.11".utf8)))
    }

    @Test func ignoresUnknownDisabledAndMalformedValues() {
        let data = Data("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini","buckets":[
            {"id":"gemini-weekly","disabled":true,"remaining_fraction":0.01},
            {"id":"gemini-5h","reset_time":"2026-12-03T12:00:00Z"},
            {"id":"other","remaining_fraction":99}
          ]}
        ]}}}
        """.utf8)
        #expect(throws: GeminiQuotaParsingError.noQuotaData) {
            try GeminiQuotaSnapshot(cliUsageReport: data)
        }
        let unrelated = Data(#"{"status":"SUCCESS","command":{"name":"models","data":{"groups":[]}}}"#.utf8)
        #expect(throws: GeminiQuotaParsingError.invalidRoot) {
            try GeminiQuotaSnapshot(cliUsageReport: unrelated)
        }
    }
}

private let report = Data("""
{
  "status": "SUCCESS",
  "command": {
    "name": "usage", "data": {"groups": [
      {"name": "Claude and GPT models", "buckets": [
        {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0}
      ]},
      {"name": "Gemini Models", "buckets": [
        {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.87, "reset_time": 1800000000},
        {"id": "gemini-5h", "window": "5h", "remaining": {"case": "remainingFraction", "value": 0.96}}
      ]},
      {"name": "Gemini 4 Argon", "buckets": [
        {"id": "gemini-argon-weekly", "window": "weekly", "remaining_fraction": 1}
      ]}
    ]}
  }
}
""".utf8)

@MainActor
private final class DesktopQuotaStub: GeminiUsageClient {
    let result: Result<GeminiQuotaSnapshot, AntigravityLocalClient.ClientError>

    init(result: Result<GeminiQuotaSnapshot, AntigravityLocalClient.ClientError>) {
        self.result = result
    }

    func fetchQuota() async throws -> GeminiQuotaSnapshot { try result.get() }
}

private actor CommandLog {
    private(set) var calls: [[String]] = []
    func record(_ arguments: [String]) { calls.append(arguments) }
}
