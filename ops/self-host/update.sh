#!/usr/bin/env bash
# Safe update of the containerized self-host install:
#   1. Reuses installed domain, port, Clerk mode, and offline setting.
#   2. Takes a fresh point-in-time encrypted backup first (backup.sh).
#   3. Builds the candidate API image and staged web bundles.
#   4. Rehearses migrations, RLS enforcement, and encryption decryption on a
#      disposable restored copy before touching the live database or containers.
#   5. Applies live migrations with phase-aware failure recovery, preserving
#      the last known-good image and web bundles until health checks pass, and
#      always prints executable rollback instructions.
set -euo pipefail

# Capture explicit caller overrides before common.sh fills defaults.
CALLER_ROOT_DOMAIN="${SELF_HOST_ROOT_DOMAIN:-}"
CALLER_HTTPS_PORT="${SELF_HOST_HTTPS_PORT:-}"
CALLER_CLERK_MODE="${SELF_HOST_CLERK_MODE:-}"
CALLER_OFFLINE="${SELF_HOST_OFFLINE:-}"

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

# Load installed settings from install.env (falling back to env/common.env and
# clerk-mode for installs created before install.env existed).
load_installed_settings() {
  local install_env="$SELF_HOST_STATE_DIR/install.env"
  local common_env="$SELF_HOST_STATE_DIR/env/common.env"
  local inst_domain="" inst_port="" inst_mode="" inst_offline="false"

  if [[ -f "$install_env" ]]; then
    # shellcheck disable=SC1090
    source "$install_env"
    inst_domain="${INSTALLED_ROOT_DOMAIN:-}"
    inst_port="${INSTALLED_HTTPS_PORT:-}"
    inst_mode="${INSTALLED_CLERK_MODE:-}"
    inst_offline="${INSTALLED_OFFLINE:-false}"
  fi
  if [[ -z "$inst_domain" && -f "$common_env" ]]; then
    inst_domain="$(awk -F= '$1=="TENANT_ROOT_DOMAIN"{print $2; exit}' "$common_env")"
  fi
  if [[ -z "$inst_port" && -f "$common_env" ]]; then
    inst_port="$(awk -F= '$1=="LOCAL_HTTPS_PORT"{print $2; exit}' "$common_env")"
  fi
  if [[ -z "$inst_mode" && -f "$SELF_HOST_STATE_DIR/clerk-mode" ]]; then
    inst_mode="$(tr -d '[:space:]' <"$SELF_HOST_STATE_DIR/clerk-mode")"
  fi

  [[ -n "$inst_domain" && -n "$inst_port" && -n "$inst_mode" ]] ||
    die "could not determine installed domain, port, or clerk mode from $SELF_HOST_STATE_DIR"

  if [[ -n "$CALLER_ROOT_DOMAIN" && "$CALLER_ROOT_DOMAIN" != "$inst_domain" ]]; then
    die "SELF_HOST_ROOT_DOMAIN ($CALLER_ROOT_DOMAIN) differs from installed domain ($inst_domain)"
  fi
  if [[ -n "$CALLER_HTTPS_PORT" && "$CALLER_HTTPS_PORT" != "$inst_port" ]]; then
    die "SELF_HOST_HTTPS_PORT ($CALLER_HTTPS_PORT) differs from installed port ($inst_port)"
  fi
  if [[ -n "$CALLER_CLERK_MODE" && "$CALLER_CLERK_MODE" != "$inst_mode" ]]; then
    die "SELF_HOST_CLERK_MODE ($CALLER_CLERK_MODE) differs from installed mode ($inst_mode)"
  fi
  if [[ -n "$CALLER_OFFLINE" && "$CALLER_OFFLINE" != "$inst_offline" ]]; then
    die "SELF_HOST_OFFLINE ($CALLER_OFFLINE) differs from installed setting ($inst_offline)"
  fi

  SELF_HOST_ROOT_DOMAIN="$inst_domain"
  SELF_HOST_HTTPS_PORT="$inst_port"
  SELF_HOST_CLERK_MODE="$inst_mode"
  SELF_HOST_OFFLINE="$inst_offline"
  refresh_origins
}

require_cmd openssl curl awk grep sed tr python3
detect_engine
load_secrets

[[ -f "$SELF_HOST_STATE_DIR/installed-commit" ]] ||
  die "no existing install found in $SELF_HOST_STATE_DIR (run install.sh first)"

in_progress_file="$SELF_HOST_STATE_DIR/update-in-progress"
if [[ -f "$in_progress_file" ]]; then
  cat "$in_progress_file" >&2
  die "a previous live update did not finish (marker: $in_progress_file); resolve or roll back before retrying"
fi

load_installed_settings
validate_common_settings

[[ -f "$CERT_PATH" ]] ||
  die "missing backup recipient certificate: $CERT_PATH (update.sh refuses to run without taking an encrypted backup first)"
if [[ -n "$BACKUP_KEY" && ! -f "$BACKUP_KEY" ]]; then
  die "backup key file not found: $BACKUP_KEY"
fi

clerk_mode="$SELF_HOST_CLERK_MODE"
prev_commit="$(cat "$SELF_HOST_STATE_DIR/installed-commit")"
new_commit="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
short_sha="$(printf '%s' "$new_commit" | cut -c1-12)"
candidate_image="${COMPOSE_PROJECT_NAME}-api:candidate-${short_sha}"
previous_image="${COMPOSE_PROJECT_NAME}-api:previous"

rehearsal_db="cornerstone_rehearsal_$(date -u +%Y%m%d%H%M%S)"
rehearsal_env="$SELF_HOST_STATE_DIR/env/rehearsal.env"
stage_web="$SELF_HOST_STATE_DIR/web/.staging-${short_sha}"
backup_dir=""

LIVE_PHASE="pre_live"
stopped_app_containers=()

print_rollback_instructions() {
  local storage_vol pg_c clerk_restart_note=""
  storage_vol="$(volume_name storage_data)"
  pg_c="$(service_container postgres 2>/dev/null || echo "${COMPOSE_PROJECT_NAME}_postgres_1")"
  if [[ "$clerk_mode" == "real" ]]; then
    clerk_restart_note="CLERK_SECRET_KEY=... CLERK_PUBLISHABLE_KEY=... CLERK_ISSUER=... SH_ADMIN_EMAIL=... SH_ADMIN_CLERK_ID=... "
  fi
  cat <<EOF
[self-host] rollback instructions (keeps nginx/postgres/redis running):
  1. Stop ONLY the 3 app containers (leave nginx, postgres, redis running):
       for s in worker employee-api staff-api; do c=\$(${ENGINE} ps -q --filter label=com.docker.compose.project=${COMPOSE_PROJECT_NAME} --filter label=com.docker.compose.service=\$s); [ -n "\$c" ] && ${ENGINE} stop -t 15 "\$c"; done
  2. Check out the previous revision so api/db/rls_runtime_role.sql matches the backup schema:
       git checkout ${prev_commit}
  3. Restore the previous API image and web bundles:
       ${ENGINE} tag ${previous_image} ${SELF_HOST_API_IMAGE}
       find ${SELF_HOST_STATE_DIR}/web/staff -mindepth 1 -delete && cp -a ${SELF_HOST_STATE_DIR}/web/staff.prev/. ${SELF_HOST_STATE_DIR}/web/staff/
       find ${SELF_HOST_STATE_DIR}/web/employee -mindepth 1 -delete && cp -a ${SELF_HOST_STATE_DIR}/web/employee.prev/. ${SELF_HOST_STATE_DIR}/web/employee/
  4. If live migrations ran, drop the database and recreate an empty storage volume, then restore:
       # Pass PGPASSWORD from ${SELF_HOST_STATE_DIR}/secrets.env (SH_PG_SUPER_PASSWORD) via environment:
       (source ${SELF_HOST_STATE_DIR}/secrets.env && PGPASSWORD="\$SH_PG_SUPER_PASSWORD" ${ENGINE} exec -e PGPASSWORD ${pg_c} psql -h 127.0.0.1 -U postgres -d postgres -c "DROP DATABASE IF EXISTS ${DB_NAME} WITH (FORCE);")
       for s in worker employee-api staff-api; do c=\$(${ENGINE} ps -aq --filter label=com.docker.compose.project=${COMPOSE_PROJECT_NAME} --filter label=com.docker.compose.service=\$s); [ -n "\$c" ] && ${ENGINE} rm -f "\$c"; done
       ${ENGINE} volume rm ${storage_vol} && ${ENGINE} volume create ${storage_vol}
       COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME} SELF_HOST_STATE_DIR=${SELF_HOST_STATE_DIR} SELF_HOST_ROOT_DOMAIN=${SELF_HOST_ROOT_DOMAIN} SELF_HOST_HTTPS_PORT=${SELF_HOST_HTTPS_PORT} SELF_HOST_CLERK_MODE=${clerk_mode} SELF_HOST_OFFLINE=${SELF_HOST_OFFLINE} \\
         ops/self-host/restore.sh --backup ${backup_dir:-<pre-update-backup-dir>} --key /path/to/offline-backup-key.pem --database ${DB_NAME} --create-database
  5. Clear any interrupted-update marker and start services with the original settings:
       rm -f ${in_progress_file}
       ${clerk_restart_note}COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME} SELF_HOST_STATE_DIR=${SELF_HOST_STATE_DIR} SELF_HOST_ROOT_DOMAIN=${SELF_HOST_ROOT_DOMAIN} SELF_HOST_HTTPS_PORT=${SELF_HOST_HTTPS_PORT} SELF_HOST_CLERK_MODE=${clerk_mode} SELF_HOST_OFFLINE=${SELF_HOST_OFFLINE} \\
         ops/self-host/install.sh --skip-build
EOF
}

cleanup() {
  local status=$?
  rm -f "$rehearsal_env"
  rm -rf "$stage_web"
  if pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$rehearsal_db'" >/dev/null 2>&1; then
    pg_exec_super -d postgres -c "DROP DATABASE IF EXISTS $rehearsal_db WITH (FORCE);" >/dev/null 2>&1 || true
  fi
  if ((status != 0)); then
    case "$LIVE_PHASE" in
      pre_live)
        log "update aborted during $LIVE_PHASE; live database and services were not modified"
        ;;
      stopped_apps)
        log "update failed before live migrations; restarting original app services"
        local idx
        for ((idx = ${#stopped_app_containers[@]} - 1; idx >= 0; idx--)); do
          "$ENGINE" start "${stopped_app_containers[$idx]}" >/dev/null 2>&1 || true
        done
        rm -f "$in_progress_file"
        ;;
      migrating_live|swapped_web|starting_apps)
        log "ERROR: update failed during live phase '$LIVE_PHASE'; preserving ${previous_image}, web/*.prev, and marker ${in_progress_file}"
        print_rollback_instructions >&2
        ;;
    esac
  fi
}
trap cleanup EXIT

started="$SECONDS"

# 1. Pre-update encrypted backup (passes loaded settings so backup matches install).
log "step 1/4: taking pre-update encrypted backup"
backup_out="$(
  COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
  SELF_HOST_STATE_DIR="$SELF_HOST_STATE_DIR" \
  SELF_HOST_ROOT_DOMAIN="$SELF_HOST_ROOT_DOMAIN" \
  SELF_HOST_HTTPS_PORT="$SELF_HOST_HTTPS_PORT" \
  SELF_HOST_CLERK_MODE="$SELF_HOST_CLERK_MODE" \
  SELF_HOST_OFFLINE="$SELF_HOST_OFFLINE" \
  "$SCRIPT_DIR/backup.sh" --cert "$CERT_PATH"
)"
printf '%s\n' "$backup_out"
backup_dir="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["backup_dir"])' "$backup_out")"
[[ -d "$backup_dir" ]] || die "backup.sh did not report a valid backup_dir"

# 2. Build candidate API image and staged web bundles without touching live services.
log "step 2/4: building candidate API image ($candidate_image) and web bundles"
"$ENGINE" build -f "$API_DIR/Dockerfile" -t "$candidate_image" "$API_DIR"

publishable="$(awk -F= '$1=="CLERK_PUBLISHABLE_KEY"{print $2; exit}' "$SELF_HOST_STATE_DIR/env/common.env")"
[[ -n "$publishable" ]] || die "could not read CLERK_PUBLISHABLE_KEY from $SELF_HOST_STATE_DIR/env/common.env"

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
log "step 3/4: rehearsing migrations on restored copy ($rehearsal_db)"
if [[ -n "$BACKUP_KEY" ]]; then
  COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
  SELF_HOST_STATE_DIR="$SELF_HOST_STATE_DIR" \
  SELF_HOST_ROOT_DOMAIN="$SELF_HOST_ROOT_DOMAIN" \
  SELF_HOST_HTTPS_PORT="$SELF_HOST_HTTPS_PORT" \
  SELF_HOST_CLERK_MODE="$SELF_HOST_CLERK_MODE" \
  SELF_HOST_OFFLINE="$SELF_HOST_OFFLINE" \
  "$SCRIPT_DIR/restore.sh" --backup "$backup_dir" --key "$BACKUP_KEY" \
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

# 4. Apply update to live services with phase tracking and preserved rollback target.
log "step 4/4: applying update to live database and services"
{
  printf "started_at=%s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf "previous_commit=%s\n" "$prev_commit"
  printf "target_commit=%s\n" "$new_commit"
  printf "backup_dir=%s\n" "$backup_dir"
} >"$in_progress_file"
chmod 600 "$in_progress_file"

# Snapshot the known-good image and web bundles once before mutating live state.
"$ENGINE" tag "$SELF_HOST_API_IMAGE" "$previous_image"
for surface in staff employee; do
  target="$SELF_HOST_STATE_DIR/web/$surface"
  rm -rf "${target}.prev"
  cp -a "$target" "${target}.prev"
done

LIVE_PHASE="stopped_apps"
for svc in worker employee-api staff-api; do
  cid="$(service_container "$svc" 2>/dev/null || true)"
  if [[ -n "$cid" ]] && container_running "$cid"; then
    "$ENGINE" stop -t 15 "$cid" >/dev/null
    stopped_app_containers+=("$cid")
  fi
done

# Run live migrations with candidate_image BEFORE retagging :current.
LIVE_PHASE="migrating_live"
maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails db:safe_prepare
ensure_auxiliary_schemas "$candidate_image" "$maint_env"
emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$DB_NAME" -1 -f - >/dev/null
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails rls:install
run_rails_maint "$candidate_image" "$maint_env" bundle exec rails rls:enforce BATCH_PAUSE=0

LIVE_PHASE="swapped_web"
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
"$ENGINE" exec "$nginx_c" nginx -t >/dev/null
"$ENGINE" exec "$nginx_c" nginx -s reload

LIVE_PHASE="starting_apps"
"$ENGINE" tag "$candidate_image" "$SELF_HOST_API_IMAGE"
compose up -d --force-recreate staff-api employee-api worker

wait_until "staff-api /up" 120 curl_https "api.${SELF_HOST_ROOT_DOMAIN}" "/up"
wait_until "employee-api /up" 120 curl_https "employee-api.${SELF_HOST_ROOT_DOMAIN}" "/up"
wait_until "worker heartbeat (/health/dependencies)" 180 bash -c "
  curl --silent --show-error --fail --connect-timeout 5 --max-time 10 \
    --cacert '$SELF_HOST_STATE_DIR/certs/ca-bundle.pem' \
    --resolve 'employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}:127.0.0.1' \
    'https://employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}/health/dependencies' \
    | grep -q '\"status\":\"ok\"'
"

LIVE_PHASE="done"
rm -f "$in_progress_file"
printf '%s\n' "$new_commit" >"$SELF_HOST_STATE_DIR/installed-commit"
chmod 600 "$SELF_HOST_STATE_DIR/installed-commit"

elapsed=$((SECONDS - started))
printf '[self-host] update complete in %ss (%s -> %s)\n' "$elapsed" "$prev_commit" "$new_commit"
printf '[self-host] pre-update backup: %s\n' "$backup_dir"
print_rollback_instructions
