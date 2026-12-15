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
[[ -f "$ENVS/maint.env" ]] || die "no $ENVS/maint.env: run up.sh first"
service_alive postgres || die "the mirror's PostgreSQL is not running: run up.sh first"
refuse_inherited_routing
verify_cluster_identity
log "target: database $MIRROR_DB_NAME on $MIRROR_PG_HOST port $MIRROR_PG_PORT ($*)"
cd "$API_DIR" && with_env "$ENVS/maint.env" bundle exec rails "$@"
