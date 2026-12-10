---
name: track
description: Query and control the Toggl Track timer for the current workspace through the `track` CLI. Use when the user asks which client or project the current path maps to, what timer is running, to start, pause, resume, switch, stop or add a time entry, or to generate the Oakteam mirror, the internal fee report or the BirchCo time allocation.
---

# Track

Run the `track` CLI (installed at `~/.local/bin/track`); never call the Toggl API or read the Keychain yourself. Run it from the directory the user is working in, because the project comes from the physical path, the Git worktree source or the task manifest.

| Command | Effect |
|---|---|
| `track status` | Client, project, how the path was resolved, mode, and the running remote timer. |
| `track setup` | Read-only preview that validates workspace, client and project IDs against Toggl. Edits no settings or hooks. |
| `track setup --hooks` [`--apply`] | Previews, then merges only track's own `UserPromptSubmit` entries into the machine-local `~/.claude/settings.json` and `~/.codex/hooks.json` (existing entries and key order kept, timestamped backup first, atomic write, a second apply changes nothing). Never calls the provider. Run `--apply` only when the user asks. |
| `track describe --propose "<text>"` | Keeps a proposed description (one line, up to 120 characters, validated by the command) for the running timer or the newest ended block of track's own; sends nothing. |
| `track describe --confirm [--text "<edited text>"]` | The person's confirmation; sends the text with the stop that ends the timer, or in one update after it. Never run it yourself. |
| `track signal --source <zsh/claude/codex> --kind <kind>` | Hook entry point, not for manual use: records one local activity signal and returns. Never touches the network. |
| `track start [--project <name>]` | Starts a live entry. A repeat keeps a single entry. |
| `track pause` / `track resume` | Pause stops the entry and records a local pause. Resume starts a new entry only when no timer is running. |
| `track switch --project <name>` | Stops the timer started by `track`, then starts the other project. |
| `track stop` | Stops the timer started by `track`. |
| `track add --project <name> --start <ISO> --stop <ISO>` | Creates a closed entry with exactly those times; both need a UTC offset. |
| `track sync` | Publishes the closed, proven local intervals to Toggl (observation: prints the same decision, sends nothing). Reads the current timer and the user's entries first; a manual entry or timer always wins and the contested part goes to review. Safe to repeat. |
| `track review` | Read-only list of pending uncertain windows, one `pending <id>:` line each with its real bounds, duration, reason and candidate projects. They never expire and never count as billable until decided. |
| `track review <id> --confirm <project> [--first-minutes N]` | Confirms the whole window for the project, or only its first N minutes (the rest stays out of the hours). |
| `track review <id> --part <project> <start> <end> [--part ...]` | Splits the window: explicit bounds for every project (`HH:MM[:SS]` on the window's local start date, or ISO with offset). Parts must fit inside the window and not overlap. |
| `track review <id> --discard` | Drops the window; it adds no time. |
| `track auto enable` / `track auto disable` | Turns on or off the detached `track sync` that a pause, stop or signal starts; `track sync` by hand keeps working. |
| `track report <espelho/interno/bladecp> <period> [--client X] [--project Y]` | Read-only report from the user's own Track entries, clipped to the period in the map's timezone. Period: `--day D`, `--week D`, `--month YYYY-MM` or `--from D --to D`. `espelho` is client-facing, requires `--client`, and never shows rates or money; `interno` adds the map's rates and fees in BRL; `bladecp` shows time by day and project only. Exit 2 means the query was incomplete. |
| `track allowance [--client X] [--month YYYY-MM]` | Read-only monthly allowance of a client with an `allowances` entry in the map (hours and thresholds from the map): confirmed consumption, balance floored at zero, overage, and the local estimate labelled apart. Prints one `aviso:` line per client, month and threshold, once, only from a complete query. Exit 2 means the query was incomplete. |

Activity (local preview, nothing is published):

- Only a command submitted at an interactive Zsh prompt or a prompt submitted to the agent, in the selected tab and a mapped project, opens or extends an interval. Opening a tab, `cd`, focus alone, process exit, autonomous tools and the end of a response record nothing that yields hours.
- A first action in another project is a possible switch; it settles when the block ends (pause, stop, exit, idle). A to B to A leaves one uncertain window. Ten minutes (`idle_seconds` in the map) without proven work close the interval at the last proven work; the gap to the next action is recorded as uncertain, never counted.
- When the origin is uncertain (selected tab unknown, ambiguous, or not the signal's tab) the action is only a candidate with zero confirmed hours, and `track status` says so.
- A FocusBreaks pause closes the interval at the last proven work; a reminder, a break or a missed revision records an uncertain window once. Entering focus, resuming and skipping yield zero hours; the next human action decides. The coordinator's recovery file is only read; its socket is never queried. With the app closed the tabs still work.
- A manual timer or an on-site visit (`external` in the local state) suspends all of this.
- `track status` shows the preview (`open`, `pending switch`, `closed`, `uncertain`, `candidates`, `focusbreaks`). Signals never store a command line, prompt, window title, URL or repository name. A signal that finds the state locked waits in a private spool and is merged by the next command; `signals not recorded` counts the ones that could not be saved (corrupt state or map, removed directory). Synthetic clock, tab and foreground overrides work only with `TRACK_TEST=1`.

Descriptions:

- At the end of each block (a `stop`, `pause` or `switch` you ran, or one the idle clock made), propose a description of the work in one line with `track describe --propose "<text>"`, show it to the user and wait. Only the user runs `track confirm` or `track describe --confirm` (or tells you to, after seeing the text); never confirm in their place, and never edit a confirmed text.
- Describe the work, not the secrets: no tokens, keys, account numbers, ARNs, e-mails, URLs with credentials, or names of people or systems the user would not show a client. The command refuses those patterns, but do not rely on it.
- A session line or `track status` that says a block ended without a description is the cue to propose one. A block without a confirmed description keeps the map's description; that is acceptable.

Publishing:

- Only with `"writing": true`. Every attempt starts with a read; an operation record is kept until the provider confirms the outcome, so a lost answer is looked up by exact start, stop and project and never sent twice. A manual start, stop or edit moves the contested part to the uncertain list, never publishes over it, and blocks automation (`external: manual`) until `track resume`.
- `track status` shows `sync:` lines: the cause of the last failure (quota wait with its instant, rejected credential, locked Keychain, rate limit, network, provider error), the pending count and the last success. A 402 means zero calls until the reset; transient failures stop after `sync_attempts` spaced attempts and back off for `sync_cooldown_seconds`; a rejected credential suspends automatic sending until `track sync` is run by hand.
- `track signal` never waits for the network: a transition may start a detached, bounded `track sync --auto`.

- A decision applies once: it is recorded locally first, then the confirmed parts are published by the same `track sync` (observation mode prints the preview and sends nothing). Repeating the same decision changes nothing; a different one on a decided item is refused. Ask the user for the project and bounds; never infer them. Entries already at Toggl are never changed by a review.

Rules:

- Reports send GET requests only. Modality comes from the entry's tag; entries with a missing or conflicting tag are listed for classification, and a missing rate leaves its value pending. Pending and running items are listed apart from the confirmed total. Never paste `interno` output into a client deliverable.

- Observation is the default. Unless the private map sets `"writing": true`, mutating commands print what they would send and change nothing. Say so when you report their output.
- A timer that `track` did not start is never stopped, adopted or switched. If a command refuses for that reason, report it and let the user decide.
- The generic Oakteam root has no project of its own; pass `--project`. "unmapped" output means no attribution: do not guess a client from a directory name.
- The map lives in `~/.config/track/config.json`; `docs/track.config.example.json` in the dotfiles shows the shape. Adding a project is configuration only.
- Never print, request or store the API token. Report "credential unavailable" or "provider unreachable" as the CLI states them.
