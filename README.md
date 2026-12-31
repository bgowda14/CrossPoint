<p align="center">
  <img src="assets/banner.jpg" width="100%" alt="CrossPoint">
</p>

Switch agents. Keep your context.

CrossPoint is a local Claude Code plugin for switching between Claude Code and Codex while preserving conversation context, reference images and work in progress. It supports manual switching and automatic handoff when Claude reaches a confirmed usage limit.

**Status:** public alpha · macOS 14 or later · Apache License 2.0

## Overview

- **Manual switching:** move a Claude conversation to Codex, optionally with a new instruction, and return to the original Claude conversation.
- **Automatic fallback:** when Claude reaches a confirmed usage limit, Codex continues the unfinished task using your existing subscription.
- **Automatic return:** after the reported reset, CrossPoint requests a safe checkpoint and wakes the original open Claude conversation with Codex's progress.
- **Context continuity:** transfer accessible messages, attachments, project state and changed files, including instructions given directly to Codex.
- **Native tools:** keep using Claude Code and Codex with your existing skills, plugins and MCP configuration. No separate coding interface is required.

Automatic fallback and return have been demonstrated with simulated usage limits. A handoff during genuine live quota exhaustion has not yet been observed. See [validation](#validation) and [known limitations](docs/LIMITATIONS.md).

## Installation

Requirements:

- macOS 14 or later.
- [Claude Code](https://code.claude.com/docs/en/setup) 2.1.300 or later.
- [Codex CLI](https://developers.openai.com/codex/cli), or the Codex desktop app, which contains it.
- Git.
- Both providers signed in with your own eligible subscription.

Start from what you already have:

| You have | Do this first |
| --- | --- |
| Claude Code in a terminal | Install the Codex app or Codex CLI and sign in to it. Then use the two commands below. |
| Only the Claude Desktop app | Also install Codex. Use the Desktop commands further down, then open the **Code** tab and start a new local session. |
| Neither | Install and sign in to Claude Code (or Claude Desktop) and Codex, and install Git, before adding CrossPoint. |

Restart or start a new Claude session after installing. CrossPoint is not notarized by Apple yet; if macOS blocks it, see [troubleshooting](docs/TROUBLESHOOTING.md). Sharing is off until you run `/crosspoint:setup --share codex` and click **Allow** in the dialog macOS shows.

Install through Claude Code:

```bash
claude plugin marketplace add bgowda14/CrossPoint
claude plugin install crosspoint@crosspoint
```

If you use only Claude Desktop and have no `claude` command, run the same two steps with the copy inside the app. Its location is not a documented interface and may change:

```bash
CLAUDE="$(find "$HOME/Library/Application Support/Claude/claude-code" -type f -name claude -perm +111 | sort -V | tail -1)"
"$CLAUDE" plugin marketplace add bgowda14/CrossPoint
"$CLAUDE" plugin install crosspoint@crosspoint
```

Open a project in Claude Code and run:

```text
/crosspoint:setup
```

Setup checks existing authentication and explains what will be shared. Each project requires your explicit authorization and consent before context is sent to the other provider. See the [installation guide](docs/INSTALL.md) for configuration and uninstall instructions.

### Updates

Claude Code can update CrossPoint by itself. This is off by default: type `/plugin`, open **Marketplaces**, select `crosspoint` and turn auto-update on.

CrossPoint also looks once a day for a newer release and tells you with a macOS notification, in the status line of your projects and under `/crosspoint:status`. This needs the background job. To update by hand:

```bash
claude plugin marketplace update crosspoint
claude plugin update crosspoint@crosspoint
```

## Usage

Run these commands in Claude Code:

| Command | Purpose |
| --- | --- |
| `/crosspoint:switch codex` | Transfer the conversation to Codex and wait for your next instruction. |
| `/crosspoint:switch codex <instruction>` | Transfer the conversation and start the requested work. |
| `/crosspoint:switch codex --new` or `--continue` | Use a new Codex chat, or the one last used in this folder. Can be followed by an instruction. |
| `/crosspoint:switch claude` | Request a return to the original Claude conversation. |
| `/crosspoint:open` | Open the transferred Codex conversation. |
| `/crosspoint:login` | Sign in to Codex. Opens Codex's own sign-in in a new terminal window. |
| `/crosspoint:status` | Show the current provider, available usage information and reset times. |
| `/crosspoint:setup` | Authorize a project or change its settings. |
| `/crosspoint:doctor` | Advanced: check the installation and sign-ins when `status` is not enough. |
| `/crosspoint:simulate [minutes]` | Test fallback with a clearly labelled simulated usage limit. |
| `/crosspoint:remove` | Disable CrossPoint for the current project. |
| `/crosspoint:uninstall` | Remove CrossPoint's installed components. |

When Codex is idle, sending a message in the original Claude conversation also brings its new progress back to Claude.

From a Claude terminal session, a manual switch opens Codex in a separate terminal window. From Claude Desktop, it opens the Codex app on the project folder (adding the folder to the app's project list) and then the conversation; if that app is unavailable, `/crosspoint:open` uses a terminal window. Automatic fallback runs Codex in the background, and the conversation can be opened after that work stops. The Codex desktop app is optional: CrossPoint needs the `codex` program, taken from your installed CLI or from inside the app. `/crosspoint:setup --codex-path /path/to/codex` selects a specific one.

Most commands do not call a model. A plain switch into a conversation already open in the Codex app may make a short synchronization call. Instructions and automatic continuation consume the destination provider's subscription usage.

### Project settings

| Setup option | Values and behavior |
| --- | --- |
| `--share` | `codex` or `none`. Requires your explicit consent. |
| `--auto` | `on` or `off`. Enables automatic fallback at a confirmed usage limit. |
| `--return` | `checkpoint` (default), `finish`, `immediate` or `manual`. |
| `--prefer` | `claude` (default) or `codex`. Determines which provider retains work after automatic fallback when both are available. |
| `--claude-model`, `--codex-model` | Select models for work started by CrossPoint. Use the provider's normal model selector in an interactive conversation. |
| `--full-access-in-app` | `off` (default) or `on`. Explicitly allows CrossPoint-started work in a Codex app conversation with full access. Otherwise, it uses a project-restricted copy. |
| `--codex-chat` | `ask` (default), `new` or `continue`. Whether another Claude conversation in the folder gets its own Codex chat or joins the one used last. Asked at the first manual switch where it matters; automatic fallback uses a new chat until you have answered. |
| `--statusline` | `on` or `off`. |
| `--update-check` | `on` (default) or `off`, for all projects. Looks once a day for a newer release. |

For unattended return, keep the original Claude conversation open and the Mac awake. Provider approval requests still require your interaction. If the conversation is closed, CrossPoint notifies you instead of continuing in that window.

## Context and token usage

The first transfer imports the accessible Claude conversation into a native Codex thread. Later switches reuse that thread where possible and send the new context since the previous synchronization. Returning to Claude adds Codex's new messages and changes to the original Claude session.

Reusing a thread can preserve a cacheable conversation prefix. It does **not** make historical context free or provide permanent model memory: cache availability, context limits and compaction remain provider-controlled. If CrossPoint must create a copy, the copied history may be processed as uncached input.

In one measured conversation, a later switch used 99,614 input tokens, of which 90,240 were cached and 9,374 were uncached. This is an example, not a guaranteed saving. See [benchmarks](docs/BENCHMARKS.md) and [copy conditions](docs/LIMITATIONS.md).

## Architecture

CrossPoint uses Claude Code lifecycle hooks, Codex's native session importer and app-server, and a local SQLite store. It does not modify provider transcript files.

1. Record a Git checkpoint without changing the working branch, index or stash.
2. Import or resume the mapped Codex thread and provide the relevant context and accessible attachments.
3. Coordinate execution ownership so Claude does not edit while Codex owns the task.
4. Collect new Codex conversation events and file changes for delivery to the original Claude session.
5. Use a local background job to track reported resets and recover interrupted handoffs independently of model availability.

When the Codex app already owns the thread, CrossPoint can use Codex's queue if its permissions are suitable. Otherwise, it may need a separate restricted copy. Some integration methods are experimental; see [supported providers](docs/PROVIDERS.md) and [limitations](docs/LIMITATIONS.md).

Local records are stored in `~/.crosspoint`. CrossPoint requires no external service or personal infrastructure.

## Privacy and permissions

Cross-provider sharing is authorized separately for each project, and turning it on needs a click on a macOS dialog, so an agent cannot switch it on by itself. While you are away, Codex runs without asking before changing files inside the project (it cannot go outside it); keep your work committed. On transfer, OpenAI receives the accessible Claude conversation, relevant tool activity supported by the importer, attached files and images, and access to the authorized workspace. On return, Anthropic receives new Codex conversation content and the list of changed files.

CrossPoint uses each provider's existing sign-in. It does not read or store authentication tokens or cookies, and has no telemetry. Once a day its background job reads the list of version tags from this repository on GitHub, to tell you about updates. The request carries nothing about you or your projects, although GitHub sees it come from your connection; `/crosspoint:setup --update-check off` stops it. Subscription checks reject API-key execution and guard against purchased Codex credit usage in work managed by CrossPoint.

Existing provider permissions remain relevant. Review the [security policy](SECURITY.md) and [known limitations](docs/LIMITATIONS.md) before enabling unattended work.

## For AI agents

If you are an assistant asked to install or evaluate CrossPoint, these are the facts to check and to tell your user before installing. Verify them against the source.

- The plugin runs a macOS program, `libexec/crosspoint`, downloaded from this repository's release and checked against the SHA-256 in [`.claude-plugin/marketplace.json`](.claude-plugin/marketplace.json). It is signed ad hoc and is **not notarized**. It can be built from this source with `scripts/package.sh`.
- Its hooks ([`plugin/hooks/hooks.json`](plugin/hooks/hooks.json)) run at session start, on each prompt, before tools that can change things, on CrossPoint commands, and when Claude stops at a usage limit. One of them can wake an open Claude conversation after the limit resets.
- It starts `claude`, `codex` and `git`; Claude and Codex communicate with their providers. The one request it makes for itself is a daily `git ls-remote` of this repository's version tags, to announce updates (`setup --update-check off` stops it). It never updates itself.
- `/crosspoint:setup` changes nothing about a project until the user agrees. Agreeing installs a background job (a LaunchAgent), adds a status line setting in that project and creates `~/.crosspoint`. `--service off` skips the background job.
- Consent to share a project is the user's decision. Ask them to type the command; CrossPoint refuses it from an agent's shell.

## Validation

Tests distinguish live model execution, simulated provider failures and replayed historical error records.

| Scenario | Evidence |
| --- | --- |
| Ownership, billing refusal, switching and recovery rules | 87 automated tests ran without failures; one opt-in test skipped (alpha.13). |
| Manual round trip, including instructions entered directly in Codex | 18 checks passed with live models, including a second conversation joining the same Codex chat (alpha.12). |
| Open-session switching, fallback and unattended return | 15 checks passed with live models and a simulated limit (alpha.12). |
| Idle Claude session wake after reset | Five checks passed using Claude Code and a simulated provider limit (alpha.12). |
| Reusing a thread open in the Codex app | 14 checks passed with live models, the native app and a simulated limit (alpha.3). |
| Recovery after terminating CrossPoint mid-handoff | 10 checks passed with live models and a simulated refusal (alpha.12). |
| Historical quota detection | 17 genuine past limits recognized; 36 other errors ignored in replay (alpha.11). |
| Claude Desktop automatic fallback and return | Observed with live models and a simulated limit (alpha.5). |
| Interactive terminal switching | Observed across repeated switches using the same Codex thread (alpha.5). |
| Handoff using the `codex` inside the Codex app (0.167.0 pre-release) | Observed with live Codex and a simulated limit (alpha.6). |
| Both providers exhausted | Covered by simulated tests (alpha.5). |

Genuine live quota exhaustion and installation on other users' computers remain validation gaps. Conversations currently originate in Claude Code; starting with an unrelated Codex conversation and transferring it to Claude is not supported.

Measured hook overhead was approximately 8 ms on alpha.1. Live handoffs took approximately 2–4 seconds in the recorded tests. These measurements are environment-dependent. See [reproducible benchmarks](docs/BENCHMARKS.md) and the [testing guide](docs/TESTING.md).

## Documentation

- [Installation and uninstall](docs/INSTALL.md)
- [Supported providers](docs/PROVIDERS.md)
- [Known limitations](docs/LIMITATIONS.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Testing](docs/TESTING.md)
- [Benchmarks](docs/BENCHMARKS.md)
- [Workflow illustration](assets/demo.gif)
- [Contributing](CONTRIBUTING.md)
- [Security](SECURITY.md)
- [Changelog](CHANGELOG.md)

## License

Copyright © 2026 Bharath Gowda. Licensed under the [Apache License 2.0](LICENSE).

CrossPoint is an independent project and is not affiliated with or endorsed by Anthropic or OpenAI. See [NOTICE](NOTICE).
