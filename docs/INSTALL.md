# Installing CrossPoint

## Before you start

- macOS 14 or later, Apple silicon or Intel.
- Claude Code 2.1.300 or later, signed in with your plan: `claude auth login`
- Codex CLI, signed in with your ChatGPT plan: `codex login`
- Optional: the Codex app, to continue there. Claude Desktop uses the same plugins as the terminal, so one install serves both.

You do not clone anything, compile anything or set up a service.

## Install

Public release (not published yet):

```
claude plugin marketplace add https://github.com/bgowda14/CrossPoint/releases/latest/download/marketplace.json
claude plugin install crosspoint@crosspoint
```

Private alpha: you received a folder called `local-marketplace`. Put it somewhere it can stay and run:

```
claude plugin marketplace add /path/to/local-marketplace
claude plugin install crosspoint@crosspoint
```

The alpha is not notarized by Apple. If you downloaded it with a browser, macOS will block the program. Ask for a notarized copy rather than turning protection off.

Open a **new** Claude Code conversation afterwards. Conversations that were already open do not have the plugin.

## Turn it on for a project

In the project (it must be a Git project; `git init` is enough) type `/crosspoint:setup`, read what it shows, and if you agree type `/crosspoint:setup --share codex`. Do this once for each project.

This adds `~/.crosspoint`, one background job, a status line in that project's `.claude/settings.local.json` (your own line is kept and still shown) and, if `~/.local/bin` exists, a `crosspoint` command. Your hooks, skills, permissions, MCP servers and Codex settings are not changed.

## Update

```
claude plugin marketplace update crosspoint
claude plugin update crosspoint@crosspoint
```

The background copy follows when you next start a conversation.

## Uninstall

1. In Claude Code: `/crosspoint:uninstall --purge`, then the line it shows. This restores each project's settings and removes the background job, the command, the records and the snapshots. Without `--purge` the records stay.
2. In a terminal: `claude plugin uninstall crosspoint@crosspoint` and `claude plugin marketplace remove crosspoint`

Your files, Claude conversations and Codex conversations stay. If you only do step 2, the background job notices and removes itself within a few minutes.
