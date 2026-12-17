#!/usr/bin/env bash
# Runs one owner maintenance command (rails db:*, rls:*, local_prod:*) against
# the local production copy, never anything else: it checks cluster identity
# (stage 2), prints the target, then runs the command with maint.env in a
# clean environment. maint.env is never sourced into your shell.
#
#   ops/local-prod/maint.sh rls:status
#   LOCAL_PROD_HOME=~/.cplp/<id> ops/local-prod/maint.sh rls:disable
#
# Exactly one task from the list below, with no arguments: an argument such
# as RAILS_ENV=test or -e test would retarget Rails after its settings were
# checked. local_prod:synthetic:bootstrap needs up.sh's Clerk user and is
# left to up.sh.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MAINT_TASKS=(rls:status rls:install rls:enforce rls:disable rls:shadow_report db:safe_prepare db:schema:load
  local_prod:synthetic:seed local_prod:synthetic:check local_prod:synthetic:install_guards local_prod:synthetic:guards)
[[ $# -eq 1 ]] || die "usage: maint.sh <task>, one of: ${MAINT_TASKS[*]} (no arguments)"
listed=false
for task in "${MAINT_TASKS[@]}"; do [[ "$1" == "$task" ]] && listed=true; done
$listed || die "maint.sh runs only these tasks: ${MAINT_TASKS[*]}"
[[ -f "$ENVS/maint.env" && ! -L "$ENVS/maint.env" ]] || die "no $ENVS/maint.env: run up.sh first"
refuse_inherited_routing
# Rails gets exactly the file validated here: a private copy, checked, then used.
MAINT_SETTINGS="$(mktemp "$ENVS/.maint.XXXXXX")"
trap 'rm -f "$MAINT_SETTINGS"' EXIT
cat "$ENVS/maint.env" >"$MAINT_SETTINGS"
validate_db_settings "maint.env: $*" "maint=$MAINT_SETTINGS"
service_alive postgres || die "the mirror's PostgreSQL is not running: run up.sh first"
verify_cluster_identity
# A schema load only into an empty database, as up.sh does.
[[ "$1" != db:schema:load ]] || check_empty_database
cd "$API_DIR" && with_env maint "$MAINT_SETTINGS" bundle exec rails "$1"
