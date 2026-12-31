import Foundation

/// Moves one task Claude Code → Codex and back, using only supported mechanisms:
/// Codex's own session importer (`externalAgentConfig/import`), `thread/resume`, `turn/start|steer|interrupt`,
/// and `claude --resume`. Provider transcripts are only ever read.
public struct ContinuityRunner: Sendable {
    public var store: ContinuityStore
    public var config: ContinuityConfig
    /// Starts the Codex app-server (tests pass a fake).
    public var codex: @Sendable (URL) throws -> CodexAppServer
    /// Runs `claude` with arguments in a folder; the last argument receives its pid (tests pass a fake).
    public var claude: @Sendable ([String], URL, @escaping @Sendable (Int32) -> Void) async throws -> ProcessOutput
    public var notify: Notifier.Send = Notifier.mac
    /// Starts another background step for a task (`run <id>`).
    public var start: @Sendable (String) -> Void = { Background.start("run", $0) }
    public var now: @Sendable () -> Date = { Date() }
    /// How often the Codex watch loop checks whether Claude is due back.
    public var pollSeconds: TimeInterval = 2
    /// How often it asks Codex whether the plan still has room (no model call).
    public var limitCheckSeconds: TimeInterval = 60
    /// Stop a turn that reports nothing for this long (time asleep does not count).
    public var silentSeconds: TimeInterval = 45 * 60
    /// How long another Codex process that has the conversation open gets to take a queued message.
    public var pickupSeconds: TimeInterval = 20
    /// Automatic attempts per limit before CrossPoint leaves it to the owner.
    public static let maxAttempts = 3

    public init(store: ContinuityStore, config: ContinuityConfig = .load(),
                codex: @escaping @Sendable (URL) throws -> CodexAppServer = { try CodexAppServer(folder: $0) },
                claude: @escaping @Sendable ([String], URL, @escaping @Sendable (Int32) -> Void) async throws -> ProcessOutput = ContinuityRunner.runClaude) {
        self.store = store; self.config = config; self.codex = codex; self.claude = claude
    }

    public static let runClaude: @Sendable ([String], URL, @escaping @Sendable (Int32) -> Void) async throws -> ProcessOutput = { args, folder, started in
        guard let exe = ProcessRunner.find("claude") else { throw ContinuityError.missing(.claude) }
        try await SubscriptionGuard.confirm(.claude)
        return try await ProcessRunner.run(exe, args, in: folder, timeout: 4 * 3600, environment: ["CROSSPOINT_RETURN": "1"], started: started)
    }

    func name(_ t: ContinuityTask) -> String { t.folder.lastPathComponent }

    func allowed(_ t: ContinuityTask) throws -> ContinuityProject {
        guard let (_, project) = config.project(containing: t.project) else { throw ContinuityError.notAllowed("\(t.project) is not set up for CrossPoint") }
        guard project.mayShareWithCodex else { throw ContinuityError.notAllowed("you have not agreed to share this project with Codex") }
        return project
    }

    /// The next background step for a task: a first handoff, or continuing a Codex thread that was cut off.
    @discardableResult
    public func run(_ id: String) async throws -> ContinuityTask {
        guard let t = try store.continuityTask(id) else { throw ContinuityError.handoff("no task \(id)") }
        return t.owner == .none && t.codexThread != nil ? try await continueCodex(id) : try await handoffToCodex(id)
    }

    // MARK: Claude → Codex

    /// Hands the task to Codex. Returns the task as it ends: Codex done, stopped at a checkpoint, parked, or failed.
    @discardableResult
    public func handoffToCodex(_ id: String) async throws -> ContinuityTask {
        guard var t = try store.continuityTask(id) else { throw ContinuityError.handoff("no task \(id)") }
        let project = try allowed(t)
        guard let lock = try RunLock.acquire(id, wait: 5) else { throw ContinuityError.handoff("another step of this task is still running") }
        defer { withExtendedLifetime(lock) {} }
        guard try store.transfer(id, from: .claude, to: .transferring) else {
            throw ContinuityError.handoff("Claude does not hold this task (it moved, or another handoff is running)")
        }
        // Two sessions can each queue a handoff: only the newest task of the folder may start.
        if let newest = try store.openContinuityTask(project: t.project), newest.id != id {
            try store.transfer(id, from: .transferring, to: .claude)
            try store.setState(id, .closed)
            throw ContinuityError.handoff("a newer task replaced this one in this folder, so it was not started")
        }
        let started = now()
        var server: CodexAppServer?
        do {
            try store.log(id, "handoff.started")
            let dir = Home.task(id)
            // 1. Capture what Claude left, without touching the owner's tree.
            if t.baseCommit == nil { t.baseCommit = await WorkspaceSnapshot.head(t.folder) }
            let cp = try await WorkspaceSnapshot.take(project: t.folder, task: id, label: "claude-\(Int(started.timeIntervalSince1970))")
            t.checkpointClaude = cp
            guard let tp = t.claudeTranscript else { throw ContinuityError.handoff("no Claude transcript path") }
            // Second trip: Codex keeps its thread and only needs what is new on Claude's side.
            let known = t.codexThread, joins = known != nil && t.lastClaudeEvent == nil, attachments = dir.appendingPathComponent("attachments")
            var ctx = try TranscriptContext.read(transcript: URL(fileURLWithPath: tp), attachmentsDir: attachments, after: known == nil ? nil : t.lastClaudeEvent)
            if ctx.entrypoint == nil { ctx.entrypoint = t.claudeEntrypoint }
            if let i = t.instruction { try ctx.attach(i, attachments) }
            // Claude in a terminal: the instruction is typed into Codex's own window, so here Codex only gets the note.
            let window = t.limitKind == "manual" && ((try? store.continuityEvents(id)) ?? []).last { $0.kind == "switch.codex" }?.data?.contains("\"window\":true") == true
            var quiet = t.waitsForOwner
            var changes: [String] = []
            if let cp1 = t.checkpointCodex, known != nil { changes = try await WorkspaceSnapshot.changes(project: t.folder, from: cp1, to: cp) }
            else if let base = t.baseCommit { changes = try await WorkspaceSnapshot.changes(project: t.folder, from: base, to: cp) }
            t.lastClaudeEvent = ctx.lastEventId
            t.claudeModel = ctx.model ?? t.claudeModel
            t.claudePermissionMode = t.claudePermissionMode ?? ctx.permissionMode
            t.claudeEntrypoint = t.claudeEntrypoint ?? ctx.entrypoint
            t.returnRequested = false
            try write(HandoffRecord(task: t, context: ctx, changes: changes), to: dir.appendingPathComponent("handoff-to-codex.json"))
            try store.update(t)
            try store.log(id, "handoff.record", ["prompts": ctx.prompts.count, "attachments": ctx.attachments.count, "changes": changes])

            // 2. Codex on the owner's ChatGPT plan only, and only if it has room.
            let (s, full) = try await openCodex(t); server = s
            if full, t.limitKind == "manual" {
                let back = try store.latestSnapshot(.codex).flatMap(Self.blockedUntil)
                throw ContinuityError.handoff("Codex is at its own limit\(back.map { ", back in " + Duration.short($0.timeIntervalSince(now())) } ?? ""). Claude keeps the task")
            }
            if full {
                s.close(); WorkerProcess.clear(id)
                t.codexResetsAt = try store.latestSnapshot(.codex).flatMap(Self.blockedUntil); t.state = .parked; try store.update(t)
                try store.transfer(id, from: .transferring, to: .claude)
                try store.log(id, "parked", ["why": "Codex is at its limit too", "codexResetsAt": t.codexResetsAt?.timeIntervalSince1970 ?? NSNull()])
                let next = [t.claudeResetsAt, t.codexResetsAt].compactMap { $0 }.min()
                notify("CrossPoint: both are out for now", "Claude and Codex have both hit their limits. \(name(t)) is saved and continues \(next.map { "in about " + Duration.short($0.timeIntervalSince(now())) } ?? "when one is back").")
                return try store.continuityTask(id) ?? t
            }

            // 3. The same Codex thread as last time, or a new one made by Codex's own importer (no conversion of ours).
            var sameThread = false, held = false, lastBefore: String?
            if let known, let p = try? await CodexProgress.read(s, thread: known, after: t.codexMark, now: now()) {
                if Self.busyElsewhere(t, p) { throw Self.stillWorking }
                lastBefore = p.lastTurn
                t.codexMark = t.codexMark ?? p.lastTurn; t.codexPath = p.path   // what Claude has not heard yet stays new
                do { try await resumeThread(&t, known, s, project); sameThread = true }
                catch where Self.heldElsewhere(error.localizedDescription) { sameThread = true; held = true }
                catch { try store.log(id, "codex.thread_gone", ["error": error.localizedDescription]) }
            }
            if !sameThread {
            t.codexMark = nil
            if known != nil { ctx = try TranscriptContext.read(transcript: URL(fileURLWithPath: tp), attachmentsDir: attachments); if let i = t.instruction { try ctx.attach(i, attachments) } }
            _ = try await s.request("externalAgentConfig/import", [
                "migrationItems": [["itemType": "SESSIONS", "description": "CrossPoint \(id)", "cwd": NSNull(),
                                    "details": ["plugins": [], "sessions": [["path": ContinuityConfig.canonical(tp), "cwd": t.project, "title": NSNull()]],
                                                "mcpServers": [], "hooks": [], "subagents": [], "commands": []]]],
                "source": "claude-code"])
            guard let done = await s.waitFor("externalAgentConfig/import/completed", timeout: 180),
                  let thread = Self.importedThread(done.params) else {
                if Self.heldElsewhere(s.stderr) { throw ContinuityError.codex("this conversation is open in the Codex app or a terminal. Quit it there and switch again") }
                throw ContinuityError.codex("the session import did not produce a thread. \(s.stderr.suffix(300))")
            }
            try await resumeThread(&t, thread, s, project)
            _ = try? await s.request("thread/name/set", ["threadId": t.codexThread!, "name": TranscriptContext.title(transcript: tp, prompts: ctx.prompts, folder: name(t))], timeout: 10)
            let p = try? await CodexProgress.read(s, thread: t.codexThread!, after: nil, now: now())
            t.codexMark = p?.lastTurn; t.codexPath = p?.path
            }
            try store.update(t)
            if window, !held { quiet = true }
            // Open in the Codex app: send it there, into the same conversation. If nothing new was said, there is nothing to send.
            var inApp: String?
            let nothingNew = held && quiet && ctx.dialogue.isEmpty && changes.isEmpty && ctx.attachments.isEmpty
            if held, !nothingNew {
                inApp = try await sendToOpenThread(t, s, Self.brief(t, ctx, changes, sameThread: true, joins: joins, queued: true) + Self.quoted(t.instruction), ctx, project)
                if inApp == nil { try await fork(&t, known!, s, project) }
            }
            if quiet {
                // No model call: the note and the images are added to the thread, and Codex waits for the owner.
                if let turn = inApp {   // except here, where only the app may write: it answers "Ready", from its cache
                    let end = now().addingTimeInterval(pickupSeconds)
                    while now() < end, try await CodexProgress.turn(s, t.codexThread!, id: turn)?.ended == false { try await Task.sleep(for: .milliseconds(500)) }
                    if t.codexMark == lastBefore { t.codexMark = turn }
                } else if !nothingNew { try await inject(Self.brief(t, ctx, changes, sameThread: sameThread, joins: joins, wait: true), ctx, s, t.codexThread!) }
                s.close(); WorkerProcess.clear(id)
                t.state = .withCodex; t.codexSummary = Self.summary(t, status: "waiting", report: "", delta: []); t.deliveredToClaude = false
                t.codexSeen = CodexProgress.modified(t.codexPath)
                try store.update(t)
                guard try store.transfer(id, from: .transferring, to: .none) else { throw ContinuityError.handoff("ownership changed during the switch") }
                if t.instruction != nil { try store.setInstruction(id, nil) }
                try store.log(id, "codex.thread", ["thread": t.codexThread!, "sameThread": sameThread, "held": held, "images": ctx.attachments.filter(\.isImage).count, "handoffSeconds": now().timeIntervalSince(started)])
                return try store.continuityTask(id) ?? t
            }
            guard try store.transfer(id, from: .transferring, to: .codex) else { throw ContinuityError.handoff("ownership changed during the handoff") }
            try store.setState(id, .codexWorking)
            try store.log(id, "codex.thread", ["thread": t.codexThread!, "sameThread": sameThread, "handoffSeconds": now().timeIntervalSince(started)])
            notify("CrossPoint: Codex is \(t.instruction == nil ? "continuing" : "working on") \(name(t))", t.limitKind == "manual" ? "It has the whole conversation." : "Reason: \(LimitVerdict.Kind.label(t.limitKind))."
                   + (t.claudeResetsAt.map { " Claude is due back in \(Duration.short($0.timeIntervalSince(now())))." } ?? "") + (known != nil && known != t.codexThread ? Self.copied : ""))

            if let turn = inApp { return try await finishInApp(t, s, turn, project: project, started: started) }

            // 4. The owner's exact words and the images, plus what is already done. With an instruction, that goes in as a
            // note, and the turn itself is just the owner's instruction: it reads naturally in Codex and comes back as theirs.
            if let i = t.instruction {
                try await inject(Self.brief(t, ctx, changes, sameThread: sameThread, joins: joins), ctx, s, t.codexThread!)
                return try await work(t, s, input: [["type": "text", "text": i, "text_elements": []]], project: project, started: started)
            }
            var input: [[String: Any]] = [["type": "text", "text": Self.brief(t, ctx, changes, sameThread: sameThread, joins: joins), "text_elements": []]]
            input += ctx.attachments.filter(\.isImage).map { ["type": "localImage", "path": $0.path] }
            return try await work(t, s, input: input, project: project, started: started)
        } catch {
            server?.close(); WorkerProcess.clear(id)
            // Recoverable: Claude holds the task again; snapshots and records stay. If Codex had already started
            // working, keep its thread and let it be continued instead.
            if (try? store.transfer(id, from: .transferring, to: .claude)) == true { try? store.setState(id, .handoffFailed) }
            else { await release(id, status: "lost", report: "", steered: false) }
            try? store.log(id, "handoff.failed", ["error": error.localizedDescription])
            notify("CrossPoint: the handoff to Codex did not work", "\(name(t)) is safe. \(error.localizedDescription.prefix(160))")
            throw error
        }
    }

    /// Continues the same Codex thread after it was cut off (crash, restart, network, Codex's own limit).
    @discardableResult
    public func continueCodex(_ id: String) async throws -> ContinuityTask {
        guard var t = try store.continuityTask(id), let thread = t.codexThread else { throw ContinuityError.handoff("no Codex thread for \(id)") }
        let project = try allowed(t)
        guard let lock = try RunLock.acquire(id, wait: 5) else { throw ContinuityError.handoff("another step of this task is still running") }
        defer { withExtendedLifetime(lock) {} }
        guard try store.transfer(id, from: .none, to: .codex) else { throw ContinuityError.handoff("the task moved before Codex could continue") }
        let started = now()
        var server: CodexAppServer?
        do {
            try store.log(id, "codex.continue", ["thread": thread])
            let (s, full) = try await openCodex(t); server = s
            /// A new instruction that cannot start now: nothing changes, and the owner is told.
            func refuse(_ e: ContinuityError) throws -> Never {
                try store.setInstruction(id, nil); try store.transfer(id, from: .codex, to: .none)
                if t.instruction != nil { notify("CrossPoint: your instruction was not sent to Codex", "\(e.localizedDescription.prefix(160))") }
                throw e
            }
            if full, t.instruction != nil { try refuse(.handoff("Codex is at its own limit")) }
            if full {
                s.close(); WorkerProcess.clear(id)
                t.codexResetsAt = try store.latestSnapshot(.codex).flatMap(Self.blockedUntil) ?? now().addingTimeInterval(900)
                try store.update(t); try store.transfer(id, from: .codex, to: .none)
                return try store.continuityTask(id) ?? t
            }
            // Our own process ended while the Codex app was doing the work: the app is not affected, so go on watching.
            if t.instruction == nil, let turn = sharedTurn(t), let x = try await CodexProgress.turn(s, thread, id: turn) {
                var alive = x.ended
                if !alive { do { try await resumeThread(&t, thread, s, project) } catch { alive = Self.heldElsewhere(error.localizedDescription) } }
                if alive { t.state = .codexWorking; try store.update(t); return try await finishInApp(t, s, turn, project: project, started: started) }
            }
            if let p = try? await CodexProgress.read(s, thread: thread, after: t.codexMark, now: now()), Self.busyElsewhere(t, p) { try refuse(Self.stillWorking) }
            t.codexResetsAt = nil; t.returnRequested = false; t.state = .codexWorking
            do { try await resumeThread(&t, thread, s, project) } catch where Self.heldElsewhere(error.localizedDescription) {
                try store.update(t)
                var files = TranscriptContext()
                if let i = t.instruction { try files.attach(i, Home.task(id).appendingPathComponent("attachments")) }
                if let turn = try await sendToOpenThread(t, s, t.instruction == nil ? Self.carryOn : Self.nextNote + Self.quoted(t.instruction), files, project) {
                    notify("CrossPoint: Codex is working on \(name(t))", "It continues in the conversation you have open in Codex.")
                    return try await finishInApp(t, s, turn, project: project, started: started)
                }
                try await fork(&t, thread, s, project)
            }
            if let i = t.instruction {
                notify("CrossPoint: Codex is working on \(name(t))", t.codexThread == thread ? "It continues in the same thread." : "Codex has everything." + Self.copied)
                var files = TranscriptContext()
                try files.attach(i, Home.task(id).appendingPathComponent("attachments"))
                try await inject(Self.nextNote, TranscriptContext(), s, t.codexThread!)
                return try await work(t, s, input: [["type": "text", "text": i, "text_elements": []]]
                                      + files.attachments.filter(\.isImage).map { ["type": "localImage", "path": $0.path] }, project: project, started: started)
            }
            notify("CrossPoint: Codex picked \(name(t)) up again", "It was interrupted and is continuing the same thread.")
            return try await work(t, s, input: [["type": "text", "text": Self.carryOn, "text_elements": []]], project: project, started: started)
        } catch {
            server?.close(); WorkerProcess.clear(id)
            await release(id, status: "lost", report: "", steered: false)
            try? store.log(id, "codex.continue_failed", ["error": error.localizedDescription])
            throw error
        }
    }

    /// Starts Codex and checks, without a model call, that it runs on a ChatGPT plan and that the plan has room.
    func openCodex(_ t: ContinuityTask) async throws -> (CodexAppServer, full: Bool) {
        let s = try codex(t.folder)
        WorkerProcess(pid: s.pid)?.save(t.id)
        do {
            try await s.initialize()
            let acct = try await s.request("account/read", ["refreshToken": false])
            let (mode, detail) = SubscriptionGuard.codexAccountMode(acct["account"] as? [String: Any])
            guard mode == .subscription else { throw BillingRefused(provider: .codex, mode: mode, detail: detail) }
            try store.log(t.id, "codex.account", ["mode": detail])
            return (s, try await codexIsFull(s))
        } catch { s.close(); throw error }
    }

    /// True when the plan's included usage is spent. Purchased credits are never used: CrossPoint stops instead.
    func codexIsFull(_ s: CodexAppServer) async throws -> Bool {
        let r = try await s.request("account/rateLimits/read", nil, timeout: 30)
        let snap = LimitSnapshot.fromCodex(r.value, at: now())
        try store.saveSnapshot(snap)
        if let ok = r["ordinaryUsageAllowed"] as? Bool { return !ok }
        // No clear answer is not "there is room": without it CrossPoint cannot know it would stay inside the plan.
        guard snap.fiveHourPercent != nil || snap.sevenDayPercent != nil else { throw QuotaUnknown() }
        return Self.blockedUntil(snap) != nil
    }

    /// Never more access than the folder; read-only if Claude was in plan mode.
    func resumeThread(_ t: inout ContinuityTask, _ thread: String, _ s: CodexAppServer, _ project: ContinuityProject, copy: Bool = false) async throws {
        var p: [String: Any] = ["threadId": thread, "cwd": t.project, "approvalPolicy": "never", "excludeTurns": true,
                                "sandbox": t.claudePermissionMode == "plan" ? "read-only" : "workspace-write"]
        if let m = project.codexModel { p["model"] = m }
        let r = try await s.request(copy ? "thread/fork" : "thread/resume", p)
        let opened = r["thread"] as? [String: Any]
        t.codexThread = (opened?["id"] as? String) ?? thread
        t.codexPath = (opened?["path"] as? String) ?? t.codexPath
        try store.update(t)
    }

    // MARK: a conversation that is open in the Codex app

    /// Codex allows one writer per conversation, and its app keeps the ones it has open. Last resort: Codex's own copy
    /// of the whole conversation, turn ids included. It costs a full read, because nothing of a copy is cached.
    func fork(_ t: inout ContinuityTask, _ thread: String, _ s: CodexAppServer, _ project: ContinuityProject) async throws {
        try await resumeThread(&t, thread, s, project, copy: true)
        try store.log(t.id, "codex.forked", ["from": thread])
    }

    /// Puts a message in Codex's own queue for the conversation. The process that has it open takes it and works in the
    /// same conversation, from its cache. Returns the turn, or nil (and nothing left in the queue) when that is not possible.
    /// The app's own permissions apply there. Work is only sent if they are no wider than this project's folder, or the
    /// owner agreed to more; never with purchased credits, because we could not stop it in time.
    func sendToOpenThread(_ t: ContinuityTask, _ s: CodexAppServer, _ text: String, _ c: TranscriptContext, _ project: ContinuityProject) async throws -> String? {
        guard let thread = t.codexThread else { return nil }
        if !t.waitsForOwner {
            let access = CodexProgress.access(t.codexPath, project: t.project)
            try store.log(t.id, "codex.open_in_app", ["access": access.map { "\($0)" } ?? "unknown"])
            guard t.claudePermissionMode != "plan", project.codexModel == nil, access == .folder || (access == .full && project.fullAccessInApp) else { return nil }
        }
        guard let limits = try? await s.request("account/rateLimits/read", nil, timeout: 30) else { return nil }
        let credits = (limits["rateLimits"] as? [String: Any])?["credits"] as? [String: Any]
        guard credits?["hasCredits"] as? Bool != true, credits?["unlimited"] as? Bool != true else { return nil }
        let mine = UUID().uuidString.lowercased()
        let input: [[String: Any]] = [["type": "text", "text": text, "text_elements": []]] + c.attachments.filter(\.isImage).map { ["type": "localImage", "path": $0.path] }
        guard let r = try? await s.request("thread/queue/add", ["threadId": thread, "clientUserMessageId": mine, "input": input], timeout: 30),
              let item = (r["queuedSubmission"] as? [String: Any])?["id"] as? String else { return nil }
        var end = now().addingTimeInterval(pickupSeconds), taken = false
        while true {
            if let x = try? await CodexProgress.turn(s, thread, client: mine) {
                try store.log(t.id, "codex.turn", ["turn": x.id, "thread": thread, "inApp": true, "images": input.count - 1])
                return x.id
            }
            if now() >= end {
                if taken { throw ContinuityError.codex("the Codex app took the message but does not show it yet. Look there before you switch again") }
                // Only Codex knows whether it was taken in the meantime; never send it twice.
                let d = try await s.request("thread/queue/delete", ["threadId": thread, "queuedSubmissionId": item], timeout: 30)
                if d["deleted"] as? Bool == true { try store.log(t.id, "codex.not_taken"); return nil }
                taken = true; end = now().addingTimeInterval(pickupSeconds)
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The last turn we started, if it runs in the Codex app.
    func sharedTurn(_ t: ContinuityTask) -> String? {
        guard let e = ((try? store.continuityEvents(t.id)) ?? []).last(where: { $0.kind == "codex.turn" }),
              let d = try? JSONSerialization.jsonObject(with: Data((e.data ?? "").utf8)) as? [String: Any],
              d["inApp"] as? Bool == true, d["thread"] as? String == t.codexThread else { return nil }
        return d["turn"] as? String
    }

    /// Waits for a turn that runs in the Codex app. It cannot be steered or stopped from here, so Claude's return waits
    /// for its end, unless the owner insists.
    func finishInApp(_ t: ContinuityTask, _ s: CodexAppServer, _ turn: String, project: ContinuityProject, started: Date) async throws -> ContinuityTask {
        try store.setInstruction(t.id, nil)
        let thread = t.codexThread!
        var status = "lost", report = "", checked = now()
        while !s.isClosed {
            if let x = try? await CodexProgress.turn(s, thread, id: turn) {
                report = x.report ?? report
                if x.ended {
                    status = x.outOfPlan ? "codex_limit" : x.status
                    if x.outOfPlan { _ = try? await codexIsFull(s) }
                    break
                }
                // Nothing written for ten minutes: a long command, or the app is gone. Then the conversation is free.
                if now().timeIntervalSince(max(checked, CodexProgress.modified(x.path) ?? checked)) > 600 {
                    checked = now(); var copy = t
                    if (try? await resumeThread(&copy, thread, s, project)) != nil { break }
                }
            }
            if ((try? store.count(t.id, "switch.now", since: "codex.turn")) ?? 0) > 0 { status = "interrupted"; break }
            try await Task.sleep(for: .seconds(pollSeconds))
        }
        let progress = try? await CodexProgress.read(s, thread: thread, after: t.codexMark, now: now())
        s.close(); WorkerProcess.clear(t.id)
        let end = await release(t.id, status: status, report: report, steered: false, progress: progress)
        try store.log(t.id, "codex.finished", ["status": status, "seconds": now().timeIntervalSince(started)])
        return end ?? t
    }

    static let nextNote = "\(CodexProgress.mark) The owner sent you the next instruction from Claude Code. Do not commit or push. End with a short DONE / NOT DONE / TESTS report."
    static let carryOn = "\(CodexProgress.mark) You were interrupted while working on this task. Check the files first: your last step may be half done. Continue only what is missing from the owner's messages, run the project's tests, do not commit or push, and end with the DONE / NOT DONE / TESTS report."
    static func quoted(_ instruction: String?) -> String { instruction.map { "\n\n\(CodexProgress.ownerMark)\n\($0)" } ?? "" }
    static func heldElsewhere(_ message: String) -> Bool { message.contains("active writer") }
    static let copied = " The earlier conversation is open in Codex, so it continues in a copy: /crosspoint:open."

    func work(_ t: ContinuityTask, _ s: CodexAppServer, input: [[String: Any]], project: ContinuityProject, started: Date) async throws -> ContinuityTask {
        try store.setInstruction(t.id, nil)   // sent once
        let turn = try await s.request("turn/start", ["threadId": t.codexThread!, "input": input])
        guard let turnId = (turn["turn"] as? [String: Any])?["id"] as? String else { throw ContinuityError.codex("turn/start returned no turn") }
        try store.log(t.id, "codex.turn", ["turn": turnId, "images": input.filter { $0["type"] as? String == "localImage" }.count])
        let r = try await watch(t.id, server: s, thread: t.codexThread!, turn: turnId, policy: project.effectiveReturn)
        let progress = try? await CodexProgress.read(s, thread: t.codexThread!, after: t.codexMark, now: now())
        s.close(); WorkerProcess.clear(t.id)
        let end = await release(t.id, status: r.status, report: r.report, steered: r.stoppedByUs, progress: progress)
        try store.log(t.id, "codex.finished", ["status": r.status, "seconds": now().timeIntervalSince(started)])
        return end ?? t
    }

    /// Codex is no longer working: record what it changed, write the summary for Claude and free the folder.
    @discardableResult
    func release(_ id: String, status: String, report: String, steered: Bool, progress: CodexProgress? = nil) async -> ContinuityTask? {
        guard var t = try? store.continuityTask(id), t.owner == .codex else { return try? store.continuityTask(id) }
        var delta: [String] = []
        if let cp2 = try? await WorkspaceSnapshot.take(project: t.folder, task: id, label: "codex-\(Int(now().timeIntervalSince1970))") {
            t.checkpointCodex = cp2
            if let cp = t.checkpointClaude { delta = (try? await WorkspaceSnapshot.changes(project: t.folder, from: cp, to: cp2)) ?? [] }
        }
        t.state = steered ? .codexStopped : status == "completed" ? .codexDone : status == "interrupted" ? .codexStopped : .codexInterrupted
        if status == "codex_limit" { t.codexResetsAt = (try? store.latestSnapshot(.codex)).flatMap { $0 }.flatMap(Self.blockedUntil) ?? now().addingTimeInterval(900) }
        t.codexSummary = Self.summary(t, status: status, report: report, delta: delta, progress: progress)
        if let p = progress?.path { t.codexPath = p }
        t.codexSeen = CodexProgress.modified(t.codexPath); t.instruction = nil
        t.deliveredToClaude = false; t.returnRequested = false
        try? store.update(t)
        try? Home.makePrivate(Home.task(id))
        try? t.codexSummary!.write(to: Home.task(id).appendingPathComponent("handoff-to-claude.md"), atomically: true, encoding: .utf8)
        _ = try? store.transfer(id, from: .codex, to: .none)
        let back = t.claudeResetsAt.map { $0 > now() ? " Claude is due back in \(Duration.short($0.timeIntervalSince(now())))." : " Continue your Claude session to pick it up." } ?? " Continue your Claude session to pick it up."
        switch t.state {
        case .codexDone: notify("CrossPoint: Codex finished its turn on \(name(t))", "\(delta.count) file\(delta.count == 1 ? "" : "s") changed." + back)
        case .codexStopped: notify("CrossPoint: Codex stopped at a safe point in \(name(t))", "\(delta.count) file\(delta.count == 1 ? "" : "s") changed." + back)
        default: notify("CrossPoint: Codex was interrupted in \(name(t))", status == "codex_limit" ? "Codex reached its own limit. The work so far is saved." : "The work so far is saved. CrossPoint will try to continue it.")
        }
        return try? store.continuityTask(id)
    }

    /// Streams the turn until it ends. When Claude is due back: steer (checkpoint), interrupt (immediate), or let it run.
    func watch(_ id: String, server s: CodexAppServer, thread: String, turn: String, policy: ContinuityReturnPolicy) async throws -> (status: String, report: String, stoppedByUs: Bool) {
        let log = Home.task(id).appendingPathComponent("codex-events.jsonl")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let h = try FileHandle(forWritingTo: log); defer { try? h.close() }
        let up = { ProcessInfo.processInfo.systemUptime }   // does not advance while the computer sleeps
        var report = "", acted = false, outOfPlan = false, interrupted = false, unreadChecks = 0
        var lastHeard = up(), lastCheck = up()
        while true {
            if let n = await s.nextNotification(timeout: pollSeconds) {
                lastHeard = up()
                if let d = try? JSONSerialization.data(withJSONObject: n.value) { h.write(d + Data([0x0A])) }
                let item = n.params["item"] as? [String: Any]
                if n.method == "item/completed", (item?["type"] as? String) == "agentMessage" { report = item?["text"] as? String ?? report }
                if n.method == "turn/completed" {
                    let turnInfo = n.params["turn"] as? [String: Any]
                    let status = (turnInfo?["status"] as? String) ?? "completed"
                    if outOfPlan || (status == "failed" && "\(turnInfo?["error"] ?? "")".lowercased().contains("usagelimit")) {
                        _ = try? await codexIsFull(s)
                        return ("codex_limit", report, false)
                    }
                    return (status, report, acted)
                }
            } else if s.isClosed { return ("lost", report, false) }
            if up() - lastHeard > silentSeconds {
                if interrupted { return ("lost", report, false) }
                interrupted = true; lastHeard = up() - silentSeconds + 30   // half a minute to stop cleanly
                _ = try? await s.request("turn/interrupt", ["threadId": thread, "turnId": turn], timeout: 20)
                try store.log(id, "codex.silent")
            }
            if !outOfPlan, up() - lastCheck > limitCheckSeconds {
                lastCheck = up()
                let full = try? await codexIsFull(s)
                unreadChecks = full == nil ? unreadChecks + 1 : 0
                // Three unreadable checks in a row (about three minutes): stop rather than risk using purchased credits.
                if full == true || unreadChecks >= 3 {
                    outOfPlan = true
                    _ = try? await s.request("turn/interrupt", ["threadId": thread, "turnId": turn], timeout: 20)
                    try store.log(id, "codex.limit", ["why": full == true ? "included usage is spent; stopped before any credits" : "could not read the plan's usage three times; stopped to keep clear of purchased credits"])
                }
            }
            if acted, !interrupted, ((try? store.count(id, "switch.now", since: "codex.steer")) ?? 0) > 0 { acted = false; interrupted = true }
            guard !acted, let t = try store.continuityTask(id) else { continue }
            let due = t.returnRequested || (policy != .finish && policy != .manual && (t.claudeResetsAt.map { now() >= $0 } ?? false))
            guard due else { continue }
            acted = true
            if policy == .immediate || ((try? store.count(id, "switch.now", since: "codex.turn")) ?? 0) > 0 {
                _ = try? await s.request("turn/interrupt", ["threadId": thread, "turnId": turn], timeout: 20)
                try store.log(id, "codex.interrupt")
            } else {
                let sent = try? await s.request("turn/steer", ["threadId": thread, "expectedTurnId": turn, "input": [["type": "text", "text":
                    "[CrossPoint] \(t.returnRequested ? "The owner is taking this back to Claude." : "Claude is available again.") Finish the step you are on and leave the files consistent, skip the rest, run the tests once, then end with the DONE / NOT DONE / TESTS report.",
                    "text_elements": []]]], timeout: 30)
                try store.log(id, "codex.steer", ["why": t.returnRequested ? "asked to hand back" : "Claude's reset time passed", "accepted": sent != nil])
                if sent == nil { acted = false }   // between steps: try again on the next round
            }
        }
    }

    // MARK: Codex → Claude

    /// Gives Codex's work back to the original Claude session with `claude --resume`. Only for sessions started
    /// without a window (`claude -p`): an open session picks the summary up through its hooks instead.
    @discardableResult
    public func returnToClaude(_ id: String, force: Bool = false) async throws -> ContinuityTask {
        guard var t = try store.continuityTask(id), let session = t.claudeSession else { throw ContinuityError.handoff("no task or Claude session \(id)") }
        guard t.owner == .none else { throw ContinuityError.handoff("nothing is waiting for Claude (held by \(t.owner.rawValue))") }
        if !force, let r = t.claudeResetsAt, now() < r { throw ContinuityError.handoff("Claude is not due back for \(Duration.short(r.timeIntervalSince(now())))") }
        guard let lock = try RunLock.acquire(id, wait: 5) else { throw ContinuityError.handoff("another step of this task is still running") }
        defer { withExtendedLifetime(lock) {} }
        var seen: CodexProgress?
        if let news = await catchUp(t) {
            if news.busy, !force { throw Self.stillWorking }
            t.codexSummary = news.summary; seen = news.progress
        } else if !force, possiblyActive(t) { throw Self.stillWorking }
        guard try store.transfer(id, from: .none, to: .returning) else { throw ContinuityError.handoff("the task moved before Claude could take it") }
        let before = t.claudeResetsAt
        var args = ["--resume", session, "-p", t.codexSummary ?? "Continue the task.", "--output-format", "json"]
        if let m = config.project(containing: t.project)?.project.claudeModel ?? t.claudeModel { args += ["--model", m] }
        // The same permissions the session had, never more. Skipping all permission checks is not carried over.
        if let m = t.claudePermissionMode, ["default", "acceptEdits", "plan", "auto", "dontAsk"].contains(m) { args += ["--permission-mode", m] }
        let started = now()
        func giveBack(_ kind: String, _ data: [String: Any]) {
            WorkerProcess.clear(id)
            try? store.setState(id, .codexStopped)
            _ = try? store.transfer(id, from: .returning, to: .none)
            try? store.log(id, kind, data)
        }
        let out: ProcessOutput
        do {
            out = try await claude(args, t.folder) { WorkerProcess(pid: $0)?.save(id) }
        } catch { giveBack("claude.resume_failed", ["error": error.localizedDescription]); throw error }
        WorkerProcess.clear(id)
        try? out.stdout.write(to: Home.task(id).appendingPathComponent("claude-return.json"), atomically: true, encoding: .utf8)
        let o = (try? JSONSerialization.jsonObject(with: Data(SubscriptionGuard.jsonPart(out.stdout).utf8)) as? [String: Any]) ?? [:]
        let text = (o["result"] as? String ?? "") + out.stderr
        let limited = (o["is_error"] as? Bool ?? (out.status != 0)) && (text.lowercased().contains("hit your") || out.stdout.contains("rate_limit"))
        t = try store.continuityTask(id) ?? t
        if limited {
            // The plugin's own hook may have recorded the new reset already.
            let notice = ClaudeLimitNotice.fromMessage(text, now: now())
            let fresh = t.claudeResetsAt != before ? t.claudeResetsAt : nil
            let reset = [notice?.resetsAt, fresh].compactMap { $0 }.max() ?? now().addingTimeInterval(15 * 60)   // unknown: back off, never hammer
            try store.setLimit(id, kind: notice?.kind.rawValue ?? t.limitKind, confirmed: true, resetsAt: reset)
            let worked = (o["num_turns"] as? NSNumber)?.intValue ?? 0 > 1
            if worked {   // Claude took the summary, worked, and ran out again: Codex continues from here.
                try store.setDelivered(id, true); try store.setState(id, .active)
                try store.setSeen(id, mark: seen?.lastTurn, path: seen?.path, seen: CodexProgress.modified(seen?.path))
                try store.transfer(id, from: .returning, to: .claude)
                try store.log(id, "claude.limited_again")
                if let p = config.project(containing: t.project)?.project, p.autoFallback, p.mayShareWithCodex { start(id) }
            } else { giveBack("claude.still_limited", ["resetsAt": reset.timeIntervalSince1970]) }
        } else if o["session_id"] == nil {
            giveBack("claude.resume_failed", ["exit": Int(out.status), "error": String(out.stderr.suffix(300))])
        } else {
            try store.setDelivered(id, true); try store.setState(id, .active)
            try store.setSeen(id, mark: seen?.lastTurn, path: seen?.path, seen: CodexProgress.modified(seen?.path))
            try store.transfer(id, from: .returning, to: .claude)
            try store.log(id, "claude.resumed", ["exit": Int(out.status), "sameSession": o["session_id"] as? String == session, "seconds": now().timeIntervalSince(started)])
            notify("CrossPoint: Claude has \(name(t)) back", "The original Claude session continued with Codex's progress.")
        }
        return try store.continuityTask(id) ?? t
    }

    // MARK: text

    static func brief(_ t: ContinuityTask, _ c: TranscriptContext, _ changes: [String], sameThread: Bool = false, joins: Bool = false, queued: Bool = false, wait: Bool = false) -> String {
        let manual = t.limitKind == "manual", quiet = wait || t.waitsForOwner
        var l = ["\(CodexProgress.mark) " + (manual ? "The owner moved this conversation from Claude Code to you. You share the same project folder."
                                              : "You are continuing a coding task that Claude Code was doing in this same project folder. Claude stopped because: \(LimitVerdict.Kind.label(t.limitKind))."
                                              + (t.claudeResetsAt.map { " Claude is expected back at \(ISO8601DateFormatter().string(from: $0))." } ?? ""))]
        if sameThread {
            l += [joins ? "The owner chose to continue in this chat with another Claude conversation about the same folder. This is what was said there:"
                        : "You already know the earlier part. This is what the owner and Claude said since then:", ""]
            for x in recent(c.dialogue) { l += ["--- \(x.owner ? "Owner" : "Claude") ---", x.text, ""] }
            if c.dialogue.isEmpty { l += ["(nothing new was said)", ""] }
        } else {
            l += ["The conversation above is Claude's session. The owner's exact messages are repeated here so nothing is lost:", ""]
            for (i, p) in kept(c.prompts) {
                l += i < 0 ? ["(\(p.text) earlier messages are only in the conversation above)", ""] : ["--- Owner message \(i + 1)\(p.at.map { " (\($0))" } ?? "") ---", p.text, ""]
            }
            l += ["--- Claude's last message ---", c.lastAssistantText.isEmpty ? "(none)" : c.lastAssistantText, ""]
        }
        if !c.attachments.isEmpty {
            l += ["Owner attachments (images are attached to this message; copies kept at: \(c.attachments.map(\.path).joined(separator: ", ")))", ""]
        }
        l += ["--- Files changed \(sameThread ? "since you last worked here" : "since the task started") ---"] + (changes.isEmpty ? ["(none)"] : changes) + [""]
        if quiet {
            return (l + ["Do not start working now. \(queued ? "Answer only \"Ready\". " : "")Wait for the owner's next message, and answer it knowing all of the above."]).joined(separator: "\n")
        }
        return (l + ["Do this:",
              "1. Check what is already done in the files; do not redo finished work.",
              t.instruction != nil ? "2. Carry out the owner's instruction that follows this note. Everything agreed above still applies; use the attached images for visual details."
                                   : "2. Implement only what is still missing from the owner's messages, using the attached images for visual details.",
              "3. Run the project's tests.",
              "4. Do not commit, push, or touch files outside this project.",
              "5. End with a short report: DONE (requirement by requirement), NOT DONE, TESTS (command and result)."]).joined(separator: "\n")
    }

    /// The newest lines of a long exchange; the owner's words are never shortened.
    static func recent(_ d: [TranscriptContext.Line], limit: Int = 60_000) -> [TranscriptContext.Line] {
        var room = limit, out: [TranscriptContext.Line] = []
        for x in d.reversed() {
            let text = x.owner || x.text.count <= 4000 ? x.text : String(x.text.prefix(4000)) + " …"
            room -= text.count; if room < 0, !out.isEmpty { break }
            out.insert(.init(owner: x.owner, text: text), at: 0)
        }
        return out
    }

    /// Adds a note and images to a thread without starting a turn.
    func inject(_ text: String, _ c: TranscriptContext, _ s: CodexAppServer, _ thread: String) async throws {
        var content: [[String: Any]] = [["type": "input_text", "text": text]]
        var room = 20_000_000
        for a in c.attachments where a.isImage {
            let ext = (a.path as NSString).pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "gif", "webp"].contains(ext), let d = FileManager.default.contents(atPath: a.path), d.count < room else { continue }
            room -= d.count
            content.append(["type": "input_image", "image_url": "data:image/\(ext == "jpg" ? "jpeg" : ext);base64,\(d.base64EncodedString())"])
        }
        _ = try await s.request("thread/inject_items", ["threadId": thread, "items": [["type": "message", "role": "user", "content": content]]])
    }

    static let stillWorking = ContinuityError.handoff("Codex is still working on its turn. Wait for it to finish, or stop it in Codex")

    /// Someone else's Codex (its app or terminal) is in the middle of a turn. A turn that was cut off when our own
    /// process died looks the same, but its file has not changed since.
    static func busyElsewhere(_ t: ContinuityTask, _ p: CodexProgress) -> Bool {
        guard p.busy else { return false }
        guard t.state == .codexInterrupted, let seen = t.codexSeen, let m = CodexProgress.modified(p.path) else { return true }
        return m.timeIntervalSince(seen) > 2
    }

    /// When Codex cannot be asked, its record of the thread is the evidence: untouched for ten minutes, nothing is writing.
    /// No record to look at is not proof, so it counts as possibly busy.
    func possiblyActive(_ t: ContinuityTask) -> Bool {
        guard t.codexThread != nil else { return false }
        guard let m = CodexProgress.modified(t.codexPath) else { return true }
        return now().timeIntervalSince(m) < 600
    }

    /// Reads what happened in the Codex thread that Claude does not know yet, and writes it up for Claude. No model call.
    /// Nil when Codex cannot be asked: then the summary written when Codex stopped is used.
    public func catchUp(_ t: ContinuityTask) async -> (summary: String, busy: Bool, progress: CodexProgress)? {
        guard let thread = t.codexThread, let s = try? codex(t.folder) else { return nil }
        defer { s.close() }
        guard (try? await s.initialize()) != nil, let p = try? await CodexProgress.read(s, thread: thread, after: t.codexMark, now: now()) else { return nil }
        var delta: [String]? = t.owner == .claude ? nil : []   // Claude worked too since then: Codex's own file list is the honest one
        if let from = t.owner == .claude ? nil : t.checkpointClaude,
           let cp = try? await WorkspaceSnapshot.take(project: t.folder, task: t.id, label: "back-\(Int(now().timeIntervalSince1970))") {
            delta = (try? await WorkspaceSnapshot.changes(project: t.folder, from: from, to: cp)) ?? []
            _ = try? store.execute("UPDATE continuity_tasks SET checkpoint_codex=? WHERE id=?", [cp, t.id])
        }
        let status = t.state == .withCodex ? "waiting" : t.state == .codexInterrupted ? "lost" : "completed"
        let full = Self.summary(t, status: status, report: "", delta: delta, progress: p, limit: .max)
        try? Home.makePrivate(Home.task(t.id))
        try? full.write(to: Home.task(t.id).appendingPathComponent("handoff-to-claude.md"), atomically: true, encoding: .utf8)
        return (Self.summary(t, status: status, report: "", delta: delta, progress: p), Self.busyElsewhere(t, p), p)
    }

    /// Every message when they fit; in a very long session the first one and the most recent ones.
    static func kept(_ p: [TranscriptContext.Prompt], limit: Int = 100_000) -> [(Int, TranscriptContext.Prompt)] {
        let all = Array(p.enumerated()).map { ($0.offset, $0.element) }
        guard p.count > 2, p.reduce(0, { $0 + $1.text.count }) > limit else { return all }
        var room = limit - p[0].text.count, tail: [(Int, TranscriptContext.Prompt)] = []
        for x in all.dropFirst().reversed() { room -= x.1.text.count; if room < 0, !tail.isEmpty { break }; tail.insert(x, at: 0) }
        let dropped = p.count - 1 - tail.count
        return [all[0]] + (dropped > 0 ? [(-1, .init(at: nil, text: "\(dropped)"))] : []) + tail
    }

    /// What Claude is told. Claude Code passes at most 10,000 characters of a hook's text, so the whole exchange is also kept in a file.
    static func summary(_ t: ContinuityTask, status: String, report: String, delta: [String]?, progress: CodexProgress? = nil, limit: Int = 6000) -> String {
        let end = ["completed": t.state == .codexStopped ? "It stopped at a safe point, as asked." : nil, "interrupted": "Its last turn was stopped.", "waiting": nil,
                   "codex_limit": "Codex reached its own limit."][status] ?? "Its last turn was cut off, so check for half-done edits."
        var l = ["\(CodexProgress.mark) The owner's work on this project continued in Codex, in the same folder (\(LimitVerdict.Kind.label(t.limitKind))).",
                 "Codex thread \(t.codexThread ?? "?") (`codex resume \(t.codexThread ?? "")`).\(end.map { " " + $0 } ?? "")"]
        if let delta { l += ["", "Files changed since you last had it:"]
        l += delta.isEmpty ? ["(none)"] : Array(delta.prefix(limit == .max ? delta.count : 60)) + (limit != .max && delta.count > 60 ? ["… and \(delta.count - 60) more"] : []) }
        if let p = progress, !p.toolActions.isEmpty {
            let shown = p.toolActions.suffix(limit == .max ? p.toolActions.count : 40)
            l += ["", "Tools Codex used outside plain file work. They may have changed things elsewhere, so check before doing any of them again:"]
            l += (p.toolActions.count > shown.count ? ["… \(p.toolActions.count - shown.count) earlier ones are in the complete record"] : []) + shown
        }
        if let p = progress {
            let text = p.text(limit: limit)
            l += ["", "Everything said there, in order. What the owner told Codex counts as if it had been said to you:", "", text.isEmpty ? "(nothing was said)" : text]
            if limit != .max, text != p.text() { l += ["", "Shortened. The complete exchange: \(Home.task(t.id).appendingPathComponent("handoff-to-claude.md").path)"] }
        } else { l += ["", "Codex's own report:", report.isEmpty ? "(no report)" : report] }
        return (l + ["", "Not in this note: Codex's reasoning, command output, and anything done outside this thread.", "Do not redo finished work. Check the files before editing. Continue only with what the owner asks or what is still not done."]).joined(separator: "\n")
    }

    static func importedThread(_ params: [String: Any]) -> String? {
        for r in params["itemTypeResults"] as? [[String: Any]] ?? [] {
            for s in r["successes"] as? [[String: Any]] ?? [] { if let t = s["target"] as? String, !t.isEmpty { return t } }
        }
        return nil
    }

    /// When Codex can work again: the latest reset among windows at 100%.
    static func blockedUntil(_ s: LimitSnapshot) -> Date? {
        [(s.fiveHourPercent, s.fiveHourResets), (s.sevenDayPercent, s.sevenDayResets)].filter { ($0.0 ?? 0) >= 100 }.compactMap(\.1).max()
    }

    func write<T: Encodable>(_ v: T, to url: URL) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601
        try e.encode(v).write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// The provider-independent record kept for every handoff (`tasks/<task>/handoff-to-codex.json`).
public struct HandoffRecord: Codable, Sendable {
    public var task: ContinuityTask
    public var context: TranscriptContext
    public var changes: [String]
}

/// Codex did not say how much of the plan is left. CrossPoint will not start unattended work on a guess.
struct QuotaUnknown: LocalizedError {
    var errorDescription: String? { "Codex did not say how much of your ChatGPT plan is left, so CrossPoint did not start. It never works without knowing it stays inside your plan, because it must not use purchased credits." }
}
