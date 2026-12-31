import CoreServices
import Foundation

public enum CrossPointVersion { public static let current = "0.1.0-alpha.13" }

/// The two agents this product moves work between.
public enum AIProvider: String, Codable, CaseIterable, Sendable {
    case claude, codex
    public var displayName: String { self == .claude ? "Claude" : "Codex" }
    public var statusArgs: [String] { self == .claude ? ["auth", "status"] : ["login", "status"] }
    public var loginCommand: String { self == .claude ? "claude auth login" : "codex login" }
    public var installHint: String {
        self == .claude ? "https://code.claude.com/docs/en/setup" : "https://developers.openai.com/codex/cli"
    }
}

/// Everything this product stores: `~/.crosspoint` (or `$CROSSPOINT_HOME`). It shares nothing with
/// any other program, so removing this one folder removes every record.
public enum Home {
    @TaskLocal public static var override: URL?
    static let underTests = ProcessInfo.processInfo.arguments.contains { $0.contains("xctest") || $0.contains("swiftpm-testing") }
    /// The user's home: `$HOME` (so a clean trial home works everywhere), else the account's.
    public static let user: URL = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        ?? FileManager.default.homeDirectoryForCurrentUser
    static var standard: URL { user.appendingPathComponent(".crosspoint", isDirectory: true) }
    public static func expand(_ p: String) -> String { p == "~" ? user.path : p.hasPrefix("~/") ? user.path + p.dropFirst(1) : p }

    public static var url: URL {
        if let override { return override }
        if let custom = ProcessInfo.processInfo.environment["CROSSPOINT_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: Home.expand(custom), isDirectory: true)
        }
        // Tests never reach the real folder.
        if underTests { return FileManager.default.temporaryDirectory.appendingPathComponent("crosspoint-tests-\(getpid())", isDirectory: true) }
        return standard
    }
    /// The real folder of the real account, not a trial one.
    public static var isStandard: Bool {
        url.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".crosspoint").standardizedFileURL.path
    }
    public static var config: URL { url.appendingPathComponent("config.json") }
    public static var database: URL { url.appendingPathComponent("crosspoint.db") }
    public static var logs: URL { url.appendingPathComponent("logs", isDirectory: true) }
    public static var bin: URL { url.appendingPathComponent("bin", isDirectory: true) }
    public static var binary: URL { bin.appendingPathComponent("crosspoint") }
    public static func task(_ id: String) -> URL { url.appendingPathComponent("tasks", isDirectory: true).appendingPathComponent(id, isDirectory: true) }

    /// Conversations and attachments pass through here: only the owner may read them.
    public static func makePrivate(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Claude Code's own configuration folder.
    public static var claude: URL {
        if let c = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !c.isEmpty { return URL(fileURLWithPath: Home.expand(c), isDirectory: true) }
        return user.appendingPathComponent(".claude", isDirectory: true)
    }
}

public struct ProcessOutput: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public init(status: Int32, stdout: String, stderr: String, timedOut: Bool) { self.status = status; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut }
}

/// Runs a command-line tool and collects what it prints. Every child gets a cleaned environment (Billing.swift).
public enum ProcessRunner {
    /// Places CLIs usually live: background jobs and Desktop start with a minimal PATH.
    static let extraPaths = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin", "~/.volta/bin",
                             "~/Library/pnpm", "~/.local/share/mise/shims", "~/.asdf/shims", "~/.local/share/fnm/aliases/default/bin"]

    /// The newest Node installed with nvm, which only shell profiles add to PATH.
    static var nvmPath: [String] {
        let root = Home.expand("~/.nvm/versions/node")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        guard let newest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else { return [] }
        return ["\(root)/\(newest)/bin"]
    }
    static var addedPaths: [String] { extraPaths.map { Home.expand($0) } + nvmPath }

    /// The `codex` inside the Codex app, wherever macOS says that app is (its file may be called ChatGPT.app).
    static func appCodex(_ apps: [URL]? = nil) -> URL? {
        let known = (LSCopyApplicationURLsForBundleIdentifier("com.openai.codex" as CFString, nil)?.takeRetainedValue() as? [URL] ?? [])
            + ["/Applications/ChatGPT.app", "/Applications/Codex.app", "~/Applications/ChatGPT.app", "~/Applications/Codex.app"].map { URL(fileURLWithPath: Home.expand($0)) }
        for app in apps ?? known {
            for inside in ["Contents/Resources/codex-cli/bin/codex", "Contents/Resources/codex"] {
                let p = app.appendingPathComponent(inside)
                var folder: ObjCBool = false
                if FileManager.default.fileExists(atPath: p.path, isDirectory: &folder), !folder.boolValue, FileManager.default.isExecutableFile(atPath: p.path) { return p }
            }
        }
        return nil
    }

    /// A program by name. For `codex`: what the owner chose, then an installed command-line tool, then the one in the app.
    public static func find(_ name: String) -> URL? {
        if name == "codex" {
            let chosen = [ProcessInfo.processInfo.environment["CROSSPOINT_CODEX"], ContinuityConfig.load().codexPath].compactMap { $0 }
            if let c = chosen.first(where: { FileManager.default.isExecutableFile(atPath: Home.expand($0)) }) { return URL(fileURLWithPath: Home.expand(c)) }
        }
        return onPath(name) ?? (name == "codex" ? appCodex() : nil)
    }

    static func onPath(_ name: String) -> URL? {
        let env = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for d in env.split(separator: ":").map(String.init) + addedPaths {
            let p = URL(fileURLWithPath: d).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p.path) { return p }
        }
        return nil
    }

    /// The environment every child gets: no billing or host-session variables, and a usable PATH.
    public static func childEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = ChildEnvironment.sanitized(ProcessInfo.processInfo.environment)
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + addedPaths.joined(separator: ":")
        for (k, v) in extra where !ChildEnvironment.isBlocked(k) { env[k] = v }
        return env
    }

    public static func run(_ executable: URL, _ args: [String], in folder: URL, timeout: Double,
                           environment extra: [String: String] = [:], stdin: Data? = nil,
                           started: (@Sendable (Int32) -> Void)? = nil) async throws -> ProcessOutput {
        let p = Process()
        p.executableURL = executable; p.arguments = args; p.currentDirectoryURL = folder
        p.environment = childEnvironment(extra)
        let input = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = stdin == nil ? FileHandle.nullDevice : input
        p.standardOutput = out; p.standardError = err
        let outBox = DataBox(), errBox = DataBox(), timedOut = DataBox()
        // Read both pipes while the process runs so a large output never blocks it.
        out.fileHandleForReading.readabilityHandler = { outBox.append($0.availableData) }
        err.fileHandleForReading.readabilityHandler = { errBox.append($0.availableData) }
        return try await withCheckedThrowingContinuation { cont in
            p.terminationHandler = { proc in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                outBox.append(out.fileHandleForReading.readDataToEndOfFile())
                errBox.append(err.fileHandleForReading.readDataToEndOfFile())
                cont.resume(returning: ProcessOutput(status: proc.terminationStatus, stdout: outBox.string, stderr: errBox.string, timedOut: !timedOut.isEmpty))
            }
            do { try p.run() } catch { cont.resume(throwing: error); return }
            started?(p.processIdentifier)
            if let stdin {
                let h = input.fileHandleForWriting
                _ = fcntl(h.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global().async { try? h.write(contentsOf: stdin); try? h.close() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { timedOut.append(Data([1])); p.terminate() }
            }
        }
    }

    /// Starts a program in its own session with no terminal, so it outlives the hook, terminal or tick that started it.
    public static func detach(_ exe: String, _ args: [String], log: URL) {
        try? Home.makePrivate(log.deletingLastPathComponent())
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&fa, 1, 2)
        let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = childEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]
        var pid: pid_t = 0
        _ = posix_spawn(&pid, exe, &fa, &attr, argv, envp)
        argv.forEach { free($0) }; envp.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr)
    }
}

private final class DataBox: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.withLock { data.append(d) } }
    var isEmpty: Bool { lock.withLock { data.isEmpty } }
    var string: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// Work that must outlive whatever started it: `crosspoint run <task>` or `return <task>` in its own session.
public enum Background {
    public static func start(_ command: String, _ task: String) {
        let exe = FileManager.default.isExecutableFile(atPath: Home.binary.path) ? Home.binary.path
            : Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0]
        ProcessRunner.detach(exe, [command, task], log: Home.logs.appendingPathComponent("\(task).log"))
    }
}

/// Proof that the process working on a task is alive: an advisory lock the kernel drops when that process ends,
/// however it ends. Unlike a heartbeat it stays correct across computer sleep.
public final class RunLock: @unchecked Sendable {
    private let fd: Int32
    private init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    static func file(_ task: String, _ name: String = "run") -> URL { Home.task(task).appendingPathComponent(name + ".lock") }

    /// Nil if another process holds it (for longer than `wait` seconds).
    public static func acquire(_ task: String, _ name: String = "run", wait: TimeInterval = 0) throws -> RunLock? {
        try Home.makePrivate(Home.task(task))
        let fd = open(file(task, name).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ContinuityError.handoff("cannot open the task lock") }
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if Date() >= deadline { close(fd); return nil }
            usleep(50_000)
        }
        return RunLock(fd)
    }
}

public enum Duration {
    /// "3d 4h", "2h 10m", "5m", "now".
    public static func short(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded(.up))
        if m <= 0 { return "now" }
        if m >= 1440 { return "\(m / 1440)d \(m % 1440 / 60)h" }
        if m >= 60 { return "\(m / 60)h \(m % 60)m" }
        return "\(m)m"
    }
}
