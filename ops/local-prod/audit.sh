#!/usr/bin/env bash
# One synthetic audit run of the local production copy at a time, each in a
# fresh short home (~/.cplp/<8 hex>) pinned to this checkout's SHA.
#
#   ops/local-prod/audit.sh start    # new home, run.json, up.sh (Clerk stub mode until M1.2)
#   ops/local-prod/audit.sh reset    # purge the verified home, new home, up.sh at the same SHA
#   ops/local-prod/audit.sh abort    # stop and purge the current run's home
#   ops/local-prod/audit.sh checkpoint|finish|verify   # not implemented (M1.4)
#
# start, reset and abort hold an exclusive lock on ~/.cplp/audit.lock for as
# long as they run. Run with DEV_LIFECYCLE_SESSION set (README).
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOCK_FILE="$CPLP_ROOT/audit.lock"
CURRENT="$CPLP_ROOT/current.json"
LOCK_FD=9

usage() { die "usage: audit.sh start|reset|abort (checkpoint, finish and verify arrive in M1.4)"; }

# flock(2) on fd 9, taken by a short-lived python3 on the inherited file
# description, so the lock stays held by this shell until it exits. Children
# get fd 9 closed, so no server started by up.sh can keep it.
try_lock() { python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null; }

holder_pid() { sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -1; }

# Anything still running for a mirror: its ports, or a process naming ~/.cplp.
mirror_activity() {
  local port holder
  for port in "$PG_PORT" "$REDIS_PORT" "$HTTPS_PORT" "$CADDY_ADMIN_PORT" "$STAFF_PORT" "$EMPLOYEE_PORT"; do
    holder="$(port_holder "$port")"
    [[ -z "$holder" ]] || echo "port $port: pid $holder"
  done
  ps -axww -o pid=,command= | grep -F -- "$CPLP_ROOT/" | grep -v -e "grep -F" -e "audit.sh" | awk '{print "process " $1}' || true
}

acquire_lock() {
  mkdir -p "$CPLP_ROOT"
  chmod 700 "$CPLP_ROOT"
  [[ ! -L "$LOCK_FILE" ]] || die "refusing $LOCK_FILE: it is a symlink"
  exec 9>>"$LOCK_FILE"
  if ! try_lock; then
    local pid activity
    pid="$(holder_pid)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then
      die "another audit.sh (pid $pid, $(sed -n 's/^command=//p' "$LOCK_FILE")) holds $LOCK_FILE; wait for it to finish"
    fi
    # The recorded holder is gone, yet the lock is held: something inherited
    # it. Break it only when no mirror is running.
    activity="$(mirror_activity)"
    [[ -z "$activity" ]] || die "the lock's holder (pid ${pid:-unknown}) is gone but a mirror is still running ($(echo "$activity" | tr '\n' ';')); stop it before retrying"
    warn "breaking a stale lock (holder pid ${pid:-unknown} is gone, no mirror is running)"
    exec 9>&-
    mv "$LOCK_FILE" "$LOCK_FILE.stale-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    exec 9>>"$LOCK_FILE"
    try_lock || die "could not take $LOCK_FILE after breaking the stale lock"
  fi
  printf 'pid=%s\ncommand=%s\nsince=%s\n' "$$" "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$LOCK_FILE"
}

# current.json names the run in progress: its id, home and SHA.
current_field() {
  python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$CURRENT" "$1"
}

# Records the dev-lifecycle baseline, status and machine profile in the home.
record_lifecycle() {
  local home="$1" stage="$2"
  command -v dev-lifecycle >/dev/null 2>&1 || { warn "dev-lifecycle is not installed; no lifecycle record"; return 0; }
  mkdir -p "$home/lifecycle"
  dev-lifecycle audit >"$home/lifecycle/$stage-baseline.txt" 2>&1 || true
  dev-lifecycle validate-profile >"$home/lifecycle/$stage-profile.txt" 2>&1 || true
  if [[ -n "${DEV_LIFECYCLE_SESSION:-}" ]]; then
    dev-lifecycle status --session "$DEV_LIFECYCLE_SESSION" ${DEV_LIFECYCLE_OWNER:+--owner "$DEV_LIFECYCLE_OWNER"} \
      >"$home/lifecycle/$stage-status.txt" 2>&1 || true
  fi
}

# Runs one of this directory's scripts against a home, without the lock fd.
run_for_home() {
  local home="$1" run_id="$2" script="$3"
  shift 3
  env LOCAL_PROD_HOME="$home" LOCAL_PROD_AUDIT_RUN="$run_id" LOCAL_PROD_CLERK_MODE=stub "$LP_DIR/$script" "$@" 9>&-
}

# A new home and run.json, then up.sh. A failed build's home is purged.
start_run() {
  local sha="$1" id home run_id
  [[ -z "$(git -C "$REPO_DIR" status --porcelain --untracked-files=no)" ]] ||
    die "the checkout has uncommitted changes; an audit runs at a committed SHA"
  [[ "$(git -C "$REPO_DIR" rev-parse HEAD)" == "$sha" ]] || die "the checkout is not at $sha"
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
  python3 -I - "$home/run.json" "$run_id" "$sha" "$home" <<'PY'
import json, sys
from datetime import datetime, timezone
path, run_id, sha, home = sys.argv[1:5]
with open(path, "x", encoding="utf-8") as handle:
    json.dump({"run_id": run_id, "sha": sha, "home": home, "started_at": datetime.now(timezone.utc).isoformat(timespec="seconds")}, handle, indent=2)
PY
  record_lifecycle "$home" start
  log "audit run $run_id: home $home at $sha"
  if ! run_for_home "$home" "$run_id" up.sh; then
    warn "up.sh failed for audit run $run_id; purging its home"
    run_for_home "$home" "$run_id" down.sh --purge || die "could not purge $home; it stays FAILED and is never reused"
    die "audit run $run_id did not start (see the up.sh output above)"
  fi
  python3 -I - "$CURRENT" "$run_id" "$home" "$sha" <<'PY'
import json, sys
path, run_id, home, sha = sys.argv[1:5]
with open(path, "w", encoding="utf-8") as handle:
    json.dump({"run_id": run_id, "home": home, "sha": sha}, handle, indent=2)
PY
  log "audit run $run_id is up. Reset: audit.sh reset   Stop: audit.sh abort"
}

# Stops the current run's own processes and purges its verified home.
purge_current() {
  local run_id home
  run_id="$(current_field run_id)" home="$(current_field home)"
  [[ "$home" == "$CPLP_ROOT"/* ]] || die "current.json names $home, which is not under $CPLP_ROOT"
  if [[ -d "$home" ]]; then
    run_for_home "$home" "$run_id" down.sh --purge || die "could not purge $home (audit run $run_id)"
  fi
  rm -f "$CURRENT"
  log "audit run $run_id stopped and its home purged"
}

[[ $# -eq 1 ]] || usage
case "$1" in
  start)
    acquire_lock start
    [[ ! -f "$CURRENT" ]] || die "audit run $(current_field run_id) is in progress; use audit.sh reset or audit.sh abort"
    start_run "$(git -C "$REPO_DIR" rev-parse HEAD)"
    ;;
  reset)
    acquire_lock reset
    [[ -f "$CURRENT" ]] || die "no audit run is in progress; use audit.sh start"
    sha="$(current_field sha)"
    [[ "$(git -C "$REPO_DIR" rev-parse HEAD)" == "$sha" ]] || die "reset keeps the SHA: check out $sha first (or abort and start)"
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
