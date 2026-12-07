import Foundation

/// Saved points of a project folder that never touch the owner's working tree, index, branch or stash:
/// tracked and untracked (not ignored) files are written through a private index into a commit kept under
/// `refs/crosspoint/<task>/<label>`.
public enum WorkspaceSnapshot {
    public static func take(project: URL, task: String, label: String) async throws -> String {
        guard try await git(["rev-parse", "--is-inside-work-tree"], project) == "true" else {
            throw ContinuityError.handoff("\(project.path) is not a git repository")
        }
        if let state = await inProgressOperation(project) {
            throw ContinuityError.handoff("a \(state) is in progress in the project; finish or abort it first")
        }
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("crosspoint-index-\(task)-\(label)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let env = ["GIT_INDEX_FILE": index.path, "GIT_AUTHOR_NAME": "crosspoint", "GIT_AUTHOR_EMAIL": "crosspoint@localhost",
                   "GIT_COMMITTER_NAME": "crosspoint", "GIT_COMMITTER_EMAIL": "crosspoint@localhost"]
        let head = try? await git(["rev-parse", "--verify", "HEAD"], project)
        if let head { _ = try await git(["read-tree", head], project, env) }
        _ = try await git(["add", "-A"], project, env)
        let tree = try await git(["write-tree"], project, env)
        let sha = try await git(["commit-tree", tree] + (head.map { ["-p", $0] } ?? []) + ["-m", "crosspoint snapshot \(task) \(label)"], project, env)
        _ = try await git(["update-ref", "refs/crosspoint/\(task)/\(label)", sha], project)
        return sha
    }

    /// `git diff --name-status a b`, one "M\tpath" line per change.
    public static func changes(project: URL, from a: String, to b: String) async throws -> [String] {
        try await git(["diff", "--name-status", a, b], project).split(separator: "\n").map(String.init)
    }

    public static func head(_ project: URL) async -> String? { try? await git(["rev-parse", "--verify", "HEAD"], project) }

    static func inProgressOperation(_ project: URL) async -> String? {
        guard let gitDir = try? await git(["rev-parse", "--absolute-git-dir"], project) else { return nil }
        let fm = FileManager.default
        for (f, name) in [("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"), ("rebase-apply", "rebase"),
                          ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert")] where fm.fileExists(atPath: gitDir + "/" + f) {
            return name
        }
        return nil
    }

    @discardableResult
    static func git(_ args: [String], _ dir: URL, _ env: [String: String] = [:]) async throws -> String {
        let o = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/git"), args, in: dir, timeout: 120, environment: env)
        guard o.status == 0 else { throw ContinuityError.handoff("git \(args.first ?? ""): \(o.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
        return o.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
