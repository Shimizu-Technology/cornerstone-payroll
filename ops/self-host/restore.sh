#!/usr/bin/env bash
# Restore an encrypted self-host backup into an EMPTY database (and optionally
# into an empty storage target), then verify every recorded table row count.
# Refuses non-empty databases, non-empty storage volumes, missing keys, or
# checksum mismatches before writing anything.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/restore.sh --backup DIR --key PRIVATE_KEY_PEM [options]

Options:
  --backup DIR            Path to a backup-* directory created by backup.sh
  --key PATH              Path to the offline private key PEM matching the backup cert
  --database NAME         Target PostgreSQL database name (default: cornerstone_payroll)
  --create-database       Create the target database if it does not yet exist
  --storage-volume NAME   Target container volume for restored files (default: <project>_storage_data)
  --skip-storage          Restore and verify the database only (e.g. migration rehearsals)
  --skip-role-grants      Skip re-applying current api/db/rls_runtime_role.sql (for restoring
                          an older schema before running migrations)
EOF
}

BACKUP_DIR=""
KEY_PATH=""
TARGET_DB="$DB_NAME"
CREATE_DB=false
STORAGE_VOLUME=""
SKIP_STORAGE=false
SKIP_ROLE_GRANTS=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup) BACKUP_DIR="${2:-}"; shift 2 ;;
    --key) KEY_PATH="${2:-}"; shift 2 ;;
    --database) TARGET_DB="${2:-}"; shift 2 ;;
    --create-database) CREATE_DB=true; shift ;;
    --storage-volume) STORAGE_VOLUME="${2:-}"; shift 2 ;;
    --skip-storage) SKIP_STORAGE=true; shift ;;
    --skip-role-grants) SKIP_ROLE_GRANTS=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

load_installed_settings optional
validate_common_settings
require_cmd openssl awk grep tr sed python3 mktemp
detect_engine
acquire_state_lock
load_secrets

[[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || die "missing or invalid --backup directory"
[[ -n "$KEY_PATH" && -f "$KEY_PATH" ]] || die "missing or invalid --key private key file"
[[ "$TARGET_DB" =~ ^[a-z0-9_]+$ ]] || die "invalid target database name: $TARGET_DB"
case "$TARGET_DB" in
  postgres|template0|template1)
    die "refusing to restore into PostgreSQL system database '$TARGET_DB'"
    ;;
esac

manifest="$BACKUP_DIR/manifest.json"
db_cms="$BACKUP_DIR/database.dump.cms"
files_cms="$BACKUP_DIR/storage.tar.gz.cms"
[[ -f "$manifest" ]] || die "missing manifest.json in $BACKUP_DIR"
[[ -f "$db_cms" ]] || die "missing database.dump.cms in $BACKUP_DIR"
if [[ "$SKIP_STORAGE" != true ]]; then
  [[ -f "$files_cms" ]] || die "missing storage.tar.gz.cms in $BACKUP_DIR"
fi

# 1. Verify SHA-256 digests against manifest.json before decrypting anything.
expected_db_sha="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["database_archive"]["sha256"])' "$manifest")"
actual_db_sha="$(openssl dgst -sha256 -r "$db_cms" | awk '{print $1}')"
[[ "$actual_db_sha" == "$expected_db_sha" ]] ||
  die "database.dump.cms SHA-256 mismatch (expected $expected_db_sha, got $actual_db_sha)"

target_vol=""
if [[ "$SKIP_STORAGE" != true ]]; then
  expected_files_sha="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["storage_archive"]["sha256"])' "$manifest")"
  actual_files_sha="$(openssl dgst -sha256 -r "$files_cms" | awk '{print $1}')"
  [[ "$actual_files_sha" == "$expected_files_sha" ]] ||
    die "storage.tar.gz.cms SHA-256 mismatch (expected $expected_files_sha, got $actual_files_sha)"
  target_vol="${STORAGE_VOLUME:-$(volume_name storage_data)}"
fi

# 2. Pre-check BOTH database emptiness and storage volume emptiness before
# modifying either one, so a non-empty storage volume never leaves a half-restored DB.
pg_c="$(service_container postgres)"
if [[ "$SKIP_STORAGE" != true ]]; then
  existing_files="$("$ENGINE" run --rm --read-only --network none \
    -v "${target_vol}:/target:ro" \
    "$POSTGRES_IMAGE" \
    sh -eu -c 'if [ -d /target/files ]; then find /target/files -type f | wc -l; else echo 0; fi' | tr -dc '0-9')"
  [[ "${existing_files:-0}" == "0" ]] ||
    die "target storage volume '$target_vol' already has $existing_files file(s); clear or recreate it before restoring"
fi

db_exists="$(pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$TARGET_DB'" | tr -d '[:space:]')"
if [[ "$db_exists" != "1" ]]; then
  if [[ "$CREATE_DB" == true ]]; then
    log "creating empty database $TARGET_DB owned by $DB_OWNER"
    pg_exec_super -d postgres -c "CREATE DATABASE $TARGET_DB OWNER $DB_OWNER;" >/dev/null
    pg_exec_super -d "$TARGET_DB" -c "ALTER SCHEMA public OWNER TO $DB_OWNER;" >/dev/null
  else
    die "target database '$TARGET_DB' does not exist (pass --create-database to create an empty one)"
  fi
fi

log "checking that target database '$TARGET_DB' is completely empty"
check_empty_database "$TARGET_DB"

RESTORE_STARTED=false
VERIFY_ENV_FILE=""
on_exit() {
  local status=$?
  set +e
  [[ -n "$VERIFY_ENV_FILE" ]] && rm -f "$VERIFY_ENV_FILE"
  if ((status != 0)) && [[ "$RESTORE_STARTED" == true ]]; then
    local target_desc="'$TARGET_DB'"
    [[ -n "$target_vol" ]] && target_desc+=" / '$target_vol'"
    cat >&2 <<EOF
[self-host] ERROR: restore failed partway after writing to ${target_desc}.
[self-host] Do NOT rerun against this half-restored target. Reset it cleanly before retrying:
  1. Drop partial database:  (source $(sh_quote "$SELF_HOST_STATE_DIR/secrets.env") && PGPASSWORD="\$SH_PG_SUPER_PASSWORD" ${ENGINE} exec -e PGPASSWORD ${pg_c} psql -h 127.0.0.1 -U postgres -d postgres -c "DROP DATABASE IF EXISTS ${TARGET_DB} WITH (FORCE);")
  2. Recreate empty storage (if used): ${ENGINE} volume rm ${target_vol:-<volume>} && ${ENGINE} volume create ${target_vol:-<volume>}
  3. Rerun restore.sh with --create-database.
EOF
  fi
  release_fallback_lock
}
trap on_exit EXIT

# 3. Ensure payroll_app role exists BEFORE pg_restore imports GRANT/REVOKE statements.
if [[ "$(pg_exec_owner "$TARGET_DB" -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$DB_RUNTIME'")" != "1" ]]; then
  log "creating missing runtime role ($DB_RUNTIME) before pg_restore"
  emit_runtime_role_sql role_only "$API_DIR/db/rls_runtime_role.sql" "$SH_APP_PASSWORD" | pg_exec_owner "$TARGET_DB" -1 -f - >/dev/null
fi

# 4. Decrypt and stream directly into pg_restore (no plaintext dump on disk).
RESTORE_STARTED=true
log "decrypting and restoring database into $TARGET_DB"
if ! openssl cms -decrypt -binary -inform DER -in "$db_cms" -inkey "$KEY_PATH" \
    | PGPASSWORD="$SH_OWNER_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD "$pg_c" \
      pg_restore --no-owner --role="$DB_OWNER" --exit-on-error -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$TARGET_DB"; then
  die "CMS decryption or pg_restore failed"
fi

# Re-apply payroll_app grants/revokes on the restored database (skipped during
# pre-migration rehearsal of an older schema whose new tables do not exist yet).
if [[ "$SKIP_ROLE_GRANTS" != true ]]; then
  emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$TARGET_DB" -1 -f - >/dev/null
fi

# 5. Restore stored files into the verified-empty storage volume.
if [[ "$SKIP_STORAGE" != true ]]; then
  log "decrypting and restoring stored files into volume $target_vol"
  if ! openssl cms -decrypt -binary -inform DER -in "$files_cms" -inkey "$KEY_PATH" \
      | "$ENGINE" run --rm -i --network none \
        -v "${target_vol}:/target" \
        "$POSTGRES_IMAGE" \
        sh -eu -c 'mkdir -p /target/files /target/mail && tar -C /target/files -xzf - && chown -R 1000:1000 /target'; then
    die "CMS decryption or storage extraction failed"
  fi

  restored_files="$("$ENGINE" run --rm --read-only --network none \
    -v "${target_vol}:/target:ro" \
    "$POSTGRES_IMAGE" \
    sh -eu -c 'find /target/files -type f | wc -l' | tr -dc '0-9')"
  expected_files="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["storage_archive"]["file_count"])' "$manifest")"
  [[ "$restored_files" == "$expected_files" ]] ||
    die "restored file count mismatch (expected $expected_files, got $restored_files)"
fi

# 6. Compare schema_migrations max version and every table row count against manifest.json.
log "verifying restored row counts against manifest.json"
actual_counts_json="$(collect_db_counts_json "$TARGET_DB")"
python3 -I - "$manifest" "$actual_counts_json" <<'PY'
import json, sys

expected = json.load(open(sys.argv[1]))["counts"]
actual = json.loads(sys.argv[2])

mismatches = []
if expected.get("schema_max_version") != actual.get("schema_max_version"):
    mismatches.append(f"schema_max_version: expected {expected.get('schema_max_version')}, got {actual.get('schema_max_version')}")

for table, exp_count in sorted(expected.get("tables", {}).items()):
    act_count = actual.get("tables", {}).get(table)
    if exp_count != act_count:
        mismatches.append(f"{table}: expected {exp_count}, got {act_count}")

if mismatches:
    print("Row count verification failed:\n  " + "\n  ".join(mismatches), file=sys.stderr)
    sys.exit(1)

print(f"Verified {len(expected.get('tables', {}))} tables and schema version {actual.get('schema_max_version')}.")
PY

# 7. Verify Active Record encryption keys can decrypt restored data.
# Skipped only during pre-migration rehearsals (--skip-role-grants), where
# update.sh runs EncryptedDataReadiness.verify! immediately after db:safe_prepare.
if [[ "$SKIP_ROLE_GRANTS" != true ]]; then
  local_maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
  [[ -f "$local_maint_env" ]] ||
    die "missing $(sh_quote "$local_maint_env") needed to verify EncryptedDataReadiness on restored database '$TARGET_DB'"
  log "verifying encrypted columns can be decrypted with current secrets.env (EncryptedDataReadiness.verify!)"
  VERIFY_ENV_FILE="$(mktemp "$SELF_HOST_STATE_DIR/env/.restore-verify.XXXXXX")"
  sed "s|/${DB_NAME}\$|/${TARGET_DB}|g" "$local_maint_env" >"$VERIFY_ENV_FILE"
  chmod 600 "$VERIFY_ENV_FILE"
  if ! run_rails_maint "$SELF_HOST_API_IMAGE" "$VERIFY_ENV_FILE" \
      bundle exec rails runner 'abort("EncryptedDataReadiness failed") unless EncryptedDataReadiness.verify!'; then
    die "restored database '$TARGET_DB' failed EncryptedDataReadiness.verify! — restore the original secrets.env matching this backup"
  fi
  rm -f "$VERIFY_ENV_FILE"
  VERIFY_ENV_FILE=""
fi

trap - EXIT
release_fallback_lock
log "restore into '$TARGET_DB' succeeded with matching row counts and verified encryption"
