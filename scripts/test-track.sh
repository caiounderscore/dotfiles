#!/usr/bin/env bash
# Integration tests for the `track` CLI. A stdlib HTTP server on loopback plays
# Toggl and records every request; a fake `security` plays the Keychain. Git and
# the filesystem are real, under one disposable root. Nothing here touches the
# real Keychain, the real ~/.config, or api.track.toggl.com.
# shellcheck disable=SC2030,SC2031,SC2012
# (the concurrency test runs two commands in subshells with their own OUT and ERR)
set -Eeuo pipefail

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
              week=1, pagesize=0, failpage=0, shape="", shapepage=0)
reset()

def now():
    return st["clock"] or datetime.now(timezone.utc).strftime(FMT)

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
        if path == "/__reset": entries.clear(); reset()
        elif path == "/__delay": st["delay"] = float(q["s"][0])
        elif path == "/__clock": st["clock"] = q.get("t", [None])[0]
        elif path == "/__drop": st["drop"] = True
        elif path == "/__failpost": st["failpost"] = True
        elif path == "/__garbage": st["garbage"] = q["on"][0] == "1"
        elif path == "/__projloop": st["projloop"] = 1 if q["on"][0] == "1" else 0
        elif path == "/__force":
            st["force"] = None if q["code"][0] == "0" else (int(q["code"][0]), q.get("loc", [None])[0])
        elif path == "/__manual":
            e = dict(workspace_id=WID, project_id=body["project_id"], start=body.get("start") or now(),
                     stop=None, duration=-1, created_with="mobile", tags=[])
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
            fh.write(json.dumps(dict(method=method, path=self.path, body=body)) + "\n")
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
            return self.reply(200, next((e for e in entries if e["stop"] is None), None))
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
            return self.reply(200, rows)
        if p == f"/workspaces/{WID}/time_entries" and method == "POST":
            if st["failpost"]: st["failpost"] = False; return self.reply(500, "no")
            e = dict(body, id=nxt[0]); nxt[0] += 1
            e["stop"] = body.get("stop"); entries.append(e)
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
  (cd -- "$dir" && HOME="$TEST_HOME" PATH="$STUBS:$PATH" TRACK_API_BASE="${TRACK_API_BASE_OVERRIDE:-$SIM_URL/api/v9}" \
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
write_state() { mkdir -p -- "$(dirname -- "$STATE_FILE")"; printf '%s\n' "$1" >"$STATE_FILE"; }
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

run_test() {
  CURRENT_TEST="$1"
  TEST_NUMBER=$((TEST_NUMBER + 1))
  [[ -z "${TEST_ONLY:-}" || "$2" == "$TEST_ONLY" ]] || return 0  # TEST_ONLY=test_function runs a single test
  "$2"
  printf 'ok %s - %s\n' "$TEST_NUMBER" "$CURRENT_TEST"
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

printf '1..%s\n' "$TEST_NUMBER"
