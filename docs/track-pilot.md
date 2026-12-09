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
   only track's entries, which are the `UserPromptSubmit` hooks whose command starts with the text in `PREFIX` below
   (`HOOK_PREFIX` in `track/.local/bin/track`):
   `jq --arg p "$PREFIX" '.hooks.UserPromptSubmit |= (map(.hooks |= map(select(.command | startswith($p) | not))) | map(select(.hooks | length > 0)))' <file> > <file>.new && mv <file>.new <file>`
   with `PREFIX='"$HOME/.local/bin/track" signal --source '` (literal text, single quotes).
3. Remove the `~/.track-hooks.zsh` link (`stow -D zsh` unlinks the whole package; unlink only that file if you want to
   keep the others) and open new tabs.
4. Leave `"writing"` false. State stays in `~/.agents/state/track/`; it is untracked and safe to keep.
