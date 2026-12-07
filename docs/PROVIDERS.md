# Supported providers

| | Claude Code | Codex |
|---|---|---|
| Sign-in | Claude subscription (`claude auth login`) | ChatGPT subscription (`codex login`) |
| API keys | Refused | Refused |
| Versions tested | 2.1.333 | codex-cli 0.173.0 |
| Where you work | Claude Desktop, terminal (interactive terminal not confirmed yet) | Codex app, terminal |
| What CrossPoint uses | Plugin hooks, `claude --resume`, reading the session file | `codex app-server`: session import, thread resume, read and notes, turns |
| Usage shown | 5-hour and weekly, from the status line | 5-hour and weekly, from Codex itself |

Starting a conversation in Codex and moving it to Claude is not supported: a conversation starts in Claude and can then go back and forth as often as you like. Other providers are not planned for the alpha.
