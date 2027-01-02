#!/usr/bin/env bash
# Install (or safely re-run) the containerized Cornerstone Payroll practice stack.
#
# Usage:
#   CLERK_SECRET_KEY=... CLERK_PUBLISHABLE_KEY=... CLERK_ISSUER=... \
#     SH_ADMIN_EMAIL=... SH_ADMIN_CLERK_ID=... ops/self-host/install.sh
#   SELF_HOST_CLERK_MODE=stub ops/self-host/install.sh   # test-only stub issuer
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/install.sh [--skip-build] [--rebind-admin]

Options:
  --skip-build     Reuse existing built API image and web bundles
  --rebind-admin   Rebind the existing practice super_admin user to SH_ADMIN_EMAIL
                   and SH_ADMIN_CLERK_ID (real Clerk mode)

Environment variables:
  SELF_HOST_STATE_DIR     State directory (default: ~/.local/share/cornerstone-self-host)
  COMPOSE_PROJECT_NAME    Compose project prefix (default: practice-install)
  SELF_HOST_ROOT_DOMAIN   Root domain under .localhost (default: cornerstone.localhost)
  SELF_HOST_HTTPS_PORT    Loopback HTTPS port (default: 58400; excludes 3110,3111,5432,6379,58401)
  SELF_HOST_CLERK_MODE    real (default) or stub (test-only local issuer)
  SELF_HOST_OFFLINE       true to attach containers to an internal-only network (default: false)
  CLERK_SECRET_KEY        Required when SELF_HOST_CLERK_MODE=real (sk_test_...)
  CLERK_PUBLISHABLE_KEY   Required when SELF_HOST_CLERK_MODE=real (pk_test_...)
  CLERK_ISSUER            Required when SELF_HOST_CLERK_MODE=real (https://...clerk.accounts.dev)
  SH_ADMIN_EMAIL          Required when SELF_HOST_CLERK_MODE=real (first super_admin email)
  SH_ADMIN_CLERK_ID       Required when SELF_HOST_CLERK_MODE=real (user_... Clerk subject)
  TLS_CERT_FILE           Optional PEM certificate for *.<root domain>
  TLS_KEY_FILE            Optional PEM private key matching TLS_CERT_FILE
  TLS_CA_FILE             Optional extra CA PEM appended to the container trust bundle
EOF
}

SKIP_BUILD=false
REBIND_ADMIN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=true; shift ;;
    --rebind-admin) REBIND_ADMIN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

load_installed_settings install
validate_common_settings
require_cmd openssl curl awk grep sed tr head wc python3
detect_engine

if [[ -f "$SELF_HOST_STATE_DIR/rollback-in-progress" ]]; then
  print_rollback_marker_guidance "$SELF_HOST_STATE_DIR/rollback-in-progress"
  die "refusing to run install.sh while an unfinished rollback marker exists; finish it with the command printed above"
fi

if [[ -f "$SELF_HOST_STATE_DIR/update-in-progress" ]]; then
  print_update_marker_guidance "$SELF_HOST_STATE_DIR/update-in-progress"
  die "refusing to run install.sh while an interrupted update marker exists; follow the next_command printed above"
fi

if [[ -f "$SELF_HOST_STATE_DIR/installed-commit" ]]; then
  installed_commit="$(tr -d '[:space:]' <"$SELF_HOST_STATE_DIR/installed-commit")"
  current_commit="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo "")"
  if [[ -n "$installed_commit" && "$installed_commit" != "unknown" && -n "$current_commit" && "$current_commit" != "$installed_commit" ]]; then
    die "checkout commit (${current_commit}) differs from installed commit (${installed_commit}); run ops/self-host/update.sh to upgrade, or check out ${installed_commit} before rerunning install.sh"
  fi
fi

# On reruns in real Clerk mode (e.g. --skip-build --rebind-admin), reuse saved
# Clerk keys from env/common.env when not explicitly overridden by the caller.
if [[ "$SELF_HOST_CLERK_MODE" != "stub" && -f "$SELF_HOST_STATE_DIR/env/common.env" ]]; then
  if [[ -z "${CLERK_SECRET_KEY:-}" ]]; then
    CLERK_SECRET_KEY="$(awk -F= '$1=="CLERK_SECRET_KEY"{print $2; exit}' "$SELF_HOST_STATE_DIR/env/common.env")"
  fi
  if [[ -z "${CLERK_PUBLISHABLE_KEY:-}" ]]; then
    CLERK_PUBLISHABLE_KEY="$(awk -F= '$1=="CLERK_PUBLISHABLE_KEY"{print $2; exit}' "$SELF_HOST_STATE_DIR/env/common.env")"
  fi
  if [[ -z "${CLERK_ISSUER:-}" ]]; then
    CLERK_ISSUER="$(awk -F= '$1=="CLERK_ISSUER"{print $2; exit}' "$SELF_HOST_STATE_DIR/env/common.env")"
  fi
fi

if [[ "$SELF_HOST_CLERK_MODE" != "stub" ]]; then
  [[ -n "${CLERK_SECRET_KEY:-}" && "${CLERK_SECRET_KEY}" == sk_test_* ]] ||
    die "real Clerk mode requires CLERK_SECRET_KEY (sk_test_...); or set SELF_HOST_CLERK_MODE=stub for local tests"
  [[ -n "${CLERK_PUBLISHABLE_KEY:-}" && "${CLERK_PUBLISHABLE_KEY}" == pk_test_* ]] ||
    die "real Clerk mode requires CLERK_PUBLISHABLE_KEY (pk_test_...)"
  [[ -n "${CLERK_ISSUER:-}" && "${CLERK_ISSUER}" =~ ^https://[a-z0-9-]+\.clerk\.accounts\.dev/?$ ]] ||
    die "real Clerk mode requires CLERK_ISSUER (https://<instance>.clerk.accounts.dev)"
  decoded_host="$(decode_clerk_publishable_host "$CLERK_PUBLISHABLE_KEY" || true)"
  [[ -n "$decoded_host" ]] ||
    die "CLERK_PUBLISHABLE_KEY does not decode to a valid *.clerk.accounts.dev host"
  expected_issuer="https://${decoded_host}"
  [[ "${CLERK_ISSUER%/}" == "$expected_issuer" ]] ||
    die "CLERK_ISSUER (${CLERK_ISSUER%/}) does not match CLERK_PUBLISHABLE_KEY host (${expected_issuer})"
  if [[ ! -f "$SELF_HOST_STATE_DIR/bootstrapped" || "$REBIND_ADMIN" == true ]]; then
    [[ -n "${SH_ADMIN_EMAIL:-}" && "${SH_ADMIN_EMAIL}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] ||
      die "real Clerk mode requires SH_ADMIN_EMAIL (the first super_admin email address)"
    [[ -n "${SH_ADMIN_CLERK_ID:-}" && "${SH_ADMIN_CLERK_ID}" =~ ^user_[A-Za-z0-9]+$ ]] ||
      die "real Clerk mode requires SH_ADMIN_CLERK_ID (Clerk user id matching ^user_[A-Za-z0-9]+$)"
  fi
fi

if [[ -n "${TLS_CERT_FILE:-}" || -n "${TLS_KEY_FILE:-}" ]]; then
  [[ -f "${TLS_CERT_FILE:-}" && -f "${TLS_KEY_FILE:-}" ]] ||
    die "both TLS_CERT_FILE and TLS_KEY_FILE must point to readable files"
  validate_tls_cert "$TLS_CERT_FILE" "$SELF_HOST_ROOT_DOMAIN" "$TLS_KEY_FILE" ||
    die "operator-supplied TLS certificate/key is invalid, mismatched, expired (<24h remaining), or does not cover ${SELF_HOST_ROOT_DOMAIN} and *.${SELF_HOST_ROOT_DOMAIN}"
fi

acquire_state_lock
trap release_fallback_lock EXIT

STARTED="$SECONDS"

prepare_state_dirs() {
  mkdir -p "$SELF_HOST_STATE_DIR"
  chmod 700 "$SELF_HOST_STATE_DIR"
  mkdir -p \
    "$SELF_HOST_STATE_DIR/env" \
    "$SELF_HOST_STATE_DIR/certs" \
    "$SELF_HOST_STATE_DIR/nginx" \
    "$SELF_HOST_STATE_DIR/web/staff" \
    "$SELF_HOST_STATE_DIR/web/employee" \
    "$SELF_HOST_STATE_DIR/clerk-stub/public" \
    "$SELF_HOST_BACKUP_DIR"
  chmod 700 "$SELF_HOST_STATE_DIR/env" "$SELF_HOST_BACKUP_DIR"
  chmod 755 "$SELF_HOST_STATE_DIR/certs" "$SELF_HOST_STATE_DIR/nginx" \
    "$SELF_HOST_STATE_DIR/web" "$SELF_HOST_STATE_DIR/web/staff" \
    "$SELF_HOST_STATE_DIR/web/employee" "$SELF_HOST_STATE_DIR/clerk-stub" \
    "$SELF_HOST_STATE_DIR/clerk-stub/public"

  local mode_file="$SELF_HOST_STATE_DIR/clerk-mode"
  if [[ -f "$mode_file" ]]; then
    local recorded
    recorded="$(tr -d '[:space:]' <"$mode_file")"
    [[ "$recorded" == "$SELF_HOST_CLERK_MODE" ]] ||
      die "state directory $SELF_HOST_STATE_DIR was initialized with SELF_HOST_CLERK_MODE=$recorded, not $SELF_HOST_CLERK_MODE"
  else
    printf '%s\n' "$SELF_HOST_CLERK_MODE" >"$mode_file"
    chmod 600 "$mode_file"
  fi
}

ensure_secrets() {
  local secrets_file="$SELF_HOST_STATE_DIR/secrets.env"
  if [[ ! -f "$secrets_file" ]]; then
    local pg_vol st_vol existing_reason=""
    pg_vol="$(volume_name postgres_data)"
    st_vol="$(volume_name storage_data)"
    if volume_exists_strict "$pg_vol"; then
      existing_reason="existing Postgres volume '$pg_vol'"
    elif volume_exists_strict "$st_vol"; then
      existing_reason="existing storage volume '$st_vol'"
    elif [[ -f "$SELF_HOST_STATE_DIR/installed-commit" || -f "$SELF_HOST_STATE_DIR/bootstrapped" ]]; then
      existing_reason="existing install markers in $(sh_quote "$SELF_HOST_STATE_DIR")"
    fi
    if [[ -n "$existing_reason" ]]; then
      die "refusing to generate new encryption keys while ${existing_reason} is present and $(sh_quote "$secrets_file") is missing; restore your original $(sh_quote "$secrets_file") from offline backup and rerun install.sh"
    fi

    log "generating server-local secrets in $(sh_quote "$secrets_file") (mode 600)"
    {
      printf "SECRET_KEY_BASE=%s\n" "$(openssl rand -hex 64)"
      printf "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=%s\n" "$(openssl rand -hex 32)"
      printf "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=%s\n" "$(openssl rand -hex 32)"
      printf "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=%s\n" "$(openssl rand -hex 32)"
      printf "EMPLOYEE_SERVICE_ATTESTATION_SECRET=%s\n" "$(openssl rand -hex 32)"
      printf "SH_PG_SUPER_PASSWORD=%s\n" "$(openssl rand -hex 24)"
      printf "SH_OWNER_PASSWORD=%s\n" "$(openssl rand -hex 24)"
      printf "SH_APP_PASSWORD=%s\n" "$(openssl rand -hex 24)"
    } >"$secrets_file"
    chmod 600 "$secrets_file"
  fi
  load_secrets
}

find_system_ca_bundle() {
  local candidate
  for candidate in \
    /etc/ssl/certs/ca-certificates.crt \
    /etc/pki/tls/certs/ca-bundle.crt \
    /etc/ssl/cert.pem; do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

ensure_tls_certs() {
  local certs="$SELF_HOST_STATE_DIR/certs"
  if [[ -n "${TLS_CERT_FILE:-}" ]]; then
    cp "$TLS_CERT_FILE" "$certs/site.pem"
    cp "$TLS_KEY_FILE" "$certs/site-key.pem"
    if [[ -n "${TLS_CA_FILE:-}" ]]; then
      cp "$TLS_CA_FILE" "$certs/local-ca.pem"
    fi
  elif ! validate_tls_cert "$certs/site.pem" "$SELF_HOST_ROOT_DOMAIN" "$certs/site-key.pem"; then
    if [[ ! -f "$certs/local-ca.pem" || ! -f "$certs/ca-key.pem" ]] || ! openssl x509 -in "$certs/local-ca.pem" -noout -checkend 86400 >/dev/null 2>&1; then
      log "generating self-signed local CA"
      openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 825 \
        -subj "/CN=Cornerstone Practice Local CA" \
        -keyout "$certs/ca-key.pem" -out "$certs/local-ca.pem" >/dev/null 2>&1
      chmod 600 "$certs/ca-key.pem"
    fi
    log "issuing wildcard TLS certificate for *.${SELF_HOST_ROOT_DOMAIN} using local CA"
    local tmp_ext
    tmp_ext="$(mktemp "$certs/san.XXXXXX")"
    trap 'rm -f "${tmp_ext:-}"' RETURN
    cat >"$tmp_ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${SELF_HOST_ROOT_DOMAIN},DNS:*.${SELF_HOST_ROOT_DOMAIN}
EOF
    openssl req -newkey rsa:2048 -nodes \
      -subj "/CN=*.${SELF_HOST_ROOT_DOMAIN}" \
      -keyout "$certs/site-key.pem" -out "$certs/site.csr" >/dev/null 2>&1
    openssl x509 -req -in "$certs/site.csr" \
      -CA "$certs/local-ca.pem" -CAkey "$certs/ca-key.pem" -CAcreateserial \
      -out "$certs/site.pem" -days 365 -sha256 -extfile "$tmp_ext" >/dev/null 2>&1
    rm -f "$certs/site.csr" "$certs/local-ca.srl" "$tmp_ext"
    validate_tls_cert "$certs/site.pem" "$SELF_HOST_ROOT_DOMAIN" "$certs/site-key.pem" ||
      die "generated TLS certificate failed self-validation"
  fi

  # Container nginx runs as UID 101 inside rootless user namespaces while
  # SELF_HOST_STATE_DIR stays mode 0700 on the host.
  chmod 755 "$certs"
  chmod 644 "$certs/site.pem" "$certs/site-key.pem"
  [[ ! -f "$certs/local-ca.pem" ]] || chmod 644 "$certs/local-ca.pem"

  local system_ca=""
  system_ca="$(find_system_ca_bundle || true)"
  {
    [[ -z "$system_ca" ]] || cat "$system_ca"
    [[ ! -f "$certs/local-ca.pem" ]] || cat "$certs/local-ca.pem"
  } >"$certs/ca-bundle.pem"
  chmod 644 "$certs/ca-bundle.pem"
}

write_env_files() {
  local envs="$SELF_HOST_STATE_DIR/env"
  local owner_url="postgres://${DB_OWNER}:${SH_OWNER_PASSWORD}@127.0.0.1:5432/${DB_NAME}"
  local app_url="postgres://${DB_RUNTIME}:${SH_APP_PASSWORD}@127.0.0.1:5432/${DB_NAME}"

  {
    printf "POSTGRES_USER=postgres\n"
    printf "POSTGRES_PASSWORD=%s\n" "$SH_PG_SUPER_PASSWORD"
    printf "POSTGRES_DB=postgres\n"
  } >"$envs/postgres.env"

  # Plain unquoted KEY=value lines with no spaces so both container --env-file
  # and ops/local-prod/validated_env.py parse them identically.
  {
    printf "RAILS_ENV=production\n"
    printf "DEPLOYMENT_ENV=local\n"
    printf "RAILS_LOG_TO_STDOUT=true\n"
    printf "RAILS_LOG_LEVEL=info\n"
    printf "AUTH_ENABLED=true\n"
    printf "REQUIRE_MFA=true\n"
    if [[ "$SELF_HOST_CLERK_MODE" == "stub" ]]; then
      printf "CLERK_SECRET_KEY=%s\n" "$STUB_CLERK_SECRET_KEY"
      printf "CLERK_PUBLISHABLE_KEY=%s\n" "$STUB_CLERK_PUBLISHABLE_KEY"
      printf "CLERK_ISSUER=%s\n" "$STUB_CLERK_ISSUER"
      printf "CLERK_API_BASE=%s\n" "$STUB_CLERK_API_BASE"
      printf "LOCAL_CLERK_MODE=stub\n"
      printf "CLERK_MFA_ATTESTED_INSTANCE_ID=ins_localprodstub\n"
      printf "CLERK_MFA_EVIDENCE_REF=stub-mode-no-clerk-instance\n"
    else
      printf "CLERK_SECRET_KEY=%s\n" "$CLERK_SECRET_KEY"
      printf "CLERK_PUBLISHABLE_KEY=%s\n" "$CLERK_PUBLISHABLE_KEY"
      printf "CLERK_ISSUER=%s\n" "${CLERK_ISSUER%/}"
      if [[ -n "${CLERK_MFA_ATTESTED_INSTANCE_ID:-}" ]]; then
        printf "CLERK_MFA_ATTESTED_INSTANCE_ID=%s\n" "$CLERK_MFA_ATTESTED_INSTANCE_ID"
      fi
      if [[ -n "${CLERK_MFA_EVIDENCE_REF:-}" ]]; then
        printf "CLERK_MFA_EVIDENCE_REF=%s\n" "$CLERK_MFA_EVIDENCE_REF"
      fi
    fi
    printf "FORCE_SSL=true\n"
    printf "ASSUME_SSL=true\n"
    printf "USE_SOLID_CACHE=true\n"
    printf "USE_SOLID_QUEUE=true\n"
    printf "USE_SOLID_CABLE=true\n"
    printf "CLERK_AUTHORIZED_PARTIES=%s\n" "$STAFF_ORIGIN"
    printf "CORS_ORIGINS=%s\n" "$STAFF_ORIGIN"
    printf "FRONTEND_URL=%s\n" "$STAFF_ORIGIN"
    printf "TENANT_ROOT_DOMAIN=%s\n" "$SELF_HOST_ROOT_DOMAIN"
    printf "LOCAL_HTTPS_PORT=%s\n" "$SELF_HOST_HTTPS_PORT"
    printf "TRUSTED_PROXY_CIDRS=127.0.0.1/32,::1/128\n"
    printf "ACTIVE_STORAGE_SERVICE=local\n"
    printf "R2_STORAGE_BACKEND=local\n"
    printf "LOCAL_STORAGE_ROOT=/rails/storage/files\n"
    printf "LOCAL_MAIL_CAPTURE_DIR=/rails/storage/mail\n"
    printf "RESEND_FROM_EMAIL=payroll@%s\n" "$SELF_HOST_ROOT_DOMAIN"
    printf "MAILER_FROM_EMAIL=payroll@%s\n" "$SELF_HOST_ROOT_DOMAIN"
    printf "PORTAL_EMAIL_NOTIFICATIONS_ENABLED=true\n"
    printf "DEMO_EMAIL_ALLOWLIST=demo.client+clerk_test@example.com,demo.employee+clerk_test@example.com\n"
    printf "DATABASE_URL=%s\n" "$owner_url"
    printf "CACHE_DATABASE_URL=%s\n" "$owner_url"
    printf "QUEUE_DATABASE_URL=%s\n" "$owner_url"
    printf "CABLE_DATABASE_URL=%s\n" "$owner_url"
    printf "RLS_DATABASE_URL=%s\n" "$app_url"
    printf "RACK_ATTACK_REDIS_URL=redis://127.0.0.1:6379/0\n"
    printf "SSL_CERT_FILE=/etc/cornerstone/ca-bundle.pem\n"
    printf "SECRET_KEY_BASE=%s\n" "$SECRET_KEY_BASE"
    printf "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=%s\n" "$ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY"
    printf "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=%s\n" "$ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY"
    printf "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=%s\n" "$ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT"
    printf "EMPLOYEE_SERVICE_ATTESTATION_SECRET=%s\n" "$EMPLOYEE_SERVICE_ATTESTATION_SECRET"
  } >"$envs/common.env"

  {
    cat "$envs/common.env"
    printf "MIGRATION_DATABASE_URL=%s\n" "$owner_url"
    printf "RLS_CONTEXT_GUARD_MODE=off\n"
  } >"$envs/maint.env"

  {
    cat "$envs/common.env"
    printf "PORT=3110\n"
    printf "RAILS_MAX_THREADS=5\n"
    printf "WEB_CONCURRENCY=1\n"
    printf "SOLID_QUEUE_IN_PUMA=false\n"
    printf "RLS_CONTEXT_GUARD_MODE=raise\n"
    printf "RLS_EXPECT_ENFORCED=true\n"
    printf "EMPLOYEE_API_URL=%s\n" "$EMPLOYEE_API_ORIGIN"
  } >"$envs/staff.env"

  {
    cat "$envs/common.env"
    printf "PORT=3111\n"
    printf "APP_PROCESS_ROLE=employee_web\n"
    printf "DB_POOL_MAX=3\n"
    printf "RAILS_MAX_THREADS=3\n"
    printf "WEB_CONCURRENCY=1\n"
    printf "SOLID_QUEUE_IN_PUMA=false\n"
    printf "RLS_CONTEXT_GUARD_MODE=raise\n"
    printf "RLS_EXPECT_ENFORCED=true\n"
  } >"$envs/employee.env"

  {
    cat "$envs/common.env"
    printf "JOB_CONCURRENCY=1\n"
    printf "RLS_CONTEXT_GUARD_MODE=raise\n"
    printf "RLS_EXPECT_ENFORCED=true\n"
    printf "EMPLOYEE_API_URL=%s\n" "$EMPLOYEE_API_ORIGIN"
  } >"$envs/worker.env"

  chmod 600 "$envs"/*.env

  # Persist non-secret install settings so install.sh reruns, update.sh,
  # rollback.sh, and status.sh reuse the exact domain, port, mode, offline,
  # and MFA settings across shells.
  {
    printf "INSTALLED_PROJECT_NAME=%q\n" "$COMPOSE_PROJECT_NAME"
    printf "INSTALLED_ROOT_DOMAIN=%q\n" "$SELF_HOST_ROOT_DOMAIN"
    printf "INSTALLED_HTTPS_PORT=%q\n" "$SELF_HOST_HTTPS_PORT"
    printf "INSTALLED_CLERK_MODE=%q\n" "$SELF_HOST_CLERK_MODE"
    printf "INSTALLED_OFFLINE=%q\n" "$SELF_HOST_OFFLINE"
    if [[ "$SELF_HOST_CLERK_MODE" == "real" ]]; then
      printf "INSTALLED_CLERK_MFA_ATTESTED_INSTANCE_ID=%q\n" "${CLERK_MFA_ATTESTED_INSTANCE_ID:-}"
      printf "INSTALLED_CLERK_MFA_EVIDENCE_REF=%q\n" "${CLERK_MFA_EVIDENCE_REF:-}"
    fi
  } >"$SELF_HOST_STATE_DIR/install.env"
  chmod 600 "$SELF_HOST_STATE_DIR/install.env"
}

configure_stub_issuer() {
  [[ "$SELF_HOST_CLERK_MODE" == "stub" ]] || return 0
  log "configuring test-only stub issuer via ops/local-prod (no Clerk requests)"
  python3 -I "$REPO_ROOT/ops/local-prod/clerk_stub.py" \
    "$SELF_HOST_STATE_DIR/clerk.json" \
    "$SELF_HOST_STATE_DIR/clerk-stub.json" \
    "$STAFF_ORIGIN" \
    "https://harborfinch.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}" \
    "https://harborfinch-catering.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
  python3 -I "$REPO_ROOT/ops/local-prod/stub_session.py" keys "$SELF_HOST_STATE_DIR"
  chmod 644 "$SELF_HOST_STATE_DIR/clerk.json"
}

build_api_image() {
  log "building API image ${SELF_HOST_API_IMAGE} from api/Dockerfile"
  "$ENGINE" build -f "$API_DIR/Dockerfile" -t "$SELF_HOST_API_IMAGE" "$API_DIR"
}

build_web_bundles() {
  local publishable="$STUB_CLERK_PUBLISHABLE_KEY"
  if [[ "$SELF_HOST_CLERK_MODE" != "stub" ]]; then
    publishable="$CLERK_PUBLISHABLE_KEY"
  fi
  local staff_out="$SELF_HOST_STATE_DIR/web/staff"
  local emp_out="$SELF_HOST_STATE_DIR/web/employee"
  local npm_cache_vol
  npm_cache_vol="$(volume_name npm_cache)"

  log "building staff and employee web bundles using pinned ${NODE_BUILD_IMAGE}"
  # shellcheck disable=SC2016
  "$ENGINE" run --rm \
    -e "NODE_OPTIONS=--max-old-space-size=4096" \
    -e "PUBLISHABLE_KEY=${publishable}" \
    -e "STAFF_API_URL=${API_ORIGIN}/api/v1" \
    -e "EMPLOYEE_API_URL=${EMPLOYEE_API_ORIGIN}/api/v1" \
    -e "ROOT_DOMAIN=${SELF_HOST_ROOT_DOMAIN}" \
    -v "$WEB_DIR:/src:ro" \
    -v "$npm_cache_vol:/npm-cache" \
    -v "$staff_out:/out-staff" \
    -v "$emp_out:/out-employee" \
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
      find /out-staff -mindepth 1 -delete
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
      find /out-employee -mindepth 1 -delete
      cp -a /work/dist/. /out-employee/
      chmod -R a+rX /out-employee
    '
}

bootstrap_postgres_roles_and_db() {
  log "ensuring owner role ($DB_OWNER) and database ($DB_NAME)"
  if [[ "$(pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$DB_OWNER'")" != "1" ]]; then
    printf "CREATE ROLE %s LOGIN NOSUPERUSER CREATEDB CREATEROLE BYPASSRLS PASSWORD '%s';\n" \
      "$DB_OWNER" "$SH_OWNER_PASSWORD" | pg_exec_super -d postgres -f - >/dev/null
  fi
  if [[ "$(pg_exec_super -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'")" != "1" ]]; then
    pg_exec_super -d postgres -c "CREATE DATABASE $DB_NAME OWNER $DB_OWNER;" >/dev/null
    pg_exec_super -d "$DB_NAME" -c "ALTER SCHEMA public OWNER TO $DB_OWNER;" >/dev/null
  fi
}

prepare_database() {
  local maint_env="$SELF_HOST_STATE_DIR/env/maint.env"
  local has_migrations
  has_migrations="$(pg_exec_owner "$DB_NAME" -tAc "SELECT to_regclass('public.schema_migrations') IS NOT NULL;" | tr -d '[:space:]')"

  if [[ "$has_migrations" != "t" ]]; then
    log "fresh database detected: checking empty and loading db/schema.rb"
    check_empty_database "$DB_NAME"
    run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails db:schema:load
  fi

  log "running db:safe_prepare and ensuring Solid Cache/Queue/Cable schemas"
  run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails db:safe_prepare
  ensure_auxiliary_schemas "$SELF_HOST_API_IMAGE" "$maint_env"

  if [[ "$(pg_exec_owner "$DB_NAME" -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$DB_RUNTIME'")" != "1" ]]; then
    log "creating non-bypass runtime role ($DB_RUNTIME) from api/db/rls_runtime_role.sql"
    emit_runtime_role_sql create "$API_DIR/db/rls_runtime_role.sql" "$SH_APP_PASSWORD" | pg_exec_owner "$DB_NAME" -1 -f - >/dev/null
  else
    log "refreshing $DB_RUNTIME privileges from api/db/rls_runtime_role.sql"
    emit_runtime_role_sql grants "$API_DIR/db/rls_runtime_role.sql" | pg_exec_owner "$DB_NAME" -1 -f - >/dev/null
  fi

  log "installing RLS policies (rls:install)"
  run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:install

  if [[ ! -f "$SELF_HOST_STATE_DIR/bootstrapped" ]]; then
    log "seeding tax tables and creating made-up practice companies (bootstrap.rb)"
    local clerk_arg=()
    if [[ "$SELF_HOST_CLERK_MODE" == "stub" ]]; then
      clerk_arg=(env "SH_CLERK_IDS_JSON=$(cat "$SELF_HOST_STATE_DIR/clerk.json")")
    else
      clerk_arg=(env "SH_ADMIN_EMAIL=${SH_ADMIN_EMAIL}" "SH_ADMIN_CLERK_ID=${SH_ADMIN_CLERK_ID}")
    fi
    run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" "${clerk_arg[@]}" bundle exec rails runner - <"$SELF_HOST_DIR/bootstrap.rb"
    date -u +%Y-%m-%dT%H:%M:%SZ >"$SELF_HOST_STATE_DIR/bootstrapped"
    chmod 600 "$SELF_HOST_STATE_DIR/bootstrapped"
  elif [[ "$REBIND_ADMIN" == true ]]; then
    [[ -n "${SH_ADMIN_EMAIL:-}" && -n "${SH_ADMIN_CLERK_ID:-}" ]] ||
      die "--rebind-admin requires SH_ADMIN_EMAIL and SH_ADMIN_CLERK_ID"
    [[ "${SH_ADMIN_CLERK_ID}" =~ ^user_[A-Za-z0-9]+$ ]] ||
      die "--rebind-admin requires SH_ADMIN_CLERK_ID matching ^user_[A-Za-z0-9]+$"
    log "rebinding practice super_admin login to ${SH_ADMIN_EMAIL} (${SH_ADMIN_CLERK_ID})"
    log "NOTE: rebinding updates the existing super_admin record; past audit and payroll actions recorded under that user ID will now appear under ${SH_ADMIN_EMAIL}."
    run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" \
      env "SH_ADMIN_EMAIL=${SH_ADMIN_EMAIL}" "SH_ADMIN_CLERK_ID=${SH_ADMIN_CLERK_ID}" \
      bundle exec rails runner '
        TenantScope.as_system(reason: "Rebind self-host practice admin identity") do
          org = Organization.find_by!(slug: "cornerstone-practice")
          admin = org.users.where(role: "super_admin").order(:id).first!
          admin.update!(email: ENV.fetch("SH_ADMIN_EMAIL"), clerk_id: ENV.fetch("SH_ADMIN_CLERK_ID"), active: true)
          DemoOrganizationEmailApproval.find_or_create_by!(organization: org, email: admin.email) do |a|
            a.source = "admin_added"
            a.created_by = admin
          end
          puts "[self-host:rebind] user_id=#{admin.id} email=#{admin.email} clerk_id=#{admin.clerk_id} (past actions for user_id=#{admin.id} now appear under #{admin.email})"
        end
      '
  fi

  if [[ "$has_migrations" == "t" ]]; then
    log "verifying encrypted database columns can be decrypted with current secrets.env"
    run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" \
      bundle exec rails runner 'abort("EncryptedDataReadiness failed — check ACTIVE_RECORD_ENCRYPTION_* keys in secrets.env") unless EncryptedDataReadiness.verify!'
  fi

  log "enforcing RLS on all protected tables (rls:enforce)"
  run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:enforce BATCH_PAUSE=0

  local rls_out
  rls_out="$(run_rails_maint "$SELF_HOST_API_IMAGE" "$maint_env" bundle exec rails rls:status)"
  grep -q '"phase": "enforced"' <<<"$rls_out" || die "RLS status did not report enforced after rls:enforce"
}

main() {
  prepare_state_dirs
  ensure_secrets
  ensure_tls_certs
  write_env_files
  configure_stub_issuer

  if [[ "$SKIP_BUILD" != true ]]; then
    build_api_image
    build_web_bundles
  fi

  render_nginx_conf \
    "$SELF_HOST_STATE_DIR/nginx/nginx.conf" \
    "$SELF_HOST_STATE_DIR/web/staff/_headers" \
    "$SELF_HOST_STATE_DIR/web/employee/_headers" \
    "$SELF_HOST_STATE_DIR/web/employee/_redirects" \
    "$SELF_HOST_ROOT_DOMAIN" \
    "$SELF_HOST_HTTPS_PORT" \
    "$SELF_HOST_CLERK_MODE"

  log "starting nginx, postgres, and redis"
  compose up -d nginx postgres redis

  local nginx_c pg_c redis_c
  nginx_c="$(service_container nginx)"
  pg_c="$(service_container postgres)"
  redis_c="$(service_container redis)"
  wait_until "nginx" 30 "$ENGINE" exec "$nginx_c" wget --quiet --tries=1 --spider http://127.0.0.1:58401/nginx-health
  wait_until "postgres" 60 "$ENGINE" exec "$pg_c" pg_isready -h 127.0.0.1 -p 5432 -U postgres -d postgres
  wait_until "redis" 30 "$ENGINE" exec "$redis_c" redis-cli -h 127.0.0.1 -p 6379 ping

  # Reload Nginx in place so reruns pick up changed certs or nginx.conf without
  # recreating Nginx (whose network namespace the other services share).
  "$ENGINE" exec "$nginx_c" nginx -t >/dev/null 9>&-
  "$ENGINE" exec "$nginx_c" nginx -s reload 9>&-

  bootstrap_postgres_roles_and_db
  prepare_database

  log "starting staff-api, employee-api, and worker"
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

  if [[ "$SELF_HOST_CLERK_MODE" == "stub" ]] && ! activation_passed "$SELF_HOST_STATE_DIR/activation.json"; then
    log "activating Harbor Finch Kitchen employee app via stub issuer"
    python3 -I "$REPO_ROOT/ops/local-prod/stub_session.py" activate \
      "$SELF_HOST_STATE_DIR" "$STAFF_ORIGIN" "$API_ORIGIN" "$SELF_HOST_STATE_DIR/activation.json"
  fi

  git -C "$REPO_ROOT" rev-parse HEAD >"$SELF_HOST_STATE_DIR/installed-commit" 2>/dev/null || echo "unknown" >"$SELF_HOST_STATE_DIR/installed-commit"
  chmod 600 "$SELF_HOST_STATE_DIR/installed-commit"

  local elapsed=$((SECONDS - STARTED))
  log "install complete in ${elapsed}s"
  log "staff web:    ${STAFF_ORIGIN}"
  log "employee web: https://harborfinch.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}"
  log "status check: ops/self-host/status.sh"
}

main
