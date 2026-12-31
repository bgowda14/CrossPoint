#!/usr/bin/env python3
"""One Claude conversation that stays open, the way Claude Desktop runs Claude Code (one process, messages over stdin).
  scripts/package.sh && python3 scripts/test-live-open-session.py --live
LIVE: Claude (Sonnet), Codex, the plugin's hooks and the macOS background job. SIMULATED: the usage limit, with /crosspoint:simulate.
NOT covered: the Desktop app's own window. That needs a person (docs/TESTING.md)."""
import glob, json, os, sqlite3, subprocess, sys, threading, time
if "--live" not in sys.argv: sys.exit("Refusing: pass --live to spend a small amount of real Claude and Codex quota.")
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); home = os.path.expanduser("~")
run = time.strftime("open-%Y%m%d-%H%M%S"); box = home + "/crosspoint-sandbox"; P, S = f"{box}/{run}", f"{box}/.state-{run}"
os.makedirs(P); os.makedirs(S, 0o700)
env = {k: os.environ[k] for k in ("HOME", "PATH", "USER")} | {"LANG": "en_US.UTF-8", "CROSSPOINT_HOME": S, "CROSSPOINT_NO_NOTIFICATIONS": "1", "CLAUDE_CODE_ENTRYPOINT": "claude-desktop"}
sh = lambda *a, **k: subprocess.run(a, cwd=P, env=env, text=True, capture_output=True, stdin=subprocess.DEVNULL, **k)
open(P + "/README.md", "w").write("# test\n"); sh("git", "init", "-q"); sh("git", "add", "-A"); sh("git", "-c", "user.name=t", "-c", "user.email=t@localhost", "commit", "-qm", "base")
fails = 0
def check(name, ok):
    global fails; fails += not ok; print(("PASS " if ok else "FAIL ") + name, flush=True)
def q(sql):
    try: return sqlite3.connect(f"file:{S}/crosspoint.db?mode=ro", uri=True, timeout=5).execute(sql).fetchall()
    except sqlite3.Error: return []
c = subprocess.Popen(["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--plugin-dir", here + "/dist/crosspoint",
                      "--setting-sources", "project,local", "--model", "sonnet", "--permission-mode", "acceptEdits"], cwd=P, env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
session = held = None
def say(text):
    """Sends one message in the open conversation and returns (answer, model turns). None: only listens."""
    global session
    print("\n> " + (text or "(nobody types anything)"), flush=True)
    if text: c.stdin.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n"); c.stdin.flush()
    seen = []; dog = threading.Timer(600, c.kill); dog.daemon = True; dog.start()   # never wait forever
    for line in c.stdout:
        try: m = json.loads(line)
        except ValueError: continue
        session = m.get("session_id") or session
        if m.get("type") == "system": seen.append(str(m.get("content", "")))
        if m.get("type") == "result":
            dog.cancel(); r = m.get("result") or "\n".join(x for x in seen if x); print(r, flush=True); return r, m.get("num_turns")
    dog.cancel(); print("(no answer)", flush=True); return "", None
def until(sql, want, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if q(sql) == want: return True
        time.sleep(1)
    return False
try:
    r, n = say("/crosspoint:setup --share none --claude-model sonnet"); subprocess.run([sys.executable, here + "/scripts/live/allow_sandbox.py", S], check=True); check("setup typed in the open conversation, no model", "CrossPoint is on" in r and not n)
    say("We are naming a new cat food. Decision so far: the name must start with M. Answer in one line; write no files."); first = session
    r, n = say("/crosspoint:switch codex"); th = (q("select codex_thread from continuity_tasks") or [[None]])[0][0]
    check("switched by hand, no model", "waiting for you there" in r and not n and bool(th))
    x = sh("codex", "exec", "resume", th, "-c", "sandbox_mode=workspace-write", "Pick a name by our rule and write it alone in name.txt. Extra rule from me: the slogan must mention the moon; put a slogan in slogan.txt.")
    print("\n[in Codex] " + x.stdout.strip()[-300:])
    r, _ = say("What name did we end up with, and what extra rule did I give? One line, do not open files.")
    name = open(P + "/name.txt").read().strip() if os.path.exists(P + "/name.txt") else "?"
    check("the open conversation knows what happened in Codex", name.lower() in r.lower() and "moon" in r.lower())
    check("it arrived with the message itself", any('"via":"user-prompt-submit"' in (d[0] or "") for d in q("select data from continuity_events where kind='claude.context_injected'")))
    # Codex allows one writer per conversation. It is now open in the real Codex app (--codex-app), or in a second Codex process that stands in for it.
    if "--codex-app" in sys.argv:
        lock = f"{home}/.codex/thread-writer-locks/{th}.lock"; subprocess.run(["open", "-g", f"codex://threads/{th}"]); end = time.time() + 30
        while time.time() < end and subprocess.run(["lsof", lock], capture_output=True).returncode: time.sleep(1)
        check("the conversation is open in the real Codex app", subprocess.run(["lsof", lock], capture_output=True).returncode == 0)
    else:
        held = subprocess.Popen(["codex", "app-server"], cwd=P, env=env, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        for m in ({"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "crosspoint-test", "title": None, "version": "0"}}}, {"method": "initialized"},
                  {"id": 2, "method": "thread/resume", "params": {"threadId": th, "excludeTurns": True, "sandbox": "workspace-write", "approvalPolicy": "never"}}): held.stdin.write(json.dumps(m) + "\n"); held.stdin.flush()
        check("the conversation is open in another Codex process", next(("result" in m for m in map(json.loads, held.stdout) if m.get("id") == 2), False))
        threading.Thread(target=lambda: [None for _ in held.stdout], daemon=True).start()
    say("One more decision: the tin is blue. Only answer OK.")
    r, _ = say("/crosspoint:switch codex")
    check("plain switch into the open conversation: same one, with the news", "waiting for you there" in r and q("select codex_thread from continuity_tasks") == [(th,)] and q("select count(*) from continuity_events where kind='codex.forked'") == [(0,)]
          and any("the tin is blue" in open(f).read() for f in glob.glob(f"{home}/.codex/sessions/*/*/*/*{th}.jsonl")))
    say("Back here. Only answer OK.")
    say("The next task, for whoever continues this: create price.txt containing a price in euros. It is approved and should be done now. Your own turn is only to answer OK.")
    r, n = say("/crosspoint:simulate 2"); check("rehearsed limit is marked as simulated, no model", "SIMULATED" in r and not n)
    check("Codex took over by itself", until("select owner from continuity_tasks where state!='closed'", [("codex",)], 30))
    r, n = say("hello?"); check("meanwhile Claude does not touch the project", "Codex is working" in r or q("select owner from continuity_tasks")[0][0] == "claude")
    check("Codex finished or stopped at a safe point", until("select owner from continuity_tasks where state!='closed'", [("none",)], 240))
    r, n = say(None); woken = q("select count(*) from continuity_events where kind='claude.woken'")
    check("nobody typed: the open conversation woke by itself after the reset", woken == [(1,)] and bool(n))
    check("nobody was told to come back as well", q("select count(*) from continuity_events where kind='notified.claude_back'") == [(0,)])
    r, _ = say("What had Codex done? One line, do not open files."); check("Claude has Codex's progress", "price" in r.lower() and os.path.exists(P + "/price.txt"))
    app = "--codex-app" in sys.argv; forks = q("select count(*) from continuity_events where kind='codex.forked'")
    print("access where it was open:", q("select data from continuity_events where kind='codex.open_in_app'"))
    # A conversation that was only opened in the app is read-only there until the owner sends something, so the work goes to a copy.
    check("one Claude conversation; Codex worked " + ("in a copy, because the open one is read-only" if app else "in the same conversation"), session == first and forks == [(int(app),)])
    use = [json.loads(l)["payload"]["info"]["last_token_usage"] for f in glob.glob(f"{home}/.codex/sessions/*/*/*/*{th}.jsonl") for l in open(f) if '"token_count"' in l and (json.loads(l)["payload"].get("info") or {}).get("last_token_usage", {}).get("input_tokens")]
    print("Codex calls (input, of which cached): " + ", ".join(f"{u['input_tokens']} ({u['cached_input_tokens']})" for u in use))
    r, _ = say("/crosspoint:uninstall"); check("uninstalled from the conversation", "Removed the background job" in r)
finally:
    if held: held.kill()
    c.stdin.close(); c.wait(20)
    for at, kind, data in q("select at-(select min(at) from continuity_events), kind, substr(coalesce(data,''),1,130) from continuity_events order by seq"): print(f"{at:7.1f} {kind} {data}")
    for f in glob.glob(home + "/Library/LaunchAgents/io.github.bgowda14.crosspoint.*.plist"):
        if S + "/" in open(f).read(): subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{os.path.basename(f)[:-6]}"], capture_output=True); os.remove(f)
print(f"\nProject: {P}   Records: {S}\n" + ("ALL PASSED (limit simulated, everything else live)" if not fails else f"{fails} FAILED")); sys.exit(bool(fails))
