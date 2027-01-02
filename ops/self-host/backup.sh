#!/usr/bin/env bash
# Encrypted backup of the PostgreSQL database and stored files.
# Briefly pauses running app services (worker, employee-api, staff-api) so
# manifest row counts, pg_dump, and stored files reflect one consistent point
# in time, and restarts only the services that were running even on failure.
# Streams pg_dump and tar directly into OpenSSL CMS (AES-256-GCM, DER) using
# a public X.509 recipient certificate so no plaintext backup touches disk and
# the server cannot read its own backups.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/backup.sh [--cert PATH] [--output-dir DIR]

Encrypts the database dump and stored-files archive to a public X.509
certificate (CMS AES-256-GCM). Keep the matching private key off the server.
Pauses running app containers (worker, employee-api, staff-api) for a few
seconds during capture so counts, DB dump, and files match one point in time.
EOF
}

OUTPUT_BASE="$SELF_HOST_BACKUP_DIR"
CERT_PATH="$BACKUP_CERT_FILE"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cert) CERT_PATH="${2:-}"; shift 2 ;;
    --output-dir) OUTPUT_BASE="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

validate_common_settings
require_cmd openssl awk grep tr wc mktemp
detect_engine
acquire_state_lock
load_secrets

[[ -f "$CERT_PATH" && ! -L "$CERT_PATH" ]] ||
  die "missing backup recipient certificate: $CERT_PATH (generate an offline keypair and copy ONLY the public .pem certificate here)"
openssl x509 -in "$CERT_PATH" -noout -checkend 0 >/dev/null 2>&1 ||
  die "backup recipient certificate is invalid or expired: $CERT_PATH"

cert_dir="$(dirname "$CERT_PATH")"
if [[ -f "$cert_dir/backup-recipient.key" || -f "$cert_dir/backup-private-key.pem" ]]; then
  die "refusing to run while a backup private key file exists in $cert_dir: move the private key off this server"
fi

mkdir -p "$OUTPUT_BASE"
chmod 700 "$OUTPUT_BASE"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
final_dir="${OUTPUT_BASE}/backup-${stamp}"
work_dir="$(mktemp -d "${OUTPUT_BASE}/.backup-${stamp}.XXXXXX")"
chmod 700 "$work_dir"

counter_pid="" lister_pid=""
paused_containers=()
RESTART_FAILED=false

restart_paused_services() {
  local idx
  for ((idx = ${#paused_containers[@]} - 1; idx >= 0; idx--)); do
    if ! "$ENGINE" start "${paused_containers[$idx]}" >/dev/null 2>&1 9>&-; then
      log "ERROR: failed to restart paused container ${paused_containers[$idx]}"
      RESTART_FAILED=true
    fi
  done
  paused_containers=()
}

cleanup() {
  set +e
  if [[ -n "$counter_pid" ]]; then
    kill "$counter_pid" 2>/dev/null || true
    wait "$counter_pid" 2>/dev/null || true
  fi
  if [[ -n "$lister_pid" ]]; then
    kill "$lister_pid" 2>/dev/null || true
    wait "$lister_pid" 2>/dev/null || true
  fi
  restart_paused_services
  rm -rf "$work_dir"
  release_fallback_lock
}
on_signal() {
  local sig="$1"
  log "ERROR: backup interrupted by SIG${sig}"
  exit $((128 + $(kill -l "$sig" 2>/dev/null || echo 15)))
}
trap cleanup EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

started="$SECONDS"
pg_c="$(service_container postgres)"
storage_vol="$(volume_name storage_data)"

# Pause running app containers in reverse dependency order so counts, dump, and
# stored files come from one consistent state (nginx/postgres/redis stay up).
# Engine query errors abort rather than misclassifying a running app as stopped.
for svc in worker employee-api staff-api; do
  cid="$(find_service_container_strict "$svc")"
  if [[ -n "$cid" ]] && container_running "$cid"; then
    log "pausing $svc ($cid) for point-in-time consistent backup"
    # Record BEFORE stopping so an interruption mid-stop still restarts it.
    paused_containers+=("$cid")
    "$ENGINE" stop -t 15 "$cid" >/dev/null 9>&-
  fi
done

# 1. Capture deterministic row counts and schema version from quiescent DB.
counts_json="$(collect_db_counts_json "$DB_NAME")"

# 2. Stream pg_dump (read-only) -> CMS encrypt directly, counting bytes and tables.
mkfifo "$work_dir/count.pipe" "$work_dir/list.pipe"
wc -c <"$work_dir/count.pipe" >"$work_dir/dump_bytes" 9>&- &
counter_pid=$!
{ "$ENGINE" exec -i "$pg_c" pg_restore --list >"$work_dir/dump_list" 2>/dev/null 9>&- || true; cat >/dev/null; } <"$work_dir/list.pipe" 9>&- &
lister_pid=$!

db_cms="$work_dir/database.dump.cms"
if ! PGPASSWORD="$SH_OWNER_PASSWORD" "$ENGINE" exec -i \
    -e PGPASSWORD \
    -e "PGOPTIONS=-c default_transaction_read_only=on" \
    "$pg_c" \
    pg_dump --format=custom --no-password -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$DB_NAME" 9>&- \
    | tee "$work_dir/count.pipe" "$work_dir/list.pipe" \
    | openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER -out "$db_cms" "$CERT_PATH"; then
  die "database dump or CMS encryption failed"
fi
wait "$counter_pid" || die "database dump byte counter failed"
wait "$lister_pid" || die "database dump table lister failed"
counter_pid="" lister_pid=""

openssl cms -cmsout -noout -inform DER -in "$db_cms" >/dev/null 2>&1 ||
  die "encrypted database backup failed CMS structure verification (requires OpenSSL 3+)"

dump_bytes="$(tr -dc '0-9' <"$work_dir/dump_bytes")"
dump_tables="$(grep -c ' TABLE DATA ' "$work_dir/dump_list" || true)"
[[ "${dump_tables:-0}" -ge "${SELF_HOST_BACKUP_MIN_TABLES:-100}" ]] ||
  die "refusing suspiciously small database dump: only ${dump_tables:-0} tables"
[[ "${dump_bytes:-0}" -ge "${SELF_HOST_BACKUP_MIN_BYTES:-10000}" ]] ||
  die "refusing suspiciously small database dump: only ${dump_bytes:-0} bytes"

# 3. Stream stored files (excluding captured mail) -> CMS encrypt directly.
files_cms="$work_dir/storage.tar.gz.cms"
file_count="$("$ENGINE" run --rm --read-only --network none \
  -v "${storage_vol}:/source:ro" \
  "$POSTGRES_IMAGE" \
  sh -eu -c 'if [ -d /source/files ]; then find /source/files -type f | wc -l; else echo 0; fi' 9>&- | tr -dc '0-9')"

if ! "$ENGINE" run --rm --read-only --network none \
    -v "${storage_vol}:/source:ro" \
    "$POSTGRES_IMAGE" \
    sh -eu -c 'if [ -d /source/files ]; then tar -C /source/files -czf - .; else tar -czf - -T /dev/null; fi' 9>&- \
    | openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER -out "$files_cms" "$CERT_PATH"; then
  die "storage archive or CMS encryption failed"
fi

openssl cms -cmsout -noout -inform DER -in "$files_cms" >/dev/null 2>&1 ||
  die "encrypted storage backup failed CMS structure verification"

# Restart paused app services right away once DB + storage capture completes.
restart_paused_services

db_sha256="$(openssl dgst -sha256 -r "$db_cms" | awk '{print $1}')"
files_sha256="$(openssl dgst -sha256 -r "$files_cms" | awk '{print $1}')"
cert_fp="$(openssl x509 -in "$CERT_PATH" -noout -fingerprint -sha256 | sed 's/^.*=//; s/://g' | tr '[:upper:]' '[:lower:]')"
git_sha="$(cat "$SELF_HOST_STATE_DIR/installed-commit" 2>/dev/null || echo unknown)"

cat >"$work_dir/manifest.json" <<EOF
{
  "format_version": 1,
  "created_at": "${stamp}",
  "commit": "${git_sha}",
  "database": "${DB_NAME}",
  "cert_sha256": "${cert_fp}",
  "database_archive": {
    "file": "database.dump.cms",
    "sha256": "${db_sha256}",
    "encrypted_bytes": $(wc -c <"$db_cms" | tr -d ' '),
    "dump_bytes": ${dump_bytes},
    "table_data_entries": ${dump_tables}
  },
  "storage_archive": {
    "file": "storage.tar.gz.cms",
    "sha256": "${files_sha256}",
    "encrypted_bytes": $(wc -c <"$files_cms" | tr -d ' '),
    "file_count": ${file_count:-0}
  },
  "counts": ${counts_json}
}
EOF

rm -f "$work_dir/count.pipe" "$work_dir/list.pipe" "$work_dir/dump_bytes" "$work_dir/dump_list"
chmod 600 "$work_dir/database.dump.cms" "$work_dir/storage.tar.gz.cms" "$work_dir/manifest.json"

mv "$work_dir" "$final_dir"
trap - EXIT INT TERM HUP
release_fallback_lock

if [[ "$RESTART_FAILED" == true ]]; then
  die "backup was saved to $(sh_quote "$final_dir"), but one or more paused app containers failed to restart; inspect with ops/self-host/status.sh"
fi

printf '{"event":"self_host_backup","status":"succeeded","backup_dir":"%s","tables":%s,"dump_bytes":%s,"files":%s,"db_sha256":"%s","storage_sha256":"%s","seconds":%s}\n' \
  "$final_dir" "$dump_tables" "$dump_bytes" "${file_count:-0}" "$db_sha256" "$files_sha256" "$((SECONDS - started))"
