#!/usr/bin/env bash
# Safe update of the containerized self-host install:
#   1. Reuses installed domain, port, Clerk mode, offline, and MFA settings.
#   2. Takes an early encrypted backup, builds candidate API + web bundles, and
#      rehearses migrations, RLS enforcement, and encryption on a restored copy.
#   3. Snapshots the known-good image/web bundles, stops the 3 app containers,
#      and takes a final post-stop encrypted backup so rollback loses zero work
#      from the build/rehearsal window.
#   4. Updates live DB, web assets, Nginx, and app containers with atomic
#      phase-marker tracking and signal traps; prints one rollback.sh command.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/update.sh [--cert PATH] [--backup-key PATH]

Options:
  --cert PATH         Backup recipient certificate PEM (default: BACKUP_CERT_FILE)
  --backup-key PATH   Optional private key PEM to rehearse restore directly from
                      the encrypted backup. When omitted, backup.sh still writes
                      the encrypted backup and rehearsal restores from an in-DB
                      stream copy so the private key never needs to be on the server.
EOF
}

CERT_PATH="$BACKUP_CERT_FILE"
BACKUP_KEY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cert) CERT_PATH="${2:-}"; shift 2 ;;
    --backup-key) BACKUP_KEY="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

require_cmd openssl curl awk grep sed tr python3 mktemp
detect_engine
acquire_state_lock
load_secrets

[[ -f "$SELF_HOST_STATE_DIR/installed-commit" ]] ||
  die "no existing install found in $(sh_quote "$SELF_HOST_STATE_DIR") (run install.sh first)"

rb_state_file="$SELF_HOST_STATE_DIR/rollback-in-progress"
if [[ -f "$rb_state_file" ]]; then
  print_rollback_marker_guidance "$rb_state_file"
  die "an unfinished rollback marker exists; finish it with the command printed above"
fi

in_progress_file="$SELF_HOST_STATE_DIR/update-in-progress"
if [[ -f "$in_progress_file" ]]; then
  print_update_marker_guidance "$in_progress_file"
  die "a previous update did not finish; follow the next_command printed above"
fi

load_installed_settings strict
validate_common_settings

[[ -f "$CERT_PATH" ]] ||
  die "missing backup recipient certificate: $(sh_quote "$CERT_PATH") (update.sh refuses to run without taking an encrypted backup first)"
if [[ -n "$BACKUP_KEY" && ! -f "$BACKUP_KEY" ]]; then
  die "backup key file not found: $(sh_quote "$BACKUP_KEY")"
fi

clerk_mode="$SELF_HOST_CLERK_MODE"
prev_commit="$(tr -d '[:space:]' <"$SELF_HOST_STATE_DIR/installed-commit")"
new_commit="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
short_sha="$(printf '%s' "$new_commit" | cut -c1-12)"
candidate_image="${COMPOSE_PROJECT_NAME}-api:candidate-${short_sha}"
previous_image="${COMPOSE_PROJECT_NAME}-api:previous"

rehearsal_db="cornerstone_rehearsal_$(date -u +%Y%m%d%H%M%S)"
rehearsal_env="$SELF_HOST_STATE_DIR/env/rehearsal.env"
stage_web="$SELF_HOST_STATE_DIR/web/.staging-${short_sha}"
update_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
active_backup_dir=""
active_backup_time=""

LIVE_PHASE="init"
stopped_app_containers=()

make_pre_live_next_cmd() {
  printf 'git checkout %s && rm -f %s && COMPOSE_PROJECT_NAME=%s SELF_HOST_STATE_DIR=%s ops/self-host/install.sh --skip-build' \
    "$(sh_quote "$prev_commit")" \
    "$(sh_quote "$in_progress_file")" \
    "$(sh_quote "$COMPOSE_PROJECT_NAME")" \
    "$(sh_quote "$SELF_HOST_STATE_DIR")"
}

make_rollback_cmd() {
  local backup_time="$1"
  printf 'COMPOSE_PROJECT_NAME=%s SELF_HOST_STATE_DIR=%s ops/self-host/rollback.sh --key /path/to/backup-private-key.pem --yes-lose-changes-since %s' \
    "$(sh_quote "$COMPOSE_PROJECT_NAME")" \
    "$(sh_quote "$SELF_HOST_STATE_DIR")" \
    "$(sh_quote "$backup_time")"
}

set_phase() {
  local phase="$1" next_cmd="$2"
  LIVE_PHASE="$phase"
  write_update_marker \
    "$in_progress_file" \
    "$phase" \
    "$update_started_at" \
    "$prev_commit" \
    "$new_commit" \
    "$active_backup_dir" \
    "$active_backup_time" \
    "$next_cmd"
}

run_backup_child() {
  COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
  SELF_HOST_STATE_DIR="$SELF_HOST_STATE_DIR" \
  SELF_HOST_ROOT_DOMAIN="$SELF_HOST_ROOT_DOMAIN" \
  SELF_HOST_HTTPS_PORT="$SELF_HOST_HTTPS_PORT" \
  SELF_HOST_CLERK_MODE="$SELF_HOST_CLERK_MODE" \
  SELF_HOST_OFFLINE="$SELF_HOST_OFFLINE" \
  "$SCRIPT_DIR/backup.sh" --cert "$CERT_PATH"
}

cleanup() {
  local status=$?
  set +e
  if ((status == 0)) && [[ "$LIVE_PHASE" != "done" || -n "${SELF_HOST_INTERRUPTED_SIGNAL:-}" ]]; then
    status=1
  fi

  # Handle recovery messages and service restarts FIRST so no later cleanup
  # error can ever cut off recovery output or leave apps down.
  if ((status != 0)); then
    case "$LIVE_PHASE" in
      init|pre_backup|building|rehearsing|snapshotting|stopping_apps|final_backup)
        local idx restart_ok=true
        for ((idx = ${#stopped_app_containers[@]} - 1; idx >= 0; idx--)); do
          if ! "$ENGINE" start "${stopped_app_containers[$idx]}" >/dev/null 2>&1 9>&-; then
            log "WARNING: failed to restart stopped container ${stopped_app_containers[$idx]}"
            restart_ok=false
          fi
        done
        if [[ "$restart_ok" == true ]]; then
          rm -f "$in_progress_file" || true
          log "update aborted during pre-live phase '${LIVE_PHASE}'; old release remains running and marker was cleared"
        else
          log "ERROR: update aborted during '${LIVE_PHASE}' and some app containers could not be restarted; keeping marker"
          print_update_marker_guidance "$in_progress_file"
        fi
        ;;
      migrating_live|swapped_web|starting_apps)
        log "ERROR: update failed during live phase '${LIVE_PHASE}'; preserving ${previous_image}, web/*.prev, and marker $(sh_quote "$in_progress_file")"
        print_update_marker_guidance "$in_progress_file"
        ;;
    esac
  fi

  # Non-fatal temporary cleanup LAST.
  rm -f "$rehearsal_env" 2>/dev/null || true
  rm -rf "$stage_web" 2>/dev/null || true
  if pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$rehearsal_db'" >/dev/null 2>&1; then
    pg_exec_super -d postgres -c "DROP DATABASE IF EXISTS $rehearsal_db WITH (FORCE);" >/dev/null 2>&1 || true
  fi
  release_fallback_lock || true
}
trap cleanup EXIT
trap 'self_host_handle_signal update INT "$LIVE_PHASE"' INT
trap 'self_host_handle_signal update TERM "$LIVE_PHASE"' TERM
trap 'self_host_handle_signal update HUP "$LIVE_PHASE"' HUP

started="$SECONDS"

# 1. Early encrypted backup for rehearsal (live stack still untouched).
set_phase "pre_backup" "$(make_pre_live_next_cmd)"
log "step 1/4: taking pre-update encrypted backup for rehearsal"
early_backup_out="$(run_backup_child)"
printf '%s\n' "$early_backup_out"
early_backup_dir="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["backup_dir"])' "$early_backup_out")"
[[ -d "$early_backup_dir" ]] || die "backup.sh did not report a valid backup_dir"
active_backup_dir="$early_backup_dir"
active_backup_time="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["created_at"])' "$early_backup_dir/manifest.json")"

# 2. Build candidate API image and staged web bundles without touching live services.
set_phase "building" "$(make_pre_live_next_cmd)"
log "step 2/4: building candidate API image ($candidate_image) and web bundles"
"$ENGINE" build -f "$API_DIR/Dockerfile" -t "$candidate_image" "$API_DIR"

publishable="$(awk -F= '$1=="CLERK_PUBLISHABLE_KEY"{print $2; exit}' "$SELF_HOST_STATE_DIR/env/common.env")"
[[ -n "$publishable" ]] || die "could not read CLERK_PUBLISHABLE_KEY from $(sh_quote "$SELF_HOST_STATE_DIR/env/common.env")"

mkdir -p "$stage_web/staff" "$stage_web/employee"
chmod 755 "$stage_web" "$stage_web/staff" "$stage_web/employee"
npm_cache_vol="$(volume_name npm_cache)"
# shellcheck disable=SC2016
"$ENGINE" run --rm \
  -e "NODE_OPTIONS=--max-old-space-size=4096" \
  -e "PUBLISHABLE_KEY=${publishable}" \
  -e "STAFF_API_URL=${API_ORIGIN}/api/v1" \
  -e "EMPLOYEE_API_URL=${EMPLOYEE_API_ORIGIN}/api/v1" \
  -e "ROOT_DOMAIN=${SELF_HOST_ROOT_DOMAIN}" \
  -v "$WEB_DIR:/src:ro" \
  -v "$npm_cache_vol:/npm-cache" \
  -v "$stage_web/staff:/out-staff" \
  -v "$stage_web/employee:/out-employee" \
  "$NODE_BUILD_IMAGE" \
  sh -eu -c '
    mkdir -p /work
    cp -a /src/. /work/
    rm -rf /work/node_modules /work/dist
    cd /work
    npm ci --cache /npm-cache --no-audit --no-fund
    VITE_APP_SURFACE=staff \
      VITE_API_URL="$STAFF_API_URL" \
      VITE_AUTH_ENABLED=true \
      DEPLOYMENT_ENV=local \
      VITE_DEPLOYMENT_ENV=local \
      VITE_TENANT_ROOT_DOMAIN="$ROOT_DOMAIN" \
      VITE_PUBLIC_POSTHOG_ENABLED=false \
      VITE_CLERK_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
      npm run build
    cp -a /work/dist/. /out-staff/
    chmod -R a+rX /out-staff

    rm -rf /work/dist
    VITE_APP_SURFACE=employee \
      VITE_API_URL="$EMPLOYEE_API_URL" \
      VITE_AUTH_ENABLED=true \
      DEPLOYMENT_ENV=local \
      VITE_DEPLOYMENT_ENV=local \
      VITE_TENANT_ROOT_DOMAIN="$ROOT_DOMAIN" \
      VITE_PUBLIC_POSTHOG_ENABLED=false \
      VITE_CLERK_PUBLISHABLE_KEY="$PUBLISHABLE_KEY" \
      npm run build
    cp -a /work/dist/. /out-employee/
    chmod -R a+rX /out-employee
  '

# 3. Rehearse migrations on a restored copy before touching live.
set_phase "rehearsing" "$(make_pre_live_next_cmd)"
log "step 3/4: rehearsing migrations on restored copy ($rehearsal_db)"
if [[ -n "$BACKUP_KEY" ]]; then
  COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
  SELF_HOST_STATE_DIR="$SELF_HOST_STATE_DIR" \
  SELF_HOST_ROOT_DOMAIN="$SELF_HOST_ROOT_DOMAIN" \
  SELF_HOST_HTTPS_PORT="$SELF_HOST_HTTPS_PORT" \
  SELF_HOST_CLERK_MODE="$SELF_HOST_CLERK_MODE" \
  SELF_HOST_OFFLINE="$SELF_HOST_OFFLINE" \
  "$SCRIPT_DIR/restore.sh" --backup "$early_backup_dir" --key "$BACKUP_KEY" \
    --database "$rehearsal_db" --create-database --skip-storage --skip-role-grants
else
  pg_exec_super -d postgres -c "CREATE DATABASE $rehearsal_db OWNER $DB_OWNER;" >/dev/null
  pg_exec_super -d "$rehearsal_db" -c "ALTER SCHEMA public OWNER TO $DB_OWNER;" >/dev/null
  pg_c="$(service_container postgres)"
  PGPASSWORD="$SH_OWNER_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD -e "PGOPTIONS=-c default_transaction_read_only=on" "$pg_c" \
    pg_dump --format=custom --no-password -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$DB_NAME" \
    | PGPASSWORD="$SH_OWNER_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD "$pg_c" \
      pg_restore --no-owner --role="$DB_OWNER" --exit-on-error -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$rehearsal_db"
fi

sed "s|/${DB_NAME}\$|/${rehearsal_db}|g" "$SELF_HOST_STATE_DIR/env/maint.env" >"$rehearsal_env"
chmod 600 "$rehearsal_env"

run_rails_maint "$candidate_image" "$rehearsal_env" bundle exec rails db:safe_prepare
ensure_auxiliary_schemas "$candidate_image" "$rehearsal_env"
emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$rehearsal_db" -1 -f - >/dev/null
run_rails_maint "$candidate_image" "$rehearsal_env" bundle exec rails rls:install
run_rails_maint "$candidate_image" "$rehearsal_env" bundle exec rails rls:enforce BATCH_PAUSE=0
rehearsal_rls="$(run_rails_maint "$candidate_image" "$rehearsal_env" bundle exec rails rls:status)"
grep -q '"phase": "enforced"' <<<"$rehearsal_rls" || die "rehearsal RLS status was not enforced; live stack untouched"
run_rails_maint "$candidate_image" "$rehearsal_env" bundle exec rails runner 'abort("EncryptedDataReadiness failed") unless EncryptedDataReadiness.verify!'

log "rehearsal passed on $rehearsal_db; dropping rehearsal database"
pg_exec_super -d postgres -c "DROP DATABASE IF EXISTS $rehearsal_db WITH (FORCE);" >/dev/null

# 4. Apply update to live services.
log "step 4/4: snapshotting previous release, stopping app services, and taking final rollback backup"

# Snapshot the known-good image and web bundles BEFORE stopping apps or
# mutating live state. A failure here (e.g., full disk or bad tag) leaves the
# old release running and clears the marker.
set_phase "snapshotting" "$(make_pre_live_next_cmd)"
prev_image_id="$("$ENGINE" image inspect -f '{{.Id}}' "$SELF_HOST_API_IMAGE" 9>&-)"
[[ -n "$prev_image_id" ]] || die "could not inspect image ID of $SELF_HOST_API_IMAGE"
"$ENGINE" tag "$SELF_HOST_API_IMAGE" "$previous_image" 9>&-
for surface in staff employee; do
  target="$SELF_HOST_STATE_DIR/web/$surface"
  rm -rf "${target}.prev"
  cp -a "$target" "${target}.prev"
  printf '%s\n' "$prev_commit" >"${target}.prev/.snapshot-commit"
done
prev_meta_tmp="$(mktemp "$SELF_HOST_STATE_DIR/previous-release.env.XXXXXX")"
{
  printf "PREV_SNAPSHOT_COMMIT=%q\n" "$prev_commit"
  printf "PREV_SNAPSHOT_IMAGE_ID=%q\n" "$prev_image_id"
} >"$prev_meta_tmp"
chmod 600 "$prev_meta_tmp"
mv -f "$prev_meta_tmp" "$SELF_HOST_STATE_DIR/previous-release.env"

set_phase "stopping_apps" "$(make_pre_live_next_cmd)"
for svc in worker employee-api staff-api; do
  cid="$(find_service_container_strict "$svc")"
  if [[ -n "$cid" ]] && container_running "$cid"; then
    # Record BEFORE stopping so an interruption mid-stop still restarts it.
    stopped_app_containers+=("$cid")
    "$ENGINE" stop -t 15 "$cid" >/dev/null 9>&-
  fi
done

# Take the authoritative rollback backup AFTER apps have stopped so nothing
# entered during the build/rehearsal window can be lost on rollback.
set_phase "final_backup" "$(make_pre_live_next_cmd)"
log "taking post-stop authoritative rollback backup (all app services stopped)"
final_backup_out="$(run_backup_child)"
printf '%s\n' "$final_backup_out"
final_backup_dir="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["backup_dir"])' "$final_backup_out")"
[[ -d "$final_backup_dir" ]] || die "post-stop backup.sh did not report a valid backup_dir"
active_backup_dir="$final_backup_dir"
active_backup_time="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["created_at"])' "$final_backup_dir/manifest.json")"

rollback_cmd="$(make_rollback_cmd "$active_backup_time")"

# Run live migrations with candidate_image BEFORE retagging :current.
set_phase "migrating_live" "$rollback_cmd"
maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails db:safe_prepare
ensure_auxiliary_schemas "$candidate_image" "$maint_env"
emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$DB_NAME" -1 -f - >/dev/null
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails rls:install
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails rls:enforce BATCH_PAUSE=0

set_phase "swapped_web" "$rollback_cmd"
for surface in staff employee; do
  target="$SELF_HOST_STATE_DIR/web/$surface"
  find "$target" -mindepth 1 -delete
  cp -a "$stage_web/$surface/." "$target/"
done

render_nginx_conf \
  "$SELF_HOST_STATE_DIR/nginx/nginx.conf" \
  "$SELF_HOST_STATE_DIR/web/staff/_headers" \
  "$SELF_HOST_STATE_DIR/web/employee/_headers" \
  "$SELF_HOST_STATE_DIR/web/employee/_redirects" \
  "$SELF_HOST_ROOT_DOMAIN" \
  "$SELF_HOST_HTTPS_PORT" \
  "$clerk_mode"

nginx_c="$(service_container nginx)"
"$ENGINE" exec "$nginx_c" nginx -t >/dev/null 9>&-
"$ENGINE" exec "$nginx_c" nginx -s reload 9>&-

set_phase "starting_apps" "$rollback_cmd"
"$ENGINE" tag "$candidate_image" "$SELF_HOST_API_IMAGE"
compose up -d --force-recreate staff-api employee-api worker

wait_until "staff-api /up" 120 curl_https "api.${SELF_HOST_ROOT_DOMAIN}" "/up"
wait_until "employee-api /up" 120 curl_https "employee-api.${SELF_HOST_ROOT_DOMAIN}" "/up"
# shellcheck disable=SC2016
wait_until "worker heartbeat (/health/dependencies)" 180 bash -c '
  curl --silent --show-error --fail --connect-timeout 5 --max-time 10 \
    --cacert "$1/certs/ca-bundle.pem" \
    --resolve "employee-api.$2:$3:127.0.0.1" \
    "https://employee-api.$2:$3/health/dependencies" \
    | grep -q "\"status\":\"ok\""
' _ "$SELF_HOST_STATE_DIR" "$SELF_HOST_ROOT_DOMAIN" "$SELF_HOST_HTTPS_PORT"

# Stay in the live phase until last-update.env and installed-commit are saved
# and the update-in-progress marker is removed, so any failure here still prints
# rollback guidance.
last_upd_tmp="$(mktemp "$SELF_HOST_STATE_DIR/last-update.env.XXXXXX")"
{
  printf "PREV_COMMIT=%q\n" "$prev_commit"
  printf "TARGET_COMMIT=%q\n" "$new_commit"
  printf "BACKUP_DIR=%q\n" "$active_backup_dir"
  printf "BACKUP_CREATED_AT=%q\n" "$active_backup_time"
  printf "COMPLETED_AT=%q\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$last_upd_tmp"
chmod 600 "$last_upd_tmp"
mv -f "$last_upd_tmp" "$SELF_HOST_STATE_DIR/last-update.env"

commit_tmp="$(mktemp "$SELF_HOST_STATE_DIR/installed-commit.XXXXXX")"
printf '%s\n' "$new_commit" >"$commit_tmp"
chmod 600 "$commit_tmp"
mv -f "$commit_tmp" "$SELF_HOST_STATE_DIR/installed-commit"
rm -f "$in_progress_file"

LIVE_PHASE="done"

elapsed=$((SECONDS - started))
printf '[self-host] update complete in %ss (%s -> %s)\n' "$elapsed" "$prev_commit" "$new_commit"
printf '[self-host] rollback backup (post-stop): %s (created_at=%s)\n' "$(sh_quote "$active_backup_dir")" "$active_backup_time"
printf '[self-host] to roll back to the previous release, run:\n  %s\n' "$rollback_cmd"
