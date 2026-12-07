import Foundation

/// The process doing a task's work (Codex's app-server or a resumed Claude), recorded so that a leftover one can be
/// stopped if CrossPoint itself was killed. A pid alone can be reused after a restart, so its start time is kept too.
struct WorkerProcess: Codable, Equatable {
    var pid: Int32
    var started: Double

    init?(pid: Int32) {
        guard pid > 1, let s = Self.startTime(pid) else { return nil }
        self.pid = pid; started = s
    }

    static func file(_ task: String) -> URL { Home.task(task).appendingPathComponent("worker.json") }
    func save(_ task: String) { try? JSONEncoder().encode(self).write(to: Self.file(task)) }
    static func clear(_ task: String) { try? FileManager.default.removeItem(at: file(task)) }

    static func startTime(_ pid: Int32) -> Double? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid], info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_stat != SZOMB else { return nil }
        return Double(info.kp_proc.p_starttime.tv_sec) + Double(info.kp_proc.p_starttime.tv_usec) / 1e6
    }

    static func children(_ pid: Int32) -> [Int32] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var all = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, 3, &all, &size, nil, 0) == 0 else { return [] }
        let procs = all.prefix(size / MemoryLayout<kinfo_proc>.stride)
        func below(_ p: Int32) -> [Int32] { procs.filter { $0.kp_eproc.e_ppid == p && $0.kp_proc.p_pid > 1 }.flatMap { below($0.kp_proc.p_pid) + [$0.kp_proc.p_pid] } }
        return below(pid)
    }

    /// Stops a task's leftover worker and everything it started. True when nothing of it is running afterwards.
    @discardableResult
    static func stopLeftover(_ task: String) -> Bool {
        defer { clear(task) }
        guard let d = try? Data(contentsOf: file(task)), let w = try? JSONDecoder().decode(WorkerProcess.self, from: d),
              startTime(w.pid) == w.started else { return true }
        let tree = (children(w.pid) + [w.pid]).compactMap { WorkerProcess(pid: $0) }
        func alive() -> [WorkerProcess] { tree.filter { startTime($0.pid) == $0.started } }
        for p in tree { kill(p.pid, SIGTERM) }
        for i in 0..<60 {
            if alive().isEmpty { return true }
            if i == 30 { for p in alive() { kill(p.pid, SIGKILL) } }
            usleep(100_000)
        }
        return alive().isEmpty
    }
}

/// What the owner is told when work moves. A plain macOS notification; tests replace it.
public enum Notifier {
    public typealias Send = @Sendable (String, String) -> Void
    public static let mac: Send = { title, body in
        if ProcessInfo.processInfo.environment["CROSSPOINT_NO_NOTIFICATIONS"] == "1" { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Passed as arguments, never as script text, so nothing in a project name can be executed.
        p.arguments = ["-e", "on run a", "-e", "display notification (item 2 of a) with title (item 1 of a)", "-e", "end run", title, body]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
    }
}
