# Reports interactive work to `track signal`: a command submitted at the prompt, and the shell exiting.
# Metadata only: the command line is never read or forwarded. The signal runs detached and silent, the CLI
# bounds its own waits, and nothing here can fail or delay the prompt. Only the installed binary is ever called
# (never a PATH lookup); without it this file defines nothing.
[[ -o interactive ]] || return 0
[[ -x "$HOME/.local/bin/track" ]] || return 0
autoload -Uz add-zsh-hook

# The tab identity agents started from this shell inherit, so their prompts match the same tab.
export TRACK_TTY="${TTY:-}"

_track_signal() {
  { "$HOME/.local/bin/track" signal --source zsh --kind "$1" >/dev/null 2>&1 &! } 2>/dev/null
  return 0
}
_track_preexec() { _track_signal command; }
_track_zshexit() { _track_signal exit; }

add-zsh-hook preexec _track_preexec
add-zsh-hook zshexit _track_zshexit

# Right-prompt indicator: one local line from `track indicator` (state file only: no provider, no Git). Refreshed at
# most every 5 seconds and never fatal: any failure leaves the segment empty. `%` is doubled so a label cannot
# inject prompt escapes.
zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null
typeset -g _track_display="" _track_at=0
_track_precmd() {
  (( EPOCHSECONDS - _track_at >= 5 )) || return 0
  _track_at=$EPOCHSECONDS
  local line
  line="$("$HOME/.local/bin/track" indicator 2>/dev/null)" || line=""
  _track_display="${line//\%/%%}${line:+ }"
  return 0
}
add-zsh-hook precmd _track_precmd
RPROMPT='%F{245}${_track_display}%f'"$RPROMPT"
