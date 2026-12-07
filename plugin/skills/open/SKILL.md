---
description: Open this project's Codex thread in the Codex app
disable-model-invocation: true
---
The CrossPoint plugin answers `/crosspoint:open` itself, before it reaches you. If you can read this, its hook did not run.

Do not try to do the command's work and do not run anything. Tell the user: CrossPoint's hooks are not running in this session. Check that hooks are not turned off (`disableAllHooks` in Claude Code's settings), restart the session, or run `~/.crosspoint/bin/crosspoint open` in a terminal.
