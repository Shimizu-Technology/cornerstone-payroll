#!/usr/bin/env bash
# Shared helpers for ops/self-host scripts. Sourced, never executed directly.
set -euo pipefail
umask 077

# shellcheck disable=SC2034
SELF_HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SELF_HOST_DIR/../.." && pwd)"
# shellcheck disable=SC2034
API_DIR="$REPO_ROOT/api"
# shellcheck disable=SC2034
WEB_DIR="$REPO_ROOT/web"

COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-practice-install}"
SELF_HOST_STATE_DIR="${SELF_HOST_STATE_DIR:-$HOME/.local/share/cornerstone-self-host}"
SELF_HOST_ROOT_DOMAIN="${SELF_HOST_ROOT_DOMAIN:-cornerstone.localhost}"
SELF_HOST_HTTPS_PORT="${SELF_HOST_HTTPS_PORT:-58400}"
SELF_HOST_CLERK_MODE="${SELF_HOST_CLERK_MODE:-real}"
SELF_HOST_OFFLINE="${SELF_HOST_OFFLINE:-false}"
SELF_HOST_API_IMAGE="${SELF_HOST_API_IMAGE:-${COMPOSE_PROJECT_NAME}-api:current}"
# shellcheck disable=SC2034
SELF_HOST_BACKUP_DIR="${SELF_HOST_BACKUP_DIR:-$SELF_HOST_STATE_DIR/backups}"
# shellcheck disable=SC2034
BACKUP_CERT_FILE="${BACKUP_CERT_FILE:-$SELF_HOST_STATE_DIR/certs/backup-recipient.pem}"

DB_NAME="cornerstone_payroll"
DB_OWNER="cornerstone_owner"
DB_RUNTIME="payroll_app"

# shellcheck disable=SC2034
POSTGRES_IMAGE="docker.io/library/postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325"
# shellcheck disable=SC2034
NODE_BUILD_IMAGE="docker.io/library/node:22.22-alpine@sha256:e58326d0d441090181ac150dc2078d3e2cf6a0d42e809aebba3ef5880935ffdd"

# shellcheck disable=SC2034
STUB_CLERK_ISSUER="https://local-prod-stub.clerk.accounts.dev"
# shellcheck disable=SC2034
STUB_CLERK_PUBLISHABLE_KEY="pk_test_Y2xlcmstc3R1Yi5jb3JuZXJzdG9uZS5sb2NhbGhvc3Qk"
# shellcheck disable=SC2034
STUB_CLERK_SECRET_KEY="sk_test_localprodstubnotakey"

refresh_origins() {
  # shellcheck disable=SC2034
  STAFF_ORIGIN="https://payroll.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
  # shellcheck disable=SC2034
  API_ORIGIN="https://api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
  # shellcheck disable=SC2034
  EMPLOYEE_API_ORIGIN="https://employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
  # shellcheck disable=SC2034
  STUB_CLERK_API_BASE="https://clerk-stub.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
}
refresh_origins

log() {
  printf '[self-host] %s\n' "$*" >&2
}

die() {
  printf '[self-host] ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
  done
}

validate_common_settings() {
  [[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]] ||
    die "COMPOSE_PROJECT_NAME must match ^[a-z0-9][a-z0-9_-]{0,40}$ (got: $COMPOSE_PROJECT_NAME)"
  [[ "$SELF_HOST_ROOT_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+localhost$ ]] ||
    die "SELF_HOST_ROOT_DOMAIN must be a subdomain of .localhost (got: $SELF_HOST_ROOT_DOMAIN)"
  if ! [[ "$SELF_HOST_HTTPS_PORT" =~ ^[0-9]+$ ]] || ((SELF_HOST_HTTPS_PORT < 1024 || SELF_HOST_HTTPS_PORT > 65535)); then
    die "SELF_HOST_HTTPS_PORT must be an unprivileged port between 1024 and 65535 (got: $SELF_HOST_HTTPS_PORT)"
  fi
  case "$SELF_HOST_HTTPS_PORT" in
    3110|3111|5432|6379|58401)
      die "SELF_HOST_HTTPS_PORT=$SELF_HOST_HTTPS_PORT conflicts with a reserved internal port (3110, 3111, 5432, 6379, 58401)"
      ;;
  esac
  [[ "$SELF_HOST_CLERK_MODE" == "real" || "$SELF_HOST_CLERK_MODE" == "stub" ]] ||
    die "SELF_HOST_CLERK_MODE must be real or stub (got: $SELF_HOST_CLERK_MODE)"
  if [[ "$SELF_HOST_CLERK_MODE" == "stub" ]]; then
    if [[ "$SELF_HOST_ROOT_DOMAIN" != "cornerstone.localhost" && "$SELF_HOST_ROOT_DOMAIN" != *.cornerstone.localhost ]]; then
      die "SELF_HOST_CLERK_MODE=stub requires SELF_HOST_ROOT_DOMAIN=cornerstone.localhost (or *.cornerstone.localhost) to match ops/local-prod/stub_session.py (got: $SELF_HOST_ROOT_DOMAIN)"
    fi
  fi
  [[ "$SELF_HOST_OFFLINE" == "true" || "$SELF_HOST_OFFLINE" == "false" ]] ||
    die "SELF_HOST_OFFLINE must be true or false (got: $SELF_HOST_OFFLINE)"
  case "$SELF_HOST_STATE_DIR" in
    ""|"/"|"/tmp"|"/var"|"/etc"|"$HOME")
      die "refusing unsafe SELF_HOST_STATE_DIR: $SELF_HOST_STATE_DIR"
      ;;
  esac
  refresh_origins
}

# Validate a PEM X.509 certificate for remaining validity (>=24h), SAN coverage
# of the staff, root, and tenant hosts, and optional matching private key.
validate_tls_cert() {
  local cert_file="$1" root_domain="$2" key_file="${3:-}"
  [[ -f "$cert_file" ]] || return 1
  openssl x509 -in "$cert_file" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  local host out
  for host in "$root_domain" "payroll.${root_domain}" "harborfinch.${root_domain}"; do
    out="$(openssl x509 -in "$cert_file" -noout -checkhost "$host" 2>/dev/null)" || return 1
    grep -Fq "Hostname ${host} does match certificate" <<<"$out" || return 1
  done
  if [[ -n "$key_file" ]]; then
    [[ -f "$key_file" ]] || return 1
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$cert_file" -pubkey -noout 2>/dev/null)" || return 1
    key_pub="$(openssl pkey -in "$key_file" -pubout 2>/dev/null)" || return 1
    [[ "$cert_pub" == "$key_pub" ]] || return 1
  fi
  return 0
}

# Decode a Clerk publishable key (pk_test_<base64 of "<host>$">) to its host.
decode_clerk_publishable_host() {
  local key="$1"
  python3 -I - "$key" <<'PY'
import base64, re, sys
key = sys.argv[1]
m = re.fullmatch(r"pk_test_([A-Za-z0-9+/_=-]+)", key)
if not m:
    sys.exit(1)
b64 = m.group(1).replace("-", "+").replace("_", "/")
b64 += "=" * (-len(b64) % 4)
try:
    decoded = base64.b64decode(b64).decode("ascii")
except Exception:
    sys.exit(1)
if not decoded.endswith("$"):
    sys.exit(1)
host = decoded[:-1].lower()
if not re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)*\.clerk\.accounts\.dev", host):
    sys.exit(1)
print(host)
PY
}

detect_engine() {
  if [[ -n "${SELF_HOST_ENGINE:-}" ]]; then
    ENGINE="$SELF_HOST_ENGINE"
  elif command -v podman >/dev/null 2>&1; then
    ENGINE="podman"
  elif command -v docker >/dev/null 2>&1; then
    ENGINE="docker"
  else
    die "neither podman nor docker is installed"
  fi
  require_cmd "$ENGINE"

  if [[ -n "${SELF_HOST_COMPOSE:-}" ]]; then
    # shellcheck disable=SC2206
    COMPOSE_CMD=($SELF_HOST_COMPOSE)
  elif [[ "$ENGINE" == "podman" ]] && command -v podman-compose >/dev/null 2>&1; then
    COMPOSE_CMD=(podman-compose)
  elif [[ "$ENGINE" == "docker" ]] && docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD=(docker-compose)
  else
    die "no compose command found for $ENGINE (expected podman-compose or docker compose)"
  fi
}

compose() {
  local files=(-f "$SELF_HOST_DIR/compose.yml")
  if [[ "$SELF_HOST_OFFLINE" == "true" ]]; then
    files+=(-f "$SELF_HOST_DIR/compose.offline.yml")
  fi
  env \
    "COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME" \
    "SELF_HOST_STATE_DIR=$SELF_HOST_STATE_DIR" \
    "SELF_HOST_ROOT_DOMAIN=$SELF_HOST_ROOT_DOMAIN" \
    "SELF_HOST_HTTPS_PORT=$SELF_HOST_HTTPS_PORT" \
    "SELF_HOST_API_IMAGE=$SELF_HOST_API_IMAGE" \
    "${COMPOSE_CMD[@]}" -p "$COMPOSE_PROJECT_NAME" "${files[@]}" "$@"
}

# Find the live container name for a compose service. Works with both
# podman-compose (project_service_1) and docker compose (project-service-1).
service_container() {
  local service="$1" cid
  cid="$("$ENGINE" ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
    --filter "label=com.docker.compose.service=${service}" --format '{{.Names}}' | head -n 1)"
  if [[ -z "$cid" ]]; then
    printf '[self-host] ERROR: container for service '\''%s'\'' not found in project '\''%s'\''\n' "$service" "$COMPOSE_PROJECT_NAME" >&2
    return 1
  fi
  printf '%s\n' "$cid"
}

container_running() {
  local cid="$1" running
  running="$("$ENGINE" inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || echo false)"
  [[ "$running" == "true" ]]
}

volume_name() {
  local logical="$1"
  printf '%s_%s\n' "$COMPOSE_PROJECT_NAME" "$logical"
}

load_secrets() {
  local secrets_file="$SELF_HOST_STATE_DIR/secrets.env"
  [[ -f "$secrets_file" && ! -L "$secrets_file" ]] || die "missing secrets file: $secrets_file (run install.sh first)"
  # shellcheck disable=SC1090
  source "$secrets_file"
}

# Run psql inside the postgres container as superuser, owner, or runtime role.
# PGPASSWORD is inherited via the container engine's environment (`-e PGPASSWORD`),
# never placed in process arguments.
pg_exec_super() {
  local pg_c
  pg_c="$(service_container postgres)"
  PGPASSWORD="$SH_PG_SUPER_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD "$pg_c" \
    psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 5432 -U postgres "$@"
}

pg_exec_owner() {
  local db="${1:-$DB_NAME}"
  shift || true
  local pg_c
  pg_c="$(service_container postgres)"
  PGPASSWORD="$SH_OWNER_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD "$pg_c" \
    psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 5432 -U "$DB_OWNER" -d "$db" "$@"
}

pg_exec_runtime() {
  local db="${1:-$DB_NAME}"
  shift || true
  local pg_c
  pg_c="$(service_container postgres)"
  PGPASSWORD="$SH_APP_PASSWORD" "$ENGINE" exec -i -e PGPASSWORD "$pg_c" \
    psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 5432 -U "$DB_RUNTIME" -d "$db" "$@"
}

# Run a one-off Rails owner maintenance command in the shared network namespace.
run_rails_maint() {
  local image="$1" env_file="$2"
  shift 2
  local nginx_c
  nginx_c="$(service_container nginx)"
  "$ENGINE" run --rm -i \
    --network "container:${nginx_c}" \
    --user "1000:1000" \
    --read-only \
    --security-opt no-new-privileges:true \
    -e HOME=/rails/tmp \
    -e TMPDIR=/tmp \
    --tmpfs /tmp:rw,mode=1777 \
    --tmpfs /rails/tmp:rw,mode=1777 \
    --tmpfs /rails/log:rw,mode=1777 \
    --env-file "$env_file" \
    -v "$(volume_name storage_data):/rails/storage" \
    -v "$SELF_HOST_STATE_DIR/certs/ca-bundle.pem:/etc/cornerstone/ca-bundle.pem:ro" \
    "$image" "$@"
}

# Wait until a command succeeds within a wall-clock timeout (seconds).
# Each probe is bounded by the remaining time when `timeout` is available.
wait_until() {
  local label="$1" limit="$2"
  shift 2
  local deadline=$((SECONDS + limit)) remaining
  local has_timeout=false
  command -v timeout >/dev/null 2>&1 && has_timeout=true

  while ((SECONDS < deadline)); do
    remaining=$((deadline - SECONDS))
    ((remaining > 0)) || break
    if [[ "$has_timeout" == true && "$(type -t "$1" 2>/dev/null || true)" == "file" ]]; then
      if timeout "$remaining" "$@" >/dev/null 2>&1; then
        return 0
      fi
    else
      if "$@" >/dev/null 2>&1; then
        return 0
      fi
    fi
    ((SECONDS < deadline)) || break
    sleep 1
  done
  die "timed out after ${limit}s waiting for ${label}"
}

curl_https() {
  local host="$1" path="$2"
  shift 2 || true
  curl --silent --show-error --fail \
    --connect-timeout 5 --max-time 10 \
    --cacert "$SELF_HOST_STATE_DIR/certs/ca-bundle.pem" \
    --resolve "${host}:${SELF_HOST_HTTPS_PORT}:127.0.0.1" \
    "$@" \
    "https://${host}:${SELF_HOST_HTTPS_PORT}${path}"
}

# Verify a database has zero user objects before schema load or restore.
check_empty_database() {
  local db="$1"
  local non_empty
  non_empty="$(pg_exec_owner "$db" -tAc "
    SELECT count(*) FROM (
      SELECT 1 FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
         AND n.nspname NOT LIKE 'pg_toast%'
         AND n.nspname NOT LIKE 'pg_temp%'
      UNION ALL
      SELECT 1 FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      UNION ALL
      SELECT 1 FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
       WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
         AND t.typtype IN ('c', 'd', 'e', 'r', 'm')
      UNION ALL
      SELECT 1 FROM pg_namespace
       WHERE nspname NOT IN ('public', 'pg_catalog', 'information_schema')
         AND nspname NOT LIKE 'pg_toast%'
         AND nspname NOT LIKE 'pg_temp%'
      UNION ALL
      SELECT 1 FROM pg_extension
       WHERE extname <> 'plpgsql'
    ) existing;
  " | tr -d '[:space:]')"
  [[ "$non_empty" == "0" ]] || die "database '$db' is not empty ($non_empty existing object(s)); refusing to overwrite"
}

# Build SQL for creating or refreshing payroll_app privileges from api/db/rls_runtime_role.sql.
# mode=role_only: creates ONLY the role + password (before pg_restore into a fresh cluster).
# mode=create:    creates the role + password + all table/function grants/revokes.
# mode=grants:    skips CREATE ROLE and \password, applying idempotent GRANT/REVOKE/ALTER lines.
emit_runtime_role_sql() {
  local mode="$1" role_sql_file="$2" app_password="${3:-}"
  [[ -f "$role_sql_file" ]] || die "missing role SQL file: $role_sql_file"
  grep -qxF '\password payroll_app' "$role_sql_file" ||
    die "$role_sql_file does not contain expected \\password payroll_app line"

  if [[ "$mode" == "role_only" ]]; then
    local create_line
    create_line="$(grep -m1 '^CREATE ROLE payroll_app' "$role_sql_file")" ||
      die "$role_sql_file does not contain expected CREATE ROLE payroll_app line"
    printf '%s\n' "$create_line"
    printf "ALTER ROLE payroll_app PASSWORD '%s';\n" "$app_password"
    return 0
  fi

  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == '\password payroll_app' ]]; then
      if [[ "$mode" == "create" ]]; then
        printf "ALTER ROLE payroll_app PASSWORD '%s';\n" "$app_password"
      fi
    elif [[ "$mode" == "grants" && "$line" == CREATE\ ROLE\ payroll_app* ]]; then
      continue
    else
      printf '%s\n' "$line"
    fi
  done <"$role_sql_file"
}

ensure_auxiliary_schemas() {
  local image="$1" env_file="$2"
  run_rails_maint "$image" "$env_file" bundle exec rails runner '
    [
      [:cache, "solid_cache_entries", "db/cache_schema.rb"],
      [:queue, "solid_queue_jobs", "db/queue_schema.rb"],
      [:cable, "solid_cable_messages", "db/cable_schema.rb"],
    ].each do |db_name, table, schema_rel|
      schema_file = Rails.root.join(schema_rel)
      next unless schema_file.exist?
      ActiveRecord::Base.establish_connection(db_name)
      next if ActiveRecord::Base.connection.table_exists?(table)
      load(schema_file)
      raise "Expected #{table} after loading #{schema_rel}" unless ActiveRecord::Base.connection.table_exists?(table)
    end
  '
}

# Collect deterministic schema & business-table row counts as JSON from a DB
# inside a single READ ONLY REPEATABLE READ transaction (piped over stdin so
# psql emits the SELECT result rather than discarding earlier -c results).
collect_db_counts_json() {
  local db="$1"
  pg_exec_owner "$db" -q -tA <<'SQL' | awk '/^\{/{if (!seen) {print; seen=1}}'
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
WITH wanted(tbl) AS (
  VALUES
    ('schema_migrations'),
    ('organizations'),
    ('companies'),
    ('users'),
    ('employees'),
    ('pay_periods'),
    ('payroll_items'),
    ('check_print_runs'),
    ('client_documents'),
    ('employee_documents'),
    ('audit_logs')
),
counted AS (
  SELECT
    tbl,
    CASE
      WHEN to_regclass(format('public.%I', tbl)) IS NULL THEN -1::bigint
      ELSE (xpath('/row/cnt/text()', query_to_xml(format('SELECT count(*) AS cnt FROM public.%I', tbl), false, true, '')))[1]::text::bigint
    END AS cnt
  FROM wanted
)
SELECT json_build_object(
  'schema_max_version',
  CASE
    WHEN to_regclass('public.schema_migrations') IS NULL THEN ''
    ELSE COALESCE((xpath('/row/v/text()', query_to_xml('SELECT MAX(version) AS v FROM public.schema_migrations', false, true, '')))[1]::text, '')
  END,
  'tables',
  (SELECT json_object_agg(tbl, cnt ORDER BY tbl) FROM counted)
)::text;
COMMIT;
SQL
}

# Extract nginx `add_header` directives from the `/*` block of a Netlify _headers file.
# Refuses any control characters, quotes, or semicolons that could inject nginx syntax.
emit_nginx_headers_from_file() {
  local headers_file="$1" indent="$2"
  [[ -f "$headers_file" ]] || die "missing headers file: $headers_file"

  local in_root=false line trimmed name value
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -n "$trimmed" && "${trimmed:0:1}" != "#" ]] || continue
    if [[ "${line:0:1}" != " " && "${line:0:1}" != $'\t' ]]; then
      if [[ "$trimmed" == "/*" ]]; then
        in_root=true
      else
        in_root=false
      fi
      continue
    fi
    [[ "$in_root" == true ]] || continue
    [[ "$trimmed" == *:* ]] || die "malformed header line in $headers_file: $trimmed"
    name="${trimmed%%:*}"
    value="${trimmed#*:}"
    value="${value#"${value%%[![:space:]]*}"}"
    [[ "$name" =~ ^[A-Za-z0-9-]+$ ]] || die "invalid header name '$name' in $headers_file"
    if [[ "$value" == *$'\n'* || "$value" == *$'\r'* || "$value" == *'"'* ]]; then
      die "unsafe character in header '$name' in $headers_file"
    fi
    printf '%sadd_header %s "%s" always;\n' "$indent" "$name" "$value"
  done <"$headers_file"
}

# Extract /terms and /privacy rewrite paths from employee _redirects (defaults if absent).
employee_redirect_target() {
  local redirects_file="$1" source_path="$2" default_target="$3"
  if [[ -f "$redirects_file" ]]; then
    local target
    target="$(awk -v src="$source_path" '$1 == src && $3 == "200" { print $2; exit }' "$redirects_file")"
    if [[ -n "$target" ]]; then
      [[ "$target" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "unsafe redirect target '$target' in $redirects_file"
      printf '%s\n' "$target"
      return 0
    fi
  fi
  printf '%s\n' "$default_target"
}

# Render nginx.conf from built staff & employee _headers/_redirects.
render_nginx_conf() {
  local out_file="$1"
  local staff_headers_file="$2"
  local employee_headers_file="$3"
  local employee_redirects_file="$4"
  local root_domain="$5"
  local https_port="$6"
  local clerk_mode="$7"

  local staff_headers employee_headers terms_target privacy_target
  staff_headers="$(emit_nginx_headers_from_file "$staff_headers_file" "            ")"
  employee_headers="$(emit_nginx_headers_from_file "$employee_headers_file" "            ")"
  terms_target="$(employee_redirect_target "$employee_redirects_file" "/terms" "/legal/employee-terms-2026-12-11.html")"
  privacy_target="$(employee_redirect_target "$employee_redirects_file" "/privacy" "/legal/employee-privacy-2026-12-15.html")"

  mkdir -p "$(dirname "$out_file")"
  {
    cat <<EOF
worker_processes auto;
pid /var/run/nginx.pid;
error_log /dev/stderr warn;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    server_tokens off;
    sendfile on;
    tcp_nopush on;
    keepalive_timeout 65;
    client_max_body_size 30m;
    access_log /dev/stdout;

    client_body_temp_path /var/cache/nginx/client_temp;
    proxy_temp_path /var/cache/nginx/proxy_temp;
    fastcgi_temp_path /var/cache/nginx/fastcgi_temp;
    uwsgi_temp_path /var/cache/nginx/uwsgi_temp;
    scgi_temp_path /var/cache/nginx/scgi_temp;

    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        '' close;
    }

    # Internal health endpoint (container loopback only, never published).
    server {
        listen 127.0.0.1:58401;
        server_name _;
        access_log off;
        location = /nginx-health {
            return 200 "ok\n";
        }
    }

    # Staff web surface + same-origin /api and /cable proxy.
    server {
        listen ${https_port} ssl;
        http2 on;
        server_name payroll.${root_domain};

        ssl_certificate /etc/nginx/certs/site.pem;
        ssl_certificate_key /etc/nginx/certs/site-key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers on;

        root /srv/staff;
        index index.html;

        location ~ ^/(_headers|_redirects|\.built-from)$ {
            return 404;
        }

        location /api/ {
            proxy_pass http://127.0.0.1:3110;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_read_timeout 120s;
        }

        location /cable {
            proxy_pass http://127.0.0.1:3110;
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }

        location ^~ /assets/ {
${staff_headers}
            add_header Strict-Transport-Security "max-age=31536000" always;
            add_header Cache-Control "public, max-age=31536000, immutable" always;
            try_files \$uri =404;
        }

        location / {
${staff_headers}
            add_header Strict-Transport-Security "max-age=31536000" always;
            add_header Cache-Control "public, max-age=0, must-revalidate" always;
            try_files \$uri /index.html;
        }
    }

    # Staff API host (also supports WebSocket /cable).
    server {
        listen ${https_port} ssl;
        http2 on;
        server_name api.${root_domain};

        ssl_certificate /etc/nginx/certs/site.pem;
        ssl_certificate_key /etc/nginx/certs/site-key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers on;

        location /cable {
            proxy_pass http://127.0.0.1:3110;
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }

        location / {
            proxy_pass http://127.0.0.1:3110;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_read_timeout 120s;
        }
    }

    # Employee API host.
    server {
        listen ${https_port} ssl;
        http2 on;
        server_name employee-api.${root_domain};

        ssl_certificate /etc/nginx/certs/site.pem;
        ssl_certificate_key /etc/nginx/certs/site-key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers on;

        location / {
            proxy_pass http://127.0.0.1:3111;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_read_timeout 120s;
        }
    }
EOF

    if [[ "$clerk_mode" == "stub" ]]; then
      cat <<EOF

    # Test-only Clerk stub JWKS host (enabled only when SELF_HOST_CLERK_MODE=stub).
    server {
        listen ${https_port} ssl;
        http2 on;
        server_name clerk-stub.${root_domain};

        ssl_certificate /etc/nginx/certs/site.pem;
        ssl_certificate_key /etc/nginx/certs/site-key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers on;

        location = /.well-known/jwks.json {
            alias /srv/clerk-stub/.well-known/jwks.json;
            default_type application/json;
        }

        location / {
            return 404;
        }
    }
EOF
    fi

    cat <<EOF

    # Employee web surface for tenant subdomains (*.${root_domain}).
    server {
        listen ${https_port} ssl default_server;
        http2 on;
        server_name *.${root_domain};

        ssl_certificate /etc/nginx/certs/site.pem;
        ssl_certificate_key /etc/nginx/certs/site-key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_prefer_server_ciphers on;

        root /srv/employee;
        index index.html;

        location ~ ^/(_headers|_redirects|\.built-from)$ {
            return 404;
        }

        location = /terms {
${employee_headers}
            rewrite ^ ${terms_target} break;
        }

        location = /privacy {
${employee_headers}
            rewrite ^ ${privacy_target} break;
        }

        location ^~ /manifest/ {
            proxy_pass http://127.0.0.1:3111/api/v1/public/tenant_branding/manifest/;
            proxy_http_version 1.1;
            proxy_set_header Host employee-api.${root_domain}:${https_port};
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        }

        location /api/ {
            proxy_pass http://127.0.0.1:3111;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header X-Forwarded-Host \$http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_read_timeout 120s;
        }

        location ^~ /assets/ {
${employee_headers}
            try_files \$uri =404;
        }

        location / {
${employee_headers}
            try_files \$uri /index.html;
        }
    }
}
EOF
  } >"$out_file"
  chmod 644 "$out_file"
}
