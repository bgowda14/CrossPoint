# Testing CrossPoint yourself

About 30 minutes. Use a throwaway project first. Each step says what you should see; write down anything that differs, and the output of `/crosspoint:status`.

Commands that start with `/` are typed in Claude Code. The others go in a terminal. Claude Code shows a plugin's answer under a line such as "operation blocked by hook". That is normal.

## 0. A throwaway project

```
mkdir -p ~/crosspoint-trial && cd ~/crosspoint-trial && git init
```

## 1 and 2. Install, once for Claude Desktop and the terminal

Both use the same plugins, so this is one install. In a terminal:

```
claude plugin marketplace add bgowda14/CrossPoint
claude plugin install crosspoint@crosspoint
```

- **Terminal:** `cd ~/crosspoint-trial`, start `claude`, type `/crosspoint:help`.
- **Claude Desktop:** quit and reopen the app, open the Code tab, start a **new** local session in `crosspoint-trial`, type `/crosspoint:help`.

You should see the list of commands in both. If Desktop does not know the command or answers with a sentence from Claude instead, that is an important finding: note it.

Do steps 3 to 12 in Claude Desktop first, then steps 6 to 10 again in the terminal.

## 3. Allow this one project

Type `/crosspoint:setup`. It shows both sign-ins and what would be shared. If you agree:

```
/crosspoint:setup --share codex
```

A macOS dialog asks you to confirm: click **Allow** within 30 seconds. You should see "CrossPoint is on for …/crosspoint-trial". Other projects stay off.

## 4. Claude preferred, Codex as fallback

This is the default. To set it explicitly:

```
/crosspoint:setup --prefer claude --auto on --return checkpoint
```

`/crosspoint:status` should show "automatic fallback on", "prefer Claude" and "return: checkpoint".

## 5. Choose the Claude model

- In the open conversation: `/model` (or Desktop's model menu), then Opus, Sonnet or Haiku. CrossPoint does not interfere.
- For sessions CrossPoint resumes by itself: `/crosspoint:setup --claude-model sonnet` (or `opus`, `haiku`; `default` clears it).

## 6. Switch to Codex by hand

Tell Claude something that only exists in this conversation, and attach any picture:

> We are building a one-page site for a bakery called Two Moons. Colours as in this picture. Prices are in euros. Don't write anything yet, just confirm.

Then type `/crosspoint:switch codex`. After a few seconds you should see "This conversation is now in Codex too".

## 7. Find it in the Codex app

From Claude Desktop the Codex app should open by itself on this conversation. From a terminal, type `/crosspoint:open`. Check that the earlier conversation is visible there. If not, type `codex resume <thread>` in a terminal, with the id CrossPoint showed, and note what the app did.

## 8. Work in Codex

Tell Codex, in the app:

> Build the page we agreed on.

and when it is done:

> One more rule: the shop is closed on Mondays. Put that on the page. Our internal code name is Blue Heron.

## 9. Back to Claude

Wait until Codex has finished. Go to the original Claude conversation and send any message. There is no command to type.

## 10. Check what Claude knows

Make that message:

> Without opening files: what did Codex build, what did I decide there, and what is the code name?

Claude should know the page, the closed Mondays and Blue Heron.

Then try a switch with an instruction: `/crosspoint:switch codex Add opening hours, and don't change the colours.` Codex should start at once, in the same Codex conversation. When it has finished, ask Claude what changed.

## 11. Automatic fallback, with a simulated limit

Give Claude a task it has not done: "Next task: add a contact section. Approved, but only answer OK now." Then type:

```
/crosspoint:simulate 3
```

You should see "SIMULATED", then a notification that Codex is continuing. Your real limit is untouched; Codex does use your Codex plan. Send Claude a message meanwhile: it should say that Codex is working and when Claude is due back, or, if Codex has finished already, continue with Codex's work.

## 12. Return when Claude is available again

Keep the conversation open and send nothing for about four minutes. Claude should start again by itself and go on from what Codex did.

If you close the conversation, you get a notification instead, and your next message there brings the work back.

## 13. Uninstall

1. Type `/crosspoint:uninstall --purge`, then the line it shows.
2. In a terminal:

```
claude plugin uninstall crosspoint@crosspoint
claude plugin marketplace remove crosspoint
```

Check that nothing is left. Both should say that there is no such thing:

```
ls ~/.crosspoint
launchctl print gui/$(id -u)/io.github.bgowda14.crosspoint
```

Your Claude and Codex conversations, settings and the files in `~/crosspoint-trial` are still there.

## Later: a genuine limit

Leave it on in a real project. The next time Claude really reaches its limit there, run `/crosspoint:status` and keep the output. That is the one thing no rehearsal can show.
