#!/usr/bin/env bash
# Container-free unit & contract tests for ops/self-host/.
# Safe to run in CI without Docker or Podman.
set -euo pipefail

SELF_HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$SELF_HOST_DIR/../.." && pwd)"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS  %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    pass "$label"
  else
    fail "$label (missing '$needle')"
  fi
}

assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if ! grep -Fq -- "$needle" <<<"$haystack"; then
    pass "$label"
  else
    fail "$label (unexpected '$needle')"
  fi
}

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/self-host-tests.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

# 1. Syntax check all bash scripts.
for script in "$SELF_HOST_DIR"/*.sh "$SELF_HOST_DIR"/test/*.sh; do
  if bash -n "$script"; then
    pass "bash -n $(basename "$script")"
  else
    fail "bash -n $(basename "$script")"
  fi
done

# 2. ShellCheck if installed.
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x -P "$SELF_HOST_DIR" "$SELF_HOST_DIR"/*.sh "$SELF_HOST_DIR"/test/*.sh; then
    pass "shellcheck passes on all ops/self-host scripts"
  else
    fail "shellcheck reported issues"
  fi
else
  printf 'SKIP  shellcheck (not installed in PATH)\n'
fi

# 3. Static security: no script passes PGPASSWORD=<value> in container engine argv.
if grep -rnE -- '-e[[:space:]]+"?PGPASSWORD=' "$SELF_HOST_DIR"/*.sh; then
  fail "found PGPASSWORD=<value> expanded in container engine arguments"
else
  pass "no script expands PGPASSWORD into container engine arguments"
fi

# 4. Static Compose security, pinning, and worker healthcheck assertions.
python3 -I - "$SELF_HOST_DIR/compose.yml" "$SELF_HOST_DIR/compose.offline.yml" <<'PY'
import re, sys

compose = open(sys.argv[1], encoding="utf-8").read()
offline = open(sys.argv[2], encoding="utf-8").read()

images = re.findall(r"^\s*image:\s*(\S+)", compose, re.M)
assert images, "no images found in compose.yml"
for img in images:
    if "${SELF_HOST_API_IMAGE" in img:
        continue
    assert "@sha256:" in img and len(img.split("@sha256:", 1)[1]) == 64, f"unpinned image: {img}"

port_lines = []
in_ports = False
ports_indent = 0
for raw_line in compose.splitlines():
    stripped = raw_line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    indent = len(raw_line) - len(raw_line.lstrip(" "))
    if stripped == "ports:":
        in_ports = True
        ports_indent = indent
        continue
    if in_ports:
        if indent <= ports_indent:
            in_ports = False
        elif stripped.startswith("- "):
            port_lines.append(stripped[2:].strip().strip('"').strip("'"))
assert len(port_lines) == 1, f"expected exactly 1 published port (nginx), found: {port_lines}"
assert port_lines[0].startswith("127.0.0.1:"), f"port not loopback-only: {port_lines[0]}"
assert "5432" not in port_lines[0] and "6379" not in port_lines[0], f"DB/Redis port published: {port_lines[0]}"

for token in (
    "read_only: true",
    "no-new-privileges:true",
    "restart: unless-stopped",
    'max-size: "10m"',
    'max-file: "3"',
    'user: "101:101"',
    'user: "70:70"',
    'user: "999:999"',
    'user: "1000:1000"',
    'network_mode: "service:nginx"',
    "solid-queue-|bin/jobs",
    "POSTGRES_INITDB_ARGS",
    "--auth-host=scram-sha-256",
    "postgres:17-alpine@sha256:",
    "redis:7-alpine@sha256:",
    "nginx-unprivileged:1.27-alpine@sha256:",
):
    assert token in compose, f"compose.yml missing {token}"

assert "internal: true" in offline, "compose.offline.yml missing internal: true"
print("compose static checks ok")
PY
pass "compose.yml and compose.offline.yml hardening, image pinning, and worker healthcheck"

# 5. Source common.sh helpers for unit tests.
# shellcheck source=common.sh
source "$SELF_HOST_DIR/common.sh"

# Reserved internal ports rejected.
for reserved in 3110 3111 5432 6379 58401; do
  if err="$( (SELF_HOST_HTTPS_PORT="$reserved" SELF_HOST_CLERK_MODE=stub validate_common_settings) 2>&1 )"; then
    fail "validate_common_settings should reject reserved port $reserved"
  else
    assert_contains "validate_common_settings rejects reserved port $reserved" "$err" "reserved internal port"
  fi
done

# Stub mode rejects unsupported root domains before install starts.
if err="$( (SELF_HOST_ROOT_DOMAIN="practice.localhost" SELF_HOST_CLERK_MODE=stub validate_common_settings) 2>&1 )"; then
  fail "validate_common_settings should reject practice.localhost in stub mode"
else
  assert_contains "stub mode rejects non-cornerstone.localhost root domain" "$err" "cornerstone.localhost"
fi

# Wall-clock wait_until exits non-zero when a slow probe exceeds the deadline.
if (wait_until "slow-probe" 1 sleep 3) 2>/dev/null; then
  fail "wait_until should fail when slow probe exceeds wall-clock deadline"
else
  pass "wait_until fails when slow probe exceeds wall-clock deadline"
fi

# Engine policy: rootless Podman only (refuses Docker and rootful Podman).
if err="$( (SELF_HOST_ENGINE=docker detect_engine) 2>&1 )"; then
  fail "detect_engine should refuse docker"
else
  assert_contains "detect_engine refuses docker plainly" "$err" "only rootless Podman is supported"
fi

mkdir -p "$TMP_ROOT/bin"
cat >"$TMP_ROOT/bin/rootful-podman" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "info" ]]; then echo "false"; exit 0; fi
exit 0
EOF
chmod +x "$TMP_ROOT/bin/rootful-podman"
if err="$( (SELF_HOST_ENGINE="$TMP_ROOT/bin/rootful-podman" SELF_HOST_TEST_CHECK_ENGINE=true detect_engine) 2>&1 )"; then
  fail "detect_engine should refuse rootful Podman"
else
  assert_contains "detect_engine refuses rootful Podman plainly" "$err" "only rootless Podman is supported"
fi
if err="$( (SELF_HOST_ENGINE="$TMP_ROOT/bin/rootful-podman" SELF_HOST_TEST_CHECK_ENGINE=true SELF_HOST_TEST_FORCE_ROOT=true detect_engine) 2>&1 )"; then
  fail "detect_engine should refuse root user"
else
  assert_contains "detect_engine refuses root user plainly" "$err" "detected root user"
fi

# 6. TLS certificate validation (valid wildcard, non-wildcard missing tenant, wrong domain, mismatched key).
mkdir -p "$TMP_ROOT/certs"
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
  -subj "/CN=*.cornerstone.localhost" \
  -addext "subjectAltName=DNS:cornerstone.localhost,DNS:*.cornerstone.localhost" \
  -keyout "$TMP_ROOT/certs/good.key" -out "$TMP_ROOT/certs/good.pem" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
  -subj "/CN=payroll.cornerstone.localhost" \
  -addext "subjectAltName=DNS:cornerstone.localhost,DNS:payroll.cornerstone.localhost,DNS:api.cornerstone.localhost,DNS:employee-api.cornerstone.localhost,DNS:harborfinch.cornerstone.localhost,DNS:wildcard-probe-tenant.cornerstone.localhost" \
  -keyout "$TMP_ROOT/certs/nowildcard.key" -out "$TMP_ROOT/certs/nowildcard.pem" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
  -subj "/CN=*.other.localhost" \
  -addext "subjectAltName=DNS:other.localhost,DNS:*.other.localhost" \
  -keyout "$TMP_ROOT/certs/other.key" -out "$TMP_ROOT/certs/other.pem" >/dev/null 2>&1

if validate_tls_cert "$TMP_ROOT/certs/good.pem" "cornerstone.localhost" "$TMP_ROOT/certs/good.key"; then
  pass "validate_tls_cert accepts valid wildcard cert + matching key"
else
  fail "validate_tls_cert rejected valid wildcard cert"
fi
if validate_tls_cert "$TMP_ROOT/certs/nowildcard.pem" "cornerstone.localhost" "$TMP_ROOT/certs/nowildcard.key"; then
  fail "validate_tls_cert should reject non-wildcard cert missing arbitrary tenant host"
else
  pass "validate_tls_cert rejects non-wildcard cert missing arbitrary tenant host"
fi
if validate_tls_cert "$TMP_ROOT/certs/other.pem" "cornerstone.localhost" "$TMP_ROOT/certs/other.key"; then
  fail "validate_tls_cert should reject wrong domain cert"
else
  pass "validate_tls_cert rejects wrong domain cert"
fi
if validate_tls_cert "$TMP_ROOT/certs/good.pem" "cornerstone.localhost" "$TMP_ROOT/certs/other.key"; then
  fail "validate_tls_cert should reject mismatched private key"
else
  pass "validate_tls_cert rejects mismatched private key"
fi

# 7. Nginx config rendering & security headers carryover.
mkdir -p "$TMP_ROOT/web/staff" "$TMP_ROOT/web/employee"
cp "$REPO_ROOT/web/public/_headers" "$TMP_ROOT/web/staff/_headers"
sed 's/{{CSP}}/default-src '\''self'\''; frame-ancestors '\''none'\''/' \
  "$REPO_ROOT/web/deploy/employee/_headers.template" >"$TMP_ROOT/web/employee/_headers"
cp "$REPO_ROOT/web/deploy/employee/_redirects" "$TMP_ROOT/web/employee/_redirects"

render_nginx_conf \
  "$TMP_ROOT/nginx-real.conf" \
  "$TMP_ROOT/web/staff/_headers" \
  "$TMP_ROOT/web/employee/_headers" \
  "$TMP_ROOT/web/employee/_redirects" \
  "cornerstone.localhost" \
  "58400" \
  "real"

real_conf="$(cat "$TMP_ROOT/nginx-real.conf")"
assert_contains "real nginx carries X-Frame-Options DENY" "$real_conf" 'add_header X-Frame-Options "DENY" always;'
assert_contains "real nginx carries X-Content-Type-Options nosniff" "$real_conf" 'add_header X-Content-Type-Options "nosniff" always;'
assert_contains "real nginx carries Referrer-Policy" "$real_conf" 'add_header Referrer-Policy "no-referrer" always;'
assert_contains "real nginx carries employee Cache-Control no-store" "$real_conf" 'add_header Cache-Control "no-store" always;'
assert_contains "real nginx proxies /api/" "$real_conf" "location /api/ {"
# shellcheck disable=SC2016
assert_contains "real nginx proxies /cable WebSocket" "$real_conf" 'proxy_set_header Upgrade $http_upgrade;'
assert_contains "real nginx rewrites /terms" "$real_conf" "rewrite ^ /legal/employee-terms-2026-12-11.html break;"
assert_not_contains "real nginx omits clerk-stub server block" "$real_conf" "clerk-stub.cornerstone.localhost"

render_nginx_conf \
  "$TMP_ROOT/nginx-stub.conf" \
  "$TMP_ROOT/web/staff/_headers" \
  "$TMP_ROOT/web/employee/_headers" \
  "$TMP_ROOT/web/employee/_redirects" \
  "cornerstone.localhost" \
  "58400" \
  "stub"

stub_conf="$(cat "$TMP_ROOT/nginx-stub.conf")"
assert_contains "stub nginx includes clerk-stub JWKS server" "$stub_conf" "server_name clerk-stub.cornerstone.localhost;"

cat >"$TMP_ROOT/bad_headers" <<'EOF'
/*
  X-Bad: value"with-quote
EOF
if (emit_nginx_headers_from_file "$TMP_ROOT/bad_headers" "" >/dev/null 2>&1); then
  fail "emit_nginx_headers_from_file should refuse quoted header injection"
else
  pass "emit_nginx_headers_from_file refuses unsafe quote characters"
fi

# 8. Runtime role SQL transformation (role_only, create, grants).
role_only_sql="$(emit_runtime_role_sql role_only "$REPO_ROOT/api/db/rls_runtime_role.sql" "testpw123")"
assert_contains "role_only SQL creates payroll_app" "$role_only_sql" "CREATE ROLE payroll_app"
assert_contains "role_only SQL sets password" "$role_only_sql" "ALTER ROLE payroll_app PASSWORD 'testpw123';"
assert_not_contains "role_only SQL omits table grants/revokes" "$role_only_sql" "REVOKE UPDATE"

create_sql="$(emit_runtime_role_sql create "$REPO_ROOT/api/db/rls_runtime_role.sql" "testpw123")"
assert_contains "create SQL creates payroll_app" "$create_sql" "CREATE ROLE payroll_app"
assert_contains "create SQL replaces \\password with ALTER ROLE" "$create_sql" "ALTER ROLE payroll_app PASSWORD 'testpw123';"
assert_not_contains "create SQL removes interactive \\password" "$create_sql" '\password payroll_app'

grants_sql="$(emit_runtime_role_sql grants "$REPO_ROOT/api/db/rls_runtime_role.sql")"
assert_not_contains "grants SQL omits CREATE ROLE" "$grants_sql" "CREATE ROLE payroll_app"
assert_not_contains "grants SQL omits ALTER ROLE PASSWORD" "$grants_sql" "ALTER ROLE payroll_app PASSWORD"
assert_contains "grants SQL keeps REVOKE on audit_logs" "$grants_sql" "REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM payroll_app;"

# 9. Stubbed container engine for script refusal, env-passing, backup/status/update tests.
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/state" "$TMP_ROOT/offline-keys"
cat >"$TMP_ROOT/bin/fake-engine" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP_ROOT/bin/fake-engine"

# install.sh refuses real mode without Clerk keys, mismatched issuer, or missing admin identity.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-install" SELF_HOST_CLERK_MODE=real \
  CLERK_SECRET_KEY="" CLERK_PUBLISHABLE_KEY="" CLERK_ISSUER="" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse real mode without Clerk keys"
else
  assert_contains "install.sh explains missing CLERK_SECRET_KEY" "$err" "CLERK_SECRET_KEY"
fi

# pk_test_Zm9vLmNsZXJrLmFjY291bnRzLmRldiQ= decodes to "foo.clerk.accounts.dev$"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-mismatch" SELF_HOST_CLERK_MODE=real \
  CLERK_SECRET_KEY="sk_test_abc" CLERK_PUBLISHABLE_KEY="pk_test_Zm9vLmNsZXJrLmFjY291bnRzLmRldiQ=" \
  CLERK_ISSUER="https://bar.clerk.accounts.dev" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse mismatched CLERK_ISSUER vs CLERK_PUBLISHABLE_KEY"
else
  assert_contains "install.sh refuses mismatched Clerk issuer/publishable key" "$err" "does not match CLERK_PUBLISHABLE_KEY"
fi

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-admin" SELF_HOST_CLERK_MODE=real \
  CLERK_SECRET_KEY="sk_test_abc" CLERK_PUBLISHABLE_KEY="pk_test_Zm9vLmNsZXJrLmFjY291bnRzLmRldiQ=" \
  CLERK_ISSUER="https://foo.clerk.accounts.dev" SH_ADMIN_EMAIL="" SH_ADMIN_CLERK_ID="" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse real mode without SH_ADMIN_EMAIL"
else
  assert_contains "install.sh requires SH_ADMIN_EMAIL in real mode" "$err" "SH_ADMIN_EMAIL"
fi

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-admin-id" SELF_HOST_CLERK_MODE=real \
  CLERK_SECRET_KEY="sk_test_abc" CLERK_PUBLISHABLE_KEY="pk_test_Zm9vLmNsZXJrLmFjY291bnRzLmRldiQ=" \
  CLERK_ISSUER="https://foo.clerk.accounts.dev" SH_ADMIN_EMAIL="admin@example.com" SH_ADMIN_CLERK_ID="bad_id" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse invalid SH_ADMIN_CLERK_ID"
else
  assert_contains "install.sh requires valid SH_ADMIN_CLERK_ID" "$err" "SH_ADMIN_CLERK_ID"
fi

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-cert" SELF_HOST_CLERK_MODE=stub \
  TLS_CERT_FILE="$TMP_ROOT/certs/other.pem" TLS_KEY_FILE="$TMP_ROOT/certs/other.key" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse operator TLS cert for wrong domain"
else
  assert_contains "install.sh rejects wrong-domain operator TLS cert" "$err" "operator-supplied TLS certificate/key"
fi

# install.sh refuses non-.localhost domain.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-domain" SELF_HOST_ROOT_DOMAIN="payroll.example.com" \
  SELF_HOST_CLERK_MODE=stub "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse non-.localhost domain"
else
  assert_contains "install.sh explains .localhost domain rule" "$err" ".localhost"
fi

# install.sh checks activation.json passed boolean and reloads nginx.
install_src="$(cat "$SELF_HOST_DIR/install.sh")"
assert_contains "install.sh reloads nginx in place" "$install_src" 'nginx -s reload'
assert_contains "install.sh checks activation passed boolean" "$install_src" 'activation_passed'

# 10. Backup refusal, quiesce/restart on failure, and CMS round-trip.
mkdir -p "$TMP_ROOT/state/backup-test/certs"
cat >"$TMP_ROOT/state/backup-test/secrets.env" <<'EOF'
SH_PG_SUPER_PASSWORD=supersecret
SH_OWNER_PASSWORD=ownersecret
SH_APP_PASSWORD=appsecret
EOF
chmod 600 "$TMP_ROOT/state/backup-test/secrets.env"

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/nonexistent.pem" 2>&1)"; then
  fail "backup.sh should refuse missing recipient cert"
else
  assert_contains "backup.sh explains missing recipient cert" "$err" "missing backup recipient certificate"
fi

openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
  -subj "/CN=Self-Host Test Backup" \
  -keyout "$TMP_ROOT/offline-keys/backup-private-key.pem" \
  -out "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" >/dev/null 2>&1
cp "$TMP_ROOT/offline-keys/backup-private-key.pem" "$TMP_ROOT/state/backup-test/certs/backup-private-key.pem"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "backup.sh should refuse when private key sits next to cert"
else
  assert_contains "backup.sh refuses co-located private key" "$err" "move the private key off this server"
fi
rm -f "$TMP_ROOT/state/backup-test/certs/backup-private-key.pem"

# Verify backup.sh pauses ONLY running app containers, restarts ONLY those on
# failure, and NEVER puts PGPASSWORD in engine argv!
ENGINE_LOG="$TMP_ROOT/backup-engine.log"
cat >"$TMP_ROOT/bin/mock-backup-engine" <<'EOF'
#!/usr/bin/env bash
printf 'ARGV:%s\n' "$*" >>"$MOCK_LOG"
case "$1" in
  ps)
    case "$*" in
      *service=postgres*) echo "p_postgres_1" ;;
      *service=worker*) echo "p_worker_1" ;;
      *service=employee-api*) echo "p_employee_1" ;;
      *service=staff-api*) echo "p_staff_1" ;;
    esac
    ;;
  inspect)
    # worker and staff are running; employee-api was already stopped
    case "$*" in
      *p_worker_1*|*p_staff_1*) echo "true" ;;
      *) echo "false" ;;
    esac
    ;;
  stop|start)
    exit 0
    ;;
  exec)
    # Fail during counts/dump to verify EXIT trap restarts only running containers
    exit 1
    ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/mock-backup-engine"

if MOCK_LOG="$ENGINE_LOG" SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-backup-engine" \
  SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" >/dev/null 2>&1; then
  fail "backup.sh should fail when mock exec fails"
else
  log_txt="$(cat "$ENGINE_LOG")"
  assert_contains "backup.sh paused running worker" "$log_txt" "stop -t 15 p_worker_1"
  assert_contains "backup.sh paused running staff-api" "$log_txt" "stop -t 15 p_staff_1"
  assert_not_contains "backup.sh did not pause already-stopped employee-api" "$log_txt" "stop -t 15 p_employee_1"
  assert_contains "backup.sh restarted worker on failure" "$log_txt" "start p_worker_1"
  assert_contains "backup.sh restarted staff-api on failure" "$log_txt" "start p_staff_1"
  assert_not_contains "backup.sh did not start previously stopped employee-api" "$log_txt" "start p_employee_1"
  assert_not_contains "backup.sh never placed owner password in argv" "$log_txt" "ownersecret"
fi

# OpenSSL 3+ CMS encrypt/decrypt round-trip (avoids pipeline rejected by ShellCheck 0.12 SC2337).
openssl_ver="$(openssl version)"
if [[ "$openssl_ver" =~ ^OpenSSL\ [3-9]\. ]]; then
  printf 'cornerstone-practice-payload-%s\n' "42" >"$TMP_ROOT/plain.bin"
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER \
    -in "$TMP_ROOT/plain.bin" -out "$TMP_ROOT/plain.cms" \
    "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem"
  openssl cms -cmsout -noout -inform DER -in "$TMP_ROOT/plain.cms" >/dev/null
  openssl cms -decrypt -binary -inform DER \
    -in "$TMP_ROOT/plain.cms" \
    -inkey "$TMP_ROOT/offline-keys/backup-private-key.pem" \
    -out "$TMP_ROOT/decrypted.bin"
  assert_eq "OpenSSL 3+ CMS AES-256-GCM round-trip matches byte-for-byte" \
    "$(cat "$TMP_ROOT/plain.bin")" "$(cat "$TMP_ROOT/decrypted.bin")"
else
  printf 'SKIP  OpenSSL 3+ CMS round-trip (host has %s)\n' "$openssl_ver"
fi

# 11. restore.sh refuses SHA-256 mismatch and checks storage BEFORE touching DB.
mkdir -p "$TMP_ROOT/bad-backup"
printf 'tampered' >"$TMP_ROOT/bad-backup/database.dump.cms"
printf 'tampered' >"$TMP_ROOT/bad-backup/storage.tar.gz.cms"
cat >"$TMP_ROOT/bad-backup/manifest.json" <<'EOF'
{
  "database_archive": { "sha256": "0000000000000000000000000000000000000000000000000000000000000000" },
  "storage_archive": { "sha256": "0000000000000000000000000000000000000000000000000000000000000000", "file_count": 0 },
  "counts": { "schema_max_version": "1", "tables": {} }
}
EOF
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/restore.sh" --backup "$TMP_ROOT/bad-backup" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" 2>&1)"; then
  fail "restore.sh should refuse SHA-256 mismatch"
else
  assert_contains "restore.sh catches SHA-256 mismatch" "$err" "SHA-256 mismatch"
fi

# Non-empty storage volume refused BEFORE pg_restore runs.
good_db_sha="$(openssl dgst -sha256 -r "$TMP_ROOT/bad-backup/database.dump.cms" | awk '{print $1}')"
good_st_sha="$(openssl dgst -sha256 -r "$TMP_ROOT/bad-backup/storage.tar.gz.cms" | awk '{print $1}')"
cat >"$TMP_ROOT/bad-backup/manifest.json" <<EOF
{
  "database_archive": { "sha256": "$good_db_sha" },
  "storage_archive": { "sha256": "$good_st_sha", "file_count": 1 },
  "counts": { "schema_max_version": "1", "tables": {} }
}
EOF
cat >"$TMP_ROOT/bin/mock-nonempty-storage" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) echo "p_postgres_1" ;;
  run) echo "3" ;;
  exec) echo "UNEXPECTED_DB_EXEC" >&2; exit 99 ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/mock-nonempty-storage"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-nonempty-storage" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/restore.sh" --backup "$TMP_ROOT/bad-backup" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" 2>&1)"; then
  fail "restore.sh should refuse non-empty storage before DB restore"
else
  assert_contains "restore.sh refuses non-empty storage up front" "$err" "already has 3 file(s)"
  assert_not_contains "restore.sh did not touch DB when storage non-empty" "$err" "UNEXPECTED_DB_EXEC"
fi

# 12. status.sh continues when redis is missing and reports explicit rls:status error.
cat >"$TMP_ROOT/bin/mock-status-engine" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps)
    case "$*" in
      *service=redis*) exit 0 ;;
      *service=postgres*) echo "p_postgres_1" ;;
      *service=nginx*) echo "p_nginx_1" ;;
      *) exit 0 ;;
    esac
    ;;
  exec) echo "payroll_app|f|f" ;;
  run) echo "boom from rls probe" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/mock-status-engine"
mkdir -p "$TMP_ROOT/state/backup-test/env" "$TMP_ROOT/state/backup-test/backups"
: >"$TMP_ROOT/state/backup-test/env/maint.env"
cat >"$TMP_ROOT/state/backup-test/secrets.env" <<'EOF'
SH_PG_SUPER_PASSWORD=supersecret
SH_OWNER_PASSWORD=ownersecret
SH_APP_PASSWORD=appsecret
EOF
chmod 600 "$TMP_ROOT/state/backup-test/secrets.env"
status_out="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-status-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" "$SELF_HOST_DIR/status.sh" 2>&1)"
assert_contains "status.sh reports missing redis without aborting" "$status_out" "unavailable (redis container not found)"
assert_contains "status.sh still prints runtime role check after missing redis" "$status_out" "payroll_app|f|f"
assert_contains "status.sh reports explicit rls:status probe error" "$status_out" "ERROR (rls:status probe failed)"

# 12b. restore.sh creates payroll_app role BEFORE pg_restore and prints recovery on mid-restore failure.
if [[ "$openssl_ver" =~ ^OpenSSL\ [3-9]\. ]]; then
  cat >"$TMP_ROOT/bin/mock-restore-fail" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    *PGPASSWORD=*) echo "LEAKED_ARGV:$arg" >&2; exit 88 ;;
  esac
done
case "$1" in
  ps) echo "p_postgres_1" ;;
  run) echo "0" ;;
  exec)
    printf 'EXEC:%s|ENV_PG=%s\n' "$*" "${PGPASSWORD:-}" >>"${MOCK_LOG_FILE}"
    if [[ "$*" == *"pg_restore"* ]]; then
      echo "simulated mid-restore failure" >&2
      exit 77
    fi
    if [[ "$*" == *"pg_database"* ]]; then
      echo "1"
    elif [[ "$*" == *"pg_roles"* ]]; then
      echo "0"
    elif [[ "$*" == *"pg_class"* || "$*" == *"pg_tables"* ]]; then
      echo "0"
    fi
    ;;
esac
EOF
  chmod +x "$TMP_ROOT/bin/mock-restore-fail"
  mkdir -p "$TMP_ROOT/valid-cms-backup"
  printf 'fake-dump' >"$TMP_ROOT/fake.dump"
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER \
    -in "$TMP_ROOT/fake.dump" -out "$TMP_ROOT/valid-cms-backup/database.dump.cms" \
    "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem"
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER \
    -in "$TMP_ROOT/fake.dump" -out "$TMP_ROOT/valid-cms-backup/storage.tar.gz.cms" \
    "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem"
  v_db_sha="$(openssl dgst -sha256 -r "$TMP_ROOT/valid-cms-backup/database.dump.cms" | awk '{print $1}')"
  v_st_sha="$(openssl dgst -sha256 -r "$TMP_ROOT/valid-cms-backup/storage.tar.gz.cms" | awk '{print $1}')"
  cat >"$TMP_ROOT/valid-cms-backup/manifest.json" <<EOF
{
  "database_archive": { "sha256": "$v_db_sha" },
  "storage_archive": { "sha256": "$v_st_sha", "file_count": 0 },
  "counts": { "schema_max_version": "1", "tables": {} }
}
EOF
  RESTORE_LOG="$TMP_ROOT/restore-calls.log"
  : >"$RESTORE_LOG"
  if err="$(MOCK_LOG_FILE="$RESTORE_LOG" SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-restore-fail" \
    SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
    "$SELF_HOST_DIR/restore.sh" --backup "$TMP_ROOT/valid-cms-backup" \
    --key "$TMP_ROOT/offline-keys/backup-private-key.pem" --database test_restore_db 2>&1)"; then
    fail "restore.sh should fail when pg_restore fails"
  else
    assert_not_contains "restore.sh never passes PGPASSWORD in argv" "$err" "LEAKED_ARGV"
    assert_contains "restore.sh prints half-finished recovery instructions" "$err" "restore failed partway after writing to 'test_restore_db'"
    assert_contains "restore.sh recovery names the target DB to drop" "$err" "DROP DATABASE IF EXISTS test_restore_db WITH (FORCE);"
    rlog="$(cat "$RESTORE_LOG")"
    assert_contains "restore.sh passes PGPASSWORD via env to pg_restore" "$rlog" "ENV_PG=ownersecret"
    assert_contains "restore.sh queried pg_roles before pg_restore" "$rlog" "pg_roles"
    assert_contains "restore.sh invoked pg_restore" "$rlog" "pg_restore"
    role_line="$(grep -n 'pg_roles' "$RESTORE_LOG" | head -n 1 | cut -d: -f1)"
    restore_line="$(grep -n 'pg_restore' "$RESTORE_LOG" | head -n 1 | cut -d: -f1)"
    if (( role_line < restore_line )); then
      pass "restore.sh ensures payroll_app role before pg_restore"
    else
      fail "restore.sh did not ensure payroll_app role before pg_restore"
    fi
  fi
fi

# 12c. Real activation_passed function from common.sh (not a copy).
mkdir -p "$TMP_ROOT/act-test"
printf '{"passed": false}\n' >"$TMP_ROOT/act-test/false.json"
printf '{"passed": true}\n' >"$TMP_ROOT/act-test/true.json"
if activation_passed "$TMP_ROOT/act-test/missing.json"; then
  fail "activation_passed should reject missing file"
else
  pass "activation_passed rejects missing file"
fi
if activation_passed "$TMP_ROOT/act-test/false.json"; then
  fail "activation_passed should reject passed:false"
else
  pass "activation_passed rejects passed:false"
fi
if activation_passed "$TMP_ROOT/act-test/true.json"; then
  pass "activation_passed accepts passed:true"
else
  fail "activation_passed should accept passed:true"
fi

# 12d. Nginx X-Forwarded-For uses $remote_addr (not $proxy_add_x_forwarded_for) and /assets/ omits `always` on Cache-Control.
nginx_real_body="$(cat "$TMP_ROOT/nginx-real.conf")"
# shellcheck disable=SC2016
assert_contains "nginx sets X-Forwarded-For to \$remote_addr" "$nginx_real_body" 'proxy_set_header X-Forwarded-For $remote_addr;'
assert_not_contains "nginx never sends proxy_add_x_forwarded_for" "$nginx_real_body" 'proxy_add_x_forwarded_for'
assert_contains "nginx /assets/ sets immutable Cache-Control without always" "$nginx_real_body" 'add_header Cache-Control "public, max-age=31536000, immutable";'
assert_not_contains "nginx /assets/ does not add immutable Cache-Control on 404" "$nginx_real_body" 'add_header Cache-Control "public, max-age=31536000, immutable" always;'

# 12e. restore.sh refuses PostgreSQL system databases by name.
for sysdb in postgres template0 template1; do
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
    "$SELF_HOST_DIR/restore.sh" --backup "$TMP_ROOT/bad-backup" \
    --key "$TMP_ROOT/offline-keys/backup-private-key.pem" --database "$sysdb" 2>&1)"; then
    fail "restore.sh should refuse system database $sysdb"
  else
    assert_contains "restore.sh refuses system database $sysdb" "$err" "system database '$sysdb'"
  fi
done

# 12f. backup.sh fails loudly on container engine error (never misclassifies as stopped).
cat >"$TMP_ROOT/bin/mock-engine-error" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps)
    if [[ "$*" == *"service=postgres"* ]]; then echo "p_postgres_1"; exit 0; fi
    echo "podman socket error" >&2
    exit 125
    ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/mock-engine-error"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-engine-error" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "backup.sh should fail when engine ps fails"
else
  assert_contains "backup.sh fails on engine query error" "$err" "failed to query container engine"
fi

cat >"$TMP_ROOT/bin/mock-inspect-error" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps)
    case "$*" in
      *service=postgres*) echo "p_postgres_1" ;;
      *service=worker*) echo "p_worker_1" ;;
      *) exit 0 ;;
    esac
    ;;
  inspect) echo "inspect error" >&2; exit 125 ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/mock-inspect-error"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-inspect-error" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "backup.sh should fail when engine inspect fails"
else
  assert_contains "backup.sh fails on container inspect error" "$err" "failed to inspect running state"
fi

# 12g. install.sh refuses to generate secrets.env when Postgres volume exists OR volume query errors, and refuses checkout commit mismatch.
cat >"$TMP_ROOT/bin/mock-vol-exists" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "volume" && "$2" == "ls" ]]; then
  echo "practice-install_postgres_data"
  exit 0
fi
exit 0
EOF
chmod +x "$TMP_ROOT/bin/mock-vol-exists"
mkdir -p "$TMP_ROOT/state/missing-secrets"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-vol-exists" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/missing-secrets" SELF_HOST_CLERK_MODE=stub \
  "$SELF_HOST_DIR/install.sh" --skip-build 2>&1)"; then
  fail "install.sh should refuse to generate secrets over an existing volume"
else
  assert_contains "install.sh refuses generating new secrets over existing volume" "$err" "refusing to generate new encryption keys"
  if [[ ! -f "$TMP_ROOT/state/missing-secrets/secrets.env" ]]; then
    pass "install.sh did not create secrets.env over existing volume"
  else
    fail "install.sh created secrets.env despite refusal"
  fi
fi

cat >"$TMP_ROOT/bin/mock-vol-error" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "volume" && "$2" == "ls" ]]; then
  echo "engine socket failure" >&2
  exit 125
fi
exit 0
EOF
chmod +x "$TMP_ROOT/bin/mock-vol-error"
mkdir -p "$TMP_ROOT/state/missing-secrets-err"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-vol-error" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/missing-secrets-err" SELF_HOST_CLERK_MODE=stub \
  "$SELF_HOST_DIR/install.sh" --skip-build 2>&1)"; then
  fail "install.sh should stop when volume ls fails"
else
  assert_contains "install.sh fails on engine volume error instead of assuming no volume" "$err" "failed to query container volumes"
  if [[ ! -f "$TMP_ROOT/state/missing-secrets-err/secrets.env" ]]; then
    pass "install.sh did not create secrets.env on volume query error"
  else
    fail "install.sh created secrets.env despite volume query error"
  fi
fi

mkdir -p "$TMP_ROOT/state/commit-mismatch"
echo "0000000000000000000000000000000000000000" >"$TMP_ROOT/state/commit-mismatch/installed-commit"
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/commit-mismatch" SELF_HOST_CLERK_MODE=stub \
  "$SELF_HOST_DIR/install.sh" --skip-build 2>&1)"; then
  fail "install.sh should refuse checkout differing from installed-commit"
else
  assert_contains "install.sh refuses commit mismatch and points to update.sh" "$err" "run ops/self-host/update.sh to upgrade"
fi

# 12h. Shared state lock refuses concurrent script while allowing nested child.
mkdir -p "$TMP_ROOT/state/lock test dir"
(
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/lock test dir"
  acquire_state_lock
  trap release_fallback_lock EXIT
  # Nested child inheriting SELF_HOST_LOCK_HELD_DIR must succeed without deadlocking.
  # shellcheck disable=SC2016
  if bash -c 'source "$1/common.sh"; SELF_HOST_STATE_DIR="$2"; acquire_state_lock' _ "$SELF_HOST_DIR" "$TMP_ROOT/state/lock test dir"; then
    echo "NESTED_OK" >"$TMP_ROOT/lock-nested.txt"
  fi
  # Independent concurrent process (without SELF_HOST_LOCK_HELD_DIR) must fail.
  # shellcheck disable=SC2016
  if err="$(env -u SELF_HOST_LOCK_HELD_DIR bash -c 'source "$1/common.sh"; SELF_HOST_STATE_DIR="$2"; acquire_state_lock' _ "$SELF_HOST_DIR" "$TMP_ROOT/state/lock test dir" 2>&1)"; then
    echo "CONCURRENT_UNEXPECTED_OK" >"$TMP_ROOT/lock-concurrent.txt"
  else
    printf '%s\n' "$err" >"$TMP_ROOT/lock-concurrent.txt"
  fi
)
assert_eq "state lock allows nested child without deadlock" "NESTED_OK" "$(cat "$TMP_ROOT/lock-nested.txt" 2>/dev/null || true)"
assert_contains "state lock refuses concurrent second script (with space in dir)" "$(cat "$TMP_ROOT/lock-concurrent.txt" 2>/dev/null || true)" "already running"

# 13. update.sh refusal paths: missing install, interrupted marker, conflicting installed port.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/update.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "update.sh should refuse without existing install"
else
  assert_contains "update.sh explains missing install" "$err" "no existing install found"
fi

echo "abc123" >"$TMP_ROOT/state/backup-test/installed-commit"
cat >"$TMP_ROOT/state/backup-test/install.env" <<'EOF'
INSTALLED_PROJECT_NAME=practice-install
INSTALLED_ROOT_DOMAIN=cornerstone.localhost
INSTALLED_HTTPS_PORT=60000
INSTALLED_CLERK_MODE=stub
INSTALLED_OFFLINE=false
EOF

# Every script refuses mismatched COMPOSE_PROJECT_NAME against install.env.
for script_args in \
  "install.sh --skip-build" \
  "backup.sh --cert $TMP_ROOT/state/backup-test/certs/backup-recipient.pem" \
  "restore.sh --backup $TMP_ROOT/bad-backup --key $TMP_ROOT/offline-keys/backup-private-key.pem" \
  "update.sh --cert $TMP_ROOT/state/backup-test/certs/backup-recipient.pem" \
  "rollback.sh --key $TMP_ROOT/offline-keys/backup-private-key.pem" \
  "status.sh"; do
  # shellcheck disable=SC2086
  if err="$(COMPOSE_PROJECT_NAME=other-proj SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
    "$SELF_HOST_DIR"/$script_args 2>&1)"; then
    fail "${script_args%% *} should refuse mismatched COMPOSE_PROJECT_NAME"
  else
    assert_contains "${script_args%% *} refuses mismatched COMPOSE_PROJECT_NAME" "$err" "differs from installed project (practice-install)"
  fi
done

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" SELF_HOST_HTTPS_PORT=58400 \
  "$SELF_HOST_DIR/update.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "update.sh should refuse conflicting HTTPS port override"
else
  assert_contains "update.sh refuses conflicting port override" "$err" "differs from installed port (60000)"
fi

write_update_marker "$TMP_ROOT/state/backup-test/update-in-progress" \
  "migrating_live" "2027-01-03T00:00:00Z" "abc123" "def456" "/tmp/b" "20270103T000000Z" \
  "ops/self-host/rollback.sh --key /path/to/key.pem --yes-lose-changes-since 20270103T000000Z"

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/update.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "update.sh should refuse retry while update-in-progress marker exists"
else
  assert_contains "update.sh blocks retry on interrupted update marker" "$err" "previous update did not finish"
  assert_contains "update.sh prints marker next_command" "$err" "rollback.sh --key /path/to/key.pem --yes-lose-changes-since 20270103T000000Z"
fi

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" SELF_HOST_CLERK_MODE=stub \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse while update-in-progress marker exists"
else
  assert_contains "install.sh blocks while update-in-progress marker exists" "$err" "interrupted update marker exists"
  assert_contains "install.sh prints marker next_command" "$err" "rollback.sh --key /path/to/key.pem --yes-lose-changes-since 20270103T000000Z"
fi

# 14. rollback.sh pre-live refusal, leftover rollback mismatch, snapshot verification, confirmation gate, wrong-key refusal.
if [[ "$openssl_ver" =~ ^OpenSSL\ [3-9]\. ]]; then
  mkdir -p "$TMP_ROOT/state/rb-test/web/staff.prev" "$TMP_ROOT/state/rb-test/web/employee.prev"
  cp "$TMP_ROOT/state/backup-test/secrets.env" "$TMP_ROOT/state/rb-test/secrets.env"
  cp "$TMP_ROOT/state/backup-test/install.env" "$TMP_ROOT/state/rb-test/install.env"
  cat >"$TMP_ROOT/valid-cms-backup/manifest.json" <<EOF
{
  "created_at": "20270103T010203Z",
  "database_archive": { "sha256": "$v_db_sha" },
  "storage_archive": { "sha256": "$v_st_sha", "file_count": 0 },
  "counts": { "schema_max_version": "1", "tables": {} }
}
EOF
  head_sha="$(git -C "$REPO_ROOT" rev-parse HEAD)"
  printf '%s\n' "$head_sha" >"$TMP_ROOT/state/rb-test/web/staff.prev/.snapshot-commit"
  printf '%s\n' "$head_sha" >"$TMP_ROOT/state/rb-test/web/employee.prev/.snapshot-commit"
  cat >"$TMP_ROOT/state/rb-test/previous-release.env" <<EOF
PREV_SNAPSHOT_COMMIT=${head_sha}
PREV_SNAPSHOT_IMAGE_ID=sha256:previmgid123
EOF
  cat >"$TMP_ROOT/state/rb-test/last-update.env" <<EOF
PREV_COMMIT=${head_sha}
TARGET_COMMIT=${head_sha}
BACKUP_DIR=$(sh_quote "$TMP_ROOT/valid-cms-backup")
BACKUP_CREATED_AT=20270103T010203Z
EOF

  # Pre-live update-in-progress phase refused by rollback.sh with marker's own command.
  write_update_marker "$TMP_ROOT/state/rb-test/update-in-progress" \
    "building" "2027-01-03T00:00:00Z" "$head_sha" "$head_sha" "$TMP_ROOT/valid-cms-backup" "20270103T010203Z" \
    "git checkout $head_sha && rm -f marker && ops/self-host/install.sh --skip-build"
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/rollback.sh" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" \
    --yes-lose-changes-since 20270103T010203Z 2>&1)"; then
    fail "rollback.sh should refuse pre-live update phase"
  else
    assert_contains "rollback.sh refuses pre-live update phase" "$err" "stopped in pre-live phase 'building'"
    assert_contains "rollback.sh prints pre-live marker next_command" "$err" "ops/self-host/install.sh --skip-build"
  fi
  rm -f "$TMP_ROOT/state/rb-test/update-in-progress"

  # Leftover rollback-in-progress for backup A refuses rollback to backup B (and blocks install.sh/update.sh).
  cat >"$TMP_ROOT/state/rb-test/rollback-in-progress" <<EOF
KEPT_DB=cornerstone_payroll_before_rollback_20270101000000
KEPT_STORAGE_VOL=practice-install_storage_before_rollback_20270101000000
KEPT_STORAGE_COPIED=true
PREV_COMMIT=${head_sha}
BACKUP_DIR=/nonexistent/backup-A
BACKUP_CREATED_AT=20270101T000000Z
EOF
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/rollback.sh" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" \
    --yes-lose-changes-since 20270103T010203Z 2>&1)"; then
    fail "rollback.sh should refuse mismatched leftover rollback-in-progress"
  else
    assert_contains "rollback.sh refuses mismatched leftover rollback-in-progress" "$err" "unfinished rollback for /nonexistent/backup-A"
  fi
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" SELF_HOST_CLERK_MODE=stub \
    "$SELF_HOST_DIR/install.sh" --skip-build 2>&1)"; then
    fail "install.sh should refuse while rollback-in-progress exists"
  else
    assert_contains "install.sh refuses while rollback-in-progress exists" "$err" "unfinished rollback marker exists"
  fi
  echo "$head_sha" >"$TMP_ROOT/state/rb-test/installed-commit"
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/update.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
    fail "update.sh should refuse while rollback-in-progress exists"
  else
    assert_contains "update.sh refuses while rollback-in-progress exists" "$err" "unfinished rollback marker exists"
  fi
  rm -f "$TMP_ROOT/state/rb-test/rollback-in-progress"

  # Refuses without --yes-lose-changes-since.
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/rollback.sh" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" 2>&1)"; then
    fail "rollback.sh should refuse without --yes-lose-changes-since"
  else
    assert_contains "rollback.sh explains data loss since backup time" "$err" "everything entered since 20270103T010203Z"
    assert_contains "rollback.sh prints required confirmation flag" "$err" "--yes-lose-changes-since 20270103T010203Z"
  fi

  # Refuses mismatched :previous image ID before decrypting or mutating anything.
  cat >"$TMP_ROOT/bin/mock-rb-badimg" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  image)
    if [[ "$2" == "inspect" ]]; then echo "sha256:WRONG_ID"; fi
    exit 0
    ;;
  stop|exec|volume) echo "UNEXPECTED_MUTATION:$*" >&2; exit 99 ;;
esac
EOF
  chmod +x "$TMP_ROOT/bin/mock-rb-badimg"
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-rb-badimg" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/rollback.sh" --key "$TMP_ROOT/offline-keys/backup-private-key.pem" \
    --yes-lose-changes-since 20270103T010203Z 2>&1)"; then
    fail "rollback.sh should refuse mismatched :previous image ID"
  else
    assert_contains "rollback.sh refuses mismatched :previous image ID" "$err" "does not match recorded snapshot ID"
    assert_not_contains "rollback.sh did not mutate on bad image ID" "$err" "UNEXPECTED_MUTATION"
  fi

  # Refuses wrong private key before stopping containers or modifying DB.
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=wrong-key" \
    -keyout "$TMP_ROOT/wrong-private.pem" -out "$TMP_ROOT/wrong-pub.pem" >/dev/null 2>&1
  cat >"$TMP_ROOT/bin/mock-rb-keycheck" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  image)
    if [[ "$2" == "inspect" ]]; then echo "sha256:previmgid123"; fi
    exit 0
    ;;
  stop|exec|volume) echo "UNEXPECTED_MUTATION:$*" >&2; exit 99 ;;
esac
EOF
  chmod +x "$TMP_ROOT/bin/mock-rb-keycheck"
  if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/mock-rb-keycheck" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
    SELF_HOST_STATE_DIR="$TMP_ROOT/state/rb-test" \
    "$SELF_HOST_DIR/rollback.sh" --key "$TMP_ROOT/wrong-private.pem" \
    --yes-lose-changes-since 20270103T010203Z 2>&1)"; then
    fail "rollback.sh should refuse wrong key"
  else
    assert_contains "rollback.sh rejects wrong private key up front" "$err" "cannot decrypt"
    assert_not_contains "rollback.sh did not mutate containers/DB on pre-flight refusal" "$err" "UNEXPECTED_MUTATION"
  fi
fi

# 15. update.sh prints single rollback.sh command and records post-stop backup.
update_src="$(cat "$SELF_HOST_DIR/update.sh")"
assert_contains "update.sh delegates rollback to rollback.sh" "$update_src" 'ops/self-host/rollback.sh'
assert_contains "update.sh takes post-stop final backup" "$update_src" 'set_phase "final_backup"'
assert_contains "update.sh traps INT, TERM, and HUP with shared handler" "$update_src" 'self_host_handle_signal update TERM'
# shellcheck disable=SC2016
assert_contains "update.sh records container before stopping" "$update_src" 'stopped_app_containers+=("$cid")'
done_line="$(grep -n '^LIVE_PHASE="done"$' "$SELF_HOST_DIR/update.sh" | head -n 1 | cut -d: -f1)"
# shellcheck disable=SC2016
rm_marker_line="$(grep -n 'rm -f "\$in_progress_file"' "$SELF_HOST_DIR/update.sh" | tail -n 1 | cut -d: -f1)"
if [[ -n "$done_line" && -n "$rm_marker_line" ]] && (( done_line > rm_marker_line )); then
  pass "update.sh stays in live phase until facts are saved and marker is removed"
else
  fail "update.sh marked LIVE_PHASE=done before saving facts and removing marker"
fi

# 16. Real self_host_handle_signal from common.sh turns TERM and HUP into non-zero exit status.
for sig in TERM HUP; do
  if python3 -I - "$sig" "$SELF_HOST_DIR/common.sh" <<'PY' >"$TMP_ROOT/sig-$sig.out" 2>&1
import os, signal, sys
sig, common_path = sys.argv[1], sys.argv[2]
signal.signal(signal.SIGHUP, signal.SIG_DFL)
signal.signal(signal.SIGTERM, signal.SIG_DFL)
script = (
    'set -euo pipefail; '
    'source "$1"; '
    'trap "self_host_handle_signal test-update TERM building" TERM; '
    'trap "self_host_handle_signal test-update HUP building" HUP; '
    'trap \'st=$?; echo EXIT_STATUS=$st\' EXIT; '
    f'kill -s {sig} $$'
)
os.execvp("bash", ["bash", "-c", script, "_", common_path])
PY
  then
    fail "real signal handler for $sig should exit non-zero"
  else
    assert_not_contains "EXIT trap after real SIG$sig handler never gets status 0" "$(cat "$TMP_ROOT/sig-$sig.out")" "EXIT_STATUS=0"
    assert_contains "real SIG$sig handler logs interrupted phase" "$(cat "$TMP_ROOT/sig-$sig.out")" "interrupted by SIG$sig during phase 'building'"
  fi
done

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
