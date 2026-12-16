#!/usr/bin/env bash
# Runs one owner maintenance command (rails db:*, rls:*, local_prod:*) against
# the local production copy, never anything else: it checks cluster identity
# (stage 2), prints the target, then runs the command with maint.env in a
# clean environment. maint.env is never sourced into your shell.
#
#   ops/local-prod/maint.sh rls:status
#   LOCAL_PROD_HOME=~/.cplp/<id> ops/local-prod/maint.sh rls:disable
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ $# -ge 1 ]] || die "usage: maint.sh <rails task> [args...]"
[[ -f "$ENVS/maint.env" && ! -L "$ENVS/maint.env" ]] || die "no $ENVS/maint.env: run up.sh first"
refuse_inherited_routing
# Rails gets exactly the file validated here: a private copy, checked, then used.
MAINT_SETTINGS="$(mktemp "$ENVS/.maint.XXXXXX")"
trap 'rm -f "$MAINT_SETTINGS"' EXIT
cat "$ENVS/maint.env" >"$MAINT_SETTINGS"
validate_db_settings "maint.env: $*" "maint=$MAINT_SETTINGS"
service_alive postgres || die "the mirror's PostgreSQL is not running: run up.sh first"
verify_cluster_identity
cd "$API_DIR" && with_env maint "$MAINT_SETTINGS" bundle exec rails "$@"
