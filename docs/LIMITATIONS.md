# Known limitations

**Switching**
- A conversation has to start in Claude Code.
- One conversation per project can be with Codex at a time.
- Claude's hidden reasoning does not travel. Codex gets the messages, the tool activity its importer takes over, the images and the files.
- A picture pasted directly into Codex stays there. Claude is told that it exists.
- Claude Code lets a plugin add about 10,000 characters to a message. After a long time in Codex, Codex's answers are shortened first, then the oldest parts are left out. The complete exchange is kept in a file whose location Claude is given.
- Codex lets only one program write to a conversation, and its app keeps the ones it has open. CrossPoint then sends its message through Codex's queue (an experimental Codex feature) and the app does the work. In that case:
  - the app's own model and permission settings apply, and it may ask you for approval;
  - CrossPoint cannot stop or hurry the app, so the return to Claude waits until Codex has finished, also when Claude is back earlier;
  - a plain `/crosspoint:switch codex` with something new to tell makes one short call ("Ready").
- Work that CrossPoint starts (a limit, or a switch with an instruction) goes to the app only if the conversation there can change nothing but this project's folder. If it has full access there, you can allow that with `--full-access-in-app on`. Otherwise, and when it is read-only there, when the app does not take the message within 20 seconds, when Claude is in plan mode, when you chose a `--codex-model` or bought Codex credits, the work continues in a full copy of the conversation, limited to the folder. Codex has nothing of a copy in its cache and reads it once as new. Go on in the copy (`/crosspoint:open`): what you type in the earlier one no longer reaches Claude.
- If Codex works silently in its own app for more than 10 minutes, CrossPoint can no longer tell that it is busy.

- The terminal window is a macOS `.command` file, so it opens in whichever app handles those (normally Terminal). Codex may first ask you to trust the folder.
- While CrossPoint's own background Codex is working, the conversation cannot be opened elsewhere.

**Automatic fallback and return**
- After a limit, Claude continues by itself in a conversation that stayed open. If you closed it or quit the app, you get a notification, and everything from Codex arrives with your next message. Sessions started with `claude -p` are resumed by themselves.
- Claude continues with the permissions the conversation has. If it has to ask you for something, it waits for your answer.
- If both are out, whoever is back first continues. If Claude reports a limit again right after being woken, CrossPoint stops waking it after four times within an hour.
- After a switch by hand, nothing comes back by itself: send a message in the Claude conversation.
- The Mac has to be awake. After sleep or a restart, CrossPoint catches up within a minute. If it sleeps in the middle of a switch into a chat that is open in Codex, the work can continue in a copy of that chat; nothing is lost.
- Recognising a limit relies partly on a detail of Claude Code's session file that is not documented. If it changes, CrossPoint uses the error message or the status line. Without confirmation it does not hand over.

**Setup**
- macOS only, and the project must use Git.
- `--claude-model` applies to sessions CrossPoint resumes. The model of an open conversation is whatever you choose with `/model`.
- If you sign in to Claude only through the `CLAUDE_CODE_OAUTH_TOKEN` variable, the background job cannot resume Claude.
- Another program called `crosspoint` exists on npm. If you have it, CrossPoint leaves that command alone; use `~/.crosspoint/bin/crosspoint`.
- The Codex app updates the `codex` inside it on its own schedule, sometimes to a pre-release. `/crosspoint:doctor` shows which program CrossPoint uses.
- The `codex://threads/…` link is not documented by OpenAI. `codex resume <thread>` always works.
