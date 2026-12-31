import Foundation

/// The plugin's hooks and the status line (`crosspoint hook <event>`). Reads Claude Code's JSON on stdin and
/// returns what to print. It must be fast and must never break a session: any error means "do nothing", and a folder
/// that is not set up costs one small file read.
public struct ContinuityHooks: Sendable {
    /// Opened only for a folder that is set up.
    public var openStore: @Sendable () throws -> ContinuityStore
    public var config: ContinuityConfig
    /// Starts the background handoff; tests replace it.
    public var startHandoff: @Sendable (String) -> Void = { Background.start("run", $0) }
    /// Reads what is new in the Codex thread (no model call); tests replace how Codex is started.
    public var runner: @Sendable (ContinuityStore, ContinuityConfig) -> ContinuityRunner = { ContinuityRunner(store: $0, config: $1) }
    public var now: @Sendable () -> Date = { Date() }
    /// How long a prompt waits for Codex to reach its safe point before it is turned away.
    public var returnWaitSeconds: TimeInterval = 25

    /// How often a waiting conversation looks, and how long after the reported reset Claude is tried.
    public var waitPollSeconds: TimeInterval = 3
    public var wakeMargin: TimeInterval = 15

    public init(config: ContinuityConfig = .load(), openStore: @escaping @Sendable () throws -> ContinuityStore = { try ContinuityStore() }) {
        self.openStore = openStore; self.config = config
    }

    /// Tools that only read. The plugin's matcher skips them, so they cost nothing; this list is the safety net.
    static let readOnlyTools: Set<String> = ["Read", "Glob", "Grep", "LS", "NotebookRead", "WebFetch", "WebSearch", "TodoWrite",
                                             "ToolSearch", "AskUserQuestion", "ExitPlanMode", "BashOutput", "TaskOutput"]

    public func handle(_ event: String, input: Data) async -> String? {
        let o = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        if event == "command" { return await command(o) }
        guard let cwd = o["cwd"] as? String, let (root, project) = config.project(containing: cwd), let store = try? openStore() else { return nil }
        switch event {
        case "stop-failure": stopFailure(o, root, project, store); return nil
        case "pre-tool-use": return await preToolUse(o, root, store)
        case "user-prompt-submit", "session-start": return await claudeReturning(o, event, root, project, store)
        default: return nil
        }
    }

    // MARK: /crosspoint:… commands

    /// Runs a typed `/crosspoint:…` command here and shows its output. The prompt never reaches a model, so the
    /// commands cost nothing and work while Claude is at its limit.
    func command(_ o: [String: Any]) async -> String? {
        guard let name = o["command_name"] as? String, name.hasPrefix("crosspoint:") else { return nil }
        let raw = o["command_args"] as? String ?? ""
        let (text, _) = await Commands.run(String(name.dropFirst("crosspoint:".count)), Commands.words(raw), .init(cwd: o["cwd"] as? String ?? Home.user.path, session: o["session_id"] as? String,
                                           transcript: o["transcript_path"] as? String, permissionMode: o["permission_mode"] as? String, fromClaudeCode: true, raw: raw))
        return json(["decision": "block", "reason": text, "hookSpecificOutput": ["hookEventName": "UserPromptExpansion", "suppressOriginalPrompt": true]])
    }

    // MARK: Claude stopped

    func stopFailure(_ o: [String: Any], _ root: String, _ project: ContinuityProject, _ store: ContinuityStore) {
        let session = o["session_id"] as? String, simulated = (o["crosspoint_simulated"] as? Bool) == true
        var snap = (try? store.latestSnapshot(now: now())) ?? nil
        if simulated, let s = o["crosspoint_simulated_snapshot"] as? [String: Any] {
            snap = LimitSnapshot.fromStatusLine(s.merging(["session_id": session ?? "sim"]) { a, _ in a }, at: now())
        }
        let error = o["error"] as? String ?? "unknown"
        let details = [o["error_details"] as? String, o["last_assistant_message"] as? String].compactMap { $0 }.joined(separator: " ")
        var notice: ClaudeLimitNotice?
        if error == "rate_limit" && !simulated {
            notice = ClaudeLimitNotice.fromMessage(details, now: now())
            // The exact record is better than the minute in the message; it may be written a moment after this hook starts.
            for _ in 0..<(notice == nil ? 10 : 3) {
                if let n = (o["transcript_path"] as? String).flatMap({ ClaudeLimitNotice.fromTranscript($0, now: now()) }) { notice = n; break }
                usleep(50_000)
            }
        }
        let v = LimitVerdict.classify(error: error, details: details, snapshot: snap, notice: notice, now: now())
        let open = (try? store.openContinuityTask(project: root)) ?? nil
        var t: ContinuityTask
        if let open, open.claudeSession == session { t = open }
        else {
            if let open, open.owner != .claude {   // someone else's task is moving in this folder: never a second writer
                try? store.log(open.id, "handoff.skipped", ["why": "another Claude session in this folder also stopped", "error": error]); return
            }
            guard v.isUsageLimit else { return }
            if let open, (try? store.closeIfClaude(open.id)) != true { return }
            t = ContinuityTask(id: ContinuityTask.newId(), project: root, claudeSession: session, claudeTranscript: o["transcript_path"] as? String,
                               claudePermissionMode: o["permission_mode"] as? String, owner: .claude, state: .active, simulated: simulated, created: now(), updated: now())
            if project.codexChat == "continue" { t.codexThread = (try? store.lastCodexThread(project: root)) ?? nil }
            do { try store.insert(t) } catch { return }
        }
        try? store.log(t.id, "claude.stop_failure", ["error": error, "kind": v.kind.rawValue, "confirmed": v.confirmed, "why": v.why,
                                                     "resetsAt": v.resetsAt?.timeIntervalSince1970 ?? NSNull(), "simulated": simulated])
        guard v.isUsageLimit else { return }
        _ = try? store.execute("UPDATE continuity_tasks SET simulated=? WHERE id=?", [simulated ? 1 : 0, t.id])   // the same task may meet a rehearsal and later a real limit
        t.permissionUpdate(o["permission_mode"] as? String, store)
        try? store.setLimit(t.id, kind: v.kind.rawValue, confirmed: v.confirmed, resetsAt: v.resetsAt)
        let blocked: String? = t.owner != .claude ? "Claude does not hold the task"
            : !project.autoFallback ? "automatic fallback is off for this project"
            : !project.mayShareWithCodex ? "no consent to share this project with Codex"
            : !(v.confirmed || project.handoffOnUnconfirmedLimit) ? "limit not confirmed (\(v.why))" : nil
        if let blocked { try? store.log(t.id, "handoff.skipped", ["why": blocked]) } else { startHandoff(t.id) }
    }

    // MARK: waking the open conversation

    /// Waits next to an open conversation that stopped at a limit. When Claude is back and the work is free, the returned
    /// text wakes the conversation (Claude Code's `asyncRewake`), and the prompt hook adds what Codex did. Nil: nothing to do.
    /// It ends with the conversation; the background job then notifies the owner instead.
    func waitForReturn(input: Data) async -> String? {
        let o = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:], began = now()
        guard let cwd = o["cwd"] as? String, let session = o["session_id"] as? String, config.project(containing: cwd) != nil, let store = try? openStore(),
              !["sdk-cli", "sdk-ts", "sdk-py"].contains(ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"] ?? "") else { return nil }   // those are resumed
        // The hook that records the limit runs at the same time as this one.
        var found: ContinuityTask?
        for _ in 0..<60 {
            if let root = config.project(containing: cwd)?.root, let t = (try? store.openContinuityTask(project: root)) ?? nil, t.claudeSession == session, t.claudeResetsAt != nil,
               let e = ((try? store.continuityEvents(t.id)) ?? []).last(where: { $0.kind == "claude.stop_failure" }), e.at > began.addingTimeInterval(-20) { found = t; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let id = found?.id, let lock = (try? RunLock.acquire(id, "wait", wait: 10)) ?? nil else { return nil }
        defer { withExtendedLifetime(lock) {} }
        while true {
            guard let t = (try? store.continuityTask(id)) ?? nil, t.state != .closed, t.claudeSession == session,
                  let project = ContinuityConfig.project(for: t.project, or: config), project.autoFallback else { return nil }
            // The owner was here first, or Claude Code went on by itself.
            if t.owner == .claude, ((try? store.count(id, "claude.context_injected", since: "claude.stop_failure")) ?? 0) > 0 { return nil }
            let free = t.owner == .none && !t.deliveredToClaude && [.codexDone, .codexStopped, .codexInterrupted].contains(t.state)
            let stuck = t.owner == .claude && [.parked, .handoffFailed].contains(t.state)   // Codex could not take it, or is out too
            if let back = t.claudeResetsAt, now() >= back.addingTimeInterval(wakeMargin), project.effectiveReturn != .manual, t.limitKind != "manual", free || stuck {
                // A limit that is reported again and again must not become a loop.
                let recent = ((try? store.continuityEvents(id)) ?? []).filter { $0.kind == "claude.woken" && now().timeIntervalSince($0.at) < 3600 }.count
                guard recent < 4 else { try? store.log(id, "wake.skipped", ["why": "woken \(recent) times within an hour"]); return nil }
                if stuck { try? store.setState(id, .active) }
                try? store.log(id, "claude.woken", ["after": t.state.rawValue])
                runner(store, config).notify("CrossPoint: Claude is continuing \(t.folder.lastPathComponent)", "Its limit has reset. It goes on in the same conversation.")
                return "[CrossPoint] Your usage limit has reset. " + (free ? "Codex worked on this task in the meantime; what it did is in the note that comes with this message. " : "")
                    + "Continue the owner's task from where it stands: check the files first, do only what is still missing, and do not repeat finished work. The owner may be away. If everything is done, say so in a short report."
            }
            try? await Task.sleep(for: .seconds(waitPollSeconds))
        }
    }

    // MARK: one writer

    func preToolUse(_ o: [String: Any], _ root: String, _ store: ContinuityStore) async -> String? {
        guard let t = try? store.openContinuityTask(project: root), t.owner != .claude else { return nil }
        if ProcessInfo.processInfo.environment["CROSSPOINT_RETURN"] == "1" { return nil }   // CrossPoint's own resume
        if Self.readOnlyTools.contains(o["tool_name"] as? String ?? "") { return nil }
        func deny(_ why: String) -> String? {
            json(["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": why]])
        }
        let original = o["session_id"] as? String == t.claudeSession
        if t.owner == .none {
            // Claude carried on by itself without a prompt hook: it must read what Codex did before its first change.
            guard original else { return nil }
            switch await take(t, "pre-tool-use", store) {
            case .summary(let s): return deny("Nothing is wrong. Read this first, then continue:\n\n" + s)
            case .busy: return deny("CrossPoint: Codex is still working on its turn in this project. Do not change files now. Tell the user to wait for it, stop it in Codex, or type /crosspoint:switch claude --now.")
            case .nothing: return nil
            }
        }
        if original, t.owner == .codex, t.claudeResetsAt.map({ now() >= $0 }) ?? false { try? store.requestReturn(t.id) }
        return deny("CrossPoint: \(t.owner == .returning ? "another Claude process" : "Codex") is working in this project (task \(t.id)). You can read files, but changes wait until it hands back. Tell the user; they can type /crosspoint:switch claude.")
    }

    enum Taken { case summary(String), busy, nothing }

    /// Hands everything that happened in Codex over exactly once, together with the folder. Codex's thread is read at
    /// this moment, so it includes what the owner told Codex directly.
    func take(_ t: ContinuityTask, _ via: String, _ store: ContinuityStore) async -> Taken {
        guard t.owner == .none else { return .nothing }
        let news = await runner(store, config).catchUp(t)
        if news?.busy ?? runner(store, config).possiblyActive(t), !overridden(t, store) { return .busy }
        guard let summary = news?.summary ?? t.codexSummary, (try? store.transfer(t.id, from: .none, to: .claude)) == true else { return .nothing }
        if let p = news?.progress { try? store.setSeen(t.id, mark: p.lastTurn, path: p.path, seen: CodexProgress.modified(p.path)) }
        try? store.setDelivered(t.id, true); try? store.setState(t.id, .active)
        try? store.log(t.id, "claude.context_injected", ["via": via, "ownerMessages": news?.progress.ownerMessages.count ?? 0, "threadRead": news != nil])
        return .summary(summary)
    }

    /// The owner said "take it anyway" (`switch claude --now`) since the last delivery.
    func overridden(_ t: ContinuityTask, _ store: ContinuityStore) -> Bool { ((try? store.count(t.id, "switch.now", since: "claude.context_injected")) ?? 0) > 0 }

    /// Claude has the task, but the owner went on in the Codex thread afterwards. Costs one file-time look when nothing changed.
    func late(_ t: ContinuityTask, _ store: ContinuityStore) async -> Taken {
        guard t.codexThread != nil, let seen = t.codexSeen, let m = CodexProgress.modified(t.codexPath), m.timeIntervalSince(seen) > 1,
              let news = await runner(store, config).catchUp(t) else { return .nothing }
        if news.busy, !overridden(t, store) { return .busy }
        try? store.setSeen(t.id, mark: news.progress.lastTurn, path: news.progress.path, seen: CodexProgress.modified(news.progress.path))
        guard !news.progress.entries.isEmpty else { return .nothing }
        try? store.log(t.id, "claude.context_injected", ["via": "late", "ownerMessages": news.progress.ownerMessages.count])
        return .summary(news.summary)
    }

    // MARK: Claude is used again

    func claudeReturning(_ o: [String: Any], _ event: String, _ root: String, _ project: ContinuityProject, _ store: ContinuityStore) async -> String? {
        if event == "session-start" { ContinuityInstaller.refreshBinary() }
        guard var t = (try? store.openContinuityTask(project: root)) ?? nil,
              ProcessInfo.processInfo.environment["CROSSPOINT_RETURN"] != "1" else { return nil }
        let typed = event == "user-prompt-submit"
        if typed, (o["prompt"] as? String)?.hasPrefix("/crosspoint:") == true { return nil }
        func context(_ text: String, shown: String? = nil) -> String? {
            var r: [String: Any] = ["hookSpecificOutput": ["hookEventName": typed ? "UserPromptSubmit" : "SessionStart", "additionalContext": text]]
            if let shown { r["systemMessage"] = shown }
            return json(r)
        }
        func wait(_ text: String) -> String? { typed ? json(["decision": "block", "reason": text]) : context(text + " Do not change files yet.", shown: text) }
        let folder = t.folder.lastPathComponent
        let busy = "CrossPoint: Codex is still working on its turn in \(folder), or CrossPoint cannot check that it has stopped. Wait for it to finish or stop it in Codex, then send your message again. To continue here anyway, type /crosspoint:switch claude --now first."
        if t.owner == .claude {
            guard typed, o["session_id"] as? String == t.claudeSession else { return nil }
            switch await late(t, store) {
            case .summary(let s): return context(s, shown: "CrossPoint: Claude also has what you did in Codex since then.")
            case .busy: return wait(busy)
            case .nothing: return nil
            }
        }
        guard o["session_id"] as? String == t.claudeSession else {
            return context(t.owner == .none ? "CrossPoint: Codex recently worked on this project for another Claude session. Its notes: \(Home.task(t.id).path)/handoff-to-claude.md"
                                            : "CrossPoint: Codex is working in this project for another Claude session. Files can be read but not changed until it hands back.")
        }
        if t.owner != .none {
            let left = t.claudeResetsAt.map { $0.timeIntervalSince(now()) } ?? 0
            if left > 0 || t.limitKind == "manual" || project.effectiveReturn == .manual || project.effectiveReturn == .finish {
                return wait("CrossPoint: Codex is working on \(folder)\(left > 0 ? ". Claude is due back in \(Duration.short(left))" : ""). To take it back now, type /crosspoint:switch claude. To see progress, type /crosspoint:status.")
            }
            if !t.returnRequested { try? store.requestReturn(t.id); try? store.log(t.id, "return.requested", ["via": event]) }
            let deadline = Date().addingTimeInterval(returnWaitSeconds)
            while t.owner != .none, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
                t = ((try? store.continuityTask(t.id)) ?? nil) ?? t
            }
            if t.owner != .none { return wait("CrossPoint: Codex is finishing its current step so it can hand \(folder) back. Send your message again in a minute.") }
        }
        switch await take(t, event, store) {
        case .summary(let s): return context(s, shown: "CrossPoint: Claude has \(folder) back, with everything from Codex.")
        case .busy: return wait(busy)
        case .nothing: return nil
        }
    }

    func json(_ o: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) }
    }
}

extension ContinuityTask {
    public static func newId() -> String { "cp-" + UUID().uuidString.prefix(8).lowercased() }

    /// The session's permission mode can change between two limits; the newest one counts.
    mutating func permissionUpdate(_ mode: String?, _ store: ContinuityStore) {
        guard let mode, mode != claudePermissionMode else { return }
        claudePermissionMode = mode
        _ = try? store.execute("UPDATE continuity_tasks SET claude_permission_mode=? WHERE id=?", [mode, id])
    }
}
