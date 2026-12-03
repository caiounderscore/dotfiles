# If you come from bash you might have to change your $PATH.
# export PATH=$HOME/bin:$HOME/.local/bin:/usr/local/bin:$PATH

# macOS terminal shells default to 256 file descriptors, which is too low for
# tools that discover the shared personal and plugin skill inventories.
ulimit -n 4096 2>/dev/null || true

# Path to your Oh My Zsh installation.
export ZSH="$HOME/.oh-my-zsh"

# Set name of the theme to load --- if set to "random", it will
# load a random theme each time Oh My Zsh is loaded, in which case,
# to know which specific one was loaded, run: echo $RANDOM_THEME
# See https://github.com/ohmyzsh/ohmyzsh/wiki/Themes
ZSH_THEME="robbyrussell"

# Set list of themes to pick from when loading at random
# Setting this variable when ZSH_THEME=random will cause zsh to load
# a theme from this variable instead of looking in $ZSH/themes/
# If set to an empty array, this variable will have no effect.
# ZSH_THEME_RANDOM_CANDIDATES=( "robbyrussell" "agnoster" )

# Uncomment the following line to use case-sensitive completion.
# CASE_SENSITIVE="true"

# Uncomment the following line to use hyphen-insensitive completion.
# Case-sensitive completion must be off. _ and - will be interchangeable.
# HYPHEN_INSENSITIVE="true"

# Uncomment one of the following lines to change the auto-update behavior
# zstyle ':omz:update' mode disabled  # disable automatic updates
# zstyle ':omz:update' mode auto      # update automatically without asking
# zstyle ':omz:update' mode reminder  # just remind me to update when it's time

# Uncomment the following line to change how often to auto-update (in days).
# zstyle ':omz:update' frequency 13

# Uncomment the following line if pasting URLs and other text is messed up.
# DISABLE_MAGIC_FUNCTIONS="true"

# Uncomment the following line to disable colors in ls.
# DISABLE_LS_COLORS="true"

# Uncomment the following line to disable auto-setting terminal title.
# DISABLE_AUTO_TITLE="true"

# Uncomment the following line to enable command auto-correction.
# ENABLE_CORRECTION="true"

# Uncomment the following line to display red dots whilst waiting for completion.
# You can also set it to another string to have that shown instead of the default red dots.
# e.g. COMPLETION_WAITING_DOTS="%F{yellow}waiting...%f"
# Caution: this setting can cause issues with multiline prompts in zsh < 5.7.1 (see #5765)
# COMPLETION_WAITING_DOTS="true"

# Uncomment the following line if you want to disable marking untracked files
# under VCS as dirty. This makes repository status check for large repositories
# much, much faster.
# DISABLE_UNTRACKED_FILES_DIRTY="true"

# Uncomment the following line if you want to change the command execution time
# stamp shown in the history command output.
# You can set one of the optional three formats:
# "mm/dd/yyyy"|"dd.mm.yyyy"|"yyyy-mm-dd"
# or set a custom format using the strftime function format specifications,
# see 'man strftime' for details.
# HIST_STAMPS="mm/dd/yyyy"

# Would you like to use another custom folder than $ZSH/custom?
# ZSH_CUSTOM=/path/to/new-custom-folder

# Which plugins would you like to load?
# Standard plugins can be found in $ZSH/plugins/
# Custom plugins may be added to $ZSH_CUSTOM/plugins/
# Example format: plugins=(rails git textmate ruby lighthouse)
# Add wisely, as too many plugins slow down shell startup.
plugins=(
    git
    zsh-autosuggestions
)
source $ZSH/oh-my-zsh.sh

# Every color below is an explicit 256-color (8-bit) code (%F{n}) rather than
# a basic color name (red/green/blue/...). Basic names are remapped by the
# terminal theme (e.g. Dracula turns "blue" into a pale lavender, and "white"
# into the same color as the default foreground) so they can look wrong or
# invisible depending on theme. 256-color codes 16-255 aren't remapped by
# themes, so they render identically everywhere.
#   82  = green (success)      196 = red (failure/error)
#   51  = cyan (path)          33  = blue (git parens)
#   220 = yellow (dirty/slow)  213 = pink (time)
#   68  = steel blue (kube context)

# Two-line prompt. Line 1: cyan current dir + git info (context). Line 2: the
# ➜ arrow, green on success / red on the previous command's failure.
PROMPT='%F{51}%c%f $(git_prompt_info)'
PROMPT+=$'\n'
PROMPT+='%(?:%B%F{82}%1{➜%} %b%f:%B%F{196}%1{➜%} %b%f)'

# Drop the "git:" label from the prompt's branch segment, e.g. "(main)" instead of "git:(main)"
ZSH_THEME_GIT_PROMPT_PREFIX="%B%F{33}%b(%F{196}"
ZSH_THEME_GIT_PROMPT_SUFFIX="%f "
ZSH_THEME_GIT_PROMPT_DIRTY="%F{33}) %F{220}%1{✗%}%f"
ZSH_THEME_GIT_PROMPT_CLEAN="%F{33})%f"

# Right prompt (attaches to line 1): battery level (warns below 50%); Internet
# latency (green below 50ms, yellow below 150ms, red otherwise); current
# kubectl context (e.g. "k:colima", so you always know which cluster kubectl/`k`
# is pointed at); last command's exit code in red (with a short description),
# only when it failed (the ➜ on line 2 already turns red on success/failure);
# current time in pink; slow-command timer if >15s.
RPROMPT='${_battery_display}${_network_display}${_kube_context_display}${_cmd_time_display}${_exit_status_display}%F{213}%*%f'

# _exit_status_capture renders the whole red segment itself, e.g.
# "✗ 127 (command not found)", instead of relying on the raw %?/%(?..)
# prompt escapes -- it must run BEFORE any other precmd hook (prepended,
# like oh-my-zsh's own git async hook does), since reading $? is only
# reliable as the very first thing precmd does; later hooks' internal
# commands can silently change it before the prompt is drawn.
typeset -gA _exit_code_desc=(
  1   "general error"
  2   "misuse of shell builtin"
  126 "not executable / permission denied"
  127 "command not found"
  128 "invalid exit argument"
  130 "interrupted (ctrl-c)"
  131 "quit"
  137 "killed"
  139 "segmentation fault"
  143 "terminated"
)
_exit_status_display=""

_exit_status_capture() {
  local ec=$?
  if (( ec == 0 )); then
    _exit_status_display=""
  else
    local desc="${_exit_code_desc[$ec]:-}"
    [[ -z "$desc" ]] && (( ec > 128 )) && desc="signal $(( ec - 128 ))"
    _exit_status_display="%F{196}✗ ${ec}${desc:+ ($desc)} %f"
  fi
}
(( ${precmd_functions[(Ie)_exit_status_capture]} )) || precmd_functions=(_exit_status_capture $precmd_functions)

# Highlight commands that take longer than 15s to run, in the right prompt.
zmodload zsh/datetime
_cmd_timer_start=0
_cmd_time_display=""

_cmd_timer_preexec() {
  _cmd_timer_start=$EPOCHSECONDS
}

_cmd_timer_precmd() {
  local elapsed=0
  (( _cmd_timer_start > 0 )) && elapsed=$(( EPOCHSECONDS - _cmd_timer_start ))
  _cmd_timer_start=0
  if (( elapsed > 15 )); then
    _cmd_time_display="%F{220}⏱️  ${elapsed}s%f "
  else
    _cmd_time_display=""
  fi
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec _cmd_timer_preexec
add-zsh-hook precmd _cmd_timer_precmd

# Current kubectl context in the right prompt. Reads current-context directly
# out of the kubeconfig file (skips shelling out to `kubectl`, which adds
# ~100ms+ per prompt) and only re-parses it when the file's mtime changes.
_kube_context_display=""
_kube_config_mtime=0

_kube_context_update() {
  local kubeconfig="${KUBECONFIG:-$HOME/.kube/config}"
  [[ -f "$kubeconfig" ]] || { _kube_context_display=""; return }
  local mtime
  mtime=$(stat -f %m "$kubeconfig" 2>/dev/null)
  [[ "$mtime" == "$_kube_config_mtime" ]] && return
  _kube_config_mtime="$mtime"
  local ctx
  ctx=$(awk -F': ' '/^current-context:/{print $2; exit}' "$kubeconfig")
  if [[ -n "$ctx" ]]; then
    _kube_context_display="%F{68}k:${ctx}%f "
  else
    _kube_context_display=""
  fi
}
add-zsh-hook precmd _kube_context_update

# Battery level in the right prompt (macOS). Reads `pmset -g batt` each prompt.
# Emoji + color per state: ⚡ green when charging/on AC, 🔋 green when healthy,
# 🪫 yellow as a warning below 50%, 🚨 red when critical below 20%. Hidden
# entirely on machines with no battery (e.g. a desktop or missing pmset).
_battery_display=""

_battery_update() {
  local raw pct icon color
  raw=$(pmset -g batt 2>/dev/null)
  if [[ "$raw" =~ '([0-9]+)%' ]]; then
    pct=$match[1]
  else
    _battery_display=""
    return
  fi

  if [[ "$raw" != *"discharging"* ]]; then
    icon="⚡"; color=82        # charging / plugged in (note: "discharging"
                              # contains "charging", so match its absence)
  elif (( pct < 20 )); then
    icon="🚨"; color=196       # critical
  elif (( pct < 50 )); then
    icon="🪫"; color=220       # warning
  else
    icon="🔋"; color=82        # healthy
  fi

  _battery_display="%F{${color}}${icon} ${pct}%%%f "
}
add-zsh-hook precmd _battery_update

# Internet latency in the right prompt (macOS), refreshed asynchronously at
# most once every 30 seconds per shell. `preexec` starts the probe so its work
# normally overlaps the command; `precmd` only reads a tiny cache file. The
# first prompt may be blank until the background probe finishes.
#
# The probe checks the route with `scutil`, then sends one ICMP packet to
# 1.1.1.1. Ping waits at most ~300ms: `-W 250` is the reply timeout and
# `-i 0.05` avoids macOS ping's additional one-second interval. ICMP may be
# filtered even when HTTPS works, so distinguish that timeout from a definite
# offline state. Hidden when the required macOS commands are unavailable.
_network_display=""
_network_probe_interval=30
_network_last_probe_at=0
_network_cache_checked_at=0
_network_cache_file="${TMPDIR:-/tmp}/zsh-network-${UID}.cache"

_network_probe() {
  local reachability raw latency state value tmp
  local -i latency_ms

  reachability=$(LC_ALL=C scutil -r 1.1.1.1 2>/dev/null)
  if [[ "$reachability" == "Not Reachable" ]]; then
    state="offline"
    value=""
  else
    raw=$(LC_ALL=C ping -n -q -c 1 -i 0.05 -W 250 1.1.1.1 2>/dev/null)
    if [[ "$raw" =~ '= [0-9.]+/([0-9.]+)/' ]]; then
      latency=$match[1]
      (( latency_ms = latency + 0.5 ))
      state="latency"
      value=$latency_ms
    else
      state="timeout"
      value=""
    fi
  fi

  tmp=$(mktemp "${_network_cache_file}.XXXXXX") || return
  print -r -- "${EPOCHSECONDS}"$'\t'"${state}"$'\t'"${value}" >| "$tmp" || return
  command mv -f -- "$tmp" "$_network_cache_file"
}

_network_probe_start() {
  setopt local_options no_bg_nice
  local -i now=$EPOCHSECONDS newest=$_network_last_probe_at
  (( _network_cache_checked_at > newest )) && newest=$_network_cache_checked_at

  if (( ! $+commands[scutil] || ! $+commands[ping] ||
        (newest <= now && now - newest < _network_probe_interval) )); then
    return
  fi

  _network_last_probe_at=$now
  (_network_probe) </dev/null >/dev/null 2>&1 &!
}

_network_update() {
  local checked_at state value color
  local -i now=$EPOCHSECONDS age

  if [[ -r "$_network_cache_file" ]] &&
      IFS=$'\t' read -r checked_at state value < "$_network_cache_file" &&
      [[ "$checked_at" == <-> ]] && (( checked_at <= now )); then
    age=$(( now - checked_at ))
    _network_cache_checked_at=$checked_at
  else
    age=$(( _network_probe_interval * 2 + 1 ))
    _network_cache_checked_at=0
  fi

  if (( age > _network_probe_interval * 2 )); then
    _network_display=""
  elif [[ "$state" == "latency" && "$value" == <-> ]]; then
    if (( value < 50 )); then
      color=82
    elif (( value < 150 )); then
      color=220
    else
      color=196
    fi
    _network_display="%F{${color}}📡 ${value}ms%f "
  elif [[ "$state" == "offline" ]]; then
    _network_display="%F{196}📡 offline%f "
  elif [[ "$state" == "timeout" ]]; then
    _network_display="%F{196}📡 timeout%f "
  else
    _network_display=""
  fi

  _network_probe_start
}
add-zsh-hook preexec _network_probe_start
add-zsh-hook precmd _network_update

# User configuration

# export MANPATH="/usr/local/man:$MANPATH"

# You may need to manually set your language environment
# export LANG=en_US.UTF-8

# Preferred editor for local and remote sessions
# if [[ -n $SSH_CONNECTION ]]; then
#   export EDITOR='vim'
# else
#   export EDITOR='nvim'
# fi

# Compilation flags
# export ARCHFLAGS="-arch $(uname -m)"

# Set personal aliases, overriding those provided by Oh My Zsh libs,
# plugins, and themes. Aliases can be placed here, though Oh My Zsh
# users are encouraged to define aliases within a top-level file in
# the $ZSH_CUSTOM folder, with .zsh extension. Examples:
# - $ZSH_CUSTOM/aliases.zsh
# - $ZSH_CUSTOM/macos.zsh
# For a full list of active aliases, run `alias`.
#
# Example aliases
# alias zshconfig="mate ~/.zshrc"
# alias ohmyzsh="mate ~/.oh-my-zsh"
[ -f "$HOME/.exports" ] && source "$HOME/.exports"

# Sourcing nvm.sh eagerly adds ~800ms to every shell startup, so put the default
# Node on PATH directly and load nvm itself only on first use. Keep this free of
# helper functions: agent shell snapshots drop functions whose names start with "_".
if [ -d "$NVM_DIR/versions/node" ]; then
  nvm_default="$(cat "$NVM_DIR/alias/default" 2>/dev/null)"
  # An alias such as "22.21" picks the newest matching install; "lts/*" or none picks the newest.
  nvm_default="$(ls -d "$NVM_DIR/versions/node/v${nvm_default#v}"* 2>/dev/null | sort -V | tail -1)"
  [ -n "$nvm_default" ] || nvm_default="$(ls -d "$NVM_DIR"/versions/node/v* 2>/dev/null | sort -V | tail -1)"
  [ -n "$nvm_default" ] && export PATH="$nvm_default/bin:$PATH"
  unset nvm_default
fi
nvm() {
  unset -f nvm
  mkdir -p "$NVM_DIR"
  # nvm.sh lives in $NVM_DIR with the official installer, but under the Homebrew
  # prefix when installed via `brew install nvm` (which is what the Brewfile
  # does). Source whichever exists — covers Apple Silicon and Intel brew paths.
  local d
  for d in "$NVM_DIR" /opt/homebrew/opt/nvm /usr/local/opt/nvm; do
    [ -s "$d/nvm.sh" ] && { \. "$d/nvm.sh"; break; }
  done
  for d in "$NVM_DIR/bash_completion" /opt/homebrew/opt/nvm/etc/bash_completion.d/nvm /usr/local/opt/nvm/etc/bash_completion.d/nvm; do
    [ -s "$d" ] && { \. "$d"; break; }
  done
  nvm "$@"
}

[ -f "$HOME/.aliases" ] && source "$HOME/.aliases"
[ -f "$HOME/.task-workspace.zsh" ] && source "$HOME/.task-workspace.zsh"
[ -f "$HOME/.track-hooks.zsh" ] && source "$HOME/.track-hooks.zsh"

# Per-machine overrides (proxy, corp PATH, work KUBECONFIG, etc.). Untracked —
# sourced last so it wins. See .zshrc.local.example.
[ -f "$HOME/.zshrc.local" ] && source "$HOME/.zshrc.local"

# Agent shells (Claude Code sets CLAUDECODE) behave like bash: no aliases to collide with helper functions,
# an unmatched glob passes through literally, and `==` inside [ ] is not `=cmd` expansion.
if [ -n "${CLAUDECODE-}" ]; then
  unalias -m '*'
  setopt no_nomatch no_equals
fi

# Keep $? clean for the first prompt: without this, a missing .zshrc.local
# (or any earlier failed check) leaves a stale nonzero status that
# _exit_status_capture misreports as a real command failure.
true
