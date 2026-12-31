#!/bin/bash
# The whole journey with the packaged plugin: Claude → Codex → (CrossPoint killed halfway) → same Codex thread → same Claude session.
#   scripts/package.sh && scripts/test-live-roundtrip.sh --live [--reset-in SECONDS] [--no-kill]
# LIVE: Claude (Sonnet) and Codex do real work on your subscriptions and use a little of their quota; the plugin's hooks
#       fire inside real Claude Code; the real macOS background job does the recovery and the return.
# SIMULATED: the provider's refusal. A local stand-in answers one request like a used-up plan window; Claude Code's own limit
#       handling and the plugin's hook do the rest. No real limit is needed or provoked.
# Isolated: a fresh folder under ~/crosspoint-sandbox, its own records and its own background job, removed at the end.
set -uo pipefail
[ "${1:-}" = "--live" ] || { echo "Refusing: pass --live to spend a small amount of real Claude and Codex quota."; exit 2; }; shift
RESET_IN=420; KILL=1
while [ $# -gt 0 ]; do case "$1" in --reset-in) RESET_IN="$2"; shift;; --no-kill) KILL=0;; esac; shift; done
HERE="$(cd "$(dirname "$0")/.." && pwd)"; PLUGIN="$HERE/dist/crosspoint"; FAILS=0
RUN="plugin-$(date +%Y%m%d-%H%M%S)"; SANDBOX="$HOME/crosspoint-sandbox"; P="$SANDBOX/$RUN"; S="$SANDBOX/.state-$RUN"; DB="$S/crosspoint.db"
CLEAN=(env -i HOME="$HOME" PATH="$PATH" USER="$USER" TERM=xterm LANG=en_US.UTF-8 CROSSPOINT_HOME="$S")
VC="$S/bin/crosspoint"
say() { printf '\n[%s] %s\n' "$1" "$2"; }
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }
q() { sqlite3 -cmd ".timeout 3000" "$DB" "$1" 2>/dev/null; }
ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
J=""; trap '[ -n "$J" ] && launchctl bootout "gui/$(id -u)/$J" 2>/dev/null; [ -n "$J" ] && rm -f "$HOME/Library/LaunchAgents/$J.plist"' EXIT

mkdir -p "$P" "$S" "$SANDBOX/uploads"; chmod 700 "$S"
python3 "$HERE/scripts/live/make_reference_image.py" "$SANDBOX/uploads/ui-reference.png"
cd "$P"; git init -q; printf "__pycache__/\n" > .gitignore; echo "# test" > README.md; git add -A; git -c user.name=t -c user.email=t@localhost commit -qm base

say LIVE "setup, typed in Claude Code (no model)"
"${CLEAN[@]}" claude -p "/crosspoint:setup --share none --return checkpoint --claude-model sonnet" --plugin-dir "$PLUGIN" --setting-sources project,local --output-format json </dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["result"]); print("turns", d["num_turns"], "cost", d["total_cost_usd"])'
python3 "$HERE/scripts/live/allow_sandbox.py" "$S" || exit 1
J="$(basename "$(grep -l "$S/" "$HOME"/Library/LaunchAgents/io.github.bgowda14.crosspoint.*.plist)" .plist)"; echo "background job $J"

say LIVE "Claude starts the task (Sonnet, cut off after 4 turns)"
"${CLEAN[@]}" claude -p "@\"$SANDBOX/uploads/ui-reference.png\" $(cat "$HERE/scripts/live/prompt.txt")" --plugin-dir "$PLUGIN" --setting-sources project,local --model sonnet --permission-mode acceptEdits --max-turns 4 --output-format json </dev/null > "$S/claude-leg.json"
SID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["session_id"])' "$S/claude-leg.json"); TP=$(ls "$HOME"/.claude/projects/*/"$SID.jsonl"); BYTES=$(wc -c < "$TP"); SHA=$(head -c "$BYTES" "$TP" | shasum -a 256)

say SIMULATED "usage limit: a local stand-in refuses Claude's next request like a used-up 5-hour window, back in ${RESET_IN}s"
rm -f "$S/port"; python3 "$HERE/scripts/live/mock_limit_server.py" "$S/port" plan "$RESET_IN" & M=$!; until [ -s "$S/port" ]; do sleep 0.1; done
# Same session, real Claude Code, its own limit handling and the plugin's own hook. The token is made up, so your login is not used here.
"${CLEAN[@]}" CLAUDE_CODE_OAUTH_TOKEN=made-up-not-a-token ANTHROPIC_BASE_URL="http://127.0.0.1:$(cat "$S/port")" CLAUDE_CODE_MAX_RETRIES=0 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  claude -p "Go on with the remaining requirements." --resume "$SID" --plugin-dir "$PLUGIN" --setting-sources project,local --model sonnet --permission-mode acceptEdits </dev/null
kill $M; wait $M 2>/dev/null; rm -f "$S/port"
T=""; for _ in $(seq 1 60); do T=$(q "select id from continuity_tasks"); [ "$(q "select owner from continuity_tasks")" = codex ] && [ -f "$S/tasks/$T/worker.json" ] && break; sleep 0.5; done
TH1=$(q "select codex_thread from continuity_tasks"); echo "Codex has it: codex://threads/$TH1"

if [ $KILL = 1 ]; then
  sleep 25
  R=$(pgrep -f "$S/bin/crosspoint run $T|libexec/crosspoint run $T" | head -1)
  W=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$(find "$S" -name worker.json | head -1)")
  say LIVE "killing CrossPoint's process halfway (kill -9 $R), as a crash would"
  kill -9 "$R"; K=$(date +%s); sleep 1; kill -0 "$W" 2>/dev/null && echo "its Codex process $W is still alive, left over" || echo "its Codex process $W ended with it"
fi

say LIVE "nothing is started by hand from here: the background job recovers, continues and returns"
LAST=""; for _ in $(seq 1 300); do
  O=$(q "select owner||'/'||state from continuity_tasks"); [ "$O" != "$LAST" ] && echo "$(date +%T) $O"; LAST="$O"
  N=$(q "select count(*) from continuity_events where kind='claude.resumed' or kind='claude.resume_failed'"); [ "${N:-0}" -gt 0 ] && [[ "$O" == claude/* || "$O" == none/* ]] && break; sleep 3
done

say CHECKS ""
TH2=$(q "select codex_thread from continuity_tasks")
REC=$(q "select count(*) from continuity_events where kind='recovered'")
[ $KILL = 1 ] && check "a killed handoff was recovered by the background job" '[ "$REC" -ge 1 ]'
[ $KILL = 1 ] && check "the leftover Codex process is gone" '! kill -0 "$W" 2>/dev/null'
check "the same Codex thread was used throughout" '[ -n "$TH1" ] && [ "$TH1" = "$TH2" ]'
check "Claude holds the task again" '[[ "$(q "select owner from continuity_tasks")" == claude ]]'
check "Codex's progress was delivered once, to the original session" '[ "$(q "select claude_session||delivered_to_claude from continuity_tasks")" = "${SID}1" ]'
check "the original Claude session went on (its file grew, earlier bytes unchanged)" '[ "$(wc -c < "$TP")" -gt "$BYTES" ] && [ "$(head -c "$BYTES" "$TP" | shasum -a 256)" = "$SHA" ]'
check "no commits, no stashes" '[ "$(git rev-list --count HEAD)" = 1 ] && [ -z "$(git stash list)" ]'
check "the project's own tests pass" 'python3 -m unittest discover -s tests >/dev/null 2>&1'
check "the program does what was asked" '[ "$(python3 -m tipcalc 100 4 15)" = "Each pays \$28.75" ]'
say EVENTS "seconds since the limit"
q "select printf('%7.1f', at-(select min(at) from continuity_events)), kind, substr(coalesce(data,''),1,130) from continuity_events order by seq" | tr '|' ' '
"${CLEAN[@]}" "$VC" status | head -20
say LIVE "uninstall"
"${CLEAN[@]}" "$VC" uninstall
check "the background job is gone" '! launchctl print "gui/$(id -u)/$J" >/dev/null 2>&1'
echo; echo "Project: $P   Records: $S"; [ $FAILS = 0 ] && echo "ALL PASSED (provider's refusal simulated, everything else live)" || { echo "$FAILS FAILED"; exit 1; }
