#!/usr/bin/env bash
# Read-only status check for the containerized self-host install.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ops/self-host/status.sh

Prints container status, HTTPS health endpoints, RLS enforcement status,
Redis connectivity, latest backup summary, and memory/disk usage.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

# Reuse installed settings if present so status.sh works from a fresh shell.
if [[ -f "$SELF_HOST_STATE_DIR/install.env" ]]; then
  # shellcheck disable=SC1090,SC1091
  source "$SELF_HOST_STATE_DIR/install.env"
  SELF_HOST_ROOT_DOMAIN="${INSTALLED_ROOT_DOMAIN:-$SELF_HOST_ROOT_DOMAIN}"
  SELF_HOST_HTTPS_PORT="${INSTALLED_HTTPS_PORT:-$SELF_HOST_HTTPS_PORT}"
  SELF_HOST_CLERK_MODE="${INSTALLED_CLERK_MODE:-$SELF_HOST_CLERK_MODE}"
  SELF_HOST_OFFLINE="${INSTALLED_OFFLINE:-$SELF_HOST_OFFLINE}"
  refresh_origins
fi

validate_common_settings
require_cmd curl awk grep
detect_engine
load_secrets

printf '=== Containers (%s) ===\n' "$COMPOSE_PROJECT_NAME"
"$ENGINE" ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
  --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

printf '\n=== HTTP Health ===\n'
staff_code="$(curl --silent --connect-timeout 5 --max-time 10 --output /dev/null --write-out '%{http_code}' \
  --cacert "$SELF_HOST_STATE_DIR/certs/ca-bundle.pem" \
  --resolve "api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}:127.0.0.1" \
  "https://api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}/up" || true)"
emp_code="$(curl --silent --connect-timeout 5 --max-time 10 --output /dev/null --write-out '%{http_code}' \
  --cacert "$SELF_HOST_STATE_DIR/certs/ca-bundle.pem" \
  --resolve "employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}:127.0.0.1" \
  "https://employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}/up" || true)"
deps_body="$(curl --silent --connect-timeout 5 --max-time 10 \
  --cacert "$SELF_HOST_STATE_DIR/certs/ca-bundle.pem" \
  --resolve "employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}:127.0.0.1" \
  "https://employee-api.${SELF_HOST_ROOT_DOMAIN}:${SELF_HOST_HTTPS_PORT}/health/dependencies" || true)"
printf 'staff-api /up:                 HTTP %s\n' "$staff_code"
printf 'employee-api /up:              HTTP %s\n' "$emp_code"
printf 'employee-api /health/deps:     %s\n' "${deps_body:-unavailable}"

printf '\n=== Database, RLS, and Redis ===\n'
redis_c="$(service_container redis 2>/dev/null || true)"
if [[ -n "$redis_c" ]]; then
  redis_ping="$("$ENGINE" exec "$redis_c" redis-cli -h 127.0.0.1 -p 6379 ping 2>&1 || true)"
  printf 'redis ping:                    %s\n' "${redis_ping:-ERROR}"
else
  printf 'redis ping:                    unavailable (redis container not found)\n'
fi

pg_c="$(service_container postgres 2>/dev/null || true)"
if [[ -n "$pg_c" ]]; then
  runtime_role_check="$(pg_exec_runtime "$DB_NAME" -tAc "SELECT current_user, rolbypassrls, rolsuper FROM pg_roles WHERE rolname = current_user;" 2>&1 || true)"
  printf 'runtime role check:            %s\n' "${runtime_role_check:-ERROR}"
else
  printf 'runtime role check:            unavailable (postgres container not found)\n'
fi

nginx_c="$(service_container nginx 2>/dev/null || true)"
if [[ -n "$nginx_c" && -n "$pg_c" ]]; then
  if rls_raw="$(run_rails_maint "$SELF_HOST_API_IMAGE" "$SELF_HOST_STATE_DIR/env/maint.env" bundle exec rails rls:status 2>&1)"; then
    rls_summary="$(grep -E '"(phase|protected_tables|enforced_tables|kill_switch)"' <<<"$rls_raw" || true)"
    if [[ -n "$rls_summary" ]]; then
      printf 'rls:status:\n%s\n' "$rls_summary"
    else
      printf 'rls:status:                    ERROR (unexpected output from rls:status)\n'
    fi
  else
    printf 'rls:status:                    ERROR (rls:status probe failed)\n'
    printf '%s\n' "$rls_raw" | tail -n 5
  fi
else
  printf 'rls:status:                    unavailable (nginx or postgres container not found)\n'
fi

printf '\n=== Backups and Disk ===\n'
latest_backup="$(find "$SELF_HOST_BACKUP_DIR" -maxdepth 1 -type d -name 'backup-*' 2>/dev/null | sort | tail -n 1 || true)"
printf 'latest backup:                 %s\n' "${latest_backup:-none}"
printf 'state dir disk:                %s\n' "$(du -sh "$SELF_HOST_STATE_DIR" 2>/dev/null | awk '{print $1}')"
if [[ -f "$SELF_HOST_STATE_DIR/update-in-progress" ]]; then
  printf 'WARNING:                       interrupted update marker present (%s)\n' "$(sh_quote "$SELF_HOST_STATE_DIR/update-in-progress")"
  print_update_marker_guidance "$SELF_HOST_STATE_DIR/update-in-progress"
fi
if [[ -f "$SELF_HOST_STATE_DIR/rollback-in-progress" ]]; then
  printf 'WARNING:                       interrupted rollback marker present (%s)\n' "$(sh_quote "$SELF_HOST_STATE_DIR/rollback-in-progress")"
fi

printf '\n=== Container Memory ===\n'
containers="$("$ENGINE" ps -q --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}")"
if [[ -n "$containers" ]]; then
  # shellcheck disable=SC2086
  "$ENGINE" stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}' $containers
else
  printf 'no running containers\n'
fi
