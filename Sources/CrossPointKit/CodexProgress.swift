import Foundation

/// What happened in a Codex thread after a given point, read through Codex's own app-server (no model call).
/// It covers everything, also what the owner typed to Codex in its app or terminal after the switch.
public struct CodexProgress: Sendable, Equatable {
    public enum Entry: Sendable, Equatable {
        case owner(String)
        case codex(String)
        case command(String, Int?)
        case attachment(String)
        case files([String])
        /// A connector (MCP) or app tool Codex used: it may have changed something outside the folder.
        case tool(String, String)
    }
    public var entries: [Entry] = []
    /// The newest turn in the thread: the point to continue from next time.
    public var lastTurn: String?
    /// A turn is running right now (in the Codex app, its terminal, or anywhere else).
    public var busy = false
    /// Codex's record of the thread. Only its modification time is used, to notice new work without starting Codex.
    public var path: String?

    /// Notes CrossPoint itself adds to a thread start with this, so they are never reported back as the owner's words.
    static let mark = "[CrossPoint]"
    static let ownerMark = "--- The owner's new instruction, word for word ---"

    static func modified(_ path: String?) -> Date? {
        path.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }
    }

    static func read(_ s: CodexAppServer, thread: String, after: String?, now: Date = Date()) async throws -> CodexProgress {
        let r = try await s.request("thread/read", ["threadId": thread, "includeTurns": true], timeout: 15)
        guard let t = r["thread"] as? [String: Any] else { throw ContinuityError.codex("the thread could not be read") }
        return parse(t, after: after, now: now)
    }

    /// What the conversation may do where it is open, from the last settings Codex recorded for it. Nil when unclear.
    enum Access { case readOnly, folder, full }
    static func access(_ path: String?, project: String) -> Access? {
        guard let path, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var last: [String: Any]?
        for l in text.split(separator: "\n") where l.contains("\"thread_settings_applied\"") || l.contains("\"turn_context\"") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any], let p = o["payload"] as? [String: Any] else { continue }
            if o["type"] as? String == "turn_context" { last = p["permission_profile"] as? [String: Any] }
            else if p["type"] as? String == "thread_settings_applied" { last = (p["thread_settings"] as? [String: Any])?["permission_profile"] as? [String: Any] }
        }
        guard let last, let type = last["type"] as? String else { return nil }
        guard type == "managed" else { return type == "disabled" ? .full : nil }
        guard let fs = last["file_system"] as? [String: Any], fs["type"] as? String == "restricted", last["network"] as? String == "restricted",
              let entries = fs["entries"] as? [[String: Any]] else { return .full }
        let root = ContinuityConfig.canonical(project)
        var inFolder = false
        for e in entries where e["access"] as? String != "read" && e["access"] as? String != "none" {
            let p = e["path"] as? [String: Any]
            if let x = p?["path"] as? String {
                let c = ContinuityConfig.canonical(x)
                if c == root { inFolder = true } else if !c.hasPrefix(root + "/") { return .full }
            } else if !["slash_tmp", "tmpdir"].contains((p?["value"] as? [String: Any])?["kind"] as? String ?? "") { return .full }
        }
        return inFolder ? .folder : .readOnly
    }

    /// One turn, found by its id or by the id we gave our message.
    struct Turn { var id: String, status: String, ended: Bool, outOfPlan: Bool, report: String?, path: String? }
    static func turn(_ s: CodexAppServer, _ thread: String, id: String? = nil, client: String? = nil) async throws -> Turn? {
        let r = try await s.request("thread/read", ["threadId": thread, "includeTurns": true], timeout: 15)
        guard let t = r["thread"] as? [String: Any], let x = (t["turns"] as? [[String: Any]])?.last(where: { turn in
            id != nil ? turn["id"] as? String == id : (turn["items"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "userMessage" && $0["clientId"] as? String == client }
        }), let found = x["id"] as? String else { return nil }
        let said = (x["items"] as? [[String: Any]] ?? []).last { $0["type"] as? String == "agentMessage" }?["text"] as? String
        return Turn(id: found, status: x["status"] as? String ?? "completed", ended: x["completedAt"] as? NSNumber != nil,
                    outOfPlan: "\(x["error"] ?? "")".lowercased().contains("usagelimit"), report: said, path: t["path"] as? String)
    }

    static func parse(_ thread: [String: Any], after: String?, now: Date) -> CodexProgress {
        var p = CodexProgress()
        p.path = thread["path"] as? String
        let turns = thread["turns"] as? [[String: Any]] ?? []
        p.lastTurn = turns.last?["id"] as? String
        if let last = turns.last, last["completedAt"] as? NSNull != nil || last["completedAt"] == nil, ["inProgress", "interrupted"].contains(last["status"] as? String ?? "") {
            // Another process's running turn is reported as interrupted, without an end. A recent write means it is alive.
            p.busy = (last["status"] as? String) == "inProgress" || modified(p.path).map { now.timeIntervalSince($0) < 600 } ?? false
        }
        if p.busy { p.lastTurn = turns.count > 1 ? turns[turns.count - 2]["id"] as? String : nil }   // read the running one again when it has ended
        let start = after.flatMap { a in turns.firstIndex { $0["id"] as? String == a } }.map { $0 + 1 }
            ?? turns.firstIndex { !(($0["id"] as? String) ?? "").hasPrefix("external-import-turn") } ?? turns.count
        let cwd = (thread["cwd"] as? String).map { $0 + "/" } ?? "/"
        for turn in turns.dropFirst(start) {
            let items = turn["items"] as? [[String: Any]] ?? []
            // "I'll look at the file now" adds nothing once there is an answer.
            let answered = items.contains { $0["type"] as? String == "agentMessage" && $0["phase"] as? String == "final_answer" }
            for i in items where !(answered && i["phase"] as? String == "commentary") {
                switch i["type"] as? String {
                case "userMessage":
                    let content = i["content"] as? [[String: Any]] ?? []
                    let ours = content.contains { ($0["text"] as? String)?.hasPrefix(mark) == true }
                    for c in content {
                        switch c["type"] as? String {
                        case "text" where ours:   // one message holds our note and, after it, the owner's own words
                            if let x = c["text"] as? String, let r = x.range(of: ownerMark + "\n", options: .backwards) { p.entries.append(.owner(String(x[r.upperBound...]))) }
                        case "text": if let x = (c["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !x.isEmpty, !x.hasPrefix(mark) { p.entries.append(.owner(x)) }
                        case "localImage": if !ours, let x = c["path"] as? String { p.entries.append(.attachment(x)) }
                        case "image": if !ours { p.entries.append(.attachment("an image pasted in Codex (visible only there)")) }
                        case "mention": if let x = c["path"] as? String { p.entries.append(.attachment(x)) }
                        default: break
                        }
                    }
                case "agentMessage": if let x = (i["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !x.isEmpty { p.entries.append(.codex(x)) }
                case "plan": if let x = i["text"] as? String, !x.isEmpty { p.entries.append(.codex("Plan: " + x)) }
                case "commandExecution": if let x = i["command"] as? String { p.entries.append(.command(x, (i["exitCode"] as? NSNumber)?.intValue)) }
                case "mcpToolCall", "dynamicToolCall":
                    let name = [i["server"] as? String ?? i["namespace"] as? String, i["tool"] as? String].compactMap { $0 }.joined(separator: ".")
                    let args = i["arguments"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    if !name.isEmpty { p.entries.append(.tool("\(name) \(args.prefix(200))", i["status"] as? String ?? "")) }
                case "fileChange":
                    let f = (i["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }.map { $0.hasPrefix(cwd) && cwd != "/" ? String($0.dropFirst(cwd.count)) : $0 }
                    if !f.isEmpty { p.entries.append(.files(f)) }
                default: break
                }
            }
        }
        return p
    }

    /// Every tool call, kept apart from the conversation so that shortening it never hides one.
    public var toolActions: [String] { entries.compactMap { if case .tool(let x, let s) = $0 { "\(x)\(s.isEmpty ? "" : " (\(s))")" } else { nil } } }

    public var ownerMessages: [String] { entries.compactMap { if case .owner(let x) = $0 { x } else { nil } } }

    /// The exchange in order. The owner's words are always whole; Codex's are shortened first when there is too much.
    public func text(limit: Int = .max) -> String {
        func render(_ cap: Int) -> String {
            entries.map { e in
                switch e {
                case .owner(let x): return "Owner to Codex: \(x)"
                case .codex(let x): return "Codex: \(x.count > cap ? String(x.prefix(cap)) + " …" : x)"
                case .command(let x, let c): return "Codex ran: \(x.prefix(200))\(c.map { " (exit \($0))" } ?? "")"
                case .files(let f): return "Codex changed: \(f.joined(separator: ", "))"
                case .attachment(let x): return "Owner attached: \(x)"
                case .tool(let x, let s): return "Codex used a tool: \(x)\(s.isEmpty ? "" : " (\(s))")"
                }
            }.joined(separator: "\n\n")
        }
        for cap in [Int.max, 1500, 500, 150] { let t = render(cap); if t.count <= limit { return t } }
        return "(earlier messages left out)\n…" + render(150).suffix(max(0, limit))
    }
}
