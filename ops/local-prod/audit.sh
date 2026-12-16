#!/usr/bin/env bash
# One synthetic audit run of the local production copy at a time, each in a
# fresh short home (~/.cplp/<8 hex>) pinned to this checkout's SHA.
#
#   ops/local-prod/audit.sh start    # new home, run.json, up.sh (reconciles Clerk; LOCAL_PROD_CLERK_MODE=stub for none)
#   ops/local-prod/audit.sh reset    # purge the verified home, new home, up.sh at the same SHA
#   ops/local-prod/audit.sh abort    # stop and purge the current run's home
#   ops/local-prod/audit.sh checkpoint|finish|verify   # not implemented (M1.4)
#
# start, reset and abort hold an exclusive lock on ~/.cplp/audit.lock for as
# long as they run. Run with DEV_LIFECYCLE_SESSION set (README).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOCK_FILE="$CPLP_ROOT/audit.lock"
CURRENT="$CPLP_ROOT/current.json"

usage() { die "usage: audit.sh start|reset|abort (checkpoint, finish and verify arrive in M1.4)"; }

# flock(2) on fd 9, taken by a short-lived python3 on the inherited file
# description, so the lock stays held by this shell until it exits. Children
# get fd 9 closed, so no server started by up.sh can keep it. The lock file is
# never replaced or deleted: every audit.sh locks the same inode.
try_lock() { python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null; }

holder_pid() { sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -1; }

# Anything still running for a mirror: its ports, or a process naming ~/.cplp.
mirror_activity() {
  local port holder
  for port in "$PG_PORT" "$REDIS_PORT" "$HTTPS_PORT" "$CADDY_ADMIN_PORT" "$STAFF_PORT" "$EMPLOYEE_PORT"; do
    holder="$(port_holder "$port")"
    [[ -z "$holder" ]] || echo "port $port: pid $holder"
  done
  holder="$(udp_port_holder "$HTTPS_PORT")"
  [[ -z "$holder" ]] || echo "udp port $HTTPS_PORT: pid $holder"
  ps -axww -o pid=,command= | grep -F -- "$CPLP_ROOT/" | grep -v -e "grep -F" -e "audit.sh" | awk '{print "process " $1}' || true
}

# Takes the lock or refuses. A lock someone holds is never broken: if its
# record doesn't name a live audit.sh (it may not have written it yet), the
# owner is ambiguous and this refuses too. A record left by an audit.sh that
# died (its pid is gone, and nobody holds the lock) is stale; start takes it
# over only when no mirror is running.
acquire_lock() {
  [[ ! -L "$CPLP_ROOT" ]] || die "refusing $CPLP_ROOT: it is a symlink"
  mkdir -p "$CPLP_ROOT"
  chmod 700 "$CPLP_ROOT"
  [[ ! -L "$LOCK_FILE" ]] || die "refusing $LOCK_FILE: it is a symlink"
  exec 9>>"$LOCK_FILE"
  local pid
  if ! try_lock; then
    pid="$(holder_pid)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      die "another audit.sh (pid $pid, $(sed -n 's/^command=//p' "$LOCK_FILE")) holds $LOCK_FILE; wait for it to finish"
    fi
    die "$LOCK_FILE is held by a process its record (pid ${pid:-not written yet}) does not confirm; refusing rather than breaking it (lsof $LOCK_FILE shows the holder)"
  fi
  pid="$(holder_pid)"
  if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
    if [[ "$1" == start ]]; then
      local activity
      activity="$(mirror_activity)"
      [[ -z "$activity" ]] || die "a stale lock (pid $pid is gone) and a mirror is still running ($(echo "$activity" | tr '\n' ';')); stop it before starting"
    fi
    warn "taking over a stale lock (pid $pid is gone)"
  fi
  printf 'pid=%s\ncommand=%s\nsince=%s\n' "$$" "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$LOCK_FILE"
  # A clean exit clears the record (same inode), so only a crash leaves a stale one.
  trap ': >"$LOCK_FILE"' EXIT
}

# current.json names the run in progress: its id, home, SHA and status
# (starting while up.sh runs, then up). Written before up.sh starts anything.
current_field() {
  python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$CURRENT" "$1"
}

write_current() {
  python3 -I - "$CURRENT" "$@" "${CLERK_MODE:-real}" <<'PY'
import json, os, sys
path, run_id, home, sha, status, clerk_mode = sys.argv[1:7]
with open(path + ".tmp", "w", encoding="utf-8") as handle:
    json.dump({"run_id": run_id, "home": home, "sha": sha, "status": status, "clerk_mode": clerk_mode}, handle, indent=2)
os.replace(path + ".tmp", path)
PY
}

# Records the dev-lifecycle baseline, status and machine profile in the home.
record_lifecycle() {
  local home="$1" stage="$2"
  mkdir -p "$home/lifecycle"
  dev-lifecycle audit >"$home/lifecycle/$stage-baseline.txt" 2>&1 9>&- || true
  dev-lifecycle validate-profile >"$home/lifecycle/$stage-profile.txt" 2>&1 9>&- || true
  dev-lifecycle status --session "$DEV_LIFECYCLE_SESSION" ${DEV_LIFECYCLE_OWNER:+--owner "$DEV_LIFECYCLE_OWNER"} \
    >"$home/lifecycle/$stage-status.txt" 2>&1 9>&- || true
}

# Runs one of this directory's scripts against a home, without the lock fd.
# If audit.sh is told to stop (TERM, INT, HUP), the script is stopped first
# and waited for, so nothing keeps starting after audit.sh exits;
# current.json still names the run for abort.
run_for_home() {
  local home="$1" run_id="$2" script="$3" status=0
  shift 3
  RUN_CHILD=""
  trap '[[ -z "$RUN_CHILD" ]] || { kill -TERM "$RUN_CHILD" 2>/dev/null; wait "$RUN_CHILD" 2>/dev/null; }; exit 143' TERM INT HUP
  env LOCAL_PROD_HOME="$home" LOCAL_PROD_AUDIT_RUN="$run_id" LOCAL_PROD_CLERK_MODE="$CLERK_MODE" "$LP_DIR/$script" "$@" 9>&- &
  RUN_CHILD=$!
  wait "$RUN_CHILD" || status=$?
  RUN_CHILD=""
  trap - TERM INT HUP
  return "$status"
}

# Everything start and reset need, checked before anything is stopped or created.
preflight_run() {
  local sha="$1" name
  [[ -n "${DEV_LIFECYCLE_SESSION:-}" ]] || die "audit runs need DEV_LIFECYCLE_SESSION (every process they start is claimed)"
  command -v dev-lifecycle >/dev/null 2>&1 || die "audit runs need the dev-lifecycle command"
  for name in LOCAL_PROD_HOME LOCAL_PROD_AUDIT_RUN LOCAL_PROD_CLERK_ENV LOCAL_PROD_PG_BIN LOCAL_PROD_RUBY_BIN; do
    [[ -z "${!name:-}" ]] || die "$name is refused for audit runs (audit.sh chooses the home and paths)"
  done
  [[ -z "$CLERK_MODE" || "$CLERK_MODE" == stub ]] || die "LOCAL_PROD_CLERK_MODE must be stub or unset"
  # Before anything is purged: up.sh would refuse this after reset had deleted the run.
  [[ "${LOCAL_PROD_REQUIRE_MFA:-true}" == true ]] || die "audit runs enforce MFA; LOCAL_PROD_REQUIRE_MFA=false is refused"
  refuse_inherited_routing
  [[ -z "$(git -C "$REPO_DIR" status --porcelain --untracked-files=no)" ]] ||
    die "the checkout has uncommitted changes; an audit runs at a committed SHA"
  [[ "$(git -C "$REPO_DIR" rev-parse HEAD)" == "$sha" ]] || die "the checkout is not at $sha"
}

# A new home and run.json, current.json (starting), then up.sh. A failed
# build's home is purged.
start_run() {
  local sha="$1" id home run_id
  for _ in 1 2 3; do
    id="$(openssl rand -hex 4)"
    [[ -e "$CPLP_ROOT/$id" ]] || break
  done
  home="$CPLP_ROOT/$id"
  [[ ! -e "$home" ]] || die "could not choose a free home under $CPLP_ROOT"
  run_id="$(date -u +%Y%m%dT%H%M%SZ)-$id"
  (STATE="$home" && check_socket_path) || exit 1
  umask 077
  mkdir "$home"
  echo "Cornerstone Payroll local production copy (ops/local-prod)" >"$home/$STATE_MARKER"
  python3 -I - "$home/run.json" "$run_id" "$sha" "$home" "${CLERK_MODE:-real}" <<'PY'
import json, sys
from datetime import datetime, timezone
path, run_id, sha, home, clerk_mode = sys.argv[1:6]
with open(path, "x", encoding="utf-8") as handle:
    json.dump({"run_id": run_id, "sha": sha, "home": home, "clerk_mode": clerk_mode,
               "started_at": datetime.now(timezone.utc).isoformat(timespec="seconds")}, handle, indent=2)
PY
  write_current "$run_id" "$home" "$sha" starting
  record_lifecycle "$home" start
  log "audit run $run_id: home $home at $sha"
  if ! run_for_home "$home" "$run_id" up.sh; then
    warn "up.sh failed for audit run $run_id; purging its home"
    purge_current
    die "audit run $run_id did not start (see the up.sh output above)"
  fi
  write_current "$run_id" "$home" "$sha" up
  log "audit run $run_id is up. Reset: audit.sh reset   Stop: audit.sh abort"
}

# Stops the current run's own processes and purges its home, only once the
# home is the verified ~/.cplp/<8 hex> that its run.json says it is.
purge_current() {
  local run_id home
  run_id="$(current_field run_id)" home="$(current_field home)"
  [[ "$run_id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ && "$(basename "$home")" == "${run_id##*-}" ]] ||
    die "current.json names run $run_id and home $home, which don't match; refusing to touch either"
  if [[ -e "$home" || -L "$home" ]]; then
    require_audit_home "$home" "$run_id"
    run_for_home "$home" "$run_id" down.sh --purge || die "could not purge $home (audit run $run_id)"
  fi
  rm -f "$CURRENT"
  log "audit run $run_id stopped and its home purged"
}

[[ $# -eq 1 ]] || usage
case "$1" in
  start)
    acquire_lock start
    [[ ! -f "$CURRENT" ]] || die "audit run $(current_field run_id) is in progress ($(current_field status)); use audit.sh reset or audit.sh abort"
    sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
    preflight_run "$sha"
    [[ -z "$(mirror_activity)" ]] || die "a mirror is already running ($(mirror_activity | tr '\n' ';')); stop it first"
    start_run "$sha"
    ;;
  reset)
    acquire_lock reset
    [[ -f "$CURRENT" ]] || die "no audit run is in progress; use audit.sh start"
    sha="$(current_field sha)"
    # A reset keeps the run's Clerk mode (real reconciles Clerk to the manifest).
    recorded="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("clerk_mode", "stub"))' "$CURRENT")"
    [[ "$recorded" == "${CLERK_MODE:-real}" ]] || die "audit run $(current_field run_id) uses Clerk mode $recorded; reset it with the same LOCAL_PROD_CLERK_MODE"
    preflight_run "$sha"
    purge_current
    start_run "$sha"
    ;;
  abort)
    acquire_lock abort
    [[ -f "$CURRENT" ]] || { log "no audit run is in progress"; exit 0; }
    purge_current
    ;;
  checkpoint | finish | verify) die "audit.sh $1 is not implemented (M1.4)" ;;
  *) usage ;;
esac
