#!/usr/bin/env bash
# Bring up the local production copy: one command, safe to rerun once it has
# been built. A fresh build that fails marks its home FAILED: purge it.
#
#   ops/local-prod/up.sh                 # RLS enforced (the default)
#   LOCAL_PROD_RLS_PHASE=shadow ops/local-prod/up.sh   # fresh data only
#   LOCAL_PROD_CLERK_MODE=stub LOCAL_PROD_HOME=~/.cplp/<8 hex> ops/local-prod/up.sh   # no Clerk requests
#
# Real Clerk mode needs the operator-approved ops/local-prod/clerk-instance.pin
# and its MFA evidence (README, Operator setup); every Clerk call goes through
# clerk_guard.py.
#
# See ops/local-prod/README.md for what runs and how to reach it.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PHASE="${LOCAL_PROD_RLS_PHASE:-enforced}"
[[ "$PHASE" == enforced || "$PHASE" == shadow ]] || die "LOCAL_PROD_RLS_PHASE must be enforced or shadow"
# MFA is enforced (REQUIRE_MFA=true with the pinned instance's attestation) in
# both service environments. Only a non-audit run may turn it off.
REQUIRE_MFA_VALUE="${LOCAL_PROD_REQUIRE_MFA:-true}"
[[ "$REQUIRE_MFA_VALUE" == true || "$REQUIRE_MFA_VALUE" == false ]] || die "LOCAL_PROD_REQUIRE_MFA must be true or false"
VIEW_AS_READY_VALUE="${LOCAL_PROD_VIEW_AS_READY:-true}"
[[ "$VIEW_AS_READY_VALUE" == true || "$VIEW_AS_READY_VALUE" == false ]] || die "LOCAL_PROD_VIEW_AS_READY must be true or false"
DEMO_EMAIL_ALLOWLIST_VALUE="${LOCAL_PROD_DEMO_EMAIL_ALLOWLIST:-demo.client+clerk_test@example.com,demo.employee+clerk_test@example.com,demo.manager+clerk_test@example.com,demo.viewer+clerk_test@example.com}"
[[ "$DEMO_EMAIL_ALLOWLIST_VALUE" != *"'"* && "$DEMO_EMAIL_ALLOWLIST_VALUE" != *$'\n'* ]] || die "LOCAL_PROD_DEMO_EMAIL_ALLOWLIST must not contain single quotes or newlines"

# Inert Clerk settings for LOCAL_PROD_CLERK_MODE=stub. The publishable key
# names clerk-stub.cornerstone.localhost (loopback, nothing listens there), so a
# browser opening the stubbed sites never reaches Clerk. The issuer only passes
# local mode's format check: LOCAL_CLERK_MODE=stub makes the API refuse every
# Clerk host (LocalDeployment.outbound_allowed?).
STUB_CLERK_ISSUER="https://local-prod-stub.clerk.accounts.dev"
STUB_CLERK_PUBLISHABLE_KEY="pk_test_Y2xlcmstc3R1Yi5jb3JuZXJzdG9uZS5sb2NhbGhvc3Qk"
STUB_CLERK_SECRET_KEY="sk_test_localprodstubnotakey"
# Where the API reads its token keys in stub mode: this home's own JWKS
# (stub_session.py keys), served by Caddy on loopback. Tokens it accepts are
# the ones stub_session.py signs with this home's key.
STUB_CLERK_API_BASE="https://clerk-stub.$ROOT_DOMAIN:$HTTPS_PORT"
# Stub mode's MFA attestation names no real instance, and says so.
STUB_MFA_ENV="CLERK_MFA_ATTESTED_INSTANCE_ID='ins_localprodstub'
CLERK_MFA_EVIDENCE_REF='stub mode: no Clerk instance (LOCAL_PROD_CLERK_MODE=stub)'"
# validated_env.py's Rails probe gives up after PROBE_TIMEOUT; a server's
# launcher is waited for longer than that.
PROBE_TIMEOUT=120
LAUNCH_WAIT=$((PROBE_TIMEOUT + 60))

# A server launch still being validated (validated_env.py and its Rails probe):
# stopped and reaped before up.sh reports anything, so nothing starts after.
PENDING_LAUNCHER=""
stop_launcher() {
  local pid="$PENDING_LAUNCHER"
  PENDING_LAUNCHER=""
  [[ -n "$pid" ]] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for _ in {1..20}; do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

on_exit() {
  local status=$?
  stop_launcher
  ((status == 0)) && return
  if [[ -f "$STATE/building" && ! -L "$STATE/building" ]]; then
    mv "$STATE/building" "$STATE/FAILED"
    printf '[local-prod] the fresh build of %s failed and the home is marked FAILED. Logs: %s. Purge it with down.sh --purge (audit.sh does this itself) and start again.\n' "$STATE" "$LOGS" >&2
    return
  fi
  printf '[local-prod] up.sh stopped early. Logs: %s. Fix the cause and rerun up.sh (it resumes), or run down.sh to stop what started.\n' "$LOGS" >&2
}

# A home whose fresh build failed is never reused, and a home keeps the Clerk
# mode it was built with.
check_home_state() {
  [[ ! -e "$STATE/FAILED" ]] || die "refusing $STATE: its fresh build failed (FAILED); purge it with down.sh --purge"
  local recorded mode="${CLERK_MODE:-real}"
  recorded="$(cat "$STATE/clerk-mode" 2>/dev/null || true)"
  [[ -z "$recorded" || "$recorded" == "$mode" ]] || die "refusing $STATE: it was built with Clerk mode $recorded, not $mode"
  # Seeded before the managed identities and timekeeping fixtures (M1.2):
  # bootstrap runs once, so this home would come up without them.
  [[ ! -f "$STATE/seeded" || -f "$STATE/fixtures-applied" ]] ||
    die "refusing $STATE: it was seeded before the managed identities and timekeeping fixtures; purge it with down.sh --purge and run up.sh again"
}

# Real mode signs in with Playwright's Chromium (activate_tenants, smoke). Its
# browser binary isn't part of the npm package, so check before building.
check_chromium() {
  [[ "$CLERK_MODE" != stub ]] || return 0
  compgen -G "$HOME/Library/Caches/ms-playwright/chromium*" >/dev/null ||
    die "real Clerk mode needs Playwright's Chromium: (cd web && npx playwright install chromium)"
}

begin_build() {
  echo "${CLERK_MODE:-real}" >"$STATE/clerk-mode"
  FRESH=false
  if [[ ! -f "$STATE/seeded" ]]; then
    FRESH=true
    date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/building"
  fi
}

ensure_secrets() {
  if [[ ! -f "$SECRETS" ]]; then
    log "generating secrets in $SECRETS"
    {
      printf "SECRET_KEY_BASE='%s'\n" "$(openssl rand -hex 64)"
      printf "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY='%s'\n" "$(openssl rand -hex 32)"
      printf "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY='%s'\n" "$(openssl rand -hex 32)"
      printf "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT='%s'\n" "$(openssl rand -hex 32)"
      printf "EMPLOYEE_SERVICE_ATTESTATION_SECRET='%s'\n" "$(openssl rand -hex 32)"
      printf "LP_OWNER_PASSWORD='%s'\n" "$(openssl rand -hex 24)"
      printf "LP_APP_PASSWORD='%s'\n" "$(openssl rand -hex 24)"
      printf "LP_STAFF_PASSWORD='%s'\n" "Lp-$(openssl rand -hex 16)"
    } >"$SECRETS"
    chmod 600 "$SECRETS"
  fi
  # shellcheck disable=SC1090
  . "$SECRETS"
  # psql reads passwords from here, so none is ever on a command line.
  printf '127.0.0.1:%s:*:%s:%s\n127.0.0.1:%s:*:payroll_app:%s\n' \
    "$PG_PORT" "$DB_OWNER" "$LP_OWNER_PASSWORD" "$PG_PORT" "$LP_APP_PASSWORD" >"$PGPASS"
  chmod 600 "$PGPASS"
}

ensure_certs() {
  local certs="$STATE/certs"
  if [[ ! -f "$certs/site.pem" ]]; then
    log "issuing a local certificate for *.$ROOT_DOMAIN with mkcert"
    # Creates mkcert's local CA on first use. Trusting it in the keychain is a
    # separate, one-time `mkcert -install` (README); servers here don't need it.
    (cd "$certs" && clean_env mkcert -cert-file site.pem -key-file site-key.pem "$ROOT_DOMAIN" "*.$ROOT_DOMAIN" >/dev/null 2>&1) || die "mkcert failed"
  fi
  # Ruby (and curl) trust the public roots plus mkcert's, so the staff API can
  # reach the employee API over HTTPS exactly as in production.
  local system_bundle
  system_bundle="$(clean_env ruby -ropenssl -e 'print OpenSSL::X509::DEFAULT_CERT_FILE')"
  cat "$system_bundle" "$(clean_env mkcert -CAROOT)/rootCA.pem" >"$certs/ca-bundle.pem"
}

# Real Clerk mode, before anything is built: the pin names an approved
# instance and its MFA evidence matches (clerk_guard.py mfa-env; no request).
# configure_clerk verifies the instance itself before any Clerk write.
MFA_ENV=""
check_clerk_pin() {
  [[ "$CLERK_MODE" != stub ]] || return 0
  MFA_ENV="$(clean_env python3 -I "$LP_DIR/clerk_guard.py" mfa-env)" ||
    die "real Clerk mode needs the operator-approved clerk-instance.pin and its MFA evidence (README, Operator setup); or use LOCAL_PROD_CLERK_MODE=stub"
}

# Real Clerk mode: read the keys file once (strict grammar), verify that exact
# set (read-only requests) and keep it as this home's snapshot. Rails' env
# files, both web builds and clerk_setup.py read only the snapshot, so nothing
# re-reads the keys file after it was verified.
CLERK_SNAPSHOT_ENV="" CLERK_SNAPSHOT_RECORD=""
snapshot_clerk_target() {
  [[ "$CLERK_MODE" != stub ]] || return 0
  CLERK_SNAPSHOT_ENV="$STATE/clerk-target.env" CLERK_SNAPSHOT_RECORD="$STATE/clerk-target.json"
  log "verifying the pinned Clerk instance (read-only) and snapshotting its keys"
  clean_env ${AUDIT_RUN:+LOCAL_PROD_AUDIT_RUN="$AUDIT_RUN"} python3 -I "$LP_DIR/clerk_guard.py" snapshot \
    "$CLERK_ENV_FILE" "$CLERK_SNAPSHOT_ENV" "$CLERK_SNAPSHOT_RECORD" || die "the Clerk target guard refused (nothing was changed)"
}

# One value from the verified snapshot, read with the same strict grammar.
snapshot_value() {
  clean_env python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import clerk_guard as g; print(g.load_env_file(sys.argv[2])[sys.argv[3]])' \
    "$LP_DIR" "$CLERK_SNAPSHOT_ENV" "$1"
}

# The verified frontend host (clerk-target.json), which a publishable key must decode to.
check_publishable_host() {
  clean_env python3 -I -c 'import json, sys; sys.path.insert(0, sys.argv[1]); import clerk_guard as g
sys.exit(0 if g.publishable_host(sys.argv[3]) == json.load(open(sys.argv[2]))["frontend_host"] else 1)' \
    "$LP_DIR" "$CLERK_SNAPSHOT_RECORD" "$1" 2>/dev/null
}

refuse_dotenv_files() {
  # The API skips api/.env in local mode; a web .env would still reach Vite.
  local found
  found="$(cd "$WEB_DIR" && ls -a | grep -E '^\.env' | grep -vx '.env.example' || true)"
  [[ -z "$found" ]] || die "web/ has $(echo "$found" | tr '\n' ' ')- move it aside: local builds take only ops/local-prod's settings"
  [[ ! -f "$API_DIR/.env" ]] || warn "api/.env exists; local mode ignores it"
}

write_envs() {
  local owner_url="postgres://$DB_OWNER:$LP_OWNER_PASSWORD@127.0.0.1:$PG_PORT/$DB_NAME"
  local app_url="postgres://payroll_app:$LP_APP_PASSWORD@127.0.0.1:$PG_PORT/$DB_NAME"

  # Every setting that decides production behaviour is pinned here; nothing
  # comes from the caller's shell or a .env file.
  {
    echo "RAILS_ENV='production'"
    echo "DEPLOYMENT_ENV='local'"
    echo "RAILS_LOG_LEVEL='info'"
    echo "AUTH_ENABLED='true'"
    echo "REQUIRE_MFA='$REQUIRE_MFA_VALUE'"
    if [[ "$REQUIRE_MFA_VALUE" == true ]]; then
      if [[ "$CLERK_MODE" == stub ]]; then echo "$STUB_MFA_ENV"; else echo "$MFA_ENV"; fi
    fi
    echo "FORCE_SSL='true'"
    echo "USE_SOLID_CACHE='true'"
    echo "USE_SOLID_QUEUE='true'"
    echo "USE_SOLID_CABLE='true'"
    if [[ "$CLERK_MODE" == stub ]]; then
      echo "CLERK_SECRET_KEY='$STUB_CLERK_SECRET_KEY'"
      echo "CLERK_PUBLISHABLE_KEY='$STUB_CLERK_PUBLISHABLE_KEY'"
      echo "CLERK_ISSUER='$STUB_CLERK_ISSUER'"
      echo "CLERK_API_BASE='$STUB_CLERK_API_BASE'"
      echo "LOCAL_CLERK_MODE='stub'"
    else
      grep -E '^(CLERK_SECRET_KEY|CLERK_PUBLISHABLE_KEY|CLERK_ISSUER)=' "$CLERK_SNAPSHOT_ENV"
    fi
    echo "CLERK_AUTHORIZED_PARTIES='$STAFF_ORIGIN'"
    echo "CORS_ORIGINS='$STAFF_ORIGIN'"
    echo "FRONTEND_URL='$STAFF_ORIGIN'"
    echo "TENANT_ROOT_DOMAIN='$ROOT_DOMAIN'"
    echo "LOCAL_HTTPS_PORT='$HTTPS_PORT'"
    echo "TRUSTED_PROXY_CIDRS='127.0.0.1/32,::1/128'"
    echo "ACTIVE_STORAGE_SERVICE='local'"
    echo "R2_STORAGE_BACKEND='local'"
    echo "LOCAL_STORAGE_ROOT='$STATE/storage'"
    echo "LOCAL_MAIL_CAPTURE_DIR='$STATE/mail'"
    echo "RESEND_FROM_EMAIL='Cornerstone Payroll <payroll@$ROOT_DOMAIN>'"
    echo "MAILER_FROM_EMAIL='payroll@$ROOT_DOMAIN'"
    echo "PORTAL_EMAIL_NOTIFICATIONS_ENABLED='true'"
    echo "DEMO_EMAIL_ALLOWLIST='$DEMO_EMAIL_ALLOWLIST_VALUE'"
    echo "VIEW_AS_READY='$VIEW_AS_READY_VALUE'"
    echo "DATABASE_URL='$owner_url'"
    echo "CACHE_DATABASE_URL='$owner_url'"
    echo "QUEUE_DATABASE_URL='$owner_url'"
    echo "CABLE_DATABASE_URL='$owner_url'"
    echo "RLS_DATABASE_URL='$app_url'"
    echo "RACK_ATTACK_REDIS_URL='redis://127.0.0.1:$REDIS_PORT/0'"
    echo "SSL_CERT_FILE='$STATE/certs/ca-bundle.pem'"
    grep -E '^(SECRET_KEY_BASE|ACTIVE_RECORD_ENCRYPTION_[A-Z_]+|EMPLOYEE_SERVICE_ATTESTATION_SECRET)=' "$SECRETS"
  } >"$ENVS/common.env"

  # Owner maintenance (migrations, rls:*, seeding): the guard is off, so the
  # primary connection is the owner, as in the runbook's secured shell.
  { cat "$ENVS/common.env"
    echo "MIGRATION_DATABASE_URL='$owner_url'"
    echo "RLS_CONTEXT_GUARD_MODE='off'"
  } >"$ENVS/maint.env"
  chmod 600 "$ENVS"/*.env
}

# Prints the database, host and port maint.env targets (no credentials) and
# refuses anything but the mirror's own cluster, before PostgreSQL starts.
preflight_target() {
  refuse_inherited_routing
  check_socket_path
  validate_db_settings "maint.env, owner" "maint=$ENVS/maint.env" "common=$ENVS/common.env"
  preflight_ports
}

# Every mirror port is free on loopback, or held by this home's own service:
# TCP for all six, and UDP 8443 (Caddy's HTTP/3).
preflight_ports() {
  local entry port service holder
  for entry in "$PG_PORT:postgres" "$REDIS_PORT:redis" "$HTTPS_PORT:caddy" "$CADDY_ADMIN_PORT:caddy" "$STAFF_PORT:staff" "$EMPLOYEE_PORT:employee"; do
    port="${entry%%:*}" service="${entry#*:}"
    holder="$(port_holder "$port")"
    [[ -z "$holder" || "$holder" == "$(service_pid "$service")" ]] ||
      die "port $port ($service) is in use by pid $holder, not this mirror's $service: another local-prod may be running; stop it or wait"
  done
  holder="$(udp_port_holder "$HTTPS_PORT")"
  [[ -z "$holder" || "$holder" == "$(service_pid caddy)" ]] ||
    die "UDP port $HTTPS_PORT (caddy HTTP/3) is in use by pid $holder: another local-prod may be running; stop it or wait"
}

# The running processes' settings depend on the RLS phase, so these are
# written only after prepare_database has checked the live database.
write_process_envs() {
  local staff_guard=log worker_guard=log expect=""
  if [[ "$PHASE" == enforced ]]; then staff_guard=raise worker_guard=raise expect="RLS_EXPECT_ENFORCED='true'"; fi

  { cat "$ENVS/common.env"
    echo "PORT='$STAFF_PORT'"; echo "PIDFILE='$RUN/staff.pid'"
    echo "SOLID_QUEUE_IN_PUMA='false'"
    echo "RLS_CONTEXT_GUARD_MODE='$staff_guard'"; echo "$expect"
    echo "EMPLOYEE_API_URL='$EMPLOYEE_API_ORIGIN'"
  } >"$ENVS/staff.env"

  { cat "$ENVS/common.env"
    echo "RLS_CONTEXT_GUARD_MODE='$worker_guard'"; echo "$expect"
    echo "EMPLOYEE_API_URL='$EMPLOYEE_API_ORIGIN'"
  } >"$ENVS/worker.env"

  { cat "$ENVS/common.env"
    echo "PORT='$EMPLOYEE_PORT'"; echo "PIDFILE='$RUN/employee.pid'"
    echo "APP_PROCESS_ROLE='employee_web'"
    echo "DB_POOL_MAX='3'"; echo "RAILS_MAX_THREADS='3'"; echo "WEB_CONCURRENCY='1'"
    echo "SOLID_QUEUE_IN_PUMA='false'"
    echo "RLS_CONTEXT_GUARD_MODE='raise'"; echo "$expect"
  } >"$ENVS/employee.env"
  chmod 600 "$ENVS"/*.env
}

# Starts the private cluster only. Roles and the database come after stage 1.
start_postgres() {
  local data="$STATE/pg/data"
  verify_cluster_paths
  if [[ ! -f "$data/PG_VERSION" ]]; then
    log "creating the private PostgreSQL 16 cluster in $data (port $PG_PORT)"
    # The bootstrap superuser reaches the cluster only through the private
    # socket directory; TCP logins need a password.
    clean_env "$PG_BIN/initdb" -D "$data" -U postgres --auth-local=trust --auth-host=scram-sha-256 -E UTF8 --locale=C >"$LOGS/initdb.log"
    cat >>"$data/postgresql.conf" <<CONF
listen_addresses = '127.0.0.1'
port = $PG_PORT
unix_socket_directories = '$STATE/pg/run'
max_connections = 100
CONF
  fi
  if ! service_alive postgres; then
    require_free_port "$PG_PORT" postgres
    clean_env "$PG_BIN/pg_ctl" -D "$data" -l "$LOGS/postgres.log" -w start >/dev/null
    claim "$(service_pid postgres)" "local-prod postgres :$PG_PORT"
  fi
}

# Bootstrap DDL, only after stage 1 has proved the cluster is this home's.
bootstrap_cluster() {
  # Neon's owner bypasses RLS and can create roles; payroll_app is created
  # by the repo's role script below, through the owner, as the runbook does.
  if [[ "$(psql_super -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$DB_OWNER'")" != 1 ]]; then
    printf "CREATE ROLE %s LOGIN CREATEDB CREATEROLE BYPASSRLS PASSWORD '%s';\n" "$DB_OWNER" "$LP_OWNER_PASSWORD" | psql_super -f -
  fi
  # Lets stage 2 read data_directory over the owner's own connection.
  psql_super -c "GRANT pg_read_all_settings TO $DB_OWNER" >/dev/null 2>&1 || die "granting pg_read_all_settings to $DB_OWNER failed"
  if [[ "$(psql_super -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'")" != 1 ]]; then
    psql_super -c "CREATE DATABASE $DB_NAME OWNER $DB_OWNER"
    psql_super -d "$DB_NAME" -c "ALTER SCHEMA public OWNER TO $DB_OWNER"
  fi
}

# Owner maintenance that writes to the database: stage 2 first, every time,
# with the target printed. mutate LABEL LOG_FILE COMMAND...
mutate() {
  local label="$1" logfile="$2"
  shift 2
  verify_cluster_stage2
  log "target: database $DB_NAME on $MIRROR_PG_HOST port $MIRROR_PG_PORT ($label)"
  "$@" >"$logfile" 2>&1
}

load_schema() {
  [[ "$FRESH" == true ]] || return 0
  verify_cluster_stage2
  check_empty_database
  log "loading db/schema.rb into the empty $DB_NAME (db:schema:load, owner connection)"
  mutate "db:schema:load" "$LOGS/schema_load.log" rails_maint db:schema:load || die "db:schema:load failed (see $LOGS/schema_load.log)"
}

start_redis() {
  service_alive redis && return
  require_free_port "$REDIS_PORT" redis
  clean_env redis-server --bind 127.0.0.1 --port "$REDIS_PORT" --dir "$STATE/redis" --daemonize yes \
    --pidfile "$RUN/redis.pid" --logfile "$LOGS/redis.log" --save "" --appendonly no
  # The daemon writes its pid file just after redis-server returns.
  for _ in {1..40}; do [[ -s "$RUN/redis.pid" ]] && break; sleep 0.25; done
  wait_for redis 20 redis clean_env redis-cli -p "$REDIS_PORT" ping
  claim "$(service_pid redis)" "local-prod redis :$REDIS_PORT"
}

rails_maint() { (cd "$API_DIR" && with_env maint "$ENVS/maint.env" bundle exec rails "$@"); }

# The RLS phase as rls:status reports it (enforced, shadow, partial, not_installed).
rls_phase() {
  local report
  report="$(rails_maint rls:status 2>/dev/null | sed -n '/^{/,$p')"
  python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["enforcement"]["phase"])' "$report" 2>/dev/null || echo unknown
}

# The repo's role script, with its interactive \password replaced by the
# stored one. Built with shell builtins, so the password never reaches argv.
runtime_role_sql() {
  grep -qxF '\password payroll_app' "$API_DIR/db/rls_runtime_role.sql" ||
    die "db/rls_runtime_role.sql no longer has its \\password payroll_app line; update runtime_role_sql in up.sh"
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == '\password payroll_app' ]]; then
      printf "ALTER ROLE payroll_app PASSWORD '%s';\n" "$LP_APP_PASSWORD"
    else
      printf '%s\n' "$line"
    fi
  done <"$API_DIR/db/rls_runtime_role.sql"
}

ensure_auxiliary_schemas() {
  log "ensuring Solid Cache, Solid Queue and Solid Cable schemas are loaded"
  rails_maint runner '
    [
      [:cache, "solid_cache_entries", "db/cache_schema.rb"],
      [:queue, "solid_queue_jobs", "db/queue_schema.rb"],
      [:cable, "solid_cable_messages", "db/cable_schema.rb"],
    ].each do |db_name, table, schema_rel|
      schema_file = Rails.root.join(schema_rel)
      next unless schema_file.exist?

      ActiveRecord::Base.establish_connection(db_name)
      next if ActiveRecord::Base.connection.table_exists?(table)

      puts "[local-prod] loading #{schema_rel} into #{db_name} database"
      load(schema_file)
      unless ActiveRecord::Base.connection.table_exists?(table)
        raise "Expected #{table} to exist after loading #{schema_rel}"
      end
    end
  ' >"$LOGS/auxiliary_schemas.log" 2>&1 || die "loading Solid Cache/Queue/Cable schemas failed (see $LOGS/auxiliary_schemas.log)"
}

prepare_database() {
  log "migrating with db:safe_prepare (owner connection)"
  mutate "db:safe_prepare" "$LOGS/prepare.log" rails_maint db:safe_prepare || die "db:safe_prepare failed (see $LOGS/prepare.log)"
  verify_cluster_stage2
  ensure_auxiliary_schemas

  if [[ "$(owner_psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app'")" != 1 ]]; then
    log "creating payroll_app with db/rls_runtime_role.sql"
    verify_cluster_stage2
    runtime_role_sql | owner_psql -1 -f - >"$LOGS/rls_role.log" 2>&1 || die "rls_runtime_role.sql failed (see $LOGS/rls_role.log)"
  fi

  # Decided from the live database, so rls:disable followed by a shadow run works.
  local current; current="$(rls_phase)"
  case "$current" in
    enforced | partial) [[ "$PHASE" == enforced ]] ||
      die "the database is $current; shadow needs fresh data (down.sh --purge) or rls:disable first (README)" ;;
    shadow | not_installed) ;;
    *) die "can't read the database's RLS phase (rls:status said ${current}); see $LOGS" ;;
  esac
  log "staging RLS policies (rls:install; the database is $current)"
  mutate "rls:install" "$LOGS/rls_install.log" rails_maint rls:install || die "rls:install failed (see $LOGS/rls_install.log)"

  # Never db:seed: db/seeds.rb refuses DEPLOYMENT_ENV=local. Only the files
  # ops/local-prod/fixtures.lock pins, after every hash is verified.
  if [[ ! -f "$STATE/seeded" ]]; then
    log "seeding tax tables and consent wording from ops/local-prod/fixtures.lock (local_prod:synthetic:seed)"
    mutate "local_prod:synthetic:seed" "$LOGS/seed.log" rails_maint local_prod:synthetic:seed ||
      die "local_prod:synthetic:seed failed (see $LOGS/seed.log)"
  fi
}

# The demo-shape triggers on organizations and companies (local_prod:synthetic:
# install_guards; never in a migration or schema.rb). Installed on every run,
# before bootstrap writes any organization or company, so DemoCompany::Seed and
# DemoCompany::ConvertToFlag run under them. Cluster identity comes first,
# stage 1 and then stage 2: a refusal means no DDL and no data change.
install_guards() {
  verify_cluster_stage1
  log "installing the demo-shape guards (local_prod:synthetic:install_guards)"
  mutate "local_prod:synthetic:install_guards" "$LOGS/install_guards.log" rails_maint local_prod:synthetic:install_guards ||
    die "installing the demo-shape guards failed (see $LOGS/install_guards.log)"
}

# Every Clerk call goes through clerk_guard.py: the pinned instance, verified,
# with no unknown user. An audit run (start and reset) reconciles the managed
# identities to fixtures.json; a plain run only provisions what's missing.
configure_clerk() {
  local origins=("$STAFF_ORIGIN") mode=provision
  for slug in "${TENANT_HOSTS[@]}"; do origins+=("https://$slug.$ROOT_DOMAIN:$HTTPS_PORT"); done
  if [[ "$CLERK_MODE" == stub ]]; then
    log "Clerk stub mode: recording the Clerk setup instead of running it (no Clerk requests)"
    clean_env python3 -I "$LP_DIR/clerk_stub.py" "$STATE/clerk.json" "$STATE/clerk-stub.json" "${origins[@]}" || die "Clerk stub failed"
    clean_env python3 -I "$LP_DIR/stub_session.py" keys "$STATE" || die "the stub session keys could not be created"
    return
  fi
  [[ -z "$AUDIT_RUN" ]] || mode=reconcile
  log "Clerk ($mode): verifying the pinned instance, then the managed identities in fixtures.json"
  clean_env python3 -I "$LP_DIR/clerk_setup.py" "$mode" "$CLERK_SNAPSHOT_ENV" "$CLERK_SNAPSHOT_RECORD" "$STATE/clerk.json" "${origins[@]}" ||
    die "Clerk $mode failed (nothing past the refusal was changed)"
}

# The kiosk workers in fixtures.json whose PIN bootstrap sets.
kiosk_pin_workers() {
  python3 -I -c 'import json,sys; print(" ".join(w["employee"] for w in json.load(open(sys.argv[1]))["timekeeping"]["workers"] if w.get("kiosk_pin")))' "$LP_DIR/fixtures.json"
}

bootstrap_data() {
  [[ -f "$STATE/seeded" ]] && return
  log "creating the organization, the managed identities, the Harbor Finch demo companies and Kitchen's timekeeping fixtures"
  local workers
  workers="$(kiosk_pin_workers)"
  verify_cluster_stage2
  log "target: database $DB_NAME on $MIRROR_PG_HOST port $MIRROR_PG_PORT (local_prod:synthetic:bootstrap)"
  # New kiosk PINs go to Keychain (cornerstone-local-kiosk-pin-<employee>) and
  # reach bootstrap on its standard input only.
  # shellcheck disable=SC2086
  clean_env python3 -I "$LP_DIR/qa_secrets.py" kiosk-pins $workers |
    (cd "$API_DIR" && with_env maint "$ENVS/maint.env" env LP_CLERK_JSON="$STATE/clerk.json" \
      LP_TENANT_ORIGIN_SUFFIX=".$ROOT_DOMAIN:$HTTPS_PORT" bundle exec rails local_prod:synthetic:bootstrap) >"$LOGS/bootstrap.log" 2>&1 ||
    die "bootstrap failed (see $LOGS/bootstrap.log)"
  touch "$STATE/fixtures-applied" "$STATE/seeded"
}

enforce_rls() {
  if [[ "$PHASE" == enforced ]]; then
    log "enforcing RLS on every protected table (rls:enforce)"
    mutate "rls:enforce" "$LOGS/rls_enforce.log" rails_maint rls:enforce BATCH_PAUSE=0 || die "rls:enforce failed (see $LOGS/rls_enforce.log)"
  fi
}

build_web() {
  local publishable="$STUB_CLERK_PUBLISHABLE_KEY"
  if [[ "$CLERK_MODE" != stub ]]; then
    # From the verified snapshot only, and it must name the verified frontend host.
    publishable="$(snapshot_value VITE_CLERK_PUBLISHABLE_KEY)" || die "the Clerk snapshot has no VITE_CLERK_PUBLISHABLE_KEY"
    check_publishable_host "$publishable" || die "the staff and employee builds' publishable key doesn't name the verified Clerk frontend host"
  fi
  if [[ ! -x "$WEB_DIR/node_modules/.bin/vite" ]]; then
    log "installing web dependencies (npm ci)"
    (cd "$WEB_DIR" && clean_env npm ci --no-audit --no-fund) >"$LOGS/npm-ci.log" 2>&1 || die "npm ci failed (see $LOGS/npm-ci.log)"
  fi

  # The source fingerprint covers commits, staged and unstaged edits and
  # untracked files under web/.
  local source
  source="$( { git -C "$REPO_DIR" rev-parse HEAD; git -C "$REPO_DIR" status --porcelain=v1 -uall -- web; git -C "$REPO_DIR" diff HEAD -- web
    git -C "$REPO_DIR" ls-files -o --exclude-standard -z -- web | (cd "$REPO_DIR" && xargs -0 shasum 2>/dev/null) || true; } | shasum | cut -c1-40)"

  local surface
  for surface in staff employee; do
    local api_url="$API_ORIGIN/api/v1"
    [[ "$surface" == employee ]] && api_url="$EMPLOYEE_API_ORIGIN/api/v1"
    local build_env=(VITE_APP_SURFACE="$surface" VITE_API_URL="$api_url" VITE_AUTH_ENABLED=true
      DEPLOYMENT_ENV=local VITE_DEPLOYMENT_ENV=local VITE_TENANT_ROOT_DOMAIN="$ROOT_DOMAIN"
      VITE_PUBLIC_POSTHOG_ENABLED=false VITE_CLERK_PUBLISHABLE_KEY="$publishable")
    local stamp out="$STATE/web/$surface"
    stamp="$source-$(printf '%s\n' "${build_env[@]}" | shasum | cut -c1-40)"
    if [[ -f "$out/.built-from" && "$(cat "$out/.built-from")" == "$stamp" ]]; then continue; fi
    log "building the $surface surface (local mode)"
    (cd "$WEB_DIR" && clean_env "${build_env[@]}" npm run build) >"$LOGS/build-$surface.log" 2>&1 ||
      die "$surface build failed (see $LOGS/build-$surface.log)"
    # Swap in whole, so Caddy never serves half of a build.
    rm -rf "$out.new" "$out.old"
    cp -R "$WEB_DIR/dist" "$out.new" && echo "$stamp" >"$out.new/.built-from"
    [[ -d "$out" ]] && mv "$out" "$out.old"
    mv "$out.new" "$out" && rm -rf "$out.old"
  done
}

start_caddy() {
  local stub_keys=()
  [[ "$CLERK_MODE" != stub ]] || stub_keys=("$STATE/clerk-stub/public")
  python3 -I "$LP_DIR/caddyfile.py" "$STATE" "$ROOT_DOMAIN" "$HTTPS_PORT" "$STAFF_PORT" "$EMPLOYEE_PORT" "$CADDY_ADMIN" \
    ${stub_keys[@]+"${stub_keys[@]}"} >"$STATE/Caddyfile"
  clean_env caddy validate --config "$STATE/Caddyfile" --adapter caddyfile >"$LOGS/caddy-validate.log" 2>&1 || die "Caddyfile invalid (see $LOGS/caddy-validate.log)"
  if service_alive caddy; then
    clean_env caddy reload --config "$STATE/Caddyfile" --adapter caddyfile --address "$CADDY_ADMIN" >/dev/null
    return
  fi
  require_free_port "$HTTPS_PORT" caddy
  require_free_port "$CADDY_ADMIN_PORT" "caddy admin"
  clean_env XDG_DATA_HOME="$STATE/caddy" XDG_CONFIG_HOME="$STATE/caddy" caddy start --config "$STATE/Caddyfile" --adapter caddyfile \
    --pidfile "$RUN/caddy.pid" >"$LOGS/caddy-start.log" 2>&1 || die "caddy failed to start (see $LOGS/caddy-start.log)"
  service_alive caddy || die "caddy did not stay up (see $LOGS/caddy-start.log)"
  claim "$(service_pid caddy)" "local-prod caddy :$HTTPS_PORT"
}

# Caddy's own listeners are loopback only: TCP 8443 and 2099, plus UDP 8443
# when HTTP/3 is on (recorded). Tailscale's separate tailnet listener on 8443
# belongs to another process and is left alone.
check_caddy_listeners() {
  local pid tcp udp address http3=off
  pid="$(service_pid caddy)"
  [[ -n "$pid" ]] || die "caddy is not running"
  tcp="$(lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p' | sort -u || true)"
  udp="$(lsof -nP -a -p "$pid" -iUDP -Fn 2>/dev/null | sed -n 's/^n//p' | sort -u || true)"
  for address in $tcp; do
    [[ "$address" =~ ^(127\.0\.0\.1|\[::1\]):($HTTPS_PORT|$CADDY_ADMIN_PORT)$ ]] || die "caddy listens on $address (TCP), not loopback $HTTPS_PORT/$CADDY_ADMIN_PORT only"
  done
  for address in $udp; do
    [[ "$address" =~ ^(127\.0\.0\.1|\[::1\]):$HTTPS_PORT$ ]] || die "caddy listens on $address (UDP), not loopback $HTTPS_PORT only"
    http3=on
  done
  grep -qx "127.0.0.1:$HTTPS_PORT" <<<"$tcp" && grep -qx "127.0.0.1:$CADDY_ADMIN_PORT" <<<"$tcp" ||
    die "caddy is not listening on 127.0.0.1:$HTTPS_PORT and 127.0.0.1:$CADDY_ADMIN_PORT"
  { echo "http3=$http3"; sed 's/^/tcp /' <<<"$tcp"; [[ -z "$udp" ]] || sed 's/^/udp /' <<<"$udp"; } >"$STATE/caddy-listeners"
  log "caddy listens on loopback only (HTTP/3 $http3): $(echo $tcp $udp)"
}

# One launch at a time per home: an exclusive flock(2) on $RUN/launch.lock
# (fd 8, taken by a short-lived python3 on the inherited file, as audit.sh
# does), held from the checks through the launch and its record. Nothing
# launched keeps fd 8.
take_launch_lock() {
  exec 8>>"$RUN/launch.lock"
  python3 -I -c '
import fcntl, sys, time
deadline = time.time() + float(sys.argv[1])
while True:
    try:
        fcntl.flock(8, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.time() > deadline:
            sys.exit(1)
        time.sleep(0.2)
' "$LAUNCH_WAIT" || die "another launch held $RUN/launch.lock for ${LAUNCH_WAIT}s"
}

start_rails() {
  local name="$1" port="$2" envfile="$ENVS/$1.env" pidfile="$RUN/$1.pid" record; shift 2
  record="$(identity_file "$name")"
  take_launch_lock
  # The running copy, by its recorded pid and start time, is stopped first,
  # unless another up.sh that is still running launched it.
  local old by by_started holders; old="$(service_pid "$name")"
  if [[ -n "$old" ]]; then
    by="" by_started=""
    if [[ -f "$record" ]]; then by="$(marker_value "$record" by)" by_started="$(marker_value "$record" by_started)"; fi
    if [[ -n "$by" && "$by" != "$$" && -n "$by_started" && "$(process_started "$by")" == "$by_started" ]]; then
      die "$name ($old) was started by another up.sh ($by) that is still running; not starting a second copy"
    fi
    stop_rails_service "$name" "$old" || die "$name ($old) did not stop; not starting a second copy"
    release "$old"
  fi
  # Never a second copy beside one no record vouches for.
  holders="$(unresolved_holders "$name")"
  [[ -z "$holders" ]] ||
    die "pid $holders holds $name's pid file or writes its log ($LOGS/$name.log), and no record matches its start time; not starting a second copy. Check it and stop it by hand."
  rm -f "${RUN:?}/${name:?}.pid" "${RUN:?}/${name:?}.identity"
  [[ -z "$port" ]] || require_free_port "$port" "$name"
  # The record (identity_file in lib.sh) starts with the pending claim, so if
  # this script dies before claiming, the next up.sh or down.sh reconciles it.
  { [[ -z "${DEV_LIFECYCLE_SESSION:-}" ]] || echo "claim=pending"; printf 'by=%s\nby_started=%s\n' "$$" "$(process_started "$$")"; } >"$record"
  # One process per service: validated_env.py records its own pid, checks
  # the env file and execs the app with exactly its settings, and nothing
  # holds this script's output (or the launch lock) open after it exits.
  (cd "$API_DIR" && exec env -i HOME="$HOME" USER="${USER:-}" PATH="$PATH" LANG="${LANG:-en_US.UTF-8}" TMPDIR="${TMPDIR:-/tmp}" \
    ${RBENV_VERSION:+RBENV_VERSION="$RBENV_VERSION"} \
    nohup python3 -I "$LP_DIR/validated_env.py" --profile "$name" ${RUBY_BIN:+--ruby-bin "$RUBY_BIN"} --cache "$RUN/probe" \
      --probe-timeout "$PROBE_TIMEOUT" --supervisor "$$" --pidfile "$pidfile" "$envfile" -- "$@") \
    >>"$LOGS/$name.log" 2>&1 </dev/null 8>&- &
  # The launcher's pid and start time are the eventual server's (exec all the
  # way down). Wait longer than its probe may take; give up only after stopping it.
  PENDING_LAUNCHER=$!
  printf 'pid=%s\nstarted=%s\n' "$PENDING_LAUNCHER" "$(process_started "$PENDING_LAUNCHER")" >>"$record"
  for ((waited = 0; waited < LAUNCH_WAIT; waited++)); do
    [[ -s "$pidfile" ]] && break
    kill -0 "$PENDING_LAUNCHER" 2>/dev/null || break
    sleep 1
  done
  if [[ ! -s "$pidfile" ]]; then
    stop_launcher
    rm -f "${RUN:?}/${name:?}.pid" "${RUN:?}/${name:?}.identity"
    die "$name did not start within ${LAUNCH_WAIT}s, or its settings were refused (see $LOGS/$name.log)"
  fi
  PENDING_LAUNCHER=""
  local pid; pid="$(service_pid "$name")"
  [[ -n "$pid" ]] || die "$name did not start (see $LOGS/$name.log)"
  # A check at record time only: the pid file names the recorded launch, and
  # it runs from this checkout with this service's log.
  [[ "$(head -1 "$pidfile" | tr -d '[:space:]')" == "$pid" ]] && runs_here "$name" "$pid" ||
    die "$name's pid file or process ($pid) is not the launch up.sh recorded; stop it with down.sh"
  claim "$pid" "local-prod $name"
  record_claimed "$name"
  exec 8>&-
}

# Post-start (M1.2): Kitchen's employee app goes on through the staff app,
# signed in as qa-admin with TOTP (the step-up); Catering stays off. Needs RLS
# enforced, Caddy and the employee API healthy, so it runs last. Stub mode
# makes the same staff API calls with a token stub_session.py signs (M1.3).
activate_tenants() {
  if [[ "$PHASE" != enforced ]]; then
    printf '{"mode": "shadow", "skipped": "the employee app switch needs enforced RLS; Kitchen and Catering stay off"}\n' >"$STATE/activation.json"
    log "RLS shadow phase: skipping activate_tenants (the switch needs enforced RLS); Kitchen and Catering stay off"
    return
  fi
  log "activate_tenants: qa-admin turns Kitchen's employee app on through the staff app; Catering stays off"
  if [[ "$CLERK_MODE" == stub ]]; then
    clean_env python3 -I "$LP_DIR/stub_session.py" activate "$STATE" "$STAFF_ORIGIN" "$API_ORIGIN" "$STATE/activation.json" \
      >"$LOGS/activate_tenants.log" 2>&1 || die "activate_tenants failed (see $LOGS/activate_tenants.log and $STATE/activation.json)"
    return
  fi
  clean_env LOCAL_PROD_CLERK_TARGET="$CLERK_SNAPSHOT_RECORD" node "$LP_DIR/activate_tenants.mjs" "$WEB_DIR" "$STAFF_ORIGIN" "$API_ORIGIN" \
    "$STATE/activation.json" >"$LOGS/activate_tenants.log" 2>&1 ||
    die "activate_tenants failed (see $LOGS/activate_tenants.log and $STATE/activation.json)"
}

up_ok() { curl_local -o /dev/null "$1/up"; }
dependencies_ok() { [[ "$(curl_local "$EMPLOYEE_API_ORIGIN/health/dependencies" 2>/dev/null)" == *'"status":"ok"'* ]]; }

start_processes() {
  log "starting staff web (:$STAFF_PORT), worker and employee API (:$EMPLOYEE_PORT)"
  # Loopback only: Caddy is the one way in, as Render's proxy is.
  start_rails employee "$EMPLOYEE_PORT" bundle exec puma -C config/puma.rb -b "tcp://127.0.0.1:$EMPLOYEE_PORT"
  start_rails staff "$STAFF_PORT" bundle exec puma -C config/puma.rb -b "tcp://127.0.0.1:$STAFF_PORT"
  start_rails worker "" bin/jobs
  wait_for "employee API" 120 employee up_ok "$EMPLOYEE_API_ORIGIN"
  wait_for "staff web" 120 staff up_ok "$API_ORIGIN"
  # The employee API's dependency health includes the worker's heartbeat.
  wait_for "worker heartbeat" 180 worker dependencies_ok
}

main() {
  [[ $# -eq 0 ]] || die "up.sh takes no arguments (see README.md)"
  check_clerk_mode
  refuse_audit_overrides
  check_clerk_pin
  # Before anything is created: the home's name and socket length.
  check_home_layout
  check_socket_path
  trap on_exit EXIT
  require_tools
  ensure_dirs
  check_run_json
  check_home_state
  reconcile_pending_claims
  check_chromium
  begin_build
  ensure_secrets
  refuse_dotenv_files
  ensure_certs
  snapshot_clerk_target
  write_envs
  preflight_target
  start_postgres
  verify_cluster_stage1
  bootstrap_cluster
  verify_cluster_stage2
  load_schema
  start_redis
  prepare_database
  install_guards
  write_process_envs
  configure_clerk
  bootstrap_data
  enforce_rls
  build_web
  start_caddy
  check_caddy_listeners
  start_processes
  activate_tenants
  echo "$PHASE" >"$STATE/phase"
  rm -f "$STATE/building"
  log "up. Smoke checks: ops/local-prod/smoke.sh   Stop: ops/local-prod/down.sh"
  log "staff: $STAFF_ORIGIN   employee app: https://harborfinch.$ROOT_DOMAIN:$HTTPS_PORT"
}

# Sourced by ops/local-prod/test/run.sh for its function tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
