#!/usr/bin/env bash
# Roll back a failed, interrupted, or completed self-host update cleanly:
#   1. Reads rollback metadata from update-in-progress or last-update.env.
#   2. Explains in plain words what will be lost and requires exact
#      --yes-lose-changes-since <backup_time> confirmation before changing anything.
#   3. Proves the operator's private key opens BOTH encrypted backup archives
#      and SHA-256 digests match manifest.json BEFORE stopping any container or
#      changing any database/volume.
#   4. Stops the 3 app containers (keeping nginx/postgres/redis up), preserves
#      the current database by renaming it (<db>_before_rollback_<time>) and
#      copies current stored files to a kept volume (never deleting either).
#   5. Checks out the previous commit, restores the backup into the empty DB and
#      storage volume (verifying counts and EncryptedDataReadiness), restores
#      the previous API image and web bundles, starts apps, and checks health.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/rollback.sh --key PRIVATE_KEY_PEM --yes-lose-changes-since TIMESTAMP [--backup DIR]

Options:
  --key PATH                       Path to the offline backup private key PEM
  --yes-lose-changes-since STAMP   Required exact backup timestamp (manifest created_at)
                                   acknowledging that changes entered after that time
                                   will not be in the restored database/files
  --backup DIR                     Optional override backup directory (default: from marker/last-update.env)
EOF
}

KEY_PATH=""
CONFIRM_SINCE=""
OVERRIDE_BACKUP=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --key) KEY_PATH="${2:-}"; shift 2 ;;
    --yes-lose-changes-since) CONFIRM_SINCE="${2:-}"; shift 2 ;;
    --backup) OVERRIDE_BACKUP="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

require_cmd openssl curl awk grep sed tr python3 git mktemp
detect_engine
acquire_state_lock
load_secrets
load_installed_settings strict
validate_common_settings

in_progress_file="$SELF_HOST_STATE_DIR/update-in-progress"
last_update_file="$SELF_HOST_STATE_DIR/last-update.env"
rb_state_file="$SELF_HOST_STATE_DIR/rollback-in-progress"

PREV_COMMIT=""
TARGET_COMMIT=""
BACKUP_DIR=""
BACKUP_CREATED_AT=""

if [[ -f "$in_progress_file" ]]; then
  # shellcheck disable=SC1090,SC1091
  source "$in_progress_file"
elif [[ -f "$last_update_file" ]]; then
  # shellcheck disable=SC1090,SC1091
  source "$last_update_file"
else
  die "no rollback metadata found in $(sh_quote "$SELF_HOST_STATE_DIR") (neither update-in-progress nor last-update.env exists)"
fi

if [[ -n "$OVERRIDE_BACKUP" ]]; then
  BACKUP_DIR="$OVERRIDE_BACKUP"
fi

[[ -n "$PREV_COMMIT" && "$PREV_COMMIT" != "unknown" ]] ||
  die "cannot roll back: previous commit is unknown in rollback metadata"
[[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] ||
  die "cannot roll back: backup directory not found: $(sh_quote "${BACKUP_DIR:-<empty>}")"

manifest="$BACKUP_DIR/manifest.json"
db_cms="$BACKUP_DIR/database.dump.cms"
files_cms="$BACKUP_DIR/storage.tar.gz.cms"
[[ -f "$manifest" && -f "$db_cms" && -f "$files_cms" ]] ||
  die "backup directory $(sh_quote "$BACKUP_DIR") is missing manifest.json, database.dump.cms, or storage.tar.gz.cms"

backup_time="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["created_at"])' "$manifest")"
[[ -n "$backup_time" ]] || die "backup manifest $(sh_quote "$manifest") has no created_at timestamp"

# 1. Explicit data-loss confirmation BEFORE touching anything.
if [[ "$CONFIRM_SINCE" != "$backup_time" ]]; then
  cat >&2 <<EOF
[self-host] Refusing to roll back without explicit confirmation.
[self-host] Rolling back to backup $(sh_quote "$BACKUP_DIR") (${backup_time}) will discard
[self-host] everything entered since ${backup_time} (the current database and stored files
[self-host] will be preserved under kept backup names so nothing is deleted automatically).
[self-host] To proceed, re-run with:
  COMPOSE_PROJECT_NAME=$(sh_quote "$COMPOSE_PROJECT_NAME") SELF_HOST_STATE_DIR=$(sh_quote "$SELF_HOST_STATE_DIR") ops/self-host/rollback.sh --key $(sh_quote "${KEY_PATH:-/path/to/backup-private-key.pem}") --yes-lose-changes-since $(sh_quote "$backup_time")
EOF
  release_fallback_lock
  exit 1
fi

[[ -n "$KEY_PATH" && -f "$KEY_PATH" ]] ||
  die "missing or unreadable --key private key file: $(sh_quote "${KEY_PATH:-<empty>}")"

previous_image="${COMPOSE_PROJECT_NAME}-api:previous"
"$ENGINE" image exists "$previous_image" >/dev/null 2>&1 ||
  die "previous API image '$previous_image' not found; cannot roll back image"
[[ -d "$SELF_HOST_STATE_DIR/web/staff.prev" && -d "$SELF_HOST_STATE_DIR/web/employee.prev" ]] ||
  die "previous web bundle snapshots (web/staff.prev and web/employee.prev) not found in $(sh_quote "$SELF_HOST_STATE_DIR")"

# 2. Prove SHA-256 checksums match AND the private key opens BOTH archives BEFORE changing anything.
log "pre-flight: verifying backup checksums and proving private key opens both archives"
expected_db_sha="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["database_archive"]["sha256"])' "$manifest")"
actual_db_sha="$(openssl dgst -sha256 -r "$db_cms" | awk '{print $1}')"
[[ "$actual_db_sha" == "$expected_db_sha" ]] ||
  die "database.dump.cms SHA-256 mismatch (expected $expected_db_sha, got $actual_db_sha); nothing was modified"

expected_files_sha="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["storage_archive"]["sha256"])' "$manifest")"
actual_files_sha="$(openssl dgst -sha256 -r "$files_cms" | awk '{print $1}')"
[[ "$actual_files_sha" == "$expected_files_sha" ]] ||
  die "storage.tar.gz.cms SHA-256 mismatch (expected $expected_files_sha, got $actual_files_sha); nothing was modified"

if ! openssl cms -decrypt -binary -inform DER -in "$db_cms" -inkey "$KEY_PATH" >/dev/null 2>&1; then
  die "private key $(sh_quote "$KEY_PATH") cannot decrypt $(sh_quote "$db_cms"); nothing was modified"
fi
if ! openssl cms -decrypt -binary -inform DER -in "$files_cms" -inkey "$KEY_PATH" >/dev/null 2>&1; then
  die "private key $(sh_quote "$KEY_PATH") cannot decrypt $(sh_quote "$files_cms"); nothing was modified"
fi
log "pre-flight passed: key decrypts both archives and checksums match"

# Check git commit availability and clean tree BEFORE modifying anything.
git -C "$REPO_ROOT" cat-file -e "${PREV_COMMIT}^{commit}" 2>/dev/null ||
  die "previous commit '${PREV_COMMIT}' is not present in git repository $(sh_quote "$REPO_ROOT")"
if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
  die "git working tree $(sh_quote "$REPO_ROOT") has uncommitted changes; commit or stash them before rolling back"
fi

# Load any kept-copy names recorded by a previous interrupted rollback attempt.
KEPT_DB=""
KEPT_STORAGE_VOL=""
if [[ -f "$rb_state_file" ]]; then
  # shellcheck disable=SC1090,SC1091
  source "$rb_state_file"
fi

rb_stamp="$(date -u +%Y%m%d%H%M%S)"
pg_c="$(service_container postgres)"
storage_vol="$(volume_name storage_data)"
RB_DONE=false

save_rb_state() {
  local tmp
  tmp="$(mktemp "${rb_state_file}.XXXXXX")"
  {
    printf "KEPT_DB=%q\n" "$KEPT_DB"
    printf "KEPT_STORAGE_VOL=%q\n" "$KEPT_STORAGE_VOL"
    printf "PREV_COMMIT=%q\n" "$PREV_COMMIT"
    printf "BACKUP_DIR=%q\n" "$BACKUP_DIR"
    printf "BACKUP_CREATED_AT=%q\n" "$backup_time"
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$rb_state_file"
}

print_kept_copies() {
  local drop_db_cmd="# no kept database"
  local rm_vol_cmd="# no kept storage volume"
  if [[ -n "$KEPT_DB" ]]; then
    # shellcheck disable=SC2016
    drop_db_cmd="$(printf '(source %s && PGPASSWORD="$SH_PG_SUPER_PASSWORD" %s exec -e PGPASSWORD %s psql -h 127.0.0.1 -U postgres -d postgres -c "DROP DATABASE IF EXISTS %s WITH (FORCE);")' "$(sh_quote "$SELF_HOST_STATE_DIR/secrets.env")" "$ENGINE" "$pg_c" "$KEPT_DB")"
  fi
  if [[ -n "$KEPT_STORAGE_VOL" ]]; then
    rm_vol_cmd="$(printf '%s volume rm %s' "$ENGINE" "$(sh_quote "$KEPT_STORAGE_VOL")")"
  fi
  cat <<EOF
[self-host] Kept pre-rollback copies (never deleted automatically):
  kept database:       ${KEPT_DB:-none}
  kept storage volume: ${KEPT_STORAGE_VOL:-none}
[self-host] To remove these kept copies later once you confirm the rollback:
  ${drop_db_cmd}
  ${rm_vol_cmd}
EOF
}

on_exit() {
  local status=$?
  set +e
  if ((status != 0)) && [[ "$RB_DONE" != true ]]; then
    cat >&2 <<EOF
[self-host] ERROR: rollback did not complete. Your kept copies remain intact:
  kept database:       ${KEPT_DB:-not yet renamed}
  kept storage volume: ${KEPT_STORAGE_VOL:-not yet copied}
[self-host] Fix the error above and rerun the same rollback command:
  COMPOSE_PROJECT_NAME=$(sh_quote "$COMPOSE_PROJECT_NAME") SELF_HOST_STATE_DIR=$(sh_quote "$SELF_HOST_STATE_DIR") ops/self-host/rollback.sh --key $(sh_quote "$KEY_PATH") --yes-lose-changes-since $(sh_quote "$backup_time")
EOF
  fi
  release_fallback_lock || true
}
on_signal() {
  local sig="$1" sig_num=15
  case "$sig" in
    HUP) sig_num=1 ;;
    INT) sig_num=2 ;;
    TERM) sig_num=15 ;;
  esac
  log "ERROR: rollback interrupted by SIG${sig}"
  exit $((128 + sig_num))
}
trap on_exit EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

# 3. Stop the 3 app containers (leaving nginx, postgres, and redis running).
log "stopping worker, employee-api, and staff-api (keeping nginx, postgres, redis running)"
for svc in worker employee-api staff-api; do
  cid="$(find_service_container_strict "$svc")"
  if [[ -n "$cid" ]] && container_running "$cid"; then
    "$ENGINE" stop -t 15 "$cid" >/dev/null 9>&-
  fi
done

# 4. Preserve current DB by renaming it and current storage volume by copying it.
db_exists="$(pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" | tr -d '[:space:]')"
if [[ "$db_exists" == "1" ]]; then
  if [[ -z "$KEPT_DB" ]]; then
    KEPT_DB="${DB_NAME}_before_rollback_${rb_stamp}"
    log "preserving current database '$DB_NAME' as '$KEPT_DB'"
    pg_exec_super -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${DB_NAME}' AND pid <> pg_backend_pid();" >/dev/null
    pg_exec_super -d postgres -c "ALTER DATABASE ${DB_NAME} RENAME TO ${KEPT_DB};" >/dev/null
    save_rb_state
  else
    log "dropping partial '$DB_NAME' from previous interrupted rollback attempt (kept copy '$KEPT_DB' is intact)"
    pg_exec_super -d postgres -c "DROP DATABASE IF EXISTS ${DB_NAME} WITH (FORCE);" >/dev/null
  fi
fi

if [[ -z "$KEPT_STORAGE_VOL" ]]; then
  KEPT_STORAGE_VOL="${COMPOSE_PROJECT_NAME}_storage_before_rollback_${rb_stamp}"
  log "copying current storage volume '$storage_vol' to kept volume '$KEPT_STORAGE_VOL'"
  "$ENGINE" volume create "$KEPT_STORAGE_VOL" >/dev/null
  "$ENGINE" run --rm --network none \
    -v "${storage_vol}:/src:ro" \
    -v "${KEPT_STORAGE_VOL}:/dst" \
    "$POSTGRES_IMAGE" \
    sh -eu -c 'cp -a /src/. /dst/'
  save_rb_state
else
  log "reusing kept storage volume '$KEPT_STORAGE_VOL' from previous interrupted rollback attempt"
fi

log "clearing active storage volume '$storage_vol' for clean restore"
"$ENGINE" run --rm --network none \
  -v "${storage_vol}:/target" \
  "$POSTGRES_IMAGE" \
  sh -eu -c 'find /target -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + && chown 1000:1000 /target'

# 5. Check out previous commit BEFORE restore.sh so api/db/rls_runtime_role.sql
# matches the restored backup schema.
log "checking out previous commit ${PREV_COMMIT}"
git -C "$REPO_ROOT" checkout "$PREV_COMMIT"

# 6. Restore backup into empty DB and empty storage volume (verifies counts + EncryptedDataReadiness).
log "restoring backup $(sh_quote "$BACKUP_DIR") into '$DB_NAME' and '$storage_vol'"
COMPOSE_PROJECT_NAME="$COMPOSE_PROJECT_NAME" \
SELF_HOST_STATE_DIR="$SELF_HOST_STATE_DIR" \
SELF_HOST_ROOT_DOMAIN="$SELF_HOST_ROOT_DOMAIN" \
SELF_HOST_HTTPS_PORT="$SELF_HOST_HTTPS_PORT" \
SELF_HOST_CLERK_MODE="$SELF_HOST_CLERK_MODE" \
SELF_HOST_OFFLINE="$SELF_HOST_OFFLINE" \
SELF_HOST_API_IMAGE="$previous_image" \
  "$SCRIPT_DIR/restore.sh" \
    --backup "$BACKUP_DIR" \
    --key "$KEY_PATH" \
    --database "$DB_NAME" \
    --create-database

# 7. Restore previous API image and web bundles, reload Nginx, recreate app containers, verify health.
log "restoring previous API image ($previous_image -> $SELF_HOST_API_IMAGE) and web bundles"
"$ENGINE" tag "$previous_image" "$SELF_HOST_API_IMAGE"
for surface in staff employee; do
  target="$SELF_HOST_STATE_DIR/web/$surface"
  find "$target" -mindepth 1 -delete
  cp -a "${target}.prev/." "$target/"
done

render_nginx_conf \
  "$SELF_HOST_STATE_DIR/nginx/nginx.conf" \
  "$SELF_HOST_STATE_DIR/web/staff/_headers" \
  "$SELF_HOST_STATE_DIR/web/employee/_headers" \
  "$SELF_HOST_STATE_DIR/web/employee/_redirects" \
  "$SELF_HOST_ROOT_DOMAIN" \
  "$SELF_HOST_HTTPS_PORT" \
  "$SELF_HOST_CLERK_MODE"

nginx_c="$(service_container nginx)"
"$ENGINE" exec "$nginx_c" nginx -t >/dev/null 9>&-
"$ENGINE" exec "$nginx_c" nginx -s reload 9>&-

# Remove the 3 stopped app containers so compose creates them fresh from the restored :current image.
for svc in worker employee-api staff-api; do
  cid="$(find_service_container_strict "$svc")"
  if [[ -n "$cid" ]]; then
    "$ENGINE" rm -f "$cid" >/dev/null
  fi
done

printf '%s\n' "$PREV_COMMIT" >"$SELF_HOST_STATE_DIR/installed-commit"
chmod 600 "$SELF_HOST_STATE_DIR/installed-commit"
rm -f "$in_progress_file" "$rb_state_file"

log "starting restored app services and verifying RLS and health"
maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:install
run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:enforce BATCH_PAUSE=0

compose up -d staff-api employee-api worker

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

RB_DONE=true
trap - EXIT INT TERM HUP
release_fallback_lock
log "rollback complete: running commit ${PREV_COMMIT} restored from backup ${backup_time}"
print_kept_copies
