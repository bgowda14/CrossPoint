import Foundation
@testable import CrossPointKit

/// A stand-in for `codex app-server` (SIMULATED): speaks the same newline-delimited JSON-RPC, records every
/// request it receives, and plays one scenario. Nothing reaches OpenAI.
enum FakeCodex {
    static let script = #"""
import json, sys, os, time, threading
mode, log = sys.argv[1], sys.argv[2]
lock = threading.Lock()
def out(o):
    with lock:
        sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def record(m):
    with open(log, "a") as f: f.write(json.dumps(m) + "\n")
state = {"done": False, "reads": 0}
tf = os.path.join(os.path.dirname(log), "thread.json")   # the thread outlives the process, like Codex's own
cf = os.path.join(os.path.dirname(log), "rollout.jsonl")
def turns(): return json.load(open(tf)) if os.path.exists(tf) else []
def merged(c):   # like Codex: all text parts of one message become one
    return [{"type": "text", "text": "".join(x["text"] for x in c if x["type"] == "text")}] + [x for x in c if x["type"] != "text"]
def save(t): json.dump(t, open(tf, "w"))
def finish(status, text):
    if state["done"]: return
    state["done"] = True
    t = turns(); t[-1].update(status=status, completedAt=1); t[-1]["items"].append({"type": "agentMessage", "text": text}); save(t)
    out({"method": "item/completed", "params": {"item": {"type": "agentMessage", "text": text}}})
    out({"method": "turn/completed", "params": {"turn": {"id": t[-1]["id"], "status": status}}})
for line in sys.stdin:
    m = json.loads(line); record(m)
    meth, i = m.get("method"), m.get("id")
    if i is None: continue
    if meth == "initialize": out({"id": i, "result": {"userAgent": "fake"}})
    elif meth == "account/read":
        acct = {"type": "apiKey"} if mode == "apikey" else {"type": "chatgpt", "planType": "plus"}
        out({"id": i, "result": {"account": acct, "requiresOpenaiAuth": True}})
    elif meth == "account/rateLimits/read":
        state["reads"] += 1
        if mode == "exhausted" or (mode == "runsout" and state["reads"] > 1):
            out({"id": i, "result": {"ordinaryUsageAllowed": False, "rateLimits": {"primary": {"usedPercent": 100, "resetsAt": 4102444800}, "secondary": {"usedPercent": 40, "resetsAt": 4102444900}}}})
        elif mode == "noquota":
            out({"id": i, "result": {}})
        else:
            out({"id": i, "result": {"ordinaryUsageAllowed": True, "rateLimits": {"primary": {"usedPercent": 3, "resetsAt": 4102444800}}}})
    elif meth == "externalAgentConfig/import":
        out({"id": i, "result": {"importId": "imp-1"}})
        ok = mode != "importfail"
        if ok: save([{"id": "external-import-turn-1", "status": "completed", "completedAt": 1, "items": [{"type": "userMessage", "content": [{"type": "text", "text": "imported words"}]}]}])
        res = {"itemType": "SESSIONS", "successes": [{"itemType": "SESSIONS", "cwd": None, "source": None, "target": "thread-1", "title": None}] if ok else [], "failures": [] if ok else [{"error": "bad"}]}
        out({"method": "externalAgentConfig/import/completed", "params": {"importId": "imp-1", "itemTypeResults": [res]}})
    elif meth == "thread/resume" and os.path.exists(os.path.join(os.path.dirname(log), "held")) and m["params"]["threadId"] == "thread-1":
        out({"id": i, "error": {"code": -32600, "message": "thread thread-1 already has an active writer"}})
    elif meth == "thread/queue/add":   # "held" says what the process that has the conversation open does with it
        out({"id": i, "result": {"queuedSubmission": {"id": "q-1"}}})
        app = open(os.path.join(os.path.dirname(log), "held")).read()
        if app != "deaf":
            def take(p=m["params"]):
                t = turns(); n = "turn-%d" % (len(t) + 1)
                item = {"type": "userMessage", "clientId": p["clientUserMessageId"], "content": merged(p["input"])}
                done = app == "app"
                save(t + [{"id": n, "status": "completed" if done else "interrupted", "completedAt": 1 if done else None, "items": [item] + ([{"type": "agentMessage", "text": "answered in the app"}] if done else [])}])
            threading.Timer(0.2, take).start()
    elif meth == "thread/queue/delete": out({"id": i, "result": {"deleted": open(os.path.join(os.path.dirname(log), "held")).read() == "deaf"}})
    elif meth == "thread/fork": out({"id": i, "result": {"thread": {"id": "thread-2", "path": tf, "forkedFromId": m["params"]["threadId"]}}})
    elif meth == "thread/resume" and m["params"]["threadId"] == "thread-2": out({"id": i, "result": {"thread": {"id": "thread-2"}}})
    elif meth == "thread/resume": out({"id": i, "result": {"thread": {"id": "thread-1"}}})
    elif meth == "thread/read":
        if mode == "unreadable": out({"id": i, "error": {"code": 1, "message": "no such thread"}})
        else: out({"id": i, "result": {"thread": {"id": "thread-1", "path": cf if os.path.exists(cf) else tf, "turns": turns()}}})
    elif meth == "turn/start":
        t = turns(); n = "turn-%d" % (len(t) + 1); state["done"] = False
        save(t + [{"id": n, "status": "interrupted", "completedAt": None, "items": [{"type": "userMessage", "content": merged(m["params"]["input"])}]}])
        out({"id": i, "result": {"turn": {"id": n, "status": "inProgress"}}})
        with open(os.path.join(os.getcwd(), "codex-made.txt"), "w") as f: f.write("from codex\n")
        if mode == "dies": os._exit(3)
        if mode not in ("slow", "runsout"):
            threading.Timer(0.2, finish, ("completed", "DONE: R3, R4\nNOT DONE: none\nTESTS: ok")).start()
    elif meth == "turn/steer":
        out({"id": i, "result": {"turnId": "turn-1"}})
        threading.Timer(0.2, finish, ("completed", "DONE: R3\nNOT DONE: R4\nTESTS: ok")).start()
    elif meth == "turn/interrupt":
        out({"id": i, "result": {}})
        threading.Timer(0.1, finish, ("interrupted", "")).start()
    else: out({"id": i, "result": {}})
"""#

    /// What the owner and Codex do in the Codex app itself, without CrossPoint.
    static func typeInApp(_ dir: URL, _ owner: String, _ answer: String?, at: Date = Date()) throws {
        let f = dir.appendingPathComponent("thread.json")
        var t = try JSONSerialization.jsonObject(with: Data(contentsOf: f)) as! [[String: Any]]
        var items: [[String: Any]] = [["type": "userMessage", "content": [["type": "text", "text": owner]]]]
        if let answer { items += [["type": "commandExecution", "command": "npm test", "exitCode": 0], ["type": "agentMessage", "text": answer]] }
        t.append(["id": "turn-\(t.count + 1)", "status": answer == nil ? "interrupted" : "completed", "completedAt": answer == nil ? NSNull() : 2, "items": items])
        try JSONSerialization.data(withJSONObject: t).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: f.path)
    }

    /// Writes the script and returns a factory for `ContinuityRunner.codex` plus the request log.
    static func make(mode: String, dir: URL) throws -> (factory: @Sendable (URL) throws -> CodexAppServer, log: URL) {
        let s = dir.appendingPathComponent("fake_codex.py"), log = dir.appendingPathComponent("codex-requests-\(mode).jsonl")
        try script.write(to: s, atomically: true, encoding: .utf8)
        let py = URL(fileURLWithPath: "/usr/bin/python3")
        return ({ folder in try CodexAppServer(folder: folder, executable: py, arguments: [s.path, mode, log.path]) }, log)
    }

    static func requests(_ log: URL) -> [[String: Any]] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }
}
