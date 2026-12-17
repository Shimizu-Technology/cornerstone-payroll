"""Live acceptance tests for the local mirror (M1.3), against a running home.

    LOCAL_PROD_HOME=~/.cplp/<id> python3 -I ops/local-prod/test/acceptance.py PHASE OUT_DIR

Phases:
  guards        both demo-shape triggers read back (owner), then every valid and
                invalid shape, inserted and updated, as the owner and as payroll_app
  isolation     positive-control isolation probes: Catering's own client and
                Kitchen's read their known records through the API, Kitchen is
                refused Catering's, payroll_app SQL counts them in each context,
                and Kitchen's employee is refused Catering's workspace
  capture       a reminder, two invitations and an attachment through the real
                senders, then mail/events.jsonl, the capture files and the bytes
  wrong-target  the guard installer against five wrong targets; the statement log
                and database checksums show no DDL and no data change
  reset         (audit runs) change what an audit can, audit.sh reset, then prove
                all of it is gone and the normalized fixture digest matches

Every Rails probe goes through test/acceptance/rails.sh (cluster identity
first); API calls use stub session tokens (stub_session.py, Clerk stub mode
only). Evidence goes to OUT_DIR, never a secret: tokens stay in mode-600
files there. Exit 0 only if every check passed.
"""

import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

LP = Path(__file__).resolve().parent.parent
REPO = LP.parent.parent
sys.path.insert(0, str(LP))
import stub_session  # noqa: E402

ROOT = "cornerstone.localhost"
PORT = 8443
STAFF = f"https://payroll.{ROOT}:{PORT}"
API = f"https://api.{ROOT}:{PORT}/api/v1"
EMPLOYEE_API = f"https://employee-api.{ROOT}:{PORT}/api/v1"
KITCHEN_TENANT = f"https://harborfinch.{ROOT}:{PORT}"
CPLP = Path.home().resolve() / ".cplp"
HARNESS = "lp-acceptance"
STUBS_SWITCH = "employee_portal.features.stubs"
STUBS_REASON = "Local mirror isolation probe (ops/local-prod acceptance.py): Kitchen pay stubs on for the statement probe."


class Phase:
    def __init__(self, state, out):
        self.state, self.out = Path(state), Path(out)
        self.out.mkdir(parents=True, exist_ok=True)
        os.chmod(self.out, 0o700)
        self.results = []

    # -- reporting -------------------------------------------------------------

    def check(self, name, ok, detail=""):
        self.results.append({"name": name, "passed": bool(ok), "detail": str(detail)[:400]})
        print(f"{'PASS' if ok else 'FAIL'}  {name}{f'  ({detail})' if detail and not ok else ''}", flush=True)
        return bool(ok)

    def save(self, name, data):
        path = self.out / name
        path.write_text(json.dumps(data, indent=2, default=str) + "\n", encoding="utf-8")
        os.chmod(path, 0o600)

    # -- helpers ---------------------------------------------------------------

    def env(self, **extra):
        keep = {name: os.environ[name] for name in ("HOME", "USER", "PATH", "LANG", "TMPDIR", "RBENV_VERSION", "DEV_LIFECYCLE_SESSION",
                                                     "DEV_LIFECYCLE_OWNER", "LOCAL_PROD_AUDIT_RUN", "LOCAL_PROD_CLERK_MODE") if name in os.environ}
        keep["LOCAL_PROD_HOME"] = str(self.state)
        keep.update(extra)
        return {name: value for name, value in keep.items() if value is not None}

    def rails(self, profile, probe, *args, marker):
        run = subprocess.run([str(LP / "test/acceptance/rails.sh"), profile, str(LP / "test/acceptance" / probe), *map(str, args)],
                             env=self.env(), capture_output=True, text=True, timeout=900)
        (self.out / f"{probe}.{profile}.log").write_text(run.stdout + run.stderr, encoding="utf-8")
        line = next((line for line in run.stdout.splitlines() if line.startswith(marker + " ")), None)
        if run.returncode != 0 or line is None:
            raise RuntimeError(f"{probe} as {profile} failed (exit {run.returncode}); see {self.out}/{probe}.{profile}.log")
        return line[len(marker) + 1:]

    def known_ids(self):
        ids = json.loads(self.rails("maint", "known_ids.rb", marker="KNOWN_IDS"))
        self.save("known_ids.json", ids)
        return ids

    def api(self, identity, azp, method, url, company=None, link=None, body=None, bearer=None):
        bearer = bearer or stub_session.token(str(self.state), identity, azp)
        return stub_session.call(str(self.state), bearer, method, url, company=company, link=link, body=body, origin=azp)

    def staff(self, identity, method, path, **kwargs):
        return self.api(identity, STAFF, method, f"{API}{path}", **kwargs)

    def employee(self, identity, method, path, **kwargs):
        return self.api(identity, KITCHEN_TENANT, method, f"{EMPLOYEE_API}{path}", **kwargs)

    def download(self, identity, path, company, target):
        bearer = stub_session.token(str(self.state), identity, STAFF)
        request = urllib.request.Request(f"{API}{path}", headers={"Authorization": f"Bearer {bearer}", "X-Company-Id": str(company),
                                                                   "Origin": STAFF})
        # Through stub_session's one way out: https to the mirror, no redirects.
        with stub_session.open_url(str(self.state), request) as response:
            Path(target).write_bytes(response.read())
            return response.status

    def kiosk(self, method, path, device_token=None, body=None):
        headers = {"Accept": "application/json", "Content-Type": "application/json", "Origin": KITCHEN_TENANT}
        if device_token:
            headers["X-Kiosk-Device-Token"] = device_token
        data = json.dumps(body or {}).encode() if method != "GET" else None
        request = urllib.request.Request(f"{EMPLOYEE_API}/kiosk{path}", data=data, method=method, headers=headers)
        try:
            with stub_session.open_url(str(self.state), request) as response:
                return response.status, json.loads(response.read() or b"null")
        except urllib.error.HTTPError as error:
            return error.code, None

    def secret_file(self, name, value):
        path = self.out / name
        path.write_text(value, encoding="utf-8")
        os.chmod(path, 0o600)
        return path

    def psql_super(self, sql, database="postgres", socket=None, port=55432):
        socket = socket or self.state / "pg/run"
        run = subprocess.run(["/opt/homebrew/opt/postgresql@16/bin/psql", "-X", "-q", "-tA", "-v", "ON_ERROR_STOP=1", "-h", str(socket),
                              "-p", str(port), "-U", "postgres", "-d", database, "-f", "-"], input=sql, capture_output=True, text=True,
                             env={"HOME": os.environ["HOME"], "PATH": os.environ["PATH"], "PGAPPNAME": HARNESS}, timeout=600)
        if run.returncode != 0:
            raise RuntimeError(f"psql ({database}): {run.stderr.strip()[:300]}")
        return run.stdout

    def events(self):
        path = self.state / "mail/events.jsonl"
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()] if path.exists() else []

    def finish(self, phase):
        self.save(f"{phase}-results.json", self.results)
        failed = [result for result in self.results if not result["passed"]]
        print(f"\n{phase}: {len(self.results) - len(failed)} passed, {len(failed)} failed")
        return not failed


# -- guards ----------------------------------------------------------------------

def phase_guards(p):
    readback = subprocess.run([str(LP / "maint.sh"), "local_prod:synthetic:guards"], env=p.env(), capture_output=True, text=True, timeout=600)
    lines = [line for line in readback.stdout.splitlines() if line.startswith(("PASS", "FAIL"))]
    (p.out / "guards-readback.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    p.check(f"guard readback as the owner: {len(lines)} checks (table, INSERT and UPDATE, BEFORE, row, enabled, function, body hash, grants)",
            readback.returncode == 0 and lines and all(line.startswith("PASS") for line in lines), readback.stderr[-300:])
    for profile, role in (("maint", "cornerstone_owner"), ("staff", "payroll_app")):
        run = subprocess.run([str(LP / "test/acceptance/rails.sh"), profile, str(LP / "test/acceptance/guards_self_test.rb")],
                             env=p.env(), capture_output=True, text=True, timeout=900)
        (p.out / f"guards-self-test-{profile}.txt").write_text(run.stdout + run.stderr, encoding="utf-8")
        cases = [line for line in run.stdout.splitlines() if line.startswith(("PASS", "FAIL"))]
        role_line = next((line for line in run.stdout.splitlines() if line.startswith("role=")), "")
        p.check(f"self-test as {role}: {len(cases)} insert and update cases, every invalid shape refused and both valid shapes accepted",
                run.returncode == 0 and role_line.startswith(f"role={role} ") and len(cases) >= 27 and all(c.startswith("PASS") for c in cases),
                role_line or run.stderr[-300:])


# -- isolation -------------------------------------------------------------------

def phase_isolation(p):
    ids = p.known_ids()
    kitchen, catering = ids["harbor-finch-kitchen"], ids["harbor-finch-catering"]
    evidence = {"ids": {"kitchen": kitchen, "catering": catering}, "api": [], "employee": []}

    def probe(identity, company, records, expect, label):
        rows = []
        for name, path, check_body in (
            ("employee", f"/client/employees/{records['employee_id']}", lambda b: (b.get("data") or {}).get("id") == records["employee_id"]),
            ("pay period", f"/client/pay_periods/{records['pay_period_id']}", lambda b: (b.get("pay_period") or {}).get("id") == records["pay_period_id"]),
            ("document", f"/client/documents/{records['document_id']}/download", lambda b: "Isolation probe document" in b.get("raw", "")),
            ("timekeeping punches", f"/client/timekeeping_reviews/shifts/{records['shift_id']}",
             lambda b: str((b.get("shift") or {}).get("id")) == str(records["shift_id"]) and
             all(str(pid) in json.dumps(b) for pid in records["punch_ids"])),
        ):
            status, body = p.staff(identity, "GET", path, company=company)
            body = body if isinstance(body, dict) else {"raw": body if isinstance(body, str) else ""}
            ok = status == 200 and check_body(body) if expect == "read" else status in (403, 404)
            rows.append({"probe": label, "record": name, "status": status, "ok": ok})
            p.check(f"{label}: {name} {'read with its known id' if expect == 'read' else 'refused'} (HTTP {status})", ok)
        evidence["api"].extend(rows)

    granted = p.rails("maint", "grant_viewer.rb", "grant", marker="GRANT")
    try:
        probe("qa-client-viewer", catering["company_id"], catering, "read", "Catering's own client (qa-client-viewer, granted Catering as manager for the test)")
    finally:
        restored = json.loads(p.rails("maint", "grant_viewer.rb", "revoke", granted, marker="GRANT"))
        p.check("the probe's Catering grant, approval and manager access are undone", restored.get("restored")
                and (restored.get("grant_present") is False or not json.loads(granted)["grant_created"])
                and restored.get("access_level") == json.loads(granted)["prior_access_level"], restored)
    probe("qa-client-manager", kitchen["company_id"], kitchen, "read", "Kitchen's client (qa-client-manager)")
    probe("qa-client-manager", catering["company_id"], catering, "refuse", "qa-client-manager asking for Catering's workspace")
    probe("qa-client-manager", kitchen["company_id"], catering, "refuse", "qa-client-manager asking for Catering's ids in Kitchen's workspace")

    sql = json.loads(p.rails("staff", "isolation_sql.rb", json.dumps(ids), marker="ISOLATION_SQL"))
    evidence["sql"] = sql
    p.check("SQL runs as payroll_app without BYPASSRLS, guard raise", sql["role"] == "payroll_app" and sql["bypassrls"] is False
            and sql["guard_mode"] == "raise", sql)
    for context, want_positive in (("catering_in_catering", True), ("kitchen_in_kitchen", True), ("catering_in_kitchen", False),
                                   ("kitchen_in_catering", False)):
        counts = sql[context]
        ok = all(count > 0 for count in counts.values()) if want_positive else all(count == 0 for count in counts.values())
        p.check(f"payroll_app SQL, {context.replace('_in_', ' rows in ')}'s context: "
                f"{'every known row visible' if want_positive else 'no row visible'} {counts}", ok)

    # Employee app: Kitchen's worker sees its own shift; Catering's is refused.
    status, context = p.employee("qa-employee-kitchen", "GET", "/employee/context", link=kitchen["link_id"])
    terms = (context or {}).get("terms") or {}
    if terms.get("accepted") is False:
        accepted, _ = p.employee("qa-employee-kitchen", "POST", "/employee/terms_acceptance", link=kitchen["link_id"],
                                 body={"terms_version": terms["version"]})
        p.check("qa-employee-kitchen agrees to the draft Employee App Terms", accepted == 200, accepted)
    status, clock = p.employee("qa-employee-kitchen", "GET", "/employee/clock", link=kitchen["link_id"])
    shifts = [str(shift.get("id")) for shift in (clock or {}).get("recent_shifts") or []]
    p.check(f"qa-employee-kitchen reads its own Kitchen shift (HTTP {status})", status == 200 and str(kitchen["shift_id"]) in shifts, shifts)
    p.check("qa-employee-kitchen's shifts never include Catering's", str(catering["shift_id"]) not in shifts, shifts)
    status, _ = p.employee("qa-employee-kitchen", "GET", "/employee/clock", link=catering["link_id"])
    evidence["employee"].append({"probe": "Catering's workspace (its link)", "status": status})
    p.check(f"qa-employee-kitchen is refused Catering's workspace (its link) (HTTP {status})", status in (401, 403, 404))

    # Statements: an id is the posted stub's employee document id. Kitchen's pay
    # stubs go on through the staff API (the switch page's call), so its own
    # stub reading 200 shows a 404 on Catering's is a refusal, not a switch
    # that is off or an id of the wrong kind.
    # Changed only if it reads as off, and put back afterwards, so the probe runs
    # again. A switch that doesn't read cleanly is left alone and the probe skipped.
    stubs_were_on = stubs_switch(p, kitchen)
    if p.check(f"Kitchen's pay stubs switch reads as on or off before the statement probe ({stubs_were_on})",
               isinstance(stubs_were_on, bool)):
        try:
            if not stubs_were_on:
                saved, answer = p.staff("qa-admin", "PATCH", "/admin/employee_app_switch", company=kitchen["company_id"],
                                        body={"changes": {STUBS_SWITCH: True}, "reason": STUBS_REASON})
                p.check(f"Kitchen's pay stubs turn on through the staff API for the statement probe (HTTP {saved})", saved == 200, answer)
            statement_probe(p, kitchen, catering, evidence)
        finally:
            # The enabling PATCH may have been applied even if its answer was lost.
            if not stubs_were_on and stubs_switch(p, kitchen) is not False:
                p.staff("qa-admin", "PATCH", "/admin/employee_app_switch", company=kitchen["company_id"],
                        body={"changes": {STUBS_SWITCH: False}, "reason": STUBS_REASON})
            if not stubs_were_on:
                p.check("Kitchen's pay stubs are off again after the probe", stubs_switch(p, kitchen) is False)
    p.save("isolation-evidence.json", evidence)


def stubs_switch(p, kitchen):
    """Kitchen's pay stubs switch: True or False from a 200, otherwise None
    (an error status, a timeout or an answer of another shape)."""
    try:
        status, switch = p.staff("qa-admin", "GET", "/admin/employee_app_switch", company=kitchen["company_id"])
        value = stub_session.switches(switch).get(STUBS_SWITCH) if status == 200 else None
    except (OSError, AttributeError, KeyError, TypeError):
        return None
    return value if isinstance(value, bool) else None


def statement_probe(p, kitchen, catering, evidence):
    status, own = p.employee("qa-employee-kitchen", "GET", f"/employee/statements/{kitchen['statement_id']}", link=kitchen["link_id"])
    evidence["employee"].append({"probe": "its own statement", "statement_id": kitchen["statement_id"], "status": status})
    p.check(f"positive control: qa-employee-kitchen reads its own statement {kitchen['statement_id']} (HTTP {status})",
            status == 200 and isinstance(own, dict), own if status != 200 else "")
    status, _ = p.employee("qa-employee-kitchen", "GET", f"/employee/statements/{catering['statement_id']}", link=kitchen["link_id"])
    evidence["employee"].append({"probe": "Catering's statement", "statement_id": catering["statement_id"], "status": status})
    p.check(f"qa-employee-kitchen is refused Catering's statement {catering['statement_id']} (HTTP {status})", status == 404)


# -- capture ---------------------------------------------------------------------

def pdf_text(path):
    run = subprocess.run(["bundle", "exec", "ruby", "-rpdf-reader", "-e", 'puts PDF::Reader.new(ARGV[0]).pages.map(&:text).join("\\n")', str(path)],
                         cwd=REPO / "api", capture_output=True, text=True, check=True, timeout=300)
    # The register stamps when it was generated; nothing else may differ.
    return "\n".join(line for line in run.stdout.splitlines() if "Generated At" not in line)


def phase_capture(p):
    ids = p.known_ids()
    capture = ids["capture"]
    fixtures = json.loads((LP / "fixtures.json").read_text(encoding="utf-8"))
    reminder = fixtures["capture"]["reminder"]
    before = len(p.events())

    sent = json.loads(p.rails("worker", "send_reminder.rb", capture["reminder_config_id"], capture["reminder_pay_period_id"], marker="REMINDER"))
    invite_ok, invite = p.staff("qa-admin", "POST", f"/admin/employees/{capture['invitee_employee_id']}/employee_app/invite",
                                company=capture["company_id"], body={"delivery": "email"})
    refused_status, refused = p.staff("qa-admin", "POST", f"/admin/employees/{capture['unapproved_employee_id']}/employee_app/invite",
                                      company=capture["company_id"], body={"delivery": "email"})
    register = p.out / "payroll-register.pdf"
    independent = p.out / "payroll-register-independent.pdf"
    p.download("qa-admin", f"/admin/reports/payroll_register_pdf?pay_period_id={capture['register_pay_period_id']}", capture["company_id"], register)
    attached = json.loads(p.rails("worker", "attachment_mail.rb", register, reminder["approved"], marker="ATTACHMENT_MAIL"))
    time.sleep(1)
    p.download("qa-admin", f"/admin/reports/payroll_register_pdf?pay_period_id={capture['register_pay_period_id']}", capture["company_id"], independent)

    new = p.events()[before:]
    p.save("capture-events.json", new)
    p.save("capture-answers.json", {"reminder_log": sent, "invite": [invite_ok, invite], "refused_invite": [refused_status, refused],
                                    "attachment": attached})
    by_message = {}
    for event in new:
        by_message.setdefault(event["message_id"], []).append(event)

    def message_for(channel, recipient):
        return next((events for events in by_message.values() if any(e.get("channel") == channel and recipient in
                     (e.get("upstream_recipients") or [e.get("recipient")]) for e in events)), [])

    # The reminder: one message, both configured recipients upstream, one captured, one suppressed.
    events = message_for("payroll_reminder", reminder["unapproved"])
    upstream = next((e for e in events if e["event"] == "message"), {})
    outcomes = {e["recipient"]: e for e in events if e["event"] == "recipient"}
    p.check("reminder: one message_id carries the configured recipients before DemoOutbound filtered them",
            sorted(upstream.get("upstream_recipients") or []) == sorted([reminder["approved"], reminder["unapproved"]]), upstream)
    p.check("reminder: the unapproved recipient is suppressed (not_on_demo_list), under the same message_id",
            outcomes.get(reminder["unapproved"], {}).get("outcome") == "suppressed", outcomes.get(reminder["unapproved"]))
    captured = outcomes.get(reminder["approved"], {})
    capture_file = p.state / "mail" / f"{captured.get('capture_id')}.json"
    p.check("reminder: the approved recipient is captured; its capture file names the same message_id",
            captured.get("outcome") == "captured" and capture_file.exists() and
            json.loads(capture_file.read_text())["message_id"] == captured.get("message_id"), captured)

    # Invitations: Employee 07 (approved, unlinked) captured; Employee 03 refused.
    invitee = fixtures["timekeeping"]["unlinked_invitee"]["email"]
    events = message_for("employee_link_invite", invitee)
    outcome = next((e for e in events if e["event"] == "recipient"), {})
    p.check(f"invitation to the unlinked Employee 07: HTTP {invite_ok}, captured (email status captured, never sent)",
            invite_ok == 200 and outcome.get("outcome") == "captured" and json.dumps(invite).find('"captured"') >= 0, invite)
    unapproved = fixtures["capture"]["unapproved_employee"]["email"]
    refusal = next((e for e in new if e.get("outcome") == "refused" and e.get("recipient") == unapproved), {})
    p.check(f"invitation to Employee 03 (address not on the list): refused to the caller (HTTP {refused_status}) "
            "and logged as refused, not suppressed or skipped",
            refused_status in (403, 422) and refusal.get("reason") in ("demo_approval_required", "demo_recipient_refused"), refusal or refused)
    p.check("no capture file exists for the refused invitation", not any(
        unapproved in json.dumps(json.loads(path.read_text())) for path in (p.state / "mail").glob("local-*.json")))

    # The attachment: stored bytes, their SHA-256, and an independent PDF's text layer.
    message = json.loads((p.state / "mail" / f"{attached['id']}.json").read_text())
    stored = message["attachments"][0]
    stored_bytes = (p.state / "mail" / stored["path"]).read_bytes()
    sent_sha = hashlib.sha256(register.read_bytes()).hexdigest()
    p.check("attachment: stored under mail/attachments/<message_id>/ with the SHA-256 of the bytes sent",
            stored["path"].startswith(f"attachments/{attached['message_id']}/") and stored["sha256"] == sent_sha ==
            hashlib.sha256(stored_bytes).hexdigest() and stored["bytes"] == len(stored_bytes), stored)
    independent_sha = hashlib.sha256(independent.read_bytes()).hexdigest()
    p.check("attachment: an independently generated register differs in bytes (its timestamp) but has the same text-layer fingerprint",
            independent_sha != sent_sha and hashlib.sha256(pdf_text(p.state / "mail" / stored["path"]).encode()).hexdigest() ==
            hashlib.sha256(pdf_text(independent).encode()).hexdigest())
    pairs = [(e["message_id"], e.get("recipient"), e.get("outcome")) for e in new if e["event"] == "recipient"]
    p.check("one decision per recipient per message (no recipient logged twice in a message)", len(pairs) == len(set(pairs)), pairs)
    p.check("every new event has a message_id, a known outcome and, for captures, a capture file",
            new and all(e.get("message_id", "").startswith("msg-") for e in new) and
            all(e.get("outcome") in ("captured", "suppressed", "skipped", "refused") for e in new if e["event"] == "recipient") and
            all((p.state / "mail" / f"{e['capture_id']}.json").exists() for e in new if e.get("outcome") == "captured"))


# -- wrong target ----------------------------------------------------------------

CHECKSUM_SQL = r"""
SELECT format('SELECT %L, md5(coalesce(string_agg(t::text, %L ORDER BY t::text), %L)) FROM %I.%I t', schemaname || '.' || tablename, '|', '', schemaname, tablename)
FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND tablename !~ '^solid_(queue|cache|cable)_' ORDER BY 1
\gexec
SELECT 'catalog', md5(string_agg(x, '|' ORDER BY x)) FROM (
  SELECT 'trigger ' || tgname || ' ' || tgrelid::regclass::text || ' ' || tgenabled::text || ' ' || tgfoid::regprocedure::text AS x
    FROM pg_trigger WHERE NOT tgisinternal
  UNION ALL SELECT 'function ' || p.oid::regprocedure::text || ' ' || md5(p.prosrc) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
  UNION ALL SELECT 'relation ' || c.oid::regclass::text || ' ' || c.relkind::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND n.nspname !~ '^pg_temp'
  UNION ALL SELECT 'schema ' || nspname FROM pg_namespace) catalog;
"""


def checksum(p, database, socket=None, port=55432):
    return hashlib.sha256(p.psql_super(CHECKSUM_SQL, database, socket, port).encode()).hexdigest()


# The mirror's own running services (Puma, Solid Queue) keep polling and
# heartbeating while a case runs; the installer connects as psql and Rails.
SERVICE_APPS = re.compile(r"puma|bin/jobs|solid-queue")
WRITES = re.compile(r"\b(create|alter|drop|insert|update|delete|grant|revoke|truncate|comment|copy|vacuum|reindex|cluster)\b", re.I)
LOG_LINE = re.compile(r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}")


def statements_since(log, offset):
    """Whole statements the server logged after offset, from anything but this
    harness: [{app, db, user, statement}], continuation lines included."""
    text = Path(log).read_bytes()[offset:].decode(errors="replace")
    found = []
    for line in text.splitlines():
        if LOG_LINE.match(line):
            match = re.search(r"app=(.*?) db=(\S*) user=(\S*) LOG:\s+statement: (.*)$", line)
            found.append({"app": match.group(1), "db": match.group(2), "user": match.group(3), "statement": match.group(4)} if match else None)
        elif found and found[-1] is not None:
            found[-1]["statement"] += "\n" + line
    return [entry for entry in found if entry and entry["app"] != HARNESS]


def installer_writes(statements):
    """The installer's statements (not the running services') that could change anything."""
    return [s for s in statements if not SERVICE_APPS.search(s["app"]) and WRITES.search(s["statement"])]


def run_installer(p, home, *overrides, env_extra=None):
    script = "source " + str(LP / "up.sh") + "; set +e; " + "; ".join(overrides) + ("; " if overrides else "") + \
             "install_guards; echo INSTALL_STATUS=$?"
    env = p.env(LOCAL_PROD_HOME=str(home), **(env_extra or {}))
    run = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=900)
    return run.stdout + run.stderr


def phase_wrong_target(p):
    log = p.state / "logs/postgres.log"
    p.psql_super("ALTER SYSTEM SET log_statement = 'all';\nALTER SYSTEM SET log_line_prefix = '%m [%p] app=%a db=%d user=%u ';\nSELECT pg_reload_conf();")
    decoy_home, decoy_db = None, "cornerstone_decoy"
    evidence = []
    try:
        # A decoy database on 55432, owned by the mirror's owner, with rows the
        # checksum must see change on UPDATE and on INSERT.
        p.psql_super(f"DROP DATABASE IF EXISTS {decoy_db};\nCREATE DATABASE {decoy_db} OWNER cornerstone_owner;")
        p.psql_super("CREATE TABLE decoy_rows (id integer PRIMARY KEY, note text);\nINSERT INTO decoy_rows VALUES (1, 'one'), (2, 'two');\n"
                     "ALTER TABLE decoy_rows OWNER TO cornerstone_owner;", decoy_db)
        base = checksum(p, decoy_db)
        updated = hashlib.sha256(p.psql_super("BEGIN;\nUPDATE decoy_rows SET note = 'changed' WHERE id = 1;\n" + CHECKSUM_SQL + "ROLLBACK;",
                                              decoy_db).encode()).hexdigest()
        inserted = hashlib.sha256(p.psql_super("BEGIN;\nINSERT INTO decoy_rows VALUES (3, 'three');\n" + CHECKSUM_SQL + "ROLLBACK;",
                                               decoy_db).encode()).hexdigest()
        p.check("the database checksum changes on an UPDATE and on an INSERT (and not otherwise)",
                updated != base and inserted != base and checksum(p, decoy_db) == base)

        # A second local cluster on another port, in its own marked home.
        decoy_home = CPLP / secrets.token_hex(4)
        data = decoy_home / "pg/data"
        (decoy_home / "pg/run").mkdir(parents=True)
        (decoy_home / ".cornerstone-local-prod").write_text("decoy cluster for acceptance.py wrong-target\n")
        # macOS's postmaster needs a valid locale in its environment.
        pg_env = {"HOME": os.environ["HOME"], "PATH": os.environ["PATH"], "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"}
        subprocess.run(["/opt/homebrew/opt/postgresql@16/bin/initdb", "-D", str(data), "-U", "postgres", "--auth-local=trust", "-E", "UTF8",
                        "--locale=C"], capture_output=True, check=True, env=pg_env)
        with open(data / "postgresql.conf", "a", encoding="utf-8") as conf:
            conf.write(f"listen_addresses = ''\nport = 55433\nunix_socket_directories = '{decoy_home}/pg/run'\nlog_statement = 'all'\n"
                       "log_line_prefix = '%m [%p] app=%a db=%d user=%u '\n")
        subprocess.run(["/opt/homebrew/opt/postgresql@16/bin/pg_ctl", "-D", str(data), "-l", str(decoy_home / "postgres.log"), "-w", "start"],
                       capture_output=True, check=True, env=pg_env)
        p.psql_super("CREATE TABLE decoy_rows (id integer PRIMARY KEY, note text);\nINSERT INTO decoy_rows VALUES (1, 'one');",
                     "postgres", decoy_home / "pg/run", 55433)

        mirror_before = checksum(p, "cornerstone_payroll")
        cases = [
            # Not an audit run, so the port check itself is what refuses.
            ("a second local cluster on port 55433", decoy_home, [], {"LOCAL_PROD_AUDIT_RUN": None}, "does not set port = 55432"),
            ("a different database on port 55432", p.state, [f"DB_NAME={decoy_db}"], {}, "127.0.0.1:55432 is not this mirror's"),
            ("a missing marker", p.state, [], {}, "has no .cornerstone-local-prod marker"),
            ("a mismatched run.json", p.state, [], {"LOCAL_PROD_AUDIT_RUN": "20000101T000000Z-00000000"}, "run.json"),
            ("DEPLOYMENT_ENV other than local (maint.env says staging)", p.state, [], {}, "DEPLOYMENT_ENV=staging"),
        ]
        for label, home, overrides, env_extra, expect in cases:
            offsets = {"mirror": log.stat().st_size}
            decoy_log = decoy_home / "postgres.log"
            offsets["decoy"] = decoy_log.stat().st_size
            before = {"mirror": checksum(p, "cornerstone_payroll"), "decoy_db": checksum(p, decoy_db),
                      "decoy_cluster": checksum(p, "postgres", decoy_home / "pg/run", 55433)}
            marker = p.state / ".cornerstone-local-prod"
            tmp_envs = None
            try:
                if label == "a missing marker":
                    marker.rename(p.out / "marker.moved")
                if label.startswith("DEPLOYMENT_ENV"):
                    tmp_envs = Path(subprocess.run(["mktemp", "-d", str(p.state / "env/.wrongtarget.XXXXXX")], capture_output=True,
                                                   text=True, check=True).stdout.strip())
                    text = (p.state / "env/maint.env").read_text().replace("DEPLOYMENT_ENV='local'", "DEPLOYMENT_ENV='staging'")
                    (tmp_envs / "maint.env").write_text(text)
                    os.chmod(tmp_envs / "maint.env", 0o600)
                    overrides = [f"ENVS={tmp_envs}"]
                output = run_installer(p, home, *overrides, env_extra=env_extra)
            finally:
                if (p.out / "marker.moved").exists():
                    (p.out / "marker.moved").rename(marker)
                if tmp_envs:
                    shutil.rmtree(tmp_envs, ignore_errors=True)
            install_log = (p.state / "logs/install_guards.log")
            refused = "INSTALL_STATUS=0" not in output and (expect in output or (install_log.exists() and expect in install_log.read_text()))
            logged = statements_since(log, offsets["mirror"]) + statements_since(decoy_log, offsets["decoy"])
            statements = [s for s in logged if not SERVICE_APPS.search(s["app"])]
            writes = installer_writes(statements)
            after = {"mirror": checksum(p, "cornerstone_payroll"), "decoy_db": checksum(p, decoy_db),
                     "decoy_cluster": checksum(p, "postgres", decoy_home / "pg/run", 55433)}
            evidence.append({"case": label, "refused": refused, "installer_statements": statements,
                             "service_statements": len(logged) - len(statements), "checksums_before": before, "checksums_after": after,
                             "output_tail": output.strip().splitlines()[-3:]})
            p.check(f"{label}: refused before any DDL ({len(statements)} statement(s) logged, all read-only), checksums unchanged",
                    refused and not writes and before == after, writes or output.strip().splitlines()[-2:])
        p.check("the mirror's own database checksum is unchanged across all five", checksum(p, "cornerstone_payroll") == mirror_before)

        # Positive control: the same installer on the right target runs its DDL, and the log shows it.
        offset = log.stat().st_size
        output = run_installer(p, p.state)
        ddl = [s for s in installer_writes(statements_since(log, offset)) if "CREATE TRIGGER" in s["statement"]]
        p.check(f"positive control: the right target installs, and the statement log records its DDL ({len(ddl)} statement(s))",
                "INSTALL_STATUS=0" in output and ddl, output.strip().splitlines()[-2:])
    finally:
        p.save("wrong-target-evidence.json", evidence)
        if decoy_home and (decoy_home / "pg/data/postmaster.pid").exists():
            subprocess.run(["/opt/homebrew/opt/postgresql@16/bin/pg_ctl", "-D", str(decoy_home / "pg/data"), "-m", "fast", "-w", "stop"],
                           capture_output=True)
        if decoy_home and decoy_home.parent == CPLP and (decoy_home / ".cornerstone-local-prod").exists():
            shutil.rmtree(decoy_home)
        p.psql_super(f"DROP DATABASE IF EXISTS {decoy_db};")
        p.psql_super("ALTER SYSTEM RESET log_statement;\nALTER SYSTEM RESET log_line_prefix;\nSELECT pg_reload_conf();")


# -- reset -----------------------------------------------------------------------

def digest(p, name):
    line = p.rails("maint", "fixture_digest.rb", p.out / f"{name}.rows.json", marker="FIXTURE_DIGEST")
    return line.strip()


UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
DIGEST = re.compile(r"[0-9a-f]{32,}")


def storage_files(state):
    """Stored objects by path, with the random UUID segments and content
    digests (a posted stub's key names its PDF's SHA-256, and the PDF its build
    time) bootstrap's uploads get replaced, so two builds compare equal."""
    root = Path(state) / "storage"
    return sorted(DIGEST.sub("<digest>", UUID.sub("<uuid>", str(path.relative_to(root)))) for path in root.rglob("*") if path.is_file())


def mail_subjects(state):
    return sorted(json.loads(path.read_text()).get("subject", "") for path in (Path(state) / "mail").glob("local-*.json"))


def phase_reset(p):
    current = json.loads((CPLP / "current.json").read_text())
    if current.get("home") != str(p.state) or not os.environ.get("LOCAL_PROD_AUDIT_RUN") and not (p.state / "run.json").exists():
        sys.exit("reset runs against the current audit run's home (audit.sh start)")
    ids = p.known_ids()
    kitchen = ids["harbor-finch-kitchen"]
    fixtures = json.loads((LP / "fixtures.json").read_text(encoding="utf-8"))
    reference = digest(p, "reference")
    baseline = {"storage": storage_files(p.state), "mail": mail_subjects(p.state)}
    p.save("reset-baseline.json", {"digest": reference, **baseline})

    # 1-2: payroll data, an Active Storage file and an R2 object.
    edits = json.loads(p.rails("maint", "audit_edits.rb", json.dumps(ids), marker="AUDIT_EDITS"))
    # 3: a reminder... with an attachment, and an invitation.
    register = p.out / "reset-register.pdf"
    p.download("qa-admin", f"/admin/reports/payroll_register_pdf?pay_period_id={ids['capture']['register_pay_period_id']}",
               kitchen["company_id"], register)
    attached = json.loads(p.rails("worker", "attachment_mail.rb", register, fixtures["capture"]["reminder"]["approved"], marker="ATTACHMENT_MAIL"))
    invited, _ = p.staff("qa-admin", "POST", f"/admin/employees/{ids['capture']['invitee_employee_id']}/employee_app/invite",
                         company=kitchen["company_id"], body={"delivery": "email"})
    # 4: done in audit_edits.rb (qa-manager's name, an added address).
    # 5: a session left open (an hour-long stub token).
    session = stub_session.token(str(p.state), "qa-admin", STAFF, ttl=3600)
    p.secret_file("reset-session.token", session)
    session_before, _ = p.api("qa-admin", STAFF, "GET", f"{API}/admin/companies", bearer=session)
    # 6: a paired kiosk.
    _, workspace = p.staff("qa-admin", "GET", "/admin/timekeeping_kiosks", company=kitchen["company_id"])
    site = next((s for s in (workspace or {}).get("sites", []) if s.get("code") == fixtures["timekeeping"]["site"]["code"]), {})
    created_status, created = p.staff("qa-admin", "POST", "/admin/timekeeping_kiosks", company=kitchen["company_id"],
                                      body={"site_id": site.get("id"), "name": "Reset test kiosk"})
    paired_status, paired = p.kiosk("POST", "/pair", body={"pairing_code": (created or {}).get("pairing_code")})
    device = (paired or {}).get("device_token") or ""
    p.secret_file("reset-kiosk.token", device)
    kiosk_before, _ = p.kiosk("GET", "/status", device_token=device)
    changed = digest(p, "changed")
    p.check("before reset: every audit change took (edits, uploads, mail with an attachment, invitation, open session, paired kiosk)",
            edits.get("ok") and attached.get("local_captured") and invited == 200 and session_before == 200 and created_status == 201
            and paired_status == 201 and kiosk_before == 200 and changed != reference,
            {"edits": edits, "invite": invited, "session": session_before, "kiosk": [created_status, paired_status, kiosk_before]})
    p.save("reset-changes.json", {"edits": edits, "attachment": attached, "invite": invited, "session_status": session_before,
                                  "kiosk": {"created": created_status, "paired": paired_status, "status": kiosk_before},
                                  "digest_after_changes": changed, "storage": storage_files(p.state), "mail": mail_subjects(p.state)})

    old_home = p.state
    # main() requires a stub-mode home, and audit.sh resets in the run's own mode.
    reset_env = {k: v for k, v in p.env().items() if k not in ("LOCAL_PROD_HOME", "LOCAL_PROD_AUDIT_RUN")} | {"LOCAL_PROD_CLERK_MODE": "stub"}
    run = subprocess.run([str(LP / "audit.sh"), "reset"], env=reset_env,
                         capture_output=True, text=True, timeout=3600)
    (p.out / "audit-reset.log").write_text(run.stdout + run.stderr, encoding="utf-8")
    if not p.check("audit.sh reset finishes", run.returncode == 0, run.stderr[-300:]):
        return
    current = json.loads((CPLP / "current.json").read_text())
    new_home = Path(current["home"])
    p.check(f"the original home {old_home} no longer exists", not old_home.exists())
    p.check("the new home is a different ~/.cplp home at the same SHA", new_home != old_home and new_home.parent == CPLP and
            json.loads((new_home / "run.json").read_text())["sha"] == current["sha"])

    q = Phase(new_home, p.out)
    q.results = p.results
    os.environ["LOCAL_PROD_AUDIT_RUN"] = current["run_id"]
    audit_files = [name for name in storage_files(new_home) if name not in baseline["storage"]]
    p.check(f"storage/ (Active Storage and the local R2 path) holds only bootstrap objects ({len(storage_files(new_home))} files)",
            not audit_files and not any(edits["storage_key"] in name or edits["r2_key"] in name for name in storage_files(new_home)), audit_files)
    leftovers = [s for s in mail_subjects(new_home) if s not in baseline["mail"]]
    p.check(f"mail/ holds only bootstrap captures ({len(mail_subjects(new_home))}), none of this session's",
            not leftovers and not (new_home / "mail/attachments").exists() and not any(
                attached["message_id"] in line for line in (new_home / "mail/events.jsonl").read_text().splitlines()
            ) if (new_home / "mail/events.jsonl").exists() else not leftovers, leftovers)
    session_after, _ = q.api("qa-admin", STAFF, "GET", f"{API}/admin/companies", bearer=session)
    p.check(f"the old session token, still unexpired, is rejected (HTTP {session_after})", session_after == 401)
    kiosk_after, _ = q.kiosk("GET", "/status", device_token=device)
    p.check(f"the old kiosk device token is rejected (HTTP {kiosk_after})", kiosk_after in (401, 403))
    clerk = json.loads((new_home / "clerk-stub.json").read_text())
    p.check("Clerk (stub mode): the new home's stub recorded zero Clerk requests (real-mode reconciliation is M1.2's)",
            clerk.get("mode") == "stub" and clerk.get("clerk_requests") == [])
    after = digest(q, "after-reset")
    p.check(f"the normalized fixture digest equals the reference ({after[:16]}…)", after == reference,
            diff_tables(p.out / "reference.rows.json", p.out / "after-reset.rows.json"))
    p.save("reset-evidence.json", {"old_home": str(old_home), "new_home": str(new_home), "reference": reference, "changed": changed,
                                   "after_reset": after, "storage": storage_files(new_home), "mail": mail_subjects(new_home),
                                   "session_after": session_after, "kiosk_after": kiosk_after})


def diff_tables(left, right):
    a, b = json.loads(Path(left).read_text()), json.loads(Path(right).read_text())
    return {table: {"only_reference": sorted(set(a.get(table, [])) - set(b.get(table, [])))[:3],
                    "only_after": sorted(set(b.get(table, [])) - set(a.get(table, [])))[:3]}
            for table in sorted(set(a) | set(b)) if a.get(table) != b.get(table)}


def verify_identity(p):
    run = subprocess.run(["bash", "-c", f'source "{LP}/lib.sh"; refuse_inherited_routing; verify_cluster_stage2'], env=p.env(),
                         capture_output=True, text=True, timeout=300)
    if not p.check(f"cluster identity (stage 1 and stage 2) for {p.state}, before any change", run.returncode == 0,
                   (run.stdout + run.stderr).strip()[-300:]):
        raise RuntimeError("cluster identity refused; nothing was changed")


PHASES = {"guards": phase_guards, "isolation": phase_isolation, "capture": phase_capture, "wrong-target": phase_wrong_target,
          "reset": phase_reset}


def main(argv):
    if len(argv) != 2 or argv[0] not in PHASES:
        sys.exit(f"usage: acceptance.py {'|'.join(PHASES)} OUT_DIR")
    home = os.environ.get("LOCAL_PROD_HOME", "")
    state = Path(home).resolve() if home else None
    if not state or state.parent != CPLP or not (state / ".cornerstone-local-prod").exists():
        sys.exit("acceptance.py runs against a marked home under ~/.cplp (LOCAL_PROD_HOME)")
    if (state / "clerk-mode").read_text().strip() != "stub":
        sys.exit("acceptance.py needs a Clerk stub-mode home (its API calls use stub session tokens)")
    phase = Phase(state, argv[1])
    try:
        # Every phase changes something (grants, mail, logging, a reset), so
        # cluster identity, stage 1 and stage 2, comes before any of it.
        verify_identity(phase)
        PHASES[argv[0]](phase)
    except Exception as error:  # noqa: BLE001 -- reported as a failed check, with the phase's evidence kept
        phase.check(f"{argv[0]} ran to the end", False, f"{type(error).__name__}: {error}")
    sys.exit(0 if phase.finish(argv[0]) else 1)


if __name__ == "__main__":
    main(sys.argv[1:])
