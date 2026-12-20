#!/usr/bin/env bash
# Tests for ops/local-prod's shell scripts. pg_ctl, psql, initdb, curl,
# dev-lifecycle, lsof, bundle and security are stubs (test/stubs) that log their calls;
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
  mkdir -p "$HOME" "$STUB_DIR" "$T/bin"
  : >"$STUB_LOG"
  # validated_env.py runs Rails processes with a fixed PATH and HOME; this
  # test's Ruby bin directory holds a bundle stub that knows the test's files.
  printf '#!/usr/bin/env bash\nSTUB_DIR=%q STUB_LOG=%q STUB_LP_DIR=%q exec %q "$@"\n' \
    "$STUB_DIR" "$STUB_LOG" "$LP_SRC" "$TEST_DIR/stubs/bundle" >"$T/bin/bundle"
  chmod +x "$T/bin/bundle"
  local name
  for name in $(compgen -e); do
    case "$name" in
      *DATABASE_URL | PG* | LOCAL_PROD_* | DEV_LIFECYCLE_* | CI) unset "$name" ;;
    esac
  done
  export LOCAL_PROD_RUBY_BIN="$T/bin"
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
  echo stub >"$STATE/clerk-mode"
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
printf 'home=%s run=%s clerk=%s fd9=%s current=%s\n' "$LOCAL_PROD_HOME" "$LOCAL_PROD_AUDIT_RUN" "$LOCAL_PROD_CLERK_MODE" \
  "$([[ -e /dev/fd/9 ]] && echo open || echo closed)" "$(grep -o '"status": "[a-z]*"' "$CPLP_ROOT/current.json")" >>"$FAKE_UP_LOG"
check_run_json
if [[ -n "${FAKE_UP_SLEEP:-}" ]]; then
  echo $$ >"$FAKE_UP_LOG.pid"
  sleep "$FAKE_UP_SLEEP" &
  trap 'kill $! 2>/dev/null; exit 143' TERM
  wait $!
fi
mkdir -p "$STATE/pg"
if [[ "${FAKE_UP_FAIL:-}" == 1 ]]; then date >"$STATE/FAILED"; exit 1; fi
UP
  chmod +x "$lp/up.sh" "$lp/audit.sh" "$lp/down.sh"
  git -C "$repo" init -q
  git -C "$repo" -c user.email=test@example.com -c user.name=test add -A
  git -C "$repo" -c user.email=test@example.com -c user.name=test commit -qm fixture
  export FAKE_UP_LOG="$T/up.log" DEV_LIFECYCLE_SESSION=test-session LOCAL_PROD_CLERK_MODE=stub
  # audit.sh refuses path overrides; its fake up.sh runs no Rails.
  unset LOCAL_PROD_RUBY_BIN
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
  expect_refusal "targets database path /postgres" preflight_target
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
  expect_refusal "no run.json" stage1_then_ddl
  write_run_json run-2
  expect_refusal "does not name run run-1" stage1_then_ddl
  assert_no_ddl
  # up.sh also requires run.json's SHA to be this checkout's.
  write_run_json run-1 0000000000000000000000000000000000000000
  expect_refusal "does not name this run, home and SHA" check_run_json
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

# install_guards: stage 1 and stage 2 before the rake task; any wrong target
# means no Rails call and no DDL (the live-cluster version, with a statement
# log and a database checksum, is test/wrong_target.sh).
assert_no_guard_install() {
  local log
  log="$(stub_log)"
  assert_not_contains "$log" "local_prod:synthetic:install_guards"
  assert_not_contains "$log" "CREATE"
  assert_not_contains "$log" "ALTER"
  assert_not_contains "$log" "TRIGGER"
}

test_install_guards_refuses_every_wrong_target_before_any_ddl() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local data="$STATE/pg/data"
  fake_cluster 55433
  expect_refusal "does not set port = 55432" install_guards
  assert_no_guard_install
  fake_cluster
  echo "cornerstone_decoy|127.0.0.1|55432|cornerstone_owner|cornerstone_owner|$data" >"$STUB_DIR/owner.row"
  expect_refusal "is not this mirror's cornerstone_payroll" install_guards
  assert_no_guard_install
  echo "cornerstone_payroll|127.0.0.1|55432|cornerstone_owner|cornerstone_owner|$data" >"$STUB_DIR/owner.row"
  mv "$STATE/$STATE_MARKER" "$T/marker"
  expect_refusal "has no $STATE_MARKER marker" install_guards
  assert_no_guard_install
  mv "$T/marker" "$STATE/$STATE_MARKER"
  AUDIT_RUN=run-1
  write_run_json run-2
  expect_refusal "does not name run run-1" install_guards
  assert_no_guard_install
  AUDIT_RUN=""
  cp "$ENVS/maint.env" "$T/maint.env"
  sed "s/^DEPLOYMENT_ENV='local'/DEPLOYMENT_ENV='staging'/" "$T/maint.env" >"$ENVS/maint.env"
  expect_refusal "installing the demo-shape guards failed" install_guards
  assert_contains "$(cat "$LOGS/install_guards.log")" "DEPLOYMENT_ENV=staging"
  assert_no_guard_install
  cp "$T/maint.env" "$ENVS/maint.env"
  install_guards >/dev/null || fail "install_guards refused its own cluster"
  assert_contains "$(stub_log)" "bundle exec rails local_prod:synthetic:install_guards"
}

# -- maint.sh and smoke.sh: the settings Rails gets are the mirror's ------------

run_maint() { env LOCAL_PROD_HOME="$STATE" LOCAL_PROD_PG_BIN="$TEST_DIR/stubs" "$LP_SRC/maint.sh" "$@"; }

test_maint_runs_rails_only_with_validated_settings() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  local out
  out="$(run_maint rls:status 2>&1)" || fail "maint.sh refused its own mirror: $out"
  assert_contains "$out" "target: database cornerstone_payroll on 127.0.0.1 port 55432 (maint.env: rls:status)"
  assert_contains "$(stub_log)" "bundle exec rails rls:status"
  assert_no_file "$(ls "$ENVS"/.maint.* 2>/dev/null | head -1)"
}

test_maint_refuses_a_mismatched_maint_env_before_rails() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  # Identity would pass (the server on 55432 is ours), but Rails would use 55433.
  sed -i.bak "s/^DATABASE_URL='\(.*\):55432\//DATABASE_URL='\1:55433\//" "$ENVS/maint.env"
  expect_refusal "targets port 55433, not 55432" run_maint rls:status
  cp "$ENVS/maint.env.bak" "$ENVS/maint.env"
  sed -i.bak "s/^RLS_DATABASE_URL='\(.*\)\/cornerstone_payroll'/RLS_DATABASE_URL='\1\/postgres'/" "$ENVS/maint.env"
  expect_refusal "targets database path /postgres, not /cornerstone_payroll" run_maint rls:status
  cp "$ENVS/maint.env.bak" "$ENVS/maint.env"
  echo "PGHOST='db.example.com'" >>"$ENVS/maint.env"
  expect_refusal "sets PGHOST, a database setting local-prod doesn't generate" run_maint rls:status
  assert_not_contains "$(stub_log)" "bundle exec"
}

test_maint_runs_only_listed_tasks_without_arguments() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  expect_refusal "usage: maint.sh <task>" run_maint rls:status RAILS_ENV=test
  expect_refusal "usage: maint.sh <task>" run_maint runner -e test 'puts 1'
  expect_refusal "maint.sh runs only these tasks" run_maint RAILS_ENV=test
  expect_refusal "maint.sh runs only these tasks" run_maint runner
  expect_refusal "maint.sh runs only these tasks" run_maint --environment=test
  assert_not_contains "$(stub_log)" "bundle exec"
  # A schema load only into an empty database.
  echo "3|0|0|0|0" >"$STUB_DIR/owner.empty"
  expect_refusal "is not empty" run_maint db:schema:load
  assert_not_contains "$(stub_log)" "bundle exec"
}

test_commands_cannot_retarget_rails_after_the_probe() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  expect_refusal "the command sets RAILS_ENV" with_env maint "$ENVS/maint.env" bundle exec rails rls:status RAILS_ENV=test
  expect_refusal "the command sets DATABASE_URL" with_env maint "$ENVS/maint.env" bundle exec rails rls:status "DATABASE_URL=postgres://x@db.example.com/x"
  expect_refusal "passes -e to Rails" with_env maint "$ENVS/maint.env" bundle exec rails runner -e test 'puts 1'
  expect_refusal "passes -etest to Rails" with_env maint "$ENVS/maint.env" bundle exec rails runner -etest 'puts 1'
  expect_refusal "passes --environment to Rails" with_env maint "$ENVS/maint.env" bundle exec rails runner --environment=test 'puts 1'
  expect_refusal "the command sets RAILS_ENV" with_env maint "$ENVS/maint.env" env RAILS_ENV=test bundle exec rails rls:status
  assert_not_contains "$(stub_log)" "bundle exec"
  # What up.sh itself passes is allowed.
  with_env maint "$ENVS/maint.env" bundle exec rails rls:enforce BATCH_PAUSE=0 >/dev/null || fail "BATCH_PAUSE=0 refused"
  with_env maint "$ENVS/maint.env" env LP_CLERK_JSON="$STATE/clerk.json" LP_TENANT_ORIGIN_SUFFIX=.cornerstone.localhost:8443 \
    bundle exec rails local_prod:synthetic:bootstrap >/dev/null || fail "bootstrap's settings refused"
  assert_contains "$(stub_log)" "bundle exec rails rls:enforce BATCH_PAUSE=0 db=127.0.0.1:55432/cornerstone_payroll"
}

test_a_slow_probe_never_launches_after_startup_reports_failure() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo 5 >"$STUB_DIR/probe.delay"
  LAUNCH_WAIT=2
  local started=$SECONDS
  expect_refusal "staff did not start within 2s" start_rails staff 3110 bundle exec puma -C config/puma.rb
  ((SECONDS - started < 5)) || fail "start_rails waited for the slow probe"
  # The launcher and its probe were stopped before the failure was reported.
  [[ -z "$(ps -axo pid=,command= | grep -F "$LP_SRC/rails_probe.rb" | grep -v grep)" ]] || fail "the probe kept running"
  # Well past the probe's delay: nothing was launched after the failure.
  sleep 6
  assert_not_contains "$(stub_log)" "bundle exec puma"
  assert_no_file "$RUN/staff.pid"
}

# -- forced termination: nothing orphaned, nothing launched --------------------

# Starts start_rails for staff in a background shell with a slow probe, and
# waits for the probe to run. Sets SHELL_PID, PROBE_PID and LAUNCHER_PID.
launch_with_slow_probe() {
  echo 8 >"$STUB_DIR/probe.delay"
  bash -c 'source "$1/up.sh"; set +e; PG_BIN="$2"; LAUNCH_WAIT=30; start_rails staff 3110 bundle exec puma -C config/puma.rb' \
    _ "$LP_SRC" "$TEST_DIR/stubs" >"$T/launch.out" 2>&1 &
  SHELL_PID=$!
  echo "$SHELL_PID" >>"$T/pids"
  for _ in {1..40}; do [[ -s "$STUB_DIR/probe.pid" ]] && break; sleep 0.25; done
  PROBE_PID="$(cat "$STUB_DIR/probe.pid" 2>/dev/null)"
  [[ -n "$PROBE_PID" ]] && kill -0 "$PROBE_PID" 2>/dev/null || fail "the probe never started: $(cat "$T/launch.out")"
  LAUNCHER_PID="$(ps -o ppid= -p "$PROBE_PID" | tr -d ' ')"
  [[ "$(ps -o command= -p "$LAUNCHER_PID")" == *validated_env.py* ]] || fail "unexpected launcher $LAUNCHER_PID"
}

# Within about a second, every listed pid is gone.
assert_gone_within_a_second() {
  local pid
  for _ in {1..6}; do
    local alive=""
    for pid in "$@"; do kill -0 "$pid" 2>/dev/null && alive+=" $pid"; done
    [[ -z "$alive" ]] && return 0
    sleep 0.25
  done
  fail "still running after ~1.5s:$alive ($(ps -o pid=,command= -p "${alive// /,}" 2>/dev/null))"
}

assert_nothing_launched() {
  sleep 3
  assert_not_contains "$(stub_log)" "bundle exec puma"
  assert_no_file "$RUN/staff.pid"
}

test_sigkill_of_up_sh_during_validation_launches_nothing() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  launch_with_slow_probe
  kill -KILL "$SHELL_PID"
  # The launcher's watchdog sees its parent go, stops the probe and exits.
  assert_gone_within_a_second "$LAUNCHER_PID" "$PROBE_PID"
  assert_nothing_launched
}

test_sigkill_of_the_launcher_leaves_no_probe() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  launch_with_slow_probe
  kill -KILL "$LAUNCHER_PID"
  # The probe sees its launcher go and exits.
  assert_gone_within_a_second "$PROBE_PID"
  wait "$SHELL_PID" 2>/dev/null
  assert_contains "$(cat "$T/launch.out")" "staff did not start"
  assert_nothing_launched
}

test_a_suspended_launcher_escalated_to_sigkill_leaves_no_descendants() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  launch_with_slow_probe
  kill -STOP "$LAUNCHER_PID"
  sleep 0.5
  kill -KILL "$LAUNCHER_PID"
  assert_gone_within_a_second "$LAUNCHER_PID" "$PROBE_PID"
  wait "$SHELL_PID" 2>/dev/null
  assert_nothing_launched
}

# -- ownership across the window between exec and the claim -------------------

command_of() { ps -ww -o command= -p "$1" 2>/dev/null || true; }

# Starts staff (a stub Puma that keeps running) under session-1, pauses its
# dev-lifecycle claim (after validated_env.py exec'd it, before up.sh claimed
# it) and SIGKILLs up.sh there. Sets SERVICE_PID: the unclaimed service.
interrupt_before_the_claim() {
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  touch "$STUB_DIR/dev-lifecycle.pause"
  DEV_LIFECYCLE_SESSION=session-1 bash -c \
    'source "$1/up.sh"; set +e; PG_BIN="$2"; LAUNCH_WAIT=30; start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110' \
    _ "$LP_SRC" "$TEST_DIR/stubs" >"$T/launch.out" 2>&1 &
  local shell=$!
  echo "$shell" >>"$T/pids"
  for _ in {1..120}; do [[ -s "$STUB_DIR/dev-lifecycle.paused" ]] && break; sleep 0.25; done
  [[ -s "$STUB_DIR/dev-lifecycle.paused" ]] || fail "start_rails never reached its claim: $(cat "$T/launch.out")"
  cat "$STUB_DIR/dev-lifecycle.paused" >>"$T/pids"
  kill -KILL "$shell" "$(cat "$STUB_DIR/dev-lifecycle.paused")"
  rm -f "$STUB_DIR/dev-lifecycle.pause"
  SERVICE_PID="$(cat "$RUN/staff.pid")"
  echo "$SERVICE_PID" >>"$T/pids"
  kill -0 "$SERVICE_PID" 2>/dev/null || fail "the service is not running"
  [[ "$(service_pid staff)" == "$SERVICE_PID" ]] || fail "the service is not recognized as staff"
  local record; record="$(cat "$RUN/staff.identity")"
  assert_contains "$record" "claim=pending"
  assert_contains "$record" "pid=$SERVICE_PID"
  assert_contains "$record" "started=$(process_started "$SERVICE_PID")"
  assert_not_contains "$(stub_log)" "dev-lifecycle claim"
}

# A session that began before the orphan (not in its baseline) claims it.
test_a_service_left_unclaimed_by_a_killed_up_sh_is_claimed_by_the_next_up_sh() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  interrupt_before_the_claim
  # What the next up.sh runs before anything else starts.
  DEV_LIFECYCLE_SESSION=session-2 reconcile_pending_claims >/dev/null 2>&1 || fail "reconcile_pending_claims failed"
  assert_contains "$(stub_log)" "dev-lifecycle claim --session session-2 --reason local-prod staff process $SERVICE_PID"
  assert_not_contains "$(cat "$RUN/staff.identity")" "claim=pending"
  kill -0 "$SERVICE_PID" 2>/dev/null || fail "reconciling stopped the service"
}

test_a_service_left_unclaimed_by_a_killed_up_sh_is_claimed_and_released_by_down_sh() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  interrupt_before_the_claim
  local out
  out="$(DEV_LIFECYCLE_SESSION=session-2 LOCAL_PROD_HOME="$STATE" bash "$LP_SRC/down.sh" 2>&1)" || fail "down.sh failed: $out"
  assert_contains "$out" "claimed staff ($SERVICE_PID), left unclaimed by an interrupted start"
  local claimed released
  claimed="$(grep -n "dev-lifecycle claim --session session-2 --reason local-prod staff process $SERVICE_PID" "$STUB_LOG" | cut -d: -f1)"
  released="$(grep -n "dev-lifecycle release --session session-2 process $SERVICE_PID" "$STUB_LOG" | cut -d: -f1)"
  [[ -n "$claimed" && -n "$released" && "$claimed" -lt "$released" ]] || fail "expected a claim, then a release: $(stub_log)"
  ! kill -0 "$SERVICE_PID" 2>/dev/null || fail "down.sh left the service running"
  assert_no_file "$RUN/staff.identity"
  assert_no_file "$RUN/staff.pid"
}

# A fresh session whose baseline holds the orphan may not claim it (the real
# dev-lifecycle refuses borrowed processes): it is stopped and reported.
test_a_service_left_unclaimed_in_a_new_sessions_baseline_is_stopped_not_claimed() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  interrupt_before_the_claim
  dev-lifecycle begin --project "$LP_SRC"
  local out
  out="$(DEV_LIFECYCLE_SESSION=session-2 reconcile_pending_claims 2>&1)" || fail "reconcile_pending_claims failed: $out"
  assert_contains "$out" "stopped staff ($SERVICE_PID): an interrupted start left it unclaimed, and it predates this lifecycle session"
  assert_not_contains "$out" "claimed staff"
  ! kill -0 "$SERVICE_PID" 2>/dev/null || fail "the borrowed service is still running"
  assert_no_file "$RUN/staff.identity"
  assert_no_file "$RUN/staff.pid"
  # The stub refuses any baseline process with the real helper's words.
  assert_contains "$(dev-lifecycle claim --session session-2 --reason x process "$PPID" 2>&1)" "it existed in the session baseline"
}

test_a_claimed_service_keeps_its_pid_and_start_time_record() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  DEV_LIFECYCLE_SESSION=session-1 start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110 >/dev/null 2>&1 ||
    fail "start_rails failed: $(cat "$LOGS/staff.log")"
  local pid; pid="$(cat "$RUN/staff.pid")"
  echo "$pid" >>"$T/pids"
  assert_contains "$(stub_log)" "dev-lifecycle claim --session session-1 --reason local-prod staff process $pid"
  [[ "$(grep -E '^(pid|started)=' "$RUN/staff.identity")" == "pid=$pid"$'\n'"started=$(process_started "$pid")" ]] ||
    fail "unexpected record: $(cat "$RUN/staff.identity")"
  assert_contains "$(cat "$RUN/staff.identity")" "by=$$"
  assert_not_contains "$(cat "$RUN/staff.identity")" "claim=pending"
}

# -- retitles keep the identity ----------------------------------------------

# Waits for the stub service $1 to take the command line $2 (same pid, same start).
retitle() {
  local started; started="$(process_started "$1")"
  echo "$2" >"$STUB_DIR/retitle.$1"
  for _ in {1..40}; do [[ "$(command_of "$1")" == "$2"* ]] && break; sleep 0.1; done
  [[ "$(command_of "$1")" == "$2"* ]] || fail "pid $1 did not retitle: $(command_of "$1")"
  [[ "$(process_started "$1")" == "$started" ]] || fail "the retitle changed the start time"
}

# Puma retitles itself after up.sh recorded and claimed it.
test_down_sh_stops_a_service_that_retitled_after_its_claim() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  DEV_LIFECYCLE_SESSION=session-1 start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110 >/dev/null 2>&1 ||
    fail "start_rails failed: $(cat "$LOGS/staff.log")"
  local pid out; pid="$(cat "$RUN/staff.pid")"
  echo "$pid" >>"$T/pids"
  retitle "$pid" "puma 7.1.0 (tcp://127.0.0.1:3110) [api]"
  out="$(DEV_LIFECYCLE_SESSION=session-1 LOCAL_PROD_HOME="$STATE" bash "$LP_SRC/down.sh" 2>&1)" || fail "down.sh failed: $out"
  assert_contains "$out" "stopping staff ($pid)"
  assert_contains "$out" "down."
  ! kill -0 "$pid" 2>/dev/null || fail "down.sh reported success and left the retitled service ($pid) running"
  assert_contains "$(stub_log)" "dev-lifecycle release --session session-1 process $pid"
  assert_no_file "$RUN/staff.identity"
}

# Solid Queue's supervisor lists its children's pids in its title, which
# changes whenever a child is replaced. The restart still stops that copy.
test_a_restart_after_a_solid_queue_child_retitle_leaves_one_worker() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/worker.log" >"$STUB_DIR/serve"
  DEV_LIFECYCLE_SESSION=session-1 start_rails worker "" bundle exec jobs >/dev/null 2>&1 || fail "start_rails failed: $(cat "$LOGS/worker.log")"
  local first second; first="$(cat "$RUN/worker.pid")"
  echo "$first" >>"$T/pids"
  retitle "$first" "solid-queue-supervisor(1.3.1): supervising 4242, 4251"
  DEV_LIFECYCLE_SESSION=session-1 start_rails worker "" bundle exec jobs >/dev/null 2>&1 || fail "the restart failed: $(tail -5 "$LOGS/worker.log")"
  second="$(cat "$RUN/worker.pid")"
  echo "$second" >>"$T/pids"
  [[ "$second" != "$first" ]] || fail "the restart did not start a new worker"
  ! kill -0 "$first" 2>/dev/null || fail "the restart left the first worker ($first) running beside $second"
  kill -0 "$second" 2>/dev/null || fail "the new worker is not running"
  assert_contains "$(stub_log)" "dev-lifecycle release --session session-1 process $first"
}

# -- no second copy -------------------------------------------------------------

# Live stub services whose stdout is the service's log, by the lsof stub's records.
live_writers() { lsof -a -d 1 -t "$LOGS/$1.log" | tr '\n' ' ' | sed 's/ $//'; }
count_launches() { grep -c "bundle exec $1 " "$STUB_LOG" || true; }

# A worker from another checkout of this home (its own api directory, this
# home's worker log), with no record. Neither the pid file nor the log lets a
# second worker start, and down.sh fails naming it.
test_a_worker_from_another_checkout_without_a_record_blocks_a_second_copy() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  mkdir -p "$T/other/api" "$RUN"
  (cd "$T/other/api" && exec -a "solid-queue-supervisor(1.3.1): supervising 101, 102" sleep 600) >>"$LOGS/worker.log" 2>&1 </dev/null &
  local other=$! out
  echo "$other" >>"$T/pids"
  echo "$T/other/api" >"$STUB_DIR/cwd.$other"
  echo "$LOGS/worker.log" >"$STUB_DIR/stdout.$other"
  echo "$other" >"$RUN/worker.pid"
  echo "$LOGS/worker.log" >"$STUB_DIR/serve"
  expect_refusal "pid $other holds worker's pid file or writes its log" start_rails worker "" bundle exec jobs
  [[ "$(cat "$RUN/worker.pid")" == "$other" ]] || fail "the pid file of a live worker was dropped"
  # Without its pid file, its log still gives it away.
  rm -f "$RUN/worker.pid"
  expect_refusal "pid $other holds worker's pid file or writes its log" start_rails worker "" bundle exec jobs
  [[ "$(count_launches jobs)" == 0 ]] || fail "a second worker was launched: $(stub_log)"
  out="$(LOCAL_PROD_HOME="$STATE" bash "$LP_SRC/down.sh" 2>&1)" && fail "down.sh reported success: $out"
  assert_contains "$out" "not stopped, since no record vouches for them (check each and stop it by hand): worker (pid $other)"
  kill -0 "$other" 2>/dev/null || fail "the other checkout's worker was signalled"
}

# lstart prints local time; the identity is read in UTC whatever TZ says.
test_a_time_zone_change_keeps_the_identity() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  TZ=Pacific/Guam start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110 >/dev/null 2>&1 ||
    fail "start_rails failed: $(cat "$LOGS/staff.log")"
  local pid out; pid="$(cat "$RUN/staff.pid")"
  echo "$pid" >>"$T/pids"
  [[ "$(TZ=Pacific/Guam ps -o lstart= -p "$pid")" != "$(TZ=America/New_York ps -o lstart= -p "$pid")" ]] ||
    fail "ps printed the same start time in two zones; the test proves nothing"
  [[ "$(TZ=America/New_York service_pid staff)" == "$pid" ]] || fail "another time zone lost the identity"
  out="$(TZ=Europe/Berlin LOCAL_PROD_HOME="$STATE" bash "$LP_SRC/down.sh" 2>&1)" || fail "down.sh failed: $out"
  assert_contains "$out" "stopping staff ($pid)"
  ! kill -0 "$pid" 2>/dev/null || fail "down.sh left staff running"
}

# Two start_rails worker at once (each in an up.sh that keeps running): the
# launch lock serializes them, and the second sees the first's worker.
test_concurrent_starts_launch_exactly_one_worker() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/worker.log" >"$STUB_DIR/serve"
  local n
  for n in 1 2; do
    bash -c 'source "$1/up.sh"; set +e; PG_BIN="$2"; start_rails worker "" bundle exec jobs; echo "exit=$?"; sleep 4' \
      _ "$LP_SRC" "$TEST_DIR/stubs" >"$T/start.$n" 2>&1 &
    echo $! >>"$T/pids"
  done
  wait
  local writers; writers="$(live_writers worker)"
  for n in $writers; do echo "$n" >>"$T/pids"; done
  [[ "$writers" =~ ^[0-9]+$ ]] || fail "expected exactly one worker, got: [$writers] $(cat "$T/start.1" "$T/start.2")"
  [[ "$(count_launches jobs)" == 1 ]] || fail "expected one launch: $(stub_log)"
  assert_contains "$(cat "$T/start.1" "$T/start.2")" "was started by another up.sh"
  [[ "$(cat "$RUN/worker.pid")" == "$writers" ]] || fail "the pid file does not name the one worker"
}

# The service ignores SIGTERM and, before SIGKILL, no longer has the recorded
# identity (as when its pid is reused): nothing more is signalled, its pid
# file and record stay, and no second copy starts.
test_an_identity_change_after_sigterm_keeps_the_records_and_starts_no_copy() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  touch "$STUB_DIR/serve.ignore-term"
  # Started by an earlier up.sh that has exited.
  bash -c 'source "$1/up.sh"; PG_BIN="$2"; start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110' \
    _ "$LP_SRC" "$TEST_DIR/stubs" >/dev/null 2>&1 || fail "start_rails failed: $(cat "$LOGS/staff.log")"
  local pid; pid="$(cat "$RUN/staff.pid")"
  # It ignores SIGTERM, so the runner's cleanup can't stop it.
  trap 'kill -KILL '"$pid"' 2>/dev/null' EXIT
  bash -c 'source "$1/up.sh"; set +e; PG_BIN="$2"; STOP_WAIT=3; start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110' \
    _ "$LP_SRC" "$TEST_DIR/stubs" >"$T/restart.out" 2>&1 &
  local restart=$!
  echo "$restart" >>"$T/pids"
  for _ in {1..40}; do [[ -f "$STUB_DIR/termed.$pid" ]] && break; sleep 0.25; done
  [[ -f "$STUB_DIR/termed.$pid" ]] || fail "the restart never sent SIGTERM: $(cat "$T/restart.out")"
  sed -i.bak 's/^started=.*/started=Thu Jan  1 00:00:00 2026/' "$RUN/staff.identity"
  wait "$restart" && fail "the restart succeeded: $(cat "$T/restart.out")"
  assert_contains "$(cat "$T/restart.out")" "staff ($pid) did not stop; not starting a second copy"
  assert_not_contains "$(cat "$T/restart.out")" "SIGKILL"
  kill -0 "$pid" 2>/dev/null || fail "the process was killed after its identity changed"
  assert_file "$RUN/staff.identity"
  [[ "$(cat "$RUN/staff.pid")" == "$pid" ]] || fail "the pid file was dropped"
  [[ "$(count_launches puma)" == 1 ]] || fail "a second copy was launched: $(stub_log)"
}

# -- a decoy at the recorded pid is never signalled -----------------------------

# A process that runs from the checkout's api directory with the staff log as
# its stdout, under Puma's command line for :3110, at the pid the staff pid
# file and record name, but whose start time differs from the record: a
# reused pid. $1 adds a pending claim.
plant_decoy() {
  mkdir -p "$RUN"
  (cd "$API_DIR" && exec -a "puma tcp://127.0.0.1:3110" sleep 600) >>"$LOGS/staff.log" 2>&1 </dev/null &
  DECOY=$!
  echo "$DECOY" >>"$T/pids"
  (cd "$API_DIR" && pwd -P) >"$STUB_DIR/cwd.$DECOY"
  echo "$LOGS/staff.log" >"$STUB_DIR/stdout.$DECOY"
  for _ in {1..20}; do [[ "$(command_of "$DECOY")" == puma* ]] && break; sleep 0.05; done
  runs_here staff "$DECOY" || fail "the decoy does not run from the checkout with the staff log"
  echo "$DECOY" >"$RUN/staff.pid"
  { [[ -z "${1:-}" ]] || echo "claim=pending"; printf 'pid=%s\nstarted=%s\n' "$DECOY" "Thu Jan  1 00:00:00 2026"; } >"$RUN/staff.identity"
  rm -f "$RUN/staff.rejected"
}

assert_decoy_untouched() {
  kill -0 "$DECOY" 2>/dev/null || fail "the decoy ($DECOY) was signalled"
  assert_no_file "$RUN/staff.identity"
  assert_contains "$(cat "$RUN/staff.rejected")" "recorded.pid=$DECOY"
  assert_not_contains "$(stub_log)" "process $DECOY"
}

# down.sh never signals it, and fails rather than report a clean stop.
test_down_sh_never_signals_a_decoy_and_does_not_report_success() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  plant_decoy
  local out
  out="$(DEV_LIFECYCLE_SESSION=session-2 LOCAL_PROD_HOME="$STATE" bash "$LP_SRC/down.sh" 2>&1)" && fail "down.sh reported success: $out"
  assert_contains "$out" "pid $DECOY, recorded for staff, now has another start time"
  assert_contains "$out" "not stopped, since no record vouches for them (check each and stop it by hand): staff (pid $DECOY)"
  assert_not_contains "$out" "stopping staff"
  assert_not_contains "$out" "down."
  assert_decoy_untouched
  assert_file "$RUN/staff.pid"
}

# The restart neither signals it nor starts a second copy beside it.
test_the_up_sh_restart_never_signals_a_decoy_or_starts_a_second_copy() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  echo "$LOGS/staff.log" >"$STUB_DIR/serve"
  plant_decoy
  expect_refusal "pid $DECOY holds staff's pid file or writes its log ($LOGS/staff.log), and no record matches its start time; not starting a second copy" \
    start_rails staff 3110 bundle exec puma -C config/puma.rb -b tcp://127.0.0.1:3110
  assert_decoy_untouched
  assert_not_contains "$(stub_log)" "bundle exec puma"
  [[ "$(cat "$RUN/staff.pid")" == "$DECOY" ]] || fail "the pid file changed"
}

test_a_pending_claim_on_a_decoy_is_neither_claimed_nor_stopped() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local out
  plant_decoy pending
  out="$(DEV_LIFECYCLE_SESSION=session-2 reconcile_pending_claims 2>&1)" || fail "reconcile_pending_claims failed: $out"
  assert_contains "$out" "names no live process with its recorded start time"
  assert_decoy_untouched
  # Not even under a session whose baseline holds it (the stop path).
  dev-lifecycle begin --project "$LP_SRC"
  plant_decoy pending
  DEV_LIFECYCLE_SESSION=session-3 reconcile_pending_claims >/dev/null 2>&1 || fail "reconcile_pending_claims failed"
  assert_decoy_untouched
}

test_maint_and_smoke_refuse_path_overrides_in_audit_mode() {
  local script
  for script in maint.sh smoke.sh; do
    expect_refusal "LOCAL_PROD_RUBY_BIN is refused in audit mode" env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" \
      LOCAL_PROD_RUBY_BIN=/tmp/bin "$LP_SRC/$script" rls:status
  done
}

test_smoke_stops_before_rls_status_when_identity_fails() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  fake_cluster
  echo "postgres|127.0.0.1|55432|cornerstone_owner|postgres|$STATE/pg/data" >"$STUB_DIR/owner.row"
  local out
  out="$(env LOCAL_PROD_HOME="$STATE" LOCAL_PROD_PG_BIN="$TEST_DIR/stubs" "$LP_SRC/smoke.sh" 2>&1)" && fail "smoke passed with a foreign database"
  assert_contains "$out" "stopped before rls:status and readiness"
  assert_not_contains "$(stub_log)" "bundle exec"
}

# -- validated_env.py: one strict reading, checked by profile and by Rails -------

GOOD_URL="postgres://cornerstone_owner:pw@127.0.0.1:55432/cornerstone_payroll"

# A copy of the home's maint.env (or another profile's file) with one line
# replaced or added, run through with_env; prints the DATABASE_URL and PATH
# the command received.
run_profile() {
  local profile="$1" key="$2" line="$3"
  grep -v "^$key=" "$ENVS/$profile.env" >"$T/test.env"
  [[ -z "$line" ]] || echo "$line" >>"$T/test.env"
  with_env "$profile" "$T/test.env" python3 -I -c 'import os; print(os.environ.get("DATABASE_URL", "unset")); print(os.environ["PATH"])'
}

test_validated_env_reads_every_quoting_form_the_way_it_validates() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local form out
  for form in "\"$GOOD_URL\"" "'$GOOD_URL'" "$GOOD_URL"; do
    out="$(run_profile maint DATABASE_URL "DATABASE_URL=$form")" || fail "DATABASE_URL=$form refused: $out"
    [[ "$(head -1 <<<"$out")" == "$GOOD_URL" ]] || fail "the command got $out"
  done
  expect_refusal "targets port 55433" run_profile maint DATABASE_URL "DATABASE_URL=\"${GOOD_URL/55432/55433}\""
}

test_validated_env_refuses_other_forms_duplicates_and_unknown_database_keys() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  expect_refusal "is not KEY=value" run_profile maint DATABASE_URL "export DATABASE_URL='$GOOD_URL'"
  expect_refusal "is not KEY=value" run_profile maint DATABASE_URL "DATABASE_URL=\$(cat /tmp/other)"
  expect_refusal "is not KEY=value" run_profile maint DATABASE_URL "DATABASE_URL=\"\${OTHER_URL}\""
  expect_refusal "is not KEY=value" run_profile maint DATABASE_URL "DATABASE_URL='$GOOD_URL'x"
  expect_refusal "is not KEY=value" run_profile maint DATABASE_URL "DATABASE_URL = '$GOOD_URL'"
  expect_refusal "sets DATABASE_URL a second time" run_profile maint NONE "DATABASE_URL='${GOOD_URL/55432/55433}'"
  expect_refusal "sets PRIMARY_DATABASE_HOST, a database setting" run_profile maint NONE "PRIMARY_DATABASE_HOST=db.example.com"
  expect_refusal "sets PGHOSTADDR, a database setting" run_profile maint NONE "PGHOSTADDR=10.0.0.5"
  expect_refusal "connects as postgres" run_profile maint DATABASE_URL "DATABASE_URL='${GOOD_URL/cornerstone_owner/postgres}'"
  expect_refusal "is missing DATABASE_URL" run_profile maint DATABASE_URL ""
}

# Codex's three cases where Rails resolved something else, and the reserved keys.
test_validated_env_refuses_what_rails_would_resolve_differently() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  expect_refusal "sets RAILS_ENV=test, not production" run_profile maint RAILS_ENV "RAILS_ENV=test"
  expect_refusal "is missing RLS_CONTEXT_GUARD_MODE (required for staff)" run_profile staff RLS_CONTEXT_GUARD_MODE ""
  expect_refusal "sets RLS_CONTEXT_GUARD_MODE=off, not log or raise" run_profile staff RLS_CONTEXT_GUARD_MODE "RLS_CONTEXT_GUARD_MODE='off'"
  expect_refusal "targets database path //cornerstone_payroll" run_profile maint DATABASE_URL \
    "DATABASE_URL='postgres://cornerstone_owner:pw@127.0.0.1:55432//cornerstone_payroll'"
  expect_refusal "is not a valid URL" run_profile maint DATABASE_URL "DATABASE_URL='postgres://cornerstone_owner:pw@127.0.0.1:5x/cornerstone_payroll'"
  expect_refusal "sets PATH, which only validated_env.py sets" run_profile maint NONE "PATH='/tmp/evil:/usr/bin'"
  expect_refusal "sets RBENV_VERSION, which only validated_env.py sets" run_profile maint NONE "RBENV_VERSION='2.7.0'"
  expect_refusal "sets RUBYOPT, which only validated_env.py sets" run_profile maint NONE "RUBYOPT='-r/tmp/evil'"
  # rails_probe.rb writes the file LOCAL_PROD_PROBE_READY names; only a test's own launcher may set it.
  expect_refusal "sets LOCAL_PROD_PROBE_READY, which only validated_env.py sets" run_profile maint NONE "LOCAL_PROD_PROBE_READY='$T/overwritten'"
  expect_refusal "sets LOCAL_PROD_PROBE_PARENT, which only validated_env.py sets" run_profile maint NONE "LOCAL_PROD_PROBE_PARENT='1'"
  assert_no_file "$T/overwritten"
  expect_refusal "sets APP_PROCESS_ROLE, which the staff profile must not have" run_profile staff NONE "APP_PROCESS_ROLE='employee_web'"
  assert_not_contains "$(stub_log)" "bundle exec"
}

test_validated_env_refuses_when_rails_resolves_another_target() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  # Settings that pass every file check, but Rails reports another database.
  python3 -I - "$LP_SRC" >"$STUB_DIR/probe.json" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import validated_env as v
want = v.expected("maint", {"RLS_CONTEXT_GUARD_MODE": "off"})
want["connections"][2]["database"] = "cornerstone_payroll_test"
print(json.dumps(want))
PY
  expect_refusal "Rails resolves the maint settings to" run_profile maint NONE ""
}

test_validated_env_builds_the_environment_itself() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local out
  out="$(CALLER_SECRET=leak RBENV_VERSION=9.9.9 with_env maint "$ENVS/maint.env" python3 -I -c 'import os; print(" ".join(sorted(os.environ))); print(os.environ["PATH"]); print(os.environ["HOME"])')"
  assert_not_contains "$out" "CALLER_SECRET"
  assert_not_contains "$out" "RBENV_VERSION"
  assert_contains "$out" "$T/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  [[ "$(tail -1 <<<"$out")" == "$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" ]] || fail "HOME came from the caller: $out"
  # The probe ran once for these settings; the second launch used the cache.
  with_env maint "$ENVS/maint.env" true
  [[ "$(grep -c '^bundle probe' "$STUB_LOG")" == 1 ]] || fail "the probe ran $(grep -c '^bundle probe' "$STUB_LOG") times"
}

# A file replaced while identity is being verified: each path either keeps the
# validated target or refuses; Rails never gets the replacement.
swap_during_identity() { cp "$2" "$STUB_DIR/swap.from"; echo "$1" >"$STUB_DIR/swap.to"; }

foreign_copy() { sed "s/127.0.0.1:55432\/cornerstone_payroll/127.0.0.1:55433\/cornerstone_payroll/" "$1" >"$2"; }

test_startup_refuses_a_maint_env_replaced_during_verification() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  foreign_copy "$ENVS/maint.env" "$T/foreign.env"
  swap_during_identity "$ENVS/maint.env" "$T/foreign.env"
  (mutate "db:schema:load" "$T/schema.log" rails_maint db:schema:load) >/dev/null 2>&1 && fail "the schema load ran with a replaced maint.env"
  assert_contains "$(cat "$T/schema.log")" "targets port 55433"
  assert_not_contains "$(stub_log)" "bundle exec"
}

test_maint_keeps_the_validated_target_when_maint_env_is_replaced() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  foreign_copy "$ENVS/maint.env" "$T/foreign.env"
  swap_during_identity "$ENVS/maint.env" "$T/foreign.env"
  run_maint rls:status >/dev/null 2>&1 || fail "maint.sh failed"
  assert_contains "$(stub_log)" "bundle exec rails rls:status db=127.0.0.1:55432/cornerstone_payroll"
  assert_not_contains "$(stub_log)" "55433"
}

test_smoke_keeps_the_validated_target_when_staff_env_is_replaced() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  fake_cluster
  foreign_copy "$ENVS/staff.env" "$T/foreign.env"
  swap_during_identity "$ENVS/staff.env" "$T/foreign.env"
  env LOCAL_PROD_HOME="$STATE" LOCAL_PROD_PG_BIN="$TEST_DIR/stubs" "$LP_SRC/smoke.sh" >/dev/null 2>&1
  local runs
  runs="$(stub_log | grep -c "^bundle exec rails .* db=127.0.0.1:55432/cornerstone_payroll$" || true)"
  # rls:status and readiness (staff.env), and the guard readback (maint.sh, maint.env).
  [[ "$runs" == 3 ]] || fail "expected rls:status, guards and readiness on the validated target: $(stub_log | grep '^bundle')"
  assert_not_contains "$(stub_log)" "55433"
}

test_smoke_reports_a_missing_legal_entry() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  write_process_envs
  fake_cluster
  local lp="$T/copy/ops/local-prod" out
  mkdir -p "$lp"
  cp -R "$LP_SRC/." "$lp/"
  grep -v "employee-privacy-" "$LP_SRC/fixtures.lock" >"$lp/fixtures.lock"
  out="$(env LOCAL_PROD_HOME="$STATE" LOCAL_PROD_PG_BIN="$TEST_DIR/stubs" "$lp/smoke.sh" 2>&1 || true)"
  assert_contains "$out" "fixtures.lock has no terms entry for employee-privacy-*.html"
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
  expect_refusal "LOCAL_PROD_RUBY_BIN is refused in audit mode" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" LOCAL_PROD_RUBY_BIN=/tmp/bin bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC"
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

test_audit_mode_enforces_mfa_and_a_lifecycle_session_in_either_clerk_mode() {
  unset LOCAL_PROD_RUBY_BIN
  expect_refusal "LOCAL_PROD_REQUIRE_MFA=false is refused" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" DEV_LIFECYCLE_SESSION=s LOCAL_PROD_REQUIRE_MFA=false bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC"
  expect_refusal "audit mode requires DEV_LIFECYCLE_SESSION" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" LOCAL_PROD_CLERK_MODE=stub bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC"
  # Real Clerk mode is allowed past here; the Clerk target guard decides.
  env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" DEV_LIFECYCLE_SESSION=s bash -c 'source "$1/lib.sh"; refuse_audit_overrides' _ "$LP_SRC" ||
    fail "real Clerk mode refused before the guard"
  expect_refusal "CLERK_ENV_FILE is refused in audit mode" \
    env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/.cplp/abcdef01" CLERK_ENV_FILE=/tmp/other.env bash -c 'source "$1/lib.sh"' _ "$LP_SRC"
}

# -- Clerk target guard, MFA and fixtures (M1.2) --------------------------------

test_clerk_guard_python_suite() {
  local out
  out="$(python3 -I "$TEST_DIR/test_clerk_guard.py" 2>&1)" || fail "clerk_guard tests failed: $(tail -20 <<<"$out")"
  assert_contains "$out" "OK"
}

test_stub_session_python_suite() {
  local out
  out="$(python3 -I "$TEST_DIR/test_stub_session.py" 2>&1)" || fail "stub_session tests failed: $(tail -20 <<<"$out")"
  assert_contains "$out" "OK"
}

test_every_browser_and_journey_script_parses() {
  local script
  for script in "$LP_SRC"/*.mjs "$LP_SRC"/journeys/*.mjs "$TEST_DIR"/*.mjs; do
    node --check "$script" 2>&1 || fail "node --check failed for ${script#"$LP_SRC/"}"
  done
}

test_qa_browser_refuses_an_empty_pin_or_another_loaded_host() {
  local out
  out="$(node "$TEST_DIR/test_qa_browser.mjs" 2>&1)" || fail "qa_browser tests failed: $(tail -20 <<<"$out")"
  assert_contains "$out" "qa_browser: all passed"
}

# The builds take the publishable key from the verified snapshot only, and
# refuse one that doesn't decode to the verified host (before npm runs).
test_the_builds_refuse_a_publishable_key_for_another_host_than_verified() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  CLERK_MODE=""
  local verified=pinned-local-1.clerk.accounts.dev other=other-dev-2.clerk.accounts.dev
  local pk_verified pk_other
  pk_verified="pk_test_$(printf '%s$' "$verified" | base64 | tr -d '=')"
  pk_other="pk_test_$(printf '%s$' "$other" | base64 | tr -d '=')"
  CLERK_SNAPSHOT_ENV="$T/clerk-target.env" CLERK_SNAPSHOT_RECORD="$T/clerk-target.json"
  printf '{"instance_id": "ins_pinnedlocal", "frontend_host": "%s", "secret_sha256": "x"}\n' "$verified" >"$CLERK_SNAPSHOT_RECORD"
  printf "VITE_CLERK_PUBLISHABLE_KEY='%s'\n" "$pk_other" >"$CLERK_SNAPSHOT_ENV"
  # The keys file says the verified host; the build must not go back to it.
  printf "VITE_CLERK_PUBLISHABLE_KEY='%s'\n" "$pk_verified" >"$T/keys.env"
  CLERK_ENV_FILE="$T/keys.env"
  expect_refusal "doesn't name the verified Clerk frontend host" build_web
  printf "VITE_CLERK_PUBLISHABLE_KEY='%s'\n" "$pk_verified" >"$CLERK_SNAPSHOT_ENV"
  [[ "$(snapshot_value VITE_CLERK_PUBLISHABLE_KEY)" == "$pk_verified" ]] || fail "the snapshot value did not read back"
  check_publishable_host "$pk_verified" || fail "the verified host was refused"
  printf "VITE_CLERK_PUBLISHABLE_KEY='%s'\nVITE_CLERK_PUBLISHABLE_KEY='%s'\n" "$pk_verified" "$pk_other" >"$CLERK_SNAPSHOT_ENV"
  expect_refusal "the Clerk snapshot has no VITE_CLERK_PUBLISHABLE_KEY" build_web
}

test_real_clerk_mode_refuses_an_unapproved_pin_before_anything_starts() {
  # A copy of the scripts with an unapproved pin, so this holds after the
  # operator fills in the checkout's real one.
  mkdir -p "$T/lp"
  cp "$LP_SRC"/*.sh "$LP_SRC"/*.py "$LP_SRC"/*.json "$LP_SRC"/fixtures.lock "$T/lp/"
  printf '# operator setup pending\n' >"$T/lp/clerk-instance.pin"
  export LOCAL_PROD_HOME="$HOME/.cplp/abcdef01"
  # shellcheck disable=SC1091
  source "$T/lp/up.sh"
  set +e
  CLERK_MODE=""
  expect_refusal "operator-approved clerk-instance.pin" check_clerk_pin
  [[ "$(stub_log)" == "" ]] || fail "something ran before the pin check: $(stub_log)"
}

test_shadow_phase_records_activation_as_skipped() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  CLERK_MODE="" PHASE=shadow activate_tenants >/dev/null
  assert_contains "$(cat "$STATE/activation.json")" '"mode": "shadow"'
  assert_not_contains "$(stub_log)" "node"
}

test_a_home_seeded_before_the_fixtures_is_refused_with_a_recovery_path() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  touch "$STATE/seeded"
  expect_refusal "seeded before the managed identities and timekeeping fixtures; purge it with down.sh --purge" check_home_state
  touch "$STATE/fixtures-applied"
  check_home_state || fail "a home with its fixtures applied was refused"
}

test_real_mode_needs_playwrights_chromium_before_building() {
  load_up "$HOME/.cplp/abcdef01"
  CLERK_MODE=""
  expect_refusal "npx playwright install chromium" check_chromium
  mkdir -p "$HOME/Library/Caches/ms-playwright/chromium-1234"
  check_chromium || fail "an installed Chromium was refused"
  CLERK_MODE=stub
  rm -rf "$HOME/Library/Caches/ms-playwright"
  check_chromium || fail "stub mode needs no browser"
}

test_clerk_stub_keeps_a_legacy_staff_id() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  printf '{"instance_id": "ins_localprodstub", "staff_user_id": "user_stublegacy", "mode": "stub"}\n' >"$STATE/clerk.json"
  configure_clerk >/dev/null
  python3 -I - "$STATE/clerk.json" <<'PY' || fail "the legacy staff id was not kept"
import json, sys
clerk = json.load(open(sys.argv[1]))
assert clerk["identities"]["payroll-admin"] == "user_stublegacy" == clerk["staff_user_id"], clerk
PY
}

test_mfa_is_enforced_in_both_service_environments() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  PHASE=enforced write_process_envs
  local file
  for file in staff employee; do
    assert_contains "$(cat "$ENVS/$file.env")" "REQUIRE_MFA='true'"
    assert_contains "$(cat "$ENVS/$file.env")" "CLERK_MFA_ATTESTED_INSTANCE_ID='ins_localprodstub'"
    assert_contains "$(cat "$ENVS/$file.env")" "CLERK_MFA_EVIDENCE_REF='stub mode: no Clerk instance (LOCAL_PROD_CLERK_MODE=stub)'"
  done
  # Real mode writes the pin's attestation, from clerk_guard.py mfa-env.
  CLERK_MODE="" MFA_ENV="CLERK_MFA_ATTESTED_INSTANCE_ID='ins_pinned'
CLERK_MFA_EVIDENCE_REF='/x/clerk-payroll-local-mfa-2026-12-16.png sha256:abc'"
  printf "CLERK_SECRET_KEY='sk_test_x'\nCLERK_PUBLISHABLE_KEY='pk_test_x'\nCLERK_ISSUER='https://x.clerk.accounts.dev'\n" >"$T/snapshot.env"
  # Rails' Clerk settings come from the verified snapshot, never the keys file.
  printf "CLERK_SECRET_KEY='sk_test_unverified'\n" >"$T/keys.env"
  CLERK_ENV_FILE="$T/keys.env" CLERK_SNAPSHOT_ENV="$T/snapshot.env" write_envs
  assert_contains "$(cat "$ENVS/common.env")" "CLERK_SECRET_KEY='sk_test_x'"
  assert_not_contains "$(cat "$ENVS/common.env")" "sk_test_unverified"
  assert_contains "$(cat "$ENVS/common.env")" "CLERK_MFA_ATTESTED_INSTANCE_ID='ins_pinned'"
  assert_not_contains "$(cat "$ENVS/common.env")" "ins_localprodstub"
  validate_db_settings "common.env" "common=$ENVS/common.env" >/dev/null || fail "the MFA settings broke the env grammar"
}

test_clerk_stub_binds_every_identity_and_keeps_its_ids() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  configure_clerk >/dev/null
  local first
  first="$(cat "$STATE/clerk.json")"
  python3 -I - "$STATE/clerk.json" "$LP_SRC/fixtures.json" <<'PY' || fail "the stub did not bind every identity"
import json, sys
clerk, fixtures = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
keys = {identity["key"] for identity in fixtures["identities"]}
assert set(clerk["identities"]) == keys, clerk
assert all(value.startswith("user_stub") for value in clerk["identities"].values())
assert clerk["staff_user_id"] == clerk["identities"]["payroll-admin"]
PY
  configure_clerk >/dev/null
  [[ "$(cat "$STATE/clerk.json")" == "$first" ]] || fail "a rerun changed the stub's user ids"
}

test_kiosk_pins_go_to_keychain_and_reach_bootstrap_on_stdin_only() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  fake_cluster
  configure_clerk >/dev/null
  bootstrap_data >/dev/null || fail "bootstrap_data failed: $(cat "$LOGS/bootstrap.log")"
  local stored pin
  stored="$(cat "$STUB_DIR/security.stdin")"
  assert_contains "$stored" "add-generic-password -U -a cornerstone-local-prod -s cornerstone-local-kiosk-pin-employee-02 -w "
  pin="$(sed -n 's/.* -w \([0-9]*\)$/\1/p' <<<"$stored")"
  [[ "$pin" =~ ^[0-9]{6}$ ]] || fail "no 6-digit PIN was stored"
  # Never on a command line or in a log.
  assert_not_contains "$(stub_log)" "$pin"
  assert_not_contains "$(cat "$LOGS/bootstrap.log")" "$pin"
  assert_contains "$(stub_log)" "bundle exec rails local_prod:synthetic:bootstrap"
  # Read back only through a pipe (qa_secrets.py refuses a terminal).
  [[ "$(clean_env python3 -I "$LP_SRC/qa_secrets.py" kiosk-pin employee-02 | cat)" == "$pin" ]] || fail "the stored PIN did not read back"
}

# Stub mode signs its own session tokens: the home's key, its JWKS (all Caddy
# serves for clerk-stub), the managed identity's stub id, a verified second
# factor; a real-mode home is refused.
test_stub_sessions_sign_tokens_the_homes_jwks_verifies() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  configure_clerk >/dev/null || fail "configure_clerk failed in stub mode"
  local public="$STATE/clerk-stub/public" key="$STATE/clerk-stub/signing-key.pem" token
  assert_file "$public/.well-known/jwks.json"
  [[ "$(python3 -I -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$key")" == 0o600 ]] ||
    fail "the stub signing key is not mode 600"
  token="$(python3 -I "$LP_SRC/stub_session.py" token "$STATE" qa-admin "$STAFF_ORIGIN")" || fail "no token"
  openssl rsa -in "$key" -pubout -out "$T/public.pem" 2>/dev/null
  python3 -I - "$token" "$public/.well-known/jwks.json" "$STATE/clerk.json" "$T/public.pem" "$STAFF_ORIGIN" <<'PY' || fail "the stub token does not verify"
import base64, json, subprocess, sys, tempfile
token, jwks, clerk, public, azp = sys.argv[1:6]
pad = lambda part: base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))
head, body, signature = token.split(".")
header, claims = json.loads(pad(head)), json.loads(pad(body))
key = json.load(open(jwks))["keys"][0]
assert header == {"alg": "RS256", "kid": key["kid"], "typ": "JWT"}, header
assert claims["iss"] == "https://local-prod-stub.clerk.accounts.dev" and claims["azp"] == azp
assert claims["sub"] == json.load(open(clerk))["identities"]["qa-admin"]
assert claims["two_factor_enabled"] is True and claims["fva"] == [0, 0] and claims["nbf"] < claims["iat"] < claims["exp"]
modulus = subprocess.run(["openssl", "rsa", "-pubin", "-in", public, "-noout", "-modulus"], capture_output=True, text=True).stdout
assert pad(key["n"]) == bytes.fromhex(modulus.strip().split("=", 1)[1])
with tempfile.NamedTemporaryFile() as sig:
    sig.write(pad(signature)); sig.flush()
    subprocess.run(["openssl", "dgst", "-sha256", "-verify", public, "-signature", sig.name], input=f"{head}.{body}".encode(), check=True, capture_output=True)
PY
  python3 -I "$LP_SRC/caddyfile.py" "$STATE" "$ROOT_DOMAIN" "$HTTPS_PORT" "$STAFF_PORT" "$EMPLOYEE_PORT" "$CADDY_ADMIN" "$public" >"$T/Caddyfile"
  assert_contains "$(cat "$T/Caddyfile")" "https://clerk-stub.$ROOT_DOMAIN:$HTTPS_PORT {"
  assert_contains "$(cat "$T/Caddyfile")" "root * \"$public\""
  assert_contains "$(cat "$ENVS/common.env")" "CLERK_API_BASE='https://clerk-stub.$ROOT_DOMAIN:$HTTPS_PORT'"
  echo real >"$STATE/clerk-mode"
  expect_refusal "is not a Clerk stub-mode home" python3 -I "$LP_SRC/stub_session.py" token "$STATE" qa-admin "$STAFF_ORIGIN"
}

# Nothing mints a stub token unless the home's own generated settings say
# DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub (the API accepts them only
# under both; spec/services/clerk_token_verifier_stub_containment_spec.rb).
test_stub_sessions_refuse_to_mint_outside_local_stub_settings() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  configure_clerk >/dev/null || fail "configure_clerk failed in stub mode"
  local mint=(python3 -I "$LP_SRC/stub_session.py" token "$STATE" qa-admin "$STAFF_ORIGIN") deployment
  "${mint[@]}" >/dev/null || fail "a local stub-mode home refused to mint"
  cp "$ENVS/common.env" "$T/common.env"
  for deployment in production staging development test; do
    sed "s/^DEPLOYMENT_ENV='local'/DEPLOYMENT_ENV='$deployment'/" "$T/common.env" >"$ENVS/common.env"
    expect_refusal "does not say DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub" "${mint[@]}"
  done
  grep -v '^LOCAL_CLERK_MODE=' "$T/common.env" >"$ENVS/common.env"
  expect_refusal "does not say DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub" "${mint[@]}"
  cp "$T/common.env" "$ENVS/common.env"
  # A stub token goes only to the mirror, over TLS.
  local url
  for url in "http://api.cornerstone.localhost:8443/up" "https://api.clerk.com/v1/users" "https://cornerstone.localhost.evil.test/up"; do
    expect_refusal "refusing to send a stub token" python3 -I "$LP_SRC/stub_session.py" request "$STATE" qa-admin "$STAFF_ORIGIN" GET "$url"
  done
  rm "$ENVS/common.env"
  expect_refusal "does not say DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub" "${mint[@]}"
  expect_refusal "does not say DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub" python3 -I "$LP_SRC/stub_session.py" keys "$STATE"
}

# Stub mode activates Kitchen through the staff API with a stub token, never
# a browser; with nothing answering, up.sh stops.
test_stub_mode_activates_through_the_staff_api_not_a_browser() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  configure_clerk >/dev/null
  expect_refusal "activate_tenants failed" activate_tenants
  assert_not_contains "$(stub_log)" "node"
}

test_symlinked_data_directory_is_refused_before_initdb_or_pg_ctl() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  mkdir -p "$T/elsewhere"
  rm -rf "$STATE/pg"
  ln -s "$T/elsewhere" "$STATE/pg"
  expect_refusal "is a symlink, not the canonical data directory" start_postgres
  assert_not_contains "$(stub_log)" "initdb"
  assert_not_contains "$(stub_log)" "pg_ctl"
}

test_preflight_refuses_a_udp_8443_listener() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  echo 5151 >"$STUB_DIR/udp.8443"
  expect_refusal "UDP port 8443 (caddy HTTP/3) is in use by pid 5151" preflight_target
}

test_clerk_stub_settings_keep_browsers_and_the_api_off_clerk() {
  load_up "$HOME/.cplp/abcdef01"
  prepare_home
  local env_file key host
  env_file="$(cat "$ENVS/common.env")"
  assert_contains "$env_file" "LOCAL_CLERK_MODE='stub'"
  key="$(sed -n "s/^CLERK_PUBLISHABLE_KEY='pk_test_\(.*\)'$/\1/p" "$ENVS/common.env")"
  host="$(python3 -I -c 'import base64,sys; s=sys.argv[1]; print(base64.b64decode(s + "=" * (-len(s) % 4)).decode())' "$key")"
  [[ "$host" == *.localhost\$ ]] || fail "the stub publishable key names $host, not a .localhost host"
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
  assert_contains "$(cat "$FAKE_UP_LOG")" "home=$home run=$run_id clerk=stub fd9=closed current=\"status\": \"starting\""
  assert_contains "$(cat "$current")" '"status": "up"'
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

test_audit_passes_its_clerk_mode_through_and_reset_keeps_it() {
  fake_repo
  unset LOCAL_PROD_CLERK_MODE
  "$AUDIT" start >/dev/null 2>&1 || fail "a real-mode start failed: $("$AUDIT" start 2>&1)"
  assert_contains "$(cat "$FAKE_UP_LOG")" "clerk= fd9=closed"
  assert_contains "$(cat "$HOME/.cplp/current.json")" '"clerk_mode": "real"'
  local home
  home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$HOME/.cplp/current.json")"
  assert_contains "$(cat "$home/run.json")" '"clerk_mode": "real"'
  expect_refusal "uses Clerk mode real" env LOCAL_PROD_CLERK_MODE=stub "$AUDIT" reset
  assert_file "$home"
  "$AUDIT" abort >/dev/null 2>&1 || fail "abort failed"
}

test_audit_reset_refuses_mfa_off_before_purging() {
  fake_repo
  "$AUDIT" start >/dev/null 2>&1 || fail "start failed"
  local home
  home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$HOME/.cplp/current.json")"
  expect_refusal "LOCAL_PROD_REQUIRE_MFA=false is refused" env LOCAL_PROD_REQUIRE_MFA=false "$AUDIT" reset
  assert_file "$home"
  "$AUDIT" abort >/dev/null 2>&1 || fail "abort failed"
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

test_audit_never_breaks_a_held_lock_with_an_unwritten_record() {
  fake_repo
  # Another process holds the lock but hasn't written its pid yet.
  hold_lock 999999
  : >"$HOME/.cplp/audit.lock"
  local inode
  inode="$(ls -i "$HOME/.cplp/audit.lock" | awk '{print $1}')"
  expect_refusal "does not confirm; refusing rather than breaking it" "$AUDIT" abort
  expect_refusal "does not confirm; refusing rather than breaking it" "$AUDIT" start
  [[ "$(ls -i "$HOME/.cplp/audit.lock" | awk '{print $1}')" == "$inode" ]] || fail "the lock file was replaced"
  assert_no_file "$HOME/.cplp/current.json"
}

test_audit_takes_over_a_stale_lock_only_when_no_mirror_runs() {
  fake_repo
  # An audit.sh that died: its record remains, nobody holds the lock.
  mkdir -p "$HOME/.cplp"
  printf 'pid=999999\ncommand=start\n' >"$HOME/.cplp/audit.lock"
  local inode
  inode="$(ls -i "$HOME/.cplp/audit.lock" | awk '{print $1}')"
  echo 4242 >"$STUB_DIR/port.55432"
  expect_refusal "stale lock (pid 999999 is gone) and a mirror is still running" "$AUDIT" start
  rm "$STUB_DIR/port.55432"
  local out
  out="$("$AUDIT" start 2>&1)" || fail "stale-lock takeover failed: $out"
  assert_contains "$out" "taking over a stale lock (pid 999999 is gone)"
  assert_file "$HOME/.cplp/current.json"
  [[ "$(ls -i "$HOME/.cplp/audit.lock" | awk '{print $1}')" == "$inode" ]] || fail "the lock file was replaced"
}

test_audit_overlapping_starts_one_wins() {
  fake_repo
  export FAKE_UP_SLEEP=2
  "$AUDIT" start >"$T/first.out" 2>&1 &
  local first=$!
  "$AUDIT" start >"$T/second.out" 2>&1 &
  local second=$!
  local first_status=0 second_status=0
  wait "$first" || first_status=$?
  wait "$second" || second_status=$?
  ((first_status == 0 && second_status != 0 || first_status != 0 && second_status == 0)) ||
    fail "expected exactly one start to succeed ($first_status, $second_status): $(cat "$T/first.out" "$T/second.out")"
  assert_contains "$(cat "$T/first.out" "$T/second.out")" "holds $HOME/.cplp/audit.lock"
  [[ "$(grep -c '^home=' "$FAKE_UP_LOG")" == 1 ]] || fail "up.sh ran more than once"
}

# current.json naming a home that isn't a verified ~/.cplp/<8 hex> with a
# matching run.json: abort refuses and deletes nothing.
plant_current() {
  local home="$1" run="20261216T000000Z-abcdef01"
  mkdir -p "$HOME/.cplp"
  python3 -I -c 'import json,sys; json.dump({"run_id": sys.argv[2], "home": sys.argv[3], "sha": "x", "status": "up"}, open(sys.argv[1], "w"))' \
    "$HOME/.cplp/current.json" "$run" "$home"
  echo "$run"
}

marked_dir() {
  mkdir -p "$1"
  echo marker >"$1/.cornerstone-local-prod"
  [[ -z "${2:-}" ]] || python3 -I -c 'import json,sys; json.dump({"run_id": sys.argv[2], "home": sys.argv[3]}, open(sys.argv[1] + "/run.json", "w"))' "$1" "$2" "$1"
}

test_audit_abort_refuses_anything_but_a_verified_audit_home() {
  fake_repo
  local run victim
  # A marked sibling outside ~/.cplp.
  victim="$HOME/other/abcdef01"
  run="$(plant_current "$victim")"
  marked_dir "$victim" "$run"
  expect_refusal "not $HOME/.cplp/<8 lowercase hex>" "$AUDIT" abort
  assert_file "$victim/.cornerstone-local-prod"
  # A path through ..
  run="$(plant_current "$HOME/.cplp/../other/abcdef01")"
  expect_refusal "not a plain absolute path" "$AUDIT" abort
  assert_file "$victim/.cornerstone-local-prod"
  # A symlinked home pointing at the sibling.
  ln -s "$victim" "$HOME/.cplp/abcdef01"
  run="$(plant_current "$HOME/.cplp/abcdef01")"
  expect_refusal "not a canonical directory" "$AUDIT" abort
  assert_file "$victim/.cornerstone-local-prod"
  rm "$HOME/.cplp/abcdef01"
  # A real ~/.cplp home without run.json, and one whose run.json names another run.
  marked_dir "$HOME/.cplp/abcdef01"
  run="$(plant_current "$HOME/.cplp/abcdef01")"
  expect_refusal "no run.json" "$AUDIT" abort
  marked_dir "$HOME/.cplp/abcdef01" "20261216T000000Z-00000000"
  expect_refusal "does not name run $run" "$AUDIT" abort
  assert_file "$HOME/.cplp/abcdef01/.cornerstone-local-prod"
  assert_file "$HOME/.cplp/current.json"
}

test_down_in_audit_mode_refuses_a_home_outside_cplp() {
  fake_repo
  marked_dir "$HOME/other/abcdef01" "run-1"
  expect_refusal "an audit run's home is" env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/other/abcdef01" "$T/repo/ops/local-prod/down.sh" --purge
  expect_refusal "an audit run's home is" env LOCAL_PROD_AUDIT_RUN=run-1 LOCAL_PROD_HOME="$HOME/other/abcdef01" "$T/repo/ops/local-prod/down.sh"
  expect_refusal "must not contain . or .. segments" env LOCAL_PROD_HOME="$HOME/.cplp/../other/abcdef01" "$T/repo/ops/local-prod/down.sh" --purge
  assert_file "$HOME/other/abcdef01/.cornerstone-local-prod"
}

test_audit_reset_validates_before_purging() {
  fake_repo
  "$AUDIT" start >/dev/null 2>&1 || fail "start failed"
  local home
  home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$HOME/.cplp/current.json")"
  echo "# change" >>"$T/repo/ops/local-prod/down.sh"
  expect_refusal "uncommitted changes" "$AUDIT" reset
  assert_file "$home/run.json"
  git -C "$T/repo" checkout -q -- ops/local-prod/down.sh
  expect_refusal "LOCAL_PROD_PG_BIN is refused for audit runs" env LOCAL_PROD_PG_BIN=/tmp/bin "$AUDIT" reset
  expect_refusal "need DEV_LIFECYCLE_SESSION" env -u DEV_LIFECYCLE_SESSION "$AUDIT" reset
  assert_file "$home/run.json"
}

test_audit_start_needs_a_lifecycle_session() {
  fake_repo
  unset DEV_LIFECYCLE_SESSION
  expect_refusal "need DEV_LIFECYCLE_SESSION" "$AUDIT" start
}

test_an_interrupted_start_can_still_be_aborted() {
  fake_repo
  export FAKE_UP_SLEEP=30
  "$AUDIT" start >/dev/null 2>&1 &
  local runner=$!
  # Signal only once up.sh is really running.
  local up_pid=""
  for _ in {1..100}; do
    up_pid="$(cat "$FAKE_UP_LOG.pid" 2>/dev/null || true)"
    [[ -n "$up_pid" ]] && kill -0 "$up_pid" 2>/dev/null && break
    sleep 0.1
  done
  [[ -n "$up_pid" ]] && kill -0 "$up_pid" 2>/dev/null || fail "up.sh never started"
  assert_contains "$(cat "$HOME/.cplp/current.json")" '"status": "starting"'
  kill "$runner" 2>/dev/null
  wait "$runner" 2>/dev/null
  # audit.sh stopped its up.sh before exiting.
  ! kill -0 "$up_pid" 2>/dev/null || fail "up.sh ($up_pid) kept running after audit.sh was stopped"
  unset FAKE_UP_SLEEP
  local home
  home="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["home"])' "$HOME/.cplp/current.json")"
  # A command the killed audit.sh had just started may hold the lock for a
  # moment; abort refuses until it exits, so retry briefly.
  local aborted=false
  for _ in {1..20}; do "$AUDIT" abort >/dev/null 2>&1 && { aborted=true; break; }; sleep 0.25; done
  $aborted || fail "abort after an interrupted start failed: $("$AUDIT" abort 2>&1)"
  assert_no_file "$home"
  assert_no_file "$HOME/.cplp/current.json"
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
