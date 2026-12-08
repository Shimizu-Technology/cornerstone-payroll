#!/usr/bin/env bash
# Run from api/. Prepares one disposable template database and one --dry-run
# inventory per runner group, clones isolated worker databases with createdb -T,
# and runs the group's shards in parallel.
set -euo pipefail

RSPEC_GROUP="${RSPEC_GROUP:-1}"
RSPEC_GROUPS="${RSPEC_GROUPS:-1}"
RSPEC_WORKERS="${RSPEC_WORKERS:-3}"

for var_name in RSPEC_GROUP RSPEC_GROUPS RSPEC_WORKERS; do
  val="${!var_name}"
  if [[ ! "$val" =~ ^[1-9][0-9]*$ ]]; then
    echo "Invalid $var_name='$val': must be a positive integer" >&2
    exit 2
  fi
done
if (( RSPEC_GROUP > RSPEC_GROUPS )); then
  echo "Invalid RSPEC_GROUP=$RSPEC_GROUP > RSPEC_GROUPS=$RSPEC_GROUPS" >&2
  exit 2
fi

total_shards=$(( RSPEC_GROUPS * RSPEC_WORKERS ))
first_shard=$(( (RSPEC_GROUP - 1) * RSPEC_WORKERS + 1 ))
last_shard=$(( RSPEC_GROUP * RSPEC_WORKERS ))

results_dir="../tmp/quality-rspec/results"
timings_path="../tmp/quality-rspec/timings.json"
inventory_path="${results_dir}/inventory-group-${RSPEC_GROUP}.json"
template_db="cornerstone_payroll_ci_template"
template_url="postgres://postgres:postgres@127.0.0.1:5432/${template_db}"

pids=()
cleanup() {
  for pid in "${pids[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || true; fi
  done
}
trap cleanup EXIT

# Every probe against the database has a hard time limit, so a wedged server fails
# this script with a diagnostic instead of hanging until the job timeout. libpq gives
# up on connecting, the server cancels the statement, and `timeout` backstops both
# where it is installed.
export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-5}"
bounded_psql() {
  local limit="$1"
  shift
  local guard=()
  if command -v timeout >/dev/null 2>&1; then guard=(timeout --kill-after=1 "$limit"); fi
  PGOPTIONS="-c statement_timeout=$((limit * 1000))" ${guard[@]+"${guard[@]}"} \
    psql --host 127.0.0.1 --username postgres --dbname postgres "$@"
}

# Disable crash durability and background autovacuum on the disposable CI
# Postgres container (tmpfs). Autovacuum holds ShareUpdateExclusiveLock on hot
# tables, which LOCK TABLE ... IN ACCESS EXCLUSIVE MODE NOWAIT does not cancel.
bounded_psql "${PG_PROBE_TIMEOUT:-5}" -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM SET fsync = off" \
  -c "ALTER SYSTEM SET synchronous_commit = off" \
  -c "ALTER SYSTEM SET full_page_writes = off" \
  -c "ALTER SYSTEM SET autovacuum = off" \
  -c "SELECT pg_reload_conf()"

# pg_reload_conf() only signals the postmaster, so poll until every setting
# reads off, within one overall deadline that also caps each probe. Fail before
# loading the template DB rather than quietly running the whole suite with
# durability still on.
pg_settings_summary=""
pg_settings_applied=false
pg_poll_timeout="${PG_TUNING_TIMEOUT:-15}"
pg_poll_deadline=$((SECONDS + pg_poll_timeout))
for ((attempt = 1; attempt <= ${PG_TUNING_ATTEMPTS:-30}; attempt++)); do
  pg_remaining=$((pg_poll_deadline - SECONDS))
  if (( pg_remaining <= 0 )); then break; fi
  pg_probe_limit="${PG_PROBE_TIMEOUT:-5}"
  if (( pg_remaining < pg_probe_limit )); then pg_probe_limit="$pg_remaining"; fi
  pg_settings_summary="$(bounded_psql "$pg_probe_limit" -At -v ON_ERROR_STOP=1 \
    -c "SELECT format('fsync=%s synchronous_commit=%s full_page_writes=%s autovacuum=%s', current_setting('fsync'), current_setting('synchronous_commit'), current_setting('full_page_writes'), current_setting('autovacuum'))")" || true
  if [[ "$pg_settings_summary" == "fsync=off synchronous_commit=off full_page_writes=off autovacuum=off" ]]; then
    pg_settings_applied=true
    break
  fi
  sleep "${PG_TUNING_INTERVAL:-0.5}"
done
if [[ "$pg_settings_applied" != "true" ]]; then
  echo "::error::CI Postgres tuning did not apply within ${pg_poll_timeout}s (last read: ${pg_settings_summary:-<none>}); expected fsync=off synchronous_commit=off full_page_writes=off autovacuum=off." >&2
  exit 1
fi
echo "CI Postgres settings: ${pg_settings_summary}"

# Load schema, integrity guards, and RLS policies once into the template DB.
t_schema=$SECONDS
createdb --host 127.0.0.1 --username postgres "$template_db"

DATABASE_URL="$template_url" \
TEST_DATABASE_URL="$template_url" \
TEST_STORAGE_ROOT="$PWD/tmp/quality-storage-template" \
  bundle exec rails db:schema:load db:integrity
echo "Loaded template DB schema and integrity guards in $((SECONDS - t_schema))s"

# Ensure no lingering backend holds the template DB before cloning sequentially.
bounded_psql 30 -v ON_ERROR_STOP=1 \
  -c "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE datname = '${template_db}' AND pid <> pg_backend_pid()"

t_clone=$SECONDS
for ((shard = first_shard; shard <= last_shard; shard++)); do
  createdb --host 127.0.0.1 --username postgres --template "$template_db" "cornerstone_payroll_ci_${shard}_test"
done
echo "Cloned ${RSPEC_WORKERS} worker DBs (shards ${first_shard}..${last_shard} of ${total_shards}) in $((SECONDS - t_clone))s"

# Collect one full-suite --dry-run inventory per runner group and reuse it across workers.
mkdir -p "$results_dir"
t_inv=$SECONDS
DATABASE_URL="$template_url" \
TEST_DATABASE_URL="$template_url" \
TEST_STORAGE_ROOT="$PWD/tmp/quality-storage-template" \
RLS_CONTEXT_GUARD_MODE=raise \
  python3 ../.github/scripts/quality_rspec.py inventory \
    --output "$inventory_path" \
    --database "$template_db"
echo "Collected single --dry-run inventory in $((SECONDS - t_inv))s"

t_workers=$SECONDS
for ((shard = first_shard; shard <= last_shard; shard++)); do
  (
    export DATABASE_URL="postgres://postgres:postgres@127.0.0.1:5432/cornerstone_payroll_ci_${shard}_test"
    export TEST_DATABASE_URL="$DATABASE_URL"
    export TEST_STORAGE_ROOT="$PWD/tmp/quality-storage-$shard"
    RLS_CONTEXT_GUARD_MODE=raise python3 ../.github/scripts/quality_rspec.py run \
      --shard "$shard" \
      --count "$total_shards" \
      --directory "$results_dir" \
      --timings "$timings_path" \
      --inventory "$inventory_path"
  ) &
  pids+=("$!")
done

# Wait for every worker, including when an earlier worker failed.
status=0
for pid in "${pids[@]}"; do
  wait "$pid" || status=1
done
echo "Finished group ${RSPEC_GROUP}/${RSPEC_GROUPS} workers (shards ${first_shard}..${last_shard}) in $((SECONDS - t_workers))s (status=${status})"
exit "$status"
