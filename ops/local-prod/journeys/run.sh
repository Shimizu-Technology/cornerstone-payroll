#!/usr/bin/env bash
# The M1.2 timekeeping journeys on a running mirror (real Clerk mode only):
# the phone clock-in with emulated geolocation and the kiosk clock-in, then
# the persisted punch rows read as payroll_app in Kitchen's context.
#
#   ops/local-prod/journeys/run.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
[[ $# -eq 0 ]] || die "journeys/run.sh takes no arguments"
[[ "$(cat "$STATE/clerk-mode" 2>/dev/null)" == real ]] || die "the journeys sign in through Clerk; $STATE was built in Clerk stub mode"
tenant="https://${TENANT_HOSTS[0]}.$ROOT_DOMAIN:$HTTPS_PORT"
failures=0

echo "== Phone clock-in (geolocation inside the Kitchen site)"
clean_env node "$LP_DIR/journeys/phone_clock.mjs" "$WEB_DIR" "$tenant" "$EMPLOYEE_API_ORIGIN" || failures=$((failures + 1))
echo "== Kiosk clock-in (Employee 02, PIN from Keychain)"
clean_env node "$LP_DIR/journeys/kiosk.mjs" "$WEB_DIR" "$STAFF_ORIGIN" "$API_ORIGIN" "$EMPLOYEE_API_ORIGIN" || failures=$((failures + 1))

echo "== Persisted punches (payroll_app, Kitchen's tenant context)"
snapshot="$(mktemp "$ENVS/.journeys.XXXXXX")"
trap 'rm -f "$snapshot"' EXIT
cat "$ENVS/staff.env" >"$snapshot"
validate_db_settings "staff.env" "staff=$snapshot"
verify_cluster_identity
(cd "$API_DIR" && with_env staff "$snapshot" bundle exec rails runner "$LP_DIR/journeys/punches.rb") || failures=$((failures + 1))

if ((failures == 0)); then echo "Both journeys produced their punch rows."; else echo "$failures journey check(s) failed."; exit 1; fi
