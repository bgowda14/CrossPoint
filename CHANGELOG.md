# Changelog

CrossPoint is in alpha. 0.1.0-alpha.5 is the first public release; earlier ones were tested privately.

## 0.1.0-alpha.13
- A Codex chat is no longer named after a command when the Claude conversation started with one.

## 0.1.0-alpha.12
- Codex chats get the name of the Claude conversation, instead of its first message.
- When another Claude conversation in a folder is switched for the first time, CrossPoint asks once whether it gets its own Codex chat or joins the one used last there, and remembers the answer (`setup --codex-chat`, or `switch codex --new` / `--continue` for one switch). Automatic fallback never asks: without an answer it makes a new chat.
- `status`, `doctor` and a failed switch say when Claude Code or Codex is newer than the version CrossPoint was tested with.

## 0.1.0-alpha.11
- From the same review: only the newest task of a folder can start, so two sessions cannot both hand off. Claude gets the folder back only when Codex is known to be idle (if Codex cannot be asked, its thread record must be untouched for ten minutes, or you use `switch claude --now`). The note Claude gets on return lists the connector and app tools Codex used, and says what it does not contain.

## 0.1.0-alpha.10
- Safety, from an independent review: agreeing to share, full app access or a custom Codex program now needs a click in a macOS dialog (typed or forged hook input is not enough). Codex work does not start, and is stopped after three unreadable checks, when Codex does not clearly report room in the plan. A rate-limit error counts as a plan limit only when a window is full (100%) or Claude names the limit, not at 95%. SECURITY.md and README now say that background Codex does not ask before changing files in the project folder.

## 0.1.0-alpha.9
- Claude Desktop: before CrossPoint opens a chat in the Codex app, it opens the project's folder there (`codex app <folder>`), which adds the folder as a project in the app once, so the chat is listed with the folder's other chats.

## 0.1.0-alpha.8
- Tells you when there is a newer release: a macOS notification, a line in the status line, and under `status`, `setup`, `doctor` and `switch`. Once a day the background job reads this repository's version tags from GitHub; `setup --update-check off` stops it. It never updates itself.
- Setup and the README explain how to turn on Claude Code's automatic updates.

## 0.1.0-alpha.7
- Not signed in to Codex: CrossPoint asks, and `/crosspoint:login` opens Codex's own sign-in in a new terminal window. Nothing moves until you are signed in.
- When Codex is not found, the message suggests the Codex app as well as the command-line tool.

## 0.1.0-alpha.6
From the first install on a Mac that had only the Claude and Codex desktop apps:
- The `codex` inside the Codex app is found. `setup --codex-path` chooses another.
- Claude Desktop users are no longer told they are signed out because the Claude command-line tool is not signed in.
- Setup explains the macOS "background item added" notice.
- Also looks in the pnpm, mise, asdf and fnm folders.

## 0.1.0-alpha.5
- Claude in a terminal: `switch codex` and `open` start Codex in a new terminal window. No Codex app needed.
- Codex is no longer opened while it is still working in the background, which showed "open in another app".

## 0.1.0-alpha.4
- An open Claude conversation continues by itself after the reset, also when Codex ran out too.

## 0.1.0-alpha.3
- Stays in the same Codex conversation while the Codex app has it open, within the permissions you agreed to. Codex keeps its cache.
- New setting `--full-access-in-app`.

## 0.1.0-alpha.2
- When the Codex app holds the conversation, work continues in a full copy instead of failing.

## 0.1.0-alpha.1
- Switch a conversation from Claude Code to Codex and back, with messages, images, files and instructions.
- Automatic fallback at a confirmed usage limit, and return to the original conversation.
- `status`, `doctor`, `simulate`, clean uninstall.
