import Foundation

/// Setup and removal. What CrossPoint adds outside the plugin itself: its own folder (`~/.crosspoint`), one
/// background job, and for each project a status line in `.claude/settings.local.json`. Nothing global in Claude's
/// or Codex's settings is changed.
public enum ContinuityInstaller {
    /// Marks the status-line command as CrossPoint's, so removal touches nothing else.
    static func isOurs(_ command: String) -> Bool { (command.contains("crosspoint") || command.contains("vortex-continuity")) && command.hasSuffix(" statusline") }

    static func localSettings(_ root: String) -> URL { URL(fileURLWithPath: root).appendingPathComponent(".claude/settings.local.json") }

    static func read(_ url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let d = try Data(contentsOf: url)
        if d.isEmpty { return [:] }
        guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw ContinuityError.notAllowed("\(url.path) is not valid JSON; fix it first") }
        return o
    }

    static func write(_ o: [String: Any], _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: url, options: .atomic)
    }

    /// Adds CrossPoint's status line to one project's local settings. Returns the value that was there (JSON), if any.
    @discardableResult
    public static func installStatusLine(root: String, binary: String = Home.binary.path) throws -> String? {
        let url = localSettings(root)
        var s = try read(url), previous: String?
        var ours: [String: Any] = ["type": "command", "command": "\"\(binary)\" statusline"]
        let old = s["statusLine"] as? [String: Any]
        if let old, isOurs(old["command"] as? String ?? "") {   // running setup again: only the path can have changed
            s["statusLine"] = old.merging(ours) { _, new in new }
            try write(s, url); return nil
        }
        if let old {
            previous = String(decoding: try JSONSerialization.data(withJSONObject: old, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        // Keep how the owner's own line is drawn and refreshed; without one, refresh once a minute for the countdowns.
        let own = previous != nil ? old : StatusView.ownCommand(root, nil).flatMap { _ in
            [URL(fileURLWithPath: root).appendingPathComponent(".claude/settings.json"), Home.claude.appendingPathComponent("settings.json")]
                .lazy.compactMap { (try? read($0))?["statusLine"] as? [String: Any] }.first }
        for (k, v) in own ?? ["refreshInterval": 60] where ours[k] == nil { ours[k] = v }
        s["statusLine"] = ours
        try write(s, url)
        return previous
    }

    /// Removes only what CrossPoint added and puts back what was there.
    public static func removeStatusLine(root: String, previous: String?) throws {
        let url = localSettings(root)
        var s = try read(url)
        guard let c = (s["statusLine"] as? [String: Any])?["command"] as? String, isOurs(c) else { return }
        s["statusLine"] = previous.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        if s.isEmpty {
            try FileManager.default.removeItem(at: url)
            rmdir(url.deletingLastPathComponent().path)   // only succeeds if the folder is empty
        } else { try write(s, url) }
    }

    /// Makes sure the local settings file cannot be committed by accident.
    static let excludeLine = ".claude/settings.local.json"
    public static func ensureNotCommitted(root: String) async {
        let dir = URL(fileURLWithPath: root)
        guard let o = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/git"), ["check-ignore", "-q", excludeLine], in: dir, timeout: 20), o.status == 1,
              let p = try? await WorkspaceSnapshot.git(["rev-parse", "--git-path", "info/exclude"], dir) else { return }
        let f = URL(fileURLWithPath: p, relativeTo: dir)
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        try? (old + (old.hasSuffix("\n") || old.isEmpty ? "" : "\n") + excludeLine + "\n").write(to: f, atomically: true, encoding: .utf8)
    }

    // MARK: the program

    static var versionFile: URL { Home.bin.appendingPathComponent("version") }
    public static var runningBinary: URL? { Bundle.main.executableURL?.resolvingSymlinksInPath() }

    /// Copies the program out of the plugin's versioned folder, so the background job and status line have a fixed path.
    @discardableResult
    public static func installBinary(from current: URL? = runningBinary) throws -> URL {
        guard let current else { throw ContinuityError.notAllowed("cannot find my own program file") }
        if current.path == Home.binary.resolvingSymlinksInPath().path { return Home.binary }
        try Home.makePrivate(Home.url); try Home.makePrivate(Home.bin)
        let tmp = Home.bin.appendingPathComponent("new-\(getpid())")
        try? FileManager.default.removeItem(at: tmp)
        try FileManager.default.copyItem(at: current, to: tmp)
        guard chmod(tmp.path, 0o755) == 0, rename(tmp.path, Home.binary.path) == 0 else { throw ContinuityError.notAllowed("cannot write \(Home.binary.path)") }
        try CrossPointVersion.current.write(to: versionFile, atomically: true, encoding: .utf8)
        return Home.binary
    }

    /// After a plugin update, the fixed copy follows at the next session start.
    public static func refreshBinary() {
        guard FileManager.default.fileExists(atPath: Home.binary.path), (try? String(contentsOf: versionFile, encoding: .utf8)) != CrossPointVersion.current else { return }
        _ = try? installBinary()
    }

    /// `crosspoint` in the terminal: a link in ~/.local/bin, only if that folder exists and the name is free.
    static var commandLink: URL { Home.user.appendingPathComponent(".local/bin/crosspoint") }
    static func linkCommand() {
        let fm = FileManager.default
        guard Home.url.path == Home.standard.path, fm.fileExists(atPath: commandLink.deletingLastPathComponent().path), (try? fm.attributesOfItem(atPath: commandLink.path)) == nil else { return }
        try? fm.createSymbolicLink(at: commandLink, withDestinationURL: Home.binary)
    }
    static func unlinkCommand() {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: commandLink.path)) == Home.binary.path { unlink(commandLink.path) }
    }

    // MARK: from Vortex, the earlier name

    /// Moves an installation made under the earlier name: records, settings, consent, status lines, snapshots and the
    /// background job. Nil when there is none. Refuses while work is running; does nothing if CrossPoint has records already.
    public static func migrate(from given: URL? = nil, label: String = "dev.vortex.continuity") async throws -> String? {
        let fm = FileManager.default
        // A trial home never touches the real installation.
        guard let old = given ?? (Home.url.path == Home.standard.path ? Home.user.appendingPathComponent(".vortex/continuity") : nil) else { return nil }
        guard fm.fileExists(atPath: old.appendingPathComponent("config.json").path) || fm.fileExists(atPath: old.appendingPathComponent("continuity.db").path) else { return nil }
        guard !fm.fileExists(atPath: Home.config.path), !fm.fileExists(atPath: Home.database.path) else { return nil }
        for task in (try? fm.contentsOfDirectory(at: old.appendingPathComponent("tasks"), includingPropertiesForKeys: nil)) ?? [] {
            let fd = open(task.appendingPathComponent("run.lock").path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ContinuityError.notAllowed("Vortex, the earlier version, is working on something. Wait until it has finished, then run setup again") }
        }
        if given == nil { await launchctl(["bootout", "gui/\(getuid())/\(label)"]) }
        if given == nil { try? fm.removeItem(at: Home.user.appendingPathComponent("Library/LaunchAgents/\(label).plist")) }
        try Home.makePrivate(Home.url)
        // Settings last: if this is interrupted, running it again continues where it stopped.
        for f in ["continuity.db-wal", "continuity.db-shm", "tasks", "logs"] where fm.fileExists(atPath: old.appendingPathComponent(f).path) {
            let to = Home.url.appendingPathComponent(f.replacingOccurrences(of: "continuity.db", with: "crosspoint.db"))
            if !fm.fileExists(atPath: to.path) { try fm.moveItem(at: old.appendingPathComponent(f), to: to) }
        }
        if fm.fileExists(atPath: old.appendingPathComponent("continuity.db").path) { try fm.moveItem(at: old.appendingPathComponent("continuity.db"), to: Home.database) }
        if fm.fileExists(atPath: old.appendingPathComponent("config.json").path) { try fm.moveItem(at: old.appendingPathComponent("config.json"), to: Home.config) }
        try installBinary()
        let c = ContinuityConfig.load()
        for p in c.projects {
            if p.statusLine { _ = try? installStatusLine(root: p.path) }
            let dir = URL(fileURLWithPath: p.path)
            for line in ((try? await WorkspaceSnapshot.git(["for-each-ref", "--format=%(objectname) %(refname)", "refs/vortex"], dir)) ?? "").split(separator: "\n") {
                let w = line.split(separator: " ").map(String.init)
                guard w.count == 2, (try? await WorkspaceSnapshot.git(["update-ref", w[1].replacingOccurrences(of: "refs/vortex", with: "refs/crosspoint"), w[0]], dir)) != nil else { continue }
                _ = try? await WorkspaceSnapshot.git(["update-ref", "-d", w[1]], dir)
            }
        }
        try? fm.removeItem(at: old)
        rmdir(old.deletingLastPathComponent().path)   // only if nothing else is in it
        if given == nil, !c.projects.isEmpty { linkCommand(); try await installAgent() }
        return "Moved your Vortex installation to CrossPoint: \(c.projects.count) project\(c.projects.count == 1 ? "" : "s"), with the same settings and sharing choices. If the old plugin is still there, remove it: claude plugin uninstall vortex@vortex"
    }

    // MARK: the background job

    /// A non-standard home (tests, sandboxes) gets its own job, so it can never touch the real one.
    /// The path is used as written: a "standardized" one changes once the folder is deleted.
    public static var agentLabel: String {
        Home.isStandard ? "io.github.bgowda14.crosspoint" : "io.github.bgowda14.crosspoint." + Home.url.path.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) }.description
    }
    public static var agentPlist: URL { Home.user.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist") }

    static func plist() throws -> Data {
        // Only folder choices travel: which settings folder each tool uses, and where CrossPoint keeps its own.
        // HOME is explicit because launchd would otherwise use the account's, whatever home this was set up in.
        let env = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "CROSSPOINT_HOME", "CROSSPOINT_NO_NOTIFICATIONS", "PATH"].reduce(into: ["HOME": Home.user.path]) { $0[$1] = ProcessInfo.processInfo.environment[$1] }
        let log = Home.logs.appendingPathComponent("service.log").path
        return try PropertyListSerialization.data(fromPropertyList: [
            "Label": agentLabel, "ProgramArguments": [Home.binary.path, "tick"], "StartInterval": 60, "RunAtLoad": true, "ProcessType": "Background",
            "EnvironmentVariables": env, "StandardOutPath": log, "StandardErrorPath": log] as [String: Any], format: .xml, options: 0)
    }

    @discardableResult
    static func launchctl(_ args: [String]) async -> ProcessOutput? {
        try? await ProcessRunner.run(URL(fileURLWithPath: "/bin/launchctl"), args, in: URL(fileURLWithPath: "/"), timeout: 20)
    }

    public static func installAgent() async throws {
        try FileManager.default.createDirectory(at: agentPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Home.makePrivate(Home.logs)
        let new = try plist()
        if (try? Data(contentsOf: agentPlist)) == new, await agentLoaded() { return }
        try new.write(to: agentPlist, options: .atomic)
        let domain = "gui/\(getuid())"
        await launchctl(["bootout", "\(domain)/\(agentLabel)"])
        for i in 0..<5 {   // bootout finishes a moment after it returns
            if await launchctl(["bootstrap", domain, agentPlist.path])?.status == 0 { return }
            try? await Task.sleep(for: .milliseconds(200 * (i + 1)))
        }
        throw ContinuityError.notAllowed("macOS did not accept the background job (\(agentPlist.path))")
    }

    public static func agentLoaded() async -> Bool { await launchctl(["print", "gui/\(getuid())/\(agentLabel)"])?.status == 0 }

    // MARK: removal

    /// Removes everything outside the plugin. `purge` also deletes records and the snapshots kept in each project's Git.
    /// The job is stopped last: this may be running inside it.
    public static func uninstall(purge: Bool) async -> [String] {
        var did: [String] = []
        let label = agentLabel, plist = agentPlist
        var c = ContinuityConfig.load()
        for p in c.projects {
            do { try removeStatusLine(root: p.path, previous: p.previousStatusLine); did.append("Settings in \(p.path) are back as they were") }
            catch { did.append("Could not restore \(p.path): \(error.localizedDescription)") }
            if purge { await removeSnapshots(p.path) }
        }
        c.projects = []; try? c.save()
        unlinkCommand()
        try? FileManager.default.removeItem(at: Home.bin)
        if purge {
            try? FileManager.default.removeItem(at: Home.url)
            did.append("Deleted CrossPoint's records, copies of attachments and project snapshots")
        } else { did.append("Kept the records in \(Home.url.path) (add --purge to delete them)") }
        try? FileManager.default.removeItem(at: plist)
        did.append("Removed the background job")
        await launchctl(["bootout", "gui/\(getuid())/\(label)"])
        return did
    }

    static func removeSnapshots(_ root: String) async {
        let dir = URL(fileURLWithPath: root)
        for ref in ((try? await WorkspaceSnapshot.git(["for-each-ref", "--format=%(refname)", "refs/crosspoint"], dir)) ?? "").split(separator: "\n") {
            _ = try? await WorkspaceSnapshot.git(["update-ref", "-d", String(ref)], dir)
        }
    }

    /// Whether Claude Code still lists the plugin. Nil when that cannot be told (never act on nil).
    public static func pluginInstalled() -> Bool? {
        guard let o = try? read(Home.claude.appendingPathComponent("plugins/installed_plugins.json")), let p = o["plugins"] as? [String: Any] else { return nil }
        return p.keys.contains { $0.hasPrefix("crosspoint@") }
    }

    static var seenFile: URL { Home.url.appendingPathComponent("plugin-seen") }

    /// Uninstalling the plugin in Claude Code gives it no chance to clean up, so the background job notices and
    /// removes itself. Only after it has once seen the plugin installed, and only on the second look.
    public static func removeSelfIfPluginGone() async -> Bool {
        let fm = FileManager.default
        switch pluginInstalled() {
        case true?:
            if (try? String(contentsOf: seenFile, encoding: .utf8)) != "yes" { try? "yes".write(to: seenFile, atomically: true, encoding: .utf8) }
            return false
        case false? where fm.fileExists(atPath: seenFile.path):
            if (try? String(contentsOf: seenFile, encoding: .utf8)) == "yes" { try? "gone".write(to: seenFile, atomically: true, encoding: .utf8); return false }
            try? fm.removeItem(at: seenFile)
            for l in await uninstall(purge: false) { print(l) }
            return true
        default: return false
        }
    }
}
