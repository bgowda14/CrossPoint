# Troubleshooting

Start with `/crosspoint:doctor`. It checks the sign-ins, the plugin, the background job and the records, and says how to fix what is wrong.

| What you see | What to do |
|---|---|
| `/crosspoint:` commands do not appear | Open a new conversation: the plugin is loaded when a conversation starts. Check `claude plugin list` |
| Claude answers "CrossPoint's hooks are not running" | Hooks are turned off (`disableAllHooks`), or the conversation is older than the plugin. Until it works, use a terminal: `crosspoint switch codex --project /path/to/project` |
| "operation blocked by hook" above an answer | That is how Claude Code shows a command that a plugin answered itself. Nothing is wrong |
| "this folder is not set up" | Type `/crosspoint:setup` in that project |
| "is not a Git project" | Run `git init` in the folder |
| "there is no Claude conversation yet" | Send Claude one message first |
| "Codex is at its own limit" | Claude keeps the work. `/crosspoint:status` shows when Codex resets |
| "Codex is still working on its turn" | Wait, or stop it in Codex. `/crosspoint:switch claude --now` continues anyway |
| "another Claude conversation is with Codex" | Continue that one, or type `/crosspoint:switch claude --now` to leave it as it is |
| "You are not signed in to Codex" | Type `/crosspoint:login` and sign in with your ChatGPT account in the window that opens |
| "could not find the codex program" | Install the Codex CLI or app. If it is somewhere unusual: `/crosspoint:setup --codex-path /path/to/codex` |
| "uses paid API billing" | That tool is signed in with an API key. Sign in with your plan: `claude auth login` or `codex login` |
| The Codex app opens but not the conversation | Use `codex resume <thread>`; `/crosspoint:status` shows the id |
| Claude reached its limit and nothing happened | `/crosspoint:status` says why, for example sharing is off or the limit could not be confirmed |
| No notifications | Allow them for Script Editor in System Settings, Notifications |
| macOS says the program cannot be checked | The copy was downloaded with a browser and is not notarized. Ask for a notarized copy |

Logs are in `~/.crosspoint/logs`. They name tasks and folders, not your messages.
