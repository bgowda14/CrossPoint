import Foundation

/// Every command, once: typed in Claude Code as `/crosspoint:<command>` or in a terminal as `crosspoint <command>`.
public enum Commands {
    public struct Context: Sendable {
        public var cwd: String
        public var session: String?
        public var transcript: String?
        public var permissionMode: String?
        /// Typed by the owner at Claude Code's prompt (a hook), as opposed to a terminal.
        public var fromClaudeCode: Bool
        /// What was typed after the command, exactly (an instruction keeps its quotes and line breaks).
        public var raw: String
        /// Where this Claude runs ("cli", "claude-desktop", ...), and how a link or file is opened (tests pass their own).
        public var entrypoint: String? = Home.underTests ? nil : ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"]
        public var launch: @Sendable (String) -> Bool = { CodexWindow.launch($0) }
        /// Makes the project's folder a project in the Codex app, so its chats are listed there (tests pass their own).
        /// Asks the owner to agree in a macOS dialog the agent cannot click. Returns true only on their "Allow" (tests pass their own).
        public var confirm: @Sendable (String) -> Bool = { ConsentDialog.ask($0) }
        public var openProject: @Sendable (String) -> Bool = { CodexWindow.openProject($0) }
        public init(cwd: String, session: String? = nil, transcript: String? = nil, permissionMode: String? = nil, fromClaudeCode: Bool = false, raw: String = "") {
            self.raw = raw
            self.cwd = cwd; self.session = session; self.transcript = transcript; self.permissionMode = permissionMode; self.fromClaudeCode = fromClaudeCode
        }
    }

    static let usage = """
    CrossPoint \(CrossPointVersion.current). Switch agents. Keep your context.
    Move a conversation between Claude Code and Codex whenever you like, or automatically when Claude reaches its usage
    limit. It only uses your own subscriptions, never API keys.

    Type in Claude Code:
      /crosspoint:switch codex                 move this conversation to Codex, which then waits for you there
      /crosspoint:switch codex <instruction>   move it and give Codex something to do right away
      /crosspoint:switch claude                bring it back (or just send a message in the Claude conversation)
                                               --now: do not wait for Codex's safe point
      /crosspoint:open                         open the Codex conversation
      /crosspoint:login                        sign in to Codex (opens Codex's own sign-in in a terminal window)
      /crosspoint:status                       who has the work, how full each plan is, when it resets
      /crosspoint:setup                        turn it on for a project, or change its settings
      /crosspoint:doctor                       check everything
      /crosspoint:simulate [minutes]           rehearse a usage limit (clearly marked as simulated)
      /crosspoint:remove                       turn it off for this project
      /crosspoint:uninstall [--purge]          remove it

    The commands themselves use no model. In a terminal, the same ones work as `crosspoint status` and so on;
    add --project <folder> to `switch` from elsewhere.

    setup options (change any of them later by running setup again):
      --share codex | none          may this project's conversation, attachments and files go to Codex?
      --auto on | off               hand over by itself when a limit is confirmed (on)
      --return checkpoint | finish | immediate | manual
                                    when Claude is back: at Codex's next safe point (default), when Codex has finished,
                                    at once, or only when you say so
      --prefer claude | codex       who keeps the work when both can (claude)
      --claude-model M, --codex-model M   ("default" clears it)
      --full-access-in-app on | off if a conversation has full access in the Codex app, may work CrossPoint starts run there
                                    with it? off (default): it runs in a copy that can only change this project's folder
      --update-check on | off       look once a day for a newer CrossPoint (on)
      --codex-chat new | continue | ask
                                    a new Claude conversation gets its own Codex chat, or joins the one used last in this
                                    folder (asks at your first switch; `switch codex --new` or `--continue` overrides it)
      --statusline on | off         show limits and who is working in this project's status line (on)

    crosspoint claude|codex [args]   start the normal CLI with API-key variables removed
    """

    /// Splits typed arguments, honouring quotes.
    static func words(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?, any = false
        for ch in s {
            if let q = quote { if ch == q { quote = nil } else { cur.append(ch) } }
            else if ch == "\"" || ch == "'" { quote = ch; any = true }
            else if ch.isWhitespace { if any || !cur.isEmpty { out.append(cur); cur = ""; any = false } }
            else { cur.append(ch) }
        }
        if any || !cur.isEmpty { out.append(cur) }
        return out
    }

    public static func main(_ a: [String]) async -> Int32 {
        var args = a
        let cmd = args.isEmpty ? "help" : args.removeFirst()
        func input() -> Data { FileHandle.standardInput.readDataToEndOfFile() }
        switch cmd {
        case "hook" where args.first == "wait":   // runs in the background of an open conversation; exit code 2 wakes it
            guard let text = await ContinuityHooks().waitForReturn(input: input()) else { return 0 }
            FileHandle.standardError.write(Data(text.utf8)); return 2
        case "hook":
            if let out = await ContinuityHooks().handle(args.first ?? "", input: input()) { print(out) }
            return 0
        case "statusline":
            print(await StatusView.statusLine(input: input(), store: try? ContinuityStore()))
            return 0
        case "claude", "codex": return await launch(AIProvider(rawValue: cmd)!, args)
        case "tick":
            if await ContinuityInstaller.removeSelfIfPluginGone() { return 0 }
            guard !ContinuityConfig.load().projects.isEmpty, let store = try? ContinuityStore() else { return 0 }
            for x in await ContinuityScheduler(store: store, runner: ContinuityRunner(store: store)).tick() { print("\(Date()) \(x.task) \(x.what)") }
            await UpdateCheck.run()   // last: a slow network must never delay a handoff
            return 0
        case "run", "return":
            do {
                guard let id = args.first else { throw ContinuityError.handoff("which task?") }
                let r = ContinuityRunner(store: try ContinuityStore())
                let t = cmd == "run" ? try await r.run(id) : try await r.returnToClaude(id, force: args.contains("--force"))
                print("\(Date()) \(id) \(cmd): held by \(t.owner.rawValue), \(t.state.rawValue)")
                return 0
            } catch { print("\(Date()) \(cmd): \(error.localizedDescription)"); return 1 }
        default:
            let (text, code) = await run(cmd, args, Context(cwd: FileManager.default.currentDirectoryPath))
            print(text)
            return code
        }
    }

    public static func run(_ cmd: String, _ a: [String], _ ctx: Context) async -> (String, Int32) {
        let (text, code) = await answer(cmd, a, ctx)
        // The commands people look at also say when there is a newer CrossPoint.
        if ["setup", "status", "doctor", "switch"].contains(cmd), !a.contains("--json"), let notice = UpdateCheck.notice() { return (text + "\n\n" + notice, code) }
        return (text, code)
    }

    static func answer(_ cmd: String, _ a: [String], _ ctx: Context) async -> (String, Int32) {
        var args = a
        do {
            switch cmd {
            case "setup": return (try await setup(&args, ctx), 0)
            case "status":
                if args.contains("--json") {
                    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601
                    return (String(decoding: try e.encode(try ContinuityStore().continuityTasks()), as: UTF8.self), 0)
                }
                let store = try ContinuityStore()
                await refreshCodexLimits(store)
                return (StatusView.report(config: .load(), store: store, cwd: ctx.cwd) + (await TestedVersions.notice().map { "\n\n" + $0 } ?? ""), 0)
            case "switch": return (try await switchTo(&args, ctx), 0)
            case "simulate": return (try await simulate(args, ctx), 0)
            case "migrate": return (try await ContinuityInstaller.migrate() ?? "There is no earlier Vortex installation to move.", 0)
            case "open": return (try open(ctx), 0)
            case "login": return await login(ctx)
            case "doctor": return await doctor()
            case "remove":
                let path = folder(args, ctx)
                var c = ContinuityConfig.load()
                guard let (root, p) = c.project(containing: path) else { return ("\(path) is not set up for CrossPoint.", 1) }
                try busyCheck([root], args)
                try ContinuityInstaller.removeStatusLine(root: root, previous: p.previousStatusLine)
                _ = c.remove(root); try c.save()
                return ("CrossPoint is off for \(root). Your files, Claude sessions and Codex threads are unchanged.", 0)
            case "uninstall":
                try busyCheck(ContinuityConfig.load().projects.map(\.path), args)
                if args.contains("--purge"), ctx.fromClaudeCode, !args.contains("--yes") {
                    return ("This deletes CrossPoint's records, its copies of your attachments and its safety snapshots in each project. It cannot be undone.\nYour own files, Claude sessions and Codex threads stay. To go ahead, type: /crosspoint:uninstall --purge --yes", 0)
                }
                let did = await ContinuityInstaller.uninstall(purge: args.contains("--purge"))
                return ((did + ["Last step, to remove the plugin itself: claude plugin uninstall crosspoint@crosspoint"]).joined(separator: "\n"), 0)
            case "version": return (CrossPointVersion.current, 0)
            case "help", "--help", "-h": return (usage, 0)
            default: return ("Unknown command: \(cmd)\n\n\(usage)", 2)
            }
        } catch { return ("CrossPoint: \(error.localizedDescription)", 1) }
    }

    static func take(_ name: String, _ args: inout [String]) throws -> String? {
        guard let i = args.firstIndex(of: name) else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { throw ContinuityError.notAllowed("\(name) needs a value") }
        defer { args.removeSubrange(i...(i + 1)) }
        return args[i + 1]
    }

    static func folder(_ args: [String], _ ctx: Context) -> String {
        guard let f = args.first(where: { !$0.hasPrefix("--") }) else { return ctx.cwd }
        return f.hasPrefix("/") || f.hasPrefix("~") ? f : ctx.cwd + "/" + f
    }

    /// Nothing is removed under a running agent.
    static func busyCheck(_ roots: [String], _ args: [String]) throws {
        let store = try ContinuityStore()
        for r in roots {
            guard let t = try store.openContinuityTask(project: ContinuityConfig.canonical(r)), [.codex, .transferring, .returning].contains(t.owner) else { continue }
            // A free lock means its process already died: nothing is running, so nothing needs forcing.
            let dead = (try? RunLock.acquire(t.id)) != nil
            guard dead || args.contains("--force") else {
                throw ContinuityError.notAllowed("work is running in \(r). Type /crosspoint:switch claude and wait for it to hand back, or add --force to stop it now")
            }
            WorkerProcess.stopLeftover(t.id)
            for from in [ContinuityOwner.codex, .transferring, .returning] { _ = try store.transfer(t.id, from: from, to: .claude) }
            try store.setState(t.id, .closed)
        }
    }

    // MARK: setup

    /// How each tool is signed in, asked from the tool itself (no model call, no token read).
    /// `ok` is nil for something worth knowing that stops nothing: Claude's own command-line tool when you use the desktop app.
    static func signIns(entrypoint: String? = ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"]) async -> [(AIProvider, Bool?, String)] {
        let desktop = entrypoint == "claude-desktop"
        let enough = "Claude: you are using it in the desktop app. Its command-line tool is not signed in separately, which only matters for resuming `claude -p` sessions. Switching and automatic handoff work without it"
        func check(_ p: AIProvider) async -> (AIProvider, Bool?, String) {
            guard ProcessRunner.find(p.rawValue) != nil else {
                if p == .claude, desktop { return (p, nil, enough) }
                return (p, false, p == .codex ? "Codex: \(ContinuityError.missing(p).localizedDescription)" : "Claude: not installed. See \(p.installHint)")
            }
            do { try await SubscriptionGuard.confirm(p); return (p, true, "\(p.displayName): signed in with your subscription") }
            catch let e as BillingRefused {
                if p == .claude, desktop, e.mode == .signedOut { return (p, nil, enough) }
                return (p, false, "\(p.displayName): " + (e.mode == .signedOut ? (p == .codex ? signInQuestion : "signed out. In a terminal, run: \(p.loginCommand)") : e.mode == .metered ? "uses paid API billing (\(e.detail)). CrossPoint will not run it. Sign in with your plan: \(p.loginCommand)" : "could not confirm a subscription (\(e.detail))"))
            } catch { return (p, false, "\(p.displayName): \(error.localizedDescription)") }
        }
        async let c = check(.claude), x = check(.codex)
        return await [c, x]
    }

    static let signInQuestion = "You are not signed in to Codex. Do you want to sign in now? Type /crosspoint:login and Codex's own sign-in opens in a new terminal window."

    /// `login`: opens Codex's own sign-in. Nothing is installed, and no password or token passes through CrossPoint.
    static func login(_ ctx: Context, codex: URL? = ProcessRunner.find("codex")) async -> (String, Int32) {
        guard let codex else {
            return ("Codex is not on this Mac yet, so there is nothing to sign in to. Install one of these (CrossPoint never installs anything for you):\n  the Codex app, or\n  the Codex command-line tool: \(AIProvider.codex.installHint)\nThen type /crosspoint:login.", 1)
        }
        var replaces = ""
        do { try await SubscriptionGuard.confirm(.codex); return ("Codex is already signed in with your plan. Type /crosspoint:switch codex to move this conversation there.", 0) }
        catch let e as BillingRefused { if e.mode == .metered { replaces = "\nCodex is signed in with an API key now. Signing in with ChatGPT replaces that." } }
        catch {}
        guard CodexWindow.openLogin(codex: codex.path, launch: ctx.launch) else {
            return ("A terminal window could not be opened. In a terminal, run:\n  \(CodexWindow.quoted(codex.path)) login" + replaces, 1)
        }
        return ("Codex's sign-in is opening in a new terminal window. Sign in with your ChatGPT account there and in the browser, then come back and type /crosspoint:switch codex." + replaces, 0)
    }

    static func mark(_ ok: Bool?) -> String { ok == true ? "✓" : ok == false ? "✗" : "•" }

    static func setup(_ args: inout [String], _ ctx: Context) async throws -> String {
        func choice(_ flag: String, _ allowed: [String]) throws -> String? {
            guard let v = try take(flag, &args) else { return nil }
            guard allowed.contains(v) else { throw ContinuityError.notAllowed("\(flag) takes \(allowed.joined(separator: ", "))") }
            return v
        }
        let share = try choice("--share", ["codex", "none"]), auto = try choice("--auto", ["on", "off"])
        let ret = try choice("--return", ContinuityReturnPolicy.allCases.map(\.rawValue)), prefer = try choice("--prefer", AIProvider.allCases.map(\.rawValue))
        let full = try choice("--full-access-in-app", ["on", "off"]), line = try choice("--statusline", ["on", "off"]), service = try choice("--service", ["on", "off"])
        let chat = try choice("--codex-chat", ["new", "continue", "ask"])
        let claudeModel = try take("--claude-model", &args), codexModel = try take("--codex-model", &args)
        let codexPath = try take("--codex-path", &args)
        if let check = try choice("--update-check", ["on", "off"]) { var c = ContinuityConfig.load(); c.updateCheck = check == "on" ? nil : false; try c.save() }
        // Choosing which program runs as Codex is the owner's own act too. Hook input can be forged by an agent, so a dialog confirms it.
        if let codexPath, codexPath != "default" {
            if !ctx.fromClaudeCode, ProcessInfo.processInfo.environment["CLAUDECODE"] != nil {
                throw ContinuityError.notAllowed("an agent cannot choose this for you. Type it yourself: /crosspoint:setup --codex-path /path/to/codex")
            }
            guard ctx.confirm("Let CrossPoint run this program as Codex?\n\n\(Home.expand(codexPath))\n\nIt will receive this project's Claude conversation when you switch.") else {
                throw ContinuityError.notAllowed("not confirmed. A dialog asks you to agree; nothing was changed. Run the command again and click Allow.")
            }
        }
        if let codexPath {
            let full = Home.expand(codexPath)
            var folder: ObjCBool = false
            guard codexPath == "default" || (full.hasPrefix("/") && FileManager.default.fileExists(atPath: full, isDirectory: &folder) && !folder.boolValue && FileManager.default.isExecutableFile(atPath: full)) else {
                throw ContinuityError.notAllowed("\(codexPath) is not a program. Give the full path of the codex file, or default")
            }
            var c = ContinuityConfig.load(); c.codexPath = codexPath == "default" ? nil : full; try c.save()
        }
        for m in [claudeModel, codexModel].compactMap({ $0 }) where m.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:\[\]-]*$"#, options: .regularExpression) == nil {
            throw ContinuityError.notAllowed("\(m) does not look like a model name")
        }
        if let unknown = args.first(where: { $0.hasPrefix("--") }) { throw ContinuityError.notAllowed("unknown option \(unknown)") }

        let moved = try await ContinuityInstaller.migrate()

        // The folder: the one given, else the Git project this is run in.
        let given = !args.isEmpty
        var root = ContinuityConfig.canonical(folder(args, ctx))
        guard let top = try? await WorkspaceSnapshot.git(["rev-parse", "--show-toplevel"], URL(fileURLWithPath: root)) else {
            throw ContinuityError.notAllowed("\(root) is not a Git project. CrossPoint saves a snapshot before every handoff, so run `git init` there first")
        }
        if !given { root = ContinuityConfig.canonical(top) }
        var c = ContinuityConfig.load()
        let existing = c.projects.first { ContinuityConfig.canonical($0.path) == root }
        var p = existing ?? ContinuityProject(path: root, shareWith: [])
        try { var probe = ContinuityConfig(); try probe.authorize(p) }()   // refuses home and /

        let signs = await signIns()
        let found = signs.map { "  \(mark($0.1)) \($0.2)" }.joined(separator: "\n")
        let me = ctx.fromClaudeCode ? "/crosspoint:setup" : "crosspoint setup"
        if existing == nil && share == nil {
            return """
            Set up CrossPoint for: \(root)

            Found on this Mac:
            \(found)

            What you would agree to, for this project only:
              When you switch, or when Claude reaches its usage limit here, CrossPoint gives Codex this project's Claude
              conversation, your attached files and images, and access to the project folder. That content goes to OpenAI under your
              own ChatGPT plan. When you come back, what happened in Codex goes to Claude.

            What CrossPoint adds: a background job that checks reset times once a minute (no model calls), a status line for this
            project (your own line is kept), and a folder for its records, ~/.crosspoint. macOS may say that a background item
            was added: that is this job. Turning it off stops the automatic return.

            Updates: once a day that job asks GitHub whether there is a newer CrossPoint, and tells you. Only the list of
            versions is read (--update-check off stops it). \(UpdateCheck.automatic)

            To agree and turn it on:        \(me) --share codex
            To set it up without sharing:   \(me) --share none
            Options: --return checkpoint|finish|immediate|manual  --prefer claude|codex  --auto on|off  --claude-model M  --codex-model M
            """
        }
        // Agreeing to share is the owner's own act. Inside an agent's shell (CLAUDECODE is set there) it is refused.
        if share == "codex", !ctx.fromClaudeCode, ProcessInfo.processInfo.environment["CLAUDECODE"] != nil {
            throw ContinuityError.notAllowed("an agent cannot agree to this for you. Type it yourself: /crosspoint:setup --share codex")
        }
        if full == "on", !ctx.fromClaudeCode, ProcessInfo.processInfo.environment["CLAUDECODE"] != nil {
            throw ContinuityError.notAllowed("an agent cannot agree to this for you. Type it yourself: /crosspoint:setup --full-access-in-app on")
        }
        if share == "codex" || full == "on" {
            let what = share == "codex" ? "share this project's Claude conversation, your attached files and its folder with Codex (OpenAI, under your own ChatGPT plan)" : "let Codex work with full access in its app on this project"
            guard ctx.confirm("Let CrossPoint \(what)?\n\n\(root)") else {
                throw ContinuityError.notAllowed("not confirmed. A dialog asks you to agree on this Mac; nothing was changed. Run the command again and click Allow.")
            }
        }
        if let full { p.fullAccessInApp = full == "on" }
        if let share { p.shareWith = share == "codex" ? [.codex] : [] }
        if let auto { p.autoFallback = auto == "on" }
        if let ret { p.returnPolicy = ContinuityReturnPolicy(rawValue: ret)! }
        if let prefer { p.preferred = AIProvider(rawValue: prefer)! }
        if let chat { p.codexChat = chat == "ask" ? nil : chat }
        if let line { p.statusLine = line == "on" }
        if let claudeModel { p.claudeModel = claudeModel == "default" ? nil : claudeModel }
        if let codexModel { p.codexModel = codexModel == "default" ? nil : codexModel }

        try ContinuityInstaller.installBinary()
        try c.authorize(p); try c.save()   // recorded first, so that uninstall always knows about this folder
        if p.statusLine {
            if let prev = try ContinuityInstaller.installStatusLine(root: root) { p.previousStatusLine = prev; try c.authorize(p); try c.save() }
            await ContinuityInstaller.ensureNotCommitted(root: root)
        } else { try ContinuityInstaller.removeStatusLine(root: root, previous: p.previousStatusLine); p.previousStatusLine = nil; try c.authorize(p); try c.save() }
        ContinuityInstaller.linkCommand()
        if service != "off" { try await ContinuityInstaller.installAgent() }
        if ContinuityInstaller.pluginInstalled() == true { try? "yes".write(to: ContinuityInstaller.seenFile, atomically: true, encoding: .utf8) }

        let how: [ContinuityReturnPolicy: String] = [.checkpoint: "at Codex's next safe point", .finish: "when Codex has finished", .immediate: "at once", .manual: "only when you type /crosspoint:switch claude"]
        return """
        \(moved.map { $0 + "\n\n" } ?? "")CrossPoint is \(existing == nil ? "on" : "updated") for \(root)

        \(found)

          Share with Codex: \(p.mayShareWithCodex ? "yes, this project only" : "no, so nothing can be switched")
          Automatic fallback: \(p.autoFallback && p.mayShareWithCodex ? "on" : "off")
          Back to Claude: \(how[p.effectiveReturn]!)\(p.preferred == .codex ? " (you prefer Codex)" : "")
          Codex chat for a new conversation: \(p.codexChat == "new" ? "its own" : p.codexChat == "continue" ? "the one used last here" : "asks the first time")
          Models: Claude \(p.claudeModel ?? "as in the session"), Codex \(p.codexModel ?? "your Codex default")
          Background job: \(service == "off" ? "not installed" : "running")
        \(signs.contains { $0.1 == false } ? "\n  Fix the ✗ above, then handoffs can run.\n" : "")
        \(ctx.fromClaudeCode ? "/crosspoint:switch codex moves this conversation to Codex. /crosspoint:status shows who is working. /crosspoint:doctor checks everything." : "In Claude Code: /crosspoint:status and /crosspoint:doctor. Restart sessions that were already open.")
        """
    }

    // MARK: switch, open

    /// The instruction after `switch codex`, word for word when typed in Claude Code.
    static func instruction(_ args: [String], _ ctx: Context) -> String? {
        let raw = ctx.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = raw.isEmpty ? args.joined(separator: " ") : String(raw.drop { !$0.isWhitespace })
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Starts the background step and follows it for a while, so the answer says what really happened.
    static func follow(_ id: String, _ store: ContinuityStore, start: (String, String) -> Void, seconds: TimeInterval = 45) async -> ContinuityTask? {
        let before = (try? store.continuityEvents(id).count) ?? 0
        start("run", id)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try? await Task.sleep(for: .milliseconds(100))
            let new = ((try? store.continuityEvents(id)) ?? []).dropFirst(before)
            if new.contains(where: { ["codex.turn", "handoff.failed", "codex.continue_failed"].contains($0.kind) }),
               let t = (try? store.continuityTask(id)) ?? nil, t.owner != .transferring { return t }
            if let t = (try? store.continuityTask(id)) ?? nil, t.state == .withCodex, t.owner == .none, new.contains(where: { $0.kind == "codex.thread" }) { return t }
        }
        return nil
    }

    static func switchTo(_ args: inout [String], _ ctx: Context, start: (String, String) -> Void = { Background.start($0, $1) }) async throws -> String {
        guard let to = args.first.flatMap(AIProvider.init(rawValue:)) else { throw ContinuityError.notAllowed("switch to which one? codex or claude") }
        args.removeFirst()
        var at = ctx
        if !ctx.fromClaudeCode, let p = try take("--project", &args) { at.cwd = folder([p], ctx) }
        let config = ContinuityConfig.load()
        guard let (root, project) = config.project(containing: at.cwd) else { throw ContinuityError.notAllowed("this folder is not set up; run setup first") }
        let store = try ContinuityStore(), open = try store.openContinuityTask(project: root)
        let name = URL(fileURLWithPath: root).lastPathComponent
        if to == .codex {
            var chat: String?
            if let f = args.first, ["--new", "--continue"].contains(f) {
                chat = String(f.dropFirst(2)); args.removeFirst()
                if let r = at.raw.range(of: f) { at.raw.removeSubrange(r) }   // the rest is the instruction, word for word
            }
            let text = instruction(args, at)
            guard project.mayShareWithCodex else { throw ContinuityError.notAllowed("you have not agreed to share this project with Codex (setup --share codex)") }
            // Signed out is something the owner can fix in a minute: ask, before anything is recorded or moved.
            do { try await SubscriptionGuard.confirm(.codex) }
            catch let e as BillingRefused where e.mode == .signedOut { return "Nothing moved yet. " + signInQuestion }
            catch {}   // anything else is reported by the handoff itself
            var t: ContinuityTask
            if let open, open.owner != .claude {
                if let s = ctx.session, s != open.claudeSession {
                    throw ContinuityError.notAllowed("another Claude conversation in \(name) is with Codex (claude --resume \(open.claudeSession ?? "")). Continue that one first, or type /crosspoint:switch claude --now here to leave it as it is")
                }
                guard open.owner == .none, open.codexThread != nil else {
                    return open.owner == .returning ? "\(name) is on its way back to Claude." : "Codex is already working on \(name). Type /crosspoint:open to see it there." + (text == nil ? "" : " Your new instruction was not sent: give it there, or wait until Codex has finished.")
                }
                t = open
                guard text != nil || t.state == .codexInterrupted else { return "\(name) is already with Codex.\n" + show(t, ctx, store) }
                try store.setInstruction(t.id, text)
            } else {
                guard let (session, path) = ctx.session.flatMap({ s in ctx.transcript.map { (s, $0) } }) ?? latestClaudeSession(root),
                      FileManager.default.fileExists(atPath: path) else { throw ContinuityError.handoff("there is no Claude conversation in \(name) yet. Say something to Claude first") }
                // This conversation has no Codex chat yet, but the folder does: whose chat it joins is the owner's choice, asked once.
                let mine = open?.claudeSession == session ? open : nil, last = try store.lastCodexThread(project: root)
                if mine?.codexThread == nil, last != nil, chat == nil, project.codexChat == nil {
                    let words = text.map { " " + $0 } ?? ""
                    return """
                    Nothing moved yet. \(name) already has a Codex chat. Where should this conversation go?
                      Its own new chat:        /crosspoint:switch codex --new\(words)
                      The chat you used last:  /crosspoint:switch codex --continue\(words)
                    CrossPoint remembers your answer for this project. To change it: /crosspoint:setup --codex-chat new | continue | ask
                    """
                }
                if let chat, project.codexChat == nil, last != nil {
                    var c = config
                    if let i = c.projects.firstIndex(where: { $0.path == project.path }) { c.projects[i].codexChat = chat; try c.save() }
                }
                if let open, open.claudeSession == session { t = open } else {
                    if let open { try store.setState(open.id, .closed) }
                    t = ContinuityTask(id: ContinuityTask.newId(), project: root, claudeSession: session, claudeTranscript: path, claudePermissionMode: ctx.permissionMode,
                                       owner: .claude, state: .active, created: Date(), updated: Date())
                    try store.insert(t)
                }
                if chat == "new", t.codexThread != nil { t.codexThread = nil; t.codexMark = nil; t.codexPath = nil; t.codexSeen = nil; t.checkpointCodex = nil; try store.update(t) }
                else if t.codexThread == nil, let last, (chat ?? project.codexChat) == "continue" { t.codexThread = last; try store.update(t) }
                t.permissionUpdate(ctx.permissionMode, store)
                try store.setLimit(t.id, kind: "manual", confirmed: false, resetsAt: nil)
                try store.setInstruction(t.id, text)
            }
            // Claude in a terminal: Codex gets its own terminal window and takes the instruction there, where the owner sees it.
            let window = ctx.entrypoint == "cli" && ProcessRunner.find("codex") != nil
            try store.log(t.id, "switch.codex", ["instruction": text != nil, "window": window])
            guard let now = await follow(t.id, store, start: start) else { return "Still moving \(name) to Codex (a long conversation takes longer). /crosspoint:status shows when it is there." }
            if let e = ((try? store.continuityEvents(t.id)) ?? []).last(where: { ["switch.codex", "handoff.failed", "codex.continue_failed"].contains($0.kind) }), e.kind != "switch.codex" {
                let why = (try? JSONSerialization.jsonObject(with: Data((e.data ?? "").utf8)) as? [String: Any])?["error"] as? String
                let versions = await TestedVersions.notice().map { "\n" + $0 } ?? ""
                return "\(name) did not move. \(why ?? "")\nNothing was lost: \(now.owner == .claude ? "Claude still has it" : "the Codex conversation is as it was")." + versions
            }
            let held = ((try? store.continuityEvents(t.id)) ?? []).last { $0.kind == "codex.thread" }.map { $0.data?.contains("\"held\":true") == true } ?? false
            let waiting = now.state == .withCodex
            // A conversation that is already open somewhere stays there; a second window could not write to it.
            let opened = waiting && window && !held && CodexWindow.open(now, project, prompt: text, launch: ctx.launch)
            let first: String
            if opened { first = "Codex is opening in a new terminal window with this conversation" + (text == nil ? "." : " and your instruction.") }
            else if waiting, window, !held, let text { first = "This conversation is now in Codex too, but a new window could not be opened. Run the line below and give it your instruction there: \(text)" }
            else if waiting { first = "This conversation is now in Codex too, with your messages, images and files. Codex is waiting for you there." }
            else { first = "Codex has the conversation and is \(text == nil ? "continuing" : "working on your instruction")." }
            return first + "\n" + (opened ? "  Terminal: codex resume \(now.codexThread ?? "")" : show(now, ctx, store))
                + "\n\nTo come back, \(waiting && text == nil ? "send any message here" : "send a message here when Codex is done, or type /crosspoint:switch claude"). Claude will know everything that happened in Codex."
        }
        let force = args.contains("--now")
        guard let t = open, t.owner != .claude else {
            if force, let open { try store.log(open.id, "switch.now"); return "Send your message here; Claude continues even if Codex is still busy." }
            return "Claude already has \(name)."
        }
        try store.log(t.id, "switch.claude")
        if force { try store.log(t.id, "switch.now") }
        switch t.owner {
        case .codex, .transferring:
            try store.requestReturn(t.id)
            return (force ? "Stopping Codex in \(name) now." : "Asked Codex to stop at its next safe point in \(name).") + " You will get a notification; then send any message in your Claude conversation and it continues with everything from Codex."
        case .none where t.isHeadless:
            try store.setLimit(t.id, kind: t.limitKind, confirmed: t.limitConfirmed, resetsAt: nil)
            start("return", t.id)
            return "Claude is resuming the original conversation with everything from Codex."
        case .none:
            if ctx.session == t.claudeSession { return "Ready. Send your next message here; Claude gets everything that happened in Codex with it." }
            if force, ctx.session != nil {
                try store.setState(t.id, .closed)
                return "This conversation has \(name) now. The other one stays as it is, in Claude (claude --resume \(t.claudeSession ?? "")) and in Codex (codex resume \(t.codexThread ?? ""))."
            }
            return "Ready. Open the original Claude conversation and send any message. In a terminal: claude --resume \(t.claudeSession ?? "")"
        default: return "\(name) is already on its way back to Claude."
        }
    }

    /// Rehearses a usage limit in this conversation: the same path as a real one, marked as simulated everywhere.
    static func simulate(_ args: [String], _ ctx: Context, hooks: ContinuityHooks = ContinuityHooks()) async throws -> String {
        let minutes = args.first.flatMap(Double.init) ?? 3
        guard (1...300).contains(minutes) else { throw ContinuityError.notAllowed("give a number of minutes, such as 3") }
        guard let (root, project) = ContinuityConfig.load().project(containing: ctx.cwd) else { throw ContinuityError.notAllowed("this folder is not set up; run setup first") }
        guard project.mayShareWithCodex, project.autoFallback else { throw ContinuityError.notAllowed("automatic fallback is off here (setup --share codex --auto on)") }
        guard let (session, path) = ctx.session.flatMap({ s in ctx.transcript.map { (s, $0) } }) ?? latestClaudeSession(root), FileManager.default.fileExists(atPath: path) else {
            throw ContinuityError.handoff("there is no Claude conversation here yet. Say something to Claude first")
        }
        let store = try ContinuityStore()
        if let t = try store.openContinuityTask(project: root), t.owner != .claude { throw ContinuityError.notAllowed("this project is with Codex now. Bring it back first") }
        let reset = Date().addingTimeInterval(minutes * 60)
        var event: [String: Any] = ["session_id": session, "transcript_path": path, "cwd": ctx.cwd, "error": "rate_limit", "crosspoint_simulated": true,
                                    "crosspoint_simulated_snapshot": ["rate_limits": ["five_hour": ["used_percentage": 100, "resets_at": reset.timeIntervalSince1970]]]]
        event["permission_mode"] = ctx.permissionMode
        _ = await hooks.handle("stop-failure", input: try JSONSerialization.data(withJSONObject: event))
        guard let t = try store.openContinuityTask(project: root), t.simulated else { throw ContinuityError.handoff("the rehearsal did not start") }
        return "SIMULATED: CrossPoint now behaves as if Claude had reached its 5-hour limit, for \(Duration.short(minutes * 60)). Your real limit is untouched.\nCodex takes over by itself (this does use your Codex plan). /crosspoint:status shows it, /crosspoint:open opens it.\nWhen the time is up, CrossPoint asks Codex to stop at a safe point, and Claude continues here by itself. Keep this conversation open."
    }

    /// CrossPoint's own background Codex holds the conversation: opening it now would only show "open in another app".
    static func busyHere(_ t: ContinuityTask, _ store: ContinuityStore) -> Bool {
        guard t.owner == .codex || t.owner == .transferring else { return false }
        return ((try? store.continuityEvents(t.id)) ?? []).last { $0.kind == "codex.turn" }?.data?.contains("\"inApp\":true") != true
    }

    /// Where the Codex conversation is. In the Claude app it is opened in the Codex app right away; a terminal user stays there.
    static func show(_ t: ContinuityTask, _ ctx: Context, _ store: ContinuityStore) -> String {
        guard let th = t.codexThread else { return "" }
        if busyHere(t, store) { return "  It works in the background. Once it has finished, /crosspoint:open shows it (codex resume \(th))." }
        let app = ctx.entrypoint == "claude-desktop" && { _ = ctx.openProject(t.project); return ctx.launch("codex://threads/\(th)") }()
        return (ctx.entrypoint == "cli" ? "  Open it: /crosspoint:open" : "  Codex app: " + (app ? "opening it now" : "/crosspoint:open")) + "\n  Terminal: codex resume \(th)"
    }

    static func open(_ ctx: Context) throws -> String {
        let store = try ContinuityStore()
        guard let (root, project) = ContinuityConfig.load().project(containing: ctx.cwd), let t = try store.openContinuityTask(project: root), let th = t.codexThread else {
            throw ContinuityError.handoff("there is no Codex conversation for this project yet")
        }
        if busyHere(t, store) { return "Codex is still working on this in the background, so it cannot be opened yet. /crosspoint:status shows when it has finished; then type /crosspoint:open again." }
        let line = "\nIn a terminal: codex resume \(th)"
        if ctx.entrypoint != "cli", { _ = ctx.openProject(t.project); return ctx.launch("codex://threads/\(th)") }() { return "Asked macOS to open it in the Codex app (codex://threads/\(th))." + line }
        if CodexWindow.open(t, project, prompt: nil, launch: ctx.launch) { return "Opening Codex in a new terminal window." + line }
        return "Could not open it by itself." + line
    }

    /// The newest conversation Claude Code stored for this folder (looked up by file time, never changed).
    static func latestClaudeSession(_ root: String) -> (String, String)? {
        let slug = String(root.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        let dir = Home.claude.appendingPathComponent("projects/\(slug)")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return files.filter { $0.pathExtension == "jsonl" }.max { date($0) < date($1) }.map { ($0.deletingPathExtension().lastPathComponent, $0.path) }
    }

    /// Asks Codex how full the plan is (no model call), at most every two minutes.
    static func refreshCodexLimits(_ store: ContinuityStore) async {
        guard (try? store.latestSnapshot(.codex, maxAge: 120)) ?? nil == nil, ProcessRunner.find("codex") != nil,
              let s = try? CodexAppServer(folder: FileManager.default.temporaryDirectory) else { return }
        defer { s.close() }
        guard (try? await s.initialize()) != nil, let r = try? await s.request("account/rateLimits/read", nil, timeout: 10) else { return }
        try? store.saveSnapshot(LimitSnapshot.fromCodex(r.value))
    }

    // MARK: doctor

    static func doctor() async -> (String, Int32) {
        var out: [String] = [], bad = 0
        func line(_ ok: Bool?, _ s: String) { out.append("\(ok == true ? "✓" : ok == false ? "✗" : "•") \(s)"); if ok == false { bad += 1 } }
        let risks = ChildEnvironment.billingRisks(ProcessInfo.processInfo.environment)
        line(risks.isEmpty ? true : nil, risks.isEmpty ? "No API-key variables here" : "API-key variables are set here (\(risks.joined(separator: ", "))). CrossPoint removes them from everything it starts")
        SubscriptionGuard.forget()
        for (_, ok, text) in await signIns() { line(ok, text) }
        if let codex = ProcessRunner.find("codex") {
            line(nil, "Codex program: \(codex.path)")
            do {
                let s = try CodexAppServer(folder: FileManager.default.temporaryDirectory); defer { s.close() }
                try await s.initialize()
                let r = try await s.request("account/rateLimits/read", nil, timeout: 20)
                let snap = LimitSnapshot.fromCodex(r.value)
                try? ContinuityStore().saveSnapshot(snap)
                line(true, "Codex answers. Plan: \(StatusView.limits(snap) ?? "no reading")\((r["ordinaryUsageAllowed"] as? Bool) == false ? ". It is at its limit now" : "")")
            } catch { line(false, "Codex's app-server did not answer: \(error.localizedDescription)") }
        }
        if let n = await TestedVersions.notice() { line(nil, n) } else { line(true, "Claude Code and Codex are versions CrossPoint was tested with, or older") }
        let settings = (try? ContinuityInstaller.read(Home.claude.appendingPathComponent("settings.json"))) ?? [:]
        if settings["disableAllHooks"] as? Bool == true { line(false, "Claude Code's setting disableAllHooks is on, so CrossPoint cannot see limits") }
        switch ContinuityInstaller.pluginInstalled() {
        case true?: line(true, "The plugin is installed in Claude Code")
        default: line(nil, "The plugin is not in Claude Code's installed list (normal when loaded with --plugin-dir)")
        }
        let c = ContinuityConfig.load()
        line(c.projects.isEmpty ? nil : true, "\(c.projects.count) project\(c.projects.count == 1 ? "" : "s") set up")
        for p in c.projects {
            let isRepo = (try? await WorkspaceSnapshot.git(["rev-parse", "--is-inside-work-tree"], URL(fileURLWithPath: p.path))) == "true"
            line(isRepo, "\(p.path): \(isRepo ? "share with Codex \(p.mayShareWithCodex ? "yes" : "no"), automatic \(p.autoFallback ? "on" : "off")" : "missing or no longer a Git project")")
        }
        if !c.projects.isEmpty {
            let loaded = await ContinuityInstaller.agentLoaded(), wanted = FileManager.default.fileExists(atPath: ContinuityInstaller.agentPlist.path)
            line(loaded ? true : wanted ? false : nil, loaded ? "The background job is running" : wanted ? "The background job is installed but not running. Run setup again" : "No background job (setup --service off)")
            let v = try? String(contentsOf: ContinuityInstaller.versionFile, encoding: .utf8)
            line(v == CrossPointVersion.current, v == CrossPointVersion.current ? "Program \(CrossPointVersion.current) in place" : "The installed program is \(v ?? "missing"), this one is \(CrossPointVersion.current). Run setup again")
        }
        do { let s = try ContinuityStore(); line(true, "Records readable (\(try s.continuityTasks(limit: 1000).count) tasks)") } catch { line(false, error.localizedDescription) }
        out.append(bad == 0 ? "Everything needed is in place." : "\(bad) thing\(bad == 1 ? "" : "s") to fix.")
        return (out.joined(separator: "\n"), bad == 0 ? 0 : 1)
    }

    /// The native CLI, unchanged, in this terminal (same skills, plugins, MCP servers and permissions), minus billing variables.
    static func launch(_ p: AIProvider, _ args: [String]) async -> Int32 {
        func fail(_ m: String) -> Int32 { FileHandle.standardError.write(Data((m + "\n").utf8)); return 1 }
        guard let exe = ProcessRunner.find(p.rawValue) else { return fail(ContinuityError.missing(p).localizedDescription) }
        do { try await SubscriptionGuard.confirm(p) } catch { return fail(error.localizedDescription) }
        let env = ChildEnvironment.sanitized(ProcessInfo.processInfo.environment)
        let argv: [UnsafeMutablePointer<CChar>?] = ([exe.path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        execve(exe.path, argv, envp)
        return fail("could not start \(exe.path)")
    }
}
