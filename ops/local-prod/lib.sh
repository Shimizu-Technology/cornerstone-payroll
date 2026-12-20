#!/usr/bin/env bash
# Shared settings and helpers for ops/local-prod. Sourced, never run.
# Nothing here prints a secret or puts one on a command line: keys and
# passwords stay in mode-600 files and reach processes through the environment.

set -euo pipefail

LP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$LP_DIR/../.." && pwd -P)"
API_DIR="$REPO_DIR/api"
WEB_DIR="$REPO_DIR/web"

log() { printf '[local-prod] %s\n' "$*"; }
warn() { printf '[local-prod] WARN %s\n' "$*" >&2; }
die() { printf '[local-prod] FAIL %s\n' "$*" >&2; exit 1; }

# Everything the mirror owns lives in one directory: database, Redis, logs,
# pids, certs, captured mail, stored files and built web surfaces. Its path is
# normalised once (no trailing slash, real parent directory), so every check
# and every process command line uses the same spelling.
normalize_state() {
  local raw="${LOCAL_PROD_HOME:-$HOME/.local/share/cornerstone-local-prod}" parent
  [[ "$raw" == /* ]] || die "LOCAL_PROD_HOME must be an absolute path"
  [[ "/$raw/" != */./* && "/$raw/" != */../* ]] || die "LOCAL_PROD_HOME must not contain . or .. segments"
  while [[ "$raw" == */ && "$raw" != / ]]; do raw="${raw%/}"; done
  [[ "$raw" != / ]] || die "refusing / as the local-prod data directory"
  parent="$(dirname "$raw")"
  [[ -d "$parent" ]] && parent="$(cd "$parent" && pwd -P)"
  STATE="${parent%/}/$(basename "$raw")"
}
normalize_state
STATE_MARKER=".cornerstone-local-prod"
# Clerk keys. An audit run refuses any other file, by either name (and
# clerk_guard.py checks again).
[[ -z "${LOCAL_PROD_AUDIT_RUN:-}" || -z "${CLERK_ENV_FILE:-}" ]] || die "CLERK_ENV_FILE is refused in audit mode (LOCAL_PROD_AUDIT_RUN is set)"
CLERK_ENV_FILE="${LOCAL_PROD_CLERK_ENV:-$HOME/.config/shimizu/clerk-payroll-local.env}"
# LOCAL_PROD_CLERK_MODE=stub swaps clerk_setup.py for clerk_stub.py, which
# makes no Clerk request; unset keeps the real Clerk development instance.
CLERK_MODE="${LOCAL_PROD_CLERK_MODE:-}"
# Audit runs (ops/local-prod/audit.sh) set LOCAL_PROD_AUDIT_RUN to the run id
# in the home's run.json, and live in short homes under ~/.cplp/<8 hex>.
AUDIT_RUN="${LOCAL_PROD_AUDIT_RUN:-}"
CPLP_ROOT="$(cd "$HOME" && pwd -P)/.cplp"
# An audit run takes every path from its home and the repo, in every script.
if [[ -n "$AUDIT_RUN" ]]; then
  for _override in LOCAL_PROD_CLERK_ENV LOCAL_PROD_PG_BIN LOCAL_PROD_RUBY_BIN; do
    [[ -z "${!_override:-}" ]] || die "$_override is refused in audit mode (LOCAL_PROD_AUDIT_RUN is set)"
  done
  unset _override
fi
# macOS's sun_path holds 104 bytes with its terminator; keep a margin.
SOCKET_PATH_LIMIT=100

ROOT_DOMAIN="cornerstone.localhost"
HTTPS_PORT=8443
PG_PORT=55432
# What preflight and cluster identity require, whatever PG_PORT and DB_NAME say.
MIRROR_PG_HOST=127.0.0.1
MIRROR_PG_PORT=55432
MIRROR_DB_NAME=cornerstone_payroll
REDIS_PORT=56379
STAFF_PORT=3110
EMPLOYEE_PORT=3111
CADDY_ADMIN_PORT=2099
CADDY_ADMIN="127.0.0.1:$CADDY_ADMIN_PORT"
PG_BIN="${LOCAL_PROD_PG_BIN:-/opt/homebrew/opt/postgresql@16/bin}"
# Where Rails processes find ruby and bundle; empty means rbenv's shims under
# the account's home (validated_env.py). Refused in audit mode.
RUBY_BIN="${LOCAL_PROD_RUBY_BIN:-}"
DB_NAME="cornerstone_payroll"
DB_OWNER="cornerstone_owner"

STAFF_ORIGIN="https://payroll.$ROOT_DOMAIN:$HTTPS_PORT"
API_ORIGIN="https://api.$ROOT_DOMAIN:$HTTPS_PORT"
EMPLOYEE_API_ORIGIN="https://employee-api.$ROOT_DOMAIN:$HTTPS_PORT"
TENANT_HOSTS=(harborfinch harborfinch-catering)

RUN="$STATE/run"
LOGS="$STATE/logs"
ENVS="$STATE/env"
SECRETS="$STATE/secrets.env"
PGPASS="$STATE/pgpass"

require_tools() {
  local missing=()
  for tool in "$PG_BIN/initdb" "$PG_BIN/pg_ctl" "$PG_BIN/psql" redis-server redis-cli caddy mkcert node npm bundle python3 curl lsof shasum security; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (brew install postgresql@16 redis caddy mkcert node)"
  [[ "$CLERK_MODE" == stub || -r "$CLERK_ENV_FILE" ]] || die "missing Clerk development keys file $CLERK_ENV_FILE"
}

check_clerk_mode() {
  [[ -z "$CLERK_MODE" || "$CLERK_MODE" == stub ]] || die "LOCAL_PROD_CLERK_MODE must be stub or unset"
}

# An audit run takes every path from its home and the repo (no overrides),
# enforces MFA, and claims what it starts under a dev-lifecycle session. Its
# Clerk mode is stub or real; real goes through the Clerk target guard
# (clerk_guard.py), which refuses without the operator-approved pin.
refuse_audit_overrides() {
  [[ -n "$AUDIT_RUN" ]] || return 0
  local name
  for name in LOCAL_PROD_CLERK_ENV LOCAL_PROD_PG_BIN LOCAL_PROD_RUBY_BIN; do
    [[ -z "${!name:-}" ]] || die "$name is refused in audit mode (LOCAL_PROD_AUDIT_RUN is set)"
  done
  [[ -n "${LOCAL_PROD_HOME:-}" ]] || die "audit mode needs LOCAL_PROD_HOME=~/.cplp/<id> (audit.sh sets it)"
  [[ "${LOCAL_PROD_REQUIRE_MFA:-true}" == true ]] || die "audit mode enforces MFA; LOCAL_PROD_REQUIRE_MFA=false is refused"
  [[ -n "${DEV_LIFECYCLE_SESSION:-}" ]] || die "audit mode requires DEV_LIFECYCLE_SESSION (every process it starts is claimed)"
  command -v dev-lifecycle >/dev/null 2>&1 || die "audit mode requires the dev-lifecycle command"
}

# Database routing comes only from the generated env files. A caller's
# *DATABASE_URL, PGSERVICE, PGHOSTADDR or non-local PGHOST stops the run.
refuse_inherited_routing() {
  local name bad=()
  while IFS= read -r name; do
    case "$name" in
      *DATABASE_URL | PGSERVICE | PGSERVICEFILE | PGHOSTADDR) [[ -z "${!name}" ]] || bad+=("$name") ;;
      PGHOST) case "${!name}" in "" | 127.0.0.1 | localhost | ::1 | /*) ;; *) bad+=("$name") ;; esac ;;
    esac
  done < <(compgen -e)
  ((${#bad[@]} == 0)) || die "refusing to run with ${bad[*]} set: the mirror's database settings come only from $ENVS"
}

# The full path of the PostgreSQL socket must fit macOS's sun_path.
check_socket_path() {
  local socket="$STATE/pg/run/.s.PGSQL.$PG_PORT" bytes
  bytes="$(printf '%s' "$socket" | LC_ALL=C wc -c | tr -d ' ')"
  ((bytes < SOCKET_PATH_LIMIT)) ||
    die "the PostgreSQL socket path would be $bytes bytes (limit $((SOCKET_PATH_LIMIT - 1))): use a short LOCAL_PROD_HOME such as ~/.cplp/<8 hex>"
}

# Homes under ~/.cplp are named by 8 lowercase hex characters; audit runs use
# nothing else.
check_home_layout() {
  if [[ "$STATE" == "$CPLP_ROOT"/* ]]; then
    [[ "$(dirname "$STATE")" == "$CPLP_ROOT" && "$(basename "$STATE")" =~ ^[0-9a-f]{8}$ ]] ||
      die "refusing $STATE: homes under $CPLP_ROOT are $CPLP_ROOT/<8 lowercase hex>"
  elif [[ -n "$AUDIT_RUN" ]]; then
    die "refusing $STATE: an audit run's home is $CPLP_ROOT/<8 lowercase hex>"
  fi
}

# An audit home is a real directory (not a symlink), a direct child of
# ~/.cplp named by 8 lowercase hex, with the marker and a run.json naming
# this run. Checked before anything in it is stopped or deleted.
require_audit_home() {
  local home="$1" run="$2"
  [[ "$home" == /* && "/$home/" != */./* && "/$home/" != */../* ]] || die "refusing audit home $home: not a plain absolute path"
  [[ "$(dirname "$home")" == "$CPLP_ROOT" && "$(basename "$home")" =~ ^[0-9a-f]{8}$ ]] ||
    die "refusing audit home $home: not $CPLP_ROOT/<8 lowercase hex>"
  [[ -d "$home" && ! -L "$home" && "$(cd "$home" && pwd -P)" == "$home" ]] || die "refusing audit home $home: not a canonical directory"
  [[ -f "$home/$STATE_MARKER" && ! -L "$home/$STATE_MARKER" ]] || die "refusing audit home $home: no $STATE_MARKER marker"
  [[ -f "$home/run.json" && ! -L "$home/run.json" ]] || die "refusing audit home $home: no run.json"
  python3 -I - "$home/run.json" "$run" "$home" <<'PY' || die "refusing audit home $home: its run.json does not name run $run and this home"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
sys.exit(0 if data.get("run_id") == sys.argv[2] and data.get("home") == sys.argv[3] else 1)
PY
}

# The home's run.json must name this audit run, this home and this checkout.
check_run_json() {
  [[ -n "$AUDIT_RUN" ]] || return 0
  local file="$STATE/run.json" sha
  [[ -f "$file" && ! -L "$file" ]] || die "audit run $AUDIT_RUN: $file is missing (audit.sh writes it before up.sh)"
  sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
  python3 -I - "$file" "$AUDIT_RUN" "$STATE" "$sha" <<'PY' || die "audit run $AUDIT_RUN: $file does not name this run, home and SHA"
import json, sys
path, run, home, sha = sys.argv[1:5]
data = json.load(open(path, encoding="utf-8"))
problems = [name for name, want in (("run_id", run), ("home", home), ("sha", sha)) if data.get(name) != want]
if problems:
    sys.exit("run.json: " + ", ".join(f"{name} differs" for name in problems))
PY
}

real_dir() { [[ -d "$1" ]] && (cd "$1" && pwd -P) || printf '%s' "$1"; }

# The one rule for the data directory, used before creating it and before
# deleting it: never a shared or top-level directory, never a symlink, never
# a directory holding this repository.
check_state_path() {
  local target="$STATE" repo bad
  [[ ! -L "$target" ]] || die "refusing $target: it is a symlink"
  [[ ! -L "$target/$STATE_MARKER" ]] || die "refusing $target: its marker is a symlink"
  [[ -e "$target" ]] && target="$(real_dir "$target")"
  for bad in / /Users /tmp /private/tmp /var /private/var "${TMPDIR:-/tmp}" "$HOME" "$HOME/.local" "$HOME/.local/share" \
      "$HOME/.config" "$HOME/Desktop" "$HOME/Documents" "$HOME/Downloads" "$HOME/Library" "$HOME/.cplp"; do
    [[ "$target" != "$(real_dir "${bad%/}")" ]] || die "refusing $target as the local-prod data directory"
  done
  repo="$REPO_DIR"
  [[ "$repo" != "$target" && "$repo" != "$target"/* ]] || die "refusing $target: it contains this repository"
}

# STATE must be a directory this script created (missing or empty) or one
# that already carries the marker. An existing directory is never adopted.
ensure_dirs() {
  umask 077
  check_state_path
  if [[ -e "$STATE" ]]; then
    [[ -d "$STATE" ]] || die "refusing $STATE: it is not a directory"
    if [[ ! -f "$STATE/$STATE_MARKER" && -n "$(ls -A "$STATE")" ]]; then
      die "refusing $STATE: it is not empty and has no $STATE_MARKER marker; choose another LOCAL_PROD_HOME"
    fi
  fi
  mkdir -p "$STATE"
  [[ -f "$STATE/$STATE_MARKER" ]] || echo "Cornerstone Payroll local production copy (ops/local-prod)" >"$STATE/$STATE_MARKER"
  mkdir -p "$RUN" "$LOGS" "$ENVS" "$STATE/pg/run" "$STATE/redis" "$STATE/certs" "$STATE/mail" "$STATE/storage" "$STATE/web"
  chmod 700 "$STATE"
}

# A minimal, explicit environment: a caller's PG*, CI or Render settings never
# reach the app (local mode refuses to boot with them anyway).
clean_env() {
  env -i HOME="$HOME" USER="${USER:-}" PATH="$PATH" LANG="${LANG:-en_US.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" \
    ${RBENV_VERSION:+RBENV_VERSION="$RBENV_VERSION"} "$@"
}

# Run a command with exactly one generated env file's settings, for a process
# profile (maint, staff, worker, employee): validated_env.py reads the file
# once, checks it against the profile, asks Rails what it would connect to
# under exactly that environment, then execs the command with it. Never
# sourced, never re-read; values never on argv. with_env PROFILE FILE COMMAND...
with_env() {
  local profile="$1" file="$2"; shift 2
  clean_env python3 -I "$LP_DIR/validated_env.py" --profile "$profile" ${RUBY_BIN:+--ruby-bin "$RUBY_BIN"} \
    --cache "$RUN/probe" --supervisor "$$" "$file" -- "$@"
}

pid_file() {
  [[ "$1" == postgres ]] && echo "$STATE/pg/data/postmaster.pid" || echo "$RUN/$1.pid"
}

process_cwd() { lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1 || true; }

# Whether pid is this mirror's Caddy, Redis or PostgreSQL. Paths are compared
# as fixed strings; ports must end at a non-digit. Rails services go by their
# record instead (rails_record_pid).
is_our_service() {
  local name="$1" pid="$2" command
  command="$(ps -ww -p "$pid" -o command= 2>/dev/null || true)"
  [[ -n "$command" ]] || return 1
  case "$name" in
    caddy) [[ "$command" == *caddy* && "$command" == *"$STATE/Caddyfile"* ]] || return 1 ;;
    redis)
      [[ "$command" =~ redis-server\ 127\.0\.0\.1:$REDIS_PORT([^0-9]|$) ]] || return 1
      [[ "$(process_cwd "$pid")" == "$STATE/redis" ]] || return 1 ;;
    postgres) [[ "$command" == *postgres* && "$command" == *"-D $STATE/pg/data"* ]] || return 1 ;;
    *) die "unknown service $name" ;;
  esac
  return 0
}

# Prints the service's live pid, or nothing. A pid file that isn't a positive
# integer, or whose process isn't that service, is reported and removed. A
# Rails service (staff, worker, employee) is found through its record instead
# (rails_record_pid); see rails_unverified for what happens otherwise.
service_pid() {
  local name="$1" file pid
  if is_rails_service "$name"; then
    pid="$(rails_record_pid "$name")"
    if [[ -n "$pid" ]]; then echo "$pid"; else rails_unverified "$name"; fi
    return 0
  fi
  file="$(pid_file "$name")"
  [[ -f "$file" ]] || return 0
  pid="$(head -1 "$file" | tr -d '[:space:]')"
  if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
    warn "ignoring $name pid file with an invalid pid"; [[ "$name" == postgres ]] || rm -f "$file"; return 0
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    [[ "$name" == postgres ]] || rm -f "$file"; return 0
  fi
  if ! is_our_service "$name" "$pid"; then
    warn "pid $pid in the $name pid file belongs to another process; leaving it alone"
    [[ "$name" == postgres ]] || rm -f "$file"
    return 0
  fi
  echo "$pid"
}

service_alive() { [[ -n "$(service_pid "$1")" ]]; }

port_holder() {
  lsof -nP -t "-iTCP@127.0.0.1:$1" "-iTCP@[::1]:$1" -sTCP:LISTEN 2>/dev/null | head -1 || true
}

# A UDP socket bound to the port on loopback (Caddy's HTTP/3 uses UDP 8443).
udp_port_holder() {
  lsof -nP -t "-iUDP@127.0.0.1:$1" "-iUDP@[::1]:$1" 2>/dev/null | head -1 || true
}

# Fails when anything else already listens on a loopback port we need.
require_free_port() {
  local holder; holder="$(port_holder "$1")"
  [[ -z "$holder" ]] || die "port $1 ($2) is already in use by pid $holder; stop it or change the port in lib.sh"
}

# dev-lifecycle claim under the session's own owner (DEV_LIFECYCLE_OWNER for a
# subagent, else the session's); prints only what it refused with.
lifecycle_claim() {
  local pid="$1" reason="$2" owner=()
  [[ -z "${DEV_LIFECYCLE_OWNER:-}" ]] || owner=(--owner "$DEV_LIFECYCLE_OWNER")
  command -v dev-lifecycle >/dev/null 2>&1 || { echo "dev-lifecycle is not installed"; return 1; }
  dev-lifecycle claim --session "$DEV_LIFECYCLE_SESSION" ${owner[@]+"${owner[@]}"} --reason "$reason" process "$pid" 2>&1 >/dev/null
}

claim() {
  # Register a started process with dev-lifecycle when an agent session is set.
  # It declines postgres and redis-server by design; their validated pid files
  # and down.sh cover those two. Any other refusal stops the run.
  local pid="$1" reason="$2"
  [[ -n "${DEV_LIFECYCLE_SESSION:-}" ]] || return 0
  lifecycle_claim "$pid" "$reason" >/dev/null && return 0
  [[ "$reason" == *postgres* || "$reason" == *redis* ]] && return 0
  die "dev-lifecycle did not claim pid $pid ($reason) for session $DEV_LIFECYCLE_SESSION; stop it with down.sh"
}

# A process's start time, which it keeps through exec and retitles, read the
# same way whatever the caller's time zone or locale. With its pid it is the
# process's identity: a reused pid always has a later start.
process_started() { TZ=UTC LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//' || true; }
marker_value() { sed -n "s/^$2=//p" "$1" | head -1; }

is_rails_service() { [[ "$1" == staff || "$1" == worker || "$1" == employee ]]; }

# Seconds a stop waits after SIGTERM, and again after SIGKILL.
STOP_WAIT=30

# A Rails service's working directory is this checkout's api and its standard
# output this mirror's log for it (start_rails opens both before launch).
runs_here() {
  local name="$1" pid="$2" stdout
  [[ "$(process_cwd "$pid")" == "$API_DIR" ]] || return 1
  stdout="$(lsof -a -p "$pid" -d 1 -Fn 2>/dev/null | sed -n 's/^n//p' | head -1 || true)"
  [[ "$stdout" == "$LOGS/$name.log" ]]
}

# start_rails's record of a Rails service, $RUN/<name>.identity: the launch's
# pid= and started= (kept through exec and every retitle), the up.sh that
# launched it (by= and by_started=), and claim=pending until the service is
# claimed, when a lifecycle session started it. A record whose pid now has
# another start time moves to $RUN/<name>.rejected, its values kept as
# recorded.pid= and recorded.started=.
identity_file() { echo "$RUN/$1.identity"; }

# The one rule for signalling, stopping or claiming a Rails service: the live
# pid that its record (or a rejected record) names, still with the recorded
# start time. Command lines play no part: Puma and Solid Queue retitle
# themselves (Solid Queue's supervisor lists its children's pids).
rails_record_pid() {
  local name="$1" file prefix pid started
  for file in "$RUN/$name.identity" "$RUN/$name.rejected"; do
    [[ -f "$file" && ! -L "$file" ]] || continue
    prefix=""; [[ "$file" == *.rejected ]] && prefix="recorded."
    pid="$(marker_value "$file" "${prefix}pid")" started="$(marker_value "$file" "${prefix}started")"
    [[ "$pid" =~ ^[1-9][0-9]*$ && -n "$started" ]] || continue
    if [[ "$(process_started "$pid")" == "$started" ]]; then echo "$pid"; return 0; fi
  done
  return 0
}

# No live process has the recorded identity. A record whose pid is gone is
# dropped; one whose pid now has another start time is set aside as rejected.
# A pid file naming a dead pid is dropped. One naming a live process stays,
# whatever that process is: it is unresolved (unresolved_holders), never
# signalled, and nothing starts a second copy beside it.
rails_unverified() {
  local name="$1" record pid file
  record="$(identity_file "$name")"
  if [[ -f "$record" ]]; then
    pid="$(marker_value "$record" pid)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      warn "pid $pid, recorded for $name, now has another start time (a reused pid); leaving it alone (see $RUN/$name.rejected)"
      { echo "rejected=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; sed 's/^/recorded./' "$record"; } >"$RUN/$name.rejected"
    fi
    rm -f "${RUN:?}/${name:?}.identity"
  fi
  file="$(pid_file "$name")"
  [[ -f "$file" ]] || return 0
  pid="$(head -1 "$file" | tr -d '[:space:]')"
  if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]] || ! kill -0 "$pid" 2>/dev/null; then rm -f "$file"; fi
  return 0
}

# Live processes no record vouches for that may be a copy of the service: the
# one its pid file names, and any whose standard output is this home's log
# for it, from whichever checkout. Printed space-separated; never signalled.
unresolved_holders() {
  local name="$1" own pid found=""
  own="$(rails_record_pid "$name")"
  for pid in $({ head -1 "$(pid_file "$name")" 2>/dev/null || true; } | tr -d '[:space:]') \
    $(lsof -a -d 1 -t "$LOGS/$name.log" 2>/dev/null || true); do
    [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "$own" && " $found " != *" $pid "* ]] || continue
    kill -0 "$pid" 2>/dev/null && found+="${found:+ }$pid"
  done
  echo "$found"
}

# Drops the pending claim from a service's record once it is claimed.
record_claimed() {
  local record; record="$(identity_file "$1")"
  grep -vx 'claim=pending' "$record" >"$record.tmp" || true
  mv "$record.tmp" "$record"
}

# A service whose start up.sh didn't live to claim (its record still says
# claim=pending): the next up.sh or down.sh reconciles it here. Only the
# recorded identity counts (a mismatch is rejected, never signalled). A
# matching one is claimed under the current session; if dev-lifecycle refuses
# because it was already running when this session began (its baseline), it
# is stopped instead and reported.
reconcile_pending_claims() {
  local name record pid refusal
  for name in staff worker employee; do
    record="$(identity_file "$name")"
    [[ -f "$record" ]] && grep -qx 'claim=pending' "$record" || continue
    pid="$(rails_record_pid "$name")"
    if [[ -z "$pid" || "$pid" != "$(marker_value "$record" pid)" ]]; then
      log "$name's pending claim names no live process with its recorded start time; nothing to reconcile"
      rails_unverified "$name"
    elif [[ -z "${DEV_LIFECYCLE_SESSION:-}" ]]; then
      warn "$name ($pid) was left unclaimed by an interrupted start; a run with DEV_LIFECYCLE_SESSION claims or stops it"
    elif refusal="$(lifecycle_claim "$pid" "local-prod $name")"; then
      log "claimed $name ($pid), left unclaimed by an interrupted start"
      record_claimed "$name"
    elif [[ "$refusal" == *"existed in the session baseline"* ]]; then
      stop_rails_service "$name" "$pid" || die "$name ($pid) is still running; stop it by hand"
      warn "stopped $name ($pid): an interrupted start left it unclaimed, and it predates this lifecycle session, which may not claim it"
    else
      warn "$name ($pid) was left unclaimed by an interrupted start and dev-lifecycle refused it ($refusal); stop it with down.sh"
    fi
  done
}

# Stops a Rails service, signalling only while it has its recorded pid and
# start time. Its pid file and records go only once that pid is gone; while
# it is alive, whatever it is now, everything stays and this returns 1.
stop_rails_service() {
  local name="$1" pid="$2" signal
  for signal in TERM KILL; do
    [[ "$(rails_record_pid "$name")" == "$pid" ]] || break
    [[ "$signal" == TERM ]] || warn "$name ($pid) ignored SIGTERM; sending SIGKILL"
    kill "-$signal" "$pid" 2>/dev/null || true
    for ((waited = 0; waited < STOP_WAIT * 4; waited++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  done
  kill -0 "$pid" 2>/dev/null && return 1
  [[ "$(head -1 "${RUN:?}/${name:?}.pid" 2>/dev/null)" != "$pid" ]] || rm -f "${RUN:?}/${name:?}.pid"
  rm -f "${RUN:?}/${name:?}.identity" "${RUN:?}/${name:?}.rejected"
}

release() {
  if [[ -n "${DEV_LIFECYCLE_SESSION:-}" ]] && command -v dev-lifecycle >/dev/null 2>&1; then
    dev-lifecycle release --session "$DEV_LIFECYCLE_SESSION" process "$1" >/dev/null 2>&1 || true
  fi
}

# Superuser SQL through the private socket only, to the maintenance database.
psql_super() {
  clean_env "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse -h "$STATE/pg/run" -p "$PG_PORT" -U postgres -d postgres "$@"
}

# Owner SQL over TCP; the password comes from the mode-600 pgpass file.
owner_psql() {
  clean_env PGPASSFILE="$PGPASS" "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse \
    -h 127.0.0.1 -p "$PG_PORT" -U "$DB_OWNER" -d "$DB_NAME" "$@"
}

# The last port setting in a postgresql.conf (up.sh appends port = 55432).
conf_port() {
  [[ -f "$1" ]] || return 0
  sed -nE 's/^[[:space:]]*port[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$1" | tail -1
}

# The filesystem half of cluster identity, also run before initdb and pg_ctl:
# the home and its pg directories are real, canonical directories.
verify_cluster_paths() {
  local dir
  [[ -d "$STATE" && ! -L "$STATE" && "$(real_dir "$STATE")" == "$STATE" ]] || die "cluster identity: $STATE is not a canonical directory"
  [[ -f "$STATE/$STATE_MARKER" && ! -L "$STATE/$STATE_MARKER" ]] || die "cluster identity: $STATE has no $STATE_MARKER marker"
  for dir in "$STATE/pg" "$STATE/pg/run" "$STATE/pg/data"; do
    [[ ! -L "$dir" ]] || die "cluster identity: $dir is a symlink, not the canonical data directory"
    [[ ! -e "$dir" || ( -d "$dir" && "$(real_dir "$dir")" == "$dir" ) ]] || die "cluster identity: $dir is not the canonical data directory"
  done
}

# Cluster identity, stage 1: before any bootstrap DDL, prove the server on the
# private socket is this home's own cluster. Reads files and asks the server
# itself; never trusts a port or path from the environment.
verify_cluster_stage1() {
  local data="$STATE/pg/data" pidfile pid pid_data pid_port command settings auto_port
  verify_cluster_paths
  check_home_layout
  [[ -z "$AUDIT_RUN" ]] || require_audit_home "$STATE" "$AUDIT_RUN"
  [[ ! -L "$STATE/pg" && ! -L "$data" && -d "$data" && "$(real_dir "$data")" == "$data" ]] ||
    die "cluster identity: $data is not the canonical data directory (reached through a symlink?)"
  pidfile="$data/postmaster.pid"
  [[ -f "$pidfile" && ! -L "$pidfile" ]] || die "cluster identity: $pidfile is missing"
  pid="$(sed -n 1p "$pidfile" | tr -d '[:space:]')"
  pid_data="$(sed -n 2p "$pidfile")"
  pid_port="$(sed -n 4p "$pidfile" | tr -d '[:space:]')"
  [[ "$pid_data" == "$data" ]] || die "cluster identity: postmaster.pid names another data directory"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null || die "cluster identity: postmaster.pid names no running process"
  command="$(ps -ww -p "$pid" -o command= 2>/dev/null || true)"
  [[ "$command" == *postgres* && "$command" == *"-D $data"* ]] || die "cluster identity: pid $pid is not postgres -D $data"
  [[ "$(conf_port "$data/postgresql.conf")" == "$MIRROR_PG_PORT" ]] || die "cluster identity: $data/postgresql.conf does not set port = $MIRROR_PG_PORT"
  auto_port="$(conf_port "$data/postgresql.auto.conf")"
  [[ -z "$auto_port" || "$auto_port" == "$MIRROR_PG_PORT" ]] || die "cluster identity: postgresql.auto.conf overrides the port"
  [[ "$pid_port" == "$MIRROR_PG_PORT" ]] || die "cluster identity: postmaster.pid says port ${pid_port:-unset}, not $MIRROR_PG_PORT"
  settings="$(psql_super -tA -F '|' -c "SELECT current_setting('data_directory'), current_setting('port'), current_setting('unix_socket_directories')")" ||
    die "cluster identity: no answer on the private socket $STATE/pg/run"
  [[ "$settings" == "$data|$MIRROR_PG_PORT|$STATE/pg/run" ]] || die "cluster identity: the server on $STATE/pg/run is another cluster"
}

# Stage 2: before schema load and before every later mutation. Stage 1, plus
# a live TCP connection to 127.0.0.1:55432 as the owner, to the mirror database.
verify_cluster_stage2() {
  verify_cluster_stage1
  local row want="$MIRROR_DB_NAME|$MIRROR_PG_HOST|$MIRROR_PG_PORT|$DB_OWNER|$DB_OWNER|$STATE/pg/data"
  row="$(owner_psql -tA -F '|' -c "SELECT current_database(), host(inet_server_addr()), inet_server_port(), current_user,
    (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()), current_setting('data_directory')")" ||
    die "cluster identity: can't reach $DB_NAME on $MIRROR_PG_HOST:$MIRROR_PG_PORT as $DB_OWNER"
  [[ "$row" == "$want" ]] || die "cluster identity: $MIRROR_PG_HOST:$MIRROR_PG_PORT is not this mirror's $DB_NAME owned by $DB_OWNER"
}

verify_cluster_identity() { verify_cluster_stage2; }

# The mirror database has nothing in it: no relations, sequences, functions or
# types outside the system schemas, no schema but public, no extension but
# plpgsql. A missing schema_migrations table alone isn't enough.
check_empty_database() {
  local counts
  counts="$(owner_psql -tA -F '|' -c "SELECT
    (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND n.nspname !~ '^pg_(toast_)?temp_'),
    (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')),
    (SELECT count(*) FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')),
    (SELECT count(*) FROM pg_namespace WHERE nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast', 'public')
      AND nspname !~ '^pg_(toast_)?temp_'),
    (SELECT count(*) FROM pg_extension WHERE extname <> 'plpgsql')")" || die "can't inspect $DB_NAME"
  [[ "$counts" == "0|0|0|0|0" ]] ||
    die "refusing to load the schema: $DB_NAME is not empty (relations|functions|types|schemas|extensions = $counts)"
}

# Generated env files, each read with validated_env.py's strict grammar and
# checked against its process profile and the mirror's own cluster.
# validate_db_settings LABEL PROFILE=FILE [PROFILE=FILE ...]; prints the target once.
validate_db_settings() {
  clean_env python3 -I "$LP_DIR/validated_env.py" --check "$@" || exit 1
}

# Polls a check; with a service name, also fails as soon as that service dies.
wait_for() {
  local what="$1" tries="$2" service="$3"; shift 3
  for ((i = 0; i < tries; i++)); do
    if [[ -n "$service" ]] && ! service_alive "$service"; then die "$what exited while starting (see $LOGS)"; fi
    "$@" >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "$what did not come up (see $LOGS)"
}

curl_local() { clean_env curl -fsS --max-time 10 --cacert "$STATE/certs/ca-bundle.pem" "$@"; }
