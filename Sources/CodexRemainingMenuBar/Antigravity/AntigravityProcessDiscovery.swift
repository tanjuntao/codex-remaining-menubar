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
    enum Unavailable: Error, Equatable {
        case languageServerNotReady
        case missingCSRFToken
    }

    struct ChildProcess {
        let pid: Int32
        let executablePath: String
        let arguments: [String]?
    }

    static func parseProcesses(from psOutput: String) -> [AntigravityServerProcess] {
        scanProcesses(from: psOutput).servers
    }

    static func discoverProcesses(
        from psOutput: String,
        childrenOf: (Int32) -> [ChildProcess] = { _ in [] }
    ) throws -> [AntigravityServerProcess] {
        let scan = scanProcesses(from: psOutput)
        guard scan.servers.isEmpty else { return scan.servers }

        let languageServers = scan.desktopPIDs.flatMap(childrenOf).filter {
            isAppBundlePath($0.executablePath) && isLanguageServerExecutable($0.executablePath)
        }
        let servers = languageServers.compactMap { child -> AntigravityServerProcess? in
            guard let arguments = child.arguments,
                  let token = validToken(argument("csrf_token", in: arguments)) else { return nil }
            return AntigravityServerProcess(
                pid: child.pid,
                csrfToken: token,
                extensionServerPort: port(argument("extension_server_port", in: arguments)),
                httpsServerPort: port(argument("https_server_port", in: arguments)),
                commandLine: child.executablePath
            )
        }.sorted { $0.pid > $1.pid }
        if !servers.isEmpty { return servers }
        if scan.hasLanguageServer || !languageServers.isEmpty { throw Unavailable.missingCSRFToken }
        if !scan.desktopPIDs.isEmpty { throw Unavailable.languageServerNotReady }
        return []
    }

    static func parseKernelArguments(_ bytes: [UInt8]) -> [String]? {
        let headerSize = MemoryLayout<Int32>.size
        guard bytes.count > headerSize else { return nil }
        let argumentCount = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // KERN_PROCARGS2 stores argc, a NUL-terminated executable path, padding, then argv.
        // Stop after argc strings so the adjacent environment is never decoded.
        guard argumentCount > 0, argumentCount <= bytes.count - headerSize,
              let pathEnd = bytes[headerSize...].firstIndex(of: 0),
              var start = bytes[(pathEnd + 1)...].firstIndex(where: { $0 != 0 }) else { return nil }

        var arguments: [String] = []
        for _ in 0..<argumentCount {
            guard let end = bytes[start...].firstIndex(of: 0) else { return nil }
            arguments.append(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end + 1
        }
        return arguments
    }

    static func isLanguageServerExecutable(_ path: String) -> Bool {
        path.lowercased().split(separator: "/").last?
            .wholeMatch(of: /language[_-]server(?:[_-][a-z0-9_-]+)?/) != nil
    }

    private static func scanProcesses(
        from psOutput: String
    ) -> (servers: [AntigravityServerProcess], desktopPIDs: [Int32], hasLanguageServer: Bool) {
        var desktopPIDs: [Int32] = []
        var hasLanguageServer = false
        let languageServer = /(?:^|[\/"'])language[_-]server(?:[_-][a-z0-9_-]+)?(?=$|[\s"'])/
        let desktopApp = /(?:^|\/)(?:google )?antigravity(?: ide)?\.app\/contents\/macos\//
        let servers = psOutput.split(whereSeparator: \.isNewline).compactMap { line -> AntigravityServerProcess? in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let pid = Int32(parts[0]), pid > 0 else { return nil }
            let command = String(parts[1])
            let path = executablePath(in: command)
            if path.contains(desktopApp) { desktopPIDs.append(pid) }
            guard path.contains(languageServer), command.lowercased().contains("antigravity") else { return nil }

            hasLanguageServer = true
            guard let token = validToken(argument("csrf_token", in: command)) else { return nil }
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
        return (servers, desktopPIDs, hasLanguageServer)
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
        isAppBundlePath(executablePath(in: command))
    }

    private static func isAppBundlePath(_ path: String) -> Bool {
        path.lowercased().contains(/(?:^|\/)(?:google )?antigravity(?: ide)?\.app\//)
    }

    private static func executablePath(in command: String) -> String {
        let flagsStart = command.firstMatch(of: /\s--/)?.range.lowerBound ?? command.endIndex
        return command[..<flagsStart].lowercased()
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

    private static func argument(_ name: String, in arguments: [String]) -> String? {
        let flag = "--\(name)"
        let prefix = "\(flag)="
        for (index, value) in arguments.enumerated() {
            if value == flag {
                return arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
            }
            if value.hasPrefix(prefix) { return String(value.dropFirst(prefix.count)) }
        }
        return nil
    }

    private static func validToken(_ value: String?) -> String? {
        guard let value, !value.hasPrefix("--"), !value.isEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { return nil }
        return value
    }

    private static func port(_ value: String?) -> Int? {
        guard let value, let port = Int(value), (1...65_535).contains(port) else { return nil }
        return port
    }
}

struct SystemAntigravityProcessInspector: AntigravityProcessInspector {
    func listProcesses() async throws -> [AntigravityServerProcess] {
        let output = try await Self.run("/bin/ps", arguments: ["-axo", "pid=,command="])
        return try await Task.detached(priority: .userInitiated) {
            try AntigravityProcessDiscovery.discoverProcesses(from: output, childrenOf: Self.languageServers)
        }.value
    }

    func listeningPorts(for pid: Int32) async throws -> [Int] {
        let output = try await Self.run("/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)])
        return AntigravityProcessDiscovery.parseListeningPorts(from: output)
    }

    private static func languageServers(of parentPID: Int32) -> [AntigravityProcessDiscovery.ChildProcess] {
        guard let parentPath = processPath(for: parentPID),
              let bundleEnd = parentPath.range(of: "/Contents/MacOS/", options: .caseInsensitive)
        else { return [] }
        let bundleContents = parentPath[..<bundleEnd.lowerBound] + "/Contents/"

        let capacity = proc_listchildpids(parentPID, nil, 0)
        guard capacity > 0 else { return [] }
        var children = [Int32](repeating: 0, count: Int(capacity) + 16)
        let count = children.withUnsafeMutableBytes { proc_listchildpids(parentPID, $0.baseAddress, Int32($0.count)) }
        return children.prefix(max(0, Int(count))).compactMap { pid in
            guard pid > 0, let path = processPath(for: pid), path.hasPrefix(bundleContents),
                  AntigravityProcessDiscovery.isLanguageServerExecutable(path) else { return nil }
            return .init(pid: pid, executablePath: path, arguments: processArguments(for: pid))
        }
    }

    private static func processPath(for pid: Int32) -> String? {
        // Swift cannot import the PROC_PIDPATHINFO_MAXSIZE expression from libproc.
        var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = bytes.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        return count > 0 ? String(decoding: bytes.prefix(Int(count)), as: UTF8.self) : nil
    }

    private static func processArguments(for pid: Int32) -> [String]? {
        var limitQuery = [CTL_KERN, KERN_ARGMAX]
        var limitSize = MemoryLayout<Int32>.size
        var limit: Int32 = 0
        guard sysctl(&limitQuery, UInt32(limitQuery.count), &limit, &limitSize, nil, 0) == 0, limit > 0 else {
            return nil
        }

        var query = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = Int(limit)
        var bytes = [UInt8](repeating: 0, count: size)
        let result = bytes.withUnsafeMutableBytes { buffer in
            sysctl(&query, UInt32(query.count), buffer.baseAddress, &size, nil, 0)
        }
        guard result == 0, size <= bytes.count else { return nil }
        bytes.removeSubrange(size..<bytes.count)
        return AntigravityProcessDiscovery.parseKernelArguments(bytes)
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
