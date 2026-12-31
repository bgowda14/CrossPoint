import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One SQLite file, safe to use from several processes at once (hooks, the background service, a handoff).
public final class ContinuityStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()

    public init(path: URL = Home.database) throws {
        if !FileManager.default.fileExists(atPath: path.path) { try Home.makePrivate(path.deletingLastPathComponent()) }
        guard sqlite3_open(path.path, &db) == SQLITE_OK else { throw ContinuityError.store("cannot open \(path.path)") }
        sqlite3_busy_timeout(db, 5_000)
        let version = try select("PRAGMA user_version", [], map: { $0.int(0) }).first
        if version != Self.schema.version {
            try exec("PRAGMA journal_mode=WAL;")
            // Records from before manual switching. Another process may have added a column a moment ago: that is fine.
            if version == 1 { for c in ["codex_mark TEXT", "codex_path TEXT", "codex_seen REAL", "instruction TEXT"] { try? exec("ALTER TABLE continuity_tasks ADD COLUMN \(c);") } }
            try exec("BEGIN IMMEDIATE;" + Self.schema.sql + "PRAGMA user_version=\(Self.schema.version);COMMIT;")
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
    }
    deinit { sqlite3_close(db) }

    static let schema: (version: Int64, sql: String) = (2, """
        CREATE TABLE IF NOT EXISTS continuity_tasks(
          id TEXT PRIMARY KEY, project TEXT NOT NULL, claude_session TEXT, claude_transcript TEXT, claude_entrypoint TEXT,
          claude_model TEXT, claude_permission_mode TEXT, codex_thread TEXT, owner TEXT NOT NULL, state TEXT NOT NULL,
          limit_kind TEXT, limit_confirmed INTEGER NOT NULL DEFAULT 0, claude_resets_at REAL, codex_resets_at REAL,
          base_commit TEXT, checkpoint_claude TEXT, checkpoint_codex TEXT, last_claude_event TEXT, codex_summary TEXT,
          return_requested INTEGER NOT NULL DEFAULT 0, delivered_to_claude INTEGER NOT NULL DEFAULT 0, simulated INTEGER NOT NULL DEFAULT 0,
          created REAL NOT NULL, updated REAL NOT NULL, codex_mark TEXT, codex_path TEXT, codex_seen REAL, instruction TEXT);
        CREATE INDEX IF NOT EXISTS continuity_project ON continuity_tasks(project, created);
        CREATE TABLE IF NOT EXISTS continuity_events(
          seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, at REAL NOT NULL, kind TEXT NOT NULL, data TEXT);
        CREATE INDEX IF NOT EXISTS continuity_events_task ON continuity_events(task_id, seq);
        CREATE TABLE IF NOT EXISTS limit_snapshots(
          provider TEXT NOT NULL, session TEXT NOT NULL, at REAL NOT NULL, five_hour_pct REAL, five_hour_resets REAL,
          seven_day_pct REAL, seven_day_resets REAL, model TEXT, PRIMARY KEY(provider, session));
        """)

    struct Row {
        let s: OpaquePointer
        func text(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
        func optionalText(_ i: Int32) -> String? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : text(i) }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
        func optionalDouble(_ i: Int32) -> Double? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : double(i) }
        func date(_ i: Int32) -> Date? { optionalDouble(i).map { Date(timeIntervalSince1970: $0) } }
    }

    private func exec(_ sql: String) throws {
        try lock.withLock { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure } }
    }
    private var failure: ContinuityError { .store(String(cString: sqlite3_errmsg(db))) }

    /// Runs a write and returns how many rows it changed (compare-and-swap relies on it).
    @discardableResult
    func execute(_ sql: String, _ args: [Any?]) throws -> Int {
        try lock.withLock {
            let stmt = try prepare(sql, args); defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure }
            return Int(sqlite3_changes(db))
        }
    }

    func select<T>(_ sql: String, _ args: [Any?], map: (Row) -> T) throws -> [T] {
        try lock.withLock {
            let stmt = try prepare(sql, args); defer { sqlite3_finalize(stmt) }
            var out: [T] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: out.append(map(Row(s: stmt)))
                case SQLITE_DONE: return out
                default: throw failure
                }
            }
        }
    }

    private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as String: sqlite3_bind_text(stmt, n, v, -1, SQLITE_TRANSIENT)
            case let v as Int: sqlite3_bind_int64(stmt, n, Int64(v))
            case let v as Double: sqlite3_bind_double(stmt, n, v)
            default: sqlite3_bind_null(stmt, n)
            }
        }
        return stmt
    }
}

/// Who may write to the project right now. Exactly one value at a time; changed only by compare-and-swap.
public enum ContinuityOwner: String, Codable, Sendable {
    case claude, transferring, codex, returning
    /// Nobody is working: Codex finished or stopped and Claude has not taken the task back yet.
    case none
}

public enum ContinuityState: String, Codable, Sendable {
    case active                 // Claude working (or about to resume)
    case codexWorking = "codex_working"
    case codexDone = "codex_done"         // Codex finished the whole task
    case codexStopped = "codex_stopped"   // Codex stopped where CrossPoint or the owner asked it to
    /// Codex was cut off (crash, restart, network, its own limit): it may continue the same thread.
    case codexInterrupted = "codex_interrupted"
    /// The owner moved the conversation to Codex without starting work: it waits for them there.
    case withCodex = "with_codex"
    case parked                 // both providers unavailable; waiting for a known reset
    case handoffFailed = "handoff_failed"
    case closed
}

/// The durable mapping between one piece of work and its native sessions (spec part 10).
public struct ContinuityTask: Codable, Sendable, Equatable {
    public var id: String
    public var project: String
    public var claudeSession: String?
    public var claudeTranscript: String?
    public var claudeEntrypoint: String?
    public var claudeModel: String?
    public var claudePermissionMode: String?
    public var codexThread: String?
    public var owner: ContinuityOwner
    public var state: ContinuityState
    public var limitKind: String?
    public var limitConfirmed: Bool = false
    public var claudeResetsAt: Date?
    public var codexResetsAt: Date?
    public var baseCommit: String?
    public var checkpointClaude: String?
    public var checkpointCodex: String?
    public var lastClaudeEvent: String?
    public var codexSummary: String?
    public var returnRequested: Bool = false
    public var deliveredToClaude: Bool = false
    public var simulated: Bool = false
    public var created: Date
    public var updated: Date
    /// The last Codex turn Claude already knows about. What comes after it is new for Claude.
    public var codexMark: String?
    /// Codex's record of the thread and when it had last changed at that point (only the file's time is ever used).
    public var codexPath: String?
    public var codexSeen: Date?
    /// What the owner asked Codex to do with the switch.
    public var instruction: String?

    public init(id: String, project: String, claudeSession: String? = nil, claudeTranscript: String? = nil, claudeEntrypoint: String? = nil,
                claudeModel: String? = nil, claudePermissionMode: String? = nil, codexThread: String? = nil, owner: ContinuityOwner,
                state: ContinuityState, limitKind: String? = nil, limitConfirmed: Bool = false, claudeResetsAt: Date? = nil, codexResetsAt: Date? = nil,
                baseCommit: String? = nil, checkpointClaude: String? = nil, checkpointCodex: String? = nil, lastClaudeEvent: String? = nil,
                codexSummary: String? = nil, returnRequested: Bool = false, deliveredToClaude: Bool = false, simulated: Bool = false,
                created: Date, updated: Date) {
        self.id = id; self.project = project; self.claudeSession = claudeSession; self.claudeTranscript = claudeTranscript
        self.claudeEntrypoint = claudeEntrypoint; self.claudeModel = claudeModel; self.claudePermissionMode = claudePermissionMode
        self.codexThread = codexThread; self.owner = owner; self.state = state; self.limitKind = limitKind; self.limitConfirmed = limitConfirmed
        self.claudeResetsAt = claudeResetsAt; self.codexResetsAt = codexResetsAt; self.baseCommit = baseCommit; self.checkpointClaude = checkpointClaude
        self.checkpointCodex = checkpointCodex; self.lastClaudeEvent = lastClaudeEvent; self.codexSummary = codexSummary
        self.returnRequested = returnRequested; self.deliveredToClaude = deliveredToClaude; self.simulated = simulated
        self.created = created; self.updated = updated
    }

    public var folder: URL { URL(fileURLWithPath: project) }
    /// Started from the Claude Desktop app's Code tab.
    public var isDesktop: Bool { claudeEntrypoint == "claude-desktop" }
    /// A headless (`claude -p`) session: no interactive process holds it, so CrossPoint may resume it itself.
    public var isHeadless: Bool { claudeEntrypoint == "sdk-cli" || claudeEntrypoint == "sdk-ts" || claudeEntrypoint == "sdk-py" }
}

public struct ContinuityEvent: Sendable, Equatable {
    public var taskId: String; public var at: Date; public var kind: String; public var data: String?
}

extension ContinuityStore {
    static let continuityColumns = "id,project,claude_session,claude_transcript,claude_entrypoint,claude_model,claude_permission_mode,codex_thread,owner,state,limit_kind,limit_confirmed,claude_resets_at,codex_resets_at,base_commit,checkpoint_claude,checkpoint_codex,last_claude_event,codex_summary,return_requested,delivered_to_claude,simulated,created,updated,codex_mark,codex_path,codex_seen,instruction"

    public func insert(_ t: ContinuityTask) throws {
        try execute("INSERT INTO continuity_tasks(\(Self.continuityColumns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", Self.args(t))
    }

    /// Saves every field except `owner` (owner changes only through `transfer`).
    public func update(_ t: ContinuityTask) throws {
        var t = t; t.updated = Date()
        let cols = Self.continuityColumns.split(separator: ",").dropFirst().filter { $0 != "owner" }
        var a = Self.args(t); a.remove(at: 8); a.removeFirst()
        try execute("UPDATE continuity_tasks SET \(cols.map { "\($0)=?" }.joined(separator: ",")) WHERE id=?", a + [t.id])
    }

    /// Atomically moves ownership `from` → `to`. False if someone else changed it first.
    @discardableResult
    public func transfer(_ id: String, from: ContinuityOwner, to: ContinuityOwner) throws -> Bool {
        let n = try execute("UPDATE continuity_tasks SET owner=?, updated=? WHERE id=? AND owner=?\(to == .transferring ? " AND state<>'closed'" : "")",
                                    [to.rawValue, Date().timeIntervalSince1970, id, from.rawValue])
        if n == 1 { try log(id, "owner", ["from": from.rawValue, "to": to.rawValue]) }
        return n == 1
    }

    /// Closes a task only while Claude holds it, in one step: a task that has started moving is never closed from outside.
    public func closeIfClaude(_ id: String) throws -> Bool {
        try execute("UPDATE continuity_tasks SET state='closed', updated=? WHERE id=? AND owner='claude'", [Date().timeIntervalSince1970, id]) == 1
    }

    public func continuityTask(_ id: String) throws -> ContinuityTask? {
        try select("SELECT \(Self.continuityColumns) FROM continuity_tasks WHERE id=?", [id], map: Self.row).first
    }

    /// The Codex chat CrossPoint used last in a project, also when that task is closed.
    public func lastCodexThread(project: String) throws -> String? {
        try select("SELECT \(Self.continuityColumns) FROM continuity_tasks WHERE project=? AND codex_thread IS NOT NULL ORDER BY updated DESC LIMIT 1",
                   [project], map: Self.row).first?.codexThread
    }

    /// The task currently open in a project (not closed), newest first.
    public func openContinuityTask(project: String) throws -> ContinuityTask? {
        try select("SELECT \(Self.continuityColumns) FROM continuity_tasks WHERE project=? AND state<>'closed' ORDER BY created DESC LIMIT 1",
                   [project], map: Self.row).first
    }

    public func continuityTasks(limit: Int = 20, includeClosed: Bool = true) throws -> [ContinuityTask] {
        try select("SELECT \(Self.continuityColumns) FROM continuity_tasks \(includeClosed ? "" : "WHERE state<>'closed'") ORDER BY created DESC LIMIT ?",
                   [limit], map: Self.row)
    }

    public func log(_ task: String, _ kind: String, _ data: [String: Any]? = nil) throws {
        let json = data.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) }.flatMap { String(data: $0, encoding: .utf8) }
        try execute("INSERT INTO continuity_events(task_id,at,kind,data) VALUES(?,?,?,?)", [task, Date().timeIntervalSince1970, kind, json])
    }

    public func continuityEvents(_ task: String) throws -> [ContinuityEvent] {
        try select("SELECT task_id,at,kind,data FROM continuity_events WHERE task_id=? ORDER BY seq", [task]) {
            ContinuityEvent(taskId: $0.text(0), at: Date(timeIntervalSince1970: $0.double(1)), kind: $0.text(2), data: $0.optionalText(3))
        }
    }

    /// Targeted writes: several processes touch a task, so nobody writes back fields they did not change.
    public func requestReturn(_ id: String) throws { try execute("UPDATE continuity_tasks SET return_requested=1 WHERE id=?", [id]) }
    public func setLimit(_ id: String, kind: String?, confirmed: Bool, resetsAt: Date?) throws {
        try execute("UPDATE continuity_tasks SET limit_kind=?, limit_confirmed=?, claude_resets_at=?, updated=? WHERE id=?",
                    [kind, confirmed ? 1 : 0, resetsAt?.timeIntervalSince1970, Date().timeIntervalSince1970, id])
    }
    public func setState(_ id: String, _ s: ContinuityState) throws {
        try execute("UPDATE continuity_tasks SET state=?, updated=? WHERE id=?", [s.rawValue, Date().timeIntervalSince1970, id])
    }
    public func setInstruction(_ id: String, _ text: String?) throws { try execute("UPDATE continuity_tasks SET instruction=? WHERE id=?", [text, id]) }
    /// Claude now knows everything up to this Codex turn.
    public func setSeen(_ id: String, mark: String?, path: String?, seen: Date?) throws {
        try execute("UPDATE continuity_tasks SET codex_mark=COALESCE(?,codex_mark), codex_path=COALESCE(?,codex_path), codex_seen=COALESCE(?,codex_seen) WHERE id=?", [mark, path, seen?.timeIntervalSince1970, id])
    }
    public func setDelivered(_ id: String, _ v: Bool) throws { try execute("UPDATE continuity_tasks SET delivered_to_claude=? WHERE id=?", [v ? 1 : 0, id]) }

    /// How often something happened since the last time `since` was logged (bounds automatic retries).
    public func count(_ id: String, _ kind: String, since: String? = nil) throws -> Int {
        Int(try select("""
            SELECT count(*) FROM continuity_events WHERE task_id=? AND kind=? AND seq >
            COALESCE((SELECT max(seq) FROM continuity_events WHERE task_id=? AND kind=?), 0)
            """, [id, kind, id, since ?? ""], map: { $0.int(0) }).first ?? 0)
    }

    /// Only the newest reading per session is kept.
    public func saveSnapshot(_ s: LimitSnapshot) throws {
        try execute("INSERT OR REPLACE INTO limit_snapshots VALUES(?,?,?,?,?,?,?,?)",
                    [s.provider.rawValue, s.session, s.at.timeIntervalSince1970, s.fiveHourPercent, s.fiveHourResets?.timeIntervalSince1970,
                     s.sevenDayPercent, s.sevenDayResets?.timeIntervalSince1970, s.model])
        try execute("DELETE FROM limit_snapshots WHERE at < ?", [Date().addingTimeInterval(-8 * 86400).timeIntervalSince1970])
    }

    /// The newest reading for a provider (limits belong to the account, so any session's reading counts), or for one session.
    public func latestSnapshot(_ provider: AIProvider = .claude, session: String? = nil, maxAge: TimeInterval = 600, now: Date = Date()) throws -> LimitSnapshot? {
        try select("SELECT session,at,five_hour_pct,five_hour_resets,seven_day_pct,seven_day_resets,model FROM limit_snapshots WHERE provider=? AND (?='' OR session=?) AND at>=? ORDER BY at DESC LIMIT 1",
                   [provider.rawValue, session ?? "", session ?? "", now.addingTimeInterval(-maxAge).timeIntervalSince1970]) { r in
            LimitSnapshot(provider: provider, session: r.text(0), at: Date(timeIntervalSince1970: r.double(1)), fiveHourPercent: r.optionalDouble(2),
                          fiveHourResets: r.date(3), sevenDayPercent: r.optionalDouble(4), sevenDayResets: r.date(5), model: r.optionalText(6))
        }.first
    }

    static func args(_ t: ContinuityTask) -> [Any?] {
        [t.id, t.project, t.claudeSession, t.claudeTranscript, t.claudeEntrypoint, t.claudeModel, t.claudePermissionMode, t.codexThread,
         t.owner.rawValue, t.state.rawValue, t.limitKind, t.limitConfirmed ? 1 : 0, t.claudeResetsAt?.timeIntervalSince1970,
         t.codexResetsAt?.timeIntervalSince1970, t.baseCommit, t.checkpointClaude, t.checkpointCodex, t.lastClaudeEvent, t.codexSummary,
         t.returnRequested ? 1 : 0, t.deliveredToClaude ? 1 : 0, t.simulated ? 1 : 0, t.created.timeIntervalSince1970, t.updated.timeIntervalSince1970,
         t.codexMark, t.codexPath, t.codexSeen?.timeIntervalSince1970, t.instruction]
    }

    static func row(_ r: Row) -> ContinuityTask {
        func d(_ i: Int32) -> Date? { r.date(i) }
        var t = ContinuityTask(id: r.text(0), project: r.text(1), claudeSession: r.optionalText(2), claudeTranscript: r.optionalText(3),
                              claudeEntrypoint: r.optionalText(4), claudeModel: r.optionalText(5), claudePermissionMode: r.optionalText(6),
                              codexThread: r.optionalText(7), owner: ContinuityOwner(rawValue: r.text(8)) ?? .none,
                              state: ContinuityState(rawValue: r.text(9)) ?? .active, limitKind: r.optionalText(10), limitConfirmed: r.int(11) != 0,
                              claudeResetsAt: d(12), codexResetsAt: d(13), baseCommit: r.optionalText(14), checkpointClaude: r.optionalText(15),
                              checkpointCodex: r.optionalText(16), lastClaudeEvent: r.optionalText(17), codexSummary: r.optionalText(18),
                              returnRequested: r.int(19) != 0, deliveredToClaude: r.int(20) != 0, simulated: r.int(21) != 0,
                              created: Date(timeIntervalSince1970: r.double(22)), updated: Date(timeIntervalSince1970: r.double(23)))
        t.codexMark = r.optionalText(24); t.codexPath = r.optionalText(25); t.codexSeen = d(26); t.instruction = r.optionalText(27)
        return t
    }
}
