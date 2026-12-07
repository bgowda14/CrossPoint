#!/usr/bin/env python3
"""What CrossPoint adds to normal use: its hooks and status line, timed as whole processes, the way Claude Code starts them.
No model call, no network, throwaway records.   scripts/package.sh && python3 scripts/benchmark.py [N]"""
import json, os, pathlib, statistics, subprocess, sys, tempfile, time

n = int(sys.argv[1]) if len(sys.argv) > 1 else 50
program = pathlib.Path(__file__).resolve().parent.parent / "dist/crosspoint/libexec/crosspoint"
with tempfile.TemporaryDirectory() as t:
    t = os.path.realpath(t); on, off = t + "/on", t + "/off"
    for d in (on, off): subprocess.run(["git", "init", "-q", d], check=True)
    env = {"HOME": t, "PATH": os.environ["PATH"], "CROSSPOINT_HOME": t + "/state", "CROSSPOINT_NO_NOTIFICATIONS": "1"}
    subprocess.run([program, "setup", on, "--share", "codex", "--service", "off"], env=env, stdout=subprocess.DEVNULL, check=True)

    def measure(name, args, event):
        data, ms = json.dumps(event).encode(), []
        for i in range(n + 3):
            a = time.perf_counter(); subprocess.run([program, *args], input=data, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if i >= 3: ms.append((time.perf_counter() - a) * 1000)
        ms.sort(); print(f"| {name} | {ms[0]:.1f} | {statistics.median(ms):.1f} | {ms[int(n * .9) - 1]:.1f} |")

    print(f"| n={n}, milliseconds | min | median | p90 |\n|---|---|---|---|")
    measure("program start (`version`)", ["version"], {})
    measure("before a tool call, project not set up", ["hook", "pre-tool-use"], {"cwd": off, "session_id": "s", "tool_name": "Bash", "hook_event_name": "PreToolUse"})
    measure("before a tool call, project set up", ["hook", "pre-tool-use"], {"cwd": on, "session_id": "s", "tool_name": "Bash", "hook_event_name": "PreToolUse"})
    measure("your message, project set up", ["hook", "user-prompt-submit"], {"cwd": on, "session_id": "s", "prompt": "hi", "hook_event_name": "UserPromptSubmit"})
    measure("status line", ["statusline"], {"cwd": on, "session_id": "s", "rate_limits": {"five_hour": {"used_percentage": 40, "resets_at": int(time.time()) + 3600}}})
    r = subprocess.run(["/usr/bin/time", "-l", program, "hook", "pre-tool-use"], input=json.dumps({"cwd": on, "tool_name": "Bash"}).encode(), env=env, capture_output=True)
    print("peak memory of a hook:", next(round(int(l.split()[0]) / 1e6, 1) for l in r.stderr.decode().splitlines() if "maximum resident" in l), "MB · resident while idle: 0 (nothing stays running; the background job starts once a minute and exits)")
