#!/usr/bin/env bash
# Runs one acceptance probe (a Ruby file in this directory) with rails runner
# against the mirror in LOCAL_PROD_HOME, with one generated env file's
# settings: maint (the owner), staff or worker (payroll_app, guard as the
# running processes have it). Cluster identity (stage 1, then stage 2) and the
# printed target come first, every time; nothing is sourced into the caller.
#
#   LOCAL_PROD_HOME=~/.cplp/<id> rails.sh maint|staff|worker PROBE.rb [ARG ...]
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"
[[ $# -ge 2 ]] || die "usage: rails.sh maint|staff|worker PROBE.rb [ARG ...]"
profile="$1" probe="$2"
shift 2
case "$profile" in maint | staff | worker) ;; *) die "rails.sh: unknown profile $profile" ;; esac
[[ "$(dirname "$(cd "$(dirname "$probe")" && pwd -P)/x")" == "$LP_DIR/test/acceptance" && "$probe" == *.rb ]] ||
  die "rails.sh runs only the probes in $LP_DIR/test/acceptance"
refuse_inherited_routing
[[ -f "$ENVS/$profile.env" && ! -L "$ENVS/$profile.env" ]] || die "no $ENVS/$profile.env: run up.sh first"
verify_cluster_stage2
log "target: database $DB_NAME on $MIRROR_PG_HOST port $MIRROR_PG_PORT ($(basename "$probe") as $profile)" >&2
cd "$API_DIR" && with_env "$profile" "$ENVS/$profile.env" bundle exec rails runner "$probe" "$@"
