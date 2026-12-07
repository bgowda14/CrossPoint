<p align="center">
  <img src="assets/banner.png" width="860" alt="CrossPoint: switch agents, keep your context">
</p>

<h3 align="center">Claude hits its limit. Codex takes over automatically.</h3>

<p align="center">
  Move a conversation between Claude Code and Codex, by itself at a usage limit or whenever you like.<br>
  Your instructions, images, files and unfinished work travel with you.
</p>

<p align="center">
  <a href="https://github.com/bgowda14/crosspoint/actions/workflows/ci.yml"><img src="https://github.com/bgowda14/crosspoint/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/status-alpha-8577C2" alt="Status: alpha">
  <img src="https://img.shields.io/badge/macOS-14%2B-2B2F33?logo=apple&logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/Claude%20Code-plugin-D97757" alt="Claude Code plugin">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue" alt="Apache 2.0"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Commands</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#privacy-and-safety">Privacy</a> ·
  <a href="#what-is-tested">Tests</a> ·
  <a href="#faq">FAQ</a>
</p>

<p align="center"><img src="assets/demo.gif" width="860" alt="Plan with Claude, switch to Codex, come back"></p>

## Why

You pay for Claude and for ChatGPT. A usage limit stops the work wherever it happens to be, and moving it by hand means explaining everything again.

## What you get

- ⚡ **Automatic handoff.** When Claude reaches its usage limit, CrossPoint moves the task to Codex by itself, and Codex carries on. You do nothing.
- ↩️ **Automatic return.** After Claude's limit resets, your open Claude conversation picks up what Codex did and continues by itself.
- 🪙 **No starting over, fewer tokens.** The first switch brings the conversation across. Later switches continue the same Codex thread and send only what is new, so Codex can reuse its cache instead of reading everything as new.
- 🔀 **Switch any time.** Either direction, with a new instruction if you like: `/crosspoint:switch codex build what we agreed`
- 🧠 **Nothing to repeat.** Claude learns what Codex did, and what you told Codex directly.
- 🔑 **Your subscriptions only.** No API key, extra account, server or telemetry.
- 🧩 **Your setup stays.** The normal `claude` and `codex`, with your skills, plugins and MCP servers.

In one real conversation, a later switch read 9,374 tokens as new out of 99,614. The rest came from Codex's cache. A copy of a conversation, used only [when the original cannot be](docs/LIMITATIONS.md), is read once as new.

> [!NOTE]
> **Alpha, macOS only.** Switching and returning work in Claude Desktop and the Codex app. The automatic parts have so far been tested with simulated usage limits, not a genuine one. See [what is tested](#what-is-tested).

## Install

You need macOS 14 or later, [Claude Code](https://code.claude.com/docs/en/setup) 2.1.300 or later and the [Codex CLI](https://developers.openai.com/codex/cli), each signed in with your own plan.

> These two lines work from the first release, which is not out yet. Until then see [installing](docs/INSTALL.md).

```bash
claude plugin marketplace add https://github.com/bgowda14/crosspoint/releases/latest/download/marketplace.json
claude plugin install crosspoint@crosspoint
```

Then open your project in Claude Code and type:

```
/crosspoint:setup
```

It shows how both tools are signed in, what would be shared, and the one line to type if you agree. Nothing is switched on before that. [More about installing](docs/INSTALL.md)

## Use

Type these in Claude Code. The commands themselves use no model (one exception: a plain switch to a conversation that is open in the Codex app makes one short call), so they also work while Claude is at its limit.

| Command | What it does |
|---|---|
| `/crosspoint:switch codex` | Moves this conversation to Codex, which waits for you there |
| `/crosspoint:switch codex <instruction>` | Moves it and gives Codex something to do right away |
| `/crosspoint:switch claude` | Brings it back. If Codex is not working, just send a message in the Claude conversation |
| `/crosspoint:open` | Opens the Codex conversation |
| `/crosspoint:status` | Who has the work, how full each plan is, when it resets |
| `/crosspoint:setup` | Turns it on for a project, or changes its settings |
| `/crosspoint:doctor` | Checks everything and says how to fix what is wrong |
| `/crosspoint:simulate [minutes]` | Rehearses a usage limit, clearly marked as simulated |
| `/crosspoint:remove`, `/crosspoint:uninstall` | Turns it off here, or removes it |

Where Codex appears:

- **Claude in a terminal:** `switch codex` opens Codex in a new terminal window, and gives it your instruction there. It can change only this project and asks before anything more.
- **Claude Desktop:** the Codex app. Without the app, `/crosspoint:open` uses a terminal window.
- **At a usage limit:** Codex works in the background. `/crosspoint:open` shows it once it has finished.

The Codex app is optional. The Codex CLI is what CrossPoint needs.

Settings, per project:

| Option for setup | Choices (default first) |
|---|---|
| `--share` | `codex`, `none`. You always choose this yourself |
| `--auto` | `on`, `off`: continue in Codex by itself at a confirmed limit |
| `--return` | `checkpoint`: at Codex's next safe point once Claude is back. `finish`: when Codex is done. `immediate`. `manual` |
| `--prefer` | `claude`, `codex`: who keeps the work after an automatic handoff when both could |
| `--claude-model`, `--codex-model` | The model for work CrossPoint starts itself. In an open conversation, choose it as usual with `/model` |
| `--full-access-in-app` | `off`, `on`: if a conversation has full access in the Codex app, may work that CrossPoint starts run there with it? Off: it runs in a copy that can only change this project |
| `--statusline` | `on`, `off` |

## Privacy and safety

- One agent changes files at a time.
- Nothing is switched on until you type the consent line yourself, project by project.
- It never reads or stores a login, token or cookie, and has no network code of its own.
- It refuses a tool that would bill an API key, and stops before purchased Codex credits.

### What you agree to

If you turn sharing on, Codex (OpenAI) receives, for that project only, when you switch or at a limit: your messages and Claude's replies from that conversation, its tool activity as far as Codex's own importer takes it over, the files and images you attached, and access to the project folder. On the way back, Claude (Anthropic) receives what was said in that Codex conversation and the list of changed files. An AI agent cannot agree to this for you: setup accepts it only when you type it.

## How it works

```mermaid
flowchart LR
    C["Claude Code<br/>your conversation"] -- "switch, or a confirmed limit" --> X["Codex<br/>native thread"]
    X -- "switch back, or Claude's reset" --> C
    C <--> P[("CrossPoint<br/>~/.crosspoint")]
    X <--> P
    P <--> G[("Git snapshot<br/>of your project")]
```

1. CrossPoint takes a Git snapshot that touches neither your branch, index nor stash.
2. Codex's own importer turns the Claude conversation into a native Codex thread. CrossPoint adds your exact messages, the images and the list of changed files. The next time you switch, the same thread continues and gets only what is new. If that thread is open in the Codex app, CrossPoint puts its message in Codex's own queue and the app continues there, if its permissions there are [no wider than the project](docs/LIMITATIONS.md). That keeps Codex's cache, so it does not read the whole conversation as new.
3. One agent changes files at a time. While Codex works, Claude can read but not edit. If Codex is busy in its own app, CrossPoint waits instead of talking over it.
4. When you send a message in the original Claude conversation, CrossPoint reads the Codex thread and gives Claude everything that is new there, including what you typed in Codex.
5. At a usage limit, Claude Code's own error record has to confirm a used-up plan window. A temporary "too many requests" starts nothing. A small job that macOS starts once a minute watches the reset time, recovers work that was cut off and tells you when Claude is back. A conversation you left open continues by itself after the reset.

Apart from that short "Ready" call, it makes no model call of its own. It stores its records in `~/.crosspoint`, readable only by you, and never reads or stores a login, token or cookie. [Security](SECURITY.md)

## What is tested

"Simulated limit" means that no plan was used up. Version in brackets is the one the test last ran on.

| What | Kind | Result |
|---|---|---|
| Rules, switching, recovery, ownership, billing refusal (alpha.5) | Simulated, with a fake Codex | 72 passed, 1 opt-in skipped |
| Switching by hand, both ways, with instructions given directly to Codex (alpha.1) | Live models | 14 of 14 checks |
| An open conversation: switch, return, fallback, return with nobody typing (alpha.4) | Live models, simulated limit | 15 of 15 checks |
| Waking an idle Claude conversation after the reset (alpha.5) | Claude Code itself, simulated provider and limit | 5 of 5 checks |
| Staying in a conversation the Codex app has open (alpha.3) | Live models and the real app, simulated limit | 14 of 14 checks |
| Automatic round trip with CrossPoint killed halfway (alpha.1) | Live models, simulated refusal | 10 of 10 checks |
| Recognising limits (alpha.1) | 19 genuine past limits, replayed | 19 of 19, 35 other errors ignored |
| Claude Desktop, by hand: switch, return, fallback (alpha.1 to 4) | Live models, simulated limit | Worked |
| Claude Desktop, hands off: Codex takes over, Claude wakes after the reset and carries on (alpha.5) | Live models, simulated limit | Worked |
| An interactive terminal, by hand: switch with an instruction, Codex in its own window, a second switch (alpha.5) | Live models | Worked, same Codex thread |
| Claude and Codex both out of usage: waits, then whoever is back first continues (alpha.5) | Simulated | Passed |

Every usage limit in these tests is simulated or replayed. A handoff at a genuine limit has not been watched yet.

CrossPoint adds about 8 ms to a message and to each action that can change something (measured on alpha.1). In live tests a switch took 2 to 4 seconds. [Benchmarks](docs/BENCHMARKS.md)

## FAQ

<details><summary><b>Does it cost extra?</b></summary>

CrossPoint is free and open source. The work uses your own Claude and ChatGPT plans. It does not use API keys.
</details>

<details><summary><b>Does Codex reread the whole conversation every time?</b></summary>

Later switches continue the same Codex thread and send only what is new. When it has to work in a copy instead, Codex reads that copy once as new. [When that happens](docs/LIMITATIONS.md)
</details>

<details><summary><b>Can I leave a long job running overnight?</b></summary>

That is what the automatic fallback and return are for. Keep the conversation open and the Mac awake. If Claude needs your approval for something, it waits for you. This has not yet been seen through a genuine limit.
</details>

<details><summary><b>Can I start in Codex and move to Claude?</b></summary>

Not yet. A conversation starts in Claude Code and can then go back and forth.
</details>

## More

[Installing](docs/INSTALL.md) · [Supported providers](docs/PROVIDERS.md) · [Known limitations](docs/LIMITATIONS.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Testing it yourself](docs/TESTING.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Changelog](CHANGELOG.md)

---

Copyright © 2026 **Bharath Gowda**. Released under the [Apache License 2.0](LICENSE). CrossPoint is an independent project, not affiliated with or endorsed by Anthropic or OpenAI. See [NOTICE](NOTICE).
