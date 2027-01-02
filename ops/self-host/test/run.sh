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

# 3. Static Compose security & pinning assertions.
python3 -I - "$SELF_HOST_DIR/compose.yml" "$SELF_HOST_DIR/compose.offline.yml" <<'PY'
import re, sys

compose = open(sys.argv[1], encoding="utf-8").read()
offline = open(sys.argv[2], encoding="utf-8").read()

# Every external image must be pinned by @sha256: digest.
images = re.findall(r"^\s*image:\s*(\S+)", compose, re.M)
assert images, "no images found in compose.yml"
for img in images:
    if "${SELF_HOST_API_IMAGE" in img:
        continue
    assert "@sha256:" in img and len(img.split("@sha256:", 1)[1]) == 64, f"unpinned image: {img}"

# Published ports must only bind 127.0.0.1 and never expose 5432 or 6379.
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

# Hardening checks present.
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
    "postgres:17-alpine@sha256:",
    "redis:7-alpine@sha256:",
    "nginx-unprivileged:1.27-alpine@sha256:",
):
    assert token in compose, f"compose.yml missing {token}"

assert "internal: true" in offline, "compose.offline.yml missing internal: true"
print("compose static checks ok")
PY
pass "compose.yml and compose.offline.yml hardening and image pinning"

# 4. Nginx config rendering & security headers carryover.
# shellcheck source=common.sh
source "$SELF_HOST_DIR/common.sh"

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

# Injection refusal test on headers file.
cat >"$TMP_ROOT/bad_headers" <<'EOF'
/*
  X-Bad: value"with-quote
EOF
if (emit_nginx_headers_from_file "$TMP_ROOT/bad_headers" "" >/dev/null 2>&1); then
  fail "emit_nginx_headers_from_file should refuse quoted header injection"
else
  pass "emit_nginx_headers_from_file refuses unsafe quote characters"
fi

# 5. Runtime role SQL transformation (create vs grants).
create_sql="$(emit_runtime_role_sql create "$REPO_ROOT/api/db/rls_runtime_role.sql" "testpw123")"
assert_contains "create SQL creates payroll_app" "$create_sql" "CREATE ROLE payroll_app"
assert_contains "create SQL replaces \\password with ALTER ROLE" "$create_sql" "ALTER ROLE payroll_app PASSWORD 'testpw123';"
assert_not_contains "create SQL removes interactive \\password" "$create_sql" '\password payroll_app'

grants_sql="$(emit_runtime_role_sql grants "$REPO_ROOT/api/db/rls_runtime_role.sql")"
assert_not_contains "grants SQL omits CREATE ROLE" "$grants_sql" "CREATE ROLE payroll_app"
assert_not_contains "grants SQL omits ALTER ROLE PASSWORD" "$grants_sql" "ALTER ROLE payroll_app PASSWORD"
assert_contains "grants SQL keeps REVOKE on audit_logs" "$grants_sql" "REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM payroll_app;"

# 6. Stubbed container engine for script refusal & CMS round-trip tests.
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/state" "$TMP_ROOT/offline-keys"
cat >"$TMP_ROOT/bin/fake-engine" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP_ROOT/bin/fake-engine"

# install.sh refuses real mode without Clerk keys.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-install" SELF_HOST_CLERK_MODE=real \
  CLERK_SECRET_KEY="" CLERK_PUBLISHABLE_KEY="" CLERK_ISSUER="" \
  "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse real mode without Clerk keys"
else
  assert_contains "install.sh explains missing CLERK_SECRET_KEY" "$err" "CLERK_SECRET_KEY"
fi

# install.sh refuses non-.localhost domain.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/refuse-domain" SELF_HOST_ROOT_DOMAIN="payroll.example.com" \
  SELF_HOST_CLERK_MODE=stub "$SELF_HOST_DIR/install.sh" 2>&1)"; then
  fail "install.sh should refuse non-.localhost domain"
else
  assert_contains "install.sh explains .localhost domain rule" "$err" ".localhost"
fi

# backup.sh refuses missing recipient cert.
mkdir -p "$TMP_ROOT/state/backup-test/certs"
cat >"$TMP_ROOT/state/backup-test/secrets.env" <<'EOF'
SH_PG_SUPER_PASSWORD=s
SH_OWNER_PASSWORD=o
SH_APP_PASSWORD=a
EOF
chmod 600 "$TMP_ROOT/state/backup-test/secrets.env"

if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/backup.sh" --cert "$TMP_ROOT/nonexistent.pem" 2>&1)"; then
  fail "backup.sh should refuse missing recipient cert"
else
  assert_contains "backup.sh explains missing recipient cert" "$err" "missing backup recipient certificate"
fi

# backup.sh refuses when a private key sits alongside the recipient cert.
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

# OpenSSL 3+ CMS encrypt/decrypt round-trip test (verifies AES-256-GCM DER).
if openssl version | grep -qE '^OpenSSL [3-9]\.'; then
  printf 'cornerstone-practice-payload-%s\n' "42" >"$TMP_ROOT/plain.bin"
  openssl cms -encrypt -binary -stream -aes-256-gcm -outform DER \
    -in "$TMP_ROOT/plain.bin" -out "$TMP_ROOT/plain.cms" \
    "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem"
  openssl cms -cmsout -noout -inform DER -in "$TMP_ROOT/plain.cms" >/dev/null
  openssl cms -decrypt -binary -inform DER \
    -in "$TMP_ROOT/plain.cms" \
    -inkey "$TMP_ROOT/offline-keys/backup-private-key.pem" \
    -out "$TMP_ROOT/decrypted.bin"
  assert_eq "OpenSSL 3 CMS AES-256-GCM round-trip matches byte-for-byte" \
    "$(cat "$TMP_ROOT/plain.bin")" "$(cat "$TMP_ROOT/decrypted.bin")"
else
  printf 'SKIP  OpenSSL 3 CMS round-trip (host has %s)\n' "$(openssl version)"
fi

# restore.sh refuses tampered archive SHA-256 before attempting restore.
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

# update.sh refuses when no existing install exists.
if err="$(SELF_HOST_ENGINE="$TMP_ROOT/bin/fake-engine" SELF_HOST_COMPOSE="$TMP_ROOT/bin/fake-engine" \
  SELF_HOST_STATE_DIR="$TMP_ROOT/state/backup-test" \
  "$SELF_HOST_DIR/update.sh" --cert "$TMP_ROOT/state/backup-test/certs/backup-recipient.pem" 2>&1)"; then
  fail "update.sh should refuse without existing install"
else
  assert_contains "update.sh explains missing install" "$err" "no existing install found"
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
