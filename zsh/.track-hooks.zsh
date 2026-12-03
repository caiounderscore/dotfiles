# Reports interactive work to `track signal`: a command submitted at the prompt, and the shell exiting.
# Metadata only: the command line is never read or forwarded. The signal runs detached and silent, the CLI
# bounds its own waits, and nothing here can fail or delay the prompt. Without the binary this file defines nothing.
[[ -o interactive ]] || return 0
(( $+commands[track] )) || return 0
autoload -Uz add-zsh-hook

# The tab identity agents started from this shell inherit, so their prompts match the same tab.
export TRACK_TAB="${TTY:-}"

_track_signal() {
  { command track signal --source zsh --kind "$1" >/dev/null 2>&1 &! } 2>/dev/null
  return 0
}
_track_preexec() { _track_signal command; }
_track_zshexit() { _track_signal exit; }

add-zsh-hook preexec _track_preexec
add-zsh-hook zshexit _track_zshexit
