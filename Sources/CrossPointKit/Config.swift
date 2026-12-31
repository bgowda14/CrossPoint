import Foundation

/// When Codex is covering for Claude, how CrossPoint brings the work back once Claude is available again.
public enum ContinuityReturnPolicy: String, Codable, Sendable, CaseIterable {
    /// Ask Codex to finish the step it is on, then hand back (default).
    case checkpoint
    /// Let Codex finish the whole task, then hand back.
    case finish
    /// Stop Codex at once (gracefully interrupted), then hand back.
    case immediate
    /// Never hand back on its own; the owner runs `/crosspoint:switch claude`.
    case manual
}

/// One folder the owner has authorized for continuity, with its own policy. Nothing outside these folders is
/// ever read, moved or written by the continuity layer.
public struct ContinuityProject: Codable, Sendable, Equatable {
    public var path: String
    /// Hand off automatically on a confirmed usage limit. Off: CrossPoint only records and tells the owner.
    public var autoFallback: Bool = true
    /// Providers this project's conversation may be shared with (explicit consent; empty = none).
    public var shareWith: [AIProvider] = []
    /// Who should hold the work when both can. Claude: it comes back as `returnPolicy` says.
    /// Codex: once work has moved to Codex it stays there until it is finished or Codex runs out.
    public var preferred: AIProvider = .claude
    public var returnPolicy: ContinuityReturnPolicy = .checkpoint
    /// A bare `rate_limit` without status-line proof may be a temporary 429. Off by default.
    public var handoffOnUnconfirmedLimit: Bool = false
    /// Model to use per provider when CrossPoint starts it; nil keeps the provider's or session's own choice.
    public var claudeModel: String?
    public var codexModel: String?
    /// Work CrossPoint starts may run in a conversation that has full access in the Codex app (explicit consent).
    public var fullAccessInApp: Bool = false
    /// Where a new Claude conversation goes: the folder's last Codex chat ("continue") or its own ("new"). Nil: ask at the first manual switch.
    public var codexChat: String?
    /// Show limits in this project's status line (chained with the owner's own).
    public var statusLine: Bool = true
    /// The `statusLine` value this project's local settings had before (JSON), restored on removal.
    public var previousStatusLine: String?

    public init(path: String, shareWith: [AIProvider] = [.codex]) { self.path = path; self.shareWith = shareWith }

    enum CodingKeys: String, CodingKey { case path, autoFallback, shareWith, preferred, returnPolicy, handoffOnUnconfirmedLimit, claudeModel, codexModel, fullAccessInApp, codexChat, statusLine, previousStatusLine }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        autoFallback = try c.decodeIfPresent(Bool.self, forKey: .autoFallback) ?? true
        shareWith = try c.decodeIfPresent([AIProvider].self, forKey: .shareWith) ?? []
        preferred = try c.decodeIfPresent(AIProvider.self, forKey: .preferred) ?? .claude
        returnPolicy = try c.decodeIfPresent(ContinuityReturnPolicy.self, forKey: .returnPolicy) ?? .checkpoint
        handoffOnUnconfirmedLimit = try c.decodeIfPresent(Bool.self, forKey: .handoffOnUnconfirmedLimit) ?? false
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel)
        codexModel = try c.decodeIfPresent(String.self, forKey: .codexModel)
        fullAccessInApp = try c.decodeIfPresent(Bool.self, forKey: .fullAccessInApp) ?? false
        codexChat = try c.decodeIfPresent(String.self, forKey: .codexChat)
        statusLine = try c.decodeIfPresent(Bool.self, forKey: .statusLine) ?? true
        previousStatusLine = try c.decodeIfPresent(String.self, forKey: .previousStatusLine)
    }

    /// Codex may receive this project's conversation.
    public var mayShareWithCodex: Bool { shareWith.contains(.codex) }
    /// The return policy that applies, given who is preferred.
    public var effectiveReturn: ContinuityReturnPolicy {
        preferred == .codex && (returnPolicy == .checkpoint || returnPolicy == .immediate) ? .finish : returnPolicy
    }
}

/// `~/.crosspoint/config.json`: the allowlist. Personal (paths), never committed.
public struct ContinuityConfig: Codable, Sendable, Equatable {
    public var projects: [ContinuityProject] = []
    /// Where `codex` is, when the owner had to say (`setup --codex-path`).
    public var codexPath: String?
    /// `setup --update-check off` stores false; otherwise a newer release is looked for once a day.
    public var updateCheck: Bool?
    public init(projects: [ContinuityProject] = []) { self.projects = projects }

    public static var file: URL { Home.config }

    public static func load(from url: URL = file) -> ContinuityConfig {
        guard let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(ContinuityConfig.self, from: d) else { return ContinuityConfig() }
        return c
    }

    public func save(to url: URL = file) throws {
        try Home.makePrivate(url.deletingLastPathComponent())
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(self).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Resolves symlinks and `..` so a path cannot pretend to be inside an authorized folder.
    public static func canonical(_ path: String) -> String {
        let expanded = Home.expand(path)
        guard let r = realpath(expanded, nil) else { return URL(fileURLWithPath: expanded).standardizedFileURL.path }
        defer { free(r) }
        return String(cString: r)
    }

    /// The authorized project that contains `path` (the deepest match), with its canonical root.
    public func project(containing path: String) -> (root: String, project: ContinuityProject)? {
        let p = Self.canonical(path)
        return projects
            .map { (Self.canonical($0.path), $0) }
            .filter { p == $0.0 || p.hasPrefix($0.0.hasSuffix("/") ? $0.0 : $0.0 + "/") }
            .max { $0.0.count < $1.0.count }
            .map { (root: $0.0, project: $0.1) }
    }

    /// The project's settings as they are now: a long wait must notice a change. Tests pass their own.
    static func project(for path: String, or given: ContinuityConfig) -> ContinuityProject? {
        (FileManager.default.fileExists(atPath: file.path) ? load() : given).project(containing: path)?.project
    }

    /// Adds or replaces a project. Refuses the home folder itself and `/`: authorization is per project.
    public mutating func authorize(_ project: ContinuityProject) throws {
        let root = Self.canonical(project.path)
        let home = Self.canonical(Home.user.path)
        guard root != "/", root != home, FileManager.default.fileExists(atPath: root) else {
            throw ContinuityError.notAllowed("authorize a project folder, not \(root == "/" ? "/" : root == home ? "your home folder" : "a missing folder")")
        }
        var p = project; p.path = root
        projects.removeAll { Self.canonical($0.path) == root }
        projects.append(p)
    }

    public mutating func remove(_ path: String) -> Bool {
        let root = Self.canonical(path)
        let before = projects.count
        projects.removeAll { Self.canonical($0.path) == root }
        return projects.count != before
    }
}

public enum ContinuityError: Error, LocalizedError, Equatable {
    case notAllowed(String)
    case handoff(String)
    case codex(String)
    case store(String)
    case missing(AIProvider)
    public var errorDescription: String? {
        switch self {
        case .notAllowed(let m): "Not allowed: \(m)"
        case .handoff(let m): "Handoff failed: \(m)"
        case .codex(let m): "Codex: \(m)"
        case .store(let m): "CrossPoint's records: \(m)"
        case .missing(let p): p == .codex
            ? "CrossPoint could not find the codex program. It looked on your PATH, in the usual install folders and inside the Codex app. Install the Codex app or the Codex CLI (\(p.installHint)), or say where it is: /crosspoint:setup --codex-path /path/to/codex"
            : "the \(p.displayName) command-line tool is not installed (\(p.installHint))"
        }
    }
}
