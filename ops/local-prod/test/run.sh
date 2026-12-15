#!/usr/bin/env bash
# Tests for ops/local-prod's shell scripts. pg_ctl, psql, initdb, curl,
# dev-lifecycle, lsof and bundle are stubs (test/stubs) that log their calls;
# nothing here starts PostgreSQL, Redis, Caddy or Rails, or reaches a network.
# Each test runs in its own subshell with a temporary HOME. Fake background
# processes (a "postgres", a "caddy", a lock holder) never hold the test's
# output open and are killed when the test ends.
#
#   ops/local-prod/test/run.sh            # all tests
#   ops/local-prod/test/run.sh stage1     # tests whose name contains "stage1"
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LP_SRC="$(cd "$TEST_DIR/.." && pwd -P)"
REAL_PATH="$PATH"

# -- harness -----------------------------------------------------------------

fail() { printf 'assertion failed: %s\n' "$*" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "expected to find [$2] in [$1]"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "did not expect [$2] in [$1]"; }
assert_file() { [[ -e "$1" ]] || fail "expected $1 to exist"; }
assert_no_file() { [[ ! -e "$1" ]] || fail "expected $1 not to exist"; }

# Runs a command that must fail with a message containing the pattern.
expect_refusal() {
  local pattern="$1" out status
  shift
  out="$( ("$@") 2>&1)"
  status=$?
  ((status != 0)) || fail "expected a refusal ($pattern) from: $*; got success: $out"
  assert_contains "$out" "$pattern"
}

stub_log() { cat "$STUB_LOG" 2>/dev/null || true; }

# A fresh HOME, stub state and PATH; no database routing or mirror settings.
setup_env() {
  T="$1"
  export HOME="$T/home" STUB_DIR="$T/stub" STUB_LOG="$T/stub.log" PATH="$TEST_DIR/stubs:$REAL_PATH"
  mkdir -p "$HOME" "$STUB_DIR"
  : >"$STUB_LOG"
  local name
  for name in $(compgen -e); do
    case "$name" in
      *DATABASE_URL | PG* | LOCAL_PROD_* | DEV_LIFECYCLE_* | CI) unset "$name" ;;
    esac
  done
}

# Sources up.sh (which sources lib.sh) for a home, with the stubbed PG_BIN.
load_up() {
  export LOCAL_PROD_HOME="$1"
  # shellcheck disable=SC1091
  source "$LP_SRC/up.sh"
  set +e
  PG_BIN="$TEST_DIR/stubs"
}

# A built-looking home: dirs, secrets and generated env files (Clerk stub mode).
prepare_home() {
  CLERK_MODE=stub
  ensure_dirs
  ensure_secrets >/dev/null
  write_envs
}

# A data directory, postgresql.conf, postmaster.pid and a live process whose
# command line is postgres -D <data>, plus the answers stage 1 expects.
fake_cluster() {
  local data="$STATE/pg/data"
  mkdir -p "$data" "$STATE/pg/run"
  printf "port = %s\nunix_socket_directories = '%s'\n" "${1:-55432}" "$STATE/pg/run" >"$data/postgresql.conf"
  bash -c "exec -a 'postgres -D $data' sleep 600" </dev/null >/dev/null 2>&1 &
  local pid=$!
  echo "$pid" >>"$T/pids"
  printf '%s\n%s\n%s\n%s\n' "$pid" "$data" "$(date +%s)" "55432" >"$data/postmaster.pid"
  echo "$data|55432|$STATE/pg/run" >"$STUB_DIR/super.settings"
  echo "cornerstone_payroll|127.0.0.1|55432|cornerstone_owner|cornerstone_owner|$data" >"$STUB_DIR/owner.row"
  echo "0|0|0|0|0" >"$STUB_DIR/owner.empty"
}

write_run_json() {
  python3 -I - "$STATE/run.json" "$1" "$STATE" "${2:-$(git -C "$LP_SRC" rev-parse HEAD)}" <<'PY'
import json, sys
path, run_id, home, sha = sys.argv[1:5]
json.dump({"run_id": run_id, "home": home, "sha": sha, "started_at": "2026-12-16T00:00:00+00:00"}, open(path, "w"))
PY
}

# A throwaway repository holding this directory's real lib.sh, audit.sh and
# down.sh, and a fake up.sh that records how audit.sh called it.
fake_repo() {
  local repo="$T/repo" lp="$T/repo/ops/local-prod"
  mkdir -p "$lp"
  cp "$LP_SRC/lib.sh" "$LP_SRC/audit.sh" "$LP_SRC/down.sh" "$lp/"
  cat >"$lp/up.sh" <<'UP'
#!/usr/bin/env bash
source "$(dirname "$0")/lib.sh"
printf 'home=%s run=%s clerk=%s fd9=%s\n' "$LOCAL_PROD_HOME" "$LOCAL_PROD_AUDIT_RUN" "$LOCAL_PROD_CLERK_MODE" \
  "$([[ -e /dev/fd/9 ]] && echo open || echo closed)" >>"$FAKE_UP_LOG"
check_run_json
mkdir -p "$STATE/pg"
if [[ "${FAKE_UP_FAIL:-}" == 1 ]]; then date >"$STATE/FAILED"; exit 1; fi
UP
  chmod +x "$lp/up.sh" "$lp/audit.sh" "$lp/down.sh"
  git -C "$repo" init -q
  git -C "$repo" -c user.email=test@example.com -c user.name=test add -A
  git -C "$repo" -c user.email=test@example.com -c user.name=test commit -qm fixture
  export FAKE_UP_LOG="$T/up.log"
  AUDIT="$lp/audit.sh"
}

# Holds the audit lock from another process, recording pid=$2 in the file.
hold_lock() {
  local lock="$HOME/.cplp/audit.lock" recorded="$1"
  mkdir -p "$HOME/.cplp"
  bash -c 'exec 9>>"$1"; python3 -I -c "import fcntl; fcntl.flock(9, fcntl.LOCK_EX)"; printf "pid=%s\ncommand=start\n" "${2:-$$}" >"$1"; exec sleep 600' \
    _ "$lock" "$recorded" 9>&- </dev/null >/dev/null 2>&1 &
  echo $! >>"$T/pids"
  for _ in {1..50}; do grep -q '^pid=' "$lock" 2>/dev/null && return; sleep 0.1; done
  fail "the lock holder did not start"
}

# -- short homes and preflight ------------------------------------------------

test_socket_path_refuses_long_home_accepts_short() {
  load_up "$HOME/.cplp/abcdef01"
  check_socket_path
  load_up "$HOME/$(printf 'x%.0s' {1..90})"
  expect_refusal "bytes (limit 99)" check_socket_path
}

test_home_layout_under_cplp() {
  load_up "$HOME/.cplp/not-hex"
  expect_refusal "<8 lowercase hex>" check_home_layout
  load_up "$HOME/.cplp/abcdef01"
  check_home_layout
  load_up "$HOME/lp-home"
  AUDIT_RUN=run-1
  expect_refusal "an audit run's home is" check_home_layout
}

test_preflight_prints_target_and_accepts_the_mirror() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local out
  out="$(preflight_target 2>&1)" || fail "preflight refused: $out"
  assert_contains "$out" "target: database cornerstone_payroll on 127.0.0.1 port 55432"
  assert_not_contains "$out" "$LP_OWNER_PASSWORD"
}

test_preflight_refuses_planted_routing() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local planted
  for planted in DATABASE_URL=postgres://db.example.com/x QUEUE_DATABASE_URL=postgres://x/y PGSERVICE=prod PGHOSTADDR=10.0.0.5 PGHOST=db.example.com; do
    expect_refusal "refusing to run with ${planted%%=*} set" env "$planted" bash -c 'source "$1/up.sh"; PG_BIN="$2"; preflight_target' _ "$LP_SRC" "$TEST_DIR/stubs"
  done
  env PGHOST=127.0.0.1 bash -c 'source "$1/up.sh"; PG_BIN="$2"; preflight_target' _ "$LP_SRC" "$TEST_DIR/stubs" >/dev/null 2>&1 ||
    fail "a loopback PGHOST should be accepted"
}

test_preflight_refuses_wrong_port_and_database() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  PG_PORT=55433
  write_envs
  expect_refusal "targets port 55433, not 55432" preflight_target
  PG_PORT=55432 DB_NAME=postgres
  write_envs
  expect_refusal "targets database postgres" preflight_target
}

test_preflight_refuses_a_busy_port() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  echo 4242 >"$STUB_DIR/port.55432"
  expect_refusal "port 55432 (postgres) is in use by pid 4242" preflight_target
  rm "$STUB_DIR/port.55432"
  echo 4343 >"$STUB_DIR/port.2099"
  expect_refusal "port 2099 (caddy) is in use by pid 4343" preflight_target
}

# -- cluster identity -----------------------------------------------------------

test_stage1_accepts_its_own_cluster() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  verify_cluster_stage1 || fail "stage 1 refused its own cluster"
  AUDIT_RUN=run-1
  write_run_json run-1
  verify_cluster_stage1 || fail "stage 1 refused its own cluster in audit mode"
}

# Stage 1 runs before bootstrap DDL; a refusal means no CREATE ROLE/DATABASE.
stage1_then_ddl() { verify_cluster_stage1 && bootstrap_cluster; }

assert_no_ddl() {
  local log
  log="$(stub_log)"
  assert_not_contains "$log" "CREATE ROLE"
  assert_not_contains "$log" "CREATE DATABASE"
  assert_not_contains "$log" "GRANT"
}

test_stage1_refuses_missing_and_mismatched_run_json() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  AUDIT_RUN=run-1
  expect_refusal "run.json is missing" stage1_then_ddl
  write_run_json run-2
  expect_refusal "does not name this run" stage1_then_ddl
  write_run_json run-1 0000000000000000000000000000000000000000
  expect_refusal "does not name this run" stage1_then_ddl
  assert_no_ddl
}

test_stage1_refuses_a_data_directory_through_a_symlink() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  mkdir -p "$T/elsewhere/data"
  rm -rf "$STATE/pg"
  ln -s "$T/elsewhere" "$STATE/pg"
  expect_refusal "not the canonical data directory" stage1_then_ddl
  assert_no_ddl
}

test_stage1_refuses_a_postmaster_pid_for_another_directory() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  local pid
  pid="$(head -1 "$STATE/pg/data/postmaster.pid")"
  printf '%s\n%s\n0\n55432\n' "$pid" "/opt/other/pg/data" >"$STATE/pg/data/postmaster.pid"
  expect_refusal "postmaster.pid names another data directory" stage1_then_ddl
  printf '%s\n%s\n0\n55432\n' "$$" "$STATE/pg/data" >"$STATE/pg/data/postmaster.pid"
  expect_refusal "is not postgres -D" stage1_then_ddl
  assert_no_ddl
}

test_stage1_refuses_another_port() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster 55433
  expect_refusal "does not set port = 55432" stage1_then_ddl
  fake_cluster
  sed -i.bak '4s/.*/5432/' "$STATE/pg/data/postmaster.pid"
  expect_refusal "postmaster.pid says port 5432" stage1_then_ddl
  fake_cluster
  echo "$STATE/pg/data|5432|$STATE/pg/run" >"$STUB_DIR/super.settings"
  expect_refusal "is another cluster" stage1_then_ddl
  assert_no_ddl
}

# Stage 2 and the emptiness check run before db:schema:load.
stage2_then_schema_load() { verify_cluster_stage2 && check_empty_database && rails_maint db:schema:load; }

test_stage2_refuses_another_database_owner_or_a_non_empty_database() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  local data="$STATE/pg/data"
  echo "postgres|127.0.0.1|55432|cornerstone_owner|postgres|$data" >"$STUB_DIR/owner.row"
  expect_refusal "is not this mirror's cornerstone_payroll" stage2_then_schema_load
  echo "cornerstone_payroll|127.0.0.1|55432|cornerstone_owner|someone_else|$data" >"$STUB_DIR/owner.row"
  expect_refusal "is not this mirror's cornerstone_payroll" stage2_then_schema_load
  echo "cornerstone_payroll|127.0.0.1|55432|cornerstone_owner|cornerstone_owner|/other/data" >"$STUB_DIR/owner.row"
  expect_refusal "is not this mirror's cornerstone_payroll" stage2_then_schema_load
  echo "cornerstone_payroll|127.0.0.1|55432|cornerstone_owner|cornerstone_owner|$data" >"$STUB_DIR/owner.row"
  echo "1|0|0|0|0" >"$STUB_DIR/owner.empty"
  expect_refusal "is not empty" stage2_then_schema_load
  assert_not_contains "$(stub_log)" "bundle"
  echo "0|0|0|0|0" >"$STUB_DIR/owner.empty"
  stage2_then_schema_load || fail "stage 2 refused its own empty database"
  assert_contains "$(stub_log)" "bundle exec rails db:schema:load"
}

# -- fresh builds, Clerk stub mode, audit overrides ------------------------------

test_failed_fresh_build_marks_the_home_and_is_never_reused() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  begin_build
  assert_file "$STATE/building"
  (trap on_exit EXIT; exit 3) 2>/dev/null
  assert_file "$STATE/FAILED"
  assert_no_file "$STATE/building"
  expect_refusal "its fresh build failed" check_home_state
}

test_a_built_home_is_not_fresh() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  touch "$STATE/seeded"
  begin_build
  [[ "$FRESH" == false ]] || fail "a seeded home was treated as fresh"
  assert_no_file "$STATE/building"
}

test_clerk_stub_records_zero_requests_and_keeps_its_user() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  configure_clerk >/dev/null
  python3 -I - "$STATE/clerk-stub.json" "$STATE/clerk.json" <<'PY' || fail "unexpected Clerk stub record"
import json, sys
record, clerk = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert record["mode"] == "stub" and record["clerk_requests"] == [], record
assert clerk["staff_user_id"].startswith("user_stub") and clerk["mode"] == "stub", clerk
PY
  local first
  first="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["staff_user_id"])' "$STATE/clerk.json")"
  configure_clerk >/dev/null
  assert_contains "$(cat "$STATE/clerk.json")" "$first"
  assert_contains "$(cat "$ENVS/common.env")" "CLERK_ISSUER='https://local-prod-stub.clerk.accounts.dev'"
}

test_clerk_stub_refuses_and_records_any_connection() {
  local out
  out="$(python3 -I - "$LP_SRC/clerk_stub.py" <<'PY'
import runpy, socket, sys
stub = runpy.run_path(sys.argv[1], run_name="clerk_stub")
try:
    socket.create_connection(("api.clerk.com", 443))
except OSError as error:
    print("refused:", error)
print("recorded:", len(stub["ATTEMPTS"]))
PY
)"
  assert_contains "$out" "refused: Clerk stub mode"
  assert_contains "$out" "recorded: 1"
}

test_a_home_keeps_its_clerk_mode() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  begin_build
  CLERK_MODE=""
  expect_refusal "built with Clerk mode stub, not real" check_home_state
}

test_audit_mode_refuses_path_overrides() {
  expect_refusal "LOCAL_PROD_CLERK_ENV is refused in audit mode" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" LOCAL_PROD_CLERK_ENV=/tmp/other.env bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC"
  expect_refusal "LOCAL_PROD_PG_BIN is refused in audit mode" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" LOCAL_PROD_PG_BIN=/tmp/bin bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC"
  expect_refusal "LOCAL_PROD_CLERK_MODE must be stub or unset" env LOCAL_PROD_CLERK_MODE=live bash -c 'source "$1/lib.sh"; check_clerk_mode' _ "$LP_SRC"
}

# -- lifecycle and listeners ---------------------------------------------------

test_claim_uses_the_sessions_owner_and_a_refusal_stops_the_run() {
  load_up "$HOME/.cplp/abcdef01"
  export DEV_LIFECYCLE_SESSION=session-1
  claim 111 "local-prod caddy :8443"
  assert_contains "$(stub_log)" "dev-lifecycle claim --session session-1 --reason local-prod caddy :8443 process 111"
  assert_not_contains "$(stub_log)" "--owner"
  export DEV_LIFECYCLE_OWNER=agent-7
  claim 112 "local-prod staff"
  assert_contains "$(stub_log)" "--owner agent-7"
  echo 1 >"$STUB_DIR/dev-lifecycle.exit"
  claim 113 "local-prod postgres :55432" || fail "a refused postgres claim should not stop the run"
  claim 114 "local-prod redis :56379" || fail "a refused redis claim should not stop the run"
  expect_refusal "dev-lifecycle did not claim pid 115" claim 115 "local-prod caddy :8443"
}

fake_caddy() {
  mkdir -p "$RUN"
  bash -c "exec -a 'caddy run --config $STATE/Caddyfile' sleep 600" </dev/null >/dev/null 2>&1 &
  echo $! >>"$T/pids"
  echo $! >"$RUN/caddy.pid"
}

test_caddy_listeners_are_loopback_only() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_caddy
  printf '127.0.0.1:8443\n[::1]:8443\n127.0.0.1:2099\n' >"$STUB_DIR/caddy.tcp"
  printf '127.0.0.1:8443\n[::1]:8443\n' >"$STUB_DIR/caddy.udp"
  check_caddy_listeners >/dev/null || fail "loopback listeners refused"
  assert_contains "$(cat "$STATE/caddy-listeners")" "http3=on"
  rm "$STUB_DIR/caddy.udp"
  check_caddy_listeners >/dev/null
  assert_contains "$(cat "$STATE/caddy-listeners")" "http3=off"
  printf '0.0.0.0:8443\n127.0.0.1:2099\n' >"$STUB_DIR/caddy.tcp"
  expect_refusal "caddy listens on 0.0.0.0:8443 (TCP)" check_caddy_listeners
  printf '127.0.0.1:8443\n127.0.0.1:2099\n' >"$STUB_DIR/caddy.tcp"
  printf '100.94.1.2:8443\n' >"$STUB_DIR/caddy.udp"
  expect_refusal "caddy listens on 100.94.1.2:8443 (UDP)" check_caddy_listeners
}

# -- audit.sh ------------------------------------------------------------------

test_audit_start_reset_abort() {
  fake_repo
  "$AUDIT" start >/dev/null 2>&1 || fail "start failed: $("$AUDIT" start 2>&1)"
  local current="$HOME/.cplp/current.json" home sha run_id
  assert_file "$current"
  home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$current")"
  run_id="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["run_id"])' "$current")"
  sha="$(git -C "$T/repo" rev-parse HEAD)"
  [[ "$(basename "$home")" =~ ^[0-9a-f]{8}$ && "$(dirname "$home")" == "$HOME/.cplp" ]] || fail "unexpected home $home"
  assert_contains "$(cat "$home/run.json")" "\"sha\": \"$sha\""
  assert_contains "$(cat "$FAKE_UP_LOG")" "home=$home run=$run_id clerk=stub fd9=closed"
  expect_refusal "is in progress" "$AUDIT" start

  "$AUDIT" reset >/dev/null 2>&1 || fail "reset failed"
  assert_no_file "$home"
  local new_home
  new_home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$current")"
  [[ "$new_home" != "$home" ]] || fail "reset reused the home"
  assert_contains "$(cat "$new_home/run.json")" "\"sha\": \"$sha\""

  "$AUDIT" abort >/dev/null 2>&1 || fail "abort failed"
  assert_no_file "$new_home"
  assert_no_file "$current"
  local verb
  for verb in checkpoint finish verify; do expect_refusal "not implemented (M1.4)" "$AUDIT" "$verb"; done
}

test_audit_start_purges_a_failed_build() {
  fake_repo
  export FAKE_UP_FAIL=1
  expect_refusal "did not start" "$AUDIT" start
  assert_no_file "$HOME/.cplp/current.json"
  [[ -z "$(find "$HOME/.cplp" -mindepth 1 -maxdepth 1 -type d)" ]] || fail "the failed home was not purged: $(ls "$HOME/.cplp")"
}

test_audit_two_starts_one_refuses() {
  fake_repo
  hold_lock ""
  expect_refusal "holds $HOME/.cplp/audit.lock" "$AUDIT" start
  assert_no_file "$HOME/.cplp/current.json"
}

test_audit_breaks_a_stale_lock_only_when_no_mirror_runs() {
  fake_repo
  # The recorded holder (pid 999999) is gone, but an inheritor still holds it.
  hold_lock 999999
  echo 4242 >"$STUB_DIR/port.55432"
  expect_refusal "a mirror is still running" "$AUDIT" start
  rm "$STUB_DIR/port.55432"
  "$AUDIT" start >/dev/null 2>&1 || fail "stale-lock recovery failed: $("$AUDIT" start 2>&1)"
  assert_file "$HOME/.cplp/current.json"
  compgen -G "$HOME/.cplp/audit.lock.stale-*" >/dev/null || fail "the stale lock was not moved aside"
}

test_audit_refuses_an_uncommitted_checkout() {
  fake_repo
  echo "# change" >>"$T/repo/ops/local-prod/down.sh"
  expect_refusal "uncommitted changes" "$AUDIT" start
}

# -- runner --------------------------------------------------------------------

passed=0 failed=0
for test_name in $(compgen -A function test_ | sort); do
  [[ -z "${1:-}" || "$test_name" == *"$1"* ]] || continue
  # Short paths: a temporary HOME under macOS's long TMPDIR would fail the
  # PostgreSQL socket-length check every test relies on.
  T="$(mktemp -d /tmp/lpt.XXXXXX)"
  T="$(cd "$T" && pwd -P)"
  if output="$( (setup_env "$T" && "$test_name") 2>&1)"; then
    passed=$((passed + 1))
    printf 'ok    %s\n' "$test_name"
  else
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$test_name"
    printf '%s\n' "$output" | tail -15 | sed 's/^/      /'
  fi
  if [[ -f "$T/pids" ]]; then
    while read -r pid; do kill "$pid" 2>/dev/null || true; done <"$T/pids"
  fi
  rm -rf "$T"
done
printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
