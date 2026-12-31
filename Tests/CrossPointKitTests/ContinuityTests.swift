import XCTest
@testable import CrossPointKit

/// Continuity regression suite. Every test here is SIMULATED: limit events are injected, Codex is a local fake
/// that speaks the app-server protocol, and Claude is a fake command. No model is called and no quota is used.
final class ContinuityTests: XCTestCase {
    var tmp: URL!
    var project: URL!
    var store: ContinuityStore!

    override func setUp() async throws {
        tmp = URL(fileURLWithPath: ContinuityConfig.canonical(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("cp-cont-\(UUID().uuidString.prefix(8))")
        project = tmp.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try await sh("git init -q && echo one > a.txt && git add -A && git -c user.name=t -c user.email=t@t commit -qm base")
        setenv("CROSSPOINT_HOME", tmp.appendingPathComponent("home").path, 1)
        setenv("CLAUDE_CONFIG_DIR", tmp.appendingPathComponent("claude").path, 1)
        store = try ContinuityStore()
        SubscriptionGuard.statusRunner = { p in p == .claude ? #"{"loggedIn":true,"authMethod":"claude.ai"}"# : "Logged in using ChatGPT" }
    }
    override func tearDown() { SubscriptionGuard.statusRunner = nil; SubscriptionGuard.forget(); unsetenv("CROSSPOINT_HOME"); unsetenv("CLAUDE_CONFIG_DIR"); try? FileManager.default.removeItem(at: tmp) }

    @discardableResult
    func sh(_ cmd: String) async throws -> String {
        let o = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", cmd], in: project, timeout: 30)
        XCTAssertEqual(o.status, 0, o.stderr)
        return o.stdout
    }

    var root: String { project.path }
    func config(_ edit: (inout ContinuityProject) -> Void = { _ in }) -> ContinuityConfig {
        var p = ContinuityProject(path: root, shareWith: [.codex]); edit(&p)
        return ContinuityConfig(projects: [p])
    }

    /// A Claude transcript with an exact requirement, an attached image (Desktop style) and a pasted image (CLI style).
    func transcript(session: String = "sess-1", entrypoint: String = "claude-desktop") throws -> URL {
        let img = tmp.appendingPathComponent("uploads/ui-ref.png")
        try FileManager.default.createDirectory(at: img.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: img)
        let rows: [[String: Any]] = [
            ["type": "user", "uuid": "u1", "timestamp": "2026-12-06T02:00:00Z", "entrypoint": entrypoint, "permissionMode": "acceptEdits",
             "message": ["role": "user", "content": "@\"\(img.path)\" R1 split_bill. R2 errors. Design decision: Decimal only."]],
            ["type": "assistant", "uuid": "a1", "message": ["model": "claude-opus-5-5", "content": [["type": "text", "text": "R1 done, R2 next"],
                                                                                                   ["type": "tool_use", "name": "Write", "input": [:]]]]],
            ["type": "user", "uuid": "u2", "message": ["content": [["type": "tool_result", "content": "ok"]]]],
            ["type": "user", "uuid": "u3", "message": ["content": [["type": "text", "text": "Follow-up: button must be orange"],
                                                                   ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "iVBORw0K"]]]]],
            ["type": "user", "uuid": "n1", "origin": ["kind": "task-notification"], "message": ["content": "a background task ended"]],
            ["type": "user", "uuid": "c1", "isCompactSummary": true, "message": ["content": "summary of earlier work"]],
            Self.limitRecord(),
            ["type": "user", "uuid": "m1", "isMeta": true, "message": ["content": "meta"]],
            ["type": "user", "uuid": "s1", "isSidechain": true, "message": ["content": "subagent"]],
        ]
        let url = tmp.appendingPathComponent("\(session).jsonl")
        try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The record Claude Code 2.1.333 writes when a plan limit stops a turn (shape from real ones; values made up).
    static func limitRecord(at: Date = Date(), type: String = "five_hour", resets: Date = Date().addingTimeInterval(5000)) -> [String: Any] {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["type": "assistant", "uuid": "e1", "timestamp": f.string(from: at), "error": "rate_limit", "isApiErrorMessage": true, "apiErrorStatus": 429,
                "quotaLimits": ["status": "rejected", "resetsAt": Int(resets.timeIntervalSince1970), "rateLimitType": type, "isUsingOverage": false],
                "message": ["model": "<synthetic>", "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 4:50am (Europe/Paris)"]]]]
    }

    func newTask(owner: ContinuityOwner = .claude, entrypoint: String? = "claude-desktop", resets: Date? = nil) throws -> ContinuityTask {
        let t = ContinuityTask(id: "cp-\(UUID().uuidString.prefix(6))", project: root, claudeSession: "sess-1",
                               claudeTranscript: try transcript(entrypoint: entrypoint ?? "cli").path, claudeEntrypoint: entrypoint,
                               owner: owner, state: .active, limitKind: "five_hour", limitConfirmed: true, claudeResetsAt: resets,
                               created: Date(), updated: Date())
        try store.insert(t)
        return t
    }

    // MARK: classification (part 3)

    func snap(_ five: Double?, _ seven: Double?, ahead: TimeInterval = 3600) -> LimitSnapshot {
        LimitSnapshot(session: "s", fiveHourPercent: five, fiveHourResets: Date().addingTimeInterval(ahead),
                            sevenDayPercent: seven, sevenDayResets: Date().addingTimeInterval(ahead * 30))
    }

    func testLimitClassification() {
        let five = LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(100, 40))
        XCTAssertTrue(five.confirmed); XCTAssertEqual(five.kind, .fiveHour)
        let both = LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(100, 100))
        XCTAssertEqual(both.kind, .fiveHourAndSevenDay)
        XCTAssertEqual(both.resetsAt, snap(100, 100).sevenDayResets.map { _ in both.resetsAt! })   // the later reset wins
        XCTAssertGreaterThan(both.resetsAt!.timeIntervalSinceNow, 86400)
        let near = LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(95, 99))
        XCTAssertFalse(near.confirmed, "near full is not proof: a passing 429 looks the same")
        let bare = LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(20, 10))
        XCTAssertFalse(bare.confirmed); XCTAssertNil(bare.resetsAt); XCTAssertEqual(bare.kind, .rateLimitUnconfirmed)
        XCTAssertEqual(LimitVerdict.classify(error: "rate_limit", details: "You've hit your weekly limit", snapshot: nil).kind, .sevenDayUnconfirmed)
        XCTAssertEqual(LimitVerdict.classify(error: "rate_limit", details: "Opus limit reached", snapshot: nil).kind, .modelLimitUnconfirmed)
        XCTAssertFalse(LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(100, nil, ahead: -5)).confirmed, "a passed reset is stale")
        let others: [(String, LimitVerdict.Kind)] = [("authentication_failed", .authFailure), ("account_on_hold", .accountRestriction),
            ("oauth_org_not_allowed", .accountRestriction), ("server_error", .outageOrCapacity), ("billing_error", .billing),
            ("max_output_tokens", .outputLimit), ("unknown", .unknown)]
        for (e, k) in others {
            let v = LimitVerdict.classify(error: e, details: "", snapshot: snap(100, 100))
            XCTAssertEqual(v.kind, k); XCTAssertFalse(v.isUsageLimit)
        }
        XCTAssertEqual(LimitVerdict.classify(error: "invalid_request", details: "prompt is too long", snapshot: nil).kind, .contextExhausted)
    }

    func testStatusLineSnapshotParsing() {
        let s = LimitSnapshot.fromStatusLine(["session_id": "x", "model": ["id": "claude-opus-5-5"],
            "rate_limits": ["five_hour": ["used_percentage": 97.5, "resets_at": 1796564368], "seven_day": ["used_percentage": 12, "resets_at": 1797000000]]])!
        XCTAssertEqual(s.fiveHourPercent, 97.5); XCTAssertEqual(s.fiveHourResets, Date(timeIntervalSince1970: 1796564368)); XCTAssertEqual(s.model, "claude-opus-5-5")
    }

    // MARK: authorization (part 8)

    func testAuthorizationIsCanonicalAndExplicit() throws {
        let c = config()
        XCTAssertNotNil(c.project(containing: project.appendingPathComponent("sub/dir").path))
        XCTAssertNil(c.project(containing: tmp.path))
        XCTAssertNil(c.project(containing: root + "-other"), "a sibling with a shared prefix is not inside")
        let link = tmp.appendingPathComponent("sneaky"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tmp)
        XCTAssertNil(c.project(containing: link.path), "a symlink to the parent does not count as the project")
        var empty = ContinuityConfig()
        XCTAssertThrowsError(try empty.authorize(ContinuityProject(path: NSHomeDirectory())))
        XCTAssertThrowsError(try empty.authorize(ContinuityProject(path: "/")))
        XCTAssertFalse(ContinuityProject(path: root, shareWith: []).mayShareWithCodex)
    }

    // MARK: context (part 5)

    func testTranscriptContextKeepsExactPromptsAndImages() throws {
        let c = try TranscriptContext.read(transcript: try transcript(), attachmentsDir: tmp.appendingPathComponent("att"))
        XCTAssertEqual(c.prompts.map(\.text), ["@\"\(tmp.path)/uploads/ui-ref.png\" R1 split_bill. R2 errors. Design decision: Decimal only.",
                                               "Follow-up: button must be orange"])
        XCTAssertEqual(c.attachments.count, 2)
        XCTAssertTrue(c.attachments.allSatisfy { $0.isImage && FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(c.lastAssistantText, "R1 done, R2 next"); XCTAssertEqual(c.toolUseCounts, ["Write": 1])
        XCTAssertEqual(c.entrypoint, "claude-desktop"); XCTAssertEqual(c.model, "claude-opus-5-5"); XCTAssertEqual(c.lastEventId, "u3")
    }

    // MARK: workspace (part 9)

    func testSnapshotNeverTouchesTreeIndexOrStash() async throws {
        try await sh("echo two > a.txt && git add a.txt && echo new > untracked.txt")
        let before = try await sh("git status --porcelain && git stash list && git rev-parse HEAD")
        let sha = try await WorkspaceSnapshot.take(project: project, task: "t1", label: "x")
        let after = try await sh("git status --porcelain && git stash list && git rev-parse HEAD")
        XCTAssertEqual(after, before)
        let tree = try await sh("git ls-tree -r --name-only \(sha)")
        XCTAssertTrue(tree.contains("untracked.txt"))
    }

    func testSnapshotRefusesDuringMerge() async throws {
        try await sh("touch .git/MERGE_HEAD")
        do { _ = try await WorkspaceSnapshot.take(project: project, task: "t", label: "x"); XCTFail("must refuse") }
        catch { XCTAssertTrue("\(error)".contains("merge")) }
    }

    // MARK: ownership (parts 9, 10)

    func testOwnershipIsCompareAndSwap() throws {
        let t = try newTask()
        XCTAssertTrue(try store.transfer(t.id, from: .claude, to: .transferring))
        XCTAssertFalse(try store.transfer(t.id, from: .claude, to: .transferring), "a second handoff must lose")
        var u = try store.continuityTask(t.id)!; u.codexThread = "thread-9"; u.owner = .claude   // owner is not changed by update()
        try store.update(u)
        let back = try store.continuityTask(t.id)!
        XCTAssertEqual(back.owner, .transferring); XCTAssertEqual(back.codexThread, "thread-9"); XCTAssertEqual(back.claudeSession, "sess-1")
    }

    func hooks(_ c: ContinuityConfig, started: Box<[String]> = Box([])) -> ContinuityHooks {
        var h = ContinuityHooks(config: c, openStore: { [store] in store! })
        h.startHandoff = { started.value.append($0) }
        h.returnWaitSeconds = 1
        return h
    }

    func call(_ h: ContinuityHooks, _ event: String, _ o: [String: Any]) async -> [String: Any]? {
        var o = o; o["cwd"] = o["cwd"] ?? root
        guard let s = await h.handle(event, input: try! JSONSerialization.data(withJSONObject: o)) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
    }

    func testClaudeCannotWriteWhileCodexOwnsTheFolder() async throws {
        let h = hooks(config())
        _ = try newTask(owner: .codex)
        let deny = await call(h, "pre-tool-use", ["tool_name": "Edit"])
        XCTAssertEqual((deny?["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String, "deny")
        for tool in ["Bash", "Write", "mcp__x__write", "NotebookEdit"] { let o = await call(h, "pre-tool-use", ["tool_name": tool]); XCTAssertNotNil(o, tool) }
        let read = await call(h, "pre-tool-use", ["tool_name": "Read"])
        XCTAssertNil(read)
        let outside = await call(h, "pre-tool-use", ["tool_name": "Edit", "cwd": tmp.path])
        XCTAssertNil(outside, "outside the project nothing is enforced")
    }

    func testStopFailureStartsHandoffOnlyWhenConfirmedAndConsented() async throws {
        let started = Box<[String]>([])
        let tp = tmp.appendingPathComponent("none.jsonl").path
        let ev: [String: Any] = ["session_id": "sess-1", "transcript_path": tp, "error": "rate_limit"]
        // 1. bare rate_limit: recorded, no handoff
        _ = await call(hooks(config(), started: started), "stop-failure", ev)
        XCTAssertEqual(started.value.count, 0)
        // 2. confirmed by the status line
        try store.saveSnapshot(LimitSnapshot(session: "sess-1", fiveHourPercent: 100, fiveHourResets: Date().addingTimeInterval(3600)))
        _ = await call(hooks(config(), started: started), "stop-failure", ev)
        XCTAssertEqual(started.value.count, 1)
        let t = try store.openContinuityTask(project: root)!
        XCTAssertEqual(t.limitKind, "five_hour"); XCTAssertTrue(t.limitConfirmed); XCTAssertNotNil(t.claudeResetsAt)
        // 3. no consent: no handoff
        let s2 = Box<[String]>([])
        _ = await call(hooks(config { $0.shareWith = [] }, started: s2), "stop-failure", ev)
        _ = await call(hooks(config { $0.autoFallback = false }, started: s2), "stop-failure", ev)
        XCTAssertEqual(s2.value.count, 0)
        // 4. an unrelated project: nothing recorded at all
        _ = await call(hooks(config(), started: s2), "stop-failure", ev.merging(["cwd": tmp.path]) { $1 })
        XCTAssertEqual(try store.continuityTasks().count, 1)
    }

    func testCodexSummaryIsInjectedOnceAndOnlyIntoTheOriginalSession() async throws {
        var t = try newTask(owner: .none); t.codexSummary = "Codex did R3"; try store.update(t)
        let h = hooks(config())
        let other = await call(h, "user-prompt-submit", ["session_id": "someone-else", "prompt": "hi"])
        XCTAssertTrue(((other?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String)?.contains("another Claude session") == true)
        let mine = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "continue"])
        XCTAssertEqual((mine?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String, "Codex did R3")
        let again = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "again"])
        XCTAssertNil(again)
        XCTAssertEqual(try store.continuityTask(t.id)!.owner, .claude)
    }

    func testPromptWhileClaudeIsStillOutDoesNotDisturbCodex() async throws {
        let t = try newTask(owner: .codex, resets: Date().addingTimeInterval(3600))
        let out = await call(hooks(config()), "user-prompt-submit", ["session_id": "sess-1", "prompt": "are you there?"])
        XCTAssertEqual(out?["decision"] as? String, "block"); XCTAssertTrue((out?["reason"] as? String)?.contains("1h 0m") == true)
        XCTAssertFalse(try store.continuityTask(t.id)!.returnRequested)
        let command = await call(hooks(config()), "user-prompt-submit", ["session_id": "sess-1", "prompt": "/crosspoint:status"])
        XCTAssertNil(command, "the plugin's own commands always get through")
        let other = await call(hooks(config()), "user-prompt-submit", ["session_id": "someone-else", "prompt": "hi"])
        XCTAssertNil(other?["decision"], "another session may still talk and read")
    }

    func testPromptAfterTheResetAsksCodexToHandBackAndWaits() async throws {
        let t = try newTask(owner: .codex, resets: Date().addingTimeInterval(-5))
        let out = await call(hooks(config()), "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])
        XCTAssertEqual(out?["decision"] as? String, "block", "Codex did not hand back within the wait: the prompt waits")
        XCTAssertTrue(try store.continuityTask(t.id)!.returnRequested)
        let manual = await call(hooks(config { $0.returnPolicy = .manual }), "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])
        XCTAssertTrue((manual?["reason"] as? String)?.contains("/crosspoint:switch claude") == true)
    }

    func testClaudeContinuingWithoutAPromptHookStillReadsTheSummaryFirst() async throws {
        var t = try newTask(owner: .none); t.codexSummary = "Codex did R3"; t.state = .codexDone; try store.update(t)
        let h = hooks(config())
        let first = await call(h, "pre-tool-use", ["tool_name": "Edit", "session_id": "sess-1"])
        let hook = first?["hookSpecificOutput"] as? [String: Any]
        XCTAssertEqual(hook?["permissionDecision"] as? String, "deny"); XCTAssertTrue((hook?["permissionDecisionReason"] as? String)?.contains("Codex did R3") == true)
        let second = await call(h, "pre-tool-use", ["tool_name": "Edit", "session_id": "sess-1"])
        XCTAssertNil(second, "the same edit goes through the second time")
        XCTAssertEqual(try store.continuityTask(t.id)!.owner, .claude)
    }

    func testASecondSessionsLimitNeverDisturbsRunningWork() async throws {
        let t = try newTask(owner: .codex), started = Box<[String]>([])
        _ = await call(hooks(config(), started: started), "stop-failure", ["session_id": "sess-2", "transcript_path": t.claudeTranscript!, "error": "rate_limit"])
        XCTAssertEqual(started.value, []); XCTAssertEqual(try store.continuityTasks().count, 1)
        XCTAssertEqual(try store.continuityTask(t.id)!.owner, .codex)
    }

    func testDesktopStyleLimitIsConfirmedFromClaudesOwnRecord() async throws {
        let started = Box<[String]>([]), tp = try transcript().path   // no status line at all
        _ = await call(hooks(config(), started: started), "stop-failure", ["session_id": "sess-1", "transcript_path": tp, "error": "rate_limit", "last_assistant_message": "You've hit your 5-hour limit"])
        XCTAssertEqual(started.value.count, 1)
        let t = try store.openContinuityTask(project: root)!
        XCTAssertEqual(t.limitKind, "five_hour"); XCTAssertEqual(t.claudeResetsAt!.timeIntervalSinceNow, 5000, accuracy: 10); XCTAssertFalse(t.simulated)
    }

    func testLimitMessageTimes() {
        let f = ISO8601DateFormatter(), now = f.date(from: "2026-12-05T17:48:31Z")!
        func at(_ s: String) -> String? { ClaudeLimitNotice.fromMessage(s, now: now).map { "\($0.kind.rawValue) \(f.string(from: $0.resetsAt))" } }
        XCTAssertEqual(at("You've hit your 5-hour limit · resets 9:10pm (Europe/Paris)"), "five_hour 2026-12-05T20:10:00Z")
        XCTAssertEqual(at("You've hit your session limit · resets 4am (Europe/Paris)"), "five_hour 2026-12-06T03:00:00Z")
        XCTAssertEqual(at("You've hit your weekly limit · resets Dec 9, 12am (UTC)"), "seven_day 2026-12-09T00:00:00Z")
        XCTAssertEqual(at("You've hit your Opus limit · resets 3am (UTC)"), "model_limit 2026-12-06T03:00:00Z")
        XCTAssertNil(at("API Error: Rate limit reached")); XCTAssertNil(at("You've hit your 5-hour limit · resets 4am (Not/AZone)"))
        XCTAssertNil(ClaudeLimitNotice.fromRecord(Self.limitRecord(resets: Date().addingTimeInterval(-3600)), now: Date()), "an old limit is not a current one")
        let both = LimitVerdict.classify(error: "rate_limit", details: "", snapshot: snap(50, 100), notice: .init(kind: .fiveHour, resetsAt: Date().addingTimeInterval(60), source: "x"))
        XCTAssertEqual(both.kind, .fiveHourAndSevenDay); XCTAssertGreaterThan(both.resetsAt!.timeIntervalSinceNow, 86400, "overlapping windows: the later reset")
    }

    // MARK: the round trip with a fake Codex (parts 6, 10, 11)

    let told = Box<[String]>([])
    static let claudeOK: @Sendable ([String], URL, @escaping @Sendable (Int32) -> Void) async throws -> ProcessOutput = { _, _, _ in
        ProcessOutput(status: 0, stdout: #"{"session_id":"sess-1","is_error":false,"num_turns":3}"#, stderr: "", timedOut: false) }

    func runner(_ mode: String, claude: @escaping @Sendable ([String], URL, @escaping @Sendable (Int32) -> Void) async throws -> ProcessOutput = ContinuityTests.claudeOK,
                edit: (inout ContinuityProject) -> Void = { _ in }) throws -> (ContinuityRunner, URL) {
        let (f, log) = try FakeCodex.make(mode: mode, dir: tmp)
        var r = ContinuityRunner(store: store, config: config(edit), codex: f, claude: claude)
        r.pollSeconds = 0.2; r.pickupSeconds = 2; r.notify = { [told] title, _ in told.value.append(title) }; r.start = { _ in }
        return (r, log)
    }

    func testNoQuotaReadingMeansNoWorkStarts() async throws {
        let t = try newTask()
        let (r, log) = try runner("noquota")
        do { _ = try await r.handoffToCodex(t.id); XCTFail("work started without knowing the plan has room") } catch { XCTAssertTrue("\(error.localizedDescription)".contains("purchased credits"), "\(error)") }
        let methods = FakeCodex.requests(log).compactMap { $0["method"] as? String }
        XCTAssertFalse(methods.contains("thread/resume"), "no thread was opened: \(methods)"); XCTAssertFalse(methods.contains("turn/start"))
    }

    func testHandoffToCodexUsesTheImporterAndKeepsTheMapping() async throws {
        let t = try newTask()
        try await sh("echo claude-work > b.txt")
        let (r, log) = try runner("ok")
        let done = try await r.handoffToCodex(t.id)
        XCTAssertEqual(done.state, .codexDone); XCTAssertEqual(done.owner, ContinuityOwner.none); XCTAssertEqual(done.codexThread, "thread-1")
        XCTAssertEqual(done.claudeSession, "sess-1", "the original Claude session id is kept for the return")
        let req = FakeCodex.requests(log)
        let methods = req.compactMap { $0["method"] as? String }
        XCTAssertEqual(Array(methods.prefix(6)), ["initialize", "initialized", "account/read", "account/rateLimits/read", "externalAgentConfig/import", "thread/resume"])
        let imp = req.first { $0["method"] as? String == "externalAgentConfig/import" }!
        XCTAssertTrue("\(imp)".contains("SESSIONS")); XCTAssertTrue("\(imp)".contains(t.claudeTranscript!))
        let resume = req.first { $0["method"] as? String == "thread/resume" }!["params"] as! [String: Any]
        XCTAssertEqual(resume["sandbox"] as? String, "workspace-write"); XCTAssertEqual(resume["approvalPolicy"] as? String, "never")
        let input = (req.first { $0["method"] as? String == "turn/start" }!["params"] as! [String: Any])["input"] as! [[String: Any]]
        let brief = input[0]["text"] as! String
        XCTAssertTrue(brief.contains("R1 split_bill. R2 errors. Design decision: Decimal only."), "exact owner words")
        XCTAssertTrue(brief.contains("Follow-up: button must be orange")); XCTAssertTrue(brief.contains("b.txt"))
        XCTAssertEqual(input.filter { $0["type"] as? String == "localImage" }.count, 2, "both reference images go to Codex")
        XCTAssertEqual(done.claudeModel, "claude-opus-5-5", "the error record's placeholder model is never used"); XCTAssertFalse(brief.contains("hit your 5-hour limit"))
        XCTAssertEqual(told.value.count, 2, "one notification when Codex starts and one when it stops")
        XCTAssertTrue(done.codexSummary!.contains("codex-made.txt")); XCTAssertTrue(done.codexSummary!.contains("DONE: R3, R4"))
        let status = try await sh("git status --porcelain"), count = try await sh("git rev-list --count HEAD")
        XCTAssertTrue(status.contains("codex-made.txt"), "Codex's work stays in the folder, uncommitted")
        XCTAssertEqual(count.trimmingCharacters(in: .whitespacesAndNewlines), "1", "nothing committed")
    }

    func testPlanModeMapsToReadOnlyCodex() async throws {
        var t = try newTask(); t.claudePermissionMode = "plan"; try store.update(t)
        let (r, log) = try runner("ok")
        try await r.handoffToCodex(t.id)
        let resume = FakeCodex.requests(log).first { $0["method"] as? String == "thread/resume" }!["params"] as! [String: Any]
        XCTAssertEqual(resume["sandbox"] as? String, "read-only", "fallback is never more permissive than Claude was")
    }

    func testCodexOnAnAPIKeyIsRefused() async throws {
        let t = try newTask()
        let (r, log) = try runner("apikey")
        do { try await r.handoffToCodex(t.id); XCTFail("must refuse") } catch { XCTAssertTrue(error is BillingRefused) }
        XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/start" }, "no Codex work on metered billing")
        let after = try store.continuityTask(t.id)!
        XCTAssertEqual(after.owner, .claude); XCTAssertEqual(after.state, .handoffFailed)
    }

    func testBothExhaustedParksTheTask() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(3600))
        let (r, log) = try runner("exhausted")
        let parked = try await r.handoffToCodex(t.id)
        XCTAssertEqual(parked.state, .parked); XCTAssertEqual(parked.owner, .claude)
        XCTAssertEqual(parked.codexResetsAt, Date(timeIntervalSince1970: 4102444800))
        XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "externalAgentConfig/import" })
    }

    func testFailedImportLeavesRecoverableState() async throws {
        let t = try newTask()
        let (r, _) = try runner("importfail")
        do { try await r.handoffToCodex(t.id); XCTFail("must fail") } catch {}
        let after = try store.continuityTask(t.id)!
        XCTAssertEqual(after.owner, .claude); XCTAssertEqual(after.state, .handoffFailed)
        XCTAssertNotNil(after.checkpointClaude, "the snapshot of Claude's work is kept")
        let refs = try await sh("git for-each-ref refs/crosspoint")
        XCTAssertTrue(refs.contains(t.id))
    }

    func testClaudeBackMidTurnSteersCodexToACheckpoint() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(0.5))
        let (r, log) = try runner("slow")
        let done = try await r.handoffToCodex(t.id)
        XCTAssertTrue(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/steer" })
        XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/interrupt" })
        XCTAssertTrue(done.codexSummary!.contains("NOT DONE: R4"))
        XCTAssertEqual(done.state, .codexStopped, "a safe point is not the same as finished")
    }

    func testImmediatePolicyInterruptsCodex() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(0.5))
        let (r, log) = try runner("slow", edit: { $0.returnPolicy = .immediate })
        let done = try await r.handoffToCodex(t.id)
        XCTAssertTrue(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/interrupt" })
        XCTAssertEqual(done.state, .codexStopped)
    }

    func testReturnResumesTheOriginalSessionWithTheDelta() async throws {
        var t = try newTask(owner: .none, entrypoint: "sdk-cli", resets: Date().addingTimeInterval(-1))
        t.codexSummary = "[CrossPoint] Codex did R3"; t.state = .codexDone; try store.update(t)
        let seen = Box<[String]>([])
        let (r, _) = try runner("ok", claude: { args, _, _ in seen.value = args; return ProcessOutput(status: 0, stdout: #"{"session_id":"sess-1"}"#, stderr: "", timedOut: false) })
        try await r.returnToClaude(t.id)
        XCTAssertEqual(Array(seen.value.prefix(4)), ["--resume", "sess-1", "-p", "[CrossPoint] Codex did R3"])
        let after = try store.continuityTask(t.id)!
        XCTAssertEqual(after.owner, .claude); XCTAssertTrue(after.deliveredToClaude)
    }

    func testReturnWaitsForTheReportedResetAndBacksOffIfStillLimited() async throws {
        var t = try newTask(owner: .none, entrypoint: "sdk-cli", resets: Date().addingTimeInterval(3600))
        t.codexSummary = "x"; try store.update(t)
        let calls = Counter()
        let (r, _) = try runner("ok", claude: { _, _, _ in calls.bump(); return ProcessOutput(status: 1, stdout: #"{"session_id":"sess-1","is_error":true,"num_turns":1,"result":"You've hit your 5-hour limit"}"#, stderr: "", timedOut: false) })
        do { try await r.returnToClaude(t.id); XCTFail("too early") } catch {}
        XCTAssertEqual(calls.value, 0, "no probing before the reported reset")
        try await r.returnToClaude(t.id, force: true)
        let after = try store.continuityTask(t.id)!
        XCTAssertEqual(after.owner, ContinuityOwner.none); XCTAssertFalse(after.deliveredToClaude)
        XCTAssertGreaterThan(after.claudeResetsAt!.timeIntervalSinceNow, 600, "backs off instead of retrying at once")
    }

    // MARK: scheduler (parts 4, 11)

    func scheduler(_ r: ContinuityRunner, _ begun: Box<[String]> = Box([])) -> ContinuityScheduler {
        var s = ContinuityScheduler(store: store, runner: r)
        s.start = { begun.value.append("\($0) \($1)") }
        return s
    }

    func testRecoveryFollowsTheProcessNotTheClock() async throws {
        let a = try newTask(owner: .transferring), b = try newTask(owner: .codex, resets: Date().addingTimeInterval(3600)), c = try newTask(owner: .returning), alive = try newTask(owner: .codex)
        // Last touched hours ago (the computer slept), but its process still holds the lock.
        try store.execute("UPDATE continuity_tasks SET updated=updated-90000", [])
        let lock = try RunLock.acquire(alive.id); XCTAssertNotNil(lock)
        let (r, _) = try runner("ok")
        let acts = await scheduler(r).tick()
        XCTAssertEqual(Set(acts.map(\.what)), ["recovered-transfer", "recovered-codex", "continue-codex", "recovered-return"], "and the next step follows at once")
        XCTAssertEqual(try store.continuityTask(a.id)!.owner, .claude)
        XCTAssertEqual(try store.continuityTask(b.id)!.owner, ContinuityOwner.none); XCTAssertNotNil(try store.continuityTask(b.id)!.codexSummary)
        XCTAssertEqual(try store.continuityTask(c.id)!.owner, ContinuityOwner.none); XCTAssertFalse(try store.continuityTask(c.id)!.deliveredToClaude)
        XCTAssertEqual(try store.continuityTask(alive.id)!.owner, .codex, "never a second writer after sleep")
        withExtendedLifetime(lock) {}
    }

    func testALeftoverWorkerIsStoppedBeforeTheFolderIsFreed() async throws {
        let t = try newTask(owner: .codex), p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["60"]; try p.run()
        try Home.makePrivate(Home.task(t.id)); WorkerProcess(pid: p.processIdentifier)!.save(t.id)
        let (r, _) = try runner("ok")
        await scheduler(r).tick()
        p.waitUntilExit()   // would hang for a minute if it was left running
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
        // A recycled pid (same number, another start time) is never touched.
        let q = Process(); q.executableURL = URL(fileURLWithPath: "/bin/sleep"); q.arguments = ["60"]; try q.run()
        var w = WorkerProcess(pid: q.processIdentifier)!; w.started -= 100; w.save(t.id)
        XCTAssertTrue(WorkerProcess.stopLeftover(t.id)); XCTAssertTrue(q.isRunning); q.terminate()
    }

    func testCodexDyingMidTurnIsContinuedInTheSameThreadAndBounded() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(3600))
        try store.log(t.id, "claude.stop_failure")
        _ = try? await runner("dies").0.run(t.id)
        var now = try store.continuityTask(t.id)!
        XCTAssertEqual(now.owner, ContinuityOwner.none); XCTAssertEqual(now.state, .codexInterrupted); XCTAssertTrue(now.codexSummary!.contains("codex-made.txt"))
        let begun = Box<[String]>([]), (ok, log) = try runner("ok")
        await scheduler(ok, begun).tick()
        XCTAssertEqual(begun.value, ["run \(t.id)"])
        now = try await ok.run(t.id)
        XCTAssertEqual(now.state, .codexDone)
        let methods = FakeCodex.requests(log).compactMap { $0["method"] as? String }
        XCTAssertFalse(methods.contains("externalAgentConfig/import"), "no second import"); XCTAssertTrue(methods.contains("thread/resume"))
        try store.setState(t.id, .codexInterrupted); for _ in 0..<3 { try store.log(t.id, "codex.continue") }
        await scheduler(ok, begun).tick()
        XCTAssertEqual(begun.value.count, 1, "automatic tries are bounded")
    }

    func testCodexIsStoppedWhenItsIncludedUsageRunsOut() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(3600))
        var (r, log) = try runner("runsout"); r.limitCheckSeconds = 0.3
        let end = try await r.run(t.id)
        XCTAssertTrue(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/interrupt" }, "stopped before any purchased credits")
        XCTAssertEqual(end.state, .codexInterrupted); XCTAssertEqual(end.codexResetsAt, Date(timeIntervalSince1970: 4102444800))
        let begun = Box<[String]>([]); await scheduler(r, begun).tick()
        XCTAssertEqual(begun.value, [], "waits for a reset")
    }

    func testPreferringCodexKeepsTheWorkThere() async throws {
        let t = try newTask(resets: Date().addingTimeInterval(-1))
        let (r, log) = try runner("ok", edit: { $0.preferred = .codex; $0.codexModel = "gpt-test" })
        try await r.run(t.id)
        XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/steer" })
        let resume = FakeCodex.requests(log).first { $0["method"] as? String == "thread/resume" }!["params"] as! [String: Any]
        XCTAssertEqual(resume["model"] as? String, "gpt-test")
    }

    func testReturnThatRunsOutAgainGoesBackToCodexOnlyIfClaudeWorked() async throws {
        var t = try newTask(owner: .none, entrypoint: "sdk-cli", resets: Date().addingTimeInterval(-1)); t.codexSummary = "x"; t.state = .codexDone; t.claudePermissionMode = "acceptEdits"; try store.update(t)
        let seen = Box<[String]>([]), begun = Box<[String]>([])
        var (r, _) = try runner("ok", claude: { a, _, _ in seen.value = a; return ProcessOutput(status: 1, stdout: #"{"session_id":"sess-1","is_error":true,"num_turns":9,"result":"You've hit your weekly limit · resets 3am (UTC)"}"#, stderr: "", timedOut: false) })
        r.start = { begun.value.append($0) }
        let after = try await r.returnToClaude(t.id)
        XCTAssertEqual(after.owner, .claude); XCTAssertEqual(after.limitKind, "seven_day"); XCTAssertEqual(begun.value, [t.id])
        XCTAssertTrue(seen.value.contains("acceptEdits"), "the session's own permission mode")
    }

    func testFailedReturnIsNotCountedAsDelivered() async throws {
        var t = try newTask(owner: .none, entrypoint: "sdk-cli"); t.codexSummary = "x"; try store.update(t)
        let (r, _) = try runner("ok", claude: { _, _, _ in ProcessOutput(status: 1, stdout: "", stderr: "No conversation found", timedOut: false) })
        let after = try await r.returnToClaude(t.id)
        XCTAssertEqual(after.owner, ContinuityOwner.none); XCTAssertFalse(after.deliveredToClaude)
    }

    func testBothOutThenWhoeverIsBackFirst() async throws {
        var a = try newTask(resets: Date().addingTimeInterval(-1)); a.state = .parked; try store.update(a)
        var b = try newTask(resets: Date().addingTimeInterval(9000)); b.state = .parked; b.codexResetsAt = Date().addingTimeInterval(-1); try store.update(b)
        let begun = Box<[String]>([]), (r, _) = try runner("ok")
        let acts = await scheduler(r, begun).tick()
        XCTAssertEqual(Set(acts.map(\.what)), ["unparked-claude", "unparked-codex"]); XCTAssertEqual(begun.value, ["run \(b.id)"])
    }

    func testSchedulerReturnsHeadlessAndNotifiesOpenSessionsOnce() async throws {
        func done(_ ep: String, _ r: Double) throws -> ContinuityTask {
            var t = try newTask(owner: .none, entrypoint: ep, resets: Date().addingTimeInterval(r)); t.state = .codexDone; t.codexSummary = "s"; try store.update(t); return t
        }
        let h = try done("sdk-cli", -1), d = try done("claude-desktop", -1), later = try done("sdk-cli", 3600)
        let begun = Box<[String]>([]), (r, _) = try runner("ok"), s = scheduler(r, begun)
        let first = await s.tick()
        XCTAssertEqual(begun.value, ["return \(h.id)"]); XCTAssertTrue(first.contains(.init(task: d.id, what: "notified")))
        XCTAssertFalse(first.contains { $0.task == later.id }, "Codex finished early: nothing happens before Claude's reset")
        _ = await s.tick()
        XCTAssertEqual(told.value.count, 1, "one notification only")
        XCTAssertEqual(try store.continuityTask(d.id)!.owner, ContinuityOwner.none, "an open session is never driven from outside")
    }

    // MARK: installer (part 12)

    func testStatusLineIsChainedAndPutBackExactly() async throws {
        let url = project.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = #"{"permissions":{"allow":["Bash(ls)"]},"statusLine":{"type":"command","command":"cat > /dev/null; echo mine","padding":2},"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"mine"}]}]}}"#
        try original.write(to: url, atomically: true, encoding: .utf8)
        let before = try ContinuityInstaller.read(url) as NSDictionary
        let prev = try ContinuityInstaller.installStatusLine(root: root)
        XCTAssertNil(try ContinuityInstaller.installStatusLine(root: root), "running setup twice does not treat our own line as the owner's")
        XCTAssertEqual((try ContinuityInstaller.read(url)["statusLine"] as? [String: Any])?["padding"] as? Int, 2)
        var t = try newTask(owner: .codex, resets: Date().addingTimeInterval(4200)); t.state = .codexWorking; try store.update(t)
        let input = try JSONSerialization.data(withJSONObject: ["cwd": root, "session_id": "s", "rate_limits": ["five_hour": ["used_percentage": 41, "resets_at": Date().timeIntervalSince1970 + 3600]]])
        let shown = await StatusView.statusLine(input: input, config: config { $0.previousStatusLine = prev }, store: store)
        XCTAssertEqual(shown, "mine\nCrossPoint: Codex is working · Claude back in 1h 10m")
        XCTAssertEqual(try store.latestSnapshot()?.fiveHourPercent, 41)
        try ContinuityInstaller.removeStatusLine(root: root, previous: prev)
        XCTAssertEqual(try ContinuityInstaller.read(url) as NSDictionary, before)
    }

    func testOwnersGlobalStatusLineIsKept() async throws {
        try ContinuityInstaller.write(["statusLine": ["type": "command", "command": "echo global"]], Home.claude.appendingPathComponent("settings.json"))
        XCTAssertNil(try ContinuityInstaller.installStatusLine(root: root))
        let shown = await StatusView.statusLine(input: Data(#"{"cwd":"\#(root)","session_id":"s"}"#.utf8), config: config(), store: store)
        XCTAssertEqual(shown, "global")
        try ContinuityInstaller.removeStatusLine(root: root, previous: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".claude").path), "nothing of ours is left")
    }

    // MARK: setup and consent

    func testSetupAsksBeforeAnythingIsShared() async throws {
        let ctx = Commands.Context(cwd: root, session: "sess-1", fromClaudeCode: true)
        let (ask, _) = await Commands.run("setup", [], ctx)
        XCTAssertTrue(ask.contains("--share codex")); XCTAssertTrue(ask.contains("OpenAI"))
        XCTAssertTrue(ContinuityConfig.load().projects.isEmpty, "asking changes nothing"); XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(".claude").path))
        let (on, code) = await Commands.run("setup", ["--share", "codex", "--return", "finish", "--prefer", "claude", "--claude-model", "sonnet", "--service", "off"], ctx)
        XCTAssertEqual(code, 0, on)
        var p = ContinuityConfig.load().projects[0]
        XCTAssertTrue(p.mayShareWithCodex); XCTAssertEqual(p.returnPolicy, .finish); XCTAssertEqual(p.claudeModel, "sonnet")
        _ = await Commands.run("setup", ["--auto", "off", "--service", "off"], ctx)
        p = ContinuityConfig.load().projects[0]
        XCTAssertFalse(p.autoFallback); XCTAssertEqual(p.returnPolicy, .finish, "changing one option keeps the rest")
        _ = await Commands.run("setup", ["--share", "none", "--service", "off"], ctx)
        XCTAssertFalse(ContinuityConfig.load().projects[0].mayShareWithCodex, "consent can be withdrawn")
        let (bad, badCode) = await Commands.run("setup", ["--return", "whenever"], ctx); XCTAssertEqual(badCode, 1, bad)
        let ignored = try await sh("git status --porcelain"); XCTAssertFalse(ignored.contains(".claude"), "our settings cannot be committed by accident")
    }

    func testAnAgentCannotConsent() async throws {
        setenv("CLAUDECODE", "1", 1); defer { unsetenv("CLAUDECODE") }
        let (text, code) = await Commands.run("setup", ["--share", "codex", "--service", "off"], .init(cwd: root))
        XCTAssertEqual(code, 1); XCTAssertTrue(text.contains("cannot agree")); XCTAssertTrue(ContinuityConfig.load().projects.isEmpty)
    }

    func testConsentNeedsTheOwnersClickEvenForForgedHookInput() async throws {
        var ctx = Commands.Context(cwd: root, session: "s", fromClaudeCode: true)   // what forged hook input looks like
        let asked = Box<[String]>([])
        ctx.confirm = { asked.value.append($0); return false }
        let (no, code) = await Commands.run("setup", ["--share", "codex", "--service", "off"], ctx)
        XCTAssertEqual(code, 1, no); XCTAssertTrue(no.contains("not confirmed"), no)
        XCTAssertTrue(ContinuityConfig.load().projects.isEmpty, "nothing changed without the click"); XCTAssertEqual(asked.value.count, 1)
        ctx.confirm = { _ in true }
        let (yes, ycode) = await Commands.run("setup", ["--share", "codex", "--service", "off"], ctx)
        XCTAssertEqual(ycode, 0, yes); XCTAssertTrue(ContinuityConfig.load().projects[0].mayShareWithCodex)
        ctx.confirm = { _ in false }
        let (full, fcode) = await Commands.run("setup", ["--full-access-in-app", "on", "--service", "off"], ctx)
        XCTAssertEqual(fcode, 1, full); XCTAssertFalse(ContinuityConfig.load().projects[0].fullAccessInApp)
        ctx.confirm = { _ in false }
        let (off, ocode) = await Commands.run("setup", ["--share", "none", "--service", "off"], ctx)
        XCTAssertEqual(ocode, 0, off); XCTAssertFalse(ContinuityConfig.load().projects[0].mayShareWithCodex, "withdrawing needs no click")
    }

    func testTypedCommandsAreAnsweredWithoutAModel() async throws {
        let out = await call(hooks(config()), "command", ["command_name": "crosspoint:help", "command_args": "", "session_id": "s"])
        XCTAssertEqual(out?["decision"] as? String, "block"); XCTAssertTrue((out?["reason"] as? String)?.contains("/crosspoint:setup") == true)
        let other = await call(hooks(config()), "command", ["command_name": "someone:else"]); XCTAssertNil(other)
        XCTAssertEqual(Commands.words(#"--share codex "/a b/c" 'd e'"#), ["--share", "codex", "/a b/c", "d e"])
    }

    func testNothingIsRemovedUnderARunningAgent() async throws {
        try config().save(); let t = try newTask(owner: .codex)
        let running = try RunLock.acquire(t.id); XCTAssertNotNil(running)
        let (text, code) = await Commands.run("remove", [], .init(cwd: root)); XCTAssertEqual(code, 1, text)
        let (_, forced) = await Commands.run("remove", ["--force"], .init(cwd: root)); XCTAssertEqual(forced, 0); withExtendedLifetime(running) {}
        XCTAssertEqual(try store.continuityTask(t.id)!.state, .closed); XCTAssertTrue(ContinuityConfig.load().projects.isEmpty)
    }

    func testWorkWhoseProcessDiedDoesNotBlockRemoval() async throws {
        try config().save(); let t = try newTask(owner: .codex)
        let (text, code) = await Commands.run("remove", [], .init(cwd: root)); XCTAssertEqual(code, 0, text)
        XCTAssertEqual(try store.continuityTask(t.id)!.state, .closed)
    }

    func testVeryLongSessionsKeepTheFirstAndLatestMessages() {
        let p = (0..<50).map { TranscriptContext.Prompt(at: nil, text: "\($0) " + String(repeating: "x", count: 5000)) }
        let k = ContinuityRunner.kept(p)
        XCTAssertEqual(k.first?.0, 0); XCTAssertEqual(k.last?.0, 49); XCTAssertEqual(k[1].0, -1); XCTAssertLessThan(k.reduce(0) { $0 + $1.1.text.count }, 100_001)
        XCTAssertEqual(ContinuityRunner.kept(Array(p.prefix(3))).count, 3)
    }

    // MARK: switching by hand, both ways

    /// Hooks, commands and background steps wired to the same fake Codex, as they are in real use.
    func switching(_ mode: String = "ok") throws -> (ContinuityHooks, (String, [String], String) async -> String, URL) {
        try config().save()
        let (r, log) = try runner(mode)
        var h = hooks(config()); h.runner = { _, _ in r }
        let tp = try transcript().path
        let type: (String, [String], String) async -> String = { [root] session, args, raw in
            var a = args
            do { return try await Commands.switchTo(&a, .init(cwd: root, session: session, transcript: tp, permissionMode: "acceptEdits", fromClaudeCode: true, raw: raw),
                                                    start: { _, id in Task.detached { try? await r.run(id) } }) }
            catch { return error.localizedDescription }
        }
        return (h, type, log)
    }
    func injected(_ o: [String: Any]?) -> String { (o?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? "" }
    func say(_ who: String, _ text: String, _ id: String) throws {
        let f = try FileHandle(forWritingTo: tmp.appendingPathComponent("sess-1.jsonl")); f.seekToEndOfFile()
        let content: Any = who == "user" ? text : [["type": "text", "text": text]]
        f.write(Data("\n".utf8) + (try JSONSerialization.data(withJSONObject: ["type": who, "uuid": id, "message": ["content": content]]))); try f.close()
    }

    func testPlainSwitchMovesTheConversationWithoutStartingAModel() async throws {
        let (h, type, log) = try switching()
        let said = await type("sess-1", ["codex"], "codex")
        XCTAssertTrue(said.contains("waiting for you there"), said); XCTAssertTrue(said.contains("codex resume thread-1"))
        let t = try store.openContinuityTask(project: root)!
        XCTAssertEqual(t.owner, ContinuityOwner.none); XCTAssertEqual(t.state, .withCodex); XCTAssertEqual(StatusView.activity(t), "CrossPoint: the conversation is in Codex · send a message here to bring it back")
        let req = FakeCodex.requests(log), methods = req.compactMap { $0["method"] as? String }
        XCTAssertFalse(methods.contains("turn/start"), "no model is called"); XCTAssertTrue(methods.contains("externalAgentConfig/import"))
        let note = "\(req.first { $0["method"] as? String == "thread/inject_items" } ?? [:])"
        XCTAssertTrue(note.contains("Decimal only")); XCTAssertTrue(note.contains("button must be orange")); XCTAssertTrue(note.contains("Wait for the owner"))
        XCTAssertEqual(note.components(separatedBy: "input_image").count - 1, 2, "both reference images travel")

        // Five instructions given to Codex in its own app, then back to the same Claude conversation.
        for i in 1...5 { try FakeCodex.typeInApp(tmp, "app instruction \(i)", "did \(i)") }
        try await sh("echo x > by-codex.txt")
        let back = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "what happened?"]))
        for i in 1...5 { XCTAssertTrue(back.contains("Owner to Codex: app instruction \(i)")); XCTAssertTrue(back.contains("Codex: did \(i)")) }
        XCTAssertTrue(back.contains("by-codex.txt")); XCTAssertTrue(back.contains("npm test (exit 0)")); XCTAssertFalse(back.contains("imported words"), "Claude is not told its own conversation")
        XCTAssertEqual(try store.continuityTask(t.id)!.owner, .claude)
        let again = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "and now?"]); XCTAssertNil(again, "told once")
    }

    func testSwitchWithAnInstructionAndAgainInTheSameThread() async throws {
        let (h, type, log) = try switching()
        let words = "Build it, don't touch \"legacy/\"\nand keep `x` as is"
        let said = await type("sess-1", ["codex", "ignored"], "codex " + words)
        XCTAssertTrue(said.contains("working on your instruction"), said)
        for _ in 0..<50 where try store.openContinuityTask(project: root)!.owner != .none { try await Task.sleep(for: .milliseconds(100)) }
        let first = (FakeCodex.requests(log).first { $0["method"] as? String == "turn/start" }!["params"] as! [String: Any])["input"] as! [[String: Any]]
        XCTAssertEqual(first.count, 1); XCTAssertEqual(first[0]["text"] as? String, words, "word for word")
        func notes() -> [String] { FakeCodex.requests(log).filter { $0["method"] as? String == "thread/inject_items" }.map { x in
            (((x["params"] as! [String: Any])["items"] as! [[String: Any]])[0]["content"] as! [[String: Any]])[0]["text"] as! String } }
        XCTAssertTrue(notes()[0].hasPrefix("[CrossPoint]")); XCTAssertTrue(notes()[0].contains("Decimal only"))
        let one = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "ok"]))
        XCTAssertTrue(one.contains("Owner to Codex: " + words)); XCTAssertTrue(one.contains("DONE: R3, R4")); XCTAssertFalse(one.contains("Do this:"), "our own note is not the owner's words")

        // Claude goes on, then a second trip: the same thread, only what is new.
        try say("user", "Now rename foo to bar", "u10"); try say("assistant", "Renamed foo to bar", "a10")
        let second = await type("sess-1", ["codex", "go"], "codex go on")
        XCTAssertTrue(second.contains("working on your instruction"), second)
        for _ in 0..<50 where try store.openContinuityTask(project: root)!.owner != .none { try await Task.sleep(for: .milliseconds(100)) }
        let req = FakeCodex.requests(log)
        XCTAssertEqual(req.filter { $0["method"] as? String == "externalAgentConfig/import" }.count, 1, "imported once")
        let brief = notes().last!
        XCTAssertTrue(brief.contains("Now rename foo to bar")); XCTAssertTrue(brief.contains("Renamed foo to bar")); XCTAssertFalse(brief.contains("R1 split_bill"), "Codex already knows the earlier part")
        let two = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "ok"]))
        XCTAssertTrue(two.contains("Owner to Codex: go on")); XCTAssertFalse(two.contains("legacy/"), "told once")
    }

    /// Found by the owner in Claude Desktop: the Codex app keeps the lock on a conversation it has open.
    /// `app`: "app" answers, "slow" takes the message and keeps working, "deaf" never takes it.
    func access(_ a: String) throws {
        let managed: ([[String: Any]]) -> [String: Any] = { ["type": "managed", "network": "restricted", "file_system": ["type": "restricted", "entries": [["path": ["type": "special", "value": ["kind": "root"]], "access": "read"]] + $0]] }
        let profile: [String: Any] = a == "full" ? ["type": "disabled"] : managed(a == "folder" ? [["path": ["type": "path", "path": root], "access": "write"], ["path": ["type": "special", "value": ["kind": "slash_tmp"]], "access": "write"]]
                                                                                 : a == "home" ? [["path": ["type": "path", "path": NSHomeDirectory()], "access": "write"]] : [])
        let l = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": ["permission_profile": profile]]])
        try (l + Data([10])).write(to: tmp.appendingPathComponent("rollout.jsonl"))
    }
    func openInApp(_ app: String, _ rights: String = "folder") async throws -> (ContinuityHooks, (String, [String], String) async -> String, URL) {
        let (h, type, log) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        try FakeCodex.typeInApp(tmp, "built in the app", "built")
        let one = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "back"])); XCTAssertTrue(one.contains("built in the app"))
        try Data(app.utf8).write(to: tmp.appendingPathComponent("held")); try access(rights)
        return (h, type, log)
    }
    func released() async throws { for _ in 0..<100 where try store.openContinuityTask(project: root)!.owner != .none { try await Task.sleep(for: .milliseconds(100)) } }

    func testWorkGoesIntoTheConversationThatIsOpenInTheApp() async throws {
        let (h, type, log) = try await openInApp("app")
        try say("user", "Add a pause button", "u20"); try say("assistant", "OK", "a20")
        let said = await type("sess-1", ["codex", "go"], "codex go on"); XCTAssertTrue(said.contains("working on your instruction"), said)
        try await released()
        let req = FakeCodex.requests(log), sent = req.filter { $0["method"] as? String == "thread/queue/add" }
        XCTAssertEqual(sent.count, 1, "sent once"); XCTAssertFalse(req.contains { ["thread/fork", "turn/start"].contains($0["method"] as? String) })
        let text = (((sent[0]["params"] as! [String: Any])["input"] as! [[String: Any]])[0]["text"] as! String)
        XCTAssertTrue(text.contains("Add a pause button")); XCTAssertFalse(text.contains("R1 split_bill"), "only what is new"); XCTAssertTrue(text.hasSuffix("\ngo on"))
        XCTAssertEqual(try store.openContinuityTask(project: root)!.codexThread, "thread-1", "the same conversation")
        let two = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "ok"]))
        XCTAssertTrue(two.contains("Owner to Codex: go on")); XCTAssertTrue(two.contains("answered in the app"))
        XCTAssertFalse(two.contains("Do this:")); XCTAssertFalse(two.contains("built in the app"), "told once")
    }

    func testPlainSwitchToAnOpenConversation() async throws {
        let (h, type, log) = try await openInApp("app")
        func sent() -> Int { FakeCodex.requests(log).filter { $0["method"] as? String == "thread/queue/add" }.count }
        let nothing = await type("sess-1", ["codex"], "codex"); XCTAssertTrue(nothing.contains("waiting for you there"), nothing); XCTAssertEqual(sent(), 0, "nothing new, nothing sent")
        _ = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "back"])
        try say("user", "The title is blue", "u21"); try say("assistant", "Noted", "a21")
        let news = await type("sess-1", ["codex"], "codex"); XCTAssertTrue(news.contains("waiting for you there"), news); XCTAssertEqual(sent(), 1)
        XCTAssertEqual(try store.openContinuityTask(project: root)!.state, .withCodex); XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "thread/fork" })
        let back = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "back"])); XCTAssertFalse(back.contains("answered in the app"), "Codex's Ready is not news")
    }

    func testWorkNeverGetsMoreAccessInTheAppThanTheOwnerAgreedTo() async throws {
        let f = tmp.appendingPathComponent("rollout.jsonl").path
        for (a, want) in [("full", CodexProgress.Access.full), ("home", .full), ("read", .readOnly), ("folder", .folder)] { try access(a); XCTAssertEqual(CodexProgress.access(f, project: root), want, a) }
        XCTAssertNil(CodexProgress.access("/nowhere", project: root))
        let (_, type, log) = try await openInApp("app", "full")
        _ = await type("sess-1", ["codex", "go"], "codex go on"); try await released()
        let sent = FakeCodex.requests(log).compactMap { $0["method"] as? String }
        XCTAssertFalse(sent.contains("thread/queue/add")); XCTAssertTrue(sent.contains("thread/fork"))
        let (r, _) = try runner("ok", edit: { $0.fullAccessInApp = true }); let t = try store.openContinuityTask(project: root)!
        let s = try r.codex(project); defer { s.close() }; try await s.initialize()
        var again = t; again.instruction = "x"; again.codexThread = "thread-1"; again.codexPath = f
        let turn = try await r.sendToOpenThread(again, s, "[CrossPoint] x", TranscriptContext(), r.config.projects[0]); XCTAssertNotNil(turn, "the owner agreed")
        try access("read"); let no = try await r.sendToOpenThread(again, s, "[CrossPoint] x", TranscriptContext(), r.config.projects[0]); XCTAssertNil(no, "nothing could be done there")
    }

    func testAnAppThatDoesNotTakeItGetsACopy() async throws {
        let (h, type, log) = try await openInApp("deaf")
        _ = await type("sess-1", ["codex", "go"], "codex go on"); try await released()
        let order = FakeCodex.requests(log).compactMap { $0["method"] as? String }.filter { ["thread/queue/add", "thread/queue/delete", "thread/fork", "turn/start"].contains($0) }
        XCTAssertEqual(order, ["thread/queue/add", "thread/queue/delete", "thread/fork", "turn/start"], "taken back before it is sent another way")
        XCTAssertEqual(try store.openContinuityTask(project: root)!.codexThread, "thread-2")
        let two = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "ok"]))
        XCTAssertTrue(two.contains("Owner to Codex: go on")); XCTAssertFalse(two.contains("built in the app"), "told once")
    }

    func testWatchingTheAppGoesOnAfterOurProcessDied() async throws {
        let (_, _, log) = try await openInApp("slow")
        var t = try store.openContinuityTask(project: root)!
        try FakeCodex.typeInApp(tmp, "long job", nil)
        try store.log(t.id, "codex.turn", ["turn": "turn-3", "thread": "thread-1", "inApp": true])
        t.owner = .none; t.state = .codexInterrupted; try store.update(t); try store.execute("UPDATE continuity_tasks SET owner='none' WHERE id=?", [t.id])
        let (r, _) = try runner("ok"); let id = t.id
        async let end = r.run(id)
        try await Task.sleep(for: .seconds(1)); XCTAssertEqual(try store.continuityTask(id)!.owner, .codex)
        let f = tmp.appendingPathComponent("thread.json"); var turns = try JSONSerialization.jsonObject(with: Data(contentsOf: f)) as! [[String: Any]]
        turns[turns.count - 1]["status"] = "completed"; turns[turns.count - 1]["completedAt"] = 5; try JSONSerialization.data(withJSONObject: turns).write(to: f)
        let done = try await end; XCTAssertEqual(done.state, .codexDone); XCTAssertEqual(done.owner, .none)
        XCTAssertFalse(FakeCodex.requests(log).contains { ["thread/queue/add", "turn/start"].contains($0["method"] as? String) }, "nothing is sent again")
    }

    func testWorkInCodexAfterClaudeTookItBackStillReachesClaude() async throws {
        let (h, type, _) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        _ = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "back"])
        try FakeCodex.typeInApp(tmp, "one more thing in the app", "done too", at: Date().addingTimeInterval(5))
        let late = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "next"]))
        XCTAssertTrue(late.contains("one more thing in the app")); XCTAssertFalse(late.contains("Files changed since"), "Claude's own edits are not reported as Codex's")
    }

    func testCodexBusyInItsOwnAppIsNeverTalkedOver() async throws {
        let (h, type, log) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        try FakeCodex.typeInApp(tmp, "long job", nil)
        let blocked = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])
        XCTAssertEqual(blocked?["decision"] as? String, "block"); XCTAssertTrue((blocked?["reason"] as? String)?.contains("still working") == true)
        let edit = await call(h, "pre-tool-use", ["session_id": "sess-1", "tool_name": "Edit"])
        XCTAssertEqual((edit?["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String, "deny")
        let refused = await type("sess-1", ["codex", "more"], "codex more")
        XCTAssertTrue(refused.contains("still working"), refused); XCTAssertFalse(FakeCodex.requests(log).contains { $0["method"] as? String == "turn/start" })
        XCTAssertEqual(try store.openContinuityTask(project: root)!.state, .withCodex, "nothing changed")
        _ = await type("sess-1", ["claude", "--now"], "claude --now")
        let through = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])); XCTAssertTrue(through.contains("long job"), "the owner may insist")
    }

    func testManualSwitchWhileCodexIsOutLeavesClaudeInCharge() async throws {
        let (_, type, _) = try switching("exhausted")
        let said = await type("sess-1", ["codex"], "codex")
        XCTAssertTrue(said.contains("Codex is at its own limit"), said); XCTAssertTrue(said.contains("Claude still has it"))
        XCTAssertEqual(try store.openContinuityTask(project: root)!.owner, .claude)
    }

    func testAnotherConversationCannotQuietlyTakeTheProject() async throws {
        let (_, type, _) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        let other = await type("sess-2", ["codex"], "codex"); XCTAssertTrue(other.contains("another Claude conversation"), other)
        let forced = await type("sess-2", ["claude", "--now"], "claude --now"); XCTAssertTrue(forced.contains("This conversation has"), forced)
        XCTAssertNil(try store.openContinuityTask(project: root))
    }

    func testAnUnreadableThreadIsReclaimedOnlyWhenItsRecordIsQuiet() async throws {
        var t = try newTask(owner: .none); t.codexSummary = "Codex did R3"; t.codexThread = "thread-1"; t.state = .codexDone
        let record = tmp.appendingPathComponent("rollout.jsonl"); try "{}".write(to: record, atomically: true, encoding: .utf8)
        t.codexPath = record.path; try store.update(t)
        let (r, _) = try runner("unreadable"); var h = hooks(config()); h.runner = { _, _ in r }
        let early = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])
        XCTAssertEqual(early?["decision"] as? String, "block", "just written: Codex may still be working")
        XCTAssertEqual(try store.continuityTask(t.id)!.owner, ContinuityOwner.none)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-900)], ofItemAtPath: record.path)
        let out = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])); XCTAssertEqual(out, "Codex did R3")
    }

    func testAReplacedTaskNeverStarts() async throws {
        let old = try newTask()
        try await Task.sleep(for: .milliseconds(20))
        let newer = try newTask()
        let (r, log) = try runner("ok")
        do { _ = try await r.handoffToCodex(old.id); XCTFail("the older task started") } catch { XCTAssertTrue(error.localizedDescription.contains("newer task"), "\(error)") }
        XCTAssertEqual(try store.continuityTask(old.id)!.state, .closed); XCTAssertTrue(FakeCodex.requests(log).isEmpty, "Codex was not started")
        XCTAssertTrue(try store.closeIfClaude(newer.id))
        XCTAssertFalse(try store.transfer(newer.id, from: .claude, to: .transferring), "a closed task cannot be claimed")
    }

    func testToolCallsComeBackToClaude() {
        let thread: [String: Any] = ["turns": [["id": "t1", "status": "completed", "completedAt": 1, "items": [
            ["type": "mcpToolCall", "server": "mail", "tool": "send", "status": "completed", "arguments": ["to": "a@example.com"]],
            ["type": "agentMessage", "text": "Done"]]]]]
        let p = CodexProgress.parse(thread, after: nil, now: Date())
        XCTAssertEqual(p.toolActions.count, 1); XCTAssertTrue(p.toolActions[0].contains("mail.send") && p.toolActions[0].contains("a@example.com"), p.toolActions[0])
    }

    func testLongExchangesFitClaudesHookLimitAndAreKeptWhole() async throws {
        let (h, type, _) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        for i in 1...12 { try FakeCodex.typeInApp(tmp, "instruction \(i)", "answer \(i) " + String(repeating: "x", count: 3000)) }
        let out = injected(await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"]))
        XCTAssertLessThan(out.count, 9500); for i in 1...12 { XCTAssertTrue(out.contains("instruction \(i)")) }
        let t = try store.openContinuityTask(project: root)!
        XCTAssertGreaterThan(try String(contentsOf: Home.task(t.id).appendingPathComponent("handoff-to-claude.md"), encoding: .utf8).count, 36_000)
    }

    func testSimulatedLimitIsMarkedAndUsesTheRealPath() async throws {
        try config().save(); let started = Box<[String]>([]); _ = try newTask()   // a conversation that has switched before
        let said = try await Commands.simulate(["2"], .init(cwd: root, session: "sess-1", transcript: try transcript().path, fromClaudeCode: true), hooks: hooks(config(), started: started))
        XCTAssertTrue(said.hasPrefix("SIMULATED"))
        let t = try store.openContinuityTask(project: root)!
        XCTAssertTrue(t.simulated); XCTAssertTrue(t.limitConfirmed); XCTAssertEqual(t.claudeResetsAt!.timeIntervalSinceNow, 120, accuracy: 5); XCTAssertEqual(started.value, [t.id])
    }

    // MARK: waking the open conversation

    /// The task as it is after a limit, and a waiter next to its open conversation.
    func waiter(resets: TimeInterval, _ edit: (inout ContinuityProject) -> Void = { _ in }) throws -> (ContinuityTask, @Sendable () async -> String?) {
        try config(edit).save(); try store.execute("UPDATE continuity_tasks SET state='closed'", [])
        var t = try newTask(owner: .claude); t.claudeResetsAt = Date().addingTimeInterval(resets); t.limitKind = "five_hour"; t.limitConfirmed = true; t.codexSummary = "Codex did R3"; try store.update(t)
        try store.log(t.id, "claude.stop_failure")
        let (r, _) = try runner("ok"); var h = hooks(config(edit)); h.runner = { _, _ in r }; h.waitPollSeconds = 0.1; h.wakeMargin = 0
        let d = try JSONSerialization.data(withJSONObject: ["session_id": "sess-1", "cwd": root]), w = h
        return (t, { @Sendable in await w.waitForReturn(input: d) })
    }
    func put(_ id: String, _ owner: String, _ state: ContinuityState) throws { try store.execute("UPDATE continuity_tasks SET owner=? WHERE id=?", [owner, id]); try store.setState(id, state) }

    func testClaudeWakesWhenItsLimitIsOverAndCodexHasStopped() async throws {
        let (t, wait) = try waiter(resets: 1.5); try put(t.id, "codex", .codexWorking)
        async let woken = wait(); let began = Date()
        try await Task.sleep(for: .seconds(0.5)); XCTAssertNil(try RunLock.acquire(t.id, "wait"), "waiting")
        let second = await wait(); XCTAssertNil(second, "one waiter per task")
        try put(t.id, "none", .codexStopped)
        let text = await woken; XCTAssertTrue(text?.hasPrefix("[CrossPoint] Your usage limit has reset. Codex worked") == true, text ?? "nil"); XCTAssertGreaterThan(Date().timeIntervalSince(began), 1.4, "not before the reset")
        XCTAssertEqual(try store.count(t.id, "claude.woken"), 1)
    }

    func testARefusalJustAfterTheResetMeansAMomentNotTomorrow() {
        let f = ISO8601DateFormatter(), now = f.date(from: "2026-12-07T03:52:20Z")!, text = "You've hit your 5-hour limit · resets 8:52pm (America/Phoenix)"
        XCTAssertEqual(ClaudeLimitNotice.fromMessage(text, now: now)?.resetsAt, now.addingTimeInterval(60))
        XCTAssertEqual(ClaudeLimitNotice.fromMessage(text, now: now.addingTimeInterval(-3600))?.resetsAt, f.date(from: "2026-12-07T03:52:00Z"))
        XCTAssertEqual(ClaudeLimitNotice.fromMessage(text, now: now.addingTimeInterval(7200))?.resetsAt, f.date(from: "2026-12-08T03:52:00Z"))
        let r: [String: Any] = ["error": "rate_limit", "quotaLimits": ["status": "rejected", "rateLimitType": "five_hour", "resetsAt": now.timeIntervalSince1970 - 20]]
        XCTAssertEqual(ClaudeLimitNotice.fromRecord(r, now: now)?.resetsAt, now.addingTimeInterval(60))
    }

    func testClaudeWakesWhenCodexIsOutToo() async throws {
        let (t, wait) = try waiter(resets: 0.3); try put(t.id, "claude", .parked)
        let text = await wait(); XCTAssertTrue(text?.contains("Continue the owner's task") == true); XCTAssertFalse(text!.contains("Codex worked")); XCTAssertEqual(try store.continuityTask(t.id)!.state, .active)
        let (u, again) = try waiter(resets: 0.3); try put(u.id, "none", .codexInterrupted)   // Codex ran out halfway
        let half = await again(); XCTAssertTrue(half?.contains("Codex worked") == true)
    }

    func testClaudeIsNotWokenWhenTheOwnerWasFirstOrSaidNo() async throws {
        let (t, wait) = try waiter(resets: -1); try store.log(t.id, "claude.context_injected"); let first = await wait(); XCTAssertNil(first)
        let (u, off) = try waiter(resets: -1) { $0.autoFallback = false }; try put(u.id, "none", .codexDone); let no = await off(); XCTAssertNil(no)
        let (v, loop) = try waiter(resets: -1); try put(v.id, "none", .codexDone); for _ in 0..<4 { try store.log(v.id, "claude.woken") }
        let bounded = await loop(); XCTAssertNil(bounded, "never a loop"); XCTAssertEqual(try store.count(v.id, "wake.skipped"), 1)
    }

    func testNoSecondNoticeWhileTheConversationWaitsItself() async throws {
        let (t, _) = try waiter(resets: -1); try put(t.id, "none", .codexDone); try store.execute("UPDATE continuity_tasks SET claude_entrypoint='claude-desktop' WHERE id=?", [t.id])
        let (r, _) = try runner("ok"); let s = ContinuityScheduler(store: store, runner: r)
        var lock = try RunLock.acquire(t.id, "wait"); XCTAssertNotNil(lock); let quiet = await s.tick(); XCTAssertEqual(quiet, [])
        lock = nil; let told = await s.tick(); XCTAssertEqual(told.map(\.what), ["notified"], "the conversation was closed")
    }

    // MARK: from the earlier name

    func testVortexInstallationMovesWithItsConsentAndRecords() async throws {
        let old = tmp.appendingPathComponent("vortex/continuity"), fm = FileManager.default
        try fm.createDirectory(at: old.appendingPathComponent("tasks/vx-1"), withIntermediateDirectories: true)
        var p = ContinuityProject(path: root, shareWith: [.codex]); p.returnPolicy = .finish; p.claudeModel = "opus"
        try ContinuityConfig(projects: [p]).save(to: old.appendingPathComponent("config.json"))
        do { let s = try ContinuityStore(path: old.appendingPathComponent("continuity.db")); try s.insert(ContinuityTask(id: "vx-1", project: root, claudeSession: "s", owner: .claude, state: .active, created: Date(), updated: Date())) }
        try ContinuityInstaller.write(["statusLine": ["type": "command", "command": "\"/x/vortex-continuity\" statusline"]], project.appendingPathComponent(".claude/settings.local.json"))
        try await sh("git update-ref refs/vortex/vx-1/a HEAD")
        store = nil; try? fm.removeItem(at: Home.url)
        let lock = open(old.appendingPathComponent("tasks/vx-1/run.lock").path, O_RDWR | O_CREAT, 0o600); flock(lock, LOCK_EX)
        do { _ = try await ContinuityInstaller.migrate(from: old); XCTFail("must wait for running work") } catch {}
        XCTAssertTrue(fm.fileExists(atPath: old.appendingPathComponent("config.json").path)); close(lock)
        let said = try await ContinuityInstaller.migrate(from: old); XCTAssertTrue(said?.contains("1 project") == true)
        let now = ContinuityConfig.load().projects[0]
        XCTAssertTrue(now.mayShareWithCodex); XCTAssertEqual(now.returnPolicy, .finish); XCTAssertEqual(now.claudeModel, "opus")
        XCTAssertEqual(try ContinuityStore().continuityTasks().map(\.id), ["vx-1"]); XCTAssertFalse(fm.fileExists(atPath: old.path))
        let refs = try await sh("git for-each-ref --format='%(refname)'"); XCTAssertTrue(refs.contains("refs/crosspoint/vx-1/a")); XCTAssertFalse(refs.contains("refs/vortex"))
        let line = (try ContinuityInstaller.read(project.appendingPathComponent(".claude/settings.local.json"))["statusLine"] as? [String: Any])?["command"] as? String
        XCTAssertTrue(line?.contains("/bin/crosspoint") == true, line ?? "")
        let twice = try await ContinuityInstaller.migrate(from: old); XCTAssertNil(twice)
    }

    func testRecordsFromBeforeManualSwitchingAreUpgraded() throws {
        let f = tmp.appendingPathComponent("v1.db")
        do { let s = try ContinuityStore(path: f); for c in ["codex_mark", "codex_path", "codex_seen", "instruction"] { try s.execute("ALTER TABLE continuity_tasks DROP COLUMN \(c)", []) }
             try s.execute("PRAGMA user_version=1", []) }
        let s = try ContinuityStore(path: f)
        var t = ContinuityTask(id: "a", project: root, claudeSession: "s", owner: .claude, state: .active, created: Date(), updated: Date()); t.codexMark = "m"; t.instruction = "i"
        try s.insert(t); XCTAssertEqual(try s.continuityTask("a")?.codexMark, "m"); XCTAssertEqual(try s.continuityTask("a")?.instruction, "i")
    }
}

final class Box<T>: @unchecked Sendable {
    private let l = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { l.withLock { v } } set { l.withLock { v = newValue } } }
}

/// Claude in a terminal: Codex gets its own window. Nothing is really opened here.
extension ContinuityTests {
    final class Opened: @unchecked Sendable { var scripts: [String] = [] }
    func terminal(_ raw: String, _ entrypoint: String, _ opened: Opened) async throws -> (String, URL) {
        try config().save()
        let (r, log) = try runner("ok")
        var ctx = Commands.Context(cwd: root, session: "sess-1", transcript: try transcript().path, permissionMode: "acceptEdits", fromClaudeCode: true, raw: raw)
        ctx.entrypoint = entrypoint
        ctx.launch = { target in
            if target.hasPrefix("codex://") { return false }
            opened.scripts.append((try? String(contentsOfFile: target, encoding: .utf8)) ?? ""); return true
        }
        var args = raw.split(separator: " ").map(String.init)
        return (try await Commands.switchTo(&args, ctx, start: { _, id in Task.detached { try? await r.run(id) } }), log)
    }

    func testSwitchFromATerminalOpensCodexInAWindowWithTheInstruction() async throws {
        try XCTSkipIf(ProcessRunner.find("codex") == nil, "needs a codex command on PATH")
        let opened = Opened()
        let (said, log) = try await terminal("codex don't touch 'legacy'; $(rm -rf x)", "cli", opened)
        XCTAssertTrue(said.contains("new terminal window"), said)
        XCTAssertEqual(opened.scripts.count, 1)
        let s = opened.scripts[0]
        XCTAssertTrue(s.contains("'resume'")); XCTAssertTrue(s.contains("'-s' 'workspace-write' '-a' 'on-request'")); XCTAssertTrue(s.contains("forced_login_method=\"chatgpt\""))
        XCTAssertTrue(s.contains("'--' 'thread-1' 'don'\\''t touch '\\''legacy'\\''; $(rm -rf x)'"), s)
        XCTAssertTrue(s.contains("OPENAI_API_KEY"), "billing variables are removed")
        let methods = FakeCodex.requests(log).compactMap { $0["method"] as? String }
        XCTAssertFalse(methods.contains("turn/start"), "the window does the work, not CrossPoint")
        let t = try store.openContinuityTask(project: root)!
        XCTAssertEqual(t.owner, ContinuityOwner.none); XCTAssertEqual(t.state, .withCodex); XCTAssertNil(t.instruction)
    }

    func testNoWindowInTheDesktopAppAndShellQuotingHolds() async throws {
        let opened = Opened()
        let (said, _) = try await terminal("codex go on", "claude-desktop", opened)
        XCTAssertTrue(said.contains("working on your instruction"), said); XCTAssertTrue(said.contains("background"), said)
        XCTAssertTrue(opened.scripts.isEmpty)
        let out = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "printf %s " + CodexWindow.quoted("a'b\n\"c\" $HOME `x`")], in: tmp, timeout: 10)
        XCTAssertEqual(out.stdout, "a'b\n\"c\" $HOME `x`")
        for _ in 0..<50 where try store.openContinuityTask(project: root)!.owner != .none { try await Task.sleep(for: .milliseconds(100)) }
    }
}

/// A tester with only the Claude and Codex desktop apps (7 December 2026).
extension ContinuityTests {
    func testCodexIsFoundInsideTheAppWhateverItsFileIsCalled() throws {
        let app = tmp.appendingPathComponent("ChatGPT.app"), bin = app.appendingPathComponent("Contents/Resources/codex-cli/bin")
        XCTAssertNil(ProcessRunner.appCodex([app]))
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let codex = bin.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: codex); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        XCTAssertEqual(ProcessRunner.appCodex([app])?.path, codex.path)
    }

    func testDesktopUsersAreNotToldTheyAreSignedOut() async throws {
        SubscriptionGuard.forget()
        let before = SubscriptionGuard.statusRunner
        defer { SubscriptionGuard.statusRunner = before; SubscriptionGuard.forget() }
        SubscriptionGuard.statusRunner = { p in p == .claude ? "{\"loggedIn\": false}" : "Logged in using ChatGPT" }
        let desktop = await Commands.signIns(entrypoint: "claude-desktop")[0], terminal = await Commands.signIns(entrypoint: "cli")[0]
        XCTAssertNil(desktop.1, desktop.2)
        if ProcessRunner.find("claude") != nil { XCTAssertEqual(terminal.1, false, terminal.2) }
    }
}

extension ContinuityTests {
    func testSignedOutCodexAsksAndLoginOpensCodexOwnSignIn() async throws {
        SubscriptionGuard.forget()
        SubscriptionGuard.statusRunner = { p in p == .claude ? #"{"loggedIn":true,"authMethod":"claude.ai"}"# : "Not logged in" }
        let opened = Opened()
        let (said, log) = try await terminal("codex go on", "claude-desktop", opened)
        XCTAssertTrue(said.contains("Nothing moved yet"), said); XCTAssertTrue(said.contains("/crosspoint:login"), said)
        XCTAssertNil(try store.openContinuityTask(project: root), "nothing recorded")
        XCTAssertTrue(FakeCodex.requests(log).isEmpty, "Codex was not started")

        var ctx = Commands.Context(cwd: root, fromClaudeCode: true)
        ctx.launch = { target in opened.scripts.append((try? String(contentsOfFile: target, encoding: .utf8)) ?? ""); return true }
        let (text, code) = await Commands.login(ctx, codex: URL(fileURLWithPath: "/Apps/My Codex/codex"))
        XCTAssertEqual(code, 0); XCTAssertTrue(text.contains("new terminal window"), text)
        let script = try XCTUnwrap(opened.scripts.last)
        XCTAssertTrue(script.contains("'/Apps/My Codex/codex' -c 'forced_login_method=\"chatgpt\"' login"), script)
        XCTAssertTrue(script.contains("OPENAI_API_KEY"), "signing in with the plan, not a key")

        let (missing, failed) = await Commands.login(ctx, codex: nil)
        XCTAssertEqual(failed, 1); XCTAssertTrue(missing.contains("never installs"), missing)
    }
}

extension ContinuityTests {
    func testANewerReleaseIsAnnouncedOnceAndCanBeTurnedOff() async throws {
        let refs = ["v0.1.0-alpha.7", "v0.1.0-alpha.10", "v0.1.0-alpha.9", "nightly"].map { "abc123\trefs/tags/\($0)" }.joined(separator: "\n")
        XCTAssertEqual(UpdateCheck.latest(in: refs), "0.1.0-alpha.10", "by number, not by letters")
        XCTAssertTrue(UpdateCheck.newer("0.1.0", than: "0.1.0-alpha.99")); XCTAssertFalse(UpdateCheck.newer("0.1.0-alpha.7", than: "0.1.0-alpha.7"))

        try Home.makePrivate(Home.url)
        let told = Box<[String]>([]), asked = Box<[String]>([]), start = Date()
        func check(_ at: TimeInterval, _ answer: String?, off: Bool = false) async {
            var c = ContinuityConfig(); if off { c.updateCheck = false }
            await UpdateCheck.run(config: c, now: start.addingTimeInterval(at), current: "0.1.0-alpha.8", fetch: { asked.value.append("x"); return answer }, notify: { title, _ in told.value.append(title) })
        }
        await check(0, refs, off: true)
        XCTAssertTrue(asked.value.isEmpty, "turned off means no request")
        await check(0, refs); await check(3600, refs)
        XCTAssertEqual(asked.value.count, 1, "once a day")
        await check(90_000, refs); await check(180_000, nil)
        XCTAssertEqual(told.value, ["CrossPoint 0.1.0-alpha.10 is available"], "said once, also after a failed check")
        let notice = try XCTUnwrap(UpdateCheck.notice(config: ContinuityConfig(), current: "0.1.0-alpha.8"))
        XCTAssertTrue(notice.contains("claude plugin update crosspoint@crosspoint")); XCTAssertTrue(notice.contains("auto-update"))
        XCTAssertNil(UpdateCheck.notice(config: ContinuityConfig(), current: "0.1.0-alpha.10"), "quiet once updated")
    }
}

extension ContinuityTests {
    func testTheCodexAppIsGivenTheFolderBeforeTheChat() throws {
        var t = try newTask(); t.codexThread = "thread-9"
        let calls = Box<[String]>([])
        var ctx = Commands.Context(cwd: root, fromClaudeCode: true)
        ctx.entrypoint = "claude-desktop"
        ctx.openProject = { calls.value.append("project \($0)"); return true }
        ctx.launch = { calls.value.append("open \($0)"); return true }
        let said = Commands.show(t, ctx, store)
        XCTAssertEqual(calls.value, ["project \(t.project)", "open codex://threads/thread-9"], "folder first, so the chat is listed in its project")
        XCTAssertTrue(said.contains("opening it now"), said)
        calls.value = []; ctx.entrypoint = "cli"
        _ = Commands.show(t, ctx, store)
        XCTAssertTrue(calls.value.isEmpty, "a terminal user is not sent to the app")
    }
}

extension ContinuityTests {
    /// Another Claude conversation in the same folder, switched after the first one is done.
    func afterAFirstChat() async throws -> ((String, [String], String) async -> String, URL) {
        let (_, type, log) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        try store.setState(try store.openContinuityTask(project: root)!.id, .closed)
        return (type, log)
    }

    func testASecondConversationAsksOnceWhichChatToUse() async throws {
        let (type, log) = try await afterAFirstChat()
        let before = FakeCodex.requests(log).count
        let ask = await type("sess-2", ["codex", "fix", "--it"], "codex fix --it")
        XCTAssertTrue(ask.contains("Nothing moved yet"), ask); XCTAssertTrue(ask.contains("codex --continue fix --it"), ask)
        XCTAssertNil(try store.openContinuityTask(project: root)); XCTAssertEqual(FakeCodex.requests(log).count, before, "asking starts nothing")

        let said = await type("sess-2", ["codex", "--continue"], "codex --continue")
        XCTAssertTrue(said.contains("codex resume thread-1"), said)
        let new = FakeCodex.requests(log).dropFirst(before)
        XCTAssertFalse(new.contains { $0["method"] as? String == "externalAgentConfig/import" }, "no second chat")
        XCTAssertTrue(new.contains { "\($0)".contains("another Claude conversation about the same folder") && "\($0)".contains("Decimal only") }, "Codex gets what was said there")
        XCTAssertEqual(ContinuityConfig.load().projects[0].codexChat, "continue", "remembered")
    }

    func testANewChatIsRememberedAndTheInstructionStaysWhole() async throws {
        let (type, log) = try await afterAFirstChat()
        let before = FakeCodex.requests(log).count
        _ = await type("sess-2", ["codex", "--new", "keep", "--new", "intact"], "codex --new keep --new intact")
        let new = FakeCodex.requests(log).dropFirst(before)
        XCTAssertTrue(new.contains { $0["method"] as? String == "externalAgentConfig/import" })
        XCTAssertTrue(new.contains { "\($0)".contains("keep --new intact") }, "the owner's words are not touched")
        XCTAssertEqual(ContinuityConfig.load().projects[0].codexChat, "new")
    }

    func testTheSameConversationIsNeverAskedAndAFirstSwitchNeither() async throws {
        let (h, type, _) = try switching()
        let first = await type("sess-1", ["codex"], "codex"); XCTAssertFalse(first.contains("Nothing moved"), first)
        _ = await call(h, "user-prompt-submit", ["session_id": "sess-1", "prompt": "hi"])
        let again = await type("sess-1", ["codex"], "codex"); XCTAssertFalse(again.contains("Nothing moved"), again)
        XCTAssertNil(ContinuityConfig.load().projects[0].codexChat)
    }

    func testCodexChatsGetTheConversationsName() async throws {
        let (_, type, log) = try switching()
        _ = await type("sess-1", ["codex"], "codex")
        let set = FakeCodex.requests(log).first { $0["method"] as? String == "thread/name/set" }
        XCTAssertEqual((set?["params"] as? [String: Any])?["name"] as? String, "R1 split_bill. R2 errors. Design decision: Decimal only.")
        let f = tmp.appendingPathComponent("t.jsonl"), wake = [TranscriptContext.Prompt(at: nil, text: "<wake reason=\"mention\">")]
        try "{}".write(to: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptContext.title(transcript: f.path, prompts: wake, folder: "VORTEX"), "Claude conversation in VORTEX")
        try #"{"type":"ai-title","aiTitle":"Old name"}"#.appending("\n").appending(#"{"type":"ai-title","aiTitle":"Fix the parser"}"#).write(to: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptContext.title(transcript: f.path, prompts: wake, folder: "VORTEX"), "Fix the parser")
        try #"{"type":"custom-title","customTitle":"My name"}"#.appending("\n").appending(#"{"type":"ai-title","aiTitle":"Fix the parser"}"#).write(to: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptContext.title(transcript: f.path, prompts: wake, folder: "VORTEX"), "My name", "the owner's own name wins")
        try #"{"type":"custom-title","customTitle":"/crosspoint:setup --share codex"}"#.write(to: f, atomically: true, encoding: .utf8)
        let after = [TranscriptContext.Prompt(at: nil, text: "/crosspoint:setup --share codex"), .init(at: nil, text: "name a three-legged dog")]
        XCTAssertEqual(TranscriptContext.title(transcript: f.path, prompts: after, folder: "trial"), "name a three-legged dog", "a command is not a name")
    }

    func testNewerProvidersAreMentioned() async {
        let quiet = await TestedVersions.notice { $0 == .claude ? TestedVersions.claude : "0.100.0" }; XCTAssertNil(quiet)
        let none = await TestedVersions.notice { _ in nil }; XCTAssertNil(none)
        let said = await TestedVersions.notice { $0 == .claude ? "2.1.1000" : TestedVersions.codex }
        XCTAssertTrue(said?.contains("Claude Code 2.1.1000") == true && said?.contains("Codex 0") == false, said ?? "nil")
    }
}
