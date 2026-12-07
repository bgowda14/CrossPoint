import Foundation

/// A JSON object crossing concurrency boundaries (read-only after parsing).
public struct JSONObject: @unchecked Sendable {
    public let value: [String: Any]
    public init(_ v: [String: Any]) { value = v }
    public subscript(_ k: String) -> Any? { value[k] }
    public var method: String? { value["method"] as? String }
    public var params: [String: Any] { value["params"] as? [String: Any] ?? [:] }
}

/// Client for `codex app-server` (newline-delimited JSON-RPC over stdio), the supported way to drive Codex
/// threads. Runs the owner's own `codex` with a clean environment, so it can only use the owner's ChatGPT sign-in.
/// Approval requests from the server are always declined: CrossPoint never widens what Codex may do.
public final class CodexAppServer: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<JSONObject, Error>] = [:]
    private var buffer = Data()
    private var stderrTail = Data()
    private var closed = false
    private var queue: [JSONObject] = []
    private var waiter: (token: Int, c: CheckedContinuation<JSONObject?, Never>)?
    private var waiterToken = 0

    public init(folder: URL, executable: URL? = nil, arguments: [String] = ["app-server"]) throws {
        guard let exe = executable ?? ProcessRunner.find("codex") else { throw ContinuityError.missing(.codex) }
        process.executableURL = exe
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = ProcessRunner.childEnvironment()
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in self?.received(h.availableData) }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let self else { return }
            let d = h.availableData
            self.lock.withLock { self.stderrTail.append(d); if self.stderrTail.count > 8000 { self.stderrTail = self.stderrTail.suffix(4000) } }
        }
        process.terminationHandler = { [weak self] _ in self?.failAll(ContinuityError.codex("app-server exited")) }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)   // a dead server is an error, not a crash
        try process.run()
    }

    public var pid: Int32 { process.processIdentifier }
    public var isClosed: Bool { lock.withLock { closed } || !process.isRunning }

    public var stderr: String { lock.withLock { String(decoding: stderrTail, as: UTF8.self) } }

    /// `initialize` + `initialized`. Must be the first call.
    @discardableResult
    public func initialize() async throws -> JSONObject {
        let r = try await request("initialize", ["clientInfo": ["name": "crosspoint", "title": "CrossPoint", "version": CrossPointVersion.current],
                                                 "capabilities": ["experimentalApi": true]])
        try send(["method": "initialized"])
        return r
    }

    public func request(_ method: String, _ params: Any?, timeout: TimeInterval = 120) async throws -> JSONObject {
        let id: Int = lock.withLock { defer { nextId += 1 }; return nextId }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONObject, Error>) in
            let isClosed: Bool = lock.withLock { if closed { return true }; pending[id] = c; return false }
            if isClosed { c.resume(throwing: ContinuityError.codex("app-server is closed")); return }
            var msg: [String: Any] = ["method": method, "id": id]
            if let params { msg["params"] = params }
            do { try send(msg) } catch { take(id)?.resume(throwing: error); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.take(id)?.resume(throwing: ContinuityError.codex("\(method) timed out"))
            }
        }
    }

    /// The next notification from the server, or nil after `timeout` seconds (or once closed). One reader at a time.
    public func nextNotification(timeout: TimeInterval) async -> JSONObject? {
        await withCheckedContinuation { (c: CheckedContinuation<JSONObject?, Never>) in
            let ready: (JSONObject?, Bool) = lock.withLock {
                if !queue.isEmpty { return (queue.removeFirst(), true) }
                if closed { return (nil, true) }
                waiterToken += 1; waiter = (waiterToken, c); return (nil, false)
            }
            if ready.1 { c.resume(returning: ready.0); return }
            let token: Int = lock.withLock { waiterToken }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0.05, timeout)) { [weak self] in
                guard let self else { return }
                let w: CheckedContinuation<JSONObject?, Never>? = self.lock.withLock {
                    guard let w = self.waiter, w.token == token else { return nil }
                    self.waiter = nil; return w.c
                }
                w?.resume(returning: nil)
            }
        }
    }

    /// Waits for the first notification with `method`; every other notification is passed to `seen`.
    public func waitFor(_ method: String, timeout: TimeInterval, seen: (JSONObject) -> Void = { _ in }) async -> JSONObject? {
        let deadline = Date().addingTimeInterval(timeout)
        while deadline.timeIntervalSinceNow > 0 {
            guard let n = await nextNotification(timeout: deadline.timeIntervalSinceNow) else { return nil }
            if n.method == method { return n }
            seen(n)
        }
        return nil
    }

    public func close() {
        lock.withLock { closed = true }
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        failAll(ContinuityError.codex("closed"))
        let w: CheckedContinuation<JSONObject?, Never>? = lock.withLock { let c = waiter?.c; waiter = nil; return c }
        w?.resume(returning: nil)
    }

    deinit { if process.isRunning { process.terminate() } }

    // MARK: plumbing

    private func send(_ obj: [String: Any]) throws {
        var d = try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
        d.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: d)
    }

    private func deliver(_ n: JSONObject) {
        let w: CheckedContinuation<JSONObject?, Never>? = lock.withLock {
            if let w = waiter { waiter = nil; return w.c }
            queue.append(n); return nil
        }
        w?.resume(returning: n)
    }

    private func take(_ id: Int) -> CheckedContinuation<JSONObject, Error>? { lock.withLock { pending.removeValue(forKey: id) } }

    private func failAll(_ e: Error) {
        let all: [CheckedContinuation<JSONObject, Error>] = lock.withLock { let v = Array(pending.values); pending = [:]; return v }
        all.forEach { $0.resume(throwing: e) }
    }

    private func received(_ d: Data) {
        if d.isEmpty { return }
        let lines: [Data] = lock.withLock {
            buffer.append(d)
            var out: [Data] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                out.append(buffer[buffer.startIndex..<nl]); buffer = Data(buffer[buffer.index(after: nl)...])
            }
            return out
        }
        for l in lines {
            guard let o = try? JSONSerialization.jsonObject(with: l) as? [String: Any] else { continue }
            if let id = o["id"] as? Int, o["method"] == nil {
                if let err = o["error"] as? [String: Any] {
                    take(id)?.resume(throwing: ContinuityError.codex("\(err["message"] ?? err)"))
                } else {
                    take(id)?.resume(returning: JSONObject(o["result"] as? [String: Any] ?? [:]))
                }
            } else if o["method"] != nil, let id = o["id"] {
                // A request from the server (approval, elicitation...): decline. CrossPoint never grants more access.
                try? send(["id": id, "result": ["decision": "decline"]])
                deliver(JSONObject(["method": "crosspoint/declined", "params": o]))
            } else {
                deliver(JSONObject(o))
            }
        }
    }
}
