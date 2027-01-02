#!/usr/bin/env bash
# Safe update of the containerized self-host install:
#   1. Takes a fresh encrypted backup first (backup.sh).
#   2. Builds the candidate API image and staged web bundles.
#   3. Rehearses migrations, RLS enforcement, and encryption decryption on a
#      disposable restored copy before touching the live database or containers.
#   4. Updates live containers and prints rollback instructions.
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

validate_common_settings
require_cmd openssl curl awk grep sed tr python3
detect_engine
load_secrets

[[ -f "$SELF_HOST_STATE_DIR/installed-commit" ]] ||
  die "no existing install found in $SELF_HOST_STATE_DIR (run install.sh first)"
[[ -f "$CERT_PATH" ]] ||
  die "missing backup recipient certificate: $CERT_PATH (update.sh refuses to run without taking an encrypted backup first)"
if [[ -n "$BACKUP_KEY" && ! -f "$BACKUP_KEY" ]]; then
  die "backup key file not found: $BACKUP_KEY"
fi

clerk_mode="$(tr -d '[:space:]' <"$SELF_HOST_STATE_DIR/clerk-mode")"
[[ "$clerk_mode" == "real" || "$clerk_mode" == "stub" ]] || die "corrupt clerk-mode in $SELF_HOST_STATE_DIR"
SELF_HOST_CLERK_MODE="$clerk_mode"

prev_commit="$(cat "$SELF_HOST_STATE_DIR/installed-commit")"
new_commit="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
short_sha="$(printf '%s' "$new_commit" | cut -c1-12)"
candidate_image="${COMPOSE_PROJECT_NAME}-api:candidate-${short_sha}"
previous_image="${COMPOSE_PROJECT_NAME}-api:previous"

rehearsal_db="cornerstone_rehearsal_$(date -u +%Y%m%d%H%M%S)"
rehearsal_env="$SELF_HOST_STATE_DIR/env/rehearsal.env"
stage_web="$SELF_HOST_STATE_DIR/web/.staging-${short_sha}"

cleanup() {
  rm -f "$rehearsal_env"
  rm -rf "$stage_web"
  if pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$rehearsal_db'" >/dev/null 2>&1; then
    pg_exec_super -d postgres -c "DROP DATABASE IF EXISTS $rehearsal_db WITH (FORCE);" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

started="$SECONDS"

# 1. Pre-update encrypted backup.
log "step 1/4: taking pre-update encrypted backup"
backup_out="$("$SCRIPT_DIR/backup.sh" --cert "$CERT_PATH")"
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
  "$SCRIPT_DIR/restore.sh" --backup "$backup_dir" --key "$BACKUP_KEY" \
    --database "$rehearsal_db" --create-database --skip-storage
else
  pg_exec_super -d postgres -c "CREATE DATABASE $rehearsal_db OWNER $DB_OWNER;" >/dev/null
  pg_exec_super -d "$rehearsal_db" -c "ALTER SCHEMA public OWNER TO $DB_OWNER;" >/dev/null
  pg_c="$(service_container postgres)"
  "$ENGINE" exec -i -e "PGPASSWORD=$SH_OWNER_PASSWORD" -e "PGOPTIONS=-c default_transaction_read_only=on" "$pg_c" \
    pg_dump --format=custom --no-password -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$DB_NAME" \
    | "$ENGINE" exec -i -e "PGPASSWORD=$SH_OWNER_PASSWORD" "$pg_c" \
      pg_restore --no-owner --role="$DB_OWNER" --exit-on-error -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$rehearsal_db"
  emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$rehearsal_db" -1 -f - >/dev/null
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
log "step 4/4: applying update to live database and services"
for svc in worker employee-api staff-api; do
  "$ENGINE" stop -t 15 "$(service_container "$svc")" >/dev/null || true
done

"$ENGINE" tag "$SELF_HOST_API_IMAGE" "$previous_image"
"$ENGINE" tag "$candidate_image" "$SELF_HOST_API_IMAGE"

maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails db:safe_prepare
ensure_auxiliary_schemas "$SELF_HOST_API_IMAGE" "$maint_env"
emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$DB_NAME" -1 -f - >/dev/null
run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:install
run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:enforce BATCH_PAUSE=0

# Swap web bundles and regenerate nginx.conf.
for surface in staff employee; do
  target="$SELF_HOST_STATE_DIR/web/$surface"
  rm -rf "${target}.prev"
  cp -a "$target" "${target}.prev"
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

"$ENGINE" exec "$(service_container nginx)" nginx -s reload

compose up -d --force-recreate staff-api employee-api worker

wait_until "staff-api /up" 120 curl_https "api.${SELF_HOST_ROOT_DOMAIN}" "/up"
wait_until "employee-api /up" 120 curl_https "employee-api.${SELF_HOST_ROOT_DOMAIN}" "/up"
wait_until "worker heartbeat (/health/dependencies)" 180 bash -c "
  curl --silent --show-error --fail \
    --cacert '$SELF_HOST_STATE_DIR/certs/ca-bundle.pem' \
    --resolve 'employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}:127.0.0.1' \
    'https://employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}/health/dependencies' \
    | grep -q '\"status\":\"ok\"'
"

printf '%s\n' "$new_commit" >"$SELF_HOST_STATE_DIR/installed-commit"
chmod 600 "$SELF_HOST_STATE_DIR/installed-commit"

elapsed=$((SECONDS - started))
cat <<EOF
[self-host] update complete in ${elapsed}s (${prev_commit} -> ${new_commit})
[self-host] pre-update backup: ${backup_dir}
[self-host] rollback instructions:
  1. Stop app services:  ${ENGINE} stop \$(${ENGINE} ps -q --filter label=com.docker.compose.project=${COMPOSE_PROJECT_NAME})
  2. Restore prior API image:  ${ENGINE} tag ${previous_image} ${SELF_HOST_API_IMAGE}
  3. Restore prior web builds: cp -a ${SELF_HOST_STATE_DIR}/web/staff.prev/. ${SELF_HOST_STATE_DIR}/web/staff/ && cp -a ${SELF_HOST_STATE_DIR}/web/employee.prev/. ${SELF_HOST_STATE_DIR}/web/employee/
  4. If migrations changed data/schema, create a fresh empty database and run:
       ops/self-host/restore.sh --backup ${backup_dir} --key /path/to/offline-backup-key.pem --database ${DB_NAME} --create-database
  5. Start services again: ops/self-host/install.sh --skip-build
EOF
