# Installing CrossPoint

## Before you start

- macOS 14 or later, Apple silicon or Intel.
- Claude Code 2.1.300 or later, signed in with your plan: `claude auth login`
- Codex CLI or the Codex app, signed in with your ChatGPT plan. CrossPoint looks for an installed `codex` first, then inside the app. To choose one: `/crosspoint:setup --codex-path /path/to/codex` (`default` undoes it).
- Git (`git --version`). Claude Desktop uses the same plugins as the terminal, so one install serves both.

You do not clone anything, compile anything or set up a service.

## Install

```
claude plugin marketplace add bgowda14/CrossPoint
claude plugin install crosspoint@crosspoint
```

Without a `claude` command (Claude Desktop only), use the copy inside the app. This location is not a documented interface and may change:

```
CLAUDE="$(find "$HOME/Library/Application Support/Claude/claude-code" -type f -name claude -perm +111 | sort -V | tail -1)"
"$CLAUDE" plugin marketplace add bgowda14/CrossPoint
"$CLAUDE" plugin install crosspoint@crosspoint
```

Do not add folders to `PATH` through Claude's `env` setting to help CrossPoint: it does not reach plugin hooks.

The program is not notarized by Apple. Install it with the two lines above rather than downloading the file with a browser, which makes macOS block it.

If you are not signed in to Codex yet, type `/crosspoint:login`: Codex's own sign-in opens in a new terminal window.

Open a **new** Claude Code conversation afterwards. Conversations that were already open do not have the plugin.

## Turn it on for a project

In the project (it must be a Git project; `git init` is enough) type `/crosspoint:setup`, read what it shows, and if you agree type `/crosspoint:setup --share codex` and click **Allow** in the macOS dialog that opens (it closes by itself after 30 seconds; type the command again if you missed it). Do this once for each project.

This adds `~/.crosspoint`, one background job, a status line in that project's `.claude/settings.local.json` (your own line is kept and still shown) and, if `~/.local/bin` exists, a `crosspoint` command. Your hooks, skills, permissions, MCP servers and Codex settings are not changed.

## Update

```
claude plugin marketplace update crosspoint
claude plugin update crosspoint@crosspoint
```

The background copy follows when you next start a conversation.

To have Claude Code do this by itself, type `/plugin`, open **Marketplaces**, select `crosspoint` and turn auto-update on. CrossPoint also tells you when there is a newer release (`/crosspoint:setup --update-check off` stops that).

## Uninstall

1. In Claude Code: `/crosspoint:uninstall --purge`, then the line it shows. This restores each project's settings and removes the background job, the command, the records and the snapshots. Without `--purge` the records stay.
2. In a terminal: `claude plugin uninstall crosspoint@crosspoint` and `claude plugin marketplace remove crosspoint`

Your files, Claude conversations and Codex conversations stay. If you only do step 2, the background job notices and removes itself within a few minutes.
