#!/usr/bin/env python3
"""An open conversation meets a limit that Claude Code itself reports, and wakes by itself after the reset.
  scripts/package.sh && python3 scripts/test-live-wake.py --live
LIVE: Claude Code, the plugin's hooks, Codex. SIMULATED: the provider. A local stand-in refuses every request like a used-up
5-hour window; the token is made up, so no Claude model runs and your login is not used for it."""
import glob, json, os, sqlite3, subprocess, sys, threading, time
if "--live" not in sys.argv: sys.exit("Refusing: pass --live to spend a small amount of real Codex quota.")
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); home = os.path.expanduser("~")
run = time.strftime("wake-%Y%m%d-%H%M%S"); box = home + "/crosspoint-sandbox"; P, S = f"{box}/{run}", f"{box}/.state-{run}"
os.makedirs(P); os.makedirs(S, 0o700); plugin = ["--plugin-dir", here + "/dist/crosspoint", "--setting-sources", "project,local"]
env = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "CROSSPOINT_CODEX") if k in os.environ} | {"LANG": "en_US.UTF-8", "CROSSPOINT_HOME": S, "CROSSPOINT_NO_NOTIFICATIONS": "1"}
sh = lambda *a: subprocess.run(a, cwd=P, env=env, text=True, capture_output=True, stdin=subprocess.DEVNULL).stdout
open(P + "/README.md", "w").write("# test\n"); sh("git", "init", "-q"); sh("git", "add", "-A"); sh("git", "-c", "user.name=t", "-c", "user.email=t@localhost", "commit", "-qm", "base")
fails = 0
def check(name, ok):
    global fails; fails += not ok; print(("PASS " if ok else "FAIL ") + name, flush=True)
def q(sql):
    try: return sqlite3.connect(f"file:{S}/crosspoint.db?mode=ro", uri=True, timeout=5).execute(sql).fetchall()
    except sqlite3.Error: return []
def until(sql, want, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if q(sql) == want: return True
        time.sleep(0.5)
    return False
at = lambda kind: (q(f"select max(at) from continuity_events where kind='{kind}'") or [[None]])[0][0] or 0
provider = c = None
try:
    check("set up", "CrossPoint is on" in sh("claude", "-p", "/crosspoint:setup --share none", *plugin)); subprocess.run([sys.executable, here + "/scripts/live/allow_sandbox.py", S], check=True)
    provider = subprocess.Popen(["python3", here + "/scripts/live/mock_limit_server.py", S + "/port", "plan", "75"])
    while not os.path.exists(S + "/port") or not open(S + "/port").read(): time.sleep(0.1)
    away = env | {"CLAUDE_CODE_ENTRYPOINT": "claude-desktop", "CLAUDE_CODE_OAUTH_TOKEN": "made-up-not-a-token", "ANTHROPIC_BASE_URL": "http://127.0.0.1:" + open(S + "/port").read(),
                  "CLAUDE_CODE_MAX_RETRIES": "0", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
    c = subprocess.Popen(["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--permission-mode", "acceptEdits", *plugin], cwd=P, env=away, text=True,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    threading.Thread(target=lambda: [None for _ in c.stdout], daemon=True).start()
    c.stdin.write(json.dumps({"type": "user", "message": {"role": "user", "content": "Create price.txt containing a price in euros. Nothing else."}}) + "\n"); c.stdin.flush()
    check("Claude Code reported the limit and Codex took over", until("select count(*) from continuity_events where kind='codex.turn'", [(1,)], 60))
    check("Codex did the work", until("select owner from continuity_tasks", [("none",)], 240) and os.path.exists(P + "/price.txt"))
    check("nobody typed: the conversation woke by itself", until("select count(*) from continuity_events where kind='claude.woken'", [(1,)], 150))
    reset = q("select claude_resets_at from continuity_tasks")[0][0]
    check("with everything Codex did", until("select count(*) from continuity_events where kind='claude.context_injected' and data like '%user-prompt-submit%'", [(1,)], 20))
    print(f"woken {at('claude.woken') - reset:.0f} s after the reset")
finally:
    for p in (c, provider):
        if p: p.kill()
    time.sleep(1)
    for kind, data in q("select kind, substr(coalesce(data,''),1,150) from continuity_events order by seq"): print("   ", kind, data)
    print(subprocess.run([S + "/bin/crosspoint", "uninstall", "--force"], cwd=P, env=env, text=True, capture_output=True).stdout)
    for f in glob.glob(home + "/Library/LaunchAgents/io.github.bgowda14.crosspoint.*.plist"):
        if S + "/" in open(f).read(): subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{os.path.basename(f)[:-6]}"], capture_output=True); os.remove(f)
print("ALL PASSED (provider simulated, Claude Code and Codex live)" if not fails else f"{fails} FAILED"); sys.exit(bool(fails))
