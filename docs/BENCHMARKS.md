# Benchmarks

Apple M1 Pro, 16 GB, macOS 27, CrossPoint 0.1.0-alpha.1, 6 December 2026. Repeat the first table with `scripts/package.sh && python3 scripts/benchmark.py`: whole processes, 50 runs each, no model and no network.

| Added to normal use (milliseconds) | Median | p90 |
|---|---|---|
| Before an action that can change something, project not set up | 6.3 | 6.5 |
| Before an action that can change something, project set up | 7.6 | 8.0 |
| When you send a message | 7.7 | 9.8 |
| Status line refresh | 9.6 | 10.1 |

A hook uses 7.4 MB while it runs. Nothing stays running between uses. The download is about 0.9 MB.

| Switching, measured in live test runs (few runs, short conversations) | Time |
|---|---|
| First switch to Codex, until the conversation is ready there | 2.0 to 3.7 s (5 runs) |
| Later switches, same Codex thread | 1.5 to 2.5 s (4 runs) |
| From a crash to the background job noticing it | up to 60 s |
| From Claude's reset to an open conversation that continues, once Codex has stopped | 15 to 20 s by design |
| From Claude's reset to a resumed `claude -p` session, or a notification if the conversation was closed | up to 60 s |

Long conversations take longer to import. We have not measured how much.
