#!/usr/bin/env bash
# Integration tests for the `track` CLI. A stdlib HTTP server on loopback plays
# Toggl and records every request; a fake `security` plays the Keychain. Git and
# the filesystem are real, under one disposable root. Nothing here touches the
# real Keychain, the real ~/.config, or api.track.toggl.com.
# shellcheck disable=SC2030,SC2031,SC2012,SC2010,SC2016
# (the concurrency test runs two commands in subshells with their own OUT and ERR)
set -Eeuo pipefail
export TRACK_TEST=1  # synthetic clock, tab, foreground and FocusBreaks directory are honored only in test mode

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
SOURCE_REPO="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
readonly SOURCE_REPO
readonly TRACK_SOURCE="$SOURCE_REPO/track/.local/bin/track"

for command_name in curl git jq python3; do
  command -v "$command_name" >/dev/null 2>&1 || {
    printf 'test-track: required command not found: %s\n' "$command_name" >&2
    exit 1
  }
done

# One run at a time: parallel runs of this suite have exhausted the machine's memory.
RUN_LOCK="${TMPDIR:-/tmp}/dotfiles-track-run-$(id -u).lock"
readonly RUN_LOCK
if ! mkdir -- "$RUN_LOCK" 2>/dev/null; then
  if kill -0 "$(cat -- "$RUN_LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    printf 'test-track: another run is in progress (pid %s); run one at a time\n' "$(cat -- "$RUN_LOCK/pid")" >&2
    exit 1
  fi
  mkdir -p -- "$RUN_LOCK"  # a stale lock left by a killed run
fi
printf '%s\n' "$$" >"$RUN_LOCK/pid"

TEST_ROOT=$(mktemp -d /tmp/dotfiles-track.XXXXXX)
readonly TEST_ROOT
TEST_ROOT_REAL=$(cd -- "$TEST_ROOT" && pwd -P)
readonly TEST_ROOT_REAL
readonly TEST_HOME="$TEST_ROOT_REAL/home"
readonly STUBS="$TEST_ROOT_REAL/bin"
readonly REQUEST_LOG="$TEST_ROOT_REAL/requests.jsonl"
readonly SECURITY_LOG="$TEST_ROOT_REAL/security.log"
readonly TOKEN_FILE="$TEST_ROOT_REAL/token"
readonly TOKEN='tok_SECRET_9f3a7c21'
readonly CONFIG_FILE="$TEST_HOME/.config/track/config.json"
readonly STATE_FILE="$TEST_HOME/.agents/state/track/state.json"
SERVER_PIDS=()

mkdir -p -- "$TEST_HOME/.config/track" "$STUBS" "$TEST_HOME/projects"
: >"$TEST_HOME/.track-test-sandbox"  # test mode refuses a HOME without this marker
printf '%s\n' "$TOKEN" >"$TOKEN_FILE"
: >"$SECURITY_LOG"

cleanup() {
  local pid
  for pid in ${SERVER_PIDS[@]+"${SERVER_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [[ "$TEST_ROOT" != /tmp/dotfiles-track.* ]]; then
    printf 'test-track: refusing unsafe cleanup path: %s\n' "$TEST_ROOT" >&2
    return
  fi
  rm -r -- "$TEST_ROOT"
  rm -f -- "$RUN_LOCK/pid" && rmdir -- "$RUN_LOCK" 2>/dev/null || true
}
trap cleanup EXIT

TEST_NUMBER=0
CURRENT_TEST=""

fail() {
  printf 'not ok %s - %s: %s\n' "$TEST_NUMBER" "$CURRENT_TEST" "$*" >&2
  [[ -z "${OUT:-}" ]] || { printf '  | stdout: %s\n  | stderr: %s\n' "$(<"$OUT")" "$(<"$ERR")" >&2; }
  exit 1
}

assert_eq() {
  [[ "$2" == "$1" ]] || fail "$3 (expected '$1', got '$2')"
}

assert_in() {
  local file="$1" needle="$2" description="$3"
  grep -qF -- "$needle" "$file" || fail "$description (missing '$needle')"
}

assert_not_in() {
  local file="$1" needle="$2" description="$3"
  if grep -qF -- "$needle" "$file"; then fail "$description (found '$needle')"; fi
}

# ---------------------------------------------------------------- stubs

# Fake Keychain: records its arguments, answers only the token lookup.
cat >"$STUBS/security" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_SECURITY_LOG"
[[ ! -f "$FAKE_LOCK_FILE" ]] || exit 36  # a locked Keychain
[[ "$1" == find-generic-password && -f "$FAKE_TOKEN_FILE" ]] || exit 44
cat "$FAKE_TOKEN_FILE"
EOF
chmod +x "$STUBS/security"
ln -s "$TRACK_SOURCE" "$STUBS/track"

# Simulated Toggl v9: records every request, never logs the control endpoints.
cat >"$TEST_ROOT_REAL/server.py" <<'EOF'
import base64, json, os, time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

TOKEN, LOG, PORTFILE, WID = os.environ["SIM_TOKEN"], os.environ["SIM_LOG"], os.environ["SIM_PORT"], 1000
CLIENTS = [dict(id=11, name="Oakteam", archived=False), dict(id=12, name="Pradera", archived=False),
           dict(id=13, name="BirchCo", archived=False), dict(id=14, name="OtherCo", archived=False),
           dict(id=15, name="OldCo", archived=True)]
PROJECTS = [dict(id=21, name="Súmmerfield", client_id=11, active=True),
            dict(id=22, name="Data Consulting", client_id=12, active=True),
            dict(id=23, name="Platform Engineering", client_id=13, active=True),
            dict(id=24, name="Súmmerfield", client_id=14, active=True),
            dict(id=25, name="Fourth", client_id=12, active=True),
            dict(id=26, name="Archived", client_id=11, active=False),
            dict(id=27, name="Twin", client_id=12, active=True),
            dict(id=28, name="Twin", client_id=12, active=True),
            dict(id=29, name="Old", client_id=15, active=True)]
FMT = "%Y-%m-%dT%H:%M:%SZ"
entries, nxt = [], [1]
st = {}

def reset():
    st.update(delay=0.0, drop=False, failpost=False, fail=None, inject=None, postlag=0.0, hide=set())
reset()

def now():
    return datetime.now(timezone.utc).strftime(FMT)

def secs(a, b):
    return int((datetime.strptime(a, FMT) - datetime.strptime(b, FMT)).total_seconds())

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body, headers=None, raw=None):
        data = raw if raw is not None else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n)) if n else None
    def control(self, path, q, body):
        if path == "/__reset": entries.clear(); nxt[0] = 1; reset()
        elif path == "/__delay": st["delay"] = float(q["s"][0])
        elif path == "/__drop": st["drop"] = True
        elif path == "/__failpost": st["failpost"] = True
        elif path == "/__postlag": st["postlag"] = float(q["s"][0])  # the entry is recorded, the answer comes late
        elif path == "/__fail":  # every request fails: code 0 drops the connection; n limits how many; reset is the 402 header
            st["fail"] = None if q["code"][0] == "off" else dict(code=int(q["code"][0]), n=int(q.get("n", ["-1"])[0]), skip=int(q.get("skip", ["0"])[0]),
                                                                 reset=q.get("reset", ["60"])[0],
                                                                 methods=set(filter(None, q.get("methods", [""])[0].split(","))))
        elif path == "/__hide": st["hide"].add(int(q["id"][0]))  # the entry exists but no read lists it yet
        elif path == "/__unhide": st["hide"].clear()
        elif path == "/__nextid": nxt[0] = int(q["n"][0])
        elif path == "/__inject": st["inject"] = body  # a manual running timer appears right after the next entries listing
        elif path == "/__manual":
            start = body.get("start") or now()
            e = dict(workspace_id=WID, project_id=body["project_id"], start=start, stop=body.get("stop"),
                     duration=secs(body["stop"], start) if body.get("stop") else -1, created_with="mobile", tags=body.get("tags", []))
            if body.get("nocw"): del e["created_with"]  # a read that omits created_with
            if not body.get("noid"): e["id"] = nxt[0]; nxt[0] += 1
            entries.append(e)
        elif path == "/__edit":  # a correction made at the provider, logged apart: the request log holds only the CLI's calls
            with open(LOG + ".person", "a") as fh: fh.write(json.dumps(body) + "\n")
            for e in entries:
                if e["id"] == body["id"]: e.update(body)
        elif path == "/__entries": return self.reply(200, entries)
        self.reply(200, {})
    def handle_any(self, method):
        u = urlparse(self.path); q = parse_qs(u.query); body = self.body()
        if u.path.startswith("/__"): return self.control(u.path, q, body)
        with open(LOG, "a") as fh:
            fh.write(json.dumps(dict(method=method, path=self.path, body=body, ts=time.time())) + "\n")
        # Never truncated: the suite asserts automation never sends a DELETE, nor a PUT other than the idle stop's
        # explicit-end update of the timer's own entry (ticket 11).
        if method == "DELETE" or (method == "PUT" and not urlparse(self.path).path.startswith(f"/api/v9/workspaces/{WID}/time_entries/")):
            with open(LOG + ".putdel", "a") as fh: fh.write(method + " " + self.path + "\n")
        f = st["fail"]
        if f and f["skip"] > 0 and (not f["methods"] or method in f["methods"]):
            f["skip"] -= 1; f = None  # let the first matching requests through
        if f and f["n"] != 0 and (not f["methods"] or method in f["methods"]):
            f["n"] -= 1
            if f["code"] == 0: self.close_connection = True; return  # the connection drops with no answer
            return self.reply(f["code"], "x", {"X-Toggl-Quota-Resets-In": f["reset"]})
        want = "Basic " + base64.b64encode((TOKEN + ":api_token").encode()).decode()
        if self.headers.get("Authorization") != want: return self.reply(403, "bad credential")
        p = u.path.removeprefix("/api/v9")
        if p == "/me/workspaces": return self.reply(200, [dict(id=WID, name="W")])
        if p == f"/workspaces/{WID}/clients": return self.reply(200, CLIENTS)
        if p == f"/workspaces/{WID}/projects": return self.reply(200, PROJECTS)
        if p == "/me/time_entries/current":
            time.sleep(st["delay"])
            return self.reply(200, next((e for e in entries if e["stop"] is None and e.get("id") not in st["hide"]), None))
        if p.startswith("/me/time_entries/") and method == "GET":  # one entry by id (current is answered above)
            return self.reply(200, next((e for e in entries if str(e.get("id")) == p.split("/")[-1]), None))
        if p == "/me" and method == "GET": return self.reply(200, dict(id=7, default_workspace_id=WID, beginning_of_week=1))
        if p == "/me/time_entries" and method == "GET":
            rows = [e for e in entries if e.get("id") not in st["hide"]]
            if "start_date" in q:  # selected by start, like the provider
                rows = [e for e in rows if q["start_date"][0] <= e["start"] <= q["end_date"][0]]
            self.reply(200, rows)
            if st["inject"]:  # between this read and the caller's next write
                i = st["inject"]; st["inject"] = None
                entries.append(dict(workspace_id=WID, project_id=i["project_id"], start=i["start"], stop=None, duration=-1,
                                    created_with="mobile", tags=[], id=nxt[0])); nxt[0] += 1
            return
        if p == f"/workspaces/{WID}/time_entries" and method == "POST":
            if st["failpost"]: st["failpost"] = False; return self.reply(429, "no")  # a 5xx is not proof of absence
            e = dict(body, id=nxt[0]); nxt[0] += 1
            e["stop"] = body.get("stop"); entries.append(e)
            time.sleep(st["postlag"])
            if st["drop"]: st["drop"] = False; return  # recorded, but the response is lost
            return self.reply(200, e)
        if p.endswith("/stop") and method == "PATCH":
            eid = int(p.split("/")[-2])
            for e in entries:
                if e["id"] == eid:
                    e["stop"] = now(); e["duration"] = secs(e["stop"], e["start"]); return self.reply(200, e)
        if method == "PUT" and p.startswith(f"/workspaces/{WID}/time_entries/"):  # an update with an explicit end
            eid = int(p.split("/")[-1])
            for e in entries:
                if e["id"] == eid:
                    e.update(body)
                    if st["drop"]: st["drop"] = False; return  # recorded, but the response is lost
                    return self.reply(200, e)
        self.reply(404, "no")
    def do_GET(self): self.handle_any("GET")
    def do_POST(self): self.handle_any("POST")
    def do_PATCH(self): self.handle_any("PATCH")
    def do_PUT(self): self.handle_any("PUT")
    def do_DELETE(self): self.handle_any("DELETE")

srv = HTTPServer(("127.0.0.1", 0), H)
open(PORTFILE, "w").write(str(srv.server_port))
srv.serve_forever()
EOF

# start_sim LOG_FILE PORT_FILE: starts a simulator and leaves its URL in SIM_STARTED_URL.
start_sim() {
  SIM_TOKEN="$TOKEN" SIM_LOG="$1" SIM_PORT="$2" python3 "$TEST_ROOT_REAL/server.py" &
  SERVER_PIDS+=("$!")
  for _ in $(seq 100); do [[ -s "$2" ]] && break; sleep 0.1; done
  [[ -s "$2" ]] || { printf 'test-track: simulator did not start\n' >&2; exit 1; }
  SIM_STARTED_URL="http://127.0.0.1:$(<"$2")"
}
start_sim "$REQUEST_LOG" "$TEST_ROOT_REAL/port"
SIM_URL="$SIM_STARTED_URL"
readonly SIM_URL
sim() { curl -fsS -X POST "$SIM_URL/$1" ${2:+-d "$2"} >/dev/null; }

# ---------------------------------------------------------------- helpers

OUT="$TEST_ROOT_REAL/out"
ERR="$TEST_ROOT_REAL/err"
RC=0

# run_in DIR args...: runs `track` in DIR with the sandboxed HOME and PATH.
run_in() {
  local dir="$1"
  shift
  RC=0
  # TRACK_NOW_T, TRACK_TAB_T and TRACK_FOREGROUND_T inject the clock, the tab and the platform's foreground metadata;
  # FocusBreaks is read from a directory that does not exist unless a test points FOCUS_DIR at the real coordinator's.
  (cd -- "$dir" && HOME="$TEST_HOME" PATH="$STUBS:$PATH" TRACK_API_BASE="${TRACK_API_BASE_OVERRIDE:-$SIM_URL/api/v9}" \
    TRACK_TEST="${TRACK_TEST_T-$TRACK_TEST}" TRACK_SECURITY="$STUBS/security" TRACK_TTY="${TRACK_TTY_T:-}" \
    TRACK_NOW="${TRACK_NOW_T:-}" TRACK_TAB="${TRACK_TAB_T:-}" TRACK_FOREGROUND="${TRACK_FOREGROUND_T:-}" \
    TRACK_FOCUSBREAKS_DIR="${FOCUS_DIR:-$TEST_ROOT_REAL/no-focusbreaks}" \
    TRACK_SPAWN_SYNC="${SPAWN_T:-0}" TRACK_CRASH_AT="${CRASH_AT_T:-}" FAKE_LOCK_FILE="$TEST_ROOT_REAL/keychain.locked" \
    FAKE_SECURITY_LOG="$SECURITY_LOG" FAKE_TOKEN_FILE="$TOKEN_FILE" track "$@") >"$OUT" 2>"$ERR" || RC=$?
}

# write_config WRITING [EXTRA_PROJECT_JSON]
write_config() {
  local writing="$1" extra="${2:-}"
  jq -n --argjson writing "$writing" --argjson extra "${extra:-null}" '
    {writing: $writing, workspace_id: 1000, description: "Consultoria de infraestrutura",
     keychain: {service: "svc-generic", account: "acct-generic"},
     projects: ([
      {root: "~/projects/pradera", client: "Pradera", project: "Data Consulting", client_id: 12, project_id: 22},
      {root: "~/projects/birchco", client: "BirchCo", project: "Platform Engineering", client_id: 13, project_id: 23},
      {root: "~/projects/oakteam/summerfield", client: "Oakteam", project: "Súmmerfield", client_id: 11, project_id: 21, tags: ["remote"]},
      {root: "~/projects/oakteam", client: "Oakteam", client_id: 11, explicit_project: true}
     ] + (if $extra then [$extra] else [] end))}' >"$CONFIG_FILE"
}

create_repository() {
  mkdir -p -- "$1"
  git -C "$1" init -q -b main
  git -C "$1" config user.name Test
  git -C "$1" config user.email test@example.invalid
  git -C "$1" commit -q --allow-empty -m initial
}

mutations() { jq -s '[.[] | select(.method != "GET")] | length' "$REQUEST_LOG"; }
sim_entries() { curl -fsS "$SIM_URL/__entries"; }
count_req() { jq -s --arg m "$1" '[.[] | select(.method == $m)] | length' "$REQUEST_LOG"; }
write_state() { mkdir -p -- "$(dirname -- "$STATE_FILE")"; chmod 700 "$(dirname -- "$STATE_FILE")"; printf '%s\n' "$1" >"$STATE_FILE"; }
reset_sim() { sim __reset; : >"$REQUEST_LOG"; rm -f "$STATE_FILE" "$REQUEST_LOG.person" "$(dirname -- "$STATE_FILE")/tick" "$(dirname -- "$STATE_FILE")/tick.log"; }

# ---------------------------------------------------------------- fixtures

readonly P="$TEST_HOME/projects"
create_repository "$P/pradera"
create_repository "$P/birchco"
create_repository "$P/oakteam/summerfield"
create_repository "$P/oakteam/summerfield-old"
create_repository "$P/oakteam/other"
mkdir -p "$P/pradera/nested/deep" "$P/oakteam/summerfield/pkg"
create_repository "$P/pradera/vendor/inner"
ln -s "$P/birchco" "$TEST_ROOT_REAL/link-to-birchco"
write_config false

# ---------------------------------------------------------------- tests

test_setup_validates_ids_and_preserves_hooks() {
  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.codex"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"x"}]}]}}\n' >"$TEST_HOME/.claude/settings.json"
  printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"y"}]}]}}\n' >"$TEST_HOME/.codex/hooks.json"
  local before
  before=$(cat "$TEST_HOME/.claude/settings.json" "$TEST_HOME/.codex/hooks.json" | shasum)

  run_in "$TEST_HOME" setup
  assert_eq 0 "$RC" "first setup exit"
  assert_in "$OUT" "Pradera / Data Consulting: client_id=12 project_id=22 -> active" "pradera link"
  assert_in "$OUT" "BirchCo / Platform Engineering: client_id=13 project_id=23 -> active" "birchco link"
  assert_in "$OUT" "Oakteam / Súmmerfield: client_id=11 project_id=21 -> active" "homonym resolves to its own client by ID"
  cp "$OUT" "$TEST_ROOT_REAL/setup1"
  run_in "$TEST_HOME" setup
  assert_eq 0 "$RC" "second setup exit"
  cmp -s "$OUT" "$TEST_ROOT_REAL/setup1" || fail "second setup preview differs"
  assert_eq "$before" "$(cat "$TEST_HOME/.claude/settings.json" "$TEST_HOME/.codex/hooks.json" | shasum)" "hooks files byte-identical"
  assert_eq 1 "$(grep -c '"Stop"' "$TEST_HOME/.claude/settings.json")" "no duplicated hook"
}

status_in() { run_in "$1" status; assert_eq 0 "$RC" "status exit"; }

test_roots_nested_symlink() {
  status_in "$P/pradera"; assert_in "$OUT" "client: Pradera" "pradera root"
  status_in "$P/birchco"; assert_in "$OUT" "client: BirchCo" "birchco root"
  status_in "$P/oakteam/summerfield/pkg"
  assert_in "$OUT" "client: Oakteam" "summerfield client"
  assert_in "$OUT" "project: Súmmerfield" "summerfield project"
  status_in "$P/pradera/nested/deep"; assert_in "$OUT" "project: Data Consulting" "nested directory"
  status_in "$P/pradera/vendor/inner"; assert_in "$OUT" "project: Data Consulting" "nested repository"
  status_in "$TEST_ROOT_REAL/link-to-birchco"; assert_in "$OUT" "client: BirchCo" "symlink resolved physically"
  status_in "$P/oakteam/other"; assert_in "$OUT" "unmapped" "generic Oakteam root needs explicit project"
  assert_not_in "$OUT" "client:" "no client for the generic root"
}

test_observation_performs_zero_mutations() {
  reset_sim
  write_config false
  local cmd
  for cmd in "start" "stop" "pause" "resume" "switch" "add --start 2026-12-03T10:00:00-03:00 --stop 2026-12-03T10:30:00-03:00"; do
    # shellcheck disable=SC2086
    run_in "$P/pradera" $cmd
    [[ $RC -eq 0 || "$cmd" == resume ]] || fail "$cmd exited $RC"
  done
  assert_eq 0 "$(mutations)" "no provider mutation in observation"
  run_in "$P/pradera" start
  assert_in "$OUT" "observation: would send POST /workspaces/1000/time_entries" "prints the request"
  assert_in "$OUT" "Consultoria de infraestrutura" "generic description"
  status_in "$P/pradera"; assert_in "$OUT" "mode: observation" "observation is the default"
}

test_failures_are_reported_and_token_never_leaks() {
  write_config true
  reset_sim
  # Token absent from stdout, stderr, state, and the process arguments while a request is in flight.
  sim "__delay?s=1.5"
  run_in "$P/pradera" start &
  local pid_wait=$!
  sleep 0.5
  # shellcheck disable=SC2009
  ps -ww -eo args | grep -F "$TOKEN" | grep -v grep && fail "token visible in process arguments"
  wait "$pid_wait" || true
  sim "__delay?s=0"
  run_in "$P/pradera" status
  run_in "$P/pradera" start
  [[ -f "$STATE_FILE" ]] || fail "state file missing after start"
  local f
  for f in "$OUT" "$ERR" "$STATE_FILE" "$SECURITY_LOG"; do assert_not_in "$f" "$TOKEN" "token leaked into $f"; done
  assert_in "$SECURITY_LOG" "find-generic-password -s svc-generic -a acct-generic -w" "keychain entry uses the generic description"

  rm "$TOKEN_FILE"
  run_in "$P/pradera" status
  assert_in "$OUT" "timer: unavailable (credential unavailable)" "credential unavailable"
  printf '%s\n' "$TOKEN" >"$TOKEN_FILE"

  TRACK_API_BASE_OVERRIDE="http://127.0.0.1:1/api/v9" run_in "$P/pradera" status
  assert_in "$OUT" "timer: unavailable (provider unreachable)" "provider unreachable"
  TRACK_API_BASE_OVERRIDE="https://example.com/api/v9" run_in "$P/pradera" start
  assert_eq 1 "$RC" "non-loopback override refused for start path"
  assert_in "$ERR" "only a loopback host" "non-loopback override refused"
  assert_not_in "$ERR" "example.com" "refusal does not echo the URL"
}

test_state_is_never_guessed_and_is_written_privately() {
  reset_sim
  write_config true
  write_state '{broken'
  run_in "$P/pradera" start
  assert_eq 1 "$RC" "corrupt state"
  assert_in "$ERR" "state.json" "message names the file"
  assert_eq 0 "$(count_req POST)" "nothing mutated with a corrupt state"
  assert_eq '{broken' "$(<"$STATE_FILE")" "corrupt state left untouched"
  rm -f -- "$STATE_FILE"
  run_in "$P/pradera" start; assert_eq 0 "$RC" "start with no state"
  assert_eq 600 "$(python3 -c 'import os, sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$STATE_FILE")" "state mode"
  assert_eq "lock state.json" "$(ls -A "$(dirname -- "$STATE_FILE")" | tr '\n' ' ' | sed 's/ $//')" "no temp files left behind"
}

# ---------------------------------------------------------------- reports

readonly MARK_COMMAND="SYNTH_COMMAND_52ab31"
readonly HOOK_FILE="$SOURCE_REPO/zsh/.track-hooks.zsh"

# tstamp TIME: a bare HH:MM:SS is 2026-12-03 in Sao Paulo (-03:00); a full ISO time passes through.
tstamp() { case "$1" in *T*) printf '%s' "$1" ;; *) printf '2026-12-03T%s-03:00' "$1" ;; esac; }
# sig TIME SOURCE KIND TAB: sends one signal; the tab is the foreground one unless FG_JSON says otherwise.
# SIG_DIR picks the working directory, SIG_STDIN a hook payload file.
sig() {
  local fg="${FG_JSON:-$(jq -nc --arg t "$4" '{status: "ok", tab: $t}')}"
  TRACK_NOW_T="$(tstamp "$1")" TRACK_TAB_T="$4" TRACK_FOREGROUND_T="$fg" \
    run_in "${SIG_DIR:-$P/pradera}" signal --source "$2" --kind "$3" <"${SIG_STDIN:-/dev/null}"
  [[ $RC -ne 0 ]] || check_invariants
}
status_at() {
  TRACK_NOW_T="$(tstamp "$1")" run_in "${SIG_DIR:-$P/pradera}" status
  [[ $RC -ne 0 ]] || check_invariants
}
state_q() { jq -cS "$1" "$STATE_FILE"; }
request_count() { wc -l <"$REQUEST_LOG" | tr -d ' '; }
no_interval() { [[ "$(jq -c '.activity.interval // null' "$STATE_FILE" 2>/dev/null || echo null)" == null ]]; }

test_zsh_hooks_never_forward_the_command_line_and_never_block() {
  local home="$TEST_ROOT_REAL/hooks-home" log="$TEST_ROOT_REAL/hook.log" started elapsed
  mkdir -p "$home/.local/bin"
  cat >"$home/.local/bin/track" <<'EOF'
#!/usr/bin/env bash
printf 'argv:%s\n' "$*" >>"$HOOK_LOG"
sleep "${HOOK_STUB_SLEEP:-0}"
EOF
  chmod +x "$home/.local/bin/track"
  : >"$log"
  started=$(date +%s)
  HOME="$home" HOOK_LOG="$log" HOOK_STUB_SLEEP=3 zsh -f -i -c \
    "source '$HOOK_FILE'; _track_preexec '$MARK_COMMAND --secret-flag'" >"$OUT" 2>"$ERR" </dev/null || fail "hook shell failed"
  elapsed=$(($(date +%s) - started))
  [[ $elapsed -le 2 ]] || fail "the hook delayed the prompt for ${elapsed}s"
  for _ in $(seq 50); do grep -q 'kind command' "$log" && grep -q 'kind exit' "$log" && break; sleep 0.1; done
  assert_in "$log" "argv:signal --source zsh --kind command" "preexec signals a command"
  assert_in "$log" "argv:signal --source zsh --kind exit" "leaving the shell signals an exit"
  assert_not_in "$log" "$MARK_COMMAND" "the command line is never forwarded"
  assert_not_in "$log" "secret-flag" "no part of the command line is forwarded"
  assert_not_in "$OUT" "$MARK_COMMAND" "nothing on stdout"
  # A missing binary costs nothing: no functions, no hooks, exit 0.
  env -i HOME="$TEST_HOME" PATH=/usr/bin:/bin zsh -f -i -c "source '$HOOK_FILE'; print -r -- \${+functions[_track_preexec]}" \
    >"$OUT" 2>"$ERR" </dev/null || fail "sourcing without track failed"
  assert_eq 0 "$(<"$OUT")" "no hook is installed without the binary"
  assert_in "$SOURCE_REPO/zsh/.zshrc" ".track-hooks.zsh" "the zsh config sources the hooks file"
}

# hook_nav TIME SUBDIR LINE: one submission in an interactive test Zsh sitting in SUBDIR, with the foreground tab the
# same as the shell's. Only the hook runs; LINE is what preexec receives and the hook must never look at. The signal
# is detached, so this waits until the stand-in binary has logged it.
hook_nav() {
  local done_before
  done_before=$(wc -l <"$HOOK_NAV_LOG" | tr -d ' ')
  HOME="$TEST_HOME" TRACK_NOW="$(tstamp "$1")" TRACK_TAB=/dev/ttys053 \
    TRACK_FOREGROUND='{"status":"ok","tab":"/dev/ttys053"}' TRACK_API_BASE="$SIM_URL/api/v9" TRACK_SECURITY="$STUBS/security" \
    TRACK_FOCUSBREAKS_DIR="$TEST_ROOT_REAL/no-focusbreaks" FAKE_SECURITY_LOG="$SECURITY_LOG" FAKE_TOKEN_FILE="$TOKEN_FILE" \
    zsh -f -i -c "source '$HOOK_FILE'; add-zsh-hook -d zshexit _track_zshexit; cd '$P/pradera/$2'; _track_preexec '$3'" \
    >"$OUT" 2>"$ERR" </dev/null || fail "hook shell failed"
  for _ in $(seq 100); do [[ "$(wc -l <"$HOOK_NAV_LOG" | tr -d ' ')" -gt "$done_before" ]] && return 0; sleep 0.1; done
  fail "the detached signal never finished"
}

test_ticket19_directory_navigation_never_counts_as_work() {
  local sentinel=SYNTH_NAV_ARG_7c41e0 args="$TEST_ROOT_REAL/hook-nav.args"
  HOOK_NAV_LOG="$TEST_ROOT_REAL/hook-nav.log"
  : >"$HOOK_NAV_LOG"
  : >"$args"
  mkdir -p "$TEST_HOME/.local/bin"
  # The stand-in for the installed binary: logs its arguments, runs the real CLI, then marks the signal as finished.
  cat >"$TEST_HOME/.local/bin/track" <<EOF
#!/usr/bin/env bash
printf 'argv:%s\n' "\$*" >>"$args"
"$TRACK_SOURCE" "\$@"
printf 'done\n' >>"$HOOK_NAV_LOG"
EOF
  chmod +x "$TEST_HOME/.local/bin/track"
  reset_sim
  sync_config true

  # Idle project: two moves between subfolders of one project at 09:00 and 09:05 confirm nothing.
  hook_nav 09:00:00 nested "cd nested $sentinel"
  hook_nav 09:05:00 nested/deep "cd deep $sentinel"
  no_interval || fail "navigation opened an interval"
  assert_eq null "$(state_q '.activity.closed // null')" "zero confirmed seconds"
  status_at 09:06:00
  assert_not_in "$OUT" "open:" "status shows no open interval"
  assert_in "$OUT" "candidates: 1 with zero confirmed hours; latest: generic shell submission" "repeats collapse into one candidate"
  assert_eq '["2026-12-03T12:05:00Z"]' "$(state_q '[.activity.candidates[].at]')" "the candidate keeps the latest moment"

  # Open interval whose last proven work was 08:59: navigation does not extend it past the idle limit.
  reset_sim
  sig 08:55:00 claude prompt /dev/ttys053
  sig 08:59:00 claude prompt /dev/ttys053
  hook_nav 09:00:00 nested "cd nested $sentinel"
  hook_nav 09:05:00 nested/deep "cd deep $sentinel"
  hook_nav 09:20:00 nested "cd nested $sentinel"
  status_at 09:30:00
  assert_eq '[["2026-12-03T11:55:00Z","2026-12-03T11:59:00Z"]]' "$(state_q '[.activity.closed[] | [.start, .end]]')" "the end stays at 08:59"

  # `cd .` and `cd sub && make` are candidates; the start stays undetermined until an independent human signal.
  reset_sim
  hook_nav 09:05:00 nested "cd . $sentinel"
  hook_nav 09:06:00 nested "cd deep && make $sentinel"
  no_interval || fail "a generic submission opened an interval"
  assert_eq '["generic shell submission"]' "$(state_q '[.activity.candidates[].reason]')" "both submissions are one collapsed candidate"
  sig 09:07:00 claude prompt /dev/ttys053
  assert_eq '"2026-12-03T12:07:00Z"' "$(state_q .activity.interval.start)" "the independent signal opens the interval at 09:07"
  status_at 09:08:00
  assert_in "$OUT" "open: Pradera / Data Consulting since 09:07:00" "status previews the start"
  assert_in "$OUT" "latest: generic shell submission" "status previews the candidate reason"

  # The hook never reads the command text: the sentinel is nowhere.
  assert_in "$args" "argv:signal --source zsh --kind command" "the hook did signal"
  assert_not_in "$args" "$sentinel" "no argument sent to track holds the sentinel"
  assert_eq 0 "$(grep -rlF -- "$sentinel" "$(dirname -- "$STATE_FILE")" | wc -l | tr -d ' ')" "no state or queue file holds it"
  assert_not_in "$OUT" "$sentinel" "diagnostics"
  assert_not_in "$ERR" "$sentinel" "diagnostics (stderr)"
  assert_eq 0 "$(grep -cE 'BUFFER|history|\$\{?[@*]|\$\{?argv|preexec\(\) \{[^}]*\$1' "$HOOK_FILE" | tr -d ' ')" "the hook source reads no text"
  rm -f "$TEST_HOME/.local/bin/track"
}

test_ticket19_generic_submissions_never_push_out_a_specific_candidate_nor_outrank_one() {
  reset_sim
  sync_config true
  FG_JSON='{"status":"unmapped"}' sig 09:00:00 claude prompt /dev/ttys053
  local i
  for i in $(seq 30); do sig "09:10:$(printf %02d "$i")" zsh command /dev/ttys053; done
  no_interval || fail "a generic submission opened an interval"
  assert_eq '["foreground unmapped","generic shell submission"]' "$(state_q '[.activity.candidates[].reason]')"     "30 submissions leave the specific candidate and one collapsed entry"
  run_in "$P/pradera" auto disable
  assert_eq 0 "$RC" "auto disable"
  sig 09:20:00 zsh command /dev/ttys053
  assert_eq '"automation disabled"' "$(state_q '.activity.candidates[-1].reason')" "the stronger reason wins over the generic one"
  no_interval || fail "a zsh submission opened an interval while automation was disabled"
}

# ---------------------------------------------------------------- hook installation

test_setup_hooks_previews_then_merges_idempotently() {
  local cl="$TEST_HOME/.claude/settings.json" cx="$TEST_HOME/.codex/hooks.json" before_cl before_cx requests entry
  reset_sim
  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.codex"
  rm -f "$TEST_HOME"/.claude/settings.json.track-backup-* "$TEST_HOME"/.codex/hooks.json.track-backup-*
  printf '{\n  "model": "m",\n  "hooks": {\n    "Stop": [{"hooks": [{"type": "command", "command": "keep-stop"}]}],\n    "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "keep-mine"}]}]\n  },\n  "theme": "dark"\n}\n' >"$cl"
  printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"keep-start"}]}]}}\n' >"$cx"
  before_cl=$(shasum <"$cl")
  before_cx=$(shasum <"$cx")
  cp "$cl" "$TEST_ROOT_REAL/cl.orig"
  requests=$(request_count)

  run_in "$TEST_HOME" setup --hooks
  assert_eq 0 "$RC" "preview exit"
  assert_in "$OUT" "would add" "the preview says what it would add"
  assert_in "$OUT" "UserPromptSubmit" "the preview names the event"
  assert_in "$OUT" "PostToolUse" "the preview names the agent-work event"
  assert_in "$OUT" "SessionStart" "the preview names the session-start event"
  assert_eq "$before_cl" "$(shasum <"$cl")" "preview leaves settings.json alone"
  assert_eq "$before_cx" "$(shasum <"$cx")" "preview leaves hooks.json alone"
  assert_eq "$requests" "$(request_count)" "setup --hooks never calls the provider"

  TRACK_NOW_T="2026-12-03T10:00:00-03:00" run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 0 "$RC" "apply exit"
  assert_eq '["model","hooks","theme"]' "$(jq -c 'keys_unsorted' "$cl")" "key order is kept"
  assert_eq '["Stop","UserPromptSubmit","PostToolUse","SessionStart"]' "$(jq -c '.hooks | keys_unsorted' "$cl")" "event order is kept, new events follow"
  assert_eq '"keep-mine"' "$(jq -c '.hooks.UserPromptSubmit[0].hooks[0].command' "$cl")" "existing hook entries stay first"
  assert_eq '"keep-stop"' "$(jq -c '.hooks.Stop[0].hooks[0].command' "$cl")" "unrelated events are untouched"
  assert_eq '"keep-start"' "$(jq -c '.hooks.SessionStart[0].hooks[0].command' "$cx")" "codex entries are kept"
  assert_eq '"\"$HOME/.local/bin/track\" signal --source claude --kind agent >/dev/null 2>&1 || true"' "$(jq -c '.hooks.PostToolUse[0].hooks[0].command' "$cl")" "tool use records activity, silently"
  assert_eq '"\"$HOME/.local/bin/track\" signal --source claude --kind agent >/dev/null 2>&1 || true"' "$(jq -c '.hooks.Stop[1].hooks[0].command' "$cl")" "the end of a turn too, after the person's own Stop hook"
  assert_eq '"keep-stop"' "$(jq -c '.hooks.Stop[0].hooks[0].command' "$cl")" "the person's Stop hook stays first"
  assert_eq '"\"$HOME/.local/bin/track\" context --source claude 2>/dev/null || true"' "$(jq -c '.hooks.SessionStart[0].hooks[0].command' "$cl")" "the session start prints its one line and never fails"
  assert_eq '"\"$HOME/.local/bin/track\" context --source codex 2>/dev/null || true"' "$(jq -c '.hooks.SessionStart[1].hooks[0].command' "$cx")" "codex gets the session-start line after its own hook"
  assert_eq 'null' "$(jq -c '.hooks.PostToolUse // null' "$cx")" "codex gets no event its hooks file does not show"
  assert_eq 'null' "$(jq -c '.hooks.Stop // null' "$cx")" "codex gets no Stop hook"
  entry='"$HOME/.local/bin/track" signal --source claude --kind prompt >/dev/null 2>&1 || true'
  assert_eq "$(jq -nc --arg c "$entry" '$c')" "$(jq -c '.hooks.UserPromptSubmit[1].hooks[0].command' "$cl")" "claude command is silent and never fails the prompt"
  assert_eq '"command"' "$(jq -c '.hooks.UserPromptSubmit[1].hooks[0].type' "$cl")" "type"
  assert_eq '"\"$HOME/.local/bin/track\" context --pending --source claude 2>/dev/null || true"' "$(jq -c '.hooks.UserPromptSubmit[2].hooks[0].command' "$cl")" "an entry of its own, apart from the silent signal, prints the pending descriptions"
  assert_eq '"\"$HOME/.local/bin/track\" context --pending --source codex 2>/dev/null || true"' "$(jq -c '.hooks.UserPromptSubmit[1].hooks[0].command' "$cx")" "and codex gets it too"
  assert_in "$OUT" "pending descriptions" "(the apply output names it)"
  assert_eq "$(jq -nc --arg c "${entry/claude/codex}" '$c')" "$(jq -c '.hooks.UserPromptSubmit[0].hooks[0].command' "$cx")" "codex command"
  assert_eq 1 "$(ls "$TEST_HOME"/.claude/settings.json.track-backup-* | wc -l | tr -d ' ')" "one backup next to settings.json"
  cmp -s "$cl".track-backup-* "$TEST_ROOT_REAL/cl.orig" || fail "the backup differs from the original"
  assert_eq 1 "$(ls "$TEST_HOME"/.codex/hooks.json.track-backup-* | wc -l | tr -d ' ')" "one backup next to hooks.json"
  assert_eq "" "$(ls -A "$TEST_HOME/.claude" | grep -v -e '^settings.json' -e '^skills$' || true)" "no temporary file is left behind"

  local after_cl after_cx
  after_cl=$(shasum <"$cl")
  after_cx=$(shasum <"$cx")
  TRACK_NOW_T="2026-12-03T10:05:00-03:00" run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 0 "$RC" "second apply exit"
  assert_in "$OUT" "already present" "second apply reports nothing to do"
  assert_eq "$after_cl" "$(shasum <"$cl")" "second apply changes nothing"
  assert_eq "$after_cx" "$(shasum <"$cx")" "second apply changes nothing (codex)"
  assert_eq 1 "$(ls "$TEST_HOME"/.claude/settings.json.track-backup-* | wc -l | tr -d ' ')" "and writes no new backup"

  printf '{broken' >"$cl"
  run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 1 "$RC" "invalid JSON is refused"
  assert_eq '{broken' "$(<"$cl")" "the broken file is left as it was"
}

test_hooks_installer_refuses_a_folded_directory() {
  reset_sim
  local cl="$TEST_HOME/.claude/settings.json" cx="$TEST_HOME/.codex/hooks.json" repo="$TEST_ROOT_REAL/folded-claude" before_cl before_cx
  mkdir -p "$repo" "$TEST_HOME/.codex"
  printf '{"hooks":{}}\n' >"$repo/settings.json"
  printf '{"hooks":{}}\n' >"$cx"
  mkdir -p "$TEST_HOME/.claude"
  mv "$TEST_HOME/.claude" "$TEST_ROOT_REAL/claude.real"
  ln -s "$repo" "$TEST_HOME/.claude"
  before_cl=$(shasum <"$repo/settings.json")
  before_cx=$(shasum <"$cx")
  run_in "$TEST_HOME" setup --hooks --apply
  rm -f "$TEST_HOME/.claude"
  mv "$TEST_ROOT_REAL/claude.real" "$TEST_HOME/.claude"
  assert_eq 1 "$RC" "a symlinked .claude directory is refused"
  assert_in "$ERR" "$TEST_HOME/.claude" "the message names the folded directory"
  assert_eq "$before_cl" "$(shasum <"$repo/settings.json")" "the file behind the link is unchanged"
  assert_eq "$before_cx" "$(shasum <"$cx")" "the other file is unchanged too"
  assert_eq "" "$(ls -A "$repo" | grep -v '^settings.json$' || true)" "no backup or temporary file is written behind the link"
}

# ---------------------------------------------------------------- review fixes (ticket 03)

# Confirmed time never overlaps other confirmed time or an uncertain window, never has end <= start, and never
# sums to more than the wall-clock span. A zero-length open interval (one action) and a zero-length window are points.
check_invariants() {
  # The simulated provider never holds two overlapping entries created by track (a running one reaches into the future).
  curl -fsS "$SIM_URL/__entries" | python3 -I -c '
import json, sys
from datetime import datetime, timezone
def t(x): return datetime.fromisoformat(x.replace("Z", "+00:00")) if x else datetime.max.replace(tzinfo=timezone.utc)
own = [(t(e["start"]), t(e.get("stop")), e["id"]) for e in json.load(sys.stdin) if e.get("created_with") == "dotfiles-track"]
for i, a in enumerate(own):
    for b in own[i + 1:]:
        assert not (a[0] < b[1] and b[0] < a[1]), ("two overlapping entries made by track", a, b)
' || fail "the provider holds two overlapping entries made by track"
  [[ -f "$STATE_FILE" ]] || return 0
  python3 -I - "$STATE_FILE" <<'PY' || fail "activity invariants broken"
import json, sys
from datetime import datetime
def t(x): return datetime.fromisoformat(x.replace("Z", "+00:00"))
act = json.load(open(sys.argv[1])).get("activity") or {}
conf = [(t(c["start"]), t(c["end"]), "closed") for c in act.get("closed", [])]
if act.get("interval"):
    conf.append((t(act["interval"]["start"]), t(act["interval"]["last"]), "open"))
unc = [(t(u["start"]), t(u["end"])) for u in act.get("uncertain", [])]
def over(a, b): return a[0] < b[1] and b[0] < a[1]
for a in conf:
    assert a[1] > a[0] or a[2] == "open", ("end <= start", a)
for i, a in enumerate(conf):
    for b in conf[i + 1:]:
        assert not over(a, b), ("confirmed overlap", a, b)
    for w in unc:
        assert w[1] >= w[0], ("negative window", w)
        assert w[1] == w[0] or not over(a, w), ("confirmed inside an uncertain window", a, w)
if conf:
    span = max(c[1] for c in conf) - min(c[0] for c in conf)
    assert sum(((c[1] - c[0]) for c in conf), type(span)()) <= span, "sum exceeds the span"
PY
}

test_review9_overrides_need_test_mode_and_the_provider_clock_is_real() {
  reset_sim
  write_config true
  local tab=/dev/ttys041 year
  year=$(date -u +%Y)
  # No test mode: the clock, the tab and the foreground override are ignored; the default Mac path confirms nothing.
  TRACK_TEST_T="" TRACK_NOW_T="2020-01-01T00:00:00Z" TRACK_TAB_T="$tab" TRACK_TTY_T="$tab" \
    TRACK_FOREGROUND_T="$(jq -nc --arg t "$tab" '{status: "ok", tab: $t}')" run_in "$P/pradera" signal --source zsh --kind command
  assert_eq 0 "$RC" "signal exit"
  no_interval || fail "an override confirmed work outside test mode"
  assert_eq '["foreground unmapped"]' "$(state_q '[.activity.candidates[].reason]')" "the real-Mac default: every action is a candidate"
  assert_eq false "$(state_q '.activity.candidates[0].at | startswith("2020")')" "the clock override is ignored"
  assert_eq null "$(state_q '.activity.closed // null')" "zero confirmed time"
  TRACK_TEST_T="" run_in "$P/pradera" status
  assert_in "$OUT" "origin uncertain" "status explains the limitation on a real Mac"

  # The provider-facing paths never use a forged clock.
  reset_sim
  cat >"$TEST_ROOT_REAL/clock.py" <<'PY'
import importlib.machinery, importlib.util, os, sys
os.environ.update(TRACK_TEST="1", TRACK_NOW="2020-01-01T00:00:00Z")
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
os.environ.pop("TRACK_API_BASE", None)
print(mod.provider_now().year, end=" ")
os.environ["TRACK_API_BASE"] = "http://127.0.0.1:1/api/v9"
print(mod.provider_now().year, end=" ")
del os.environ["TRACK_TEST"]  # no test mode: no loopback base, no synthetic clock
print(mod.provider_now().year, mod.now().year)
PY
  assert_eq "$year 2020 $year $year" "$(python3 -B -I "$TEST_ROOT_REAL/clock.py" "$TRACK_SOURCE")" "even in test mode only a loopback provider sees the synthetic clock"
}

test_review11_zsh_hooks_call_only_the_installed_binary() {
  local home="$TEST_ROOT_REAL/hookhome" onpath="$TEST_ROOT_REAL/pathbin"
  mkdir -p "$onpath"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$onpath/track"
  chmod +x "$onpath/track"
  mkdir -p "$home"
  HOME="$home" PATH="$onpath:/usr/bin:/bin" zsh -f -i -c "source '$HOOK_FILE'; print -r -- \${+functions[_track_preexec]}" \
    >"$OUT" 2>"$ERR" </dev/null || fail "sourcing failed"
  assert_eq 0 "$(<"$OUT")" "a track on PATH is not enough: only \$HOME/.local/bin/track counts"
  assert_not_in "$HOOK_FILE" "command track" "no PATH lookup in the hooks file"
}

test_review12_hook_installer_is_careful_with_files() {
  reset_sim
  local cl="$TEST_HOME/.claude/settings.json" cx="$TEST_HOME/.codex/hooks.json" victim="$TEST_ROOT_REAL/victim" before
  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.codex"
  rm -f "$TEST_HOME"/.claude/settings.json.track-backup-* "$TEST_HOME"/.codex/hooks.json.track-backup-*
  printf '{"hooks":{}}\n' >"$cl"
  printf '{broken' >"$cx"
  before=$(shasum <"$cl")
  run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 1 "$RC" "a bad Codex file stops the run"
  assert_eq "$before" "$(shasum <"$cl")" "and leaves the Claude file untouched"
  assert_eq 0 "$(ls "$TEST_HOME"/.claude/settings.json.track-backup-* 2>/dev/null | wc -l | tr -d ' ')" "with no backup either"

  printf '{"hooks":{}}\n' >"$cx"
  printf 'precious\n' >"$victim"
  ln -s "$victim" "$TEST_HOME/.claude/settings.json.track-backup-20261203T130000Z"
  TRACK_NOW_T="2026-12-03T10:00:00-03:00" run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 1 "$RC" "a planted backup link is refused"
  assert_eq precious "$(<"$victim")" "nothing was written through it"
  assert_eq "$before" "$(shasum <"$cl")" "the file is unchanged"
  rm -f "$TEST_HOME/.claude/settings.json.track-backup-20261203T130000Z"

  TRACK_NOW_T="2026-12-03T10:00:00-03:00" run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 0 "$RC" "apply"
  assert_eq 600 "$(python3 -c 'import os, sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$cl".track-backup-*)" "the backup is private"

  cat >"$TEST_ROOT_REAL/race.py" <<'PY'
import importlib.machinery, importlib.util, json, os, sys, tempfile
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
path = os.path.join(os.path.realpath(tempfile.mkdtemp()), "hooks.json")  # the installer refuses a symlinked directory (macOS /var)
open(path, "w").write('{"hooks":{}}\n')
plan = mod.plan_hooks(path, "claude")
open(path, "w").write('{"hooks":{},"changed":"meanwhile"}\n')
try:
    mod.write_hooks(plan)
except mod.Fail:
    print("refused", json.load(open(path)).get("changed"))
PY
  assert_eq "refused meanwhile" "$(python3 -B -I "$TEST_ROOT_REAL/race.py" "$TRACK_SOURCE")" "a file that changed during the edit is not replaced"
  assert_in "$TRACK_SOURCE" "re-serialized" "the docstring says the file is re-serialized"
}

# ---------------------------------------------------------------- conciliation (ticket 04)

# sync_config WRITING: the map, with the retry limit fixed at three attempts spaced 0.4 s apart.
sync_config() {
  write_config "$1"
  jq '.sync_attempts = 3 | .sync_spacing_seconds = 0.4 | .sync_cooldown_seconds = 300 | .min_seconds = 0 | .verify_seconds = 86400' "$CONFIG_FILE" >"$CONFIG_FILE.new" \
    && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
}
# closed_state PID START END...: a state whose local activity holds closed intervals (UTC), as signals would leave it.
closed_state() {
  local items="" pid
  while [[ $# -ge 3 ]]; do
    pid="$1"
    items+="{\"project_id\":$pid,\"start\":\"$2\",\"end\":\"$3\",\"reason\":\"pause\"},"
    shift 3
  done
  write_state "{\"activity\":{\"closed\":[${items%,}]}}"
}
sync_at() {
  TRACK_NOW_T="$(tstamp "$1")" run_in "$P/pradera" sync "${@:2}"
  [[ $RC -ne 0 ]] || check_invariants
}
manual_entries() { sim_entries | jq -c '[.[] | select(.created_with == "mobile")]'; }
track_entries() { sim_entries | jq -c '[.[] | select(.created_with == "dotfiles-track") | [.project_id, .start, .stop, .duration]]'; }
wait_sync_idle() {
  for _ in $(seq 100); do
    python3 -I -c 'import fcntl, os, sys
try:
    fd = os.open(sys.argv[1], os.O_RDWR)
except OSError:
    sys.exit(0)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(1)' "$(dirname -- "$STATE_FILE")/sync.lock" && return 0
    sleep 0.2
  done
  fail "a background sync never finished"
}

test_a09_manual_start_between_read_and_write_is_kept_and_blocks_until_resume() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __inject '{"project_id":22,"start":"2026-12-03T12:20:00Z"}'  # a manual timer on the same project, started on the phone
  sync_at 09:31:00
  assert_eq 0 "$RC" "sync exit"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "nothing was visible at read time: published as proven"
  local manual
  manual=$(manual_entries)
  assert_eq '[{"workspace_id":1000,"project_id":22,"start":"2026-12-03T12:20:00Z","stop":null,"duration":-1,"created_with":"mobile","tags":[],"id":1}]' \
    "$manual" "the manual timer is intact, byte for byte"
  sync_at 09:32:00  # the next cycle's read is the audit
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","overlap"]]' "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" \
    "the contested interval is in review with its real bounds"
  assert_eq '[]' "$(state_q '.activity.closed')" "and out of the confirmed total"
  assert_eq '"manual"' "$(state_q .external.kind)" "a manual start sets the block"
  assert_eq "$manual" "$(manual_entries)" "the manual timer is intact"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "our entry is never modified"

  # Restart and repeat the event: nothing is published, automation stays suspended.
  local requests
  requests=$(request_count)
  sig 09:40:00 claude prompt /dev/ttys053
  no_interval || fail "a signal opened an interval during the manual block"
  sync_at 09:41:00
  assert_in "$OUT" "manual intervention detected" "sync says why it does nothing"
  assert_eq "$requests" "$(request_count)" "a blocked sync makes zero provider calls"
  status_at 09:42:00
  assert_in "$OUT" "external: manual" "the block survives the restart"
  assert_eq "$manual" "$(manual_entries)" "the manual timer is still intact"

  run_in "$P/pradera" resume
  assert_eq 1 "$RC" "resume refuses while the manual timer still runs"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block stays"
  sim __edit '{"id":1,"stop":"2026-12-03T12:50:00Z","duration":1800}'
  run_in "$P/pradera" resume
  assert_eq 0 "$RC" "resume after the manual timer ended"
  assert_eq null "$(state_q '.external // null')" "track resume lifts the block"
  sig 10:00:00 claude prompt /dev/ttys053
  no_interval && fail "automation resumed after track resume"
  assert_eq 1 "$(count_req POST)" "one POST"
}

test_a09_a_lost_response_never_duplicates_and_a_failed_post_is_resent() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __drop  # the server records the entry, the answer is lost
  sync_at 09:31:00
  assert_eq 0 "$RC" "the retry inside the cycle settles it"
  assert_in "$OUT" "not sent again" "the unanswered request is recognised"
  assert_eq 1 "$(count_req POST)" "one POST"
  assert_eq 1 "$(sim_entries | jq length)" "one entry"
  assert_eq '{}' "$(state_q '.ops // {}')" "the operation record is cleared on a confirmed outcome"

  # The same with a crash window: the cycle gives up after one attempt, a later process settles it.
  reset_sim
  sync_config true
  jq '.sync_attempts = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __drop
  sync_at 09:31:00
  assert_eq 1 "$RC" "one attempt, no answer"
  assert_eq 1 "$(state_q '.ops | length')" "the operation record waits for a confirmed outcome"
  assert_eq 1 "$(sim_entries | jq length)" "the entry exists at the provider"
  status_at 09:32:00
  assert_in "$OUT" "sync: pending 1" "status keeps the pending count"
  sync_at 09:33:00
  assert_eq 0 "$RC" "the next process settles it"
  assert_eq 1 "$(count_req POST)" "no second POST"
  assert_eq 1 "$(sim_entries | jq length)" "still one entry"
  assert_eq '{}' "$(state_q '.ops // {}')" "cleared"

  # A POST the server refused (so provably absent) is sent again, once.
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __failpost
  sync_at 09:31:00
  assert_eq 0 "$RC" "the second attempt succeeds"
  assert_eq 2 "$(count_req POST)" "the refused POST and its resend"
  assert_eq 1 "$(sim_entries | jq length)" "one entry"
}

test_a09_a_lost_response_whose_entry_moved_is_reviewed_not_resent() {
  reset_sim
  sync_config true
  jq '.sync_attempts = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __drop  # the server records the entry, the answer is lost
  sync_at 09:31:00
  assert_eq 1 "$RC" "one attempt, no answer"
  sim __edit '{"id":1,"start":"2026-12-03T10:00:00Z","stop":"2026-12-03T10:30:00Z"}'  # the user moves it
  sync_at 09:33:00
  assert_eq 1 "$(count_req POST)" "the unconfirmed publish is not sent again"
  assert_eq 1 "$(sim_entries | jq length)" "still one entry"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "one review item"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","publish unconfirmed (no answer, entry not found); check Toggl"]]' \
    "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" "the reason says the publish is unconfirmed"
}

# reads_first N: after the first N logged requests, the next one is a GET and every request before the first POST is a GET.
reads_first() {
  jq -s -e --argjson n "$1" '.[$n:] | (map(.method) | index("POST")) as $p | $p != null and $p > 0 and (.[0:$p] | all(.method == "GET"))' \
    "$REQUEST_LOG" >/dev/null || fail "a mutation was sent before a reading of the provider"
}

test_a10_keychain_and_credential_failures_suspend_sending_and_keep_the_pending() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  : >"$TEST_ROOT_REAL/keychain.locked"
  sync_at 09:31:00
  assert_eq 1 "$RC" "a locked Keychain fails the cycle"
  assert_eq 0 "$(request_count)" "no request without a credential"
  status_at 09:32:00
  assert_in "$OUT" "keychain locked or credential missing" "status names the cause"
  assert_in "$OUT" "sync: pending 1" "and keeps the pending count"
  rm -f "$TEST_ROOT_REAL/keychain.locked"
  sync_at 09:40:00
  assert_eq 0 "$RC" "access returned"
  reads_first 0
  assert_eq 1 "$(count_req POST)" "published after recovery"

  reset_sim
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__fail?code=401"
  sync_at 09:31:00
  assert_eq 1 "$RC" "a rejected credential fails the cycle"
  assert_eq 1 "$(request_count)" "one request, no retry of a rejected credential"
  assert_in "$OUT" "credential rejected" "a discreet message"
  assert_not_in "$OUT" "$TOKEN" "no secret in the message"
  status_at 09:32:00
  assert_in "$OUT" "credential rejected; sending suspended" "status names the cause"
  assert_in "$OUT" "sync: pending 1" "the pending count stays"
  local before
  before=$(request_count)
  sync_at 09:33:00 --auto
  assert_eq "$before" "$(request_count)" "automatic publishing sends nothing while the credential is rejected"
  sim "__fail?code=off"
  sync_at 09:34:00
  assert_eq 0 "$RC" "a manual sync tries again"
  reads_first "$before"
  assert_eq 1 "$(count_req POST)" "published once"
  status_at 09:35:00
  assert_not_in "$OUT" "credential rejected" "the cause is cleared on success"
}

# ---------------------------------------------------------------- review fixes (ticket 04)

uncertain_q() { state_q '[.activity.uncertain[] | [.start, .end, .reason]]'; }

# geometry NAME MANUAL_START MANUAL_STOP ENTRIES WINDOWS
geometry() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual "{\"project_id\":22,\"start\":\"$2\",\"stop\":\"$3\"}"
  sync_at 09:31:00
  assert_eq 0 "$(count_req POST)" "$1: nothing is published in the cycle that detects the manual entry"
  assert_eq '"manual"' "$(state_q .external.kind)" "$1: the block is set first"
  assert_eq "$5" "$(uncertain_q)" "$1: only the contested overlap is in review"
  run_in "$P/pradera" resume
  assert_eq 0 "$RC" "$1: resume"
  sync_at 09:40:00
  assert_eq "$4" "$(track_entries)" "$1: every free part is published as its own entry"
  assert_eq '{}' "$(state_q '.ops // {}')" "$1: each operation record is cleared"
  assert_eq "$5" "$(uncertain_q)" "$1: the review is unchanged"
  assert_eq null "$(state_q '.external // null')" "$1: no new block"
}

test_item3_manual_detection_blocks_first_and_every_free_part_is_published_after_resume() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z 22 2026-12-03T12:20:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":23,"start":"2026-12-03T13:00:00Z"}'  # a manual timer that overlaps neither interval
  sync_at 09:31:00
  assert_eq 0 "$(count_req POST)" "a running manual timer: nothing else is published in that cycle"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block is set"
  assert_eq 2 "$(state_q '.activity.closed | length')" "both intervals stay for later"

  geometry inside 2026-12-03T12:10:00Z 2026-12-03T12:12:00Z \
    '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z",600],[22,"2026-12-03T12:12:00Z","2026-12-03T12:30:00Z",1080]]' \
    '[["2026-12-03T12:10:00Z","2026-12-03T12:12:00Z","manual"]]'
  geometry start 2026-12-03T11:50:00Z 2026-12-03T12:10:00Z '[[22,"2026-12-03T12:10:00Z","2026-12-03T12:30:00Z",1200]]' \
    '[["2026-12-03T12:00:00Z","2026-12-03T12:10:00Z","manual"]]'
  geometry end 2026-12-03T12:20:00Z 2026-12-03T12:40:00Z '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' \
    '[["2026-12-03T12:20:00Z","2026-12-03T12:30:00Z","manual"]]'
  geometry cover 2026-12-03T11:00:00Z 2026-12-03T13:00:00Z '[]' '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","manual"]]'
}

test_item8_the_detached_sync_inherits_nothing_and_the_base_override_needs_test_mode() {
  cat >"$TEST_ROOT_REAL/spawn.py" <<'PY'
import importlib.machinery, importlib.util, json, os, sys
for k in [k for k in os.environ if k.startswith(("TRACK_", "FAKE_"))]: del os.environ[k]
os.environ.update(PWD="/secret/repo-name", OLDPWD="/secret/other-repo", TRACK_API_BASE="http://127.0.0.1:9/api/v9",
                  GITHUB_TOKEN="zzz", TRACK_NOW="2020-01-01T00:00:00Z", HOME="/home/x", PATH="/stubs:/usr/bin", FAKE_X="1")
os.environ.pop("TRACK_TEST", None)
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
cwd, env = mod.spawn_params()
out = {"cwd": cwd, "keys": sorted(env), "stubs": "/stubs" in env["PATH"], "base": mod.base_url()}
def from_map(value):
    try:
        return mod.base_url({"api_base": value})
    except mod.Fail:
        return "refused"
out["map"] = [from_map(v) for v in ("https://track.example.com/api/v9/", "http://127.0.0.1:8080/api/v9",
                                    "http://track.example.com/api/v9", "https://u:p@track.example.com/api/v9", 5)]
os.environ["TRACK_TEST"] = "1"
cwd2, env2 = mod.spawn_params()
out.update(test_keys=sorted(env2), test_base=mod.base_url())
print(json.dumps(out, sort_keys=True))
PY
  assert_eq '{"base": "https://api.track.toggl.com/api/v9", "cwd": "/", "keys": ["HOME", "PATH"], "map": ["https://track.example.com/api/v9", "http://127.0.0.1:8080/api/v9", "refused", "refused", "refused"], "stubs": false, "test_base": "http://127.0.0.1:9/api/v9", "test_keys": ["FAKE_X", "HOME", "PATH", "TRACK_API_BASE", "TRACK_NOW", "TRACK_TEST"]}' \
    "$(python3 -B -I "$TEST_ROOT_REAL/spawn.py" "$TRACK_SOURCE")" "a minimal environment and a neutral directory; the override is test-only"
  # Behaviour: outside test mode a loopback override reaches nobody (a dead proxy stands in for the real host).
  reset_sim
  write_config true
  https_proxy=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 TRACK_TEST_T="" run_in "$P/pradera" status
  assert_eq 0 "$(request_count)" "no request reaches the recorder without test mode"
}

test_item10_the_state_directory_must_be_private_and_the_lock_is_never_a_link() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  local dir
  dir="$(dirname -- "$STATE_FILE")"
  chmod 755 "$dir"
  sync_at 09:31:00
  chmod 700 "$dir"
  assert_eq 1 "$RC" "a state directory open to others is refused"
  assert_in "$ERR" "state directory" "with a message"
  assert_eq 0 "$(request_count)" "before any request"
  rm -f "$dir/sync.lock"
  ln -s "$TEST_ROOT_REAL/elsewhere" "$dir/sync.lock"
  sync_at 09:31:00
  rm -f "$dir/sync.lock"
  assert_eq 1 "$RC" "a symlinked lock is refused"
  [[ ! -e "$TEST_ROOT_REAL/elsewhere" ]] || fail "the link was followed"
}

test_crash_windows_each_leave_exactly_one_entry() {
  local point
  for point in before_post after_response; do
    reset_sim
    sync_config true
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
    CRASH_AT_T=$point sync_at 09:31:00
    assert_eq 137 "$RC" "$point: the process died"
    assert_eq 1 "$(state_q '.ops | length')" "$point: the operation record survives"
    sync_at 09:32:00
    assert_eq 0 "$RC" "$point: restart"
    if [[ $point == before_post ]]; then  # the record is uncertain from before the POST, so it is reviewed, not re-sent
      assert_eq 0 "$(count_req POST)" "$point: no POST in all"
      assert_eq 1 "$(state_q '.activity.uncertain | length')" "$point: one item to review"
      continue
    fi
    assert_eq 1 "$(count_req POST)" "$point: one POST in all"
    assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "$point: exactly one entry"
    assert_eq '{}' "$(state_q '.ops // {}')" "$point: the record is cleared"
  done
  # Killed between the POST and its answer.
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__postlag?s=3"
  sync_at 09:31:00 &
  local runner=$!
  for _ in $(seq 100); do [[ "$(count_req POST)" -ge 1 ]] && break; sleep 0.1; done  # the simulator is busy with its lag: read the log
  sleep 0.3
  pkill -9 -f "$STUBS/track sync" || true
  wait "$runner" 2>/dev/null || true
  sim "__postlag?s=0"
  assert_eq 1 "$(state_q '.ops | length')" "mid: the operation record survives"
  sync_at 09:32:00
  assert_eq 0 "$RC" "mid: restart"
  assert_eq 1 "$(count_req POST)" "mid: one POST in all"
  assert_eq 1 "$(sim_entries | jq length)" "mid: exactly one entry"
}

test_activity_during_a_track_start_timer_is_never_billed_twice() {
  reset_sim
  sync_config true
  TRACK_NOW_T="$(tstamp 09:00:00)" run_in "$P/pradera" start
  assert_eq 0 "$RC" "start"
  local at
  for at in 09:05:00 09:10:00 09:15:00 09:20:00 09:25:00 09:30:00; do sig "$at" claude prompt /dev/ttys053; done
  sync_at 10:00:00
  assert_eq 0 "$RC" "sync"
  assert_eq 1 "$(sim_entries | jq length)" "only the timer: the automatic interval inside it is not published"
  assert_eq 1 "$(count_req POST)" "one POST in all"
}

test_a_paused_timer_suspends_automatic_intervals_until_resume() {
  reset_sim
  sync_config true
  run_in "$P/pradera" start
  assert_eq 0 "$RC" "start"
  run_in "$P/pradera" pause
  assert_eq 0 "$RC" "pause"
  sig 10:02:00 claude prompt /dev/ttys053
  sig 10:07:00 claude prompt /dev/ttys053
  no_interval || fail "a signal opened an interval while paused"
  run_in "$P/pradera" resume
  assert_eq 0 "$RC" "resume"
  sync_at 12:00:00
  assert_eq 0 "$RC" "sync"
  assert_eq 2 "$(count_req POST)" "only the started and the resumed timer: nothing for the paused span"
}

test_a_review_confirmed_inside_a_published_entry_is_never_published_on_top_of_it() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:08:00Z
  sync_at 09:10:00
  assert_eq 1 "$(count_req POST)" "A is published"
  local at fg='{"status":"ok","tab":"/dev/ttys053"}'  # not `sig`: its checks reject a window inside a confirmed interval
  for at in 09:03:00 09:05:00; do
    TRACK_NOW_T="$(tstamp "$at")" TRACK_TAB_T=/dev/ttys053 TRACK_FOREGROUND_T="$fg" run_in "$P/birchco" signal --source claude --kind prompt
  done
  assert_eq '[["2026-12-03T12:03:00Z","2026-12-03T12:05:00Z","clock"]]' "$(uncertain_q)" "late signals make a window inside A"
  local id
  id=$(state_q '.activity.uncertain[0] | "w|\(.project_id)|\(.start)|\(.end)"' | tr -d '"' | tr -d '\n' | shasum -a 256 | cut -c1-16)
  TRACK_NOW_T="$(tstamp 09:11:00)" run_in "$P/pradera" review "$id" --confirm "Platform Engineering"
  assert_eq 0 "$RC" "review"
  TRACK_NOW_T="$(tstamp 09:12:00)" run_in "$P/pradera" sync
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:08:00Z",480]]' "$(track_entries)" "nothing is published on top of A"
}

# ---------------------------------------------------------------- on-site visit (ticket 09)

# visit_config: the map, with the on-site tag the person configured (the phone tags the entry "presencial").
visit_config() {
  sync_config "${1:-true}"
  jq '.modality_tags = {remote: "remote", onsite: "presencial"}' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
}

test_a_visit_still_open_at_resume_goes_to_review_once_and_is_never_touched() {
  reset_sim
  visit_config
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","tags":["presencial"]}'  # 09:00 local, started on the phone
  local before
  before=$(sim_entries)
  TRACK_NOW_T="$(tstamp 12:00:00)" run_in "$P/pradera" resume
  assert_eq 1 "$RC" "resume refuses while the visit runs"
  TRACK_NOW_T="$(tstamp 12:00:30)" run_in "$P/pradera" resume  # a new process, as after a restart
  assert_eq 1 "$RC" "the second resume refuses the same way"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T15:00:00Z","visit-exit"]]' "$(uncertain_q)" "one window, from arrival to the resume"
  TRACK_NOW_T="$(tstamp 12:01:00)" run_in "$P/pradera" review
  assert_eq 1 "$(grep -c '^pending ' "$OUT")" "track review lists a single pending item"
  assert_eq "$before" "$(sim_entries)" "the visit keeps its ID, start and empty stop"
  assert_eq '"manual"' "$(state_q .external.kind)" "the manual block persists"
  assert_eq 0 "$(mutations)" "the CLI sent no mutation"

  # A running timer tagged remote stays under the manual block and opens no visit review.
  reset_sim
  visit_config
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":23,"start":"2026-12-03T13:00:00Z","tags":["remote"]}'
  sync_at 09:40:00
  assert_eq '"manual"' "$(state_q .external.kind)" "the remote timer set the block"
  TRACK_NOW_T="$(tstamp 12:00:00)" run_in "$P/pradera" resume
  assert_eq 1 "$RC" "resume refuses while the remote timer runs"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block stays"
  assert_eq '[]' "$(state_q '.activity.uncertain // []')" "no visit review for a remote timer"

  # A visit the provider shows without an ID is refused and blocked, but never reviewed or deduplicated.
  reset_sim
  visit_config
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","tags":["presencial"],"noid":true}'
  TRACK_NOW_T="$(tstamp 12:00:00)" run_in "$P/pradera" resume
  assert_eq 1 "$RC" "resume refuses a visit without an ID"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block is set"
  assert_eq '[]' "$(state_q '.activity.uncertain // []')" "no review without an ID"
  assert_eq '[]' "$(state_q '.visits_flagged')" "nothing is remembered"
}

test_a12_a_visit_recorded_on_the_phone_blocks_local_time_until_exit_and_resume() {
  reset_sim
  visit_config
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T13:30:00Z","tags":["presencial"]}'  # 09:00-10:30
  sim __manual '{"project_id":22,"start":"2026-12-03T13:45:00Z","tags":["presencial"]}'  # 10:45, still open
  [[ ! -f "$STATE_FILE" ]] || fail "the local state must start empty"
  TRACK_NOW_T="$(tstamp 10:50:00)" run_in "$P/pradera" status  # reads the timer
  assert_eq 0 "$RC" "status"
  assert_eq '"manual"' "$(state_q .external.kind)" "reading the visit sets the block"
  sig 11:00:00 claude prompt /dev/ttys053  # idle and sleep: a long silence, then late actions
  sig 11:50:00 claude prompt /dev/ttys053
  sig 11:55:00 claude prompt /dev/ttys053
  no_interval || fail "local activity opened an interval during the visit"
  sim __edit '{"id":2,"stop":"2026-12-03T15:00:00Z","duration":4500}'  # the phone ends the visit at 12:00
  status_at 12:01:00
  sig 12:10:00 claude prompt /dev/ttys053
  no_interval || fail "local activity opened an interval after the exit but before an explicit resume"
  TRACK_NOW_T="$(tstamp 12:20:00)" run_in "$P/pradera" report espelho --client Pradera --day 2026-12-03
  assert_eq 0 "$RC" "report"
  assert_in "$OUT" "09:00:00-10:30:00  1h30m00s" "the mirror shows the first period"
  assert_in "$OUT" "10:45:00-12:00:00  1h15m00s" "the mirror shows the second period"
  assert_in "$OUT" "Subtotal presencial: 2h45m00s" "2h45m on site"
  assert_in "$OUT" "Subtotal remoto: 0h00m00s" "no remote time"
  assert_eq '[[1,"2026-12-03T12:00:00Z","2026-12-03T13:30:00Z"],[2,"2026-12-03T13:45:00Z","2026-12-03T15:00:00Z"]]' \
    "$(sim_entries | jq -c '[.[] | [.id, .start, .stop]]')" "the log keeps both IDs and phone times"
  assert_eq 0 "$(mutations)" "the CLI sent no mutation"
  TRACK_NOW_T="$(tstamp 12:30:00)" run_in "$P/pradera" resume
  assert_eq 0 "$RC" "the explicit resume after the exit"
  sig 12:40:00 claude prompt /dev/ttys053
  sig 12:45:00 claude prompt /dev/ttys053
  ! no_interval || fail "local activity did not resume after the explicit resume"
}

# ---------------------------------------------------------------- manual timer outside the sync (ticket 10)

# current_gets: GETs of the running-timer endpoint recorded by the simulator.
current_gets() { jq -s '[.[] | select(.method == "GET" and (.path | endswith("/me/time_entries/current")))] | length' "$REQUEST_LOG"; }

test_a_manual_timer_read_by_status_or_sync_blocks_even_with_an_empty_queue() {
  local cmd n
  for cmd in status sync; do
    reset_sim
    write_config false  # observation: the block is local state, never a provider mutation
    sim __manual '{"project_id":22,"start":"2026-12-03T12:10:00Z"}'  # the phone, 09:10 local, same project
    TRACK_NOW_T="$(tstamp 09:30:00)" run_in "$P/pradera" "$cmd"
    assert_eq 0 "$RC" "$cmd"
    assert_eq 1 "$(current_gets)" "$cmd reads the running timer once"
    TRACK_NOW_T="$(tstamp 09:31:00)" run_in "$P/pradera" indicator
    assert_in "$OUT" "manual timer" "the indicator after $cmd shows manual control"
    n=$(request_count)
    for _ in $(seq 10); do TRACK_NOW_T="$(tstamp 09:31:30)" run_in "$P/pradera" indicator; done
    assert_eq "$n" "$(request_count)" "ten indicators make zero network calls"
    assert_eq 0 "$(mutations)" "$cmd sent no mutation"
  done
}

test_a_manual_timer_closes_the_local_interval_at_the_last_proven_signal() {
  reset_sim
  sync_config true
  sig 09:00:00 claude prompt /dev/ttys053
  sig 09:05:00 claude prompt /dev/ttys053
  sim __manual '{"project_id":22,"start":"2026-12-03T12:10:00Z"}'
  sync_at 09:12:00  # empty queue: the explicit command still reads the running timer
  assert_eq 0 "$RC" "sync"
  sig 09:14:00 claude prompt /dev/ttys053
  no_interval || fail "a signal opened an interval after the manual timer was seen"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:05:00Z"]]' "$(state_q '[.activity.closed[] | [.start, .end]]')" \
    "the interval closed at the last proven signal, 09:05"
  status_at 09:15:00  # a new process: the block survives the restart
  assert_eq '"manual"' "$(state_q .external.kind)" "the block persists"
  sim __edit '{"id":1,"stop":"2026-12-03T12:25:00Z","duration":900}'  # the phone stops the timer
  status_at 09:30:00
  sig 09:31:00 claude prompt /dev/ttys053
  no_interval || fail "automation resumed before track resume"
  assert_eq '"manual"' "$(state_q .external.kind)" "still blocked after the timer stopped"
  TRACK_NOW_T="$(tstamp 09:35:00)" run_in "$P/pradera" resume
  assert_eq 0 "$RC" "resume"
  sig 09:36:00 claude prompt /dev/ttys053
  assert_eq '"2026-12-03T12:36:00Z"' "$(state_q .activity.interval.start)" "a new interval opens at the first action after resume"
  assert_eq 0 "$(mutations)" "no mutation"
}

test_a_manual_block_survives_a_failed_read_and_a_quota_wait_costs_no_request() {
  reset_sim
  sync_config true
  sim __manual '{"project_id":22,"start":"2026-12-03T12:10:00Z"}'
  status_at 09:12:00
  assert_eq '"manual"' "$(state_q .external.kind)" "blocked"
  sim "__fail?code=0"
  status_at 09:20:00
  assert_in "$OUT" "timer: unavailable" "the diagnostic reports the failed read"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block stays"
  assert_eq 0 "$(count_req POST)" "no POST"
  sim "__fail?code=402&reset=60"
  status_at 09:21:00  # a 402: the wait is recorded
  sim "__fail?code=off"
  : >"$REQUEST_LOG"
  status_at 09:21:30
  sync_at 09:21:40
  assert_eq 0 "$(request_count)" "inside the quota wait there is no request"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block stays"
}

test_review_a_visit_open_at_resume_is_reviewed_in_observation_with_zero_mutation() {
  reset_sim
  visit_config false  # the Mac runs in observation: the pending is local state only
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","tags":["presencial"]}'
  local before
  before=$(sim_entries)
  TRACK_NOW_T="$(tstamp 12:00:00)" run_in "$P/pradera" resume
  assert_eq 1 "$RC" "resume refuses while the visit runs"
  TRACK_NOW_T="$(tstamp 12:00:30)" run_in "$P/pradera" resume
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T15:00:00Z","visit-exit"]]' "$(uncertain_q)" "one window in observation too"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block is set"
  assert_eq "$before" "$(sim_entries)" "the visit is untouched"
  assert_eq 0 "$(mutations)" "zero mutations"
}

test_review_a_visit_timer_blocks_with_its_own_reason_and_our_own_start_is_not_foreign_with_a_queue() {
  reset_sim
  visit_config
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":22,"start":"2026-12-03T13:00:00Z","tags":["presencial"]}'
  sync_at 09:40:00
  assert_eq '"an on-site visit is running"' "$(state_q .external.reason)" "the queue path names the visit"
  reset_sim
  visit_config
  write_state '{"pending":{"project_id":22,"start":"2026-12-03T13:00:00Z"},"activity":{"closed":[{"project_id":22,"start":"2026-12-03T12:00:00Z","end":"2026-12-03T12:30:00Z","reason":"pause"}]}}'
  sim __manual '{"project_id":22,"start":"2026-12-03T13:00:00Z","nocw":true}'
  sync_at 09:40:00
  assert_eq null "$(state_q '.external // null')" "our own unconfirmed start is not a manual timer, with a queue either"
}

test_review_watch_timer_rechecks_the_pending_inside_the_lock() {
  local snippet="$TEST_ROOT_REAL/watch.py"
  cat >"$snippet" <<'PY'
import contextlib, importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
cur = {"id": 5, "project_id": 22, "start": "2026-12-03T12:00:00Z", "duration": -1, "stop": None}
fresh = {"pending": {"project_id": 22, "start": "2026-12-03T12:00:00Z"}}  # our start was recorded after the stale read
mod.state_lock = contextlib.nullcontext
mod.load_state = lambda: fresh
mod.save_state = lambda s: None
mod.watch_timer({}, {}, cur)
print(fresh.get("external"))
PY
  assert_eq "None" "$(python3 -B -I "$snippet" "$TRACK_SOURCE")" "a start of our own recorded meanwhile is never blocked"
}

test_review_an_orphan_that_cannot_be_read_does_not_stop_the_pending_from_publishing() {
  reset_sim
  sync_config true
  orphan_state 2026-11-12T12:00:00Z 2026-11-12T12:30:00Z
  sim "__fail?code=400&n=1&skip=2&methods=GET"  # the timer and the main read pass; the orphan's own read is refused
  sync_at 09:31:00
  assert_eq 1 "$(count_req POST)" "the pending interval is published anyway"
  assert_in "$OUT$(<"$ERR")" "unanswered request" "the failure is diagnosed"
}

test_review_an_orphan_read_that_hits_the_quota_stops_the_cycle_and_records_the_wait() {
  reset_sim
  sync_config true
  orphan_state 2026-11-12T12:00:00Z 2026-11-12T12:30:00Z
  sim "__fail?code=402&reset=60&n=1&skip=2&methods=GET"  # the timer and the main read pass; the orphan's own read is 402
  sync_at 09:31:00
  assert_eq 1 "$RC" "the cycle stops with the quota"
  assert_eq '"quota"' "$(state_q .access.cause)" "the wait is recorded"
  assert_eq '"2026-12-03T12:32:00Z"' "$(state_q .access.until)" "the wait comes from the 60 s header"
  assert_eq null "$(state_q '.sync.last_ok // null')" "no success is recorded"
  assert_eq 0 "$(count_req POST)" "nothing is published after the quota"
}

test_ticket10_observation_with_a_queue_records_only_the_manual_block() {
  reset_sim
  sync_config false
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":25,"start":"2026-12-03T12:10:00Z"}'  # the phone timer, another project, over the queue
  sync_at 09:31:00
  assert_eq '"manual"' "$(state_q .external.kind)" "the block is recorded in observation too"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z"]]' "$(state_q '[.activity.closed[] | [.start, .end]]')" "the queue is untouched"
  assert_eq 0 "$(state_q '(.activity.uncertain // []) | length')" "nothing went to review"
  assert_eq 0 "$(mutations)" "no mutation"
}

test_ticket10_an_orphan_only_explicit_sync_reads_the_timer_and_blocks() {
  reset_sim
  sync_config true
  write_state '{"activity":{"closed":[],"uncertain":[{"project_id":22,"start":"2026-11-12T12:00:00Z","end":"2026-11-12T12:30:00Z","reason":"x","other_project_ids":[]}]},"ops":{"o":{"project_id":22,"start":"2026-11-12T12:00:00Z","stop":"2026-11-12T12:30:00Z","uncertain":true,"created_with":"dotfiles-track"}}}'
  sim __manual '{"project_id":25,"start":"2026-12-03T12:10:00Z"}'
  sync_at 09:31:00
  assert_eq 1 "$(current_gets)" "the running timer is read once"
  assert_eq '"manual"' "$(state_q .external.kind)" "the orphan-only sync blocks on the phone timer"
  assert_eq 0 "$(mutations)" "no mutation"
}

test_ticket10_a_block_recorded_before_the_reservation_stops_every_post() {
  local snippet="$TEST_ROOT_REAL/reserve.py"
  cat >"$snippet" <<'PY'
import contextlib, importlib.machinery, importlib.util, sys
from datetime import datetime, timezone
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
items = [{"project_id": 22, "start": "2026-12-03T12:00:00Z", "end": "2026-12-03T12:30:00Z", "reason": "pause"},
         {"project_id": 22, "start": "2026-12-03T13:00:00Z", "end": "2026-12-03T13:30:00Z", "reason": "pause"}]
for it in items:
    it["iid"] = mod.iid_of(it)
store = {"activity": {"closed": items}}
sent = []

class Prov:
    def current(self): return None
    def entries_window(self, a, b): return []

def problem(cfg, prov, entry):  # a concurrent `status` records the phone timer right after the read
    store["external"] = {"kind": "manual", "since": "2026-12-03T12:31:00Z", "reason": "a manual timer is running"}

mod.state_lock = contextlib.nullcontext
mod.load_state = lambda: store
mod.save_state = lambda s: None
mod.provider_now = lambda: datetime(2026, 12, 3, 12, 31, tzinfo=timezone.utc)
mod.project_problem = problem
mod.send = lambda *a, **k: sent.append(a) or {"id": 1}
cfg = {"writing": True, "workspace_id": 1, "projects": [{"project_id": 22, "client_id": 12}]}
mod.reconcile_cycle(cfg, Prov(), {})
print(len(sent), len(store.get("ops") or {}))
PY
  assert_eq "0 0" "$(python3 -B -I "$snippet" "$TRACK_SOURCE" | tail -n 1)" "no POST and no reservation once a manual block exists"
}

test_review_a_transient_orphan_read_lets_the_pending_publish_but_the_cycle_fails() {
  reset_sim
  sync_config true
  orphan_state 2026-11-12T12:00:00Z 2026-11-12T12:30:00Z
  jq '.sync_attempts = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  sim "__fail?code=500&n=1&skip=2&methods=GET"  # the timer and the main read pass; the orphan's own read fails once
  sync_at 09:31:00
  assert_eq 1 "$RC" "the cycle ends as a network failure"
  assert_eq 1 "$(count_req POST)" "the pending interval is published all the same"
  assert_eq '"server"' "$(state_q .access.cause)" "the failure is recorded the normal way"
  assert_eq null "$(state_q '.sync.last_ok // null')" "no success is recorded"
}

test_an_unconfirmed_start_of_our_own_is_never_taken_for_a_manual_timer() {
  local cmd
  for cmd in status sync; do
    reset_sim
    sync_config true
    write_state '{"pending":{"project_id":22,"start":"2026-12-03T12:10:00Z"}}'  # the POST answer was lost
    sim __manual '{"project_id":22,"start":"2026-12-03T12:10:00Z","nocw":true}'  # the read omits created_with
    TRACK_NOW_T="$(tstamp 09:30:00)" run_in "$P/pradera" "$cmd"
    assert_eq 0 "$RC" "$cmd"
    assert_eq null "$(state_q '.external // null')" "$cmd did not block on our own timer"
  done
}

test_an_unreachable_provider_on_an_empty_explicit_sync_is_reported_and_not_remembered() {
  reset_sim
  sync_config true
  write_state '{}'
  sim "__fail?code=0"
  TRACK_NOW_T="$(tstamp 09:30:00)" run_in "$P/pradera" sync
  assert_eq 0 "$RC" "sync exits as status does when the read fails"
  assert_in "$OUT" "timer unavailable" "the diagnostic reports the failure"
  assert_eq 1 "$(request_count)" "one attempt, no retries"
  assert_eq null "$(state_q '.access // null')" "no access cause recorded"
  sim "__fail?code=off"
  TRACK_NOW_T="$(tstamp 09:31:00)" run_in "$P/pradera" sync --auto
  assert_not_in "$OUT" "retrying" "the next automatic sync is not held"
  assert_eq null "$(state_q '.access // null')" "still nothing recorded"
}

# manual_entry PROJECT START [STOP]: an entry made elsewhere; without STOP it is a running timer.
manual_entry() { sim __manual "$(jq -nc --argjson p "$1" --arg a "$2" --arg b "${3:-}" '{project_id: $p, start: $a, stop: ($b | if . == "" then null else . end)}')"; }
overlap_token() { grep -o -- '--confirm-overlap [0-9a-f]*' "$ERR" | head -1 | cut -d' ' -f2 || true; }
ADD_9H=(add --start 2026-12-03T09:00:00-03:00 --stop 2026-12-03T10:00:00-03:00)

test_ticket21_add_over_an_occupied_period_warns_and_posts_once_when_confirmed() {
  reset_sim
  write_config true
  manual_entry 25 2026-12-03T12:15:00Z 2026-12-03T12:45:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  [[ $RC -ne 0 ]] || fail "an overlap without confirmation must fail"
  assert_in "$ERR" "30m" "the warning shows the minutes in common"
  assert_in "$ERR" "project 25" "the warning identifies the entry"
  assert_eq 0 "$(mutations)" "no POST without confirmation"
  local token
  token=$(overlap_token)
  [[ -n "$token" ]] || fail "the warning must offer the confirmation"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap deadbeef
  [[ $RC -ne 0 ]] || fail "a wrong confirmation must fail"
  assert_eq 0 "$(mutations)" "no POST on a wrong confirmation"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$token"
  assert_eq 0 "$RC" "the confirmed overlap is added"
  assert_eq 1 "$(count_req POST)" "exactly one POST"
  assert_eq 3600 "$(jq -s '[.[] | select(.method == "POST")][0].body.duration' "$REQUEST_LOG")" "the requested 3600 seconds"
  assert_eq 2 "$(sim_entries | jq length)" "the earlier entry is kept"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$token"
  run_in "$P/pradera" "${ADD_9H[@]}"
  assert_eq 1 "$(count_req POST)" "repeating the request posts nothing more"
}

test_ticket21_an_add_whose_answer_was_lost_is_a_conflict_until_confirmed_again() {
  reset_sim
  write_config true
  manual_entry 25 2026-12-03T12:15:00Z 2026-12-03T12:45:00Z  # id 1
  run_in "$P/pradera" "${ADD_9H[@]}"
  local old fresh
  old=$(overlap_token)
  sim __drop
  sim "__hide?id=2"  # the POST is stored as id 2, its answer is lost and no read lists it
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$old"
  [[ $RC -ne 0 ]] || fail "a lost answer must fail"
  assert_eq 1 "$(count_req POST)" "one POST"
  assert_eq '["add"]' "$(state_q '[.ops[].origin]')" "the attempt is recorded before the answer, as an add"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$old"
  [[ $RC -ne 0 ]] || fail "the old confirmation must not be valid"
  assert_eq 1 "$(count_req POST)" "the old token sends nothing"
  assert_in "$ERR" "pedido sem resposta, pode já estar no Toggl" "the warning names the unanswered request"
  fresh=$(overlap_token)
  [[ -n "$fresh" && "$fresh" != "$old" ]] || fail "the request is presented again with its own token"
  run_in "$P/pradera" "${ADD_9H[@]}"
  assert_eq 1 "$(count_req POST)" "no token, no POST"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$fresh"
  assert_eq 0 "$RC" "the new token is the person's explicit way out"
  assert_eq 2 "$(count_req POST)" "one more POST"
  assert_eq '{}' "$(state_q '.ops // {}')" "the answer clears the record"
}

test_ticket21_a_sync_drops_the_record_of_an_add_without_adopting_it() {
  reset_sim
  sync_config true
  sim __drop
  sim "__hide?id=1"
  run_in "$P/pradera" "${ADD_9H[@]}"
  [[ $RC -ne 0 ]] || fail "a lost answer must fail"
  sim __unhide
  sync_at 12:00:00
  assert_eq '{}' "$(state_q '.ops // {}')" "the entry turned up: the record is gone"
  assert_eq 0 "$(state_q '(.activity.closed // []) | length')" "nothing is adopted as local activity"
  assert_eq 0 "$(state_q '(.activity.uncertain // []) | length')" "nothing is in review"
  run_in "$P/pradera" "${ADD_9H[@]}"
  assert_in "$OUT" "already exists" "the visible entry makes the repetition a no-op"
  assert_eq 1 "$(count_req POST)" "still one POST"
}

# add_op_state SENT_AT: the record of a manual add (09:00-10:00, project 22) whose answer never came.
add_op_state() {
  write_state "$(jq -nc --arg s "$1" '{ops: {"add:x": {project_id: 22, start: "2026-12-03T12:00:00Z", stop: "2026-12-03T13:00:00Z",
    uncertain: true, origin: "add", sent_at: $s, created_with: "dotfiles-track"}}}')"
}

test_ticket21_an_add_record_expires_after_the_recheck_window_and_is_no_longer_read() {
  reset_sim
  sync_config true
  add_op_state 2026-12-02T11:00:00Z  # 25 h before the sync below
  sync_at 12:00:00
  assert_in "$OUT" "pedido do add sem resposta expirou; confira no Toggl" "the expiry is announced"
  assert_eq '{}' "$(state_q '.ops // {}')" "the record is gone"
  assert_eq 0 "$(jq -s '[.[] | select(.path | contains("2026-12-03"))] | length' "$REQUEST_LOG")" "its window is not read"
  assert_eq 0 "$(mutations)" "no POST"
}

test_ticket21_an_unanswered_add_does_not_stop_a_review_from_confirming_its_window() {
  reset_sim
  sync_config false
  write_state "$(jq -nc '{activity: {closed: [], uncertain: [{project_id: 22, start: "2026-12-03T12:00:00Z", end: "2026-12-03T12:30:00Z",
    reason: "overlap", other_project_ids: []}]}, ops: {"add:x": {project_id: 22, start: "2026-12-03T12:10:00Z", stop: "2026-12-03T12:20:00Z",
    uncertain: true, origin: "add", sent_at: "2026-12-03T12:20:00Z", created_with: "dotfiles-track"}}}')"
  TRACK_NOW_T="$(tstamp 09:35:00)" run_in "$P/pradera" review "$(review_id_q)" --confirm "Data Consulting"
  assert_eq 0 "$RC" "only the sync's attempts block a review"
}

test_ticket21_each_resend_invalidates_the_previous_token_and_a_refused_one_keeps_the_record() {
  reset_sim
  write_config true
  sim __drop
  sim "__hide?id=1"
  run_in "$P/pradera" "${ADD_9H[@]}"
  run_in "$P/pradera" "${ADD_9H[@]}"
  local t1 t2
  t1=$(overlap_token)
  sim __failpost  # a 429 before the write: provably absent
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$t1"
  assert_eq 2 "$(count_req POST)" "the first POST and the refused resend"
  assert_eq '[1]' "$(state_q '[.ops[].attempts]')" "the refused resend leaves the earlier record as it was"
  sim __drop
  sim "__hide?id=2"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$t1"  # the second resend is lost too
  assert_eq 3 "$(count_req POST)" "the resend went out"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$t1"
  [[ $RC -ne 0 ]] || fail "the token of the first resend must not serve again"
  assert_eq 3 "$(count_req POST)" "no POST on the old token"
  t2=$(overlap_token)
  [[ -n "$t2" && "$t2" != "$t1" ]] || fail "a new token is shown after the lost resend"
}

test_ticket21_the_token_covers_the_project_of_each_conflict() {
  reset_sim
  write_config true
  manual_entry 25 2026-12-03T12:15:00Z 2026-12-03T12:45:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  local first
  first=$(overlap_token)
  sim '__edit' '{"id":1,"project_id":22}'  # the same entry, now in another project
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$first"
  [[ $RC -ne 0 ]] || fail "a conflict that changed project must be confirmed again"
  assert_eq 0 "$(mutations)" "no POST on the stale token"
  assert_in "$ERR" "project 22" "the new conflict is shown"
}

test_ticket21_an_entry_that_began_before_the_old_margin_is_a_conflict() {
  reset_sim
  write_config true
  manual_entry 25 2026-12-02T01:00:00Z 2026-12-03T12:15:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  [[ $RC -ne 0 ]] || fail "the long entry must conflict"
  assert_in "$ERR" "15m" "the warning shows the 15 minutes in common"
  assert_eq 0 "$(mutations)" "no POST without confirmation"
}

test_ticket21_a_running_timer_conflicts_and_a_changed_conflict_set_is_presented_again() {
  reset_sim
  write_config true
  manual_entry 25 2026-11-20T00:00:00Z
  sim __edit '{"id":1,"workspace_id":2000}'
  run_in "$P/pradera" "${ADD_9H[@]}"
  assert_in "$ERR" "60m" "the timer covers the whole hour"
  local first second
  first=$(overlap_token)
  manual_entry 25 2026-12-03T12:10:00Z 2026-12-03T12:20:00Z
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$first"
  [[ $RC -ne 0 ]] || fail "a changed conflict set must not be confirmed"
  assert_eq 0 "$(mutations)" "no POST before the updated conflict is confirmed"
  second=$(overlap_token)
  [[ -n "$second" && "$second" != "$first" ]] || fail "the updated conflict is presented with its own confirmation"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$second"
  assert_eq 1 "$(count_req POST)" "one POST after the updated confirmation"
  assert_eq '[1,"2026-11-20T00:00:00Z",null]' "$(sim_entries | jq -c '.[0] | [.id, .start, .stop]')" "the running timer is untouched"
}

test_ticket21_a_running_timer_without_an_id_still_gets_a_normal_warning() {
  reset_sim
  write_config true
  sim __manual '{"project_id":25,"start":"2026-11-20T00:00:00Z","noid":true}'
  manual_entry 25 2026-12-03T12:15:00Z 2026-12-03T12:45:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  [[ $RC -eq 1 ]] || fail "the overlap must fail cleanly"
  assert_not_in "$ERR" "Traceback" "no traceback"
  assert_in "$ERR" "confirm-overlap" "the warning offers the confirmation"
  assert_eq 0 "$(mutations)" "no POST"
}

test_ticket21_touching_entries_are_free_and_unreadable_history_or_observation_never_post() {
  reset_sim
  write_config true
  manual_entry 25 2026-12-03T11:00:00Z 2026-12-03T12:00:00Z
  manual_entry 25 2026-12-03T13:00:00Z 2026-12-03T14:00:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  assert_eq 0 "$RC" "09:00-10:00 is free between entries that only touch it"
  assert_eq 1 "$(count_req POST)" "one creation"
  assert_not_in "$ERR" "confirm-overlap" "no conflict warning"
  reset_sim
  sim "__fail?code=500&n=1&methods=GET"
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap deadbeef
  [[ $RC -ne 0 ]] || fail "an unreadable current timer must fail"
  assert_eq 0 "$(mutations)" "no POST when the timer cannot be read"
  reset_sim
  local i
  for i in $(seq 1000); do manual_entry 25 2026-12-03T11:00:00Z 2026-12-03T11:30:00Z; done
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap deadbeef
  [[ $RC -ne 0 ]] || fail "the 1000-entry ceiling must fail"
  assert_eq 0 "$(mutations)" "no POST at the ceiling"
  reset_sim
  write_config false
  manual_entry 25 2026-12-03T12:15:00Z 2026-12-03T12:45:00Z
  run_in "$P/pradera" "${ADD_9H[@]}"
  local token
  token=$(overlap_token)
  run_in "$P/pradera" "${ADD_9H[@]}" --confirm-overlap "$token"
  assert_eq 0 "$RC" "a confirmed overlap in observation is a preview"
  assert_in "$OUT" "observation: would send POST" "only the local preview"
  assert_eq 0 "$(mutations)" "observation sends nothing"
}

# ---------------------------------------------------------------- publication evidence (ticket 23)

# review_id_q: the id of the first pending window, as `track review` prints it.
review_id_q() {
  state_q '.activity.uncertain[0] | "w|\(.project_id)|\(.start)|\(.end)"' | tr -d '"' | tr -d '\n' | shasum -a 256 | cut -c1-16
}

test_ticket23_a_post_without_an_answer_keeps_its_identity_through_a_review() {
  reset_sim
  sync_config true
  jq '.sync_attempts = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__nextid?n=41"
  sim __drop              # the server stores entry 41, the answer is lost
  sim "__hide?id=41"      # and no read lists it yet
  sync_at 09:31:00
  assert_eq 1 "$RC" "one attempt, no answer"
  sync_at 09:33:00        # a new process: nothing found, the unanswered attempt cannot be called a failure
  assert_eq 1 "$(count_req POST)" "no second POST"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "the window is in review"
  local id
  id=$(review_id_q)
  TRACK_NOW_T="$(tstamp 09:35:00)" run_in "$P/pradera" review "$id" --confirm "Data Consulting"
  assert_eq 1 "$RC" "confirming the window is refused while the attempt is uncertain"
  assert_in "$ERR" "unanswered" "the refusal names the uncertain attempt"
  assert_eq 1 "$(count_req POST)" "confirming the window cannot send a second POST while the attempt is uncertain"
  run_in "$P/pradera" review
  assert_in "$OUT" "publish unconfirmed" "review exposes the uncertainty"
  assert_eq 1 "$(state_q '.ops | length')" "the attempt keeps its identity"
  TRACK_NOW_T="$(tstamp 09:36:00)" run_in "$P/pradera" review "$id" --part "Data Consulting" 09:00 09:10
  assert_eq 1 "$RC" "a part decision is refused too"
  assert_eq 1 "$(count_req POST)" "a second decision sends nothing either"
  run_in "$P/pradera" add --start 2026-12-03T09:10:00-03:00 --stop 2026-12-03T09:20:00-03:00 --confirm-overlap deadbeef
  assert_eq 1 "$RC" "add over the uncertain interval is refused"
  assert_in "$ERR" "unanswered" "add names the uncertain attempt"
  assert_eq 1 "$(count_req POST)" "add sent nothing"

  sim __unhide
  sync_at 09:40:00
  assert_eq 0 "$RC" "the entry is visible"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "one entry of 1800 seconds"
  assert_eq 1 "$(sim_entries | jq '[.[] | select(.id == 41)] | length')" "it is entry 41"
  assert_eq '{}' "$(state_q '.ops // {}')" "the attempt is reconciled"
  assert_eq '[]' "$(uncertain_q)" "nothing is left in review"
  assert_eq 1 "$(count_req POST)" "still one POST"

  # Control: a 429 before the write is provably absent, so the retry goes out.
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __failpost
  sync_at 09:31:00
  assert_eq 2 "$(count_req POST)" "the refused POST and its retry"
  assert_eq 1 "$(sim_entries | jq length)" "one entry"
}

# confirmed_totals NOW DURATION MONEY WHEN: the mirror, the internal report and the allowance of Oakteam agree.
confirmed_totals() {
  TRACK_NOW_T="$(tstamp "$1")" run_in "$P/pradera" report espelho --client Oakteam --day 2026-12-03
  assert_in "$OUT" "Total: $2" "$4: the mirror"
  TRACK_NOW_T="$(tstamp "$1")" run_in "$P/pradera" report interno --client Oakteam --day 2026-12-03
  assert_in "$OUT" "Honorários confirmados: $3" "$4: the internal report"
  TRACK_NOW_T="$(tstamp "$1")" run_in "$P/pradera" allowance --client Oakteam --month 2026-12
  assert_in "$OUT" "Consumido (confirmado): $2" "$4: the allowance"
}

# overlap_discarded: Oakteam, remote at R$ 120/h with an allowance; the automatic 09:00-09:30 is published and
# audited against a phone entry of 09:20-09:40, then the review is discarded.
overlap_discarded() {
  reset_sim
  sync_config true
  jq '.rates = [{client_id: 11, modality: "remote", hourly: 120}] | .allowances = [{client_id: 11, hours: 10, thresholds: [100]}]' \
    "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 21 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sync_at 09:31:00
  sim __manual "{\"project_id\":${1:-21},\"start\":\"2026-12-03T12:20:00Z\",\"stop\":\"2026-12-03T12:40:00Z\",\"tags\":[\"remote\"]}"
  sync_at 09:45:00
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "the overlap is in review"
  [[ -n "${1:-}" ]] || confirmed_totals 09:46:00 "0h40m00s" 'R$ 80,00' "before the decision"
  TRACK_NOW_T="$(tstamp 09:50:00)" run_in "$P/pradera" review "$(review_id_q)" --discard
  assert_eq 0 "$RC" "discard"
  [[ -n "${1:-}" ]] || confirmed_totals 09:51:00 "0h40m00s" 'R$ 80,00' "after the discard"
}

test_ticket23_a_discarded_overlap_stays_out_of_the_totals_after_a_restart_and_the_recheck_window() {
  overlap_discarded
  TRACK_NOW_T="2026-12-05T10:00:00-03:00" run_in "$P/pradera" sync  # past the 24 h re-check window
  confirmed_totals 2026-12-05T10:01:00-03:00 "0h40m00s" 'R$ 80,00' "past the re-check window"
  assert_eq '[[1,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z"],[2,"2026-12-03T12:20:00Z","2026-12-03T12:40:00Z"]]' \
    "$(sim_entries | jq -c '[.[] | [.id, .start, .stop]]')" "both remote entries keep their IDs and times"
  assert_eq 1 "$(count_req POST)" "the CLI posted once"
}

test_ticket23_correcting_the_automatic_entry_does_not_discount_twice() {
  overlap_discarded
  sim __edit '{"id":1,"stop":"2026-12-03T12:20:00Z","duration":1200}'  # the person ends it at 09:20
  confirmed_totals 10:00:00 "0h40m00s" 'R$ 80,00' "after the correction"
  assert_eq 1 "$(wc -l <"$REQUEST_LOG.person" | tr -d ' ')" "the log records the person's edit"
  assert_eq 000 "$(count_req PUT)$(count_req PATCH)$(count_req DELETE)" "the CLI never changed a published entry"
  assert_eq 1 "$(count_req POST)" "the CLI posted once"
}

test_ticket23_extending_the_manual_entry_holds_only_the_current_intersection() {
  overlap_discarded
  sim __edit '{"id":2,"start":"2026-12-03T12:10:00Z","duration":1800}'  # the person extends the phone entry to 09:10-09:40
  confirmed_totals 10:00:00 "0h40m00s" 'R$ 80,00' "after extending the manual entry"
}

# orphan_state START END: a window in review and the unanswered attempt of that interval (project 22), plus an interval to publish.
orphan_state() {
  write_state "$(jq -nc --arg a "$1" --arg b "$2" '{activity: {closed: [{project_id: 22, start: "2026-12-03T12:00:00Z", end: "2026-12-03T12:30:00Z", reason: "pause"}],
    uncertain: [{project_id: 22, start: $a, end: $b, reason: "publish unconfirmed (no answer, entry not found); check Toggl", other_project_ids: []}]},
    ops: {orphan: {project_id: 22, start: $a, stop: $b, uncertain: true, created_with: "dotfiles-track"}}}')"
}

test_ticket23_an_old_unanswered_attempt_is_read_apart_and_discard_ends_it() {
  reset_sim
  sync_config true
  orphan_state 2026-11-12T12:00:00Z 2026-11-12T12:30:00Z
  sync_at 09:31:00
  assert_eq 0 "$RC" "sync"
  assert_eq 1 "$(jq -s '[.[] | select(.method == "GET" and (.path | contains("start_date=2026-11-12T12%3A00%3A00Z&end_date=2026-11-12T12%3A30%3A00Z")))] | length' "$REQUEST_LOG")" \
    "the old attempt has its own short read"
  assert_eq 1 "$(jq -s '[.[] | select(.method == "GET" and (.path | contains("start_date=2026-11-26T12%3A00%3A00Z")))] | length' "$REQUEST_LOG")" \
    "the main read does not reach back to it"
  assert_eq 1 "$(count_req POST)" "the pending interval is published"
  : >"$REQUEST_LOG"
  TRACK_NOW_T="$(tstamp 09:40:00)" run_in "$P/pradera" review "$(review_id_q)" --discard
  assert_eq 0 "$RC" "discard"
  assert_eq '{}' "$(state_q '.ops // {}')" "the person's decision ends the attempt"
  sync_at 09:50:00
  assert_eq 0 "$(jq -s '[.[] | select(.path | contains("2026-11-12"))] | length' "$REQUEST_LOG")" "the attempt is not read again"
}

test_ticket23_adopting_twice_never_duplicates_the_interval() {
  local snippet="$TEST_ROOT_REAL/adopt.py"
  cat >"$snippet" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
op = {"project_id": 22, "start": "2026-12-03T12:00:00Z", "stop": "2026-12-03T12:30:00Z"}
state = {"activity": {"closed": [], "uncertain": []}, "ops": {"i": dict(op, uncertain=True)}}
mod.adopt(state, "i", op, 41)
mod.adopt(state, "i", op, 41)
print(len(state["activity"]["closed"]), state["activity"]["closed"][0]["sent"])
PY
  assert_eq "1 41" "$(python3 -B -I "$snippet" "$TRACK_SOURCE")" "one interval, published as 41"
}

test_ticket23_adopt_never_undoes_a_concurrent_discard() {
  local snippet="$TEST_ROOT_REAL/adopt-discard.py"
  cat >"$snippet" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
op = {"project_id": 22, "start": "2026-12-03T12:00:00Z", "stop": "2026-12-03T12:30:00Z"}
state = {"activity": {"closed": [], "uncertain": []}, "ops": {}}  # `review --discard` ended the attempt meanwhile
mod.adopt(state, "i", op, 41)
print(len(state["activity"]["closed"]))
state = {"activity": {"closed": [], "uncertain": []}, "ops": {"i": dict(op)}}  # an op that is no longer uncertain
mod.adopt(state, "i", op, 41)
print(len(state["activity"]["closed"]))
PY
  assert_eq "0 0" "$(python3 -B -I "$snippet" "$TRACK_SOURCE" | tr '\n' ' ' | sed 's/ $//')" "a discarded attempt is not adopted back"
}

test_ticket23_two_discarded_published_entries_hold_their_overlap_once() {
  local snippet="$TEST_ROOT_REAL/held-twice.py"
  cat >"$snippet" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
entries = [{"id": 1, "start": "2026-12-03T12:00:00Z", "stop": "2026-12-03T12:30:00Z"},
           {"id": 2, "start": "2026-12-03T12:20:00Z", "stop": "2026-12-03T12:40:00Z"}]
state = {"discarded": [{"sent": 1, "contested": []}, {"sent": 2, "contested": []}]}
held = mod.held_spans(state, entries)
print(sorted((k, len(v)) for k, v in held.items()))
PY
  assert_eq "[(1, 1)]" "$(python3 -B -I "$snippet" "$TRACK_SOURCE")" "the shared 09:20-09:30 is held by one entry only"
}

test_ticket23_a_moved_manual_entry_holds_only_the_time_it_still_crosses() {
  overlap_discarded
  sim __edit '{"id":2,"start":"2026-12-03T12:25:00Z","duration":900}'  # the person moves the phone entry to 09:25-09:40
  confirmed_totals 10:00:00 "0h40m00s" 'R$ 80,00' "after moving the manual entry"
}

test_ticket23_a_discarded_overlap_is_not_a_local_estimate_in_the_allowance() {
  overlap_discarded 22  # the overlapping phone entry belongs to another client: it never covers the estimate
  TRACK_NOW_T="$(tstamp 09:52:00)" run_in "$P/pradera" allowance --client Oakteam --month 2026-12
  assert_not_in "$OUT" "Estimativa local" "the discarded time is not estimated"
}

# ---------------------------------------------------------------- ticket 11: idle stop and restart

# start_at TIME [DIR]: `track start` at a synthetic instant. tick_at TIME: the LaunchAgent's `track tick`, which runs
# from "/" in real life, so any directory will do. agent_at TIME: a PostToolUse/Stop hook signal from SIG_DIR.
start_at() { TRACK_NOW_T="$(tstamp "$1")" run_in "${2:-$P/pradera}" start; }
tick_at() { TRACK_NOW_T="$(tstamp "$1")" run_in "$TEST_HOME" tick; }
agent_at() { sig "$1" claude agent /dev/ttys053; }
quiet() { : >"$REQUEST_LOG"; : >"$NOTIFY_LOG"; }

test_ticket11_an_idle_timer_stops_at_its_last_activity_and_the_next_tick_is_silent() {
  reset_sim
  sync_config true
  start_at 09:00:00
  assert_eq 0 "$RC" "start"
  agent_at 09:10:00
  agent_at 09:20:00
  quiet
  tick_at 09:29:00
  assert_eq 0 "$RC" "tick before the limit"
  assert_eq 0 "$(request_count)" "nine idle minutes cost no request"
  tick_at 09:31:00
  assert_eq 0 "$RC" "tick after the limit"
  assert_eq 1 "$(mutations)" "one mutation"
  assert_eq 1 "$(count_req PUT)" "an explicit-end update, not the now-stamped stop"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "the stop is the last activity, 09:20"
  assert_in "$NOTIFY_LOG" "09:20:00" "the local notice carries the time"
  assert_eq null "$(state_q '.cli_timer // null')" "the timer is no longer ours"
  : >"$REQUEST_LOG"
  tick_at 09:32:00
  assert_eq 0 "$RC" "second tick"
  assert_eq 0 "$(request_count)" "a second tick makes no request"
  assert_eq 1 "$(wc -l <"$NOTIFY_LOG" | tr -d ' ')" "one notice only"
}

test_ticket11_only_activity_in_the_timers_root_keeps_it_alive() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:05:00
  SIG_DIR="$P/birchco" agent_at 09:10:00   # another mapped root
  SIG_DIR="$TEST_HOME" agent_at 09:12:00   # outside every root
  quiet
  tick_at 09:20:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z",300]]' "$(track_entries)" "the stop is 09:05, the last signal in the root"
  assert_eq 1 "$(mutations)" "one mutation"
}

test_ticket11_an_agent_signal_never_opens_an_interval() {
  reset_sim
  sync_config true
  agent_at 09:00:00
  agent_at 09:05:00
  assert_eq 0 "$RC" "the signal is accepted"
  no_interval || fail "an agent signal opened a block"
  assert_eq null "$(state_q '.activity.candidates // null')" "and it is not even a candidate"
}

test_ticket11_activity_after_an_idle_stop_restarts_the_timer_once_and_says_so() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  tick_at 09:31:00
  quiet
  sig 10:00:00 claude prompt /dev/ttys053
  assert_eq 0 "$(request_count)" "the hook itself never reaches the provider"
  tick_at 10:00:30
  assert_eq 0 "$RC" "tick"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200],[22,"2026-12-03T13:00:00Z",null,-1]]' "$(track_entries)" \
    "a new timer in the same project, started at the activity"
  assert_in "$NOTIFY_LOG" "10:00:00" "the restart is announced with its time"
  sig 10:01:00 claude prompt /dev/ttys053
  tick_at 10:01:30
  assert_eq 1 "$(count_req POST)" "a second signal creates no other timer"
  assert_eq 1 "$(wc -l <"$NOTIFY_LOG" | tr -d ' ')" "one notice"
}

test_ticket11_a_restart_whose_answer_was_lost_is_adopted_not_repeated() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:25:00
  sig 10:00:00 claude prompt /dev/ttys053
  quiet
  sim __drop
  tick_at 10:00:30
  assert_eq 1 "$RC" "the answer to the start was lost"
  tick_at 10:06:00
  assert_eq 0 "$RC" "the first tick after the cooldown adopts the entry it can see"
  tick_at 10:07:00
  assert_eq 1 "$(count_req POST)" "one start in all"
  assert_eq null "$(state_q '.idle_stop // null')" "the restart is over for good"
  assert_eq 1 "$(wc -l <"$NOTIFY_LOG" | tr -d ' ')" "announced once"
}

test_ticket11_a_manual_end_is_never_undone_by_activity() {
  local how
  for how in stop pause switch; do
    reset_sim
    sync_config true
    start_at 09:00:00
    agent_at 09:10:00
    tick_at 09:25:00   # idle stop first, so only the person's command can have ended what follows
    case "$how" in
      stop) TRACK_NOW_T="$(tstamp 09:26:00)" run_in "$P/pradera" stop ;;
      pause) TRACK_NOW_T="$(tstamp 09:26:00)" run_in "$P/pradera" pause ;;
      switch) TRACK_NOW_T="$(tstamp 09:26:00)" run_in "$P/pradera" switch --project "Platform Engineering" ;;
    esac
    assert_eq null "$(state_q '.idle_stop // null')" "$how forgets the idle stop"
    quiet
    agent_at 10:00:00
    tick_at 10:00:30
    assert_eq 0 "$(count_req POST)" "$how: an agent's activity starts nothing (a switch's own timer may idle out)"
  done
  # A timer the person stops while it runs is no idle stop either.
  reset_sim
  sync_config true
  start_at 09:00:00
  TRACK_NOW_T="$(tstamp 09:05:00)" run_in "$P/pradera" stop
  quiet
  agent_at 10:00:00
  tick_at 10:00:30
  assert_eq 0 "$(request_count)" "after track stop, an agent's activity and ticks cost nothing"
}

test_ticket11_a_timer_track_did_not_start_is_never_stopped_or_restarted() {
  reset_sim
  sync_config true
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z"}'
  agent_at 09:10:00
  quiet
  tick_at 12:00:00
  assert_eq 0 "$(request_count)" "a phone timer is not ours: nothing to do, no request"
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:25:00
  sim __manual '{"project_id":22,"start":"2026-12-03T13:00:00Z"}'  # the phone starts one after our stop
  quiet
  sig 10:05:00 claude prompt /dev/ttys053
  tick_at 10:06:00
  assert_eq 0 "$(mutations)" "the foreign timer is neither stopped nor does ours restart"
  assert_eq '"manual"' "$(state_q .external.kind)" "ticket 10's block applies"
  tick_at 12:00:00
  assert_eq 0 "$(mutations)" "still untouched"
}

test_ticket11_observation_and_a_quota_wait_cost_no_request_and_the_stop_waits_for_the_reset() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sync_config false   # the person turned writing off with the timer running
  quiet
  tick_at 09:31:00
  assert_eq 0 "$RC" "observation tick"
  assert_eq 0 "$(request_count)" "writing off: the preview costs no request"
  assert_in "$OUT" "observation: the timer would stop at 09:20:00" "the preview says when"
  assert_eq 'null' "$(sim_entries | jq -c '.[0].stop')" "the timer still runs"
  sync_config true
  sim "__fail?code=402&reset=3600"
  status_at 09:25:00   # the 402 records a wait until 10:25
  sim "__fail?code=off"
  quiet
  tick_at 09:31:00
  assert_eq 0 "$(request_count)" "inside the quota wait there is no request"
  tick_at 10:24:00
  assert_eq 0 "$(request_count)" "still inside it"
  tick_at 10:26:00
  assert_eq 1 "$(count_req PUT)" "the first tick after the reset stops it"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "still ending at the last activity, 09:20"
}

test_ticket11_a_lost_answer_to_the_stop_is_settled_by_a_read_never_by_a_second_stop() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  quiet
  sim __drop
  tick_at 09:31:00
  assert_eq 1 "$RC" "the answer was lost"
  assert_eq 1 "$(count_req PUT)" "one update was sent"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "and it landed"
  local n
  n=$(request_count)
  tick_at 09:33:00
  assert_eq "$n" "$(request_count)" "inside the cooldown the failed tick costs nothing"
  tick_at 09:37:00
  assert_eq 0 "$RC" "the first tick after the cooldown settles it"
  assert_eq 1 "$(count_req PUT)" "no second update"
  assert_eq 0 "$(count_req POST)" "and no restart without activity"
  assert_eq true "$(state_q '.idle_stop.settled')" "recorded as settled"
  tick_at 09:38:00
  assert_eq 1 "$(count_req PUT)" "still one"
  assert_eq 0 "$(count_req POST)" "still no restart"
}

test_ticket11_a_stop_the_person_changed_meanwhile_is_not_ours_and_restarts_nothing() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sim __drop
  tick_at 09:31:00
  sim __edit '{"id":1,"stop":"2026-12-03T12:25:00Z","duration":1500}'  # the person moved the end on the web
  sig 09:33:00 claude prompt /dev/ttys053
  quiet
  tick_at 09:37:00
  assert_eq 0 "$RC" "the tick reads the entry"
  assert_eq null "$(state_q '.idle_stop // null')" "a stop that is not the recorded one is not ours: forgotten"
  assert_eq 0 "$(count_req POST)" "no restart"
  tick_at 09:50:00
  assert_eq 0 "$(count_req POST)" "still none"
}

test_ticket11_a_signal_after_a_long_silence_never_bills_the_silence() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sig 14:00:00 claude prompt /dev/ttys053   # the Mac slept; no tick ran in between
  assert_eq '"2026-12-03T12:20:00Z"' "$(state_q '.last_active["22"]')" "the silence is not activity"
  tick_at 14:00:30
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200],[22,"2026-12-03T17:00:00Z",null,-1]]' "$(track_entries)" \
    "stopped at 09:20 and restarted at 14:00"
}

test_ticket11_a_timer_from_before_the_upgrade_is_never_ended_before_the_tick_saw_it() {
  reset_sim
  sync_config true
  start_at 09:00:00
  jq 'del(.cli_timer.start, .last_active)' "$STATE_FILE" >"$STATE_FILE.new" && mv "$STATE_FILE.new" "$STATE_FILE"
  quiet
  tick_at 14:00:00
  assert_eq 0 "$(mutations)" "nothing to stop on the first sight"
  assert_eq '"2026-12-03T17:00:00Z"' "$(state_q '.last_active["22"]')" "the first sight is the reference"
  tick_at 14:05:00
  assert_eq 0 "$(mutations)" "still inside the limit"
  tick_at 14:11:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T17:00:00Z",18000]]' "$(track_entries)" "it ends at the first sight, never at its own start"
}

test_ticket11_a_failing_tick_waits_for_the_cooldown_and_keeps_the_error_type() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sim "__fail?code=400&methods=PUT"
  quiet
  tick_at 09:31:00
  assert_eq 1 "$RC" "the refused update fails the tick"
  assert_eq 1 "$(count_req PUT)" "one attempt"
  local n
  n=$(request_count)
  tick_at 09:32:00
  tick_at 09:35:00
  assert_eq "$n" "$(request_count)" "no request until the cooldown ends"
  status_at 09:35:30
  assert_in "$OUT" "tick: last run 09:35" "status shows the last run"
  assert_in "$OUT" "HTTP 400" "and its error"
  sim "__fail?code=off"
  tick_at 09:37:00
  assert_eq 0 "$RC" "after the cooldown it tries again"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "and stops at the last activity"
  # A quota answer to the restart's POST stays a quota wait.
  sig 10:00:00 claude prompt /dev/ttys053
  sim "__fail?code=402&reset=3600&methods=POST"
  tick_at 10:00:30
  assert_eq '"quota"' "$(state_q .access.cause)" "the wait is recorded as quota"
}

test_ticket11_a_manual_block_discards_the_chance_of_a_late_restart() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  tick_at 09:31:00
  sim __manual '{"project_id":22,"start":"2026-12-03T12:35:00Z"}'
  status_at 09:36:00
  assert_eq '"manual"' "$(state_q .external.kind)" "blocked"
  assert_eq null "$(state_q '.idle_stop // null')" "the block drops the idle stop"
  sig 09:40:00 claude prompt /dev/ttys053
  sim __edit '{"id":2,"stop":"2026-12-03T12:50:00Z","duration":900}'
  TRACK_NOW_T="$(tstamp 14:00:00)" run_in "$P/pradera" resume
  quiet
  tick_at 14:00:30
  assert_eq 0 "$(count_req POST)" "no retroactive timer from 09:40"
}

test_ticket11_a_restart_that_comes_too_late_is_dropped_with_a_notice() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  tick_at 09:31:00
  sig 10:00:00 claude prompt /dev/ttys053
  sim "__fail?code=402&reset=3600"
  status_at 10:01:00   # the quota wait runs until 11:01
  sim "__fail?code=off"
  quiet
  tick_at 11:05:00
  assert_eq 0 "$(count_req POST)" "an hour-old activity does not start a timer"
  assert_in "$NOTIFY_LOG" "track start" "the person is told how to start it"
  assert_eq null "$(state_q '.idle_stop // null')" "and the chance is gone"
}

test_ticket11_status_warns_when_the_idle_clock_has_not_run() {
  reset_sim
  sync_config true
  start_at 09:00:00
  status_at 09:03:00
  assert_in "$OUT" "tick: never ran" "a running timer with no tick on record"
  tick_at 09:04:00
  status_at 09:20:00
  assert_in "$OUT" "tick: last run 09:04" "the last run"
  assert_in "$OUT" "WARNING" "older than five minutes with a timer running"
}

test_ticket11_the_stop_keeps_every_field_of_the_entry_and_the_hook_spools_agent_signals() {
  reset_sim
  sync_config true
  start_at 09:00:00
  sim __edit '{"id":1,"tag_ids":[5],"billable":true,"description":"Work"}'
  agent_at 09:10:00
  agent_at 09:10:10
  assert_eq '"2026-12-03T12:10:00Z"' "$(state_q '.last_active["22"]')" "last_active is rewritten only after 30 s"
  agent_at 09:10:40
  assert_eq '"2026-12-03T12:10:40Z"' "$(state_q '.last_active["22"]')" "and then it moves"
  local bg
  python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)
fcntl.flock(fd, fcntl.LOCK_EX)
time.sleep(2)' "$(dirname -- "$STATE_FILE")/lock" &
  bg=$!
  sleep 0.5
  agent_at 09:12:00
  wait "$bg"
  assert_in "$(dirname -- "$STATE_FILE")/spool" '"kind": "agent"' "a busy lock spools the agent signal"
  quiet
  tick_at 09:30:00
  jq -s -e '.[] | select(.method == "PUT") | .body | .tag_ids == [5] and .billable == true and .description == "Work" and .workspace_id == 1000 and .project_id == 22 and has("tags")' "$REQUEST_LOG" >/dev/null \
    || fail "the update dropped a field of the entry"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:12:00Z",720]]' "$(track_entries)" "the spooled signal counted: the stop is 09:12"
}

test_ticket11_a_restart_entry_the_person_stopped_after_a_lost_answer_is_not_started_again() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:25:00
  sig 10:00:00 claude prompt /dev/ttys053
  sim __drop
  tick_at 10:00:30
  assert_eq 1 "$RC" "the answer to the restart was lost"
  sim __edit '{"id":2,"stop":"2026-12-03T13:03:00Z","duration":180}'  # the entry exists; the person stopped it on the phone
  quiet
  tick_at 10:06:00
  assert_eq 0 "$(count_req POST)" "no second timer"
  assert_eq null "$(state_q '.idle_stop // null')" "the restart is dropped"
  assert_eq null "$(state_q '.pending // null')" "with its pending record"
}

test_ticket11_an_entry_that_is_not_ours_to_read_is_not_ours() {
  local code
  for code in 404 403; do
    reset_sim
    sync_config true
    start_at 09:00:00
    agent_at 09:10:00
    sim __drop
    tick_at 09:31:00
    sim "__fail?code=$code&methods=GET&skip=1&n=1"
    tick_at 09:37:00
    assert_eq 0 "$RC" "$code: the tick ends quietly"
    assert_eq null "$(state_q '.idle_stop // null')" "$code: not ours, forgotten"
    assert_eq null "$(state_q '.cli_timer // null')" "$code: and the timer is not ours either"
    assert_eq null "$(state_q '.access // null')" "$code: no credential or review wait is recorded"
  done
}

test_ticket11_a_refused_update_tells_the_person_and_never_blocks_the_sync() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:25:00
  sig 10:00:00 claude prompt /dev/ttys053
  sim "__fail?code=400&methods=POST"
  quiet
  tick_at 10:00:30
  assert_eq 1 "$RC" "the refused start fails the tick"
  assert_in "$NOTIFY_LOG" "check Toggl" "the person is told once"
  assert_eq null "$(state_q '.pending // null')" "no pending start"
  assert_eq null "$(state_q '.idle_stop // null')" "no later restart"
  assert_eq null "$(state_q '.access // null')" "the sync's own wait is untouched"
  assert_eq true "$(state_q '.tick_wait != null')" "the tick has its own wait"
  local n
  n=$(request_count)
  tick_at 10:02:00
  assert_eq "$n" "$(request_count)" "and it keeps to it"
}

test_ticket11_a_manual_block_still_lets_the_tick_stop_our_own_idle_timer() {
  reset_sim
  sync_config true
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z"}'
  status_at 09:05:00
  assert_eq '"manual"' "$(state_q .external.kind)" "blocked by the phone's timer"
  sim __edit '{"id":1,"stop":"2026-12-03T12:10:00Z","duration":600}'
  start_at 09:12:00
  assert_eq 0 "$RC" "the person starts their own timer"
  agent_at 09:13:00
  quiet
  tick_at 09:30:00
  assert_eq '[[22,"2026-12-03T12:12:00Z","2026-12-03T12:13:00Z",60]]' "$(track_entries)" "it is stopped at its last activity"
  sig 10:00:00 claude prompt /dev/ttys053
  tick_at 10:00:30
  assert_eq 1 "$(count_req PUT)" "no restart while blocked"
  assert_eq 0 "$(count_req POST)" "no start"
}

test_ticket11_the_30_second_throttle_never_stops_before_the_limit_of_real_silence() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:10:20   # not written down: less than 30 s after the last one
  quiet
  tick_at 09:20:10
  assert_eq 0 "$(mutations)" "590 s after the real last activity"
  tick_at 09:21:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z",600]]' "$(track_entries)" "the end is the recorded last activity"
}

test_ticket11_auto_disable_says_the_idle_clock_stays_on() {
  reset_sim
  sync_config true
  run_in "$P/pradera" auto disable
  assert_in "$OUT" "idle stop and restart" "the message names what stays active"
}

# racing LABEL_A LABEL_B: runs the first command in the background (its provider read is delayed, so it holds the state
# lock) and the second 0.5 s later; each keeps its own output files.
test_ticket11_a_tick_racing_a_stop_a_signal_or_a_sync_never_stops_twice_or_restarts_after_a_manual_stop() {
  local o="$TEST_ROOT_REAL/race" bg
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sim "__delay?s=1.5"
  (OUT="$o.1" ERR="$o.1e"; tick_at 09:31:00) &
  bg=$!
  sleep 0.5
  (OUT="$o.2" ERR="$o.2e"; TRACK_NOW_T="$(tstamp 09:31:10)" run_in "$P/pradera" stop)
  wait "$bg"
  sim "__delay?s=0"
  assert_eq 1 "$(count_req PUT)" "the tick stopped it once"
  assert_eq 0 "$(count_req PATCH)" "the later stop found nothing to stop"
  quiet
  agent_at 10:00:00
  tick_at 10:00:30
  assert_eq 0 "$(count_req POST)" "no restart after the person's stop"

  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sim "__delay?s=1.5"
  (OUT="$o.1" ERR="$o.1e"; TRACK_NOW_T="$(tstamp 09:31:00)" run_in "$P/pradera" stop) &
  bg=$!
  sleep 0.5
  (OUT="$o.2" ERR="$o.2e"; tick_at 09:31:10)
  wait "$bg"
  sim "__delay?s=0"
  assert_eq 1 "$(count_req PATCH)" "the person's stop went first"
  assert_eq 0 "$(count_req PUT)" "so the tick has nothing to stop"
  quiet
  agent_at 10:00:00
  tick_at 10:00:30
  assert_eq 0 "$(count_req POST)" "and nothing restarts"

  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  sim "__delay?s=1.5"
  (OUT="$o.1" ERR="$o.1e"; tick_at 09:31:00) &
  bg=$!
  sleep 0.5
  (OUT="$o.2" ERR="$o.2e"; sig 09:31:10 claude prompt /dev/ttys053; sync_at 09:31:11)
  wait "$bg"
  sim "__delay?s=0"
  tick_at 09:32:00
  assert_eq 1 "$(count_req PUT)" "one stop, however the signal and the sync interleave"
  assert_eq 2 "$(count_req POST)" "the start and one restart, for the activity the tick could not see"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200],[22,"2026-12-03T12:31:10Z",null,-1]]' "$(track_entries)" "the new timer starts at that activity"
}

test_ticket11_session_start_names_the_running_timer_of_its_root_without_the_network() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  quiet
  TRACK_NOW_T="$(tstamp 09:15:00)" run_in "$P/pradera/nested" context --source claude
  assert_eq 0 "$RC" "context"
  assert_in "$OUT" "Pradera / Data Consulting" "the project"
  assert_in "$OUT" "09:00" "and the start"
  assert_eq 1 "$(wc -l <"$OUT" | tr -d ' ')" "one line"
  assert_eq 0 "$(request_count)" "no request"
  TRACK_NOW_T="$(tstamp 09:15:00)" run_in "$P/birchco" context --source claude
  assert_eq "" "$(<"$OUT")" "another root: nothing"
  TRACK_NOW_T="$(tstamp 09:15:00)" run_in "$TEST_HOME" context --source codex
  assert_eq "" "$(<"$OUT")" "outside every root: nothing"
  tick_at 09:25:00
  TRACK_NOW_T="$(tstamp 09:26:00)" run_in "$P/pradera" context --source claude
  assert_not_in "$OUT" "has been running" "after the idle stop: no running timer"
  assert_in "$OUT" "describe --propose" "but the block that ended waits for a description"
  assert_eq 0 "$RC" "never fails"
  printf '{broken' >"$STATE_FILE"
  TRACK_NOW_T="$(tstamp 09:27:00)" run_in "$P/pradera" context --source claude
  assert_eq 0 "$RC" "a corrupt state is silent too"
  assert_eq "" "$(<"$OUT")$(<"$ERR")" "and prints nothing"
}

test_ticket11_the_launch_agent_runs_track_tick_every_minute_and_holds_no_secret() {
  local plist="$SOURCE_REPO/track/Library/LaunchAgents/dev.dotfiles.track-tick.plist"
  [[ -f "$plist" ]] || fail "the LaunchAgent is not in the track package"
  python3 -I - "$plist" <<'PY' || fail "the LaunchAgent differs from the contract"
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
assert d["Label"] == "dev.dotfiles.track-tick", d["Label"]
assert d["StartInterval"] == 60
assert d["ProgramArguments"][-1].endswith('track" tick'), d["ProgramArguments"]
assert "token" not in open(sys.argv[1]).read().lower()
assert d["StandardOutPath"] == d["StandardErrorPath"] == "/dev/null"
PY
}

# ---------------------------------------------------------------- ticket 24: the description of each block

# describe_at TIME ARGS...: `track describe` in the pradera root at a synthetic instant.
describe_at() { TRACK_NOW_T="$(tstamp "$1")" run_in "${SIG_DIR:-$P/pradera}" describe "${@:2}"; }
entry_text() { sim_entries | jq -r --argjson id "$1" '.[] | select(.id == $id) | .description'; }

test_ticket24_a_description_confirmed_while_running_rides_the_stop() {
  reset_sim
  sync_config true
  start_at 09:00:00
  quiet
  describe_at 09:30:00 --propose "Revisão da política de admissão"
  assert_eq 0 "$RC" "propose"
  assert_in "$OUT" "Revisão da política de admissão" "the proposal is printed"
  assert_in "$OUT" "track confirm" "with the command that confirms it"
  assert_eq 0 "$(request_count)" "a proposal costs no request"
  describe_at 09:31:00 --confirm
  assert_eq 0 "$RC" "confirm"
  assert_eq 0 "$(request_count)" "a confirmation while the timer runs costs no request"
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" stop
  assert_eq 0 "$RC" "stop"
  assert_eq 1 "$(mutations)" "one mutation"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T13:00:00Z",3600]]' "$(track_entries)" "the end is 10:00"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "and the confirmed description rode along"
}

test_ticket24_the_command_refuses_secrets_long_or_multiline_text_without_recording_it() {
  reset_sim
  sync_config true
  start_at 09:00:00
  quiet
  local long bad ok="Revisão da política de admissão"
  long="$(printf 'abcdefg %.0s' $(seq 15))x"
  for bad in "$long" $'duas\nlinhas' "chave AKIAIOSFODNN7EXAMPLE" "role arn:aws:iam::1234:role/x" "conta 123456789012 migrada" \
    "falei com ana@exemplo.com" "clone https://usuario:senha@host.example/repo" "password=hunter2" \
    "hash 0123456789abcdef0123456789abcdef01234567" "ghp_abcdefghijklmnopqrstuvwxyz0123456789" \
    "conta 1234-5678-9012 migrada" "conta 1234 5678 9012" "host 10.1.2.3" "host 172.20.5.5" "host 192.168.0.9" "host 127.0.0.1" \
    "serviço db.internal" "api.ns.svc.cluster.local" "impressora.local" "pwd: abc" "pass=abc123" "senha abc123" "senha: x1y2"; do
    describe_at 09:30:00 --propose "$bad"
    assert_eq 1 "$RC" "a proposal is refused: ${bad:0:30}"
    assert_not_in "$ERR" "$bad" "the refusal never repeats the text"
    describe_at 09:31:00 --confirm --text "$bad"
    assert_eq 1 "$RC" "an edited text is refused too: ${bad:0:30}"
  done
  assert_eq null "$(state_q '.blocks // null')" "nothing was recorded"
  assert_eq 0 "$(request_count)" "and nothing was sent"
  describe_at 09:30:00 --propose "$(printf 'abcdefg %.0s' $(seq 15))"
  assert_eq 0 "$RC" "exactly 120 characters pass"
  describe_at 09:31:00 --propose "$ok"
  assert_eq 0 "$RC" "a plain sentence passes"
  describe_at 09:32:00 --propose "Ajuste em 2026-12-09 10:00 do plano 172.32 e a senha do cliente"
  assert_eq 0 "$RC" "a date, a version-like number and the word senha alone pass"
}

test_ticket24_an_idle_stop_carries_a_description_confirmed_before_it_in_the_same_update() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  agent_at 09:20:00
  describe_at 09:25:00 --propose "Revisão da política de admissão"
  describe_at 09:26:00 --confirm
  quiet
  tick_at 09:31:00
  assert_eq 1 "$(mutations)" "one mutation: the stop with the text"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "the end is the last activity"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "and the confirmed description is on it"
  quiet
  describe_at 09:40:00 --propose "outra"
  assert_eq 1 "$RC" "nothing is left to describe"
  assert_eq 0 "$(mutations)" "and no request is made for it"
}

test_ticket24_an_idle_block_without_a_proposal_is_pending_and_one_update_carries_only_its_description() {
  reset_sim
  sync_config true
  start_at 09:00:00
  sim __edit '{"id":1,"tags":["remote"]}'
  agent_at 09:10:00
  agent_at 09:20:00
  tick_at 09:31:00
  status_at 09:32:00
  assert_in "$OUT" "no description yet" "status shows the pending block"
  TRACK_NOW_T="$(tstamp 09:33:00)" run_in "$P/pradera" context --source claude
  assert_in "$OUT" "describe --propose" "the session context asks for a proposal"
  assert_in "$OUT" "never confirm" "and says the person confirms"
  TRACK_NOW_T="$(tstamp 09:33:00)" run_in "$P/pradera" context --pending --source claude
  assert_in "$OUT" "describe --propose" "the prompt hook prints the same pending line"
  TRACK_NOW_T="$(tstamp 09:33:00)" run_in "$P/birchco" context --pending --source claude
  assert_eq "" "$(<"$OUT")" "another project: nothing"
  quiet
  describe_at 09:40:00 --propose "Revisão da política de admissão"
  assert_eq 0 "$(request_count)" "a proposal costs no request"
  assert_eq "Consultoria de infraestrutura" "$(entry_text 1)" "an unconfirmed proposal changes nothing"
  status_at 09:41:00
  assert_in "$OUT" "awaiting confirmation" "status shows the proposal"
  TRACK_NOW_T="$(tstamp 09:33:00)" run_in "$P/pradera" context --pending --source claude
  assert_eq "" "$(<"$OUT")" "a proposed block is not asked for again"
  quiet
  describe_at 09:42:00 --confirm
  assert_eq 0 "$RC" "confirm"
  assert_eq 2 "$(request_count)" "a read of the entry and one update"
  assert_eq 1 "$(count_req PUT)" "an update"
  jq -s -e '.[] | select(.method == "PUT") | .body | .description == "Revisão da política de admissão" and .start == "2026-12-03T12:00:00Z" and .stop == "2026-12-03T12:20:00Z" and .project_id == 22 and .tags == ["remote"]' "$REQUEST_LOG" >/dev/null \
    || fail "the update must carry the description and keep start, end, project and tags"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "the entry keeps its times"
  status_at 09:43:00
  assert_not_in "$OUT" "description:" "nothing pending after it landed"
}

test_ticket24_an_entry_that_is_not_track_own_is_never_described() {
  reset_sim
  sync_config true
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z"}'
  quiet
  describe_at 09:30:00 --propose "Revisão da política de admissão"
  assert_eq 1 "$RC" "a timer from the phone or the web has no block of ours"
  describe_at 09:31:00 --confirm --text "Revisão da política de admissão"
  assert_eq 1 "$RC" "nor can a text be confirmed for it"
  describe_at 09:32:00 --confirm --text "Revisão da política de admissão" --id 1
  assert_eq 1 "$RC" "nor can its id be named"
  assert_eq 0 "$(request_count)" "no request at all"
  assert_eq false "$(sim_entries | jq '.[0] | has("description")')" "the entry is untouched"
  sim __reset
  write_state '{"activity":{"closed":[{"project_id":22,"start":"2026-12-03T12:00:00Z","end":"2026-12-03T12:30:00Z","reason":"pause"}]}}'
  sync_at 10:00:00
  quiet
  describe_at 10:01:00 --confirm --text "Revisão da política de admissão" --id 1
  assert_eq 1 "$RC" "an entry the sync published is out of reach"
  assert_eq 0 "$(request_count)" "with no request"
}

test_ticket24_a_proposal_that_was_not_confirmed_is_never_sent() {
  reset_sim
  sync_config true
  start_at 09:00:00
  describe_at 09:30:00 --propose "Revisão da política de admissão"
  quiet
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" stop
  assert_eq 0 "$(count_req PUT)" "the plain stop, no update"
  assert_eq 1 "$(count_req PATCH)" "as before"
  assert_not_in "$REQUEST_LOG" "Revisão" "the proposal is in no request"
  assert_eq "Consultoria de infraestrutura" "$(entry_text 1)" "the block keeps the mapped description"
  status_at 10:01:00
  assert_in "$OUT" "awaiting confirmation" "and it still waits for the person"
}

test_ticket24_a_confirmation_under_observation_or_a_quota_wait_is_local_and_sent_later() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:31:00
  sync_config false
  quiet
  describe_at 09:40:00 --propose "Revisão da política de admissão"
  describe_at 09:41:00 --confirm
  assert_eq 0 "$RC" "confirm in observation"
  assert_eq 0 "$(request_count)" "zero requests"
  assert_eq true "$(state_q '.blocks[0].confirmed')" "the confirmation is recorded"
  sync_config true
  tick_at 09:42:00
  assert_eq 1 "$(mutations)" "the next permitted tick sends it"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "only the confirmed text"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z",600]]' "$(track_entries)" "times kept"
  quiet
  tick_at 09:43:00
  assert_eq 0 "$(request_count)" "and nothing again"
  # a quota wait
  reset_sim
  sync_config true
  start_at 10:00:00
  agent_at 10:10:00
  tick_at 10:31:00
  write_state "$(jq -c '.access = {cause: "quota", since: "2026-12-03T13:40:00Z", until: "2026-12-03T14:30:00Z"}' "$STATE_FILE")"
  quiet
  describe_at 10:40:00 --propose "Reunião de alinhamento"
  describe_at 10:41:00 --confirm
  assert_eq 0 "$RC" "confirm during a quota wait"
  assert_eq 0 "$(request_count)" "zero requests"
  tick_at 10:50:00
  assert_eq 0 "$(request_count)" "the tick waits too"
  tick_at 11:31:00
  assert_eq 1 "$(mutations)" "after the reset: one update"
  assert_eq "Reunião de alinhamento" "$(entry_text 1)" "with the confirmed text"
}

test_ticket24_a_lost_answer_to_the_description_update_is_read_before_it_is_sent_again() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:31:00
  describe_at 09:40:00 --propose "Revisão da política de admissão"
  quiet
  sim __drop
  describe_at 09:41:00 --confirm
  assert_eq 1 "$RC" "the answer was lost"
  assert_eq 1 "$(count_req PUT)" "one update was sent"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "and it landed"
  describe_at 09:42:00 --confirm
  assert_eq 0 "$RC" "the retry"
  assert_eq 1 "$(count_req PUT)" "reads first and does not send it again"
  assert_in "$OUT" "already applied" "and says so"
  status_at 09:43:00
  assert_not_in "$OUT" "description:" "nothing pending"
}

# owed_block ID TEXT: a block of track's own that ended and whose description the person confirmed.
owed_block() { printf '{"id":%s,"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:10:00Z","text":"%s","confirmed":true}' "$1" "$2"; }
closed_manual() { sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:10:00Z"}'; }

test_ticket24_the_update_after_the_end_is_built_from_the_entry_as_it_is_now() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:31:00
  sim __edit '{"id":1,"tags":["remote"],"billable":true}'  # the person edits the entry after the end
  describe_at 09:40:00 --propose "Revisão da política de admissão"
  quiet
  describe_at 09:41:00 --confirm
  assert_eq 0 "$RC" "confirm"
  assert_eq 1 "$(mutations)" "one mutation"
  assert_eq GET "$(jq -s -r '.[0].method' "$REQUEST_LOG")" "the entry is read first"
  jq -s -e '.[] | select(.method == "PUT") | .body | .description == "Revisão da política de admissão" and .tags == ["remote"] and .billable == true and .stop == "2026-12-03T12:10:00Z"' "$REQUEST_LOG" >/dev/null \
    || fail "the update must be built from the entry as read, changing only the description"
}

test_ticket24_an_entry_that_cannot_be_read_marks_the_block_failed_and_is_never_resent() {
  reset_sim
  sync_config true
  write_state "{\"blocks\":[$(owed_block 999 "Revisão")]}"
  quiet
  tick_at 09:40:00
  assert_eq 0 "$(mutations)" "no update for an entry that is gone"
  status_at 09:41:00
  assert_in "$OUT" "could not apply" "status shows the failed block"
  quiet
  tick_at 09:50:00
  describe_at 09:51:00 --confirm
  assert_eq 0 "$(request_count)" "and nothing is tried again"
}

test_ticket24_a_refused_update_marks_the_block_failed_and_a_rejected_credential_does_not() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:31:00
  describe_at 09:40:00 --propose "Revisão"
  sim "__fail?code=403&n=1&methods=GET"
  quiet
  describe_at 09:41:00 --confirm
  assert_eq 1 "$RC" "a rejected credential is an error"
  assert_eq 'null' "$(state_q '.blocks[0].failed // null')" "never a failed block"
  assert_eq 'null' "$(state_q '.blocks[0].applied // null')" "and never applied"
  sim "__fail?code=off"
  sim "__fail?code=400&n=1&methods=PUT"
  describe_at 09:42:00 --confirm
  assert_eq 1 "$RC" "a refused update"
  assert_eq 'true' "$(state_q '.blocks[0].failed != null')" "marks the block failed"
  sim "__fail?code=off"
  quiet
  describe_at 09:43:00 --confirm
  assert_eq 0 "$(request_count)" "and it is not sent again"
  tick_at 09:50:00
  assert_eq 0 "$(request_count)" "not by the tick either"
  status_at 09:51:00
  assert_in "$OUT" "could not apply" "status shows it"
}

test_ticket24_one_failed_block_never_holds_the_others_nor_the_idle_clock_and_two_go_per_tick() {
  reset_sim
  sync_config true
  closed_manual
  closed_manual
  closed_manual
  write_state "{\"blocks\":[$(owed_block 999 a),$(owed_block 1 um),$(owed_block 2 dois),$(owed_block 3 tres)]}"
  quiet
  tick_at 09:40:00
  assert_eq 0 "$RC" "a failed description is not a failed tick"
  assert_eq 1 "$(mutations)" "the unreadable block and one more were handled"
  assert_eq um "$(entry_text 1)" "the readable one landed"
  assert_in "$NOTIFY_LOG" "não consegui aplicar a descrição" "the notice is about the description"
  assert_not_in "$NOTIFY_LOG" "parar ou retomar" "not about the timer"
  assert_eq null "$(state_q '.tick_wait // null')" "nothing holds the idle clock"
  tick_at 09:41:00
  assert_eq 3 "$(mutations)" "the next tick takes the other two"
  assert_eq "dois tres" "$(entry_text 2) $(entry_text 3)" "both landed"
}

test_ticket24_a_manual_block_holds_the_sending_of_descriptions() {
  reset_sim
  sync_config true
  closed_manual
  write_state "{\"external\":{\"kind\":\"manual\",\"since\":\"2026-12-03T12:00:00Z\",\"reason\":\"a manual timer is running\"},\"blocks\":[$(owed_block 1 um)]}"
  quiet
  tick_at 09:40:00
  assert_eq 0 "$(request_count)" "nothing is sent under a manual block"
}

test_ticket24_confirming_never_stops_a_timer_whose_stop_did_not_land() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  sim "__fail?code=0&n=1&methods=PUT"
  tick_at 09:31:00
  assert_eq 1 "$RC" "the idle stop was lost"
  describe_at 09:32:00 --propose "Revisão da política de admissão"
  assert_not_in "$OUT" "--id" "the running block is offered once"
  quiet
  describe_at 09:33:00 --confirm
  assert_eq 0 "$RC" "confirm"
  assert_eq 0 "$(request_count)" "the live timer is not touched"
  assert_in "$OUT" "stop that ends the timer" "it goes with the stop"
  tick_at 09:40:00
  assert_eq 1 "$(mutations)" "the next tick stops it once, with the text"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z",600]]' "$(track_entries)" "at the last activity"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "carrying the confirmed description"
}

test_ticket24_the_hook_asks_once_per_block_and_skip_dismisses_it() {
  reset_sim
  sync_config true
  start_at 09:00:00
  agent_at 09:10:00
  tick_at 09:31:00
  TRACK_NOW_T="$(tstamp 09:33:00)" run_in "$P/pradera" context --pending --source claude
  assert_in "$OUT" "describe --propose" "the first prompt asks"
  TRACK_NOW_T="$(tstamp 09:34:00)" run_in "$P/pradera" context --pending --source claude
  assert_eq "" "$(<"$OUT")" "the second prompt does not"
  TRACK_NOW_T="$(tstamp 09:35:00)" run_in "$P/pradera" context --source claude
  assert_in "$OUT" "describe --propose" "a new session asks again"
  describe_at 09:36:00 --skip
  assert_eq 0 "$RC" "skip"
  TRACK_NOW_T="$(tstamp 09:37:00)" run_in "$P/pradera" context --source claude
  assert_eq "" "$(<"$OUT")" "a skipped block is not asked for"
  status_at 09:38:00
  assert_not_in "$OUT" "description:" "nor listed"
}

test_ticket24_the_cut_of_old_blocks_never_drops_a_confirmed_description_still_owed() {
  reset_sim
  sync_config true
  start_at 09:00:00
  local list i
  list="$(owed_block 101 pendente)"
  for i in $(seq 102 120); do list+=",$(owed_block "$i" ok | jq -c '.applied = true')"; done
  write_state "$(jq -c --argjson b "[$list]" '.blocks = $b' "$STATE_FILE")"
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" stop
  assert_eq 0 "$RC" "stop"
  assert_eq 20 "$(state_q '.blocks | length')" "twenty are kept"
  assert_eq true "$(state_q '[.blocks[].id] | index(101) != null')" "the owed one stayed"
  assert_eq true "$(state_q '[.blocks[].id] | index(102) == null')" "the oldest applied one went"
}

test_ticket24_confirm_asks_for_an_id_when_two_proposals_wait_and_never_ignores_text() {
  reset_sim
  sync_config false
  write_state '{"blocks":[{"id":1,"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:10:00Z","text":"um","confirmed":false},{"id":2,"project_id":22,"start":"2026-12-03T13:00:00Z","stop":"2026-12-03T13:10:00Z","text":"dois","confirmed":false}]}'
  describe_at 09:40:00 --confirm
  assert_eq 1 "$RC" "two proposals: which one?"
  assert_in "$ERR" "--id" "the error says so"
  describe_at 09:41:00 --confirm --id 2 --text "dois editado"
  assert_eq 0 "$RC" "with an id"
  assert_eq '["dois editado"]' "$(state_q '[.blocks[] | select(.confirmed) | .text]')" "only that one"
  describe_at 09:42:00 --confirm --id 2 --text "outro"
  assert_eq 1 "$RC" "a text for a block that is already confirmed is not ignored"
  describe_at 09:43:00 --propose "x" --text "y"
  assert_eq 1 "$RC" "nor a text beside a proposal"
}

test_ticket24_track_confirm_asks_block_by_block_oldest_first() {
  reset_sim
  sync_config false
  write_state '{"blocks":[{"id":1,"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:10:00Z","text":"um","confirmed":false},{"id":2,"project_id":22,"start":"2026-12-03T13:00:00Z","stop":"2026-12-03T13:10:00Z","text":"dois","confirmed":false},{"id":3,"project_id":22,"start":"2026-12-03T14:00:00Z","stop":"2026-12-03T14:10:00Z","confirmed":false},{"id":4,"project_id":22,"start":"2026-12-03T15:00:00Z","stop":"2026-12-03T15:10:00Z","confirmed":false}]}'
  TRACK_NOW_T="$(tstamp 09:40:00)" run_in "$P/pradera" confirm </dev/null
  assert_eq 1 "$RC" "no terminal: an agent's shell cannot confirm"
  assert_eq '[]' "$(state_q '[.blocks[] | select(.confirmed) | .id]')" "and nothing was confirmed"
  printf '#!/bin/sh\nprintf "tres editado\\n" >"$1"\n' >"$STUBS/fake-editor"
  chmod +x "$STUBS/fake-editor"
  TRACK_TEST_TTY=1 EDITOR="$STUBS/fake-editor" TRACK_NOW_T="$(tstamp 09:41:00)" run_in "$P/pradera" confirm < <(printf '\npassword=hunter22\ndois editado\ne\ns\n')
  assert_eq 0 "$RC" "track confirm"
  assert_in "$OUT" "proposal: um" "the proposal is shown"
  assert_eq '[[1,"um"],[2,"dois editado"],[3,"tres editado"]]' "$(state_q '[.blocks[] | select(.confirmed) | [.id, .text]]')" \
    "Enter confirms, typed text replaces after a refused one, e edits in the editor"
  assert_eq '[4]' "$(state_q '[.blocks[] | select(.skipped) | .id]')" "s skips"
  assert_eq 0 "$(mutations)" "observation: nothing sent"
}

test_ticket24_pause_and_switch_carry_a_confirmed_description() {
  reset_sim
  sync_config true
  start_at 09:00:00
  describe_at 09:10:00 --propose "Revisão da política de admissão"
  describe_at 09:11:00 --confirm
  quiet
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" pause
  assert_eq 0 "$RC" "pause"
  assert_eq 1 "$(mutations)" "one mutation"
  assert_eq 1 "$(count_req PUT)" "the update carries the end and the text"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "on the entry"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T13:00:00Z",3600]]' "$(track_entries)" "ended at the pause"
  reset_sim
  sync_config true
  start_at 09:00:00
  describe_at 09:10:00 --propose "Revisão da política de admissão"
  describe_at 09:11:00 --confirm
  quiet
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" switch --project "Platform Engineering"
  assert_eq 0 "$RC" "switch"
  assert_eq 1 "$(count_req PUT)" "the old block ends with its text"
  assert_eq 1 "$(count_req POST)" "and the new one starts"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "on the old entry"
}

test_ticket24_a_stop_whose_answer_was_lost_is_settled_by_a_read_never_by_a_second_update() {
  reset_sim
  sync_config true
  start_at 09:00:00
  describe_at 09:10:00 --propose "Revisão da política de admissão"
  describe_at 09:11:00 --confirm
  sim __drop
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/pradera" stop
  assert_eq 1 "$RC" "the answer was lost"
  assert_eq "Revisão da política de admissão" "$(entry_text 1)" "but the entry was stopped with the text"
  quiet
  tick_at 10:40:00
  assert_eq 0 "$(mutations)" "no second update"
  assert_eq true "$(state_q '.blocks[0].applied')" "the block is settled as applied"
}

test_no_automatic_put_or_delete_in_the_whole_suite() {
  [[ ! -s "$REQUEST_LOG.putdel" ]] || fail "automation sent a PUT or DELETE: $(<"$REQUEST_LOG.putdel")"
}

# ---------------------------------------------------------------- a prompt opens a timer, the minimum length, tick.log

TICK_LOG="$(dirname -- "$STATE_FILE")/tick.log"
readonly TICK_LOG
prompt_at() { sig "$1" claude prompt /dev/ttys053; }
starts() { sim_entries | jq -c '[.[] | select(.created_with == "dotfiles-track") | .start]'; }

test_a_prompt_with_no_timer_opens_one_at_its_own_instant_and_an_agent_signal_never_does() {
  reset_sim
  sync_config true
  quiet
  agent_at 12:20:00
  tick_at 12:20:30
  assert_eq 0 "$(request_count)" "an agent working alone asks for nothing"
  prompt_at 12:26:00
  assert_eq 0 "$(request_count)" "the hook itself never reaches the provider"
  prompt_at 12:26:20
  tick_at 12:27:00
  assert_eq 0 "$RC" "tick"
  assert_eq '[[22,"2026-12-03T15:26:00Z",null,-1]]' "$(track_entries)" "one timer, started at the first prompt, not at the tick"
  assert_in "$NOTIFY_LOG" "started at 12:26:00" "and announced"
  assert_in "$TICK_LOG" "timer started at 12:26:00" "the decision is in the log"
  TRACK_NOW_T="$(tstamp 12:40:00)" run_in "$P/pradera" stop
  assert_eq 0 "$RC" "stop"
  sim __edit '{"id":1,"stop":"2026-12-03T15:40:00Z","duration":840}'  # the simulator stamps a stop with its own clock
  agent_at 12:41:00
  tick_at 12:41:30
  assert_eq 1 "$(count_req POST)" "the agent finishing after the stop reopens nothing"
  prompt_at 12:50:00
  tick_at 12:50:30
  assert_eq '["2026-12-03T15:26:00Z","2026-12-03T15:50:00Z"]' "$(starts)" "the next prompt after track stop opens a timer again"
  TRACK_NOW_T="$(tstamp 13:00:00)" run_in "$P/pradera" pause
  sim __edit '{"id":2,"stop":"2026-12-03T16:00:00Z","duration":600}'
  : >"$NOTIFY_LOG"
  prompt_at 13:05:00
  tick_at 13:05:30
  prompt_at 13:06:00
  tick_at 13:06:30
  assert_eq 2 "$(count_req POST)" "a pause holds until track resume"
  assert_eq 1 "$(grep -c 'track resume' "$NOTIFY_LOG")" "and the ignored prompt is told once"
  assert_in "$TICK_LOG" "opened no timer: track pause" "with its reason in the log"
}

test_a_prompt_never_opens_over_another_timer_in_observation_or_when_switched_off() {
  reset_sim
  sync_config true
  start_at 09:00:00
  quiet
  SIG_DIR="$P/birchco" prompt_at 09:05:00
  tick_at 09:05:30
  assert_eq 0 "$(request_count)" "a prompt in another root does not switch the running timer"
  assert_eq null "$(state_q '.idle_stop // null')" "and asks for nothing"

  reset_sim
  sync_config true
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z"}'
  quiet
  prompt_at 09:10:00
  tick_at 09:10:30
  assert_eq 0 "$(mutations)" "a phone timer owns the time: nothing is opened over it"
  assert_eq '"manual"' "$(state_q .external.kind)" "and the block applies"
  assert_in "$TICK_LOG" "track did not start it" "the foreign timer is in the log"
  : >"$REQUEST_LOG"
  prompt_at 09:12:00
  tick_at 09:12:30
  assert_eq 0 "$(request_count)" "under the block a prompt costs no request"

  reset_sim
  sync_config true
  jq '.auto_start = false' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  prompt_at 09:00:00
  tick_at 09:00:30
  assert_eq 0 "$(request_count)" "auto_start false: a prompt opens nothing"

  reset_sim
  sync_config false
  prompt_at 09:00:00
  tick_at 09:00:30
  assert_eq 0 "$(request_count)" "observation: no request"
  assert_eq null "$(state_q '.idle_stop // null')" "and no request kept for later"
  sync_config true
}

test_an_idle_stop_never_leaves_an_entry_shorter_than_the_minimum() {
  reset_sim
  sync_config true
  jq '.idle_seconds = 1200 | del(.min_seconds)' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  prompt_at 12:26:00
  agent_at 12:26:30
  tick_at 12:27:00
  quiet
  tick_at 12:47:30
  assert_eq 0 "$RC" "tick"
  assert_eq '[[22,"2026-12-03T15:26:00Z","2026-12-03T15:41:00Z",900]]' "$(track_entries)" "30 seconds of activity become 15 minutes"
  assert_in "$NOTIFY_LOG" "12:41:00, the minimum length" "and the notice says why"
  prompt_at 14:00:00
  tick_at 14:00:30
  agent_at 14:20:00
  tick_at 14:41:00
  assert_eq '[22,"2026-12-03T17:00:00Z","2026-12-03T17:20:00Z",1200]' "$(track_entries | jq -c '.[1]')" "a longer block still ends at its last activity"

  reset_sim
  sync_config true
  jq '.min_seconds = 3600' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  start_at 09:00:00
  tick_at 09:11:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z",600]]' "$(track_entries)" "a minimum over idle_seconds is held to it, never past the tick"
  status_at 09:12:00
  assert_in "$OUT" "min_seconds: limited to idle_seconds (600s)" "and status says so"
  sync_config true
}

test_a_timer_ended_in_the_provider_is_noticed_while_work_goes_on_and_the_next_prompt_opens_another() {
  reset_sim
  sync_config true
  jq 'del(.verify_seconds)' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  start_at 09:00:00
  agent_at 09:05:00
  quiet
  tick_at 09:05:30
  assert_eq 0 "$(request_count)" "under ten minutes: no read"
  agent_at 09:10:10
  tick_at 09:10:30
  assert_eq 1 "$(request_count)" "ten minutes of work: one read of the timer"
  assert_eq 0 "$(mutations)" "a running timer is left as it is"
  tick_at 09:11:30
  assert_eq 1 "$(request_count)" "and the next minute costs nothing"
  sim __edit '{"id":1,"stop":"2026-12-03T12:12:00Z","duration":720}'  # the person ends it in Toggl
  agent_at 09:15:00
  agent_at 09:20:40
  quiet
  tick_at 09:21:00
  assert_eq 1 "$(request_count)" "the next check reads it"
  assert_eq 0 "$(mutations)" "and touches nothing"
  assert_eq null "$(state_q '.cli_timer // null')" "the ended timer is no longer ours, long before the idle limit"
  assert_in "$TICK_LOG" "ended outside track" "and the log says so"
  prompt_at 09:22:00
  tick_at 09:22:30
  assert_eq '["2026-12-03T12:00:00Z","2026-12-03T12:22:00Z"]' "$(starts)" "the next prompt opens a new timer"
  reset_sim
  sync_config true
  jq 'del(.verify_seconds)' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  start_at 09:00:00
  agent_at 09:05:00
  tick_at 09:14:00
  quiet
  tick_at 09:15:00
  assert_eq 0 "$(request_count)" "no activity since the check: an idle minute costs no read"
  tick_at 09:16:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z",300]]' "$(track_entries)" "and the idle stop is what it was: idle_seconds after the last activity, ending at it"
  sync_config true
}

test_the_tick_log_is_private_bounded_and_names_a_failure_without_the_token() {
  reset_sim
  sync_config true
  prompt_at 09:00:00
  sim "__fail?code=500"
  tick_at 09:00:30
  assert_eq 1 "$RC" "the tick fails"
  sim "__fail?code=off"
  assert_in "$TICK_LOG" "request failed (Transient, server)" "the failure and its type"
  assert_not_in "$TICK_LOG" "$TOKEN" "no token"
  assert_eq "-rw-------" "$(ls -l "$TICK_LOG" | cut -c1-10)" "private"
  head -c 70000 /dev/zero | tr '\0' 'x' >>"$TICK_LOG"
  printf '\n' >>"$TICK_LOG"
  tick_at 09:40:00   # after the cooldown: the 40-minute-old prompt is dropped, with a line
  assert_in "$TICK_LOG" "too long ago" "a dropped start gives its reason"
  [[ "$(wc -c <"$TICK_LOG" | tr -d ' ')" -lt 65536 ]] || fail "the log grew past its limit"
  assert_eq "-rw-------" "$(ls -l "$TICK_LOG" | cut -c1-10)" "still private after the cut"
}

run_test() {
  CURRENT_TEST="$1"
  TEST_NUMBER=$((TEST_NUMBER + 1))
  [[ -z "${TEST_ONLY:-}" || "$2" == "$TEST_ONLY" ]] || return 0  # TEST_ONLY=test_function runs a single test
  SKIP_REASON=""
  "$2"
  wait_sync_idle  # a detached sync must not outlive its test and race the next reset
  if [[ -n "$SKIP_REASON" ]]; then
    printf 'ok %s - %s # SKIP %s\n' "$TEST_NUMBER" "$CURRENT_TEST" "$SKIP_REASON"
  else
    printf 'ok %s - %s\n' "$TEST_NUMBER" "$CURRENT_TEST"
  fi
}

# ---------------------------------------------------------------- allowance

readonly NOTIFY_LOG="$TEST_ROOT_REAL/notify.log"
export TRACK_NOTIFY_LOG="$NOTIFY_LOG"  # honored only in test mode: the notification is recorded, never shown

run_test "A01 setup previews three links by ID and preserves hooks across two runs" test_setup_validates_ids_and_preserves_hooks
run_test "A02 roots, nested repository, symlink and generic root" test_roots_nested_symlink
run_test "observation mode records zero provider mutations" test_observation_performs_zero_mutations
run_test "failures are reported; the token stays out of output, state and arguments" test_failures_are_reported_and_token_never_leaks
run_test "fix 7 corrupt state fails closed and state is written privately" test_state_is_never_guessed_and_is_written_privately
run_test "A04 zsh hooks forward no command line, never block and cost nothing without the binary" test_zsh_hooks_never_forward_the_command_line_and_never_block
run_test "ticket 19 directory navigation is a candidate, never work; only an independent signal opens the block" test_ticket19_directory_navigation_never_counts_as_work
run_test "ticket 19 generic submissions collapse, never push out a specific candidate nor outrank a stronger reason" test_ticket19_generic_submissions_never_push_out_a_specific_candidate_nor_outrank_one
run_test "setup --hooks previews, then merges only track's entries idempotently with a backup" test_setup_hooks_previews_then_merges_idempotently
run_test "review 9 overrides need test mode; the provider clock is real; the real-Mac default confirms nothing" test_review9_overrides_need_test_mode_and_the_provider_clock_is_real
run_test "review 11 zsh hooks call only the installed binary" test_review11_zsh_hooks_call_only_the_installed_binary
run_test "review 12 the installer validates both files first, keeps private backups and detects a changed file" test_review12_hook_installer_is_careful_with_files
run_test "setup --hooks refuses a Stow-folded client directory and changes nothing" test_hooks_installer_refuses_a_folded_directory
run_test "A09 a manual start between read and write is kept, the contested part is reviewed, the block lasts until resume" test_a09_manual_start_between_read_and_write_is_kept_and_blocks_until_resume
run_test "A09 a lost POST response, a crash window and a refused POST each leave exactly one entry" test_a09_a_lost_response_never_duplicates_and_a_failed_post_is_resent
run_test "A09 a lost response whose entry was moved is reviewed, not sent again" test_a09_a_lost_response_whose_entry_moved_is_reviewed_not_resent
run_test "A10 a locked Keychain and a rejected credential suspend sending, keep the pending and read before writing on recovery" test_a10_keychain_and_credential_failures_suspend_sending_and_keep_the_pending
run_test "item 3 a manual start or overlap blocks first; every free part is published after resume" test_item3_manual_detection_blocks_first_and_every_free_part_is_published_after_resume
run_test "item 8 the detached sync inherits nothing; the base override needs test mode" test_item8_the_detached_sync_inherits_nothing_and_the_base_override_needs_test_mode
run_test "item 10 a shared state directory and a symlinked lock are refused" test_item10_the_state_directory_must_be_private_and_the_lock_is_never_a_link
run_test "crash before the POST, after the answer, and a kill mid-POST each leave one entry" test_crash_windows_each_leave_exactly_one_entry
run_test "a timer started by track is never billed twice by automatic activity inside it" test_activity_during_a_track_start_timer_is_never_billed_twice
run_test "a pause suspends automatic intervals until resume, so the paused span is never published" test_a_paused_timer_suspends_automatic_intervals_until_resume
run_test "a review confirmed inside a published entry is never published on top of it" test_a_review_confirmed_inside_a_published_entry_is_never_published_on_top_of_it
run_test "ticket 09 a visit still open at resume goes to review once; the phone timer and the manual block stay" test_a_visit_still_open_at_resume_goes_to_review_once_and_is_never_touched
run_test "A12 a visit read from the timer blocks local time until the exit is seen and resume is explicit" test_a12_a_visit_recorded_on_the_phone_blocks_local_time_until_exit_and_resume
run_test "ticket 10 a manual timer read by status or sync blocks the indicator even with an empty queue" test_a_manual_timer_read_by_status_or_sync_blocks_even_with_an_empty_queue
run_test "ticket 10 a manual timer closes the local interval at the last proven signal; resume opens a new one" test_a_manual_timer_closes_the_local_interval_at_the_last_proven_signal
run_test "ticket 10 a failed read keeps the block and a quota wait makes no request" test_a_manual_block_survives_a_failed_read_and_a_quota_wait_costs_no_request
run_test "review a visit open at resume is reviewed in observation, with zero mutation" test_review_a_visit_open_at_resume_is_reviewed_in_observation_with_zero_mutation
run_test "review a visit timer is named, and our own start is never foreign, with a queue too" test_review_a_visit_timer_blocks_with_its_own_reason_and_our_own_start_is_not_foreign_with_a_queue
run_test "review watch_timer rechecks the pending inside the lock" test_review_watch_timer_rechecks_the_pending_inside_the_lock
run_test "review an unreadable orphan does not stop the pending from publishing" test_review_an_orphan_that_cannot_be_read_does_not_stop_the_pending_from_publishing
run_test "review an orphan read that hits the quota stops the cycle and records the wait" test_review_an_orphan_read_that_hits_the_quota_stops_the_cycle_and_records_the_wait
run_test "ticket 10 observation with a queue records only the manual block" test_ticket10_observation_with_a_queue_records_only_the_manual_block
run_test "ticket 10 an orphan-only explicit sync reads the timer and blocks" test_ticket10_an_orphan_only_explicit_sync_reads_the_timer_and_blocks
run_test "ticket 10 a block recorded before the reservation stops every POST" test_ticket10_a_block_recorded_before_the_reservation_stops_every_post
run_test "ticket 10 an unconfirmed start of our own is not a manual timer" test_an_unconfirmed_start_of_our_own_is_never_taken_for_a_manual_timer
run_test "ticket 10 an unreachable provider on an empty explicit sync is reported, not remembered" test_an_unreachable_provider_on_an_empty_explicit_sync_is_reported_and_not_remembered
run_test "ticket 21 add over an occupied period warns, and one confirmed request posts once" test_ticket21_add_over_an_occupied_period_warns_and_posts_once_when_confirmed
run_test "ticket 21 an add whose answer was lost is a conflict until confirmed again" test_ticket21_an_add_whose_answer_was_lost_is_a_conflict_until_confirmed_again
run_test "ticket 21 a sync drops the record of an add without adopting it" test_ticket21_a_sync_drops_the_record_of_an_add_without_adopting_it
run_test "ticket 21 an add record expires after the re-check window and is no longer read" test_ticket21_an_add_record_expires_after_the_recheck_window_and_is_no_longer_read
run_test "ticket 21 an unanswered add does not stop a review from confirming its window" test_ticket21_an_unanswered_add_does_not_stop_a_review_from_confirming_its_window
run_test "ticket 21 each resend invalidates the previous token and a refused one keeps the record" test_ticket21_each_resend_invalidates_the_previous_token_and_a_refused_one_keeps_the_record
run_test "review a transient orphan read lets the pending publish but the cycle fails" test_review_a_transient_orphan_read_lets_the_pending_publish_but_the_cycle_fails
run_test "ticket 23 two discarded published entries hold their overlap once" test_ticket23_two_discarded_published_entries_hold_their_overlap_once
run_test "ticket 21 the token covers the project of each conflict" test_ticket21_the_token_covers_the_project_of_each_conflict
run_test "ticket 21 an entry that began before the old margin is a conflict" test_ticket21_an_entry_that_began_before_the_old_margin_is_a_conflict
run_test "ticket 21 a running timer conflicts and a changed conflict set is presented again" test_ticket21_a_running_timer_conflicts_and_a_changed_conflict_set_is_presented_again
run_test "ticket 21 a running timer without an id still gets a normal warning" test_ticket21_a_running_timer_without_an_id_still_gets_a_normal_warning
run_test "ticket 21 touching entries are free; unreadable history and observation never post" test_ticket21_touching_entries_are_free_and_unreadable_history_or_observation_never_post
run_test "ticket 23 a POST without an answer keeps its identity through a review; a 429 before the write still retries" test_ticket23_a_post_without_an_answer_keeps_its_identity_through_a_review
run_test "ticket 23 a discarded overlap stays out of the totals after a restart and the re-check window" test_ticket23_a_discarded_overlap_stays_out_of_the_totals_after_a_restart_and_the_recheck_window
run_test "ticket 23 correcting the automatic entry does not discount twice" test_ticket23_correcting_the_automatic_entry_does_not_discount_twice
run_test "ticket 23 an old unanswered attempt is read apart and a discard ends it" test_ticket23_an_old_unanswered_attempt_is_read_apart_and_discard_ends_it
run_test "ticket 23 adopting twice never duplicates the interval" test_ticket23_adopting_twice_never_duplicates_the_interval
run_test "ticket 23 adopt never undoes a concurrent discard" test_ticket23_adopt_never_undoes_a_concurrent_discard
run_test "ticket 23 a moved manual entry holds only the time it still crosses" test_ticket23_a_moved_manual_entry_holds_only_the_time_it_still_crosses
run_test "ticket 23 extending the manual entry holds only the current intersection" test_ticket23_extending_the_manual_entry_holds_only_the_current_intersection
run_test "ticket 23 a discarded overlap is not a local estimate in the allowance" test_ticket23_a_discarded_overlap_is_not_a_local_estimate_in_the_allowance
run_test "ticket 11 an idle timer stops at its last activity and the next tick is silent" test_ticket11_an_idle_timer_stops_at_its_last_activity_and_the_next_tick_is_silent
run_test "ticket 11 only activity in the timer's root keeps it alive" test_ticket11_only_activity_in_the_timers_root_keeps_it_alive
run_test "ticket 11 an agent signal never opens an interval" test_ticket11_an_agent_signal_never_opens_an_interval
run_test "ticket 11 activity after an idle stop restarts the timer once and says so" test_ticket11_activity_after_an_idle_stop_restarts_the_timer_once_and_says_so
run_test "ticket 11 a restart whose answer was lost is adopted, not repeated" test_ticket11_a_restart_whose_answer_was_lost_is_adopted_not_repeated
run_test "ticket 11 a manual stop, pause or switch is never undone by activity" test_ticket11_a_manual_end_is_never_undone_by_activity
run_test "ticket 11 a timer track did not start is never stopped or restarted" test_ticket11_a_timer_track_did_not_start_is_never_stopped_or_restarted
run_test "ticket 11 observation and a quota wait cost no request; the stop waits for the reset" test_ticket11_observation_and_a_quota_wait_cost_no_request_and_the_stop_waits_for_the_reset
run_test "ticket 11 a lost answer to the stop is settled by a read, never by a second stop" test_ticket11_a_lost_answer_to_the_stop_is_settled_by_a_read_never_by_a_second_stop
run_test "ticket 11 a tick racing a stop, a signal or a sync never stops twice nor restarts after a manual stop" test_ticket11_a_tick_racing_a_stop_a_signal_or_a_sync_never_stops_twice_or_restarts_after_a_manual_stop
run_test "ticket 11 session start names the running timer of its root without the network" test_ticket11_session_start_names_the_running_timer_of_its_root_without_the_network
run_test "ticket 11 the LaunchAgent runs track tick every minute and holds no secret" test_ticket11_the_launch_agent_runs_track_tick_every_minute_and_holds_no_secret
run_test "ticket 11 a stop the person changed meanwhile is not ours and restarts nothing" test_ticket11_a_stop_the_person_changed_meanwhile_is_not_ours_and_restarts_nothing
run_test "ticket 11 a signal after a long silence never bills the silence" test_ticket11_a_signal_after_a_long_silence_never_bills_the_silence
run_test "ticket 11 a timer from before the upgrade is never ended before the tick saw it" test_ticket11_a_timer_from_before_the_upgrade_is_never_ended_before_the_tick_saw_it
run_test "ticket 11 a failing tick waits for the cooldown and keeps the error type" test_ticket11_a_failing_tick_waits_for_the_cooldown_and_keeps_the_error_type
run_test "ticket 11 a manual block discards the chance of a late restart" test_ticket11_a_manual_block_discards_the_chance_of_a_late_restart
run_test "ticket 11 a restart that comes too late is dropped with a notice" test_ticket11_a_restart_that_comes_too_late_is_dropped_with_a_notice
run_test "ticket 11 status warns when the idle clock has not run" test_ticket11_status_warns_when_the_idle_clock_has_not_run
run_test "ticket 11 the stop keeps every field and the hook spools agent signals" test_ticket11_the_stop_keeps_every_field_of_the_entry_and_the_hook_spools_agent_signals
run_test "ticket 11 auto disable says the idle clock stays on" test_ticket11_auto_disable_says_the_idle_clock_stays_on
run_test "ticket 11 a restart entry the person stopped after a lost answer is not started again" test_ticket11_a_restart_entry_the_person_stopped_after_a_lost_answer_is_not_started_again
run_test "ticket 11 an entry that is not ours to read is not ours" test_ticket11_an_entry_that_is_not_ours_to_read_is_not_ours
run_test "ticket 11 a refused update tells the person and never blocks the sync" test_ticket11_a_refused_update_tells_the_person_and_never_blocks_the_sync
run_test "ticket 11 a manual block still lets the tick stop our own idle timer" test_ticket11_a_manual_block_still_lets_the_tick_stop_our_own_idle_timer
run_test "ticket 11 the 30 s throttle never stops before the limit of real silence" test_ticket11_the_30_second_throttle_never_stops_before_the_limit_of_real_silence
run_test "ticket 24 a description confirmed while running rides the stop" test_ticket24_a_description_confirmed_while_running_rides_the_stop
run_test "ticket 24 the command refuses secrets, long and multiline text without recording it" test_ticket24_the_command_refuses_secrets_long_or_multiline_text_without_recording_it
run_test "ticket 24 an idle stop carries a description confirmed before it in the same update" test_ticket24_an_idle_stop_carries_a_description_confirmed_before_it_in_the_same_update
run_test "ticket 24 an idle block without a proposal is pending and one update carries only its description" test_ticket24_an_idle_block_without_a_proposal_is_pending_and_one_update_carries_only_its_description
run_test "ticket 24 an entry that is not track's own is never described" test_ticket24_an_entry_that_is_not_track_own_is_never_described
run_test "ticket 24 a proposal that was not confirmed is never sent" test_ticket24_a_proposal_that_was_not_confirmed_is_never_sent
run_test "ticket 24 a confirmation under observation or a quota wait is local and sent later" test_ticket24_a_confirmation_under_observation_or_a_quota_wait_is_local_and_sent_later
run_test "ticket 24 a lost answer to the description update is read before it is sent again" test_ticket24_a_lost_answer_to_the_description_update_is_read_before_it_is_sent_again
run_test "ticket 24 the update after the end is built from the entry as it is now" test_ticket24_the_update_after_the_end_is_built_from_the_entry_as_it_is_now
run_test "ticket 24 an entry that cannot be read marks the block failed and is never resent" test_ticket24_an_entry_that_cannot_be_read_marks_the_block_failed_and_is_never_resent
run_test "ticket 24 a refused update marks the block failed and a rejected credential does not" test_ticket24_a_refused_update_marks_the_block_failed_and_a_rejected_credential_does_not
run_test "ticket 24 one failed block never holds the others nor the idle clock and two go per tick" test_ticket24_one_failed_block_never_holds_the_others_nor_the_idle_clock_and_two_go_per_tick
run_test "ticket 24 a manual block holds the sending of descriptions" test_ticket24_a_manual_block_holds_the_sending_of_descriptions
run_test "ticket 24 confirming never stops a timer whose stop did not land" test_ticket24_confirming_never_stops_a_timer_whose_stop_did_not_land
run_test "ticket 24 the hook asks once per block and skip dismisses it" test_ticket24_the_hook_asks_once_per_block_and_skip_dismisses_it
run_test "ticket 24 the cut of old blocks never drops a confirmed description still owed" test_ticket24_the_cut_of_old_blocks_never_drops_a_confirmed_description_still_owed
run_test "ticket 24 confirm asks for an id when two proposals wait and never ignores text" test_ticket24_confirm_asks_for_an_id_when_two_proposals_wait_and_never_ignores_text
run_test "ticket 24 track confirm asks block by block oldest first" test_ticket24_track_confirm_asks_block_by_block_oldest_first
run_test "ticket 24 pause and switch carry a confirmed description" test_ticket24_pause_and_switch_carry_a_confirmed_description
run_test "ticket 24 a stop whose answer was lost is settled by a read never by a second update" test_ticket24_a_stop_whose_answer_was_lost_is_settled_by_a_read_never_by_a_second_update
run_test "a prompt with no timer opens one at its own instant and an agent signal never does" test_a_prompt_with_no_timer_opens_one_at_its_own_instant_and_an_agent_signal_never_does
run_test "a prompt never opens over another timer, in observation or when switched off" test_a_prompt_never_opens_over_another_timer_in_observation_or_when_switched_off
run_test "an idle stop never leaves an entry shorter than the minimum" test_an_idle_stop_never_leaves_an_entry_shorter_than_the_minimum
run_test "a timer ended in the provider is noticed while work goes on and the next prompt opens another" test_a_timer_ended_in_the_provider_is_noticed_while_work_goes_on_and_the_next_prompt_opens_another
run_test "the tick log is private, bounded and names a failure without the token" test_the_tick_log_is_private_bounded_and_names_a_failure_without_the_token
run_test "no automatic PUT or DELETE anywhere in the suite" test_no_automatic_put_or_delete_in_the_whole_suite

printf '1..%s\n' "$TEST_NUMBER"
