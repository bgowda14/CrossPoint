# Changelog

CrossPoint is in alpha. 0.1.0-alpha.5 is the first public release; earlier ones were tested privately.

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
