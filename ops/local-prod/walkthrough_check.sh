#!/usr/bin/env bash
# Before recording a walkthrough video: fails when the pay run the video uses
# is on a payment release hold (for example the "unsealed" time hold), so
# printing and Record all as issued can't be shown. Read-only; reads as
# payroll_app with staff.env, after the cluster identity check.
#
#   ops/local-prod/walkthrough_check.sh                                  # Kitchen's latest committed regular run
#   ops/local-prod/walkthrough_check.sh harbor-finch-kitchen 2026-11-13  # a named company and pay date
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
(($# <= 2)) || die "usage: walkthrough_check.sh [COMPANY_FIXTURE_KEY] [PAY_DATE]"
[[ -z "${2:-}" || "$2" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "PAY_DATE must be YYYY-MM-DD"
[[ -z "${1:-}" || "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "COMPANY_FIXTURE_KEY must be a demo fixture key such as harbor-finch-kitchen"
[[ -f "$ENVS/staff.env" && ! -L "$ENVS/staff.env" ]] || die "no $ENVS/staff.env: run up.sh first"
refuse_inherited_routing
service_alive postgres || die "the mirror's PostgreSQL is not running: run up.sh first"

snapshot="$(mktemp "$ENVS/.walkthrough.XXXXXX")"
trap 'rm -f "$snapshot"' EXIT
cat "$ENVS/staff.env" >"$snapshot"
validate_db_settings "staff.env: walkthrough_check" "staff=$snapshot"
verify_cluster_identity
if (cd "$API_DIR" && with_env staff "$snapshot" bundle exec rails runner "$LP_DIR/walkthrough_check.rb" "${1:-}" "${2:-}"); then
  echo "The walkthrough's pay run is not on hold."
else
  echo "Do not record: the walkthrough's pay run is on hold or missing (see above)."
  exit 1
fi
