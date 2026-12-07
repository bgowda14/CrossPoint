import Foundation

/// The background service's one job, run once a minute by macOS (launchd): compare stored reset times with the
/// clock, recover work whose process died, and start the next step. It never calls a model itself, needs no other
/// program and no server, and catches up by itself after sleep or a restart.
public struct ContinuityScheduler: Sendable {
    public var store: ContinuityStore
    public var runner: ContinuityRunner
    /// Starts a background step (`run` or `return`) for a task; tests replace it.
    public var start: @Sendable (String, String) -> Void = { Background.start($0, $1) }
    public var now: @Sendable () -> Date = { Date() }

    public init(store: ContinuityStore, runner: ContinuityRunner) { self.store = store; self.runner = runner }

    public struct Action: Equatable, Sendable { public var task: String; public var what: String }

    @discardableResult
    public func tick() async -> [Action] {
        var done: [Action] = []
        for t in (try? store.continuityTasks(limit: 200, includeClosed: false)) ?? [] {
            // Held by a live process? Then it is doing its job, however long the computer slept.
            guard let free = try? RunLock.acquire(t.id) else { continue }
            var what = await step(t)
            if let w = what { done.append(Action(task: t.id, what: w)) }
            // A recovered task takes its next step right away instead of a minute later.
            if what?.hasPrefix("recovered") == true, let again = try? store.continuityTask(t.id) {
                what = await step(again)
                if let w = what { done.append(Action(task: t.id, what: w)) }
            }
            withExtendedLifetime(free) {}
        }
        return done
    }

    func step(_ t: ContinuityTask) async -> String? {
        guard let project = runner.config.project(containing: t.project)?.project else { return nil }
        let claudeBack = t.claudeResetsAt.map { now() >= $0 }
        switch (t.owner, t.state) {
        case (.transferring, _):
            guard WorkerProcess.stopLeftover(t.id), (try? store.transfer(t.id, from: .transferring, to: .claude)) == true else { return nil }
            try? store.setState(t.id, .handoffFailed)
            try? store.log(t.id, "recovered", ["why": "the handoff was cut off before Codex started; Claude holds the task"])
            return "recovered-transfer"
        case (.codex, _):
            guard WorkerProcess.stopLeftover(t.id) else { return nil }
            await runner.release(t.id, status: "lost", report: "", steered: false)
            try? store.log(t.id, "recovered", ["why": "Codex's process ended without finishing; the folder is free again"])
            return "recovered-codex"
        case (.returning, _):
            guard WorkerProcess.stopLeftover(t.id), (try? store.transfer(t.id, from: .returning, to: .none)) == true else { return nil }
            try? store.setState(t.id, .codexStopped); try? store.setDelivered(t.id, false)
            try? store.log(t.id, "recovered", ["why": "the return to Claude was cut off; it will be tried again"])
            return "recovered-return"

        case (.claude, .handoffFailed):
            // Cut off, not refused: try again while Claude is still out.
            guard project.autoFallback, project.mayShareWithCodex, t.limitConfirmed, claudeBack == false,
                  ((try? store.continuityEvents(t.id)) ?? []).last(where: { $0.kind == "recovered" || $0.kind == "handoff.failed" })?.kind == "recovered",
                  attempts(t, "handoff.started") else { return nil }
            start("run", t.id); return "retry-handoff"
        case (.none, .codexInterrupted) where claudeBack != true:
            guard project.mayShareWithCodex, t.codexResetsAt.map({ now() >= $0 }) ?? true, attempts(t, "codex.continue") else { return nil }
            start("run", t.id); return "continue-codex"
        case (.none, .codexDone), (.none, .codexStopped), (.none, .codexInterrupted):
            guard !t.deliveredToClaude, project.effectiveReturn != .manual, claudeBack == true else { return nil }
            if t.isHeadless {
                guard ((try? store.count(t.id, "claude.resume_failed", since: "codex.finished")) ?? 0) < ContinuityRunner.maxAttempts else { return nil }
                start("return", t.id); return "return"
            }
            guard !waiting(t) else { return nil }   // the open conversation wakes by itself
            guard ((try? store.count(t.id, "notified.claude_back", since: "codex.finished")) ?? 0) == 0 else { return nil }
            try? store.log(t.id, "notified.claude_back")
            runner.notify("CrossPoint: Claude should be available again", "Continue your Claude session for \(t.folder.lastPathComponent): it picks up where Codex \(t.state == .codexDone ? "finished" : "stopped").")
            return "notified"

        case (.claude, .parked):
            // Both were out. Whoever is back first continues.
            if claudeBack == true {
                guard !waiting(t) else { return nil }
                try? store.setState(t.id, .active); try? store.log(t.id, "unparked", ["by": "claude"])
                runner.notify("CrossPoint: Claude should be available again", "\(t.folder.lastPathComponent) is waiting in its Claude session.")
                return "unparked-claude"
            }
            if let r = t.codexResetsAt, now() >= r {
                try? store.log(t.id, "unparked", ["by": "codex"]); start("run", t.id); return "unparked-codex"
            }
            return nil
        default: return nil
        }
    }

    /// The conversation is still open and waits for the reset itself (`hook wait`).
    func waiting(_ t: ContinuityTask) -> Bool {
        do { return try RunLock.acquire(t.id, "wait") == nil } catch { return false }
    }

    /// Automatic tries are bounded per limit, so a broken setup can never loop.
    func attempts(_ t: ContinuityTask, _ kind: String) -> Bool { ((try? store.count(t.id, kind, since: "claude.stop_failure")) ?? 99) < ContinuityRunner.maxAttempts }
}
