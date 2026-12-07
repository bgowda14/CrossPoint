---
description: Set up CrossPoint for this project: sign-ins, sharing consent, return policy, models
disable-model-invocation: true
argument-hint: "[--share codex|none] [--return checkpoint|finish|immediate|manual] [--prefer claude|codex] ..."
---
The CrossPoint plugin answers `/crosspoint:setup` itself, before it reaches you. If you can read this, its hook did not run.

Do not try to do the command's work and do not run anything. Tell the user: CrossPoint's hooks are not running in this session. Check that hooks are not turned off (`disableAllHooks` in Claude Code's settings), restart the session, or run `~/.crosspoint/bin/crosspoint setup` in a terminal.
