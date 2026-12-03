import Darwin
import Foundation

struct AntigravityServerProcess: Equatable, Sendable {
    let pid: Int32
    let csrfToken: String
    let extensionServerPort: Int?
    let httpsServerPort: Int?
    let commandLine: String
}

struct AntigravityEndpoint: Equatable, Hashable, Sendable {
    let scheme: String
    let port: Int

    func url(for rpcPath: String) -> URL? {
        guard scheme == "https" || scheme == "http", (1...65_535).contains(port) else { return nil }
        return URL(string: "\(scheme)://127.0.0.1:\(port)\(rpcPath)")
    }
}

protocol AntigravityProcessInspector: Sendable {
    func listProcesses() async throws -> [AntigravityServerProcess]
    func listeningPorts(for pid: Int32) async throws -> [Int]
}

enum AntigravityProcessDiscovery {
    static func parseProcesses(from psOutput: String) -> [AntigravityServerProcess] {
        psOutput.split(whereSeparator: \.isNewline).compactMap { line -> AntigravityServerProcess? in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let pid = Int32(parts[0]), pid > 0 else { return nil }
            let command = String(parts[1])
            let lowercased = command.lowercased()
            guard lowercased.contains("language_server"), lowercased.contains("antigravity"),
                  let token = argument("csrf_token", in: command), !token.hasPrefix("--"),
                  token.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return AntigravityServerProcess(
                pid: pid,
                csrfToken: token,
                extensionServerPort: port(argument("extension_server_port", in: command)),
                httpsServerPort: port(argument("https_server_port", in: command)),
                commandLine: command
            )
        }.sorted {
            let lhsIsApp = isAppCommand($0.commandLine)
            let rhsIsApp = isAppCommand($1.commandLine)
            if lhsIsApp != rhsIsApp { return lhsIsApp }
            return $0.pid > $1.pid
        }
    }

    static func parseListeningPorts(from lsofOutput: String) -> [Int] {
        let binding = /\bTCP\s+(?:127\.0\.0\.1|\[::1\]|localhost|\*):([0-9]+)\s+\(LISTEN\)/
        let ports = lsofOutput.split(whereSeparator: \.isNewline).compactMap { line in
            line.firstMatch(of: binding).flatMap { port(String($0.1)) }
        }
        return Set(ports).sorted()
    }

    static func candidateEndpoints(for process: AntigravityServerProcess, listeningPorts: [Int]) -> [AntigravityEndpoint] {
        var endpoints: [AntigravityEndpoint] = []
        var seen = Set<AntigravityEndpoint>()
        func append(_ scheme: String, _ port: Int?) {
            guard let port, (1...65_535).contains(port) else { return }
            let endpoint = AntigravityEndpoint(scheme: scheme, port: port)
            if seen.insert(endpoint).inserted { endpoints.append(endpoint) }
        }

        append("https", process.httpsServerPort)
        for port in listeningPorts where port != process.extensionServerPort { append("https", port) }
        append("http", process.extensionServerPort)
        append("https", process.extensionServerPort)
        for port in listeningPorts { append("http", port) }
        return endpoints
    }

    private static func isAppCommand(_ command: String) -> Bool {
        command.components(separatedBy: " --").first?.lowercased().contains("antigravity.app/") == true
    }

    private static func argument(_ name: String, in command: String) -> String? {
        let pattern = #"(?:^|\s)--\#(name)(?:=|\s+)(?:"([^"]*)"|'([^']*)'|([^\s"']+))(?=\s|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else {
            return nil
        }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: command).map { String(command[$0]) }
        }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func port(_ value: String?) -> Int? {
        guard let value, let port = Int(value), (1...65_535).contains(port) else { return nil }
        return port
    }
}

struct SystemAntigravityProcessInspector: AntigravityProcessInspector {
    func listProcesses() async throws -> [AntigravityServerProcess] {
        let output = try await Self.run("/bin/ps", arguments: ["-axo", "pid=,command="])
        return AntigravityProcessDiscovery.parseProcesses(from: output)
    }

    func listeningPorts(for pid: Int32) async throws -> [Int] {
        let output = try await Self.run("/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)])
        return AntigravityProcessDiscovery.parseListeningPorts(from: output)
    }

    private static func run(_ path: String, arguments: [String]) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try? output.fileHandleForWriting.close()

            let timeout = DispatchWorkItem {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5), execute: timeout)
            defer { timeout.cancel() }

            // Drain stdout before waiting so a full pipe cannot block the subprocess.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw InspectionError.commandFailed }
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    private enum InspectionError: Error { case commandFailed }
}
