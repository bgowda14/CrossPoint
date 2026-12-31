#!/bin/bash
# The whole public install, as a first-time user with an existing Claude Code setup would see it. No model is called.
# Everything happens in a temporary home folder (signed out of both tools; no login is read or copied) with its own
# background-job name, so your real setup is never touched. The job really runs in macOS launchd, then is removed.
#   scripts/package.sh && scripts/test-clean-install.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; T="$(cd "$(mktemp -d)" && pwd -P)"; H="$T/home"; P="$T/my app"; FAILS=0
CLEAN=(env -i HOME="$H" PATH="$PATH" USER="$USER" TERM=xterm LANG=en_US.UTF-8 CROSSPOINT_NO_NOTIFICATIONS=1 ANTHROPIC_API_KEY=must-not-be-used OPENAI_API_KEY=must-not-be-used)
V="$H/.crosspoint"; VC="$V/bin/crosspoint"
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }
ask() { (cd "$P" && "${CLEAN[@]}" claude -p "$1" --output-format json </dev/null 2>/dev/null); }
field() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1],""))' "$1"; }
job() { basename "$(ls "$H"/Library/LaunchAgents/io.github.bgowda14.crosspoint*.plist 2>/dev/null | head -1)" .plist; }
cleanup() { J=$(job); [ -n "$J" ] && launchctl bootout "gui/$(id -u)/$J" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

echo "== An existing setup: status line, hook, skill, MCP server"
mkdir -p "$H/.claude/skills/mine" "$H/.local/bin" "$P/.claude"; cd "$P"; git init -q; echo hi > a.txt
echo '{"statusLine":{"type":"command","command":"cat >/dev/null; echo my own line"},"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"true"}]}]}}' > "$H/.claude/settings.json"
printf -- '---\ndescription: my skill\n---\nhello\n' > "$H/.claude/skills/mine/SKILL.md"
echo '{"mcpServers":{"mine":{"command":"true","args":[]}}}' > .mcp.json
echo '{"permissions":{"allow":["Bash(ls:*)"]}}' > .claude/settings.local.json
git add a.txt .mcp.json; git -c user.name=t -c user.email=t@localhost commit -qm base
cp .claude/settings.local.json "$T/local.before"; cp "$H/.claude/settings.json" "$T/user.before"
same() { python3 -c 'import json,sys; a,b=[json.load(open(f)) for f in sys.argv[1:3]]; [d.pop(k,None) for d in (a,b) for k in ("enabledPlugins","extraKnownMarketplaces")]; sys.exit(a!=b)' "$1" "$2"; }

# Another plugin of the user's, with its own hook on the same events.
mkdir -p "$T/other/.claude-plugin" "$T/other/p/.claude-plugin" "$T/other/p/hooks"
echo '{"name":"other","owner":{"name":"x"},"plugins":[{"name":"other","source":"./p"}]}' > "$T/other/.claude-plugin/marketplace.json"; echo '{"name":"other","version":"1.0.0"}' > "$T/other/p/.claude-plugin/plugin.json"
echo "{\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"touch '$T/other-ran'\"}]}]}}" > "$T/other/p/hooks/hooks.json"
"${CLEAN[@]}" claude plugin marketplace add "$T/other" >/dev/null 2>&1; "${CLEAN[@]}" claude plugin install other@other >/dev/null 2>&1

echo "== Install (two commands, no repository)"
"${CLEAN[@]}" claude plugin marketplace add "$HERE/dist/local-marketplace" >/dev/null 2>&1
"${CLEAN[@]}" claude plugin install crosspoint@crosspoint >/dev/null 2>&1
check "the plugin is installed" '"${CLEAN[@]}" claude plugin list 2>/dev/null | grep -q crosspoint@crosspoint'
check "installing changes no settings besides the plugin entry" 'same "$H/.claude/settings.json" "$T/user.before"'
check "nothing runs or is stored before setup" '[ ! -e "$H/.crosspoint" ] || [ -z "$(ls "$V/config.json" 2>/dev/null)" ]; [ -z "$(job)" ]'

echo "== Setup"
R="$(ask /crosspoint:setup)"
check "setup explains and asks first, with no model call" '[ "$(echo "$R" | field num_turns)" = 0 ] && echo "$R" | grep -q "To agree and turn it on"'
check "it detects both sign-ins (here: signed out)" 'echo "$R" | grep -q "Claude: signed out" && echo "$R" | grep -q "not signed in to Codex" && echo "$R" | grep -q "crosspoint:login"'
check "asking authorizes nothing" '[ ! -e "$V/config.json" ]'
AGENT=$(cd "$P" && "${CLEAN[@]}" CLAUDECODE=1 "$HERE/dist/crosspoint/libexec/crosspoint" setup --share codex 2>&1)
check "an agent cannot consent for the user" 'echo "$AGENT" | grep -q "cannot agree" && [ ! -e "$V/config.json" ]'
# A person agrees in a macOS dialog; nobody is here to click it, so this throwaway home's own record is set directly.
R="$(ask '/crosspoint:setup --share none --return checkpoint')"
python3 -c "import json,sys; c=json.load(open(sys.argv[1])); [p.update(shareWith=['codex']) for p in c['projects']]; json.dump(c,open(sys.argv[1],'w'))" "$V/config.json"; chmod 600 "$V/config.json"
check "setup turns it on for this folder only" 'echo "$R" | grep -q "CrossPoint is on" && [ "$(python3 -c "import json; print(len(json.load(open(\"$V/config.json\"))[\"projects\"]))")" = 1 ]'
check "crosspoint works as a terminal command" '[ "$("$H/.local/bin/crosspoint" version)" = "$(python3 -c "import json; print(json.load(open(\"$HERE/plugin/.claude-plugin/plugin.json\"))[\"version\"])")" ]'
check "records are private to the user" '[ "$(stat -f %Lp "$V")" = 700 ] && [ "$(stat -f %Lp "$V/config.json")" = 600 ]'
check "the local settings cannot be committed" '[ -z "$(git status --porcelain)" ]'
LINE="$(python3 -c 'import json,sys; print(json.dumps({"cwd":sys.argv[1],"session_id":"s"}))' "$P" | "${CLEAN[@]}" "$VC" statusline)"
check "the user's own status line still shows" '[ "$(echo "$LINE" | head -1)" = "my own line" ]'
check "permissions, hooks, skill and MCP server are unchanged" 'grep -q "Bash(ls" .claude/settings.local.json && same "$H/.claude/settings.json" "$T/user.before" && [ -f "$H/.claude/skills/mine/SKILL.md" ] && (cd "$P" && "${CLEAN[@]}" claude mcp list 2>/dev/null | grep -q mine)'
D="$(ask /crosspoint:doctor)"
check "doctor names what is missing" 'echo "$D" | grep -q "things to fix" && echo "$D" | grep -q "background job is running"'

echo "== A limit, produced by Claude Code itself (a local stand-in refuses the request; the token is made up)"
limited() { # mode -> runs one prompt against the stand-in
  rm -f "$T/port"; python3 "$HERE/scripts/live/mock_limit_server.py" "$T/port" "$1" & M=$!; until [ -s "$T/port" ]; do sleep 0.1; done
  (cd "$P" && env -i HOME="$H" PATH="$PATH" USER="$USER" CROSSPOINT_NO_NOTIFICATIONS=1 CLAUDE_CODE_OAUTH_TOKEN=made-up-not-a-token ANTHROPIC_BASE_URL="http://127.0.0.1:$(cat "$T/port")" \
    CLAUDE_CODE_MAX_RETRIES=0 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude -p "say hi" </dev/null 2>&1); kill $M; wait $M 2>/dev/null; }
db() { sqlite3 -cmd ".timeout 3000" "$V/crosspoint.db" "$1" 2>/dev/null; }
limited busy >/dev/null; sleep 1
check "a temporary 429 starts no handoff" '[ "$(db "select count(*) from continuity_events where kind='"'handoff.started'"'")" = 0 ]'
MSG="$(limited plan)"; sleep 4
check "Claude Code reports a plan limit in its own words" 'echo "$MSG" | grep -q "hit your 5-hour limit"'
check "the installed plugin's hook confirms it, with the reset time" '[ "$(db "select limit_kind||limit_confirmed||(claude_resets_at>strftime('"'%s','now'"')+7000) from continuity_tasks order by created desc limit 1")" = five_hour11 ]'
check "the other plugin's hook still runs" '[ -e "$T/other-ran" ]'
S1="$(ask "/crosspoint:switch codex")"
check "switching by hand without a usable Codex says why and loses nothing" 'echo "$S1" | grep -qiE "did not move|no Claude conversation|signed"'
check "with Codex signed out nothing is sent and Claude keeps the task" '[ "$(db "select owner from continuity_tasks order by created desc limit 1")" = claude ]'
echo "     events: $(db "select group_concat(kind,' ') from continuity_events")"; db "update continuity_tasks set state='closed'"

echo "== The background job on its own (real launchd, no other program)"
J="$(job)"
check "macOS is running it" 'launchctl print "gui/$(id -u)/$J" >/dev/null 2>&1'
check "it carries no API key" '! grep -q must-not-be-used "$H/Library/LaunchAgents/$J.plist"'
NOW=$(date +%s)
sqlite3 "$V/crosspoint.db" "insert into continuity_tasks(id,project,claude_session,owner,state,limit_kind,limit_confirmed,claude_resets_at,codex_thread,created,updated) values('cp-dead','$P','s','codex','codex_working','five_hour',1,$((NOW+9000)),'t',$NOW,$NOW)"
for _ in $(seq 1 75); do O=$(sqlite3 "$V/crosspoint.db" "select owner from continuity_tasks where id='cp-dead'"); [ "$O" = none ] && break; sleep 1; done
check "work whose process died (crash, restart) is recovered by the job alone" '[ "$O" = none ]'
for _ in $(seq 1 75); do E=$(sqlite3 "$V/crosspoint.db" "select count(*) from continuity_events where kind='codex.continue_failed'"); [ "$E" != 0 ] && break; sleep 1; done
for _ in $(seq 1 30); do sleep 1; [ "$(sqlite3 "$V/crosspoint.db" "select owner from continuity_tasks where id='cp-dead'")" = none ] && break; done
echo "     events: $(sqlite3 "$V/crosspoint.db" "select group_concat(kind,' ') from continuity_events")"
check "its retry is refused while signed out and nobody holds the folder" '[ "$(sqlite3 "$V/crosspoint.db" "select owner from continuity_tasks where id='"'cp-dead'"'")" != codex ]'

echo "== Uninstall"
R="$(ask '/crosspoint:uninstall --purge')"
[ -n "${VERBOSE:-}" ] && echo "$R" | field result
check "deleting records asks first" 'echo "$R" | grep -q "cannot be undone" && [ -e "$V/config.json" ]'
R="$(ask '/crosspoint:uninstall --purge --yes')"; sleep 1
check "the background job is gone" '! launchctl print "gui/$(id -u)/$J" >/dev/null 2>&1 && [ -z "$(job)" ]'
check "the project's settings are as before" 'same .claude/settings.local.json "$T/local.before"'
check "no records, command or snapshots are left" '[ ! -e "$H/.crosspoint" ] && [ ! -L "$H/.local/bin/crosspoint" ] && [ -z "$(git for-each-ref refs/crosspoint)" ]'
"${CLEAN[@]}" claude plugin uninstall crosspoint@crosspoint >/dev/null 2>&1; "${CLEAN[@]}" claude plugin marketplace remove crosspoint >/dev/null 2>&1
check "Claude Code's settings are as before" 'same "$H/.claude/settings.json" "$T/user.before"'

echo "== Removing only the plugin, without CrossPoint's own uninstall"
"${CLEAN[@]}" claude plugin marketplace add "$HERE/dist/local-marketplace" >/dev/null 2>&1; "${CLEAN[@]}" claude plugin install crosspoint@crosspoint >/dev/null 2>&1
ask '/crosspoint:setup --share none' >/dev/null; J="$(job)"
"${CLEAN[@]}" claude plugin uninstall crosspoint@crosspoint >/dev/null 2>&1
for _ in 1 2 3; do launchctl kickstart "gui/$(id -u)/$J" 2>/dev/null; sleep 11; done
check "the background job notices and removes itself and its settings" '[ -z "$(job)" ] && ! launchctl print "gui/$(id -u)/$J" >/dev/null 2>&1 && same .claude/settings.local.json "$T/local.before"'

echo; [ $FAILS = 0 ] && echo "ALL PASSED" || { echo "$FAILS FAILED"; exit 1; }
