# Track pilot on the real Mac (observation only)

Checklist for criterion A15. The pilot sends nothing: `"writing": false` stays in the map, so every step must end with
zero provider mutations. Enabling and disabling writing was exercised only against the simulator
(`bash scripts/test-track.sh`).

Keep `"writing"` false until the open billing tickets in the tracker are resolved; do not enable it for the pilot.

## Decision: writing enabled on 2026-12-09

The owner enabled `"writing": true` on the real Mac after tickets 09, 10, 19, 21 and 23 were resolved, accepting that
the remaining `needs-triage` tickets stay open. Conditions that keep the risk low:

- `track auto disable` is on, so nothing publishes without a command. Publish pending work by hand, once or twice a
  day, with `track sync`; each sync reads once and posts one request per interval.
- The Toggl Free plan allows 30 API requests per window. `track status` costs one request; `track indicator` and the
  prompt cost none. A 402 stops every call until the provider's reset.
- The foreground tab is still `unmapped`, so writes come from manual commands (`start`, `stop`, `switch`, `add`) and
  from windows confirmed in `track review`, not from tab activity.

The observation steps below still apply; with writing on, step 10 expects only the requests those commands made.

## Known limits (read first)

- On a real Mac the foreground tab is reported as `unmapped`: no documented way maps a shell's tty to a Ghostty tab
  (see "Ghostty tty mapping" below). Until that is solved every action is a zero-hour candidate, so the indicator will
  stay `stopped` and `track status` will list candidates. The pilot can prove the plumbing (hooks, state, indicator,
  notices) but not the hours. Do not read "0 hours" as a bug.
- An agent prompt hook (Claude Code, Codex) is not independent evidence of a human; a looped or scheduled prompt in
  the selected tab can keep an interval open until the idle limit.
- `track setup --hooks --apply` and Stow have not been run on the real HOME. Nothing has been exercised against the
  real Toggl. The 6h30 of 10h figure is a simulator fixture; the real figure needs `track allowance`, which reads
  the provider (GET only).

## Prerequisites (you do these)

1. Token in the Keychain, under the service and account named in the map (the CLI never prints it). Check it exists
   without showing it: `security find-generic-password -s track-api-token -a default >/dev/null && echo present`
2. Private map `~/.config/track/config.json`, copied from `docs/track.config.example.json`, with the real client and
   project IDs, the three roots (Pradera, BirchCo, Oakteam/Summerfield) and **without** `"writing": true`. Confirm:
   `jq '.writing' ~/.config/track/config.json` prints `false` or `null`.
   To use a Toggl-compatible server (OpenTickly, formerly OpenToggl) instead of Toggl, add
   `"api_base": "https://<your-instance>/api/v9"` to the map: `https` only (plain `http` only on loopback), with that
   server's own token in the Keychain and its own workspace, client and project IDs. Without the key, Toggl is used.
3. `track setup` (preview of links by ID), then `track setup --hooks` (preview) and only after reading it
   `track setup --hooks --apply` (makes private `*.track-backup-<time>` copies of `~/.claude/settings.json` and
   `~/.codex/hooks.json`). Link the packages the way `bootstrap.sh` does (from the repository root, so `--dir` is
   the repository and `--target` is `$HOME`, never the parent of the current directory): `REPO_DIR=$(git rev-parse --show-toplevel)`,
   then `stow --simulate --verbose=2 --no-folding --dir="$REPO_DIR" --target="$HOME" track` and
   `stow --simulate --verbose=2 --dir="$REPO_DIR" --target="$HOME" zsh`, and only after reading both, the same two
   commands with `--verbose=1` and without `--simulate`. Open new tabs afterwards so `~/.track-hooks.zsh` loads.

## Steps

Run each in a real Ghostty tab inside the stated root. After every step run `track status` and
`track indicator`; the indicator line is also the right prompt (refreshed at most every 5 s).

| # | Do | Command | Observe |
|---|----|---------|---------|
| 1 | Two tabs, one in Pradera and one in BirchCo, then Oakteam/Summerfield | `cd ~/projects/pradera && ls` | `track status` shows the client, `foreground unmapped`, one candidate per action |
| 2 | Alternate work between the tabs | a command in tab A, then B, then A | candidates grow; no interval opens while the foreground is `unmapped` |
| 3 | Enter and leave a FocusBreaks focus session | start and finish a focus block in FocusBreaks | `track status` shows `focusbreaks: working` and then the phase change; candidates say `during focus hold` while paused |
| 4 | Pause and resume with FocusBreaks | pause, wait, resume, run a command | `track review` lists a window only if the pause or a lost revision left one; resume alone adds no time |
| 5 | Repeat 3 and 4 with FocusBreaks closed | quit FocusBreaks, run a command | `track status` shows `focusbreaks: unavailable (app closed)`; the tab keeps working |
| 6 | Lose the network | turn Wi-Fi off, run `track status`, `track allowance` | `timer: unavailable`, allowance exits 2 with `CONSULTA INCOMPLETA`; the indicator and prompt do not slow down |
| 7 | Sleep and wake | close the lid for more than 10 minutes, open, run a command | `track review` shows a window only if an interval was open; nothing is sent |
| 8 | Pradera balance | `track allowance --client Pradera` once, then `track indicator` inside the Pradera root with an open interval | after the allowance run, `... \| <done> of <contracted> (cache <age>)` appears; before it, no figure |
| 9 | A repeated pending item | create one with step 2 (A to B to A), then run `track status` and `track review` again | exactly one macOS notice, `track: 1 item(s) to review (track review)` |
| 10 | Zero mutations | `track status` after all steps | the request log of the pilot has only GETs; `mode: observation` |

## Which tabs, panes and permissions give enough evidence (fill in)

| Surface | Signal available | Identifies the selected tab or pane without reading content? | Permission needed | Enough evidence? (yes / no / candidate only) | Notes |
|---------|------------------|--------------------------------------------------------------|-------------------|-----------------------------------------------|-------|
| Ghostty tab | | | Automation (osascript) | | |
| Ghostty pane (split) | | | Automation | | |
| Orca pane | | | Accessibility or none | | |
| Claude Code prompt in a tab | prompt hook | no (not independent of a human) | none | | |
| Codex prompt in a tab | prompt hook | no | none | | |

To fill the Ghostty rows, run your own AppleScript against the running Ghostty (this document ran none) and compare
`id` and `working directory` of the focused terminal with the tab you typed in. Record any macOS permission prompt.

## Ghostty tty mapping (investigated read-only)

Checked https://ghostty.org/docs/features/applescript and https://ghostty.org/docs/features/shell-integration:

- AppleScript dictionary: application, window (id, name, selected tab), tab (id, name, index, selected, focused
  terminal) and terminal (id, name, working directory). No property exposes a tty or a process id.
- Environment: the only documented variable Ghostty sets is `GHOSTTY_RESOURCES_DIR`, an installation path that does
  not identify a surface. No surface, window or tab id is documented for the shell.

So there is no documented way to tell which terminal a shell is in, and `foreground()` stays `unmapped` on a real Mac
(nothing was implemented). The only candidate is matching the focused terminal's `working directory` to a shell's
directory, which is ambiguous with two tabs in one root and was not built. Running `env` in a Ghostty tab may reveal
undocumented variables: record them in the table above before relying on them.

## Rollback

1. `track auto disable` (stops new automatic starts; manual entries and pending items are kept).
2. Undo the hooks `track setup --hooks --apply` added. Do not copy a backup over the live file blindly: that erases
   anything added since. For each of `~/.claude/settings.json` and `~/.codex/hooks.json`, run
   `diff <file>.track-backup-<time> <file>` (`<time>` is the stamp in the backup name). If only track's entry differs,
   copy the backup over the file. Otherwise keep a copy of the current file (`cp <file> <file>.pre-undo`) and remove
   only track's entries, which are the hooks (in every event: `UserPromptSubmit`, `PostToolUse`, `Stop` and
   `SessionStart`) whose command starts with `PREFIX`, `CONTEXT` or `PENDING` below (`HOOK_PREFIX`, `CONTEXT_PREFIX` and
   `PENDING_PREFIX` in `track/.local/bin/track`):
   `jq --arg p "$PREFIX" --arg c "$CONTEXT" --arg d "$PENDING" '.hooks |= with_entries(.value |= (map(.hooks |= map(select(.command | (startswith($p) or startswith($c) or startswith($d)) | not))) | map(select(.hooks | length > 0))))' <file> > <file>.new && mv <file>.new <file>`
   with `PREFIX='"$HOME/.local/bin/track" signal --source '`, `CONTEXT='"$HOME/.local/bin/track" context --source '` and
   `PENDING='"$HOME/.local/bin/track" context --pending --source '` (literal text, single quotes). An event left empty by this stays as `[]`, which both clients accept.
3. Remove the `~/.track-hooks.zsh` link (`stow -D zsh` unlinks the whole package; unlink only that file if you want to
   keep the others) and open new tabs.
4. Remove the idle clock too (see "Idle stop and restart" below): `launchctl bootout` and the Stow unlink.
5. Leave `"writing"` false. State stays in `~/.agents/state/track/`; it is untracked and safe to keep.

## Idle stop and restart (ticket 11)

A timer started by `track start` stops itself after `idle_seconds` (default 600) without activity in its project's
root, and restarts on the next activity there. Rules, all local until there is something to send:

- Activity is any prompt, command, tool use or end of an agent turn whose working directory resolves to the timer's
  project. An agent working without a prompt counts. Activity in another root, or outside every root, does not.
- The stop ends the entry at the last activity (an explicit-end update of the entry track created; nothing else is
  touched), and a macOS notice shows that time. A timer that track did not start (phone, web) is never stopped or
  restarted; ticket 10's manual block still applies.
- The next activity in the same project after an idle stop starts a new timer at that activity and says so. After
  `track stop`, `track pause` or `track switch` nothing restarts by itself.
- With `"writing": false`, `track tick` only prints a preview and makes no request. During a quota wait it makes no
  request; the stop waits for the first tick after the reset and still ends at the last activity.
- Hooks (`track setup --hooks`): Claude Code `PostToolUse` and `Stop` record activity; `SessionStart` prints one line
  (project and start) into the session when the timer track started runs in the directory's project, read from
  `~/.agents/state/track/` with no network, and nothing otherwise. Codex gets the same `SessionStart` line (its repository
  hooks file shows that event); `PostToolUse` and `Stop` are not added for Codex because that file does not show them.
  None of these opens an interval: they only keep the timer alive.
- A signal that ends a silence longer than `idle_seconds` (the Mac slept, a tick was lost) never extends the timer over
  the silence: the next tick stops at the old last activity and restarts at that signal. A restart more than
  `idle_seconds` after its activity (a quota wait, a failure) is dropped with a notice; use `track start`. A manual timer
  or `track resume` also drops the chance of an automatic restart. A timer from before this feature is never ended
  before the first tick that saw it.
- A failing tick (provider down, a refused update) starts the sync cooldown (`sync_cooldown_seconds`): one attempt per
  cooldown, not one per minute. The agent's output goes to `/dev/null`, so `track status` shows `tick: last run HH:MM`,
  the last error, and a WARNING when a timer runs and the last run is over 5 minutes old (the clock is not loaded).
- `track auto disable` does not stop the tick: it governs publishing of closed intervals, not this timer.
- A prompt opens a timer: with no timer of track's own, a `UserPromptSubmit` signal inside a mapped root asks the next
  tick for one in the resolved project, started at the prompt's instant. It no longer needs an earlier idle stop, so the
  prompt after `track stop` or `track switch` opens a timer again; `track pause` holds until `track resume`. Only a
  prompt asks: `PostToolUse` and `Stop` keep a timer alive and never open one. The tick reads the running timer first,
  so nothing opens over a timer track did not start, an on-site visit or a manual block (the ignored prompt is told
  once), and a prompt in another root never switches the running timer. `"auto_start": false` in the map turns it off;
  observation mode asks for nothing. A start more than `idle_seconds` late is dropped with a notice.
  A timer of track's own that was ended in Toggl is noticed while work goes on: the tick reads the running timer once
  per `verify_seconds` (default 600) of activity, forgets a timer that is gone (one line in the log) and the next
  prompt opens a new one. Idle minutes cost no read and the idle stop is unchanged.
- Minimum length: an idle stop ends the entry at the last activity, but never under `min_seconds` (default 900) after
  its start. The value is held to `idle_seconds` (`track status` says so), which keeps the padded end before the tick
  that writes it and before any later block. `track stop`, `pause` and `switch` end at their own instant, unpadded, and
  a timer ended in Toggl or cut by a phone timer is left as it is. `"min_seconds": 0` turns it off.
- Log: every decision of the tick other than "nothing to do" is one line in `~/.agents/state/track/tick.log` (idle stop,
  start or restart, a dropped one and why, a failed request and its type, a foreign timer, a prompt ignored under a
  block). The file is private (0600), holds no token and no request body, and is cut to its newer half past 64 KiB.
  Read it with `tail ~/.agents/state/track/tick.log`.

### Install

Run these yourself, in order, from the repository root. Nothing loads until the last command.

```sh
REPO_DIR=$(git rev-parse --show-toplevel)
track setup --hooks
track setup --hooks --apply
stow --simulate --verbose=2 --no-folding --dir="$REPO_DIR" --target="$HOME" track
stow --verbose=1 --no-folding --dir="$REPO_DIR" --target="$HOME" track
plutil -lint ~/Library/LaunchAgents/dev.dotfiles.track-tick.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.dotfiles.track-tick.plist
launchctl print gui/$(id -u)/dev.dotfiles.track-tick | head -20
```

`track setup --hooks` is a preview with the exact entries; `--apply` backs each file up first. Open new Claude Code
sessions afterwards. If `launchctl bootstrap` refuses the symlinked plist, copy it instead (`cp` into
`~/Library/LaunchAgents/`) and undo with the same `bootout` plus removing that copy.

### Undo

```sh
launchctl bootout gui/$(id -u)/dev.dotfiles.track-tick
stow -D --no-folding --dir="$REPO_DIR" --target="$HOME" track
```

The second command unlinks the whole `track` package, including the CLI; to keep the CLI, delete only the link
`~/Library/LaunchAgents/dev.dotfiles.track-tick.plist`. Then remove the hooks as in "Rollback" step 2. A timer that
the clock stopped is an ordinary entry; nothing has to be repaired.

## Description of each block (ticket 24)

Every entry of track's own leaves with the map's `description`. The agent can propose a better one at the end of a block
and the person confirms it; nothing is sent before that.

- `track describe --propose "<text>"`: validates and keeps the proposal locally (zero requests) for the running timer,
  else the newest block of track's own that ended without a confirmed description (`--id N` picks another).
- `track describe --confirm [--text "<edited text>"]`: the person's act. While the timer runs it only records the
  confirmation, and the text rides the same update that ends the timer (`track stop`, `pause`, `switch` or the idle
  stop): no extra request. After the end it costs a read of the entry and one update built from what the read
  returned, changing only the description (start, end, project, tags, billable kept). With `"writing": false`, a
  quota wait or a manual block it only records locally; the tick sends it at the first permitted minute, two blocks
  per tick at most. The read comes first every time, so a lost answer is settled by it and nothing is sent twice.
  A refused update (400) or an entry that is gone (404) marks the block failed: `track status` shows it and it is never
  sent again; it never holds the idle stop or restart. A rejected credential is an error, not a failed block.
  `--confirm` needs `--id N` when more than one block has a proposal, and refuses a `--text` it cannot apply.
  `track describe --skip [--id N]` dismisses a block: nobody asks for it again.
- `track confirm` walks the waiting blocks in a terminal, oldest first, the running timer last: Enter
  confirms the proposal, a typed line replaces it, `e` opens it in `$VISUAL`/`$EDITOR` to edit, `s` skips the block,
  `q` stops. No `--id` is needed. It refuses to run without a terminal, so an agent's shell cannot confirm through it,
  and it takes the state lock per answer, never while waiting for one.
- The text is checked by the command itself, not by a prompt: at most 120 characters, one line, and refused when it
  looks like an AWS access key, an ARN, a 12-digit account number, an e-mail address, a URL with credentials, a
  `token=`/`password=`/`chave:` assignment, a known token shape or any 32-character unbroken string. The refusal names
  the reason, never the text.
- Only blocks of track's own can be described: the ids are kept in `state.json` (`blocks`, the newest 20). An entry the
  sync published, a timer from the phone or the web, or any other id is refused with zero requests.
- `track status` lists blocks that ended without a confirmed description (`description:` lines). `track context` (the
  session start) and the new `UserPromptSubmit` entry (`track context --pending --source <client>`, whose output reaches
  the model) ask the agent to propose one, once per block: a block with a proposal is not asked for again, and the prompt hook asks only once per block (the session
  start asks again).
- Activation: the new hook entry is installed by `track setup --hooks` (preview) and `track setup --hooks --apply`
  (backup first, a repeat adds nothing). Undo it with the rollback above. Until then only the session-start line and
  `track status` show the pending blocks.
- The update that rides a stop (manual or idle) carries the entry as it is when the timer stops, which is the same
  update that ends it.
