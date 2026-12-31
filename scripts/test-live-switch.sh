#!/bin/bash
# Switching by hand, both ways, twice, with instructions given directly to Codex in between. No usage limit is involved.
#   scripts/package.sh && scripts/test-live-switch.sh --live
# LIVE: Claude (Sonnet) and Codex answer on your subscriptions and use a little of their quota. Nothing is simulated.
# "In Codex" means the native command `codex exec resume <thread>`, which knows nothing about CrossPoint.
# Your own Claude settings are left out: a Stop hook of yours could replace the answers that are checked here.
# Isolated: a fresh folder under ~/crosspoint-sandbox with its own records.
set -uo pipefail
[ "${1:-}" = "--live" ] || { echo "Refusing: pass --live to spend a small amount of real Claude and Codex quota."; exit 2; }
HERE="$(cd "$(dirname "$0")/.." && pwd)"; PLUGIN="$HERE/dist/crosspoint"; FAILS=0
RUN="switch-$(date +%Y%m%d-%H%M%S)"; SANDBOX="$HOME/crosspoint-sandbox"; P="$SANDBOX/$RUN"; S="$SANDBOX/.state-$RUN"; DB="$S/crosspoint.db"; IMG="$SANDBOX/uploads/ui-reference.png"
CLEAN=(env -i HOME="$HOME" PATH="$PATH" USER="$USER" TERM=xterm LANG=en_US.UTF-8 CROSSPOINT_HOME="$S" CROSSPOINT_NO_NOTIFICATIONS=1)
say() { printf '\n[%s] %s\n' "$1" "$2"; }
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }
q() { sqlite3 -cmd ".timeout 3000" "$DB" "$1" 2>/dev/null; }
claude_() { (cd "$P" && "${CLEAN[@]}" claude -p "$1" "${@:2}" --plugin-dir "$PLUGIN" --setting-sources project,local --model sonnet --permission-mode acceptEdits --output-format json </dev/null); }
result() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["result"]); print("   (turns %s, session %s)" % (d["num_turns"], d["session_id"]), file=sys.stderr)'; }
codex_() { (cd "$P" && "${CLEAN[@]}" codex exec resume "$TH" -c sandbox_mode=workspace-write "$1" </dev/null 2>/dev/null | tail -12); }

mkdir -p "$P" "$S" "$SANDBOX/uploads"; chmod 700 "$S"
python3 "$HERE/scripts/live/make_reference_image.py" "$IMG"
cd "$P"; git init -q; printf "__pycache__/\n" > .gitignore; echo "# test" > README.md; git add -A; git -c user.name=t -c user.email=t@localhost commit -qm base
claude_ "/crosspoint:setup --share none --claude-model sonnet --service off" | result
python3 "$HERE/scripts/live/allow_sandbox.py" "$S" || exit 1

say LIVE "1. Discussing the design with Claude (no files)"
R=$(claude_ "@\"$IMG\" We will build a tip splitter together; this image is how its page must look. Decisions: money is Decimal, never float; each share is rounded UP to the next cent; the Python package is called tipcalc. Only discuss: confirm in three lines, write no files.")
SID=$(echo "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])'); echo "$R" | result

say LIVE "2. /crosspoint:switch codex (no instruction, no model)"
A=$(claude_ "/crosspoint:switch codex" --resume "$SID"); echo "$A" | result
TH=$(q "select codex_thread from continuity_tasks")
check "the command used no model" '[ "$(echo "$A" | python3 -c "import json,sys; print(json.load(sys.stdin)[\"num_turns\"])")" = 0 ]'
check "the conversation is in a native Codex thread, waiting" '[ -n "$TH" ] && [ "$(q "select owner||state from continuity_tasks")" = nonewith_codex ]'

say LIVE "3. Two instructions given directly to Codex, natively"
codex_ "Build what we agreed: tipcalc/core.py with split_bill(total, people, tip_pct), and web/index.html exactly like the picture. Add a unittest in tests/ and run it."
codex_ "One more decision: the tip may never be above 40 percent; split_bill raises ValueError then. Add a test for it. Also remember that the project's code name is BLUE HERON."

say LIVE "4. Back in the same Claude conversation, just by sending a message"
R=$(claude_ "Without opening any file: which files were made while I was in Codex, what did I decide there about the tip, what is the code name, and did the tests pass?" --resume "$SID"); B=$(echo "$R" | result 2>&1); echo "$B"
check "Claude knows the decision made in Codex" 'echo "$B" | grep -q 40'
check "Claude knows what was only said in Codex" 'echo "$B" | grep -qi "blue heron"'
check "Claude knows the files" 'echo "$B" | grep -q "core.py"'
check "it is the original Claude session" 'echo "$B" | grep -q "session $SID"'
check "Codex used the decisions made with Claude" 'grep -q Decimal tipcalc/core.py && ! grep -q "float(" tipcalc/core.py'
check "Codex used the picture from the Claude conversation" 'grep -qi "ff6b35" web/index.html && grep -q 14px web/index.html'

say LIVE "5. Claude continues, then switches again with an instruction"
claude_ "New decision: add a function tip_only(total, tip_pct) to tipcalc/core.py that returns just the tip, rounded up. Write it now, without tests." --resume "$SID" | result
A=$(claude_ "/crosspoint:switch codex Write tests for the function Claude just added, don't change the function itself, and run all tests." --resume "$SID"); echo "$A" | result
for _ in $(seq 1 120); do [ "$(q "select owner from continuity_tasks")" = none ] && break; sleep 2; done
check "the same Codex thread was continued, not a new one" '[ "$(q "select codex_thread from continuity_tasks")" = "$TH" ] && [ "$(q "select count(*) from continuity_events where kind='"'codex.thread'"' and data like '"'%sameThread_:true%'"'")" = 1 ]'
check "Codex tested what Claude added" 'grep -rq tip_only tests/'

say LIVE "6. Back again"
R=$(claude_ "What did Codex do this time? Two lines, without opening files." --resume "$SID"); B=$(echo "$R" | result 2>&1); echo "$B"
check "Claude knows the second round" 'echo "$B" | grep -qi "tip_only"'
check "Claude is told the instruction as your words" '[ "$(q "select count(*) from continuity_events where kind='"'claude.context_injected'"' and data like '"'%ownerMessages_:1%'"'")" -ge 1 ]'
check "no commits, no stashes" '[ "$(git rev-list --count HEAD)" = 1 ] && [ -z "$(git stash list)" ]'
check "all tests pass" 'python3 -m unittest discover -s tests >/dev/null 2>&1'
say LIVE "7. Another Claude conversation in the same folder: asked once, then it joins the same Codex chat"
SID2=$(claude_ "The mascot is a green otter. Only answer OK." | python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])')
B=$(claude_ "/crosspoint:switch codex" --resume "$SID2" | result 2>&1); echo "$B"
check "it asks which chat, and moves nothing" 'echo "$B" | grep -q "Nothing moved yet"'
B=$(claude_ "/crosspoint:switch codex --continue" --resume "$SID2" | result 2>&1); echo "$B"
check "it joined the chat used last" 'echo "$B" | grep -q "codex resume $TH"'
B=$(codex_ "What is the mascot, and what is the project's code name? One line, no files."); echo "$B"
check "Codex knows both conversations" 'echo "$B" | grep -qi otter && echo "$B" | grep -qi "blue heron"'
check "the Codex chat has a readable name" 'grep "$TH" "$HOME/.codex/session_index.jsonl" | tail -1 | grep -qi "thread_name.*[a-z]"; '
grep "$TH" "$HOME/.codex/session_index.jsonl" | tail -1

say EVENTS ""
q "select printf('%7.1f', at-(select min(at) from continuity_events)), kind, substr(coalesce(data,''),1,150) from continuity_events order by seq" | tr '|' ' '
"${CLEAN[@]}" "$S/bin/crosspoint" uninstall
echo; echo "Project: $P   Records: $S   Codex: codex://threads/$TH"; [ $FAILS = 0 ] && echo "ALL PASSED (live)" || { echo "$FAILS FAILED"; exit 1; }
