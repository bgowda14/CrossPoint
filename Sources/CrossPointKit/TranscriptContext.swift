import Foundation

/// What the destination agent needs from a Claude Code session, read (never written) from its JSONL transcript.
public struct TranscriptContext: Codable, Sendable, Equatable {
    public struct Prompt: Codable, Sendable, Equatable { public var at: String?; public var text: String }
    public struct Attachment: Codable, Sendable, Equatable {
        /// Where the file came from (a path, or "pasted image").
        public var origin: String
        /// The copy CrossPoint keeps in the task folder.
        public var path: String
        public var isImage: Bool
    }
    /// The owner's exact messages, in order (tool results and system notes left out).
    public var prompts: [Prompt] = []
    public var attachments: [Attachment] = []
    public var lastAssistantText: String = ""
    /// The conversation in order, both sides (used when Codex already knows the earlier part).
    public struct Line: Codable, Sendable, Equatable { public var owner: Bool; public var text: String }
    public var dialogue: [Line] = []
    public var toolUseCounts: [String: Int] = [:]
    /// The last main-conversation event, so a later return can say what is new.
    public var lastEventId: String?
    /// "claude-desktop", "cli", "sdk-cli", ... (how the session was started).
    public var entrypoint: String?
    public var model: String?
    public var permissionMode: String?

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff"]

    /// Reads a transcript and copies every accessible attachment into `attachmentsDir`.
    /// Desktop uploads are files referenced as `@"path"`; pasted CLI images are base64 blocks.
    public static func read(transcript: URL, attachmentsDir: URL, after: String? = nil) throws -> TranscriptContext {
        let text = try String(contentsOf: transcript, encoding: .utf8)
        try Home.makePrivate(attachmentsDir)
        var c = TranscriptContext()
        var copied: [String: String] = [:]
        func copy(_ src: String) -> String? {
            if let done = copied[src] { return done }
            guard FileManager.default.fileExists(atPath: src) else { return nil }
            var dst = attachmentsDir.appendingPathComponent((src as NSString).lastPathComponent)
            if FileManager.default.fileExists(atPath: dst.path) { dst = attachmentsDir.appendingPathComponent("\(copied.count + 1)-\(dst.lastPathComponent)") }
            guard (try? FileManager.default.copyItem(atPath: src, toPath: dst.path)) != nil else { return nil }
            copied[src] = dst.path
            return dst.path
        }
        // `after` is an event the other side already knows. If it is gone, everything counts as new.
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)[...]
        if let after, let i = lines.lastIndex(where: { $0.contains("\"uuid\":\"\(after)\"") }) { lines = lines[(i + 1)...]; c.lastEventId = after }
        for line in lines {
            guard let d = line.data(using: .utf8), let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            let type = e["type"] as? String
            guard type == "user" || type == "assistant" else { continue }
            if (e["isSidechain"] as? Bool) == true || (e["isMeta"] as? Bool) == true || (e["isCompactSummary"] as? Bool) == true { continue }
            // Claude Code records its own errors as assistant messages with a placeholder model: not Claude's words.
            if (e["isApiErrorMessage"] as? Bool) == true { continue }
            if let o = e["origin"] as? [String: Any], let k = o["kind"] as? String, k != "human" { continue }
            if let id = e["uuid"] as? String { c.lastEventId = id }
            if let ep = e["entrypoint"] as? String { c.entrypoint = ep }
            if let pm = e["permissionMode"] as? String { c.permissionMode = pm }
            let msg = e["message"] as? [String: Any] ?? [:]
            var blocks: [[String: Any]] = []
            if let s = msg["content"] as? String { blocks = [["type": "text", "text": s]] }
            else if let a = msg["content"] as? [[String: Any]] { blocks = a }
            if type == "user" {
                var parts: [String] = []
                for b in blocks {
                    switch b["type"] as? String {
                    case "text": parts.append(b["text"] as? String ?? "")
                    case "image":
                        if let src = b["source"] as? [String: Any], (src["type"] as? String) == "base64",
                           let b64 = src["data"] as? String, let data = Data(base64Encoded: b64) {
                            let ext = ((src["media_type"] as? String) ?? "image/png").split(separator: "/").last.map(String.init) ?? "png"
                            let dst = attachmentsDir.appendingPathComponent("pasted-\(e["uuid"] as? String ?? "x")-\(c.attachments.count + 1).\(ext)")
                            if (try? data.write(to: dst)) != nil { c.attachments.append(Attachment(origin: "pasted image", path: dst.path, isImage: true)) }
                        }
                    default: break
                    }
                }
                let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if joined.isEmpty || joined.hasPrefix("<command-") || joined.hasPrefix("<local-command") || joined.hasPrefix("/crosspoint:") { continue }
                if joined.hasPrefix(CodexProgress.mark) { continue }   // what CrossPoint told Claude, not the owner
                    c.prompts.append(Prompt(at: e["timestamp"] as? String, text: joined)); c.dialogue.append(Line(owner: true, text: joined))
                for src in atPaths(joined) {
                    if c.attachments.contains(where: { $0.origin == src }) { continue }
                    if let dst = copy(src) {
                        let ext = (src as NSString).pathExtension.lowercased()
                        c.attachments.append(Attachment(origin: src, path: dst, isImage: imageExtensions.contains(ext)))
                    }
                }
            } else {
                if let m = msg["model"] as? String, m != "<synthetic>" { c.model = m }
                for b in blocks {
                    if (b["type"] as? String) == "text", let t = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        c.lastAssistantText = t; c.dialogue.append(Line(owner: false, text: t))
                    } else if (b["type"] as? String) == "tool_use", let n = b["name"] as? String {
                        c.toolUseCounts[n, default: 0] += 1
                    }
                }
            }
        }
        return c
    }

    /// What to call this conversation elsewhere: the name it has in Claude, else the owner's first words, else the folder.
    static func title(transcript: String, prompts: [Prompt], folder: String) -> String {
        var own: String?, ai: String?
        for l in ((try? String(contentsOfFile: transcript, encoding: .utf8)) ?? "").split(separator: "\n") where l.contains("-title\"") {
            guard let e = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { continue }
            if e["type"] as? String == "custom-title" { own = e["customTitle"] as? String ?? own }
            if e["type"] as? String == "ai-title" { ai = e["aiTitle"] as? String ?? ai }
        }
        let said = prompts.first { !$0.text.hasPrefix("<") && !$0.text.hasPrefix("/") }?.text.replacing(/@"[^"]+"|@\/\S+/, with: "")
        let name = [own, ai, said].compactMap { $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.first { !$0.isEmpty && !$0.hasPrefix("/") } ?? "Claude conversation in \(folder)"
        return name.count > 70 ? String(name.prefix(69)) + "…" : name
    }

    /// `@"/path with spaces"` and `@/plain/path` references in a prompt.
    static func atPaths(_ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"@"([^"]+)"|@(/[^\s"]+)"#)
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            for g in [1, 2] { if let r = Range(m.range(at: g), in: s) { return String(s[r]) } }
            return nil
        }
    }
}

extension TranscriptContext {
    /// Files the owner names with @ in a switch instruction travel like any other attachment.
    mutating func attach(_ instruction: String, _ dir: URL) throws {
        for src in Self.atPaths(instruction) where !attachments.contains(where: { $0.origin == src }) && FileManager.default.fileExists(atPath: src) {
            let dst = dir.appendingPathComponent("\(attachments.count + 1)-\((src as NSString).lastPathComponent)")
            if !FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.copyItem(atPath: src, toPath: dst.path) }
            attachments.append(Attachment(origin: src, path: dst.path, isImage: Self.imageExtensions.contains((src as NSString).pathExtension.lowercased())))
        }
    }
}

extension ContinuityTask {
    /// A switch by hand without an instruction: Codex gets the conversation and waits for the owner.
    var waitsForOwner: Bool { limitKind == "manual" && instruction == nil }
}
