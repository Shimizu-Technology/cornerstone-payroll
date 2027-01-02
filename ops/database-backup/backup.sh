#!/usr/bin/env bash
# Nightly copy of the whole payroll database to the separate backup bucket.
# Runs as its own Render cron job, so the web service and worker never hold
# the database owner's address for this. See docs/runbooks/DATABASE_BACKUP.md.
#
# Read-only on the database. The dump is encrypted to recipient-cert.pem while
# it is being made: no readable copy is ever written to disk, and nothing on
# the server can open the file afterwards. Only adds objects, never deletes.
set -euo pipefail
umask 077

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cert="${DATABASE_BACKUP_CERT:-${here}/recipient-cert.pem}"
prefix="db-nightly"

fail() { printf '{"event":"database_backup","status":"failed","reason":"%s"}\n' "$1" >&2; exit 1; }

for name in MIGRATION_DATABASE_URL BACKUP_S3_BUCKET BACKUP_S3_REGION BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY; do
  [[ -n "${!name:-}" ]] || fail "missing_${name}"
done
[[ "${DEPLOYMENT_ENV:-production}" == "production" ]] || fail "not_production"
# A pooled address can't hold the single snapshot pg_dump needs.
[[ "${MIGRATION_DATABASE_URL}" != *-pooler.* ]] || fail "pooled_database_address"
# The password goes to pg_dump in the environment, not on its command line.
[[ "${MIGRATION_DATABASE_URL}" =~ ^(postgres(ql)?://[^:/@]+):([^/@]+)@(.+)$ ]] || fail "database_address_unexpected"
address="${BASH_REMATCH[1]}@${BASH_REMATCH[4]}"
password="${BASH_REMATCH[3]//\\/\\\\}"
PGPASSWORD="$(printf '%b' "${password//%/\\x}")"
export PGPASSWORD
openssl x509 -in "${cert}" -noout -checkend 0 >/dev/null 2>&1 || fail "certificate_unusable"

work="$(mktemp -d "${TMPDIR:-/tmp}/database-backup.XXXXXX")"
counter="" lister=""
# Stop the two readers below before taking their folder away.
cleanup() {
  [[ -z "${counter}${lister}" ]] || { kill ${counter} ${lister} 2>/dev/null; wait ${counter} ${lister} 2>/dev/null; } || true
  rm -rf "${work}"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
started="${SECONDS}"

export PGOPTIONS="-c default_transaction_read_only=on"

dump() { pg_dump --format=custom --no-password "--dbname=${address}" 2>"${work}/dump.err"; }

# Two readers take the dump as it goes past: one counts it, one lists its
# tables. pg_restore stops reading early, so cat takes the rest.
mkfifo "${work}/count.pipe" "${work}/list.pipe"
wc -c <"${work}/count.pipe" >"${work}/bytes" &
counter=$!
{ pg_restore --list >"${work}/contents" 2>/dev/null || true; cat >/dev/null; } <"${work}/list.pipe" &
lister=$!

encrypted="${work}/database.dump.cms"
if ! dump | tee "${work}/count.pipe" "${work}/list.pipe" |
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER -out "${encrypted}" "${cert}" 2>"${work}/encrypt.err"; then
  fail "dump_or_encrypt_failed"
fi
wait "${counter}" || fail "dump_or_encrypt_failed"
wait "${lister}" || fail "dump_or_encrypt_failed"
counter="" lister=""

# An openssl that can't write this format still exits 0 and leaves a file
# nobody can open (macOS's own does), so read its structure back.
openssl cms -cmsout -noout -inform DER -in "${encrypted}" >/dev/null 2>&1 || fail "encrypted_file_unreadable"

bytes="$(tr -dc '0-9' <"${work}/bytes")"
tables="$(grep -c ' TABLE DATA ' "${work}/contents" || true)"
# A short or unreadable dump must never look like a good night.
[[ "${tables}" -ge "${DATABASE_BACKUP_MIN_TABLES:-300}" ]] || fail "too_few_tables"
[[ "${bytes:-0}" -ge "${DATABASE_BACKUP_MIN_BYTES:-5000000}" ]] || fail "too_small"

sha_hex="$(openssl dgst -sha256 -r "${encrypted}" | cut -c1-64)"
sha_base64="$(openssl dgst -sha256 -binary "${encrypted}" | openssl base64 -A)"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
key="${prefix}/${stamp:0:4}/${stamp:4:2}/neondb-${stamp}.dump.cms"
url="${DATABASE_BACKUP_S3_ORIGIN:-https://${BACKUP_S3_BUCKET}.s3.${BACKUP_S3_REGION}.amazonaws.com}/${key}"

# Credentials reach curl on standard input, so they are never in a command line.
s3() {
  printf 'user = "%s:%s"\n' "${BACKUP_S3_ACCESS_KEY_ID}" "${BACKUP_S3_SECRET_ACCESS_KEY}" |
    curl --config - --aws-sigv4 "aws:amz:${BACKUP_S3_REGION}:s3" --silent --show-error --fail \
      --connect-timeout 20 --max-time 900 --retry 3 "$@" 2>"${work}/curl.err"
}

s3 --upload-file "${encrypted}" --header "content-type: application/pkcs7-mime" \
  --header "x-amz-content-sha256: ${sha_hex}" --header "x-amz-checksum-sha256: ${sha_base64}" \
  --header "x-amz-meta-sha256: ${sha_hex}" --output /dev/null "${url}" || fail "upload_failed"

empty_sha="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
s3 --header "x-amz-content-sha256: ${empty_sha}" --output "${work}/readback" "${url}" || fail "read_back_failed"
[[ "$(openssl dgst -sha256 -r "${work}/readback" | cut -c1-64)" == "${sha_hex}" ]] || fail "read_back_mismatch"

printf '{"event":"database_backup","status":"succeeded","key":"%s","tables":%s,"dump_bytes":%s,"stored_bytes":%s,"sha256":"%s","seconds":%s}\n' \
  "${key}" "${tables}" "${bytes}" "$(wc -c <"${encrypted}" | tr -d ' ')" "${sha_hex}" "$((SECONDS - started))"
