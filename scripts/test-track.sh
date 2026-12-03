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
readonly SKILL_SOURCE="$SOURCE_REPO/ai/.agents/skills/track/SKILL.md"
readonly EXAMPLE_CONFIG="$SOURCE_REPO/docs/track.config.example.json"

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

# assert_line FILE LINE DESC: the whole line must match, not a substring.
assert_line() {
  grep -qxF -- "$2" "$1" || fail "$3 (no line '$2')"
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
CLIENTS = [dict(id=11, name="Opsteam", archived=False), dict(id=12, name="Padoque", archived=False),
           dict(id=13, name="BladeCP", archived=False), dict(id=14, name="OtherCo", archived=False),
           dict(id=15, name="OldCo", archived=True)]
PROJECTS = [dict(id=21, name="Superlógica", client_id=11, active=True),
            dict(id=22, name="Data Consulting", client_id=12, active=True),
            dict(id=23, name="Platform Engineering", client_id=13, active=True),
            dict(id=24, name="Superlógica", client_id=14, active=True),
            dict(id=25, name="Fourth", client_id=12, active=True),
            dict(id=26, name="Archived", client_id=11, active=False),
            dict(id=27, name="Twin", client_id=12, active=True),
            dict(id=28, name="Twin", client_id=12, active=True),
            dict(id=29, name="Old", client_id=15, active=True)]
FMT = "%Y-%m-%dT%H:%M:%SZ"
entries, nxt = [], [1]
st = {}

def reset():
    st.update(delay=0.0, clock=None, drop=False, failpost=False, force=None, garbage=False, projloop=0,
              week=1, pagesize=0, failpage=0, shape="", shapepage=0, latency=0.0, skip=False, fail=None, inject=None, postlag=0.0, fmt="", drip=0.0)
reset()

def now():
    return st["clock"] or datetime.now(timezone.utc).strftime(FMT)

def secs(a, b):
    return int((datetime.strptime(a, FMT) - datetime.strptime(b, FMT)).total_seconds())

def shown(e):  # the provider's answer in an odd but valid shape
    if not e or not st["fmt"]: return e
    e = dict(e)
    for k in ("start", "stop"):
        if e.get(k) and st["fmt"] == "ms": e[k] = e[k][:-1] + ".000Z"
        if e.get(k) and st["fmt"] == "offset": e[k] = e[k][:-1] + "+00:00"
    if st["fmt"] == "nocw": e.pop("created_with", None)
    return e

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
        elif path == "/__clock": st["clock"] = q.get("t", [None])[0]
        elif path == "/__drop": st["drop"] = True
        elif path == "/__failpost": st["failpost"] = True
        elif path == "/__garbage": st["garbage"] = q["on"][0] == "1"
        elif path == "/__projloop": st["projloop"] = 1 if q["on"][0] == "1" else 0
        elif path == "/__force":
            st["force"] = None if q["code"][0] == "0" else (int(q["code"][0]), q.get("loc", [None])[0])
        elif path == "/__latency": st["latency"] = float(q["s"][0]); st["skip"] = "current" in q.get("skip", [""])[0]
        elif path == "/__postlag": st["postlag"] = float(q["s"][0])  # the entry is recorded, the answer comes late
        elif path == "/__fmt": st["fmt"] = "" if q["m"][0] == "off" else q["m"][0]  # ms, offset or nocw on every read
        elif path == "/__drip": st["drip"] = float(q["s"][0])  # the next entries listing arrives one byte at a time
        elif path == "/__remove": entries[:] = [e for e in entries if e["id"] != body["id"]]
        elif path == "/__fail":  # every request fails: code 0 drops the connection; n limits how many; reset is the 402 header
            st["fail"] = None if q["code"][0] == "off" else dict(code=int(q["code"][0]), n=int(q.get("n", ["-1"])[0]),
                                                                 reset=q.get("reset", ["60"])[0],
                                                                 methods=set(filter(None, q.get("methods", [""])[0].split(","))))
        elif path == "/__inject": st["inject"] = body  # a manual running timer appears right after the next entries listing
        elif path == "/__manual":
            start = body.get("start") or now()
            e = dict(workspace_id=WID, project_id=body["project_id"], start=start, stop=body.get("stop"),
                     duration=secs(body["stop"], start) if body.get("stop") else -1, created_with="mobile", tags=[])
            if not body.get("noid"): e["id"] = nxt[0]; nxt[0] += 1
            entries.append(e)
        elif path == "/__week": st["week"] = int(q["d"][0])
        elif path == "/__pagesize": st["pagesize"] = int(q["n"][0])
        elif path == "/__failpage": st["failpage"] = int(q["n"][0])
        elif path == "/__shape": st["shape"] = "" if q["m"][0] == "off" else q["m"][0]; st["shapepage"] = int(q.get("page", ["0"])[0])
        elif path == "/__seed":  # closed entries given as a JSON list
            for e in body:
                x = dict(workspace_id=WID, duration=0, created_with="seed", tags=[]); x.update(e); x["id"] = nxt[0]
                entries.append(x); nxt[0] += 1
        elif path == "/__edit":  # a correction made at the provider
            for e in entries:
                if e["id"] == body["id"]: e.update(body)
        elif path == "/__entries": return self.reply(200, entries)
        self.reply(200, {})
    def handle_any(self, method):
        u = urlparse(self.path); q = parse_qs(u.query); body = self.body()
        if u.path.startswith("/__"): return self.control(u.path, q, body)
        with open(LOG, "a") as fh:
            fh.write(json.dumps(dict(method=method, path=self.path, body=body, ts=time.time())) + "\n")
        if method in ("PUT", "DELETE"):  # never truncated: the suite asserts automation never sends these
            with open(LOG + ".putdel", "a") as fh: fh.write(method + " " + self.path + "\n")
        if not (st["skip"] and "current" in self.path): time.sleep(st["latency"])
        f = st["fail"]
        if f and f["n"] != 0 and (not f["methods"] or method in f["methods"]):
            f["n"] -= 1
            if f["code"] == 0: self.close_connection = True; return  # the connection drops with no answer
            return self.reply(f["code"], "x", {"X-Toggl-Quota-Resets-In": f["reset"]})
        want = "Basic " + base64.b64encode((TOKEN + ":api_token").encode()).decode()
        if self.headers.get("Authorization") != want: return self.reply(403, "bad credential")
        p = u.path.removeprefix("/api/v9")
        if p == "/me/workspaces": return self.reply(200, [dict(id=WID, name="W")])
        if p == f"/workspaces/{WID}/clients": return self.reply(200, CLIENTS)
        if p == f"/workspaces/{WID}/projects":
            if st["projloop"]:
                st["projloop"] += 1
                if st["projloop"] > 30: return self.reply(404, "no")
                return self.reply(200, [dict(id=i, name="P%d" % i, client_id=12, active=True) for i in range(1000, 1200)])
            return self.reply(200, PROJECTS)
        if p == "/me/time_entries/current":
            time.sleep(st["delay"])
            if st["force"]:
                code, loc = st["force"]
                hdr = {"X-Toggl-Quota-Resets-In": "60"}
                if loc: hdr["Location"] = loc
                return self.reply(code, "x", hdr)
            if st["garbage"]: return self.reply(200, None, raw=b"<html>not json")
            return self.reply(200, shown(next((e for e in entries if e["stop"] is None), None)))
        if p == "/me" and method == "GET": return self.reply(200, dict(id=7, default_workspace_id=WID, beginning_of_week=st["week"]))
        if p == "/me/time_entries" and method == "GET":
            rows = entries
            if "start_date" in q:  # selected by start, like the provider
                rows = [e for e in rows if q["start_date"][0] <= e["start"] <= q["end_date"][0]]
            if st["pagesize"] and "page" in q:
                page = int(q["page"][0])
                if page == st["failpage"]: return self.reply(500, "no")
                rows = rows[(page - 1) * st["pagesize"]:page * st["pagesize"]]
            if st["shape"] and st["shapepage"] in (0, int(q.get("page", ["1"])[0])):  # odd 200 bodies
                rows = {"items": rows, "itemsnull": {"items": None}, "error": {"error": "boom"}}.get(st["shape"], "oops") \
                    if st["shape"] != "items" else {"items": rows}
            if st["drip"]:
                n = int(st["drip"] / 0.2); self.send_response(200); self.send_header("Content-Length", str(n + 2)); self.end_headers()
                try:
                    for _ in range(n): self.wfile.write(b" "); self.wfile.flush(); time.sleep(0.2)
                    self.wfile.write(b"[]")
                except OSError: pass
                st["drip"] = 0.0; self.close_connection = True; return
            self.reply(200, [shown(e) for e in rows] if isinstance(rows, list) else rows)
            if st["inject"]:  # between this read and the caller's next write
                i = st["inject"]; st["inject"] = None
                entries.append(dict(workspace_id=WID, project_id=i["project_id"], start=i["start"], stop=None, duration=-1,
                                    created_with="mobile", tags=[], id=nxt[0])); nxt[0] += 1
            return
        if p == f"/workspaces/{WID}/time_entries" and method == "POST":
            if st["failpost"]: st["failpost"] = False; return self.reply(500, "no")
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
    TRACK_TEST="${TRACK_TEST_T-$TRACK_TEST}" TRACK_TTY="${TRACK_TTY_T:-}" \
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
      {root: "~/projects/padoque", client: "Padoque", project: "Data Consulting", client_id: 12, project_id: 22},
      {root: "~/projects/bladecp", client: "BladeCP", project: "Platform Engineering", client_id: 13, project_id: 23},
      {root: "~/projects/opsteam/superlogica", client: "Opsteam", project: "Superlógica", client_id: 11, project_id: 21, tags: ["remote"]},
      {root: "~/projects/opsteam", client: "Opsteam", client_id: 11, explicit_project: true}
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
running_count() { sim_entries | jq '[.[] | select(.stop == null)] | length'; }
write_state() { mkdir -p -- "$(dirname -- "$STATE_FILE")"; chmod 700 "$(dirname -- "$STATE_FILE")"; printf '%s\n' "$1" >"$STATE_FILE"; }
iso_add() {
  python3 -c 'import sys
from datetime import datetime, timedelta, timezone
t = datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ") if sys.argv[1] != "now" else datetime.now(timezone.utc)
print((t + timedelta(seconds=int(sys.argv[2]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1" "$2"
}
reset_sim() { sim __reset; : >"$REQUEST_LOG"; rm -f "$STATE_FILE"; }

# write_manifest ROOT repo_path...
write_manifest() {
  local root="$1"
  shift
  mkdir -p -- "$root"
  printf '%s\n' "$@" | jq -R '{path: .}' | jq -s --arg root "$root" \
    '{workspace: "t", root: $root, repositories: .}' >"$root/.task-workspace.json"
}

# ---------------------------------------------------------------- fixtures

readonly P="$TEST_HOME/projects"
create_repository "$P/padoque"
create_repository "$P/bladecp"
create_repository "$P/opsteam/superlogica"
create_repository "$P/opsteam/superlogica-old"
create_repository "$P/opsteam/other"
mkdir -p "$P/padoque/nested/deep" "$P/opsteam/superlogica/pkg"
create_repository "$P/padoque/vendor/inner"
ln -s "$P/bladecp" "$TEST_ROOT_REAL/link-to-bladecp"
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
  assert_in "$OUT" "Padoque / Data Consulting: client_id=12 project_id=22 -> active" "padoque link"
  assert_in "$OUT" "BladeCP / Platform Engineering: client_id=13 project_id=23 -> active" "bladecp link"
  assert_in "$OUT" "Opsteam / Superlógica: client_id=11 project_id=21 -> active" "homonym resolves to its own client by ID"
  cp "$OUT" "$TEST_ROOT_REAL/setup1"
  run_in "$TEST_HOME" setup
  assert_eq 0 "$RC" "second setup exit"
  cmp -s "$OUT" "$TEST_ROOT_REAL/setup1" || fail "second setup preview differs"
  assert_eq "$before" "$(cat "$TEST_HOME/.claude/settings.json" "$TEST_HOME/.codex/hooks.json" | shasum)" "hooks files byte-identical"
  assert_eq 1 "$(grep -c '"Stop"' "$TEST_HOME/.claude/settings.json")" "no duplicated hook"
}

test_setup_flags_ambiguous_missing_archived_inactive() {
  local extra
  for extra in \
    '{"root":"~/projects/x1","client":"Padoque","project":"Twin","client_id":12}' \
    '{"root":"~/projects/x2","client":"Opsteam","project":"Gone","client_id":11,"project_id":999}' \
    '{"root":"~/projects/x3","client":"Opsteam","project":"Archived","client_id":11,"project_id":26}' \
    '{"root":"~/projects/x4","client":"OldCo","project":"Old","client_id":15,"project_id":29}' \
    '{"root":"~/projects/x5","client":"Padoque","project":"Wrong","client_id":12,"project_id":24}'; do
    write_config false "$extra"
    run_in "$TEST_HOME" setup
    assert_eq 0 "$RC" "setup exit"
    assert_in "$OUT" "inactive" "$extra"
    case "$extra" in
      *Twin*) assert_in "$OUT" "inactive (ambiguous" "ambiguous" ;;
      *Gone*) assert_in "$OUT" "inactive (project missing)" "missing" ;;
      *Archived*) assert_in "$OUT" "inactive (project archived)" "archived project" ;;
      *OldCo*) assert_in "$OUT" "inactive (client archived)" "archived client" ;;
      *Wrong*) assert_in "$OUT" "inactive (project linked to another client)" "diverging link" ;;
    esac
    assert_in "$OUT" "-> active" "valid links stay active"
  done
  write_config false
}

status_in() { run_in "$1" status; assert_eq 0 "$RC" "status exit"; }

test_roots_nested_symlink() {
  status_in "$P/padoque"; assert_in "$OUT" "client: Padoque" "padoque root"
  status_in "$P/bladecp"; assert_in "$OUT" "client: BladeCP" "bladecp root"
  status_in "$P/opsteam/superlogica/pkg"
  assert_in "$OUT" "client: Opsteam" "superlogica client"
  assert_in "$OUT" "project: Superlógica" "superlogica project"
  status_in "$P/padoque/nested/deep"; assert_in "$OUT" "project: Data Consulting" "nested directory"
  status_in "$P/padoque/vendor/inner"; assert_in "$OUT" "project: Data Consulting" "nested repository"
  status_in "$TEST_ROOT_REAL/link-to-bladecp"; assert_in "$OUT" "client: BladeCP" "symlink resolved physically"
  status_in "$P/opsteam/other"; assert_in "$OUT" "unmapped" "generic Opsteam root needs explicit project"
  assert_not_in "$OUT" "client:" "no client for the generic root"
}

test_worktrees_flat_and_grouped_layouts() {
  local flat="$TEST_HOME/workspaces/old-task"
  local grouped="$TEST_HOME/workspaces/opsteam/superlogica/new-task"
  mkdir -p "$flat" "$grouped"
  git -C "$P/opsteam/superlogica" worktree add -q -b flat "$flat/superlogica"
  git -C "$P/opsteam/superlogica" worktree add -q -b grouped "$grouped/superlogica"
  write_manifest "$flat" "$flat/superlogica"
  write_manifest "$grouped" "$grouped/superlogica"
  reset_sim
  sim __manual '{"project_id":21}'

  status_in "$grouped/superlogica"
  [[ -z "${TEST_TRACK_SHOW:-}" ]] || sed 's/^/# /' "$OUT"
  assert_in "$OUT" "client: Opsteam" "worktree client"
  assert_in "$OUT" "project: Superlógica" "worktree project"
  assert_in "$OUT" "resolved: git worktree" "resolved through the Git common dir"
  assert_in "$OUT" "timer: running" "running simulated timer"
  assert_in "$OUT" "Opsteam / Superlógica" "timer project label"
  status_in "$flat/superlogica"; assert_in "$OUT" "project: Superlógica" "flat layout worktree"
  status_in "$flat"; assert_in "$OUT" "resolved: task manifest" "flat task root through its manifest"
  status_in "$grouped"; assert_in "$OUT" "project: Superlógica" "grouped task root through its manifest"
  sim __reset
}

test_lookalike_inconsistent_and_mixed_are_unattributed() {
  status_in "$P/opsteam/superlogica-old"
  assert_in "$OUT" "unmapped" "look-alike prefix"

  local bad="$TEST_HOME/workspaces/opsteam/superlogica/bad-task"
  mkdir -p "$bad/superlogica"
  git -C "$P/opsteam/superlogica" worktree add -q -b bad "$bad/wt"
  write_manifest "$TEST_HOME/workspaces/elsewhere" "$bad/wt"
  cp "$TEST_HOME/workspaces/elsewhere/.task-workspace.json" "$bad/.task-workspace.json"
  status_in "$bad"; assert_in "$OUT" "unmapped (task manifest is inconsistent)" "manifest root differs from its directory"

  local mixed="$TEST_HOME/workspaces/opsteam/mixed-task"
  mkdir -p "$mixed"
  git -C "$P/opsteam/superlogica" worktree add -q -b mixed1 "$mixed/a"
  git -C "$P/padoque" worktree add -q -b mixed2 "$mixed/b"
  write_manifest "$mixed" "$mixed/a" "$mixed/b"
  status_in "$mixed"
  assert_in "$OUT" "unmapped (task root mixes projects or clients)" "mixed root, directory named after a client"
  assert_not_in "$OUT" "client:" "no attribution for a mixed root"
}

test_fourth_project_by_configuration_only() {
  create_repository "$P/fourth"
  status_in "$P/fourth"; assert_in "$OUT" "unmapped" "unknown before configuration"
  write_config false '{"root":"~/projects/fourth","client":"Padoque","project":"Fourth","client_id":12,"project_id":25}'
  status_in "$P/fourth"
  assert_in "$OUT" "project: Fourth" "fourth project after configuration only"
  write_config false
}

test_observation_performs_zero_mutations() {
  reset_sim
  write_config false
  local cmd
  for cmd in "start" "stop" "pause" "resume" "switch" "add --start 2026-12-03T10:00:00-03:00 --stop 2026-12-03T10:30:00-03:00"; do
    # shellcheck disable=SC2086
    run_in "$P/padoque" $cmd
    [[ $RC -eq 0 || "$cmd" == resume ]] || fail "$cmd exited $RC"
  done
  assert_eq 0 "$(mutations)" "no provider mutation in observation"
  run_in "$P/padoque" start
  assert_in "$OUT" "observation: would send POST /workspaces/1000/time_entries" "prints the request"
  assert_in "$OUT" "Consultoria de infraestrutura" "generic description"
  status_in "$P/padoque"; assert_in "$OUT" "mode: observation" "observation is the default"
}

test_writing_lifecycle_is_idempotent() {
  reset_sim
  write_config true
  run_in "$P/padoque" start; assert_eq 0 "$RC" "start"
  run_in "$P/padoque" start; assert_eq 0 "$RC" "repeat start"
  assert_eq 1 "$(count_req POST)" "single POST after repeated start"
  assert_eq 1 "$(sim_entries | jq length)" "single entry after repeated start"
  jq -s -e '[.[] | select(.method == "POST")][0].body | .duration == -1 and .project_id == 22 and .created_with == "dotfiles-track"' \
    "$REQUEST_LOG" >/dev/null || fail "start must create a live entry"
  status_in "$P/padoque"; assert_in "$OUT" "mode: writing" "writing mode"; assert_in "$OUT" "started by track" "owned timer"

  local started stopped_at
  started=$(sim_entries | jq -r '.[0].start')
  stopped_at=$(iso_add "$started" 600)
  sim "__clock?t=$stopped_at"
  run_in "$P/padoque" pause; assert_eq 0 "$RC" "pause"
  run_in "$P/padoque" pause; assert_eq 0 "$RC" "repeat pause"
  sim "__clock?t="
  assert_eq 1 "$(count_req PATCH)" "single stop for a repeated pause"
  assert_eq "$stopped_at" "$(sim_entries | jq -r '.[0].stop')" "pause keeps the stop time"
  assert_eq 600 "$(sim_entries | jq -r '.[0].duration')" "pause protects the period"
  status_in "$P/padoque"; assert_in "$OUT" "manual pause: recorded" "pause is recorded locally"

  sim __manual '{"project_id":23}'
  run_in "$P/padoque" resume; assert_eq 1 "$RC" "resume refuses with a manual timer"
  run_in "$P/padoque" stop; assert_eq 1 "$RC" "stop refuses a foreign timer"
  run_in "$P/padoque" switch --project "Superlógica"; assert_eq 1 "$RC" "switch refuses a foreign timer"
  assert_eq 1 "$(count_req PATCH)" "foreign timer never stopped"
  assert_eq 1 "$(count_req POST)" "resume did not start beside a manual timer"

  reset_sim
  write_config true
  run_in "$P/padoque" start
  run_in "$P/padoque" pause
  run_in "$P/padoque" resume
  run_in "$P/padoque" resume
  assert_eq 2 "$(count_req POST)" "start + resume, nothing more"
  assert_eq 1 "$(running_count)" "one running entry after repeated resume"
  assert_eq 22 "$(sim_entries | jq '[.[] | select(.stop == null)][0].project_id')" "resume continues the paused project"
  run_in "$P/padoque" switch --project "Superlógica"
  run_in "$P/padoque" switch --project "Superlógica"
  assert_eq 3 "$(count_req POST)" "switch starts once"
  assert_eq 2 "$(count_req PATCH)" "pause + switch stop once each"
  assert_eq 21 "$(sim_entries | jq '[.[] | select(.stop == null)][0].project_id')" "switch moved to the new project"
  assert_eq 1 "$(running_count)" "one running entry after repeated switch"
  run_in "$P/padoque" stop
  run_in "$P/padoque" stop
  assert_eq 3 "$(count_req PATCH)" "stop once"
  assert_eq 0 "$(running_count)" "nothing running after stop"
}

test_add_closed_entry_keeps_seconds() {
  reset_sim
  write_config true
  local args=(add --project "Data Consulting" --start 2026-12-01T10:00:07-03:00 --stop 2026-12-01T10:45:52-03:00)
  run_in "$P/padoque" "${args[@]}"; assert_eq 0 "$RC" "add"
  run_in "$P/padoque" "${args[@]}"; assert_in "$OUT" "already exists" "repeat add"
  assert_eq 1 "$(jq -s '[.[] | select(.method == "POST")] | length' "$REQUEST_LOG")" "single closed entry"
  jq -s -e '[.[] | select(.method == "POST")][0].body
    | .start == "2026-12-01T13:00:07Z" and .stop == "2026-12-01T13:45:52Z" and .duration == 2745' \
    "$REQUEST_LOG" >/dev/null || fail "closed entry must keep exact seconds"
  run_in "$P/padoque" add --project "Data Consulting" --start 2026-12-03T10:00:00 --stop 2026-12-03T11:00:00
  assert_eq 1 "$RC" "naive time refused"
}

test_failures_are_reported_and_token_never_leaks() {
  write_config true
  reset_sim
  # Token absent from stdout, stderr, state, and the process arguments while a request is in flight.
  sim "__delay?s=1.5"
  run_in "$P/padoque" start &
  local pid_wait=$!
  sleep 0.5
  # shellcheck disable=SC2009
  ps -ww -eo args | grep -F "$TOKEN" | grep -v grep && fail "token visible in process arguments"
  wait "$pid_wait" || true
  sim "__delay?s=0"
  run_in "$P/padoque" status
  run_in "$P/padoque" start
  [[ -f "$STATE_FILE" ]] || fail "state file missing after start"
  local f
  for f in "$OUT" "$ERR" "$STATE_FILE" "$SECURITY_LOG"; do assert_not_in "$f" "$TOKEN" "token leaked into $f"; done
  assert_in "$SECURITY_LOG" "find-generic-password -s svc-generic -a acct-generic -w" "keychain entry uses the generic description"

  rm "$TOKEN_FILE"
  run_in "$P/padoque" status
  assert_in "$OUT" "timer: unavailable (credential unavailable)" "credential unavailable"
  printf '%s\n' "$TOKEN" >"$TOKEN_FILE"

  TRACK_API_BASE_OVERRIDE="http://127.0.0.1:1/api/v9" run_in "$P/padoque" status
  assert_in "$OUT" "timer: unavailable (provider unreachable)" "provider unreachable"
  TRACK_API_BASE_OVERRIDE="https://example.com/api/v9" run_in "$P/padoque" start
  assert_eq 1 "$RC" "non-loopback override refused for start path"
  assert_in "$ERR" "only a loopback host" "non-loopback override refused"
  assert_not_in "$ERR" "example.com" "refusal does not echo the URL"
}

test_skill_and_example_ship_with_the_cli() {
  assert_in "$SKILL_SOURCE" "name: track" "skill name"
  local cmd
  for cmd in status start pause resume switch stop add setup; do assert_in "$SKILL_SOURCE" "track $cmd" "skill documents $cmd"; done
  jq -e '.projects | length >= 3' "$EXAMPLE_CONFIG" >/dev/null || fail "example map"
  [[ "$(jq -r '[.. | numbers] | max' "$EXAMPLE_CONFIG")" -lt 4000000 ]] || fail "example must hold placeholder IDs only"
}

test_manifest_must_be_trustworthy() {
  local evil="$P/opsteam/oss/evil" wide="$TEST_HOME/workspaces/wide-task"
  create_repository "$evil"
  jq -n --arg p "$P/opsteam/superlogica" '{workspace: "e", root: ".", repositories: [{path: $p}]}' \
    >"$evil/.task-workspace.json"
  status_in "$evil"
  assert_in "$OUT" "unmapped" "relative root"
  assert_not_in "$OUT" "Superlógica" "a manifest with root '.' must not attribute"
  write_manifest "$evil" "$P/opsteam/superlogica"
  status_in "$evil"
  assert_not_in "$OUT" "Superlógica" "a manifest inside a Git work tree must not attribute"
  mkdir -p "$wide"
  write_manifest "$wide" "$P/opsteam/superlogica"
  status_in "$wide"
  assert_in "$OUT" "unmapped" "repository outside the manifest root"
  assert_not_in "$OUT" "client:" "no client for a repository outside the root"
}

test_planted_git_file_is_not_a_worktree() {
  local planted="$TEST_HOME/planted"
  mkdir -p "$planted"
  printf 'gitdir: %s\n' "$P/opsteam/superlogica/.git" >"$planted/.git"
  status_in "$planted"
  assert_in "$OUT" "unmapped" "planted .git file"
  assert_not_in "$OUT" "Superlógica" "a worktree must be registered by the source checkout"
}

test_redirects_are_refused() {
  local b_log="$TEST_ROOT_REAL/b.log"
  write_config true
  reset_sim
  start_sim "$b_log" "$TEST_ROOT_REAL/b.port"
  sim "__force?code=302&loc=$SIM_STARTED_URL/api/v9/me/time_entries/current"
  run_in "$P/padoque" status
  sim "__force?code=0"
  assert_in "$OUT" "provider redirected; refused" "redirect refused"
  [[ ! -s "$b_log" ]] || fail "the second host received a request"
}

test_keychain_names_must_be_non_empty_strings() {
  local before filter
  for filter in '.keychain.service = ""' '.keychain.account = ""' '.keychain.account = 5' 'del(.keychain)'; do
    write_config true
    jq "$filter" "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
    before=$(wc -l <"$SECURITY_LOG")
    run_in "$P/padoque" status
    assert_in "$OUT" "credential unavailable" "$filter"
    assert_eq "$before" "$(wc -l <"$SECURITY_LOG")" "security must not be called for $filter"
  done
  write_config false
}

test_owned_requires_a_present_id() {
  reset_sim
  write_config true
  sim __manual '{"project_id":22,"noid":true}'
  run_in "$P/padoque" stop; assert_eq 1 "$RC" "a timer without an id is not ours"
  run_in "$P/padoque" start; assert_eq 1 "$RC" "start beside a foreign timer"
  assert_eq 0 "$(mutations)" "no mutation beside a timer without an id"
}

test_concurrent_start_creates_one_entry() {
  reset_sim
  write_config true
  sim "__delay?s=1"
  (OUT="$TEST_ROOT_REAL/o1" ERR="$TEST_ROOT_REAL/e1"; run_in "$P/padoque" start) &
  local first=$!
  (OUT="$TEST_ROOT_REAL/o2" ERR="$TEST_ROOT_REAL/e2"; run_in "$P/padoque" start) &
  local second=$!
  wait "$first" "$second"
  sim "__delay?s=0"
  assert_eq 1 "$(count_req POST)" "one POST for two concurrent starts"
  assert_eq 1 "$(sim_entries | jq length)" "one entry for two concurrent starts"
}

test_state_is_never_guessed_and_is_written_privately() {
  reset_sim
  write_config true
  write_state '{broken'
  run_in "$P/padoque" start
  assert_eq 1 "$RC" "corrupt state"
  assert_in "$ERR" "state.json" "message names the file"
  assert_eq 0 "$(count_req POST)" "nothing mutated with a corrupt state"
  assert_eq '{broken' "$(<"$STATE_FILE")" "corrupt state left untouched"
  rm -f -- "$STATE_FILE"
  run_in "$P/padoque" start; assert_eq 0 "$RC" "start with no state"
  assert_eq 600 "$(python3 -c 'import os, sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$STATE_FILE")" "state mode"
  assert_eq "lock state.json" "$(ls -A "$(dirname -- "$STATE_FILE")" | tr '\n' ' ' | sed 's/ $//')" "no temp files left behind"
}

test_lost_response_is_reconciled() {
  reset_sim
  write_config true
  sim __drop
  run_in "$P/padoque" start; assert_eq 1 "$RC" "lost response is an error"
  assert_in "$ERR" "next track command" "message explains reconciliation"
  assert_eq 1 "$(sim_entries | jq length)" "the simulator recorded the entry"
  run_in "$P/padoque" start; assert_eq 0 "$RC" "repeat start adopts the recorded entry"
  assert_eq 1 "$(count_req POST)" "no second POST"
  assert_eq 1 "$(sim_entries | jq length)" "single entry"
  run_in "$P/padoque" stop; assert_eq 0 "$RC" "stop"
  assert_eq 1 "$(count_req PATCH)" "adopted entry stopped"
  assert_eq 0 "$(running_count)" "nothing running"

  reset_sim
  sim __drop
  run_in "$P/padoque" start
  run_in "$P/padoque" stop; assert_eq 0 "$RC" "stop right after a lost response"
  assert_eq 1 "$(count_req PATCH)" "stopped the adopted entry"
  assert_eq 0 "$(running_count)" "nothing running"

  reset_sim
  write_state '{"pending":{"project_id":22,"start":"2026-12-01T10:00:00Z","workspace_id":1000}}'
  sim __manual '{"project_id":22}'
  run_in "$P/padoque" stop; assert_eq 1 "$RC" "a look-alike manual timer is never adopted"
  assert_eq 0 "$(count_req PATCH)" "manual timer untouched"
  assert_eq null "$(jq '.pending' "$STATE_FILE")" "stale pending record cleared"
}

test_switch_partial_failure_is_recorded() {
  reset_sim
  write_config true
  run_in "$P/padoque" start
  sim __failpost
  run_in "$P/padoque" switch --project "Superlógica"; assert_eq 1 "$RC" "switch fails"
  assert_in "$ERR" "old timer was stopped" "says the old timer was stopped"
  assert_in "$ERR" "new one was not started" "says the new timer was not started"
  assert_eq 1 "$(count_req PATCH)" "old timer stopped"
  assert_eq 0 "$(running_count)" "nothing running"
  assert_eq 22 "$(jq '.manual_pause.project_id' "$STATE_FILE")" "pause recorded for the old project"
  run_in "$P/padoque" resume; assert_eq 0 "$RC" "resume recovers"
  assert_eq 22 "$(sim_entries | jq '[.[] | select(.stop == null)][0].project_id')" "old project resumed"
}

test_provider_responses_are_classified() {
  reset_sim
  write_config true
  sim "__garbage?on=1"
  run_in "$P/padoque" start; assert_eq 1 "$RC" "non-JSON body"
  assert_in "$ERR" "uncertain result; check track status" "non-JSON message"
  assert_not_in "$ERR" "Traceback" "no traceback"
  assert_eq 0 "$(count_req POST)" "nothing sent after an unreadable read"
  sim "__garbage?on=0"
  sim "__force?code=402"
  run_in "$P/padoque" status
  assert_in "$OUT" "quota exhausted" "402"
  assert_in "$OUT" "60" "402 reports the reset"
  rm -f "$STATE_FILE"  # the 402 is remembered: its wait would answer the next call locally
  sim "__force?code=429"
  run_in "$P/padoque" status
  assert_in "$OUT" "rate limit" "429"
  assert_not_in "$OUT" "quota exhausted" "429 is not a quota message"
  sim "__force?code=0"
  sim __manual "{\"project_id\":22,\"start\":\"$(iso_add now 3600)\"}"
  run_in "$P/padoque" status
  assert_in "$OUT" "timer: running 00:00:00" "elapsed time clamps at zero"
}

test_project_pagination_stops_on_a_repeated_page() {
  reset_sim
  write_config false
  sim "__projloop?on=1"
  run_in "$P/padoque" setup
  sim "__projloop?on=0"
  assert_eq 2 "$(jq -s '[.[] | select(.path | test("/projects"))] | length' "$REQUEST_LOG")" "second page adds nothing, so stop"
}

test_add_refuses_empty_and_future_periods() {
  reset_sim
  write_config true
  run_in "$P/padoque" add --start 2026-12-01T11:00:00-03:00 --stop 2026-12-01T11:00:00-03:00
  assert_eq 1 "$RC" "stop equal to start"
  run_in "$P/padoque" add --start 2026-12-01T11:00:00-03:00 --stop 2026-12-01T10:00:00-03:00
  assert_eq 1 "$RC" "stop before start"
  run_in "$P/padoque" add --start 2026-12-01T11:00:00-03:00 --stop "$(iso_add now 3600)"
  assert_eq 1 "$RC" "stop in the future"
  assert_eq 0 "$(mutations)" "nothing created"
}

test_status_shows_the_age_of_a_manual_pause() {
  reset_sim
  write_config true
  write_state "{\"manual_pause\":{\"project_id\":22,\"paused_at\":\"$(iso_add now -3600)\"}}"
  status_in "$P/padoque"
  assert_in "$OUT" "manual pause: recorded 01:00:" "pause age"
  assert_in "$OUT" "ago" "pause age wording"
}

test_package_holds_only_the_script() {
  python3 -c 'import py_compile, sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)' \
    "$TRACK_SOURCE" "$TEST_ROOT_REAL/track.pyc" || fail "track does not compile"
  assert_eq track "$(ls -A "$SOURCE_REPO/track/.local/bin")" "no bytecode inside the package"
}

# ---------------------------------------------------------------- reports

# write_report_config RATES_JSON: writing enabled on purpose, to prove reports never mutate.
write_report_config() {
  write_config true
  jq --argjson rates "$1" '.timezone = "America/Sao_Paulo" | .rates = $rates' "$CONFIG_FILE" >"$CONFIG_FILE.new" \
    && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
}
readonly RATES_OPSTEAM='[{"client_id":11,"modality":"onsite","hourly":"300.00","from":"2026-01-01","to":null},
  {"client_id":11,"modality":"remote","hourly":"240.00","from":"2026-01-01","to":null}]'
seed() { sim __seed "$1"; }
# row PROJECT_ID START STOP [TAG]
row() { jq -nc --argjson p "$1" --arg a "$2" --arg b "$3" --arg t "${4:-}" \
  '{project_id: $p, start: $a, stop: $b, tags: (if $t == "" then [] else [$t] end)}'; }
rows() { jq -sc . ; }
report() { run_in "$P/padoque" report "$@"; }
# seed_rows: reads row lines on stdin and seeds them.
seed_rows() { rows >"$TEST_ROOT_REAL/seed.json"; seed "$(<"$TEST_ROOT_REAL/seed.json")"; }
report_requests_are_reads() {
  assert_eq 0 "$(mutations)" "reports send GET requests only"
  assert_eq 0 "$(jq -s '[.[] | select(.path | test("^/api/v9/me(/time_entries(/current)?)?(\\?|$)") | not)] | length' "$REQUEST_LOG")" \
    "reports read only the user's own entries"
}

seed_opsteam_visits() {
  { row 21 2026-11-27T15:00:00Z 2026-11-28T02:00:00Z onsite
    row 21 2026-11-28T12:10:00Z 2026-11-29T01:00:00Z onsite
    row 21 2026-11-29T13:00:00Z 2026-11-29T20:08:00Z onsite
    row 21 2026-11-30T13:30:00Z 2026-11-30T14:50:00Z remote; } | seed_rows
}

test_a12_mirror_and_internal_report() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  seed_opsteam_visits
  report espelho --client Opsteam --from 2026-11-27 --to 2026-11-30
  assert_eq 0 "$RC" "mirror exit"
  assert_line "$OUT" "Subtotal presencial: 30h58m00s" "on-site subtotal"
  assert_line "$OUT" "Subtotal remoto: 1h20m00s" "remote subtotal"
  assert_line "$OUT" "Total: 32h18m00s" "total"
  assert_line "$OUT" "27/11/2026  Superlógica  presencial  12:00:00-23:00:00  11h00m00s" "row with real hours"
  assert_not_in "$OUT" "R\$" "the mirror shows no money"
  assert_not_in "$OUT" "/h" "the mirror shows no rate"
  assert_not_in "$OUT" "arifa" "the mirror shows no rate section"
  report interno --client Opsteam --from 2026-11-27 --to 2026-11-30
  assert_line "$OUT" "Total: 32h18m00s" "internal total"
  assert_line "$OUT" "  presencial: 30h58m00s x R\$ 300,00/h = R\$ 9.290,00" "on-site fees"
  assert_line "$OUT" "  remoto: 1h20m00s x R\$ 240,00/h = R\$ 320,00" "remote fees"
  assert_line "$OUT" "Honorários confirmados: R\$ 9.610,00" "confirmed fees"

  # A running timer is listed outside the confirmed total.
  sim __manual "{\"project_id\":21,\"start\":\"$(iso_add now -600)\"}"
  report espelho --client Opsteam --from 2020-01-01 --to 2099-12-31
  assert_line "$OUT" "Total: 32h18m00s" "an open timer does not change the confirmed total"
  assert_in "$OUT" "Em aberto (fora do total confirmado):" "open timer is listed apart"

  # Visit 09h-12h with an agreed 15 minute break: two entries; the Mac sleeping is invisible to reports.
  reset_sim
  { row 21 2026-12-02T12:00:00Z 2026-12-02T13:30:00Z onsite
    row 21 2026-12-02T13:45:00Z 2026-12-02T15:00:00Z onsite; } | seed_rows
  report espelho --client Opsteam --day 2026-12-02
  assert_line "$OUT" "Total: 2h45m00s" "visit with a break"
  report_requests_are_reads
}

test_a12_missing_rate_period_and_classification() {
  reset_sim
  write_report_config '[{"client_id":11,"modality":"onsite","hourly":"300.00","from":"2026-01-01","to":"2026-11-28"},
    {"client_id":12,"modality":"remote","hourly":"1.00","from":"2026-01-01","to":null}]'
  seed_opsteam_visits
  { row 21 2026-11-30T16:00:00Z 2026-11-30T16:10:00Z
    jq -nc '{project_id: 21, start: "2026-11-30T17:00:00Z", stop: "2026-11-30T17:20:00Z", tags: ["remote", "onsite"]}'
    row 22 2026-11-30T18:00:00Z 2026-11-30T18:00:18Z remote; } | seed_rows
  report interno --from 2026-11-27 --to 2026-11-30
  assert_in "$OUT" "Para classificar" "unclassified entries are listed"
  assert_in "$OUT" "sem tag de modalidade" "missing tag"
  assert_in "$OUT" "tags de modalidade conflitantes" "conflicting tags"
  assert_line "$OUT" "Total para classificar: 0h30m00s" "unclassified entries are summed"
  assert_line "$OUT" "Subtotal presencial: 30h58m00s" "unclassified time stays out of the modality subtotals"
  assert_line "$OUT" "Subtotal remoto: 1h20m18s" "only the tagged remote time"
  assert_line "$OUT" "Total: 32h18m18s" "total without the unclassified time"
  assert_line "$OUT" "  presencial: 23h50m00s x R\$ 300,00/h = R\$ 7.150,00" "rate valid on the day of each entry"
  assert_line "$OUT" "  presencial: 7h08m00s sem tarifa vigente = valor pendente" "entry after the rate expired is pending"
  assert_line "$OUT" "  remoto: 1h20m00s sem tarifa vigente = valor pendente" "missing rate leaves the value pending"
  assert_line "$OUT" "  remoto: 0h00m18s x R\$ 1,00/h = R\$ 0,01" "half-up to the cent per subtotal"
  assert_line "$OUT" "Honorários confirmados: R\$ 7.150,01" "pending values are outside the confirmed total"
  report espelho --client Opsteam --from 2026-11-27 --to 2026-11-30
  assert_line "$OUT" "Total para classificar: 0h30m00s" "the mirror sums the unclassified list too"
}

test_a14_pages_filters_correction_and_clipping() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  sim "__pagesize?n=40"
  python3 - <<'PY' >"$TEST_ROOT_REAL/seed.json"
import json
from datetime import datetime, timedelta
F = "%Y-%m-%dT%H:%M:%SZ"
def e(pid, a, mins, tag=None):
    return dict(project_id=pid, start=a.strftime(F), stop=(a + timedelta(minutes=mins)).strftime(F), tags=[tag] if tag else [])
rows = [e(23, datetime(2026, 11, 10, 13) + timedelta(minutes=10 * i), 10) for i in range(45)]  # 45 x 10 min, BladeCP
rows.append(e(23, datetime(2026, 12, 1, 2, 50), 20))                                          # 23h50 -> 00h10 local
rows += [e(21, datetime(2026, 11, 12, 13 + 2 * i), 60, "onsite") for i in range(3)]           # Opsteam, 3 x 1h
rows += [e(22, datetime(2026, 11, 13, 13 + i), 30, "remote") for i in range(2)]               # Padoque, 2 x 30 min
print(json.dumps(rows))
PY
  seed "$(<"$TEST_ROOT_REAL/seed.json")"
  assert_eq 51 "$(sim_entries | jq length)" "51 seeded entries"

  report bladecp --month 2026-11
  assert_eq 0 "$RC" "month report exit"
  assert_line "$OUT" "Entradas consideradas: 51" "every eligible id appears once across two pages"
  assert_line "$OUT" "Total: 11h40m00s" "month total"
  assert_line "$OUT" "Entradas consultadas desde: 25/10/2026" "the report names the earliest start date consulted"
  assert_eq 3 "$(jq -s '[.[] | select(.path | test("^/api/v9/me/time_entries\\?"))] | length' "$REQUEST_LOG")" "two pages and the empty page that ends the walk"
  assert_not_in "$OUT" "R\$" "the BladeCP report never shows money"
  assert_line "$OUT" "10/11/2026  Platform Engineering  7h30m00s" "time by day and project"
  report bladecp --month 2026-12
  assert_line "$OUT" "Total: 0h10m00s" "the crossing entry gives ten minutes to December"
  report bladecp --month 2026-11 --client BladeCP
  assert_line "$OUT" "Total: 7h40m00s" "the crossing entry gives ten minutes to November"
  assert_line "$OUT" "Entradas consideradas: 46" "client filter"
  report bladecp --month 2026-11 --project "Data Consulting"
  assert_line "$OUT" "Total: 1h00m00s" "project filter"

  # A correction made at the provider shows up in the next query.
  local id
  id=$(sim_entries | jq '[.[] | select(.project_id == 22)][0].id')
  sim __edit "{\"id\":$id,\"stop\":\"2026-11-13T13:45:00Z\"}"
  report bladecp --month 2026-11 --project "Data Consulting"
  assert_line "$OUT" "Total: 1h15m00s" "the corrected entry is reported"
  assert_line "$OUT" "Entradas consideradas: 2" "still one row per id"

  # Incomplete query: the second page fails.
  sim "__failpage?n=2"
  report bladecp --month 2026-11
  assert_eq 2 "$RC" "an incomplete report exits 2"
  assert_in "$OUT" "RELATÓRIO INCOMPLETO" "incompleteness is flagged"
  assert_line "$OUT" "Entradas consideradas: 40" "only the first page was read"
  report_requests_are_reads
}

test_a14_week_follows_the_track_preference() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  seed_opsteam_visits
  local pref
  for pref in "1 30/11/2026 06/12/2026 1h20m00s" "0 29/11/2026 05/12/2026 8h28m00s" \
    "3 25/11/2026 01/12/2026 32h18m00s" "6 28/11/2026 04/12/2026 21h18m00s"; do
    read -r d first last total <<<"$pref"
    sim "__week?d=$d"
    report espelho --client Opsteam --week 2026-11-30
    assert_line "$OUT" "Período: $first a $last (America/Sao_Paulo)" "week start preference $d"
    assert_line "$OUT" "Total: $total" "week total for preference $d"
  done
  report_requests_are_reads
}

test_a14_year_boundary_month() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  row 23 2027-01-01T02:50:00Z 2027-01-01T03:10:00Z | seed_rows
  report bladecp --month 2026-12
  assert_line "$OUT" "Período: 01/12/2026 a 31/12/2026 (America/Sao_Paulo)" "December period"
  assert_line "$OUT" "Total: 0h10m00s" "ten minutes in December"
  report bladecp --month 2027-01
  assert_line "$OUT" "Total: 0h10m00s" "ten minutes in January"
}

test_f01_old_entries_and_old_running_timer() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  row 23 2026-11-29T13:00:00Z 2026-12-01T11:00:00Z | seed_rows
  report bladecp --day 2026-12-01
  assert_eq 0 "$RC" "exit"
  assert_line "$OUT" "Total: 8h00m00s" "an entry started two days before the period"
  assert_line "$OUT" "Entradas consultadas desde: 24/11/2026" "earliest start date consulted"
  reset_sim
  sim __manual "{\"project_id\":23,\"start\":\"$(iso_add now -864000)\"}"
  report bladecp --day "$(TZ=America/Sao_Paulo date +%F)"
  assert_in "$OUT" "Em aberto (fora do total confirmado):" "a timer older than the lookback is read from the current timer"
}

test_f02_odd_bodies_and_the_row_cap() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  { row 23 2026-11-10T13:00:00Z 2026-11-10T13:10:00Z; row 23 2026-11-10T14:00:00Z 2026-11-10T14:10:00Z; } | seed_rows
  local shape
  for shape in string error itemsnull; do
    sim "__shape?m=$shape"
    report bladecp --month 2026-11
    assert_eq 2 "$RC" "$shape body on page 1 exits 2"
    assert_in "$OUT" "RELATÓRIO INCOMPLETO" "$shape body is flagged"
  done
  sim "__shape?m=items"
  report bladecp --month 2026-11
  assert_eq 0 "$RC" "an items object is understood"
  assert_line "$OUT" "Total: 0h20m00s" "items object total"
  sim "__shape?m=off"
  report bladecp --month 2026-11
  assert_line "$OUT" "Entradas consideradas: 2" "a provider that ignores page: ids are not duplicated"
  assert_eq 0 "$RC" "page ignored exits 0"

  sim "__pagesize?n=1"
  sim "__shape?m=string&page=2"
  report bladecp --month 2026-11
  assert_eq 2 "$RC" "a bad body on page 2 exits 2"
  assert_line "$OUT" "Entradas consideradas: 1" "page 1 only"

  reset_sim
  python3 -c '
import json
from datetime import datetime, timedelta
a = datetime(2026, 11, 10, 13)
print(json.dumps([dict(project_id=23, start=(a + timedelta(minutes=2 * i)).strftime("%Y-%m-%dT%H:%M:%SZ"),
                       stop=(a + timedelta(minutes=2 * i + 1)).strftime("%Y-%m-%dT%H:%M:%SZ")) for i in range(1000)]))' \
    >"$TEST_ROOT_REAL/seed.json"
  seed "$(<"$TEST_ROOT_REAL/seed.json")"
  report bladecp --month 2026-11
  assert_eq 2 "$RC" "a page of exactly 1000 rows may be truncated"
  assert_in "$OUT" "RELATÓRIO INCOMPLETO" "the cap is flagged"
}

test_f03_null_project_is_never_billed() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  { row 21 2026-12-02T12:00:00Z 2026-12-02T13:00:00Z onsite
    row null 2026-12-02T14:00:00Z 2026-12-02T15:00:00Z onsite; } | seed_rows
  report espelho --client Opsteam --day 2026-12-02
  assert_line "$OUT" "Total: 1h00m00s" "the entry without a project is outside the client total"
  assert_line "$OUT" "Fora do mapa: 1 entrada(s), 1h00m00s" "and it is listed"
  report interno --day 2026-12-02
  assert_in "$OUT" "sem projeto" "listed as no project"
  assert_line "$OUT" "  presencial: 1h00m00s x R\$ 300,00/h = R\$ 300,00" "the Opsteam hour is billed"
  assert_line "$OUT" "  presencial: 1h00m00s sem tarifa vigente = valor pendente" "the hour without a project stays pending"
  assert_line "$OUT" "Honorários confirmados: R\$ 300,00" "no fee for the entry without a project"
}

test_f04_rate_follows_the_unclipped_start() {
  reset_sim
  write_report_config '[{"client_id":11,"modality":"onsite","hourly":"300.00","from":"2026-01-01","to":"2026-11-30"},
    {"client_id":11,"modality":"onsite","hourly":"400.00","from":"2026-12-01","to":null}]'
  row 21 2026-12-01T02:50:00Z 2026-12-01T03:10:00Z onsite | seed_rows
  local period
  for period in "--month 2026-11" "--month 2026-12" "--day 2026-12-01"; do
    # shellcheck disable=SC2086
    report interno --client Opsteam $period
    assert_line "$OUT" "  presencial: 0h10m00s x R\$ 300,00/h = R\$ 50,00" "same rate for $period"
  done
}

test_f05_negative_entries_flag_the_report() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  row 23 2026-11-10T13:00:00Z 2026-11-10T13:00:00Z | seed_rows
  report bladecp --month 2026-11
  assert_eq 0 "$RC" "a zero-length entry is silently ignored"
  assert_not_in "$OUT" "INCOMPLETO" "no flag for zero length"
  row 23 2026-11-10T14:00:00Z 2026-11-10T13:00:00Z | seed_rows
  report bladecp --month 2026-11
  assert_eq 2 "$RC" "stop before start is a data error"
  assert_in "$OUT" "RELATÓRIO INCOMPLETO" "flagged"
}

test_f06_entries_outside_the_map_are_counted() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  { row 21 2026-12-02T12:00:00Z 2026-12-02T13:00:00Z onsite
    row 999 2026-12-02T14:00:00Z 2026-12-02T14:30:00Z onsite; } | seed_rows
  local kind
  for kind in espelho interno bladecp; do
    report "$kind" --client Opsteam --day 2026-12-02
    assert_line "$OUT" "Fora do mapa: 1 entrada(s), 0h30m00s" "$kind counts entries outside the map"
  done
}

test_f07_invalid_rates_stay_pending() {
  local value
  for value in NaN Infinity 1e400 -250 0; do
    reset_sim
    write_report_config "[{\"client_id\":11,\"modality\":\"onsite\",\"hourly\":\"$value\",\"from\":\"2026-01-01\",\"to\":null}]"
    row 21 2026-12-02T12:00:00Z 2026-12-02T13:00:00Z onsite | seed_rows
    report interno --client Opsteam --day 2026-12-02
    assert_eq 0 "$RC" "rate $value exit"
    assert_not_in "$ERR" "Traceback" "rate $value"
    assert_line "$OUT" "  presencial: 1h00m00s sem tarifa vigente = valor pendente" "rate $value is pending"
    assert_line "$OUT" "Honorários confirmados: R\$ 0,00" "rate $value confirms nothing"
  done
}

test_f09_mirror_needs_a_client() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  report espelho --day 2026-12-02
  assert_eq 1 "$RC" "mirror without a client"
  assert_in "$ERR" "espelho requires --client" "clear message"
  assert_eq 0 "$(wc -l <"$REQUEST_LOG" | tr -d ' ')" "nothing was requested"
  report interno --day 2026-12-02
  assert_eq 0 "$RC" "internal keeps the optional filter"
  report bladecp --day 2026-12-02
  assert_eq 0 "$RC" "BladeCP keeps the optional filter"
}

test_f10_labels_are_stripped_of_control_characters() {
  reset_sim
  write_report_config "$RATES_OPSTEAM"
  jq '.projects |= map(if .project_id == 21 then .project = "Super\u001b[31mlógica\nFAKE: 99h00m00s" else . end)' \
    "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  seed_opsteam_visits
  report interno --client Opsteam --from 2026-11-27 --to 2026-11-30
  ! grep -q $'\033' "$OUT" || fail "an escape character reached the output"
  ! grep -q '^FAKE' "$OUT" || fail "a label injected a line"
  assert_in "$OUT" "lógicaFAKE: 99h00m00s" "the printable text stays on its own row"
}

test_f11_example_rates_are_fictitious() {
  jq -e '[.rates[].hourly] | length > 0 and all(. == "100.00")' "$EXAMPLE_CONFIG" >/dev/null || fail "example rates must be 100.00"
}

# ---------------------------------------------------------------- activity (ticket 03)

readonly MARK_PROMPT="SYNTH_PROMPT_7c1d9e"
readonly MARK_COMMAND="SYNTH_COMMAND_52ab31"
readonly HOOK_FILE="$SOURCE_REPO/zsh/.track-hooks.zsh"
readonly DRIVER_SOURCE="$SCRIPT_DIR/track-focus-driver.swift"
readonly DRIVER_BIN="$TEST_ROOT_REAL/focus-driver"
SKIP_REASON=""

# tstamp TIME: a bare HH:MM:SS is 2026-12-03 in Sao Paulo (-03:00); a full ISO time passes through.
tstamp() { case "$1" in *T*) printf '%s' "$1" ;; *) printf '2026-12-03T%s-03:00' "$1" ;; esac; }
# sig TIME SOURCE KIND TAB: sends one signal; the tab is the foreground one unless FG_JSON says otherwise.
# SIG_DIR picks the working directory, SIG_STDIN a hook payload file.
sig() {
  local fg="${FG_JSON:-$(jq -nc --arg t "$4" '{status: "ok", tab: $t}')}"
  TRACK_NOW_T="$(tstamp "$1")" TRACK_TAB_T="$4" TRACK_FOREGROUND_T="$fg" \
    run_in "${SIG_DIR:-$P/padoque}" signal --source "$2" --kind "$3" <"${SIG_STDIN:-/dev/null}"
  [[ $RC -ne 0 ]] || check_invariants
}
status_at() {
  TRACK_NOW_T="$(tstamp "$1")" run_in "${SIG_DIR:-$P/padoque}" status
  [[ $RC -ne 0 ]] || check_invariants
}
state_q() { jq -cS "$1" "$STATE_FILE"; }
state_sum() { shasum <"$STATE_FILE"; }
request_count() { wc -l <"$REQUEST_LOG" | tr -d ' '; }
no_interval() { [[ "$(jq -c '.activity.interval // null' "$STATE_FILE" 2>/dev/null || echo null)" == null ]]; }
assert_markers_absent() {
  local mark
  for mark in "$MARK_PROMPT" "$MARK_COMMAND"; do
    ! grep -rqF -- "$mark" "$TEST_HOME" "$REQUEST_LOG" "$SECURITY_LOG" "$OUT" "$ERR" || fail "synthetic marker $mark leaked"
  done
}

test_a04_only_a_foreground_human_action_opens_one_interval() {
  reset_sim
  write_config false
  local tab=/dev/ttys041 payload="$TEST_ROOT_REAL/payload.json" before_requests before
  jq -nc --arg p "$MARK_PROMPT $MARK_COMMAND" --arg cwd "$P/padoque" \
    '{session_id: "s-1", cwd: $cwd, hook_event_name: "UserPromptSubmit", prompt: $p}' >"$payload"
  before_requests=$(request_count)
  export SIG_DIR="$TEST_HOME" SIG_STDIN="$payload"  # the payload's cwd, not the process directory, names the project

  local kind
  for kind in open chpwd focus; do sig 10:00:00 zsh "$kind" "$tab"; assert_eq 0 "$RC" "$kind exit"; done
  for kind in stop tool; do sig 10:00:30 claude "$kind" "$tab"; assert_eq 0 "$RC" "$kind exit"; done
  no_interval || fail "opening a tab, navigating, an autonomous tool or a finished response opened an interval"
  sig 10:04:00 claude prompt "$tab"
  assert_eq 0 "$RC" "prompt exit"
  assert_eq '"2026-12-03T13:04:00Z"' "$(state_q .activity.interval.start)" "the human action opens the interval at its own time"
  assert_eq 22 "$(state_q .activity.interval.project_id)" "project resolved from the payload's cwd"
  before=$(state_sum)
  sig 10:04:00 claude prompt "$tab"
  assert_eq "$before" "$(state_sum)" "a duplicate event adds zero transitions"
  sig 10:05:00 claude stop "$tab"
  sig 10:05:00 claude tool "$tab"
  assert_eq "$before" "$(state_sum)" "a response end or an autonomous tool prolongs nothing"
  SIG_DIR="$P/padoque" sig 10:06:00 zsh command "$tab"
  assert_eq '"2026-12-03T13:04:00Z"' "$(state_q .activity.interval.start)" "a later action extends, never reopens"
  assert_eq '"2026-12-03T13:06:00Z"' "$(state_q .activity.interval.last)" "last proven work"
  assert_eq null "$(state_q '.activity.closed // null')" "one interval, none closed"

  # Uncertain origin: the platform cannot say which tab is selected.
  FG_JSON='{"status":"ambiguous"}' sig 10:07:00 claude prompt "$tab"
  assert_eq '"2026-12-03T13:06:00Z"' "$(state_q .activity.interval.last)" "an uncertain origin proves no work"
  assert_eq 1 "$(state_q '.activity.candidates | length')" "the uncertain action is kept as a candidate"
  FG_JSON="$(jq -nc '{status: "ok", tab: "/dev/ttys999"}')" sig 10:07:30 claude prompt "$tab"
  assert_eq 2 "$(state_q '.activity.candidates | length')" "a tab that is not selected is a candidate too"
  assert_eq '"2026-12-03T13:06:00Z"' "$(state_q .activity.interval.last)" "a background tab proves no work"
  assert_eq "$before_requests" "$(request_count)" "signals never touch the network"
  status_at 10:08:00
  assert_eq 0 "$RC" "status exit"
  assert_in "$OUT" "origin uncertain" "status explains the limitation"
  assert_in "$OUT" "zero confirmed hours" "status says the candidate yields no hours"
  assert_in "$OUT" "not proof of a human" "status states the known limit of prompt hooks"
  assert_eq 0 "$(mutations)" "zero provider mutations"
  assert_markers_absent
  unset SIG_DIR SIG_STDIN
}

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

test_a05_switch_closes_a_and_opens_b_at_the_first_action_in_b() {
  reset_sim
  write_config false
  local ta=/dev/ttys001 tb=/dev/ttys002 before
  sig 09:00:00 zsh command "$ta"; sig 09:09:00 zsh command "$ta"; sig 09:18:00 zsh command "$ta"
  SIG_DIR="$P/bladecp" sig 09:20:00 zsh command "$tb"
  SIG_DIR="$P/bladecp" sig 09:27:00 zsh command "$tb"
  SIG_DIR="$P/bladecp" sig 09:34:00 zsh command "$tb"
  before=$(state_sum)
  SIG_DIR="$P/bladecp" sig 09:34:00 zsh command "$tb"
  SIG_DIR="$P/bladecp" sig 09:35:00 zsh focus "$ta"
  assert_eq "$before" "$(state_sum)" "a repeated event and a focus change add zero transitions"
  status_at 09:36:00
  assert_in "$OUT" "pending switch: BladeCP / Platform Engineering since 09:20:00" "the switch waits for the end of the block"
  TRACK_NOW_T="$(tstamp 09:40:00)" run_in "$P/padoque" pause
  assert_eq 0 "$RC" "pause exit"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z","switch"],[23,"2026-12-03T12:20:00Z","2026-12-03T12:40:00Z","pause"]]' \
    "$(state_q '[.activity.closed[] | [.project_id, .start, .end, .reason]]')" "A ends at 09:20, B runs 09:20 to 09:40"
  no_interval || fail "the pause closes the block"
  status_at 09:41:00
  assert_line "$OUT" "closed: Padoque / Data Consulting 09:00:00-09:20:00 1200s (switch)" "preview of A"
  assert_line "$OUT" "closed: BladeCP / Platform Engineering 09:20:00-09:40:00 1200s (pause)" "preview of B"
  assert_eq 0 "$(mutations)" "the simulated Track received zero mutations"
}

test_a05_return_to_a_is_one_uncertain_window_not_a_switch() {
  reset_sim
  write_config false
  local ta=/dev/ttys001 tb=/dev/ttys002
  sig 09:00:00 zsh command "$ta"
  SIG_DIR="$P/bladecp" sig 09:05:00 zsh command "$tb"
  SIG_DIR="$P/bladecp" sig 09:08:00 zsh command "$tb"
  sig 09:12:00 zsh command "$ta"
  sig 09:20:00 zsh command "$ta"
  sig 09:21:00 zsh exit "$ta"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z","alternation"],[22,"2026-12-03T12:12:00Z","2026-12-03T12:20:00Z","exit"]]' \
    "$(state_q '[.activity.closed[] | [.project_id, .start, .end, .reason]]')" "A is split at the first alternation"
  assert_eq '[["2026-12-03T12:05:00Z","2026-12-03T12:12:00Z","alternation",22,[23]]]' \
    "$(state_q '[.activity.uncertain[] | [.start, .end, .reason, .project_id, .other_project_ids]]')" "one window names A and B"
  no_interval || fail "the block is closed"
}

test_idle_cuts_at_the_last_proven_work_and_flags_the_gap() {
  reset_sim
  write_config false
  local tab=/dev/ttys003
  sig 14:00:00 zsh command "$tab"; sig 14:02:00 zsh command "$tab"
  status_at 14:11:59
  no_interval && fail "still open one second before the deadline"
  status_at 14:12:00
  assert_line "$OUT" "closed: Padoque / Data Consulting 14:00:00-14:02:00 120s (idle)" "ten minutes after the last work the interval ends at the last work"
  sig 14:20:00 zsh command "$tab"
  assert_eq '"2026-12-03T17:20:00Z"' "$(state_q .activity.interval.start)" "a new interval opens at the new action"
  assert_eq '[["2026-12-03T17:02:00Z","2026-12-03T17:20:00Z","idle"]]' \
    "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" "14:02 to 14:20 is flagged, never counted"
  jq '.idle_seconds = 300' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  sig 14:24:00 zsh command "$tab"
  status_at 14:29:00
  assert_line "$OUT" "closed: Padoque / Data Consulting 14:20:00-14:24:00 240s (idle)" "the limit is configurable"
  write_config false
  assert_eq 0 "$(mutations)" "zero provider mutations"
}

test_a08_other_tab_and_response_end_keep_the_interval_and_recovery_ends_at_last_work() {
  local t1=/dev/ttys011 t2=/dev/ttys012 scenario holder before_requests reason
  reset_sim
  write_config false
  sig 15:00:00 zsh command "$t1"; sig 15:04:00 zsh command "$t2"
  sig 15:08:00 zsh exit "$t2"
  sig 15:09:00 claude stop "$t1"
  sig 15:12:00 zsh command "$t1"
  no_interval && fail "closing another tab or finishing a response ended the interval"
  assert_eq '"2026-12-03T18:12:00Z"' "$(state_q .activity.interval.last)" "last proven work 15:12"

  for scenario in exit sleep crash; do
    reset_sim
    write_config false
    reason=idle
    case "$scenario" in
      exit)  # the last attended tab goes away
        sig 15:00:00 zsh command "$t1"; sig 15:06:00 zsh command "$t1"; sig 15:12:00 zsh command "$t1"
        sig 15:15:00 zsh exit "$t1"
        reason="exit" ;;
      sleep)  # the Mac sleeps: the wall clock jumps and no signal arrives; the next look settles it
        sig 15:00:00 zsh command "$t1"; sig 15:06:00 zsh command "$t1"; sig 15:12:00 zsh command "$t1"
        status_at 15:13:00
        no_interval && fail "sleep: closed before the idle limit"
        status_at 15:59:00
        no_interval || fail "sleep: the jump was not settled" ;;
      crash)  # the observer died: the state keeps an open interval and nobody closed it cleanly
        write_state "$(jq -nc '{activity: {interval: {project_id: 22, start: "2026-12-03T18:00:00Z", last: "2026-12-03T18:12:00Z",
          tabs: ["/dev/ttys011"], by: {source: "zsh", kind: "command"}}}}')"
        python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(60)' "$(dirname -- "$STATE_FILE")/lock" >"$TEST_ROOT_REAL/held" &
        holder=$!
        for _ in $(seq 50); do [[ -s "$TEST_ROOT_REAL/held" ]] && break; sleep 0.1; done
        kill -9 "$holder"
        wait "$holder" 2>/dev/null || true ;;
    esac
    before_requests=$(request_count)
    sig 16:00:00 zsh command "$t1"
    assert_eq 0 "$RC" "$scenario: the first action after the gap"
    assert_eq "[[\"2026-12-03T18:00:00Z\",\"2026-12-03T18:12:00Z\",\"$reason\"]]" "$(state_q '[.activity.closed[] | [.start, .end, .reason]]')" \
      "$scenario: the proven interval ends at 15:12"
    assert_eq '"2026-12-03T19:00:00Z"' "$(state_q .activity.interval.start)" "$scenario: a new interval opens at 16:00"
    assert_eq '[["2026-12-03T18:12:00Z","2026-12-03T19:00:00Z"]]' "$(state_q '[.activity.uncertain[] | [.start, .end]]')" \
      "$scenario: the gap is recorded with its real window, with zero automatic minutes"
    assert_eq "$before_requests" "$(request_count)" "$scenario: no network"
    assert_eq 0 "$(mutations)" "$scenario: zero provider mutations"
  done
}

# ---------------------------------------------------------------- FocusBreaks (A16)

# The Swift build peaks near 900 MB, so the binary is cached per user and per source hash: a second run compiles nothing.
focus_build() {
  [[ -x "$DRIVER_BIN" ]] && return 0
  command -v swiftc >/dev/null 2>&1 || { SKIP_REASON="swiftc is not available, so the real FocusBreaks coordinator cannot be built"; return 1; }
  local sources=("$SOURCE_REPO"/apps/FocusBreaks/Sources/FocusBreakCore/*.swift "$DRIVER_SOURCE") cache cached
  cache="${TMPDIR:-/tmp}/dotfiles-track-cache-$(id -u)"
  [[ -d "$cache" ]] || mkdir -m 700 -- "$cache"
  [[ -O "$cache" && ! -L "$cache" ]] || fail "the driver cache is not a directory owned by this user: $cache"
  cached="$cache/focus-driver-$(cat -- "${sources[@]}" | shasum -a 256 | cut -c1-16)"
  if [[ ! -x "$cached" ]]; then
    swiftc -parse-as-library -swift-version 6 -module-cache-path "$TEST_ROOT_REAL/swift-modules" \
      "${sources[@]}" -o "$cached.$$" \
      >"$TEST_ROOT_REAL/swiftc.log" 2>&1 || fail "the FocusBreaks coordinator build failed: $(head -5 "$TEST_ROOT_REAL/swiftc.log")"
    mv -f -- "$cached.$$" "$cached"
  fi
  cp -- "$cached" "$DRIVER_BIN"
}

# focus_up NAME: the real coordinator, socket and recovery file in a temp directory; track reads it through FOCUS_DIR.
focus_up() {
  local in="$TEST_ROOT_REAL/fb-$1.in" out="$TEST_ROOT_REAL/fb-$1.out"
  FOCUS_DIR="$TEST_ROOT_REAL/fb-$1"
  FOCUS_STATE="$FOCUS_DIR/state/session-state.json"
  mkdir -p "$FOCUS_DIR"
  mkfifo "$in" "$out"
  "$DRIVER_BIN" "$FOCUS_DIR" 2026-12-03 "$(tstamp 14:00:00)" <"$in" >"$out" 2>"$TEST_ROOT_REAL/fb-$1.err" &
  FOCUS_PID=$!
  SERVER_PIDS+=("$FOCUS_PID")
  exec 7>"$in" 8<"$out"
  read -r -u 8 FOCUS_REPLY
  [[ "$FOCUS_REPLY" == ready ]] || fail "the coordinator did not start"
}
focus() {
  printf '%s\n' "$*" >&7
  read -r -u 8 FOCUS_REPLY
  [[ "$FOCUS_REPLY" == ok* ]] || fail "coordinator rejected '$*': $FOCUS_REPLY"
  FOCUS_ID=$(focus_identity)  # what the coordinator last wrote; track must never change it
}
focus_down() {
  printf 'quit\n' >&7
  read -r -u 8 FOCUS_REPLY
  exec 7>&- 8<&-
  wait "$FOCUS_PID" 2>/dev/null || true
}
focus_identity() {
  [[ -f "$FOCUS_STATE" ]] || { echo none; return; }
  printf '%s %s\n' "$(stat -f '%i %m %z' "$FOCUS_STATE")" "$(shasum <"$FOCUS_STATE")"
}
fsig() { SIG_DIR="$P/opsteam/superlogica" sig "$1" zsh command /dev/ttys200; }
fstatus() { SIG_DIR="$P/opsteam/superlogica" status_at "$1"; }

test_a16_real_coordinator_pause_resume_and_uncertain_windows() {
  focus_build || return 0
  reset_sim
  write_config false
  focus_up a16
  focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
  fstatus 14:00:00
  assert_in "$OUT" "focusbreaks: working" "the coordinator is seen"
  [[ -f "$STATE_FILE" ]] && { no_interval || fail "entering focus alone opened an interval"; }
  fsig 14:00:00; fsig 14:06:00; fsig 14:12:07
  focus clock "$(tstamp 14:13:00)"; focus cmd pause
  fstatus 14:13:00
  assert_eq 727 "$(state_q '.activity.closed[0] | (.end | fromdate) - (.start | fromdate)')" "the pause keeps 727 seconds"
  assert_eq '"2026-12-03T17:12:07Z"' "$(state_q '.activity.closed[0].end')" "the limit is the last proven work"
  assert_line "$OUT" "closed: Opsteam / Superlógica 14:00:00-14:12:07 727s (focus-pause)" "preview of the first interval"
  focus repeat   # the same pause request again
  local before
  before=$(state_sum)
  fstatus 14:13:30
  assert_eq "$before" "$(state_sum)" "a repeated pause adds zero transitions"
  fsig 14:15:00
  no_interval || fail "work during the pause opened an interval"
  assert_in "$STATE_FILE" "focus hold" "the action during the pause is kept as evidence only"
  focus clock "$(tstamp 14:20:00)"; focus cmd resume
  local deadline
  deadline=$(printf '%s' "$FOCUS_REPLY" | cut -d' ' -f3)
  fstatus 14:20:00
  no_interval || fail "resuming opened an interval by itself"
  assert_eq 1 "$(state_q '.activity.closed | length')" "resuming adds nothing"
  fsig 14:24:00
  assert_eq '"2026-12-03T17:24:00Z"' "$(state_q .activity.interval.start)" "a new start at 14:24"
  fsig 14:26:00; fsig 14:31:00; fsig 14:36:00
  assert_eq "$FOCUS_ID" "$(focus_identity)" "observing never rewrites the recovery file"

  # Scheduled reminder, snooze, skip.
  focus due
  fstatus "$deadline"
  assert_eq "$FOCUS_ID" "$(focus_identity)" "reading a reminder never rewrites the recovery file"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "the reminder flags one uncertain window"
  assert_eq '"focus-reminder"' "$(state_q '.activity.uncertain[0].reason')" "reason"
  assert_eq '"2026-12-03T17:36:00Z"' "$(state_q '.activity.uncertain[0].start')" "the window starts at the last proven work"
  assert_eq 2 "$(state_q '.activity.closed | length')" "the proven part is separated"
  fstatus "$deadline"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "reading again flags it once"
  focus cmd snooze; fstatus "$deadline"
  focus cmd skip; fstatus "$deadline"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "snooze and skip add no window"
  no_interval || fail "snooze or skip opened an interval"
  assert_eq 2 "$(state_q '.activity.closed | length')" "and no hours"
  assert_eq 0 "$(mutations)" "zero provider mutations"
  focus_down
  FOCUS_DIR=""
}

test_a16_a_lost_revision_flags_the_window() {
  focus_build || return 0
  reset_sim
  write_config false
  focus_up lost
  focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
  fsig 14:00:00; fsig 14:06:00
  fstatus 14:06:30
  focus clock "$(tstamp 14:10:00)"; focus cmd pause
  focus clock "$(tstamp 14:11:00)"; focus cmd resume
  fstatus 14:12:00
  assert_eq '[["2026-12-03T17:06:00Z","2026-12-03T17:12:00Z","focus-lost"]]' \
    "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" "a pause and resume between reads do not reconstruct a duration"
  assert_eq 360 "$(state_q '.activity.closed[0] | (.end | fromdate) - (.start | fromdate)')" "only the proven 360 seconds remain"
  focus_down
  FOCUS_DIR=""
}

test_a16_closed_app_keeps_the_tab_usable_and_the_saved_state_intact() {
  focus_build || return 0
  reset_sim
  write_config false
  focus_up closed
  focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
  focus_down
  local identity
  identity=$(focus_identity)
  fsig 14:00:00; fsig 14:05:00
  fstatus 14:06:00
  assert_in "$OUT" "focusbreaks: unavailable (app closed)" "the closed app is reported"
  assert_eq '"2026-12-03T17:00:00Z"' "$(state_q .activity.interval.start)" "the tab still opens an interval"
  assert_eq "$identity" "$(focus_identity)" "the saved recovery file is untouched"
  FOCUS_DIR=""
}

test_a16_manual_timer_and_onsite_visit_keep_their_times() {
  focus_build || return 0
  local kind before
  for kind in manual onsite; do
    reset_sim
    write_config false
    write_state "$(jq -nc --arg k "$kind" '{external: {kind: $k, since: "2026-12-03T16:00:00Z"},
      activity: {closed: [{project_id: 21, start: "2026-12-03T16:00:00Z", end: "2026-12-03T16:10:00Z", reason: "pause"}]}}')"
    before=$(state_q '[.external, .activity.closed]')
    focus_up "ext-$kind"
    focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
    fstatus 14:00:00; fsig 14:01:00
    focus clock "$(tstamp 14:02:00)"; focus cmd pause; fstatus 14:02:00; fsig 14:02:30
    focus clock "$(tstamp 14:03:00)"; focus cmd resume; fstatus 14:03:00; fsig 14:04:00
    focus due; fstatus "$(printf '%s' "$FOCUS_REPLY" | cut -d' ' -f3)"
    focus cmd snooze; fstatus 14:30:00
    focus cmd skip; fstatus 14:31:00
    assert_eq "$before" "$(state_q '[.external, .activity.closed]')" "$kind: the original times survive"
    no_interval || fail "$kind: automatic activity opened an interval"
    assert_eq null "$(state_q '.activity.uncertain // null')" "$kind: FocusBreaks transitions had no effect"
    assert_in "$OUT" "external: $kind" "$kind: status says automatic activity is suspended"
    focus_down
    FOCUS_DIR=""
  done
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
  assert_eq "$before_cl" "$(shasum <"$cl")" "preview leaves settings.json alone"
  assert_eq "$before_cx" "$(shasum <"$cx")" "preview leaves hooks.json alone"
  assert_eq "$requests" "$(request_count)" "setup --hooks never calls the provider"

  TRACK_NOW_T="2026-12-03T10:00:00-03:00" run_in "$TEST_HOME" setup --hooks --apply
  assert_eq 0 "$RC" "apply exit"
  assert_eq '["model","hooks","theme"]' "$(jq -c 'keys_unsorted' "$cl")" "key order is kept"
  assert_eq '["Stop","UserPromptSubmit"]' "$(jq -c '.hooks | keys_unsorted' "$cl")" "event order is kept"
  assert_eq '"keep-mine"' "$(jq -c '.hooks.UserPromptSubmit[0].hooks[0].command' "$cl")" "existing hook entries stay first"
  assert_eq '"keep-stop"' "$(jq -c '.hooks.Stop[0].hooks[0].command' "$cl")" "unrelated events are untouched"
  assert_eq '"keep-start"' "$(jq -c '.hooks.SessionStart[0].hooks[0].command' "$cx")" "codex entries are kept"
  entry='"$HOME/.local/bin/track" signal --source claude --kind prompt >/dev/null 2>&1 || true'
  assert_eq "$(jq -nc --arg c "$entry" '$c')" "$(jq -c '.hooks.UserPromptSubmit[1].hooks[0].command' "$cl")" "claude command is silent and never fails the prompt"
  assert_eq '"command"' "$(jq -c '.hooks.UserPromptSubmit[1].hooks[0].type' "$cl")" "type"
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

test_review1_single_visits_earn_nothing() {
  local t1=/dev/ttys021 t2=/dev/ttys022 t3=/dev/ttys023
  reset_sim
  write_config false
  sig 09:00:00 zsh command "$t1"; sig 09:05:00 zsh command "$t1"
  SIG_DIR="$P/bladecp" sig 09:10:00 zsh command "$t2"
  SIG_DIR="$P/opsteam/superlogica" sig 09:14:00 zsh command "$t3"
  sig 09:18:00 zsh command "$t1"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:10:00Z"]]' "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" \
    "single visits to B and C are billed to nobody"
  assert_eq '[["2026-12-03T12:10:00Z","2026-12-03T12:18:00Z","alternation"]]' "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" \
    "their span is one window"
  assert_eq '"2026-12-03T12:18:00Z"' "$(state_q .activity.interval.start)" "A continues after the window"

  # A single visit to B, then idle: A keeps only its own last action.
  reset_sim
  sig 09:00:00 zsh command "$t1"; sig 09:05:00 zsh command "$t1"
  SIG_DIR="$P/bladecp" sig 09:10:00 zsh command "$t2"
  status_at 09:25:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z"]]' "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" \
    "A does not gain the minutes after its own last action (idle)"
  assert_eq '[["2026-12-03T12:05:00Z","2026-12-03T12:10:00Z"]]' "$(state_q '[.activity.uncertain[] | [.start, .end]]')" "the unproven visit is a window"

  # ... or exit.
  reset_sim
  sig 09:00:00 zsh command "$t1"; sig 09:05:00 zsh command "$t1"
  SIG_DIR="$P/bladecp" sig 09:10:00 zsh command "$t2"
  sig 09:11:00 zsh exit "$t1"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z"]]' "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" \
    "A does not gain the minutes after its own last action (exit)"
  assert_eq 0 "$(mutations)" "zero provider mutations"
}

test_review4_a_clock_going_backwards_makes_one_window() {
  local tab=/dev/ttys031
  reset_sim
  write_config false
  sig 09:00:00 zsh command "$tab"; sig 09:05:00 zsh command "$tab"
  sig 09:06:00 zsh exit "$tab"
  sig 08:50:00 zsh command "$tab"; sig 08:55:00 zsh command "$tab"
  assert_eq '[["2026-12-03T11:50:00Z","2026-12-03T11:55:00Z","clock"]]' "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" \
    "one window with the real bounds of the early signals"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z"]]' "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" "no overlapping interval"
  no_interval || fail "an early signal opened an interval"
  sig 09:30:00 zsh command "$tab"
  assert_eq '"2026-12-03T12:30:00Z"' "$(state_q .activity.interval.start)" "work resumes at 09:30"

  reset_sim
  sig 09:00:00 zsh command "$tab"; sig 09:05:00 zsh command "$tab"
  sig 08:50:00 zsh command "$tab"
  assert_eq '"2026-12-03T12:05:00Z"' "$(state_q .activity.interval.last)" "an open interval is kept, never dropped silently"
  assert_eq 1 "$(state_q '[.activity.uncertain[] | select(.reason == "clock")] | length')" "and the early signal is flagged"
}

# alive_variant NAME: damages the recovery file of a live coordinator.
damage_recovery() {
  case "$1" in
    partial) head -c 40 "$FOCUS_STATE" >"$FOCUS_STATE.new" && mv "$FOCUS_STATE.new" "$FOCUS_STATE" && chmod 600 "$FOCUS_STATE" ;;
    mode) chmod 644 "$FOCUS_STATE" ;;
    schema) jq -c '.schemaVersion = 2' "$FOCUS_STATE" >"$FOCUS_STATE.new" && mv "$FOCUS_STATE.new" "$FOCUS_STATE" && chmod 600 "$FOCUS_STATE" ;;
    snapshot) jq -c '.coordinator.snapshot = []' "$FOCUS_STATE" >"$FOCUS_STATE.new" && mv "$FOCUS_STATE.new" "$FOCUS_STATE" && chmod 600 "$FOCUS_STATE" ;;
    deep) python3 -I -c 'import sys; sys.stdout.write("[" * 200000)' >"$FOCUS_STATE.new" && mv "$FOCUS_STATE.new" "$FOCUS_STATE" && chmod 600 "$FOCUS_STATE" ;;
  esac
}

test_review5_6_an_untrustworthy_recovery_file_fails_closed() {
  focus_build || return 0
  local variant
  for variant in partial mode schema snapshot deep; do
    reset_sim
    write_config false
    focus_up "bad-$variant"
    focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
    fstatus 14:00:00
    fsig 14:01:00; fsig 14:05:00
    damage_recovery "$variant"
    fstatus 14:06:00
    assert_eq 0 "$RC" "$variant: status survives"
    assert_not_in "$ERR" "Traceback" "$variant: no traceback from status"
    fsig 14:08:00
    assert_eq 0 "$RC" "$variant: signal survives"
    assert_not_in "$ERR" "Traceback" "$variant: no traceback from signal"
    assert_eq '[["2026-12-03T17:05:00Z","focus-unreadable"]]' "$(state_q '[.activity.uncertain[] | [.start, .reason]]')" "$variant: the span is flagged once"
    assert_eq '[[21,"2026-12-03T17:01:00Z","2026-12-03T17:05:00Z"]]' "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" "$variant: only the proven part is kept"
    no_interval || fail "$variant: an action was confirmed while the recovery file could not be trusted"
    assert_eq 'true' "$(state_q '[.activity.candidates[] | .reason == "focus-unreadable"] | any')" "$variant: actions are candidates"
    fstatus 14:09:00
    assert_in "$OUT" "focusbreaks: unreadable" "$variant: status says so"
    assert_eq 1 "$(state_q '.activity.uncertain | length')" "$variant: still flagged once"
    focus_down
    FOCUS_DIR=""
  done
}

test_review7_the_liveness_probe_never_takes_the_coordinator_lock() {
  focus_build || return 0
  reset_sim
  focus_up probe
  focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
  cat >"$TEST_ROOT_REAL/probe.py" <<'PY'
import fcntl, importlib.machinery, importlib.util, os, sys
from datetime import datetime, timezone
os.environ.update(TRACK_TEST="1", TRACK_FOCUSBREAKS_DIR=sys.argv[2])
loader = importlib.machinery.SourceFileLoader("track_cli", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("track_cli", loader))
loader.exec_module(mod)
def boom(*a, **k): raise AssertionError("flock called: the coordinator lock must never be taken")
mod.fcntl.flock = boom
sample = mod.read_focus({}, datetime(2026, 12, 3, 17, 0, tzinfo=timezone.utc))
print(sample["phase"] if sample else "none")
PY
  python3 -B -I "$TEST_ROOT_REAL/probe.py" "$TRACK_SOURCE" "$FOCUS_DIR" >"$OUT" 2>"$ERR" || fail "probe took a lock or failed: $(<"$ERR")"
  assert_eq working "$(<"$OUT")" "a live coordinator is seen without any flock call"
  focus_down
  python3 -B -I "$TEST_ROOT_REAL/probe.py" "$TRACK_SOURCE" "$FOCUS_DIR" >"$OUT" 2>"$ERR" || fail "probe failed: $(<"$ERR")"
  assert_eq none "$(<"$OUT")" "a stopped coordinator is seen as closed"
  FOCUS_DIR=""
}

test_review8_a_first_sample_with_an_open_interval_is_flagged_once() {
  focus_build || return 0
  reset_sim
  write_config false
  fsig 14:00:00; fsig 14:04:00  # the app is not running yet
  focus_up first
  focus clock "$(tstamp 14:00:00)"; focus configure; focus cmd start
  fstatus 14:05:00
  assert_eq '[["2026-12-03T17:04:00Z","focus-lost"]]' "$(state_q '[.activity.uncertain[] | [.start, .reason]]')" "a first sample, even working, flags the span"
  fstatus 14:05:30
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "once"
  assert_eq 240 "$(state_q '.activity.closed[0] | (.end | fromdate) - (.start | fromdate)')" "only the proven 240 seconds"
  focus_down
  FOCUS_DIR=""
}

test_review9_overrides_need_test_mode_and_the_provider_clock_is_real() {
  reset_sim
  write_config true
  local tab=/dev/ttys041 year
  year=$(date -u +%Y)
  # No test mode: the clock, the tab and the foreground override are ignored; the default Mac path confirms nothing.
  TRACK_TEST_T="" TRACK_NOW_T="2020-01-01T00:00:00Z" TRACK_TAB_T="$tab" TRACK_TTY_T="$tab" \
    TRACK_FOREGROUND_T="$(jq -nc --arg t "$tab" '{status: "ok", tab: $t}')" run_in "$P/padoque" signal --source zsh --kind command
  assert_eq 0 "$RC" "signal exit"
  no_interval || fail "an override confirmed work outside test mode"
  assert_eq '["foreground unmapped"]' "$(state_q '[.activity.candidates[].reason]')" "the real-Mac default: every action is a candidate"
  assert_eq false "$(state_q '.activity.candidates[0].at | startswith("2020")')" "the clock override is ignored"
  assert_eq null "$(state_q '.activity.closed // null')" "zero confirmed time"
  TRACK_TEST_T="" run_in "$P/padoque" status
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

test_review10_a_busy_lock_spools_the_signal_and_the_next_process_merges_it() {
  local t1=/dev/ttys051 t2=/dev/ttys052 holder spool="$TEST_HOME/.agents/state/track/spool"
  reset_sim
  write_config false
  rm -f "$spool" "$spool".merging.* "$TEST_HOME/.agents/state/track/lost"
  sig 09:00:00 zsh command "$t1"
  python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(30)' "$(dirname -- "$STATE_FILE")/lock" >"$TEST_ROOT_REAL/held" &
  holder=$!
  for _ in $(seq 50); do [[ -s "$TEST_ROOT_REAL/held" ]] && break; sleep 0.1; done
  local before
  before=$(state_sum)
  SIG_DIR="$P/bladecp" sig 09:05:00 zsh command "$t2"
  assert_eq 0 "$RC" "a busy lock does not fail the hook"
  SIG_DIR="$P/bladecp" sig 09:07:00 zsh command "$t2"
  assert_eq 0 "$RC" "second busy signal"
  kill -9 "$holder"
  wait "$holder" 2>/dev/null || true
  assert_eq "$before" "$(state_sum)" "state is untouched while the lock is held"
  assert_eq 2 "$(wc -l <"$spool" | tr -d ' ')" "both signals wait in the spool"
  assert_eq 600 "$(python3 -c 'import os, sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$spool")" "spool mode"
  assert_eq '["id","kind","pid","session","source","t","tab"]' "$(jq -sc '[.[0] | keys[] | select(. != "doubt")]' "$spool")" "a line holds only metadata"
  SIG_DIR="$P/bladecp" sig 09:08:00 zsh command "$t2"
  assert_eq '"2026-12-03T12:05:00Z"' "$(state_q .activity.pending.first)" "the merge restores the real switch time"
  [[ ! -e "$spool" ]] || fail "the spool is consumed"
  TRACK_NOW_T="$(tstamp 09:10:00)" run_in "$P/padoque" pause
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:05:00Z"],[23,"2026-12-03T12:05:00Z","2026-12-03T12:10:00Z"]]' \
    "$(state_q '[.activity.closed[] | [.project_id, .start, .end]]')" "A is not over-billed past 09:05"

  # Signals that cannot be recorded at all are counted and shown.
  write_state '{broken'
  sig 09:20:00 zsh command "$t1"
  assert_eq 1 "$RC" "corrupt state: the signal reports failure"
  write_state '{}'
  local gone="$TEST_ROOT_REAL/gone"
  mkdir -p "$gone"
  (cd -- "$gone" && rmdir "$gone" && HOME="$TEST_HOME" PATH="$STUBS:$PATH" TRACK_TEST=1 TRACK_NOW="$(tstamp 09:21:00)" TRACK_TAB="$t1" track signal --source zsh --kind command) \
    >"$OUT" 2>"$ERR" || true
  status_at 09:22:00
  assert_in "$OUT" "signals not recorded: 2" "status counts what could not be recorded"
}

test_review10_the_project_is_resolved_before_the_lock_is_taken() {
  reset_sim
  write_config false
  local wt="$TEST_HOME/workspaces/probe/wt" log="$TEST_ROOT_REAL/git-probe.log"
  mkdir -p "$TEST_HOME/workspaces/probe"
  git -C "$P/opsteam/superlogica" worktree add -q -b probe "$wt" 2>/dev/null || true
  : >"$log"
  cat >"$STUBS/git" <<'PY'
#!/usr/bin/env python3
import fcntl, os, sys
fd = os.open(os.path.join(os.environ["HOME"], ".agents/state/track/lock"), os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    state = "free"
except OSError:
    state = "held"
open(os.environ["GIT_PROBE_LOG"], "a").write(state + "\n")
os.close(fd)
os.execv("/usr/bin/git", ["git"] + sys.argv[1:])
PY
  chmod +x "$STUBS/git"
  GIT_PROBE_LOG="$log" SIG_DIR="$wt" sig 09:00:00 zsh command /dev/ttys061
  rm -f "$STUBS/git"
  assert_in "$log" "free" "git ran"
  assert_not_in "$log" "held" "git never runs while the state lock is held"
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
path = os.path.join(tempfile.mkdtemp(), "hooks.json")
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
  jq '.sync_attempts = 3 | .sync_spacing_seconds = 0.4 | .sync_cooldown_seconds = 300' "$CONFIG_FILE" >"$CONFIG_FILE.new" \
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
  TRACK_NOW_T="$(tstamp "$1")" run_in "$P/padoque" sync "${@:2}"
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

test_a09_publishes_a_closed_interval_exactly_once_across_sessions_and_restarts() {
  local t1=/dev/ttys051 t2=/dev/ttys052
  reset_sim
  sync_config false
  sig 09:00:00 zsh command "$t1"; sig 09:05:00 zsh command "$t2"; sig 09:12:00 zsh command "$t1"
  TRACK_NOW_T="$(tstamp 09:20:00)" run_in "$P/padoque" pause
  sync_at 09:31:00
  assert_eq 0 "$RC" "observation sync exit"
  assert_in "$OUT" "observation: would send POST /workspaces/1000/time_entries" "observation prints the decision"
  assert_eq 0 "$(mutations)" "observation: the provider receives zero mutations"

  sync_config true
  sync_at 09:31:00
  assert_eq 0 "$RC" "sync exit"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:20:00Z",1200]]' "$(track_entries)" "one entry with the exact bounds"
  jq -s -e '[.[] | select(.method == "POST")][0].body
    | .created_with == "dotfiles-track" and .description == "Consultoria de infraestrutura" and .tags == []' \
    "$REQUEST_LOG" >/dev/null || fail "the entry carries the generic description"
  sig 09:12:00 zsh command "$t1"  # the repeated event
  sync_at 09:32:00
  sync_at 09:33:00
  assert_eq 1 "$(count_req POST)" "restart and repeat: still one POST"
  assert_eq 1 "$(sim_entries | jq length)" "one entry for the interval"
  status_at 09:34:00
  assert_in "$OUT" "sync: last success" "status names the last success"
  assert_not_in "$OUT" "sync: pending" "nothing is pending after publication"

  # Two sessions syncing at once publish one entry.
  reset_sim
  closed_state 22 2026-12-03T14:00:00Z 2026-12-03T14:30:00Z
  sim "__latency?s=0.3"
  (OUT="$TEST_ROOT_REAL/o1" ERR="$TEST_ROOT_REAL/e1"; sync_at 11:31:00) &
  local first=$!
  (OUT="$TEST_ROOT_REAL/o2" ERR="$TEST_ROOT_REAL/e2"; sync_at 11:31:00) &
  local second=$!
  wait "$first" "$second"
  sim "__latency?s=0"
  assert_eq 1 "$(count_req POST)" "two sessions, one POST"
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
  sig 09:40:00 zsh command /dev/ttys053
  no_interval || fail "a signal opened an interval during the manual block"
  sync_at 09:41:00
  assert_in "$OUT" "manual intervention detected" "sync says why it does nothing"
  assert_eq "$requests" "$(request_count)" "a blocked sync makes zero provider calls"
  status_at 09:42:00
  assert_in "$OUT" "external: manual" "the block survives the restart"
  assert_eq "$manual" "$(manual_entries)" "the manual timer is still intact"

  run_in "$P/padoque" resume
  assert_eq 1 "$RC" "resume refuses while the manual timer still runs"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block stays"
  sim __edit '{"id":1,"stop":"2026-12-03T12:50:00Z","duration":1800}'
  run_in "$P/padoque" resume
  assert_eq 0 "$RC" "resume after the manual timer ended"
  assert_eq null "$(state_q '.external // null')" "track resume lifts the block"
  sig 10:00:00 zsh command /dev/ttys053
  no_interval && fail "automation resumed after track resume"
  assert_eq 1 "$(count_req POST)" "one POST"
}

test_a09_published_entries_are_only_flagged_never_modified() {
  # A published entry that is deleted, edited or overlapped by hand is reported once and left alone: no PUT, no DELETE.
  local case
  for case in cover deleted edited; do
    reset_sim
    sync_config true
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
    sync_at 09:31:00
    assert_eq 1 "$(count_req POST)" "$case: published"
    case "$case" in
      cover) sim __manual '{"project_id":23,"start":"2026-12-03T11:50:00Z","stop":"2026-12-03T12:40:00Z"}' ;;
      deleted) sim __remove '{"id":1}' ;;
      edited) sim __edit '{"id":1,"stop":"2026-12-03T12:25:00Z","duration":1500}' ;;
    esac
    sync_at 09:40:00
    assert_eq 0 "$RC" "$case: sync exit"
    assert_eq "[[\"2026-12-03T12:00:00Z\",\"2026-12-03T12:30:00Z\",\"$([[ $case == cover ]] && echo overlap || echo "$case")\"]]" \
      "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" "$case: one window with the real bounds"
    assert_eq '[]' "$(state_q '.activity.closed')" "$case: out of the confirmed total"
    assert_eq '"manual"' "$(state_q .external.kind)" "$case: the block is set"
    assert_eq 0 "$(count_req PUT)" "$case: no PUT"
    assert_eq 0 "$(count_req DELETE)" "$case: no DELETE"
    sync_at 09:41:00
    sync_at 09:42:00
    assert_eq 1 "$(state_q '.activity.uncertain | length')" "$case: reported once"
    assert_eq 1 "$(count_req POST)" "$case: nothing was sent again"
  done

  # The provider's own formatting (milliseconds, +00:00, no created_with) is not an edit.
  for case in ms offset nocw; do
    reset_sim
    sync_config true
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
    sync_at 09:31:00
    sim "__fmt?m=$case"
    sync_at 09:40:00
    assert_eq 0 "$(state_q '.activity.uncertain // [] | length')" "$case: nothing flagged"
    assert_eq null "$(state_q '.external // null')" "$case: no block"
    assert_eq 1 "$(count_req POST)" "$case: no second entry"
  done
  # ... and a lost response is still recognised by exact start, stop and project when created_with is absent.
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __drop
  sim "__fmt?m=nocw"
  sync_at 09:31:00
  assert_eq 1 "$(count_req POST)" "adopted without created_with"
  assert_eq 1 "$(sim_entries | jq length)" "one entry"
}

test_a09_late_manual_edit_and_lookalike_entries_are_contested_not_adopted() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":23,"start":"2026-12-03T13:00:00Z","stop":"2026-12-03T13:30:00Z"}'  # id 1, later in the day, other project
  sync_at 09:31:00
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "published while nothing overlapped"
  assert_eq null "$(state_q '.external // null')" "a manual entry that overlaps nothing blocks nothing"
  local manual
  sim __edit '{"id":1,"start":"2026-12-03T12:20:00Z","duration":4200}'  # a late manual edit that now overlaps the published entry
  manual=$(manual_entries)
  sync_at 09:40:00
  assert_eq 0 "$RC" "sync exit"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "our own entry is untouched"
  assert_eq "$manual" "$(manual_entries)" "the edited manual entry is intact, byte for byte"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","overlap"]]' "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" \
    "the contested interval is in review"
  assert_eq '"manual"' "$(state_q .external.kind)" "a late edit sets the block"
  sync_at 09:41:00
  sync_at 09:42:00
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "a repeat never duplicates the review"

  # A manual entry that equals the interval exactly is a look-alike: contested whole, never adopted, nothing sent.
  reset_sim
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim __manual '{"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:30:00Z"}'
  sync_at 09:31:00
  assert_eq 0 "$(mutations)" "no mutation beside an identical manual entry"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","manual"]]' "$(state_q '[.activity.uncertain[] | [.start, .end, .reason]]')" "the whole interval is in review"
  assert_eq '[]' "$(state_q '.activity.closed')" "and out of the confirmed total"
  assert_eq '"manual"' "$(state_q .external.kind)" "the block is set"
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

# reads_first N: after the first N logged requests, the next one is a GET and every request before the first POST is a GET.
reads_first() {
  jq -s -e --argjson n "$1" '.[$n:] | (map(.method) | index("POST")) as $p | $p != null and $p > 0 and (.[0:$p] | all(.method == "GET"))' \
    "$REQUEST_LOG" >/dev/null || fail "a mutation was sent before a reading of the provider"
}
# spaced N MIN: the last N requests were at least MIN seconds apart.
spaced() {
  jq -s -e --argjson n "$1" --argjson min "$2" '.[-$n:] | [., .[1:]] | transpose | map(select(.[1] != null) | .[1].ts - .[0].ts) | all(. >= $min)' \
    "$REQUEST_LOG" >/dev/null || fail "the attempts were not spaced by $2 s"
}
now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }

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

test_a10_quota_waits_the_full_reset_and_transient_failures_stop_after_three_spaced_attempts() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__fail?code=402&n=1&reset=60"
  sync_at 09:31:00
  assert_eq 1 "$RC" "402 fails the cycle"
  assert_eq 1 "$(request_count)" "one request"
  status_at 09:31:30
  assert_in "$OUT" "provider quota exhausted; no calls until 09:32:00" "status names the cause and the instant"
  assert_in "$OUT" "sync: pending 1" "the pending count stays"
  sync_at 09:31:30
  sync_at 09:31:59 --auto
  status_at 09:31:59
  assert_eq 1 "$(request_count)" "zero calls in the 60 s after the 402, status and sync included"
  local before
  before=$(request_count)
  sync_at 09:32:00
  assert_eq 0 "$RC" "at the reset the provider is read again"
  reads_first "$before"
  assert_eq 1 "$(count_req POST)" "then published"

  local code
  for code in 429 503 0; do
    reset_sim
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
    sim "__fail?code=$code"
    sync_at 09:31:00
    assert_eq 1 "$RC" "$code: the cycle fails"
    assert_eq 3 "$(request_count)" "$code: at most three attempts"
    spaced 3 0.35
    assert_eq 0 "$(mutations)" "$code: nothing was written"
    status_at 09:31:10
    assert_in "$OUT" "sync: pending 1" "$code: the pending count stays"
    assert_in "$OUT" "retrying until 09:36:00" "$code: status names the cause and the cooldown"
    before=$(request_count)
    sync_at 09:32:00 --auto
    assert_eq "$before" "$(request_count)" "$code: a background sync respects the cooldown"
    sim "__fail?code=off"
    sync_at 09:32:30
    assert_eq 0 "$RC" "$code: a manual sync after recovery"
    reads_first "$before"
    assert_eq 1 "$(sim_entries | jq length)" "$code: published once"
  done
}

test_a10_a_signal_returns_without_waiting_for_the_network() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__latency?s=3"
  local started elapsed
  started=$(now_ms)
  SPAWN_T=1 sig 09:40:00 zsh command /dev/ttys061
  elapsed=$(($(now_ms) - started))
  assert_eq 0 "$RC" "signal exit"
  [[ $elapsed -lt 2000 ]] || fail "the signal waited ${elapsed} ms for the network"
  for _ in $(seq 200); do [[ "$(sim_entries | jq length)" -ge 1 ]] && break; sleep 0.2; done
  sim "__latency?s=0"
  wait_sync_idle
  assert_eq 1 "$(count_req POST)" "the detached sync published once"
  assert_eq '[[22,"2026-12-03T12:00:00Z","2026-12-03T12:30:00Z",1800]]' "$(track_entries)" "with the exact bounds"

  # Automatic publishing off, and observation: the signal starts nothing.
  reset_sim
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  run_in "$P/padoque" auto disable
  assert_eq 0 "$RC" "auto disable"
  SPAWN_T=1 sig 09:40:00 zsh command /dev/ttys061
  sleep 1
  wait_sync_idle
  assert_eq 0 "$(request_count)" "auto disable: no background publication"
  status_at 09:41:00
  assert_in "$OUT" "automatic publishing: off" "status says so"
  run_in "$P/padoque" sync
  assert_eq 1 "$(count_req POST)" "track sync still publishes by hand"
  reset_sim
  sync_config false
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  SPAWN_T=1 sig 09:40:00 zsh command /dev/ttys061
  sleep 1
  wait_sync_idle
  assert_eq 0 "$(request_count)" "observation: a signal never reaches the provider"
}

test_the_overlap_invariant_can_fail() {
  reset_sim
  rm -f "$STATE_FILE"
  sim __seed '[{"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:30:00Z","created_with":"dotfiles-track"},
               {"project_id":23,"start":"2026-12-03T12:20:00Z","stop":"2026-12-03T12:50:00Z","created_with":"dotfiles-track"}]'
  if (check_invariants) >/dev/null 2>&1; then fail "two overlapping entries made by track passed the invariant"; fi
  sim __reset
  sim __seed '[{"project_id":22,"start":"2026-12-03T12:00:00Z","stop":"2026-12-03T12:30:00Z","created_with":"dotfiles-track"},
               {"project_id":23,"start":"2026-12-03T12:10:00Z","stop":"2026-12-03T12:50:00Z","created_with":"mobile"}]'
  check_invariants  # overlap with a manual entry is the contested case, not an invariant breach
}

# ---------------------------------------------------------------- review fixes (ticket 04)

uncertain_q() { state_q '[.activity.uncertain[] | [.start, .end, .reason]]'; }

test_item2_published_intervals_are_rechecked_for_a_configurable_time() {
  reset_sim
  sync_config true
  # Published 2 hours ago and gone at the provider: reported (the default window is 24 hours).
  write_state '{"activity":{"closed":[{"project_id":22,"start":"2026-12-03T09:00:00Z","end":"2026-12-03T10:00:00Z","reason":"pause","sent":77}]}}'
  sync_at 09:00:00
  assert_eq 0 "$RC" "sync exit"
  assert_eq '[["2026-12-03T09:00:00Z","2026-12-03T10:00:00Z","deleted"]]' "$(uncertain_q)" "an interval 2 h old is re-checked"
  assert_eq '"manual"' "$(state_q .external.kind)" "and blocks"
  # Published 3 days ago: outside the window, forgotten, zero requests.
  reset_sim
  write_state '{"activity":{"closed":[{"project_id":22,"start":"2026-11-30T09:00:00Z","end":"2026-11-30T10:00:00Z","reason":"pause","sent":77}]}}'
  sync_at 09:00:00
  assert_eq 0 "$(request_count)" "nothing old enough to matter is read for"
  assert_eq '[]' "$(state_q '.activity.closed')" "it is dropped from the state"
  assert_eq null "$(state_q '.activity.uncertain // null')" "and never reported"
  # A one-hour window: the 2 h old interval is no longer re-checked.
  reset_sim
  jq '.sync_recheck_hours = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  write_state '{"activity":{"closed":[{"project_id":22,"start":"2026-12-03T09:00:00Z","end":"2026-12-03T10:00:00Z","reason":"pause","sent":77}]}}'
  sync_at 09:00:00
  assert_eq 0 "$(request_count)" "the window is configurable"
}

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
  run_in "$P/padoque" resume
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

test_item4_a_4xx_on_a_post_sends_that_interval_to_review_and_the_queue_moves_on() {
  local code before
  for code in 400 404 422; do
    reset_sim
    sync_config true
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:20:00Z 22 2026-12-03T12:40:00Z 2026-12-03T13:00:00Z
    sim "__fail?code=$code&n=1&methods=POST"
    sync_at 09:31:00
    assert_eq 1 "$RC" "$code: the cycle reports a problem"
    assert_eq 2 "$(count_req POST)" "$code: the rejected POST is not retried and does not block the next interval"
    assert_eq '[[22,"2026-12-03T12:40:00Z","2026-12-03T13:00:00Z",1200]]' "$(track_entries)" "$code: the next interval is published"
    assert_eq "[[\"2026-12-03T12:00:00Z\",\"2026-12-03T12:20:00Z\",\"rejected by the provider (HTTP $code)\"]]" "$(uncertain_q)" \
      "$code: the rejected interval is in review with the reason"
    assert_eq '{}' "$(state_q '.ops // {}')" "$code: its operation record is cleared"
    assert_eq null "$(state_q '.external // null')" "$code: not a manual intervention"
    status_at 09:32:00
    assert_in "$OUT" "provider rejected an interval" "$code: status shows the cause"
    assert_not_in "$OUT" "sync: pending" "$code: nothing stays pending"
    before=$(request_count)
    sync_at 09:33:00 --auto
    assert_eq "$before" "$(request_count)" "$code: the cooldown applies to background syncs"
  done
}

test_item5_an_interval_of_an_unmapped_project_goes_to_review_once_at_no_cost() {
  reset_sim
  sync_config true
  closed_state 9999 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sync_at 09:31:00
  assert_eq 0 "$(request_count)" "no request is spent on it"
  assert_eq '[["2026-12-03T12:00:00Z","2026-12-03T12:30:00Z","project not in the map"]]' "$(uncertain_q)" "it is in review with the reason"
  assert_eq '[]' "$(state_q '.activity.closed')" "and no longer pending"
  sync_at 09:32:00
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "once"
  closed_state 9999 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  SPAWN_T=1 sig 09:40:00 zsh command /dev/ttys071
  sleep 1
  wait_sync_idle
  assert_eq 0 "$(request_count)" "a signal does not start a sync when nothing is publishable"
  assert_eq 1 "$(state_q '.activity.closed | length')" "the interval is left for a manual sync"
}

test_item6_one_read_per_cycle_and_no_read_after_the_write() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z
  sync_at 09:55:00
  assert_eq 3 "$(request_count)" "one interval: current timer, one entries read, one POST"
  reset_sim
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z 22 2026-12-03T12:20:00Z 2026-12-03T12:30:00Z 22 2026-12-03T12:40:00Z 2026-12-03T12:50:00Z
  sync_at 09:55:00
  assert_eq 5 "$(request_count)" "three intervals share the reads: 2 + 3 requests"
  assert_eq 3 "$(count_req POST)" "three entries"
  assert_eq 0 "$(jq -s '[.[] | select(.path | contains("page="))] | length' "$REQUEST_LOG")" "no speculative second page"
  assert_eq 1 "$(jq -s '[.[] | select(.path | test("/me/time_entries[?]"))] | length' "$REQUEST_LOG")" "one entries read"

  reset_sim
  sim __seed "$(python3 -I -c 'import json
from datetime import datetime, timedelta
b = datetime(2026, 12, 1)
f = "%Y-%m-%dT%H:%M:%SZ"
print(json.dumps([{"project_id": 23, "start": (b + timedelta(minutes=2 * i)).strftime(f), "stop": (b + timedelta(minutes=2 * i, seconds=30)).strftime(f)} for i in range(1000)]))')"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z
  : >"$REQUEST_LOG"
  sync_at 09:55:00
  assert_eq 1 "$RC" "a full page is an incomplete read"
  assert_in "$OUT" "incomplete" "the message says so"
  assert_eq 0 "$(count_req POST)" "nothing is mutated"
  assert_eq 2 "$(request_count)" "and it is not retried"
}

test_item7_a_manual_sync_waits_for_the_lock_a_bounded_time_and_a_cycle_has_a_deadline() {
  reset_sim
  sync_config true
  jq '.sync_lock_wait_seconds = 1' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z
  rm -f "$TEST_ROOT_REAL/held"
  python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("1")
time.sleep(8)' "$(dirname -- "$STATE_FILE")/sync.lock" "$TEST_ROOT_REAL/held" &
  local holder=$! started elapsed
  for _ in $(seq 50); do [[ -s "$TEST_ROOT_REAL/held" ]] && break; sleep 0.1; done
  started=$(now_ms)
  sync_at 09:31:00
  elapsed=$(($(now_ms) - started))
  kill -9 "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  assert_eq 1 "$RC" "a busy lock ends a manual sync"
  assert_in "$OUT" "another sync is running" "and says so"
  [[ $elapsed -lt 5000 ]] || fail "the manual sync waited ${elapsed} ms for the lock"
  assert_eq 0 "$(request_count)" "no request"

  # A server that drips its answer cannot hold the lock beyond the cycle's deadline.
  reset_sim
  jq '.sync_budget_seconds = 2' "$CONFIG_FILE" >"$CONFIG_FILE.new" && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:10:00Z
  sim "__drip?s=30"
  started=$(now_ms)
  sync_at 09:31:00
  elapsed=$(($(now_ms) - started))
  assert_eq 1 "$RC" "the slow answer fails the cycle"
  [[ $elapsed -lt 12000 ]] || fail "the cycle ran ${elapsed} ms past its deadline"
  wait_sync_idle
  assert_eq 0 "$(count_req POST)" "nothing was written on a half-read answer"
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
os.environ["TRACK_TEST"] = "1"
cwd2, env2 = mod.spawn_params()
out.update(test_keys=sorted(env2), test_base=mod.base_url())
print(json.dumps(out, sort_keys=True))
PY
  assert_eq '{"base": "https://api.track.toggl.com/api/v9", "cwd": "/", "keys": ["HOME", "PATH"], "stubs": false, "test_base": "http://127.0.0.1:9/api/v9", "test_keys": ["FAKE_X", "HOME", "PATH", "TRACK_API_BASE", "TRACK_NOW", "TRACK_TEST"]}' \
    "$(python3 -B -I "$TEST_ROOT_REAL/spawn.py" "$TRACK_SOURCE")" "a minimal environment and a neutral directory; the override is test-only"
  # Behaviour: outside test mode a loopback override reaches nobody (a dead proxy stands in for the real host).
  reset_sim
  write_config true
  https_proxy=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 TRACK_TEST_T="" run_in "$P/padoque" status
  assert_eq 0 "$(request_count)" "no request reaches the recorder without test mode"
}

test_item9_a_huge_reset_is_clamped_and_a_malformed_wait_keeps_the_hold() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__fail?code=402&n=1&reset=99999999999999999999999"
  sync_at 09:31:00
  assert_eq 1 "$RC" "the cycle fails cleanly"
  assert_not_in "$ERR" "Traceback" "no traceback"
  assert_eq '"2026-12-04T12:31:00Z"' "$(state_q .access.until)" "the wait is clamped to 24 hours"
  local until
  for until in '"garbage"' '5' 'null'; do
    reset_sim
    write_state "{\"access\":{\"cause\":\"quota\",\"since\":\"2026-12-03T12:30:00Z\",\"until\":$until},
      \"activity\":{\"closed\":[{\"project_id\":22,\"start\":\"2026-12-03T12:00:00Z\",\"end\":\"2026-12-03T12:30:00Z\",\"reason\":\"pause\"}]}}"
    sync_at 09:31:00
    assert_eq 0 "$(request_count)" "until=$until: a malformed wait keeps the hold"
    assert_not_in "$ERR" "Traceback" "until=$until: no traceback"
  done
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

test_pause_and_stop_do_not_wait_for_the_detached_sync() {
  local cmd started elapsed
  for cmd in pause stop; do
    reset_sim
    sync_config true
    closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
    sim "__latency?s=6&skip=current"
    started=$(now_ms)
    SPAWN_T=1 TRACK_NOW_T="$(tstamp 09:40:00)" run_in "$P/padoque" "$cmd"
    elapsed=$(($(now_ms) - started))
    assert_eq 0 "$RC" "$cmd exit"
    [[ $elapsed -lt 4000 ]] || fail "$cmd waited ${elapsed} ms for the network"
    for _ in $(seq 200); do [[ "$(sim_entries | jq length)" -ge 1 ]] && break; sleep 0.2; done
    sim "__latency?s=0"
    wait_sync_idle
    assert_eq 1 "$(count_req POST)" "$cmd: the detached sync published once"
  done
}

test_the_quota_hold_survives_a_restart_and_stops_the_background_sync() {
  reset_sim
  sync_config true
  closed_state 22 2026-12-03T12:00:00Z 2026-12-03T12:30:00Z
  sim "__fail?code=402&n=1&reset=60"
  sync_at 09:31:00
  assert_eq '"quota"' "$(state_q .access.cause)" "the wait is in the state file"
  local before
  before=$(request_count)
  SPAWN_T=1 sig 09:31:30 zsh command /dev/ttys072
  sleep 1
  wait_sync_idle
  assert_eq "$before" "$(request_count)" "a signal inside the wait starts no sync"
  sync_at 09:31:59
  assert_eq "$before" "$(request_count)" "a fresh process makes zero calls inside the wait"
}

test_no_automatic_put_or_delete_in_the_whole_suite() {
  [[ ! -s "$REQUEST_LOG.putdel" ]] || fail "automation sent a PUT or DELETE: $(<"$REQUEST_LOG.putdel")"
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

run_test "A01 setup previews three links by ID and preserves hooks across two runs" test_setup_validates_ids_and_preserves_hooks
run_test "A01 ambiguous, missing, archived and diverging links are inactive" test_setup_flags_ambiguous_missing_archived_inactive
run_test "A02 roots, nested repository, symlink and generic root" test_roots_nested_symlink
run_test "A02 worktrees resolve in flat and grouped layouts; status shows the simulated timer" test_worktrees_flat_and_grouped_layouts
run_test "A02 look-alike prefix, inconsistent manifest and mixed root stay unattributed" test_lookalike_inconsistent_and_mixed_are_unattributed
run_test "A02 a fourth project needs configuration only" test_fourth_project_by_configuration_only
run_test "observation mode records zero provider mutations" test_observation_performs_zero_mutations
run_test "A11 start, pause, resume, switch and stop are idempotent and respect manual timers" test_writing_lifecycle_is_idempotent
run_test "A11 closed entry keeps the exact seconds and a repeat leaves one entry" test_add_closed_entry_keeps_seconds
run_test "failures are reported; the token stays out of output, state and arguments" test_failures_are_reported_and_token_never_leaks
run_test "skill and example map ship with the CLI" test_skill_and_example_ship_with_the_cli
run_test "fix 1 manifest must be absolute, outside Git, and hold only repositories under its root" test_manifest_must_be_trustworthy
run_test "fix 2 a planted .git file is not a registered worktree" test_planted_git_file_is_not_a_worktree
run_test "fix 3 redirects are refused and the second host sees nothing" test_redirects_are_refused
run_test "fix 4 keychain names must be non-empty strings" test_keychain_names_must_be_non_empty_strings
run_test "fix 5 ownership needs a present id" test_owned_requires_a_present_id
run_test "fix 6 concurrent starts create one entry" test_concurrent_start_creates_one_entry
run_test "fix 7 corrupt state fails closed and state is written privately" test_state_is_never_guessed_and_is_written_privately
run_test "fix 8 a lost POST response is reconciled without duplicates" test_lost_response_is_reconciled
run_test "fix 9 a switch whose start fails records the pause" test_switch_partial_failure_is_recorded
run_test "fixes 10-12 unreadable, 402, 429 and future-start responses" test_provider_responses_are_classified
run_test "fix 13 pagination stops on a repeated page" test_project_pagination_stops_on_a_repeated_page
run_test "fix 14 add refuses empty and future periods" test_add_refuses_empty_and_future_periods
run_test "fix 15 status shows the age of a manual pause" test_status_shows_the_age_of_a_manual_pause
run_test "fix 16 the package holds only the script" test_package_holds_only_the_script
run_test "A12 mirror shows hours without rates; internal adds the fees; a break keeps 2h45m00s" test_a12_mirror_and_internal_report
run_test "A12 missing rates stay pending, rates follow their validity, unclassified entries are listed and summed" test_a12_missing_rate_period_and_classification
run_test "A14 two pages, filters, a correction, month clipping, incomplete flag, BladeCP time only" test_a14_pages_filters_correction_and_clipping
run_test "A14 the week follows the Track preference (0, 1, 3, 6)" test_a14_week_follows_the_track_preference
run_test "A14 a December to January month boundary" test_a14_year_boundary_month
run_test "review 1 entries and timers older than a day are found; the earliest date is named" test_f01_old_entries_and_old_running_timer
run_test "review 2 odd bodies and a full page make the report incomplete" test_f02_odd_bodies_and_the_row_cap
run_test "review 3 an entry without a project is never billed to a client" test_f03_null_project_is_never_billed
run_test "review 4 the rate follows the unclipped start" test_f04_rate_follows_the_unclipped_start
run_test "review 5 a stop before the start flags the report" test_f05_negative_entries_flag_the_report
run_test "review 6 entries outside the map are counted in every report kind" test_f06_entries_outside_the_map_are_counted
run_test "review 7 non-finite and non-positive rates stay pending" test_f07_invalid_rates_stay_pending
run_test "review 9 the mirror needs a client" test_f09_mirror_needs_a_client
run_test "review 10 labels lose their control characters" test_f10_labels_are_stripped_of_control_characters
run_test "review 11 the example rates are fictitious" test_f11_example_rates_are_fictitious
run_test "A04 only a foreground human action opens one interval; no synthetic content is stored" test_a04_only_a_foreground_human_action_opens_one_interval
run_test "A04 zsh hooks forward no command line, never block and cost nothing without the binary" test_zsh_hooks_never_forward_the_command_line_and_never_block
run_test "A05 switching A to B closes A and opens B at the first action in B" test_a05_switch_closes_a_and_opens_b_at_the_first_action_in_b
run_test "A05 A to B to A leaves one uncertain window" test_a05_return_to_a_is_one_uncertain_window_not_a_switch
run_test "idle cuts at the last proven work and flags the gap" test_idle_cuts_at_the_last_proven_work_and_flags_the_gap
run_test "A08 other tab and response end keep the interval; exit, sleep and crash end at 15:12" test_a08_other_tab_and_response_end_keep_the_interval_and_recovery_ends_at_last_work
run_test "A16 real coordinator: pause 727 s, resume, new start, reminder, snooze and skip" test_a16_real_coordinator_pause_resume_and_uncertain_windows
run_test "A16 a lost revision flags the window" test_a16_a_lost_revision_flags_the_window
run_test "A16 closed app keeps the tab usable and the saved state intact" test_a16_closed_app_keeps_the_tab_usable_and_the_saved_state_intact
run_test "A16 manual timer and on-site visit keep their times" test_a16_manual_timer_and_onsite_visit_keep_their_times
run_test "setup --hooks previews, then merges only track's entries idempotently with a backup" test_setup_hooks_previews_then_merges_idempotently
run_test "review 1 single visits to other projects earn nothing" test_review1_single_visits_earn_nothing
run_test "review 4 a clock going backwards makes one window and no overlap" test_review4_a_clock_going_backwards_makes_one_window
run_test "review 5-6 an untrustworthy recovery file fails closed and never crashes" test_review5_6_an_untrustworthy_recovery_file_fails_closed
run_test "review 7 the liveness probe never takes the coordinator lock" test_review7_the_liveness_probe_never_takes_the_coordinator_lock
run_test "review 8 a first sample with an open interval is flagged once" test_review8_a_first_sample_with_an_open_interval_is_flagged_once
run_test "review 9 overrides need test mode; the provider clock is real; the real-Mac default confirms nothing" test_review9_overrides_need_test_mode_and_the_provider_clock_is_real
run_test "review 10 a busy lock spools the signal and the next process merges it; lost signals are counted" test_review10_a_busy_lock_spools_the_signal_and_the_next_process_merges_it
run_test "review 10 the project is resolved before the lock is taken" test_review10_the_project_is_resolved_before_the_lock_is_taken
run_test "review 11 zsh hooks call only the installed binary" test_review11_zsh_hooks_call_only_the_installed_binary
run_test "review 12 the installer validates both files first, keeps private backups and detects a changed file" test_review12_hook_installer_is_careful_with_files
run_test "A09 a closed interval is published once across two sessions and restarts; observation only previews" test_a09_publishes_a_closed_interval_exactly_once_across_sessions_and_restarts
run_test "A09 a manual start between read and write is kept, the contested part is reviewed, the block lasts until resume" test_a09_manual_start_between_read_and_write_is_kept_and_blocks_until_resume
run_test "A09 a late manual edit shortens our own entry only; a look-alike manual entry is never adopted" test_a09_late_manual_edit_and_lookalike_entries_are_contested_not_adopted
run_test "A09 a lost POST response, a crash window and a refused POST each leave exactly one entry" test_a09_a_lost_response_never_duplicates_and_a_failed_post_is_resent
run_test "A10 a locked Keychain and a rejected credential suspend sending, keep the pending and read before writing on recovery" test_a10_keychain_and_credential_failures_suspend_sending_and_keep_the_pending
run_test "A10 a 402 waits the full reset; 429, 5xx and a dropped connection stop after three spaced attempts" test_a10_quota_waits_the_full_reset_and_transient_failures_stop_after_three_spaced_attempts
run_test "A10 a signal returns without waiting for the network; auto disable and observation start nothing" test_a10_a_signal_returns_without_waiting_for_the_network
run_test "invariant: the provider never holds two overlapping entries made by track" test_the_overlap_invariant_can_fail

# ---------------------------------------------------------------- review (ticket 05)

review_at() { TRACK_NOW_T="$(tstamp "$1")" run_in "$P/padoque" review "${@:2}"; [[ $RC -ne 0 ]] || check_invariants; }
pending_ids() { sed -n 's/^pending \([0-9a-f]\{16\}\):.*/\1/p' "$OUT"; }
tracked_secs() { sim_entries | jq '[.[] | select(.created_with == "dotfiles-track") | .duration] | add // 0'; }
# alternation: A (padoque) at 08:55, B (bladecp) every 8 minutes from 09:00 to 09:56, A again at 10:00: window 09:00-10:00.
alternate_for_an_hour() {
  local ta=/dev/ttys061 tb=/dev/ttys062 m
  sig 08:55:00 zsh command "$ta"
  for m in 09:00 09:08 09:16 09:24 09:32 09:40 09:48 09:56; do SIG_DIR="$P/bladecp" sig "$m:00" zsh command "$tb"; done
  SIG_DIR="$P/bladecp" sig 09:56:00 zsh command "$tb"  # a repeated event
  sig 10:00:00 zsh command "$ta"
  sig 10:00:00 zsh command "$ta"
}

test_a06_one_pending_proportion_keeps_it_open_bounds_make_two_entries_once() {
  local id before total
  reset_sim
  sync_config true
  alternate_for_an_hour
  sync_at 10:05:00
  before=$(tracked_secs)
  review_at 10:05:00
  assert_eq 0 "$RC" "review exit"
  assert_eq 1 "$(pending_ids | wc -l | tr -d ' ')" "one pending item for the ambiguous window"
  id=$(pending_ids)
  assert_in "$OUT" "09:00:00-10:00:00" "the real bounds"
  assert_in "$OUT" "1h00m00s" "the real duration"
  assert_in "$OUT" "alternation" "the reason"
  assert_in "$OUT" "Padoque / Data Consulting" "candidate A"
  assert_in "$OUT" "BladeCP / Platform Engineering" "candidate B"
  assert_eq "$before" "$(tracked_secs)" "listing publishes nothing"
  total=$(state_sum)
  review_at 10:05:00 "$id" --share 22=40 --share 23=20
  assert_eq 1 "$RC" "a bare proportion is refused"
  assert_eq "$total" "$(state_sum)" "and the state is unchanged"
  review_at 10:05:00
  assert_eq "$id" "$(pending_ids)" "the item stays open"
  assert_eq "$before" "$(tracked_secs)" "nothing was published"
  review_at 10:05:00 "$id" --part 22 09:00 09:40 --part 23 09:40 10:00
  assert_eq 0 "$RC" "decision exit"
  assert_eq $((before + 3600)) "$(tracked_secs)" "two entries, 40 plus 20 minutes"
  assert_eq '[[22,2400],[23,1200]]' "$(sim_entries | jq -c '[.[] | select(.start >= "2026-12-03T12:00:00Z" and .start < "2026-12-03T13:00:00Z") | [.project_id, .duration]]')" "40 and 20 minutes at the simulator"
  review_at 10:05:00
  assert_eq "" "$(pending_ids)" "nothing is pending after the decision"
  total=$(count_req POST)
  review_at 10:05:00 "$id" --part 22 09:00 09:40 --part 23 09:40 10:00
  assert_eq 0 "$RC" "the same decision again is accepted and changes nothing"
  sync_at 10:06:00
  assert_eq "$total" "$(count_req POST)" "no second entry"
  assert_eq $((before + 3600)) "$(tracked_secs)" "the total is kept"
  review_at 10:05:00 "$id" --discard
  assert_eq 1 "$RC" "a different decision on a decided window is refused"
}

test_a06_two_tabs_of_one_project_count_one_hour() {
  local t1=/dev/ttys063 t2=/dev/ttys064 m
  reset_sim
  sync_config true
  for m in 09:00 09:08 09:16 09:24 09:32 09:40 09:48 09:56; do
    sig "$m:00" zsh command "$t1"
    sig "$m:00" zsh command "$t2"
  done
  sig 10:00:00 zsh command "$t1"
  TRACK_NOW_T="$(tstamp 10:00:00)" run_in "$P/padoque" pause
  sync_at 10:01:00
  assert_eq 3600 "$(tracked_secs)" "two tabs, one hour"
  assert_eq 1 "$(sim_entries | jq length)" "one entry"
}

test_a06_split_bounds_must_fit_the_window_and_not_overlap() {
  local id total args
  reset_sim
  sync_config true
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  total=$(state_sum)
  for args in "--part 22 09:00 09:40 --part 23 09:30 10:00" "--part 22 08:59 09:40" "--part 22 09:00 10:01" \
    "--part 22 09:00 09:40 --part 23 09:40" "--part 22 09:40 09:40" "--part 22 09:00 09:20 --part 22 09:20 09:21 --part 23 09:20 09:30" \
    "--part 99 09:00 09:10" "--confirm 22 --first-minutes 61" "--first-minutes 5" "--confirm 22 --discard"; do
    # shellcheck disable=SC2086
    review_at 10:05:00 "$id" $args
    [[ $RC -ne 0 ]] || fail "refused: $args"
    assert_eq "$total" "$(state_sum)" "state unchanged: $args"
  done
  assert_eq 0 "$(mutations)" "no provider mutation"
  review_at 10:05:00
  assert_eq "$id" "$(pending_ids)" "the item is still open"
}

test_a07_idle_window_survives_restart_and_month_and_each_decision_adds_its_minutes() {
  local tab=/dev/ttys065 choice id base want
  for choice in whole first6 discard; do
    reset_sim
    sync_config true
    sig 14:00:00 zsh command "$tab"; sig 14:02:00 zsh command "$tab"
    status_at 14:12:00
    sig 14:20:00 zsh command "$tab"
    sync_at 14:25:00
    base=$(tracked_secs)
    assert_eq 120 "$base" "only the proven two minutes are outside the review"
    review_at 14:25:00
    assert_eq 1 "$(pending_ids | wc -l | tr -d ' ')" "one pending item ($choice)"
    assert_in "$OUT" "14:02:00-14:20:00" "bounds ($choice)"
    assert_in "$OUT" "0h18m00s" "eighteen minutes ($choice)"
    id=$(pending_ids)
    review_at 14:26:00  # a restart is a new process; a month later the window is still there
    TRACK_NOW_T=2027-01-05T09:00:00-03:00 run_in "$P/padoque" review
    assert_eq "$id" "$(pending_ids)" "after the month change ($choice)"
    assert_eq "$base" "$(tracked_secs)" "waiting adds nothing to the billable total ($choice)"
    case "$choice" in
      whole) review_at 14:26:00 "$id" --confirm 22; want=$((base + 1080)) ;;
      first6) review_at 14:26:00 "$id" --confirm 22 --first-minutes 6; want=$((base + 360)) ;;
      discard) review_at 14:26:00 "$id" --discard; want=$base ;;
    esac
    assert_eq 0 "$RC" "decision exit ($choice)"
    assert_eq "$want" "$(tracked_secs)" "added minutes ($choice)"
    review_at 14:27:00
    assert_eq "" "$(pending_ids)" "decided ($choice)"
  done
}

test_review_in_observation_records_the_decision_and_previews_the_publication() {
  local id
  reset_sim
  sync_config false
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  review_at 10:05:00 "$id" --part 22 09:00 09:40 --part 23 09:40 10:00
  assert_eq 0 "$RC" "decision exit"
  assert_in "$OUT" "observation: would send POST" "the publication is a preview"
  assert_eq 0 "$(mutations)" "zero provider mutations"
  review_at 10:05:00
  assert_eq "" "$(pending_ids)" "the decision was recorded"
  sync_config true
  sync_at 10:06:00
  assert_eq 1 "$(sim_entries | jq '[.[] | select(.project_id == 23)] | length')" "published later through the same path"
}

test_review_part_bounds_are_whole_seconds_before_they_are_checked() {
  local id total
  reset_sim
  sync_config false
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  total=$(state_sum)
  review_at 10:05:00 "$id" --part 22 2026-12-03T09:05:00.2-03:00 2026-12-03T09:05:00.9-03:00
  assert_eq 1 "$RC" "a part that is empty once truncated to seconds is refused"
  assert_eq "$total" "$(state_sum)" "state unchanged"
}

test_review_repeat_is_judged_by_the_effect_not_the_argument_text() {
  local id
  reset_sim
  sync_config false
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  review_at 10:05:00 "$id" --part 22 09:00 09:40 --part 23 09:40 10:00
  assert_eq 0 "$RC" "decision exit"
  review_at 10:05:00 "$id" --part "Data Consulting" 09:00:00 09:40:00 --part 23 09:40:00 10:00:00
  assert_eq 0 "$RC" "the same effect written differently is a repeat: $(<"$ERR")"
  review_at 10:05:00 "$id" --part 22 09:00 09:30 --part 23 09:30 10:00
  assert_eq 1 "$RC" "a different effect is still refused"
}

test_review_a_window_across_midnight_needs_iso_bounds_and_says_so() {
  local id
  reset_sim
  sync_config false
  write_state '{"activity":{"uncertain":[{"start":"2027-01-01T02:50:00Z","end":"2027-01-01T03:10:00Z","reason":"alternation","project_id":22,"other_project_ids":[23]}]}}'
  review_at 2027-01-01T01:00:00-03:00
  id=$(pending_ids)
  review_at 2027-01-01T01:00:00-03:00 "$id" --part 22 23:50 00:00 --part 23 00:00 00:10
  assert_eq 1 "$RC" "clock times cannot cross midnight"
  assert_in "$ERR" "ISO" "the error names the way out"
  review_at 2027-01-01T01:00:00-03:00 "$id" --part 22 2026-12-31T23:50:00-03:00 2027-01-01T00:00:00-03:00 --part 23 2027-01-01T00:00:00-03:00 2027-01-01T00:10:00-03:00
  assert_eq 0 "$RC" "ISO bounds decide it: $(<"$ERR")"
}

test_review_arguments_never_crash_or_echo_control_characters() {
  local id total
  reset_sim
  sync_config false
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  total=$(state_sum)
  review_at 10:05:00 "$id" --confirm 22 --first-minutes 10000000000000
  assert_eq 1 "$RC" "a huge --first-minutes is refused"
  assert_not_in "$ERR" "Traceback" "no Python traceback"
  assert_in "$ERR" "track: " "the CLI's message format"
  review_at 10:05:00 "$(printf '\033]0;x\007\033[2J')" --discard
  assert_eq 1 "$RC" "a malformed id is refused"
  [[ "$(<"$ERR")" != *$'\033'* ]] || fail "the id was echoed raw: $(<"$ERR")"
  assert_eq "$total" "$(state_sum)" "state unchanged"
}

test_review_decisions_are_forgotten_after_the_recheck_window() {
  local id
  reset_sim
  sync_config false
  alternate_for_an_hour
  review_at 10:05:00
  id=$(pending_ids)
  review_at 10:05:00 "$id" --discard
  assert_eq 0 "$RC" "decision exit"
  assert_eq 1 "$(state_q '.reviewed | length')" "the decision is recorded"
  sync_at 2026-12-05T10:00:00-03:00
  assert_eq 0 "$(state_q '.reviewed | length')" "an old decision is pruned by the sync"
}

test_review_list_applies_spooled_signals_before_listing() {
  local t1=/dev/ttys051 t2=/dev/ttys052 holder spool="$TEST_HOME/.agents/state/track/spool"
  reset_sim
  write_config false
  rm -f "$spool" "$spool".merging.* "$TEST_HOME/.agents/state/track/lost"
  sig 09:00:00 zsh command "$t1"
  python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(30)' "$(dirname -- "$STATE_FILE")/lock" >"$TEST_ROOT_REAL/held" &
  holder=$!
  for _ in $(seq 50); do [[ -s "$TEST_ROOT_REAL/held" ]] && break; sleep 0.1; done
  SIG_DIR="$P/bladecp" sig 09:05:00 zsh command "$t2"
  sig 09:07:00 zsh command "$t1"
  kill -9 "$holder"
  wait "$holder" 2>/dev/null || true
  assert_eq 2 "$(wc -l <"$spool" | tr -d ' ')" "both signals wait in the spool"
  review_at 09:10:00
  assert_eq 0 "$RC" "list exit"
  assert_eq 1 "$(pending_ids | wc -l | tr -d ' ')" "the listing applies the spool and shows the window it closes"
}

run_test "review part bounds are whole seconds before they are checked" test_review_part_bounds_are_whole_seconds_before_they_are_checked
run_test "review repeat is judged by the effect, not the argument text" test_review_repeat_is_judged_by_the_effect_not_the_argument_text
run_test "review a window across midnight needs ISO bounds and says so" test_review_a_window_across_midnight_needs_iso_bounds_and_says_so
run_test "review arguments never crash or echo control characters" test_review_arguments_never_crash_or_echo_control_characters
run_test "review decisions are forgotten after the recheck window" test_review_decisions_are_forgotten_after_the_recheck_window
run_test "review list applies spooled signals before listing" test_review_list_applies_spooled_signals_before_listing
run_test "A06 one pending item; a proportion alone keeps it open; bounds give 40 and 20 minutes once" test_a06_one_pending_proportion_keeps_it_open_bounds_make_two_entries_once
run_test "A06 two tabs of one project count one hour" test_a06_two_tabs_of_one_project_count_one_hour
run_test "A06 split bounds must fit the window and not overlap" test_a06_split_bounds_must_fit_the_window_and_not_overlap
run_test "A07 the idle window outlives a restart and a month and each decision adds 18, 6 or 0 minutes" test_a07_idle_window_survives_restart_and_month_and_each_decision_adds_its_minutes
run_test "review in observation records the decision and previews the publication" test_review_in_observation_records_the_decision_and_previews_the_publication

# ---------------------------------------------------------------- allowance

readonly NOTIFY_LOG="$TEST_ROOT_REAL/notify.log"
export TRACK_NOTIFY_LOG="$NOTIFY_LOG"  # honored only in test mode: the notification is recorded, never shown

# allowance_config: Padoque (client 12) gets ten hours a month with notices at 80% and 100%.
allowance_config() {
  write_report_config '[]'
  jq '.allowances = [{client_id: 12, hours: "10", thresholds: [80, 100]}]' "$CONFIG_FILE" >"$CONFIG_FILE.new" \
    && mv "$CONFIG_FILE.new" "$CONFIG_FILE"
  reset_sim
  : >"$NOTIFY_LOG"
}
allowance_at() { TRACK_NOW_T="$1" run_in "$P/padoque" allowance "${@:2}"; }
notices() { grep -c '^aviso: ' "$OUT" || true; }
notified() { wc -l <"$NOTIFY_LOG" | tr -d ' '; }

test_a13_allowance_thresholds_balance_and_overage() {
  allowance_config
  row 22 2026-12-02T13:00:00Z 2026-12-02T20:59:00Z | seed_rows
  allowance_at 2026-12-10T15:00:00Z
  assert_eq 0 "$RC" "7h59 exit"
  assert_line "$OUT" "Consumido (confirmado): 7h59m00s (79.8%)" "7h59 is not yet 80%"
  assert_eq 0 "$(notices)" "no notice before 8h"

  row 22 2026-12-03T13:00:00Z 2026-12-03T13:01:00Z | seed_rows
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Consumido (confirmado): 8h00m00s (80.0%)" "8h is 80%"
  assert_line "$OUT" "Contratado: 10h00m00s" "contracted hours come from the map"
  assert_line "$OUT" "Saldo: 2h00m00s" "balance at 8h"
  assert_line "$OUT" "Excedente: 0h00m00s" "no overage at 8h"
  assert_eq 1 "$(notices)" "one notice at 80%"
  assert_in "$OUT" "80%" "the notice names the threshold"
  assert_eq 1 "$(notified)" "one macOS notification"
  allowance_at 2026-12-10T15:00:00Z
  assert_eq 0 "$(notices)" "repeating the reconciliation keeps one notice at 80%"

  row 22 2026-12-04T13:00:00Z 2026-12-04T14:55:00Z | seed_rows
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Consumido (confirmado): 9h55m00s (99.2%)" "9h55"
  assert_eq 0 "$(notices)" "no notice between the thresholds"
  row 22 2026-12-05T13:00:00Z 2026-12-05T13:10:00Z | seed_rows
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Saldo: 0h00m00s" "the balance stops at zero"
  assert_line "$OUT" "Excedente: 0h05m00s" "five minutes of overage"
  assert_eq 1 "$(notices)" "one notice at 100%"
  allowance_at 2026-12-10T15:00:00Z
  allowance_at 2026-12-10T16:00:00Z
  assert_eq 0 "$(notices)" "repeating keeps one notice at 100%"
  assert_eq 2 "$(notified)" "one notification per threshold, in total"
  assert_eq 2 "$(jq '.allowance_notices | length' "$STATE_FILE")" "the state records the two notices"

  allowance_at 2027-01-01T12:00:00Z
  assert_eq 0 "$RC" "next month exit"
  assert_line "$OUT" "Saldo: 10h00m00s" "the next month opens with the full allowance"
  assert_line "$OUT" "Consumido (confirmado): 0h00m00s (0.0%)" "no carried consumption"
  assert_eq 0 "$(mutations)" "the allowance sends GET requests only"
}

test_allowance_estimate_is_labelled_and_never_notifies_twice() {
  allowance_config
  row 22 2026-12-02T13:00:00Z 2026-12-02T20:40:00Z | seed_rows  # 7h40 confirmed
  write_state '{"activity":{"interval":{"project_id":22,"start":"2026-12-10T14:00:00Z","last":"2026-12-10T14:30:00Z","tabs":[],"by":"prompt"}}}'
  allowance_at 2026-12-10T14:31:00Z
  assert_eq 0 "$RC" "estimate exit"
  assert_line "$OUT" "Consumido (confirmado): 7h40m00s (76.7%)" "the confirmed figure excludes the estimate"
  assert_line "$OUT" "Estimativa local (nao confirmada): 0h30m00s" "the open interval is a labelled estimate"
  assert_eq 1 "$(notices)" "the estimate crosses 80% and says so"
  assert_in "$OUT" "estimativa" "the notice says it rests on an estimate"
  row 22 2026-12-10T14:00:00Z 2026-12-10T14:30:00Z | seed_rows  # now published
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Consumido (confirmado): 8h10m00s (81.7%)" "the estimate became confirmed"
  assert_not_in "$OUT" "Estimativa local" "the confirmed interval is not counted twice"
  assert_eq 0 "$(notices)" "confirming the estimate adds no duplicate notice"
  assert_eq 1 "$(notified)" "one notification only"
  assert_eq 0 "$(mutations)" "GET requests only"
}

test_allowance_incomplete_query_emits_no_notice() {
  allowance_config
  { row 22 2026-12-02T13:00:00Z 2026-12-02T17:00:00Z
    row 22 2026-12-03T13:00:00Z 2026-12-03T17:00:00Z
    row 22 2026-12-04T13:00:00Z 2026-12-04T13:30:00Z; } | seed_rows
  sim "__pagesize?n=1"
  sim "__failpage?n=2"
  allowance_at 2026-12-10T15:00:00Z
  assert_eq 2 "$RC" "an incomplete query exits 2"
  assert_in "$OUT" "CONSULTA INCOMPLETA" "the output says the query is incomplete"
  assert_eq 0 "$(notices)" "no notice from an incomplete total"
  assert_eq 0 "$(notified)" "no notification either"
  assert_eq null "$(jq -c '.allowance_notices // null' "$STATE_FILE" 2>/dev/null || echo null)" "nothing recorded as emitted"
  sim "__failpage?n=0"
  allowance_at 2026-12-10T15:00:00Z
  assert_eq 0 "$RC" "complete query exit"
  assert_eq 1 "$(notices)" "the notice comes once the total is complete"
}

test_allowance_clips_entries_at_the_month_boundary() {
  allowance_config
  row 22 2026-12-01T02:50:00Z 2026-12-01T03:30:00Z | seed_rows  # 23h50 on 30/11 to 00h30 on 01/12, local
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Consumido (confirmado): 0h30m00s (5.0%)" "December keeps 30 minutes"
  allowance_at 2026-12-10T15:00:00Z --month 2026-11
  assert_line "$OUT" "Consumido (confirmado): 0h10m00s (1.7%)" "November keeps 10 minutes"
  assert_eq 0 "$(mutations)" "GET requests only"
}

run_test "A13 allowance shows 80% and a 2h balance, then zero balance and 5 min overage, one notice per threshold, a fresh month" test_a13_allowance_thresholds_balance_and_overage
run_test "allowance estimate from an open local interval is labelled and never notifies twice" test_allowance_estimate_is_labelled_and_never_notifies_twice
run_test "allowance incomplete query emits no notice" test_allowance_incomplete_query_emits_no_notice
run_test "allowance clips an entry at the month boundary" test_allowance_clips_entries_at_the_month_boundary
run_test "A09 a published entry that is deleted, edited or overlapped by hand is flagged once and never modified; odd time formats are not edits" test_a09_published_entries_are_only_flagged_never_modified
run_test "item 2 published intervals are re-checked for a configurable time" test_item2_published_intervals_are_rechecked_for_a_configurable_time
run_test "item 3 a manual start or overlap blocks first; every free part is published after resume" test_item3_manual_detection_blocks_first_and_every_free_part_is_published_after_resume
run_test "item 4 a 4xx on a POST sends the interval to review and the queue moves on" test_item4_a_4xx_on_a_post_sends_that_interval_to_review_and_the_queue_moves_on
run_test "item 5 an interval of an unmapped project goes to review once at no cost" test_item5_an_interval_of_an_unmapped_project_goes_to_review_once_at_no_cost
run_test "item 6 one read per cycle, none after the write" test_item6_one_read_per_cycle_and_no_read_after_the_write
run_test "item 7 a manual sync waits for the lock a bounded time; a cycle has a deadline" test_item7_a_manual_sync_waits_for_the_lock_a_bounded_time_and_a_cycle_has_a_deadline
run_test "item 8 the detached sync inherits nothing; the base override needs test mode" test_item8_the_detached_sync_inherits_nothing_and_the_base_override_needs_test_mode
run_test "item 9 a huge 402 reset is clamped; a malformed wait keeps the hold" test_item9_a_huge_reset_is_clamped_and_a_malformed_wait_keeps_the_hold
run_test "item 10 a shared state directory and a symlinked lock are refused" test_item10_the_state_directory_must_be_private_and_the_lock_is_never_a_link
run_test "crash before the POST, after the answer, and a kill mid-POST each leave one entry" test_crash_windows_each_leave_exactly_one_entry
run_test "pause and stop do not wait for the detached sync" test_pause_and_stop_do_not_wait_for_the_detached_sync
run_test "the 402 hold survives a restart and stops the background sync" test_the_quota_hold_survives_a_restart_and_stops_the_background_sync
run_test "no automatic PUT or DELETE anywhere in the suite" test_no_automatic_put_or_delete_in_the_whole_suite

# ---------------------------------------------------------------- indicator and pilot controls (ticket 08)

indicator_at() { TRACK_NOW_T="$(tstamp "$1")" run_in "$P/padoque" indicator; assert_eq 0 "$RC" "the indicator always exits 0"; }

test_indicator_distinguishes_every_state_and_never_reaches_out() {
  reset_sim
  write_config false
  local tab=/dev/ttys071 payload="$TEST_ROOT_REAL/indicator-payload.json" before_requests before_keychain
  before_requests=$(request_count)
  before_keychain=$(wc -l <"$SECURITY_LOG")
  indicator_at 10:00:00
  assert_line "$OUT" "track stopped | sync off" "no state: stopped"

  jq -nc --arg p "$MARK_PROMPT $MARK_COMMAND" --arg cwd "$P/padoque" \
    '{session_id: "s-9", cwd: $cwd, hook_event_name: "UserPromptSubmit", prompt: $p}' >"$payload"
  SIG_STDIN="$payload" sig 10:00:00 claude prompt "$tab"
  indicator_at 11:05:00
  assert_line "$OUT" "track observing Padoque / Data Consulting - 1h05 auto | sync off" "a local interval in observation"
  assert_markers_absent

  write_state '{"external":{"kind":"manual","since":"2026-12-03T13:00:00Z","reason":"t"},"activity":{"uncertain":[{"start":"2026-12-03T12:00:00Z","end":"2026-12-03T12:30:00Z","reason":"idle","project_id":22,"other_project_ids":[]}]}}'
  indicator_at 10:30:00
  assert_line "$OUT" "track manual timer 30m manual | review 1 | sync off" "a manual timer and a pending review"

  write_state '{"activity":{"uncertain":[{"start":"2026-12-03T12:00:00Z","end":"2026-12-03T12:30:00Z","reason":"idle","project_id":22,"other_project_ids":[]}]}}'
  indicator_at 10:30:00
  assert_line "$OUT" "track stopped | review 1 | sync off" "stopped with a pending review"

  write_config true
  write_state '{"access":{"cause":"credential","since":"2026-12-03T13:00:00Z"}}'
  indicator_at 10:30:00
  assert_line "$OUT" "track stopped | sync NEEDS YOU (credential)" "a failure that needs the person"
  write_state '{"access":{"cause":"network","since":"2026-12-03T13:00:00Z"}}'
  indicator_at 10:30:00
  assert_line "$OUT" "track stopped | sync retrying (network)" "a failure that heals alone"
  write_state '{"activity":{"closed":[{"project_id":22,"start":"2026-12-03T13:00:00Z","end":"2026-12-03T14:00:00Z","reason":"idle"}]}}'
  indicator_at 10:30:00
  assert_line "$OUT" "track stopped | sync 1 unsent" "a closed interval waiting to be published"

  write_state 'not json'
  indicator_at 10:30:00
  assert_eq "" "$(<"$OUT")" "a corrupt state prints nothing"
  assert_eq "$before_requests" "$(request_count)" "the indicator never calls the provider"
  assert_eq "$before_keychain" "$(wc -l <"$SECURITY_LOG")" "the Keychain is never read"
  write_config false
}

test_indicator_shows_the_cached_allowance_with_its_age() {
  allowance_config
  local tab=/dev/ttys072 before
  row 22 2026-12-02T13:00:00Z 2026-12-02T19:30:00Z | seed_rows  # 6h30 confirmed
  allowance_at 2026-12-10T15:00:00Z
  assert_line "$OUT" "Consumido (confirmado): 6h30m00s (65.0%)" "the fixture"
  TRACK_NOW_T=2026-12-10T15:00:00Z TRACK_TAB_T="$tab" TRACK_FOREGROUND_T="{\"status\":\"ok\",\"tab\":\"$tab\"}" \
    run_in "$P/padoque" signal --source zsh --kind command </dev/null
  before=$(request_count)
  TRACK_NOW_T=2026-12-10T15:20:00Z run_in "$P/padoque" indicator
  assert_line "$OUT" "track local Padoque / Data Consulting - 20m auto | 6h30 of 10h (cache 20m) | sync ok" "6h30 of 10h from the cache"
  assert_eq "$before" "$(request_count)" "the figure came from the state file, not the provider"
  TRACK_NOW_T=2027-01-02T15:00:00Z run_in "$P/padoque" indicator
  assert_not_in "$OUT" " of " "a figure of another month is not shown"
}

test_a_repeated_pending_item_gives_one_notice() {
  reset_sim
  write_config false
  : >"$NOTIFY_LOG"
  alternate_for_an_hour
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "the alternation left one window"
  assert_eq 1 "$(notified)" "one notice for the window"
  assert_in "$NOTIFY_LOG" "1 item(s) to review" "the notice says what to do"
  assert_not_in "$NOTIFY_LOG" "padoque" "no project or command text in the notice"
  sig 10:00:00 zsh command /dev/ttys061
  status_at 10:05:00
  review_at 10:06:00
  assert_eq 1 "$(notified)" "the same pending item never repeats its notice"
}

test_auto_disable_stops_new_starts_names_the_destination_and_keeps_manual_and_pending() {
  reset_sim
  write_report_config '[]'
  local tab=/dev/ttys073 entries
  row 21 2026-12-03T05:00:00Z 2026-12-03T05:30:00Z | seed_rows  # a manual entry made by hand
  entries=$(sim_entries | jq -c .)
  sig 10:00:00 zsh command "$tab"
  write_state "$(jq -c '.activity.uncertain = [{start: "2026-12-03T08:00:00Z", end: "2026-12-03T08:30:00Z", reason: "idle", project_id: 22, other_project_ids: []}]' "$STATE_FILE")"
  TRACK_NOW_T="$(tstamp 10:02:00)" run_in "$P/padoque" auto disable
  assert_eq 0 "$RC" "disable exit"
  assert_in "$OUT" "automatic starts: off; manual entries and items to review are untouched" "the effect is stated"
  assert_in "$OUT" "in progress: Padoque / Data Consulting since 10:00:00 stays local when it closes" "where the open interval goes"
  indicator_at 10:02:30
  assert_in "$OUT" "auto-off" "the indicator shows the disabled state"
  SIG_DIR="$P/bladecp" sig 10:03:00 zsh command /dev/ttys074
  assert_eq 22 "$(state_q '.activity.interval.project_id')" "another project does not take over"
  assert_eq '["automation disabled"]' "$(state_q '[.activity.candidates[].reason]')" "its action is a zero-hour candidate"
  sig 10:05:00 zsh command "$tab"
  assert_eq '"2026-12-03T13:05:00Z"' "$(state_q '.activity.interval.last')" "the open interval goes on"
  sig 10:06:00 zsh exit "$tab"
  assert_eq 1 "$(state_q '.activity.closed | length')" "the interval closed locally"
  sig 11:00:00 zsh command "$tab"
  no_interval || fail "disabled: a new automatic start opened an interval"
  assert_eq 1 "$(state_q '.activity.uncertain | length')" "the pending item is kept"
  assert_eq 0 "$(mutations)" "nothing was sent while disabled"
  assert_eq "$entries" "$(sim_entries | jq -c .)" "the manual entry is untouched"
  TRACK_NOW_T="$(tstamp 11:05:00)" run_in "$P/padoque" auto enable
  sig 11:10:00 zsh command "$tab"
  assert_eq 22 "$(state_q '.activity.interval.project_id')" "enabled again: the next action starts an interval"
  assert_eq 1 "$(state_q '.activity.closed | length')" "the closed interval is kept"
  assert_eq 1 "$(state_q '[.activity.uncertain[] | select(.start == "2026-12-03T08:00:00Z")] | length')" "the pending item is still there"
}

run_test "A15 the indicator tells local, manual, stopped, review and sync failure apart, from the state file alone" test_indicator_distinguishes_every_state_and_never_reaches_out
run_test "A15 the Padoque indicator shows 6h30 of 10h from the cached figure with its age" test_indicator_shows_the_cached_allowance_with_its_age
run_test "A15 a repeated pending item gives one notice" test_a_repeated_pending_item_gives_one_notice
run_test "A15 auto disable stops new starts, names where the open interval goes and keeps manual entries and pending items" test_auto_disable_stops_new_starts_names_the_destination_and_keeps_manual_and_pending

printf '1..%s\n' "$TEST_NUMBER"
