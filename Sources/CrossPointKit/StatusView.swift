import Foundation

/// What the owner sees: who holds the work, how full each plan is and when it resets. Reads stored values only.
public enum StatusView {
    static func window(_ label: String, _ pct: Double?, _ reset: Date?, _ now: Date) -> String? {
        guard let pct else { return nil }
        if let reset, reset <= now { return "\(label) reset" }   // the reading is older than the window
        return "\(label) \(Int(pct.rounded()))%" + (reset.map { " (\(Duration.short($0.timeIntervalSince(now))))" } ?? "")
    }

    public static func limits(_ s: LimitSnapshot?, now: Date = Date()) -> String? {
        guard let s else { return nil }
        let w = [window("5h", s.fiveHourPercent, s.fiveHourResets, now), window("week", s.sevenDayPercent, s.sevenDayResets, now)].compactMap { $0 }
        return w.isEmpty ? nil : w.joined(separator: " · ")
    }

    /// One line about a task that is not simply in Claude's hands.
    public static func activity(_ t: ContinuityTask?, now: Date = Date()) -> String? {
        guard let t else { return nil }
        let back = t.claudeResetsAt.flatMap { $0 > now ? " · Claude back in \(Duration.short($0.timeIntervalSince(now)))" : nil } ?? ""
        switch (t.owner, t.state) {
        case (.transferring, _): return "CrossPoint: moving to Codex" + back
        case (.codex, _): return "CrossPoint: Codex is working" + back
        case (.returning, _): return "CrossPoint: returning to Claude"
        case (.none, .withCodex): return "CrossPoint: the conversation is in Codex · send a message here to bring it back"
        case (.none, .codexInterrupted): return "CrossPoint: Codex was interrupted, work saved" + back
        case (.none, .codexDone): return "CrossPoint: Codex finished its turn" + (back.isEmpty ? " · send any message to continue" : back)
        case (.none, _): return "CrossPoint: Codex stopped at a safe point" + (back.isEmpty ? " · send any message to continue" : back)
        case (.claude, .parked):
            let c = t.codexResetsAt.flatMap { $0 > now ? " · Codex back in \(Duration.short($0.timeIntervalSince(now)))" : nil } ?? ""
            return "CrossPoint: both are out, work saved" + back + c
        case (.claude, .handoffFailed): return "CrossPoint: the handoff did not work · /crosspoint:status"
        default: return nil
        }
    }

    /// The owner's own status line first (unchanged), then CrossPoint's line when there is something to say.
    public static func statusLine(input: Data, config: ContinuityConfig = .load(), store: ContinuityStore?, now: Date = Date()) async -> String {
        let o = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        let cwd = o["cwd"] as? String ?? Home.user.path
        let reading = LimitSnapshot.fromStatusLine(o, at: now)
        if let reading, reading.fiveHourPercent != nil || reading.sevenDayPercent != nil { try? store?.saveSnapshot(reading) }
        let found = config.project(containing: cwd)
        var lines: [String] = []
        if let own = ownCommand(found?.root, found?.project.previousStatusLine),
           let out = try? await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", own], in: URL(fileURLWithPath: cwd), timeout: 10, stdin: input), out.status == 0 {
            lines.append(out.stdout.trimmingCharacters(in: .newlines))
        }
        let task = found.flatMap { f in (try? store?.openContinuityTask(project: f.root)) ?? nil }
        if let a = activity(task, now: now) { lines.append(a) }
        else if lines.isEmpty || lines[0].isEmpty { lines = ["Claude" + (limits(reading, now: now).map { " · " + $0 } ?? "")] }
        if found != nil, let v = UpdateCheck.available(config: config) { lines.append("CrossPoint \(v) is available: /crosspoint:status") }
        return lines.joined(separator: "\n")
    }

    /// The status line Claude Code would run without CrossPoint: the project's local one, then shared, then the owner's.
    static func ownCommand(_ root: String?, _ previous: String?) -> String? {
        func command(_ v: Any?) -> String? {
            guard let c = (v as? [String: Any])?["command"] as? String, !c.isEmpty, !ContinuityInstaller.isOurs(c) else { return nil }
            return c
        }
        if let previous, let c = command(try? JSONSerialization.jsonObject(with: Data(previous.utf8))) { return c }
        var files = [Home.claude.appendingPathComponent("settings.json")]
        if let root { files.insert(URL(fileURLWithPath: root).appendingPathComponent(".claude/settings.json"), at: 0) }
        for f in files { if let c = command((try? ContinuityInstaller.read(f))?["statusLine"]) { return c } }
        return nil
    }

    /// `/crosspoint:status`.
    public static func report(config: ContinuityConfig, store: ContinuityStore, cwd: String, now: Date = Date()) -> String {
        var l: [String] = []
        func line(_ p: AIProvider) -> String {
            let s = (try? store.latestSnapshot(p, maxAge: 6 * 3600, now: now)) ?? nil
            guard let s, let text = limits(s, now: now) else { return "\(p.displayName) plan: no reading yet" }
            let age = now.timeIntervalSince(s.at)
            return "\(p.displayName) plan: \(text)" + (age > 300 ? " · read \(Duration.short(age)) ago" : "")
        }
        let found = config.project(containing: cwd)
        if let found {
            let t = (try? store.openContinuityTask(project: found.root)) ?? nil
            let holder = t.map { [.codex: "Codex", .transferring: "moving from Claude to Codex", .returning: "moving from Codex to Claude", .none: "nobody (waiting for Claude)"][$0.owner] ?? "Claude" } ?? "Claude"
            l.append("\(URL(fileURLWithPath: found.root).lastPathComponent): held by \(t?.state == .withCodex && t?.owner == ContinuityOwner.none ? "Codex, which is waiting for you there" : holder)")
            if let a = activity(t, now: now) { l.append(a.replacingOccurrences(of: "CrossPoint: ", with: "  ")) }
            if let t, t.owner != .claude || t.state != .active {
                if t.limitKind != nil { l.append("  Why it moved: \(LimitVerdict.Kind.label(t.limitKind))\(t.simulated ? " (SIMULATED)" : "")") }
                if t.state == .handoffFailed, let e = ((try? store.continuityEvents(t.id)) ?? []).last(where: { $0.kind == "handoff.failed" }) { l.append("  \(e.data ?? "")") }
            }
            if let t, let th = t.codexThread { l.append("  Codex thread: codex://threads/\(th)\n  In a terminal: codex resume \(th)") }
            if let t, t.state == .active, t.owner == .claude, let e = ((try? store.continuityEvents(t.id)) ?? []).last, e.kind == "handoff.skipped" { l.append("  Not handed over: \(e.data ?? "")") }
        } else { l.append("This folder is not set up for CrossPoint. Type /crosspoint:setup to start.") }
        l += [line(.claude), line(.codex)]
        if let p = found?.project {
            l.append("Settings: automatic fallback \(p.autoFallback && p.mayShareWithCodex ? "on" : "off") · share with Codex \(p.mayShareWithCodex ? "yes" : "no") · prefer \(p.preferred.displayName) · return: \(p.effectiveReturn.rawValue)"
                     + (p.fullAccessInApp ? " · full access in the Codex app allowed" : "") + (p.claudeModel.map { " · Claude model \($0)" } ?? "") + (p.codexModel.map { " · Codex model \($0)" } ?? ""))
        }
        let others = ((try? store.continuityTasks(limit: 50, includeClosed: false)) ?? []).filter { $0.project != found?.root && $0.owner != .claude }
        if !others.isEmpty { l.append("Elsewhere:"); l += others.map { "  \($0.folder.lastPathComponent): \((activity($0, now: now) ?? "").replacingOccurrences(of: "CrossPoint: ", with: ""))" } }
        return l.joined(separator: "\n")
    }
}
