#!/usr/bin/env bash
# Smoke checks for a running local production copy. Exit 0 only if all pass.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[[ $# -eq 0 ]] || die "smoke.sh takes no arguments"

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s  (%s)\n' "$1" "$2"; failures=$((failures + 1)); }
fetch() { clean_env curl -sS --cacert "$STATE/certs/ca-bundle.pem" --max-time 20 "$@"; }

expect_status() {
  local name="$1" want="$2" url="$3" got
  got="$(fetch -o /dev/null -w '%{http_code}' "$url" || true)"
  [[ "$got" == "$want" ]] && pass "$name" || fail "$name" "HTTP $got, wanted $want"
}

expect_header() {
  local name="$1" url="$2" pattern="$3" headers
  headers="$(fetch -o /dev/null -D - "$url" || true)"
  if grep -iE "$pattern" <<<"$headers" >/dev/null; then pass "$name"; else fail "$name" "no header matching $pattern"; fi
}

expect_body() {
  local name="$1" url="$2" want="$3" refuse="$4" response status body
  response="$(fetch -w '\n%{http_code}' "$url" || true)"
  status="${response##*$'\n'}"
  body="${response%$'\n'*}"
  if [[ "$status" == 200 && "$body" == *"$want"* && "$body" != *"$refuse"* ]]; then pass "$name"; else fail "$name" "HTTP $status, or not the expected page"; fi
}

tenant="https://${TENANT_HOSTS[0]}.$ROOT_DOMAIN:$HTTPS_PORT"

echo "== HTTPS through Caddy"
expect_status "staff site serves the app shell" 200 "$STAFF_ORIGIN/"
expect_status "staff site falls back to the shell for app routes" 200 "$STAFF_ORIGIN/companies"
expect_header "staff site sends its report-only CSP" "$STAFF_ORIGIN/" '^content-security-policy-report-only: .*api\.cornerstone\.localhost:8443'
expect_header "staff site uses Netlify's default caching" "$STAFF_ORIGIN/" '^cache-control: public, max-age=0, must-revalidate'
expect_status "employee address serves the employee app" 200 "$tenant/"
expect_header "employee address is never cached" "$tenant/" '^cache-control: no-store'
expect_header "employee address sends the enforcing CSP" "$tenant/" "^content-security-policy: .*employee-api\\.cornerstone\\.localhost:8443"
expect_body "employee address serves the draft terms page" "$tenant/terms" "<title>Employee App Terms of Use" 'id="root"'
# /terms and /privacy serve exactly the pair fixtures.lock pins and bootstrap records.
for legal in terms privacy; do
  pinned_sha="" pinned=""
  read -r pinned_sha pinned < <(awk -v name="employee-$legal-" '$1 == "terms" && index($3, name) {print $2, $3}' "$LP_DIR/fixtures.lock") || true
  if [[ -z "$pinned_sha" ]]; then
    fail "/$legal serves the pinned legal file" "fixtures.lock has no terms entry for employee-$legal-*.html"
    continue
  fi
  served="$(fetch "$tenant/$legal" | shasum -a 256 | cut -d' ' -f1 || true)"
  if [[ "$served" == "$pinned_sha" ]]; then
    pass "/$legal serves the pinned $(basename "$pinned") (SHA-256 from fixtures.lock)"
  else
    fail "/$legal serves the pinned ${pinned:-legal file}" "the served page differs from fixtures.lock"
  fi
done
expect_status "a missing build asset is a real 404 (staff)" 404 "$STAFF_ORIGIN/assets/local-prod-smoke-missing.js"
expect_status "a missing build asset is a real 404 (employee)" 404 "$tenant/assets/local-prod-smoke-missing.js"
expect_status "the build's _headers file is not served" 404 "$tenant/_headers"
expect_status "the build stamp is not served" 404 "$STAFF_ORIGIN/.built-from"
expect_status "staff API is up" 200 "$API_ORIGIN/up"
expect_header "staff API forces TLS (HSTS)" "$API_ORIGIN/up" '^strict-transport-security:'
expect_status "employee API is up" 200 "$EMPLOYEE_API_ORIGIN/up"
body="$(fetch "$EMPLOYEE_API_ORIGIN/health/dependencies" || true)"
[[ "$body" == *'"status":"ok"'* ]] && pass "employee API dependencies are healthy" || fail "employee API dependencies are healthy" "${body:0:160}"
expect_status "employee API has no payroll routes" 404 "$EMPLOYEE_API_ORIGIN/api/v1/admin/companies"
expect_status "employee API has no Cable" 404 "$EMPLOYEE_API_ORIGIN/cable"

echo "== Database (rls:status as staff web)"
# Nothing below runs Rails against the database unless staff.env and the
# server it reaches are this mirror's own. rls:status and readiness both run
# from one private snapshot of staff.env, validated again as each starts.
staff_snapshot="$(mktemp "$ENVS/.smoke.XXXXXX")"
trap 'rm -f "$staff_snapshot"' EXIT
cat "$ENVS/staff.env" >"$staff_snapshot"
if ! identity="$( (validate_db_settings "staff.env" "staff=$staff_snapshot" && verify_cluster_identity) 2>&1)"; then
  fail "cluster identity" "$(tail -1 <<<"$identity")"
  echo
  echo "$failures smoke check(s) failed; stopped before rls:status and readiness."
  exit 1
fi
pass "cluster identity: staff.env and 127.0.0.1:55432 are this mirror's own database"
phase="$(cat "$STATE/phase" 2>/dev/null || echo unknown)"
report="$(cd "$API_DIR" && with_env staff "$staff_snapshot" bundle exec rails rls:status 2>/dev/null | sed -n '/^{/,$p' || true)"
if verdicts="$(python3 -I - "$report" "$phase" <<'PY'
import json, sys
report, phase = sys.argv[1], sys.argv[2]
if phase not in ("enforced", "shadow"):
    sys.exit(f"unknown phase {phase!r} in the state directory")
data = json.loads(report)
role, summary = data["role"], data["enforcement"]
expected_guard = "raise" if phase == "enforced" else "log"
checks = [
    ("staff web's guard mode is " + expected_guard, data["guard_mode"] == expected_guard),
    ("staff web runs as payroll_app without superuser or BYPASSRLS",
     role["rolname"] == "payroll_app" and role["rolsuper"] is False and role["rolbypassrls"] is False),
    ("the RLS kill switch is off", data["kill_switch"] is False),
    (f"the database phase is {phase}", summary["phase"] == phase),
    ("no table is enabled without being forced (or the reverse)", summary["enabled_xor_forced"] == []),
    ("every protected table is enforced" if phase == "enforced" else "no protected table is enforced yet",
     summary["enforced_tables"] == (summary["protected_tables"] if phase == "enforced" else 0)),
]
for name, ok in checks:
    print(("PASS" if ok else "FAIL") + "\t" + name)
PY
)"; then
  while IFS=$'\t' read -r verdict name; do
    [[ "$verdict" == PASS ]] && pass "$name" || fail "$name" "rls:status disagrees"
  done <<<"$verdicts"
else
  fail "rls:status report" "unreadable or unknown phase"
fi

echo "== Demo-shape guards (owner maintenance, read-only)"
# Structural checks run as the owner, through maint.sh's identity check.
if guards="$("$LP_DIR/maint.sh" local_prod:synthetic:guards 2>&1)"; then
  pass "both demo-shape triggers: table, INSERT and UPDATE, BEFORE, row level, enabled, function, body hash and grants"
else
  fail "demo-shape triggers" "$(grep -E '^FAIL|refus|abort' <<<"$guards" | head -3 | tr '\n' ';')"
fi

echo "== Employee app switch readiness (computed by staff web)"
if out="$(cd "$API_DIR" && with_env staff "$staff_snapshot" bundle exec rails runner "$LP_DIR/readiness.rb" 2>"$LOGS/smoke-readiness.err")"; then
  pass "every readiness check passes for every employee-app employer in fixtures.lock, mfa included"
else
  fail "readiness checks" "see below and $LOGS/smoke-readiness.err"
fi
demo_companies="$(sed -n 's/^DEMO_COMPANIES //p' <<<"$out")"
echo "    demo companies: ${demo_companies:-none}"
python3 -I - "$out" <<'PY' || true
import json, sys
for line in sys.argv[1].splitlines():
    if not line.startswith("READINESS "):
        continue
    row = json.loads(line[len("READINESS "):])
    print("   ", row["company"] + ":", " ".join(f"{c['key']}={c['status']}" for c in row["checks"]))
    for c in row["checks"]:
        if c["status"] != "passed" and c.get("detail"):
            print("      ", c["key"] + ":", c["detail"])
PY

echo "== Post-start activation (activate_tenants)"
activation_skip=""
[[ "$(cat "$STATE/phase" 2>/dev/null)" == shadow ]] && activation_skip=shadow
if activation="$(python3 -I - "$STATE/activation.json" "$activation_skip" <<'PY'
import json, sys
path, skip = sys.argv[1:3]
data = json.load(open(path, encoding="utf-8"))
if skip:
    sys.exit(0 if data.get("mode") == skip and data.get("skipped") else f"{skip}, but activation.json is not a {skip} skip record")
switches = {entry["fixture"]: entry["switches"] for entry in data.get("companies", {}).values()}
kitchen, catering = switches.get("harbor-finch-kitchen", {}), switches.get("harbor-finch-catering", {})
ok = data.get("passed") is True and kitchen.get("employee_portal_enabled") is True and catering.get("employee_portal_enabled") is False
sys.exit(0 if ok else f"Kitchen {kitchen}, Catering {catering}")
PY
)"; then
  if [[ "$activation_skip" == shadow ]]; then echo "SKIP  activation (RLS shadow phase: the switch needs enforced RLS; recorded as skipped)"
  else pass "Kitchen's employee app is on and Catering's is off (activation.json)"; fi
else
  fail "Kitchen's employee app is on and Catering's is off" "see $STATE/activation.json"
fi

if [[ "$(cat "$STATE/clerk-mode" 2>/dev/null)" == stub ]]; then
  echo "== Clerk stub mode (LOCAL_PROD_CLERK_MODE=stub)"
  if python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if r.get("mode") == "stub" and r.get("clerk_requests") == [] else 1)' \
      "$STATE/clerk-stub.json" 2>/dev/null; then
    pass "the Clerk stub recorded zero Clerk requests"
  else
    fail "the Clerk stub recorded zero Clerk requests" "see $STATE/clerk-stub.json"
  fi
  echo "SKIP  browser sign-in (Clerk stub mode: no Clerk instance to sign in to)"
else
  echo "== Browser (real Clerk sign-in: 424242, then TOTP from Keychain)"
  clean_env LOCAL_PROD_CLERK_TARGET="$STATE/clerk-target.json" node "$LP_DIR/smoke_browser.mjs" "$WEB_DIR" "$STAFF_ORIGIN" "$API_ORIGIN" "$tenant" || failures=$((failures + 1))
fi

echo
if ((failures == 0)); then echo "All smoke checks passed."; else echo "$failures smoke check(s) failed."; exit 1; fi
