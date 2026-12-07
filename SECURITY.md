# Security

## Report a vulnerability

Please do not open a public issue. Use **Report a vulnerability** on the repository's Security tab. Only the latest version is supported during the alpha.

## What CrossPoint can do on your Mac

- It runs as you, as a Claude Code plugin, plus one background job (`io.github.bgowda14.crosspoint`) that macOS starts once a minute.
- It acts only in folders you turned on with `/crosspoint:setup`. Symbolic links are resolved first, so a folder cannot pretend to be inside one of them.
- It starts your own `claude` and `codex`. Codex may write in the project folder only (`workspace-write`), read-only if Claude was in plan mode, and is told not to commit or push. That is Codex's own sandbox; CrossPoint adds no access.
- A Claude session it resumes keeps the permission mode it had. "Skip all permission checks" is not carried over.
- It has no network code. Content leaves your Mac only through `claude` and `codex`.

## Logins and billing

CrossPoint never reads, copies or stores a login, token or cookie. It asks each tool how it is signed in and refuses one that would bill an API key. API-key and gateway variables are removed from everything it starts. When Codex's included usage is spent, it stops before purchased credits are used. If you have turned on paid extra usage in your Claude account, Claude Code itself can use it.

## What it stores

`~/.crosspoint` (mode 0700): allowed folders, session and thread ids, reset times, the handoff notes in both directions, and copies of attachments. Snapshots are Git refs under `refs/crosspoint` in your project and are never pushed by CrossPoint; `git push --mirror` would include them. `/crosspoint:uninstall --purge` deletes all of it.

## Things to know

- Text from the Codex conversation is given to Claude, and the other way round. If one agent read something malicious, for example on a web page, the other may see it too. Each tool's own permission checks still apply.
- "One writer at a time" is enforced for Claude in projects that are turned on. Nothing can stop you, or another program, from editing the same files.
- The alpha is not notarized by Apple yet.
