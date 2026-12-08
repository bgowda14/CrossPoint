import Foundation

/// Where the owner sees Codex: its app, or Codex itself in a new terminal window.
/// A terminal window is used when Claude runs in a terminal, and when no app opens Codex's links.
enum CodexWindow {
    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The script a new terminal window runs. It deletes itself, and starts Codex on the owner's ChatGPT plan only,
    /// able to change this project's folder and asking before anything beyond it.
    static func script(codex: String, thread: String, project: String, plan: Bool, model: String?, prompt: String?) -> String {
        var args = ["resume", "-c", "forced_login_method=\"chatgpt\"", "-C", project, "-s", plan ? "read-only" : "workspace-write", "-a", "on-request"]
        if let model { args += ["-m", model] }
        args += ["--", thread] + (prompt.map { [$0] } ?? [])
        let blocked = ProcessInfo.processInfo.environment.keys.filter(ChildEnvironment.isBlocked)
        let unset = Set(blocked).union(ChildEnvironment.billingNames).sorted().filter { $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }
        return """
        #!/bin/sh
        rm -f -- "$0"
        unset \(unset.joined(separator: " "))
        export PATH="$PATH":\(quoted(ProcessRunner.addedPaths.joined(separator: ":")))
        cd \(quoted(project)) || exit 1
        exec \(quoted(codex)) \(args.map(quoted).joined(separator: " "))

        """
    }

    /// Opens it. `launch` is macOS `open` (tests pass their own).
    static func open(_ t: ContinuityTask, _ project: ContinuityProject, prompt: String?, launch: (String) -> Bool) -> Bool {
        guard let thread = t.codexThread, let codex = ProcessRunner.find("codex") else { return false }
        let dir = Home.url.appendingPathComponent("open"), file = dir.appendingPathComponent("codex-\(t.id).command")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(script(codex: codex.path, thread: thread, project: t.project, plan: t.claudePermissionMode == "plan",
                            model: project.codexModel, prompt: prompt).utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch { return false }
        return launch(file.path)
    }

    /// Codex's own sign-in, in a new terminal window. The owner signs in there and in the browser; CrossPoint sees none of it.
    static func loginScript(codex: String) -> String {
        let unset = Set(ProcessInfo.processInfo.environment.keys.filter(ChildEnvironment.isBlocked)).union(ChildEnvironment.billingNames)
            .sorted().filter { $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }
        return """
        #!/bin/sh
        rm -f -- "$0"
        unset \(unset.joined(separator: " "))
        export PATH="$PATH":\(quoted(ProcessRunner.addedPaths.joined(separator: ":")))
        if \(quoted(codex)) -c \(quoted("forced_login_method=\"chatgpt\"")) login; then
          echo; echo "Signed in. Close this window, then in Claude type: /crosspoint:switch codex"
        else
          echo; echo "Not signed in. Type /crosspoint:login in Claude to try again."
        fi

        """
    }

    static func openLogin(codex: String, launch: (String) -> Bool) -> Bool {
        let dir = Home.url.appendingPathComponent("open"), file = dir.appendingPathComponent("codex-login.command")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(loginScript(codex: codex).utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch { return false }
        return launch(file.path)
    }

    /// `/usr/bin/open` with a link or a file. Never during tests or rehearsals.
    static let launch: @Sendable (String) -> Bool = { target in
        guard !Home.underTests, ProcessInfo.processInfo.environment["CROSSPOINT_NO_NOTIFICATIONS"] == nil else { return false }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [target]
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
