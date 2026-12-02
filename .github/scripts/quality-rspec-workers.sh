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

# Disable crash durability on the disposable CI Postgres container (tmpfs).
psql --host 127.0.0.1 --username postgres --dbname postgres -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM SET fsync = off" \
  -c "ALTER SYSTEM SET synchronous_commit = off" \
  -c "ALTER SYSTEM SET full_page_writes = off" \
  -c "SELECT pg_reload_conf()"

# pg_reload_conf() only signals the postmaster, so poll until every setting
# reads off. Fail before loading the template DB rather than quietly running
# the whole suite with durability still on.
pg_settings_summary=""
pg_settings_applied=false
for ((attempt = 1; attempt <= ${PG_TUNING_ATTEMPTS:-20}; attempt++)); do
  pg_settings_summary="$(psql --host 127.0.0.1 --username postgres --dbname postgres -At -v ON_ERROR_STOP=1 \
    -c "SELECT format('fsync=%s synchronous_commit=%s full_page_writes=%s', current_setting('fsync'), current_setting('synchronous_commit'), current_setting('full_page_writes'))")" || true
  if [[ "$pg_settings_summary" == "fsync=off synchronous_commit=off full_page_writes=off" ]]; then
    pg_settings_applied=true
    break
  fi
  sleep "${PG_TUNING_INTERVAL:-0.5}"
done
if [[ "$pg_settings_applied" != "true" ]]; then
  echo "::error::CI Postgres tuning did not apply (last read: ${pg_settings_summary:-<none>}); expected fsync=off synchronous_commit=off full_page_writes=off." >&2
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
psql --host 127.0.0.1 --username postgres --dbname postgres -v ON_ERROR_STOP=1 \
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
