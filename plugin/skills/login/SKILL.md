---
description: Sign in to Codex with your ChatGPT plan (opens Codex's own sign-in in a terminal window)
disable-model-invocation: true
---
The CrossPoint plugin answers `/crosspoint:login` itself, before it reaches you. If you can read this, its hook did not run.

Do not try to do the command's work and do not run anything. Tell the user: CrossPoint's hooks are not running in this session. Check that hooks are not turned off (`disableAllHooks` in Claude Code's settings), restart the session, or run `codex login` in a terminal.
