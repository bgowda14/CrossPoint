# Contributing

Thank you for looking at CrossPoint. It is in alpha and its scope is fixed for now: Claude Code and Codex on macOS. Bug reports and fixes help most. Please open an issue before starting on a feature or another provider.

## Report a problem

Include the output of `/crosspoint:doctor` and `/crosspoint:status`, your versions (`claude --version`, `codex --version`, macOS), and what you expected. Remove project names and paths you don't want to share. Never attach files from `~/.crosspoint/tasks`: they contain your conversation.

## Build and test

You need Xcode's command-line tools (Swift 6), Python 3 with Pillow for the live tests, and Claude Code.

```
swift test                          # simulated, no quota
scripts/package.sh                  # builds dist/
scripts/test-clean-install.sh       # real Claude Code in a temporary home, no model
claude --plugin-dir dist/crosspoint # try your build
```

These use a little of your own Claude and Codex quota:

```
scripts/test-live-switch.sh --live
python3 scripts/test-live-open-session.py --live
scripts/test-live-roundtrip.sh --live
```

## Rules the code keeps

- Only supported interfaces: Claude Code hooks, `claude --resume`, Codex's app-server. Never write to another program's session files.
- Never read, copy, store or log a login, token or cookie. Never start a tool that would bill an API key.
- One agent writes at a time. Ownership changes only through `ContinuityStore.transfer`.
- A hook must never break a session: on any error it does nothing.
- Say plainly what was simulated and what was live.

When you change the program, raise the version in `plugin/.claude-plugin/plugin.json` and `CrossPointVersion`: installed copies only update when it changes.

Contributions are accepted under the Apache License 2.0.
