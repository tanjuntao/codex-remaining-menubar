import Darwin
import Foundation

@MainActor
final class AntigravityQuotaClient: GeminiUsageClient {
    private let desktop: any GeminiUsageClient
    private let cli: AntigravityCLIClient

    init(
        desktop: any GeminiUsageClient = AntigravityLocalClient(),
        cli: AntigravityCLIClient = AntigravityCLIClient()
    ) {
        self.desktop = desktop
        self.cli = cli
    }

    func fetchQuota() async throws -> GeminiQuotaSnapshot {
        do {
            return try await desktop.fetchQuota()
        } catch {
            try Task.checkCancellation()
            guard !(error is CancellationError), let executable = cli.locateExecutable() else { throw error }
            return try await cli.fetchQuota(using: executable)
        }
    }
}

struct AntigravityCLIClient: Sendable {
    enum ReportError: LocalizedError, Equatable {
        case unsupportedVersion
        case launchFailed
        case requestFailed
        case timedOut
        case invalidReport

        var errorDescription: String? {
            switch self {
            case .unsupportedVersion:
                return "Antigravity CLI 需要 1.1.11 或更新版本才能读取额度。"
            case .launchFailed:
                return "无法启动 Antigravity CLI，请检查可执行文件。"
            case .requestFailed:
                return "Antigravity CLI 未能返回额度，请确认 CLI 已登录且可以正常运行。"
            case .timedOut:
                return "Antigravity CLI 读取额度超时，请稍后重试。"
            case .invalidReport:
                return "Antigravity CLI 没有返回可识别的额度报告。"
            }
        }
    }

    typealias CommandRunner = @Sendable (URL, [String], Duration, Int) async throws -> Data

    let locateExecutable: @Sendable () -> URL?
    private let run: CommandRunner

    init(
        locateExecutable: @escaping @Sendable () -> URL? = { AntigravityCLIClient.findExecutable() },
        run: @escaping CommandRunner = { try await AntigravityCLIClient.runCommand($0, $1, timeout: $2, maximumBytes: $3) }
    ) {
        self.locateExecutable = locateExecutable
        self.run = run
    }

    func fetchQuota(using executable: URL) async throws -> GeminiQuotaSnapshot {
        let version = try await run(executable, ["--version"], .seconds(8), 4_096)
        // Older versions may interpret an unsupported slash command as a model prompt.
        guard Self.supportsUsageReport(version) else { throw ReportError.unsupportedVersion }
        try Task.checkCancellation()
        let data = try await run(
            executable, ["-p", "/usage", "--output-format", "json", "--print-timeout", "85s"], .seconds(90), 1_048_576
        )
        try Task.checkCancellation()
        guard let snapshot = try? GeminiQuotaSnapshot(cliUsageReport: data) else { throw ReportError.invalidReport }
        return snapshot
    }

    static func supportsUsageReport(_ data: Data) -> Bool {
        let version = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return false }
        let parts = version.split(separator: ".").compactMap { UInt($0) }
        return parts.count == 3 && (parts[0], parts[1], parts[2]) >= (1, 1, 11)
    }

    static func findExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        if let override = environment["ANTIGRAVITY_CLI_PATH"] {
            guard override.hasPrefix("/"), fileManager.isExecutableFile(atPath: override) else { return nil }
            return URL(fileURLWithPath: override)
        }

        let home = fileManager.homeDirectoryForCurrentUser
        let pathEntries = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        let candidates = pathEntries.map { URL(fileURLWithPath: String($0)).appendingPathComponent("agy") } + [
            home.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
            URL(fileURLWithPath: "/Applications/Gemini.app/Contents/Helpers/agy"),
            home.appendingPathComponent("Applications/Gemini.app/Contents/Helpers/agy")
        ]
        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    private static func runCommand(
        _ executable: URL, _ arguments: [String], timeout: Duration, maximumBytes: Int
    ) async throws -> Data {
        let worker = Task.detached(priority: .utility) {
            try execute(executable, arguments, timeout: timeout, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func execute(
        _ executable: URL, _ arguments: [String], timeout: Duration, maximumBytes: Int
    ) throws -> Data {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("AntigravityUsage-\(UUID().uuidString)")
        do {
            try fileManager.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ReportError.launchFailed
        }
        defer { try? fileManager.removeItem(at: directory) }

        // Passive refresh should not open Google sign-in automatically.
        let noBrowser = URL(fileURLWithPath: "/usr/bin/false")
        do {
            for name in ["open", "xdg-open"] {
                try fileManager.createSymbolicLink(at: directory.appendingPathComponent(name), withDestinationURL: noBrowser)
            }
        } catch {
            throw ReportError.launchFailed
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = childEnvironment(directory: directory, noBrowser: noBrowser)
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let descriptor = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw ReportError.launchFailed }
        do {
            try process.run()
        } catch {
            throw ReportError.launchFailed
        }
        try? pipe.fileHandleForWriting.close()
        let pid = process.processIdentifier
        let ownsProcessGroup = getpgid(pid) == pid
        defer {
            if process.isRunning {
                _ = kill(ownsProcessGroup ? -pid : pid, SIGKILL)
                process.waitUntilExit()
            }
        }

        let deadline = ContinuousClock.now + timeout
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ReportError.timedOut }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                guard count <= maximumBytes - output.count else { throw ReportError.invalidReport }
                output.append(contentsOf: buffer.prefix(count))
            } else {
                if count < 0, errno != EAGAIN, errno != EINTR { throw ReportError.requestFailed }
                if !process.isRunning { break }
                if count == 0 {
                    Thread.sleep(forTimeInterval: 0.025)
                } else {
                    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    _ = poll(&event, 1, 100)
                }
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ReportError.requestFailed }
        return output
    }

    private static func childEnvironment(directory: URL, noBrowser: URL) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        // Give Google’s CLI normal home and network settings without injecting account credentials.
        let allowed = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "LC_ALL", "LC_CTYPE",
            "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy", "no_proxy"
        ]
        var environment = inherited.filter { allowed.contains($0.key) }
        environment["PATH"] = directory.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment["BROWSER"] = noBrowser.path
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return environment
    }
}
