"""Tests for clerk_guard.py and clerk_setup.py against a recording fake Clerk.

Nothing here opens a socket: every request goes to FakeClerk, which records it.
Each refusal asserts that no mutating request was made.

  python3 -I ops/local-prod/test/test_clerk_guard.py
"""

import base64
import copy
import json
import os
import socket
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path

LP_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(LP_DIR))
import clerk_guard as guard  # noqa: E402
import clerk_setup  # noqa: E402


def refuse_network(*_args, **_kwargs):
    raise AssertionError("a test tried to open a real connection")


socket.create_connection = refuse_network
socket.socket.connect = refuse_network

PINNED = "ins_pinnedlocal"
HOST = "pinned-local-1.clerk.accounts.dev"
OTHER_HOST = "other-dev-2.clerk.accounts.dev"
SECRET = "sk_test_pinnedsecret"
JWKS = {"keys": [{"kid": "ins_key_1", "kty": "RSA", "alg": "RS256", "n": "pinned-modulus", "e": "AQAB"}]}
FIXTURES = guard.load_identities()
IDENTITIES = FIXTURES["identities"]


def publishable(host):
    return "pk_test_" + base64.b64encode(f"{host}$".encode()).decode().rstrip("=")


def keys(**changes):
    values = {"CLERK_SECRET_KEY": SECRET, "CLERK_PUBLISHABLE_KEY": publishable(HOST),
              "VITE_CLERK_PUBLISHABLE_KEY": publishable(HOST), "CLERK_ISSUER": f"https://{HOST}"}
    values.update(changes)
    return {name: value for name, value in values.items() if value is not None}


def user(user_id, email, external_id=None, **extra):
    data = {"id": user_id, "external_id": external_id, "primary_email_address_id": f"idn_{user_id}",
            "email_addresses": [{"id": f"idn_{user_id}", "email_address": email}], "phone_numbers": [],
            "first_name": extra.pop("first_name", None), "last_name": extra.pop("last_name", None), "totp_enabled": False}
    data.update(extra)
    return data


class FakeClerk:
    """The Backend API and one frontend JWKS, in memory; records every request."""

    def __init__(self, instance_id=PINNED, environment="development", secret=SECRET, frontend_host=HOST,
                 backend_jwks=JWKS, frontend_jwks=JWKS, users=(), invitations=(), sessions=(), extra_total=0):
        self.instance = {"id": instance_id, "environment_type": environment, "allowed_origins": []}
        self.secret, self.frontend_host = secret, frontend_host
        self.backend_jwks, self.frontend_jwks = backend_jwks, frontend_jwks
        self.users = {entry["id"]: copy.deepcopy(entry) for entry in users}
        self.invitations = [dict(entry) for entry in invitations]
        self.sessions = [dict(entry) for entry in sessions]
        self.calls = []
        self.created = 0
        # Clerk claiming more items than its pages return (a short or shifting read).
        self.extra_total = extra_total

    def mutations(self):
        return [call for call in self.calls if call[0] != "GET"]

    def request(self, method, url, headers=None, body=None):
        parts = urllib.parse.urlsplit(url)
        query = dict(urllib.parse.parse_qsl(parts.query))
        self.calls.append((method, parts.netloc + parts.path))
        if parts.netloc == self.frontend_host and parts.path == "/.well-known/jwks.json":
            return 200, self.frontend_jwks
        if parts.netloc != "api.clerk.com":
            return 404, {}
        if (headers or {}).get("Authorization") != f"Bearer {self.secret}":
            return 401, {"errors": [{"code": "authentication_invalid"}]}
        path = parts.path.removeprefix("/v1")
        route = (method, path)
        if route == ("GET", "/instance"):
            return 200, self.instance
        if route == ("PATCH", "/instance"):
            self.instance.update(body)
            return 204, {}
        if route == ("GET", "/jwks"):
            return 200, self.backend_jwks
        if route == ("GET", "/users/count"):
            return 200, {"object": "total_count", "total_count": len(self.users) + self.extra_total}
        if route == ("GET", "/users"):
            offset, limit = int(query.get("offset", 0)), int(query.get("limit", 10))
            return 200, list(self.users.values())[offset:offset + limit]
        if route == ("POST", "/users"):
            self.created += 1
            new = user(f"user_new{self.created}", body["email_address"][0], body.get("external_id"),
                       first_name=body.get("first_name"), last_name=body.get("last_name"))
            self.users[new["id"]] = new
            return 200, new
        if path.startswith("/users/"):
            user_id = path.split("/")[2]
            if user_id not in self.users:
                return 404, {}
            if method == "GET":
                return 200, self.users[user_id]
            if method == "DELETE":
                del self.users[user_id]
                return 200, {"deleted": True}
            if method == "PATCH":
                self.users[user_id].update({key: value for key, value in body.items()})
                return 200, self.users[user_id]
        if route == ("POST", "/email_addresses"):
            entry = {"id": f"idn_extra{len(self.calls)}", "email_address": body["email_address"]}
            self.users[body["user_id"]]["email_addresses"].append(entry)
            return 200, entry
        if method == "DELETE" and path.startswith(("/email_addresses/", "/phone_numbers/")):
            kind, item = path.split("/")[1:3]
            field = "email_addresses" if kind == "email_addresses" else "phone_numbers"
            for entry in self.users.values():
                entry[field] = [address for address in entry[field] if address["id"] != item]
            return 200, {"deleted": True}
        if route == ("GET", "/invitations"):
            pending = [entry for entry in self.invitations if entry["status"] == query.get("status", entry["status"])]
            offset, limit = int(query.get("offset", 0)), int(query.get("limit", 10))
            # As Clerk does: the counted shape only with paginated=true, else a bare array.
            if query.get("paginated") != "true":
                return 200, pending[offset:offset + limit]
            return 200, {"data": pending[offset:offset + limit], "total_count": len(pending) + self.extra_total}
        if method == "POST" and path.startswith("/invitations/") and path.endswith("/revoke"):
            for entry in self.invitations:
                if entry["id"] == path.split("/")[2]:
                    entry["status"] = "revoked"
            return 200, {}
        if route == ("GET", "/sessions"):
            found = [entry for entry in self.sessions if entry["user_id"] == query.get("user_id") and entry["status"] == query.get("status")]
            return 200, found
        if method == "POST" and path.startswith("/sessions/") and path.endswith("/revoke"):
            for entry in self.sessions:
                if entry["id"] == path.split("/")[2]:
                    entry["status"] = "revoked"
            return 200, {}
        return 404, {"unhandled": f"{method} {path}"}


class GuardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.pin = self.dir / "clerk-instance.pin"
        self.pin.write_text(f"# approved\ninstance_id={PINNED}\n")
        self.keys = self.dir / "clerk.env"
        self.write_keys(keys())
        self.inventory = self.dir / "clerk-inventory.json"
        self.output = self.dir / "clerk.json"
        self.saved = guard.INVENTORY_FILE, guard.DEFAULT_KEYS_FILE
        guard.INVENTORY_FILE = self.inventory
        guard.DEFAULT_KEYS_FILE = self.keys

    def tearDown(self):
        guard.INVENTORY_FILE, guard.DEFAULT_KEYS_FILE = self.saved
        self.tmp.cleanup()

    def write_keys(self, values):
        self.keys.write_text("".join(f"{name}='{value}'\n" for name, value in values.items()))

    def connect(self, fake, env=None):
        return guard.connect(self.keys, fake, self.pin, env or {})

    def snapshot(self, fake, env=None):
        self.snap_env, self.snap_record = self.dir / "clerk-target.env", self.dir / "clerk-target.json"
        return guard.snapshot(self.keys, self.snap_env, self.snap_record, fake, self.pin, env or {})

    def run_setup(self, mode, fake, env=None):
        self.snapshot(fake, env)
        clerk_setup.run(mode, self.snap_env, self.snap_record, self.output, ["https://payroll.cornerstone.localhost:8443"], fake, self.pin, env or {})

    def assert_refused(self, fake, pattern, env=None, mode=None):
        with self.assertRaisesRegex(guard.Refused, pattern):
            if mode:
                self.run_setup(mode, fake, env)
            else:
                self.connect(fake, env)
        self.assertEqual(fake.mutations(), [], "a refusal made a mutating request")


class VerifyTest(GuardTest):
    def test_the_pinned_development_instance_verifies(self):
        _, client = self.connect(FakeClerk())
        self.assertEqual(client.target.record()["instance_id"], PINNED)
        self.assertEqual(client.target.frontend_host, HOST)
        self.assertNotIn(SECRET, json.dumps(client.target.record()))

    def test_the_production_instance_is_refused(self):
        self.write_keys(keys(CLERK_SECRET_KEY="sk_live_production"))
        fake = FakeClerk(secret="sk_live_production")
        self.assert_refused(fake, "not a development")
        self.assertEqual(fake.calls, [], "a live key reached Clerk")
        self.write_keys(keys())
        self.assert_refused(FakeClerk(environment="production"), "not a development instance")

    def test_a_consistent_configuration_for_another_development_instance_is_refused(self):
        self.write_keys(keys(CLERK_SECRET_KEY="sk_test_other", CLERK_PUBLISHABLE_KEY=publishable(OTHER_HOST),
                             VITE_CLERK_PUBLISHABLE_KEY=publishable(OTHER_HOST), CLERK_ISSUER=f"https://{OTHER_HOST}"))
        self.assert_refused(FakeClerk(instance_id="ins_otherdev", secret="sk_test_other", frontend_host=OTHER_HOST), "another Clerk instance")

    def test_a_missing_or_unapproved_pin_and_a_differing_credentials_instance_id_are_refused(self):
        fake = FakeClerk()
        self.pin.unlink()
        self.assert_refused(fake, "is missing")
        self.pin.write_text("# operator setup pending\n")
        self.assert_refused(fake, "names no approved instance")
        self.pin.write_text(f"instance_id={PINNED}\n")
        self.write_keys(keys(CLERK_INSTANCE_ID="ins_somewhereelse"))
        self.assert_refused(fake, "CLERK_INSTANCE_ID in the keys file differs")
        self.assertEqual(fake.calls, [])
        # The pin decides; a matching CLERK_INSTANCE_ID is merely ignored.
        self.write_keys(keys(CLERK_INSTANCE_ID=PINNED))
        self.connect(fake)

    def test_mixed_configuration_is_refused(self):
        self.write_keys(keys(VITE_CLERK_PUBLISHABLE_KEY=publishable(OTHER_HOST)))
        self.assert_refused(FakeClerk(), "different frontend API hosts")
        self.write_keys(keys(CLERK_ISSUER=f"https://{OTHER_HOST}"))
        self.assert_refused(FakeClerk(), "CLERK_ISSUER is not")
        self.write_keys(keys())
        other_keys = {"keys": [dict(JWKS["keys"][0], n="another-modulus")]}
        self.assert_refused(FakeClerk(frontend_jwks=other_keys), "JWKS differs")
        self.assert_refused(FakeClerk(frontend_jwks={"keys": []}), "no keys")

    def test_audit_mode_refuses_any_keys_override(self):
        audit = {"LOCAL_PROD_AUDIT_RUN": "20261216T000000Z-abcdef01"}
        for name in ("CLERK_ENV_FILE", "LOCAL_PROD_CLERK_ENV"):
            self.assert_refused(FakeClerk(), f"{name} is refused in audit mode", env={**audit, name: "/tmp/other.env"})
        guard.DEFAULT_KEYS_FILE = self.dir / "elsewhere.env"
        self.assert_refused(FakeClerk(), "audit mode reads Clerk keys only from", env=audit)

    def test_no_mutation_before_the_user_list_is_checked(self):
        fake = FakeClerk()
        _, client = self.connect(fake)
        with self.assertRaisesRegex(guard.Refused, "has not been checked for unknown users"):
            client.call("DELETE", "/users/user_1")
        self.assertEqual(fake.mutations(), [])

    def test_mfa_env_needs_the_pinned_evidence(self):
        evidence = self.dir / "clerk-payroll-local-mfa-2026-12-16.png"
        evidence.write_bytes(b"synthetic screenshot")
        with self.assertRaisesRegex(guard.Refused, "records no MFA evidence"):
            guard.mfa_env(self.pin, self.dir)
        digest = __import__("hashlib").sha256(b"synthetic screenshot").hexdigest()
        self.pin.write_text(f"instance_id={PINNED}\nmfa_evidence={evidence.name}\nmfa_evidence_sha256={'0' * 64}\n")
        with self.assertRaisesRegex(guard.Refused, "does not match"):
            guard.mfa_env(self.pin, self.dir)
        self.pin.write_text(f"instance_id={PINNED}\nmfa_evidence={evidence.name}\nmfa_evidence_sha256={digest}\n")
        self.assertEqual(guard.mfa_env(self.pin, self.dir),
                         {"CLERK_MFA_ATTESTED_INSTANCE_ID": PINNED, "CLERK_MFA_EVIDENCE_REF": f"{evidence} sha256:{digest}"})


def managed_users(fake_inventory):
    """Every identity as a managed user, recorded in the inventory."""
    users = []
    for number, identity in enumerate(IDENTITIES):
        user_id = f"user_m{number}"
        users.append(user(user_id, identity["email"], guard.EXTERNAL_PREFIX + identity["key"],
                          first_name=identity["first_name"], last_name=identity["last_name"]))
        fake_inventory["identities"][identity["key"]] = {"user_id": user_id, "email": identity["email"]}
    return users


class ReconcileTest(GuardTest):
    def inventory_with(self):
        inventory = {"version": 1, "instance_id": PINNED, "identities": {}}
        return inventory, managed_users(inventory)

    def test_an_unknown_user_on_page_two_stops_everything(self):
        inventory, users = self.inventory_with()
        guard.save_inventory(inventory)
        # Page one (100 users) is all mirror users; the unknown one is on page two.
        surplus = [user(f"user_s{index}", "demo.client+clerk_test@example.com") for index in range(100 - len(users))]
        fake = FakeClerk(users=users + surplus + [user("user_real", "someone@shimizu-technology.com")])
        for mode in ("provision", "reconcile"):
            self.assert_refused(fake, "neither managed identities nor mirror-owned", mode=mode)
        self.assertIn(("GET", "api.clerk.com/v1/users"), fake.calls)
        self.assertFalse(self.output.exists())

    def test_a_managed_id_with_a_foreign_external_id_is_unknown(self):
        inventory, users = self.inventory_with()
        guard.save_inventory(inventory)
        users[0]["external_id"] = "someone-else"
        self.assert_refused(FakeClerk(users=users), "neither managed identities", mode="reconcile")

    def test_reconcile_resets_everything_to_the_manifest_with_read_backs(self):
        inventory, users = self.inventory_with()
        missing = IDENTITIES[-1]
        del inventory["identities"][missing["key"]]
        users = [entry for entry in users if entry["external_id"] != guard.EXTERNAL_PREFIX + missing["key"]]
        guard.save_inventory(inventory)
        admin = next(entry for entry in users if entry["external_id"] == "cplp:qa-admin")
        admin["email_addresses"].append({"id": "idn_extra", "email_address": "qa-admin.extra+clerk_test@example.com"})
        admin["phone_numbers"] = [{"id": "idn_phone", "phone_number": "+16715550100"}]
        admin["first_name"] = "Renamed"
        surplus = user("user_surplus", "qa-employee-07+clerk_test@example.com")
        fake = FakeClerk(users=users + [surplus],
                         invitations=[{"id": "inv_1", "status": "pending", "email_address": "qa-employee-07+clerk_test@example.com"}],
                         sessions=[{"id": "sess_1", "user_id": admin["id"], "status": "active"}])
        self.run_setup("reconcile", fake)

        self.assertNotIn("user_surplus", fake.users)
        self.assertEqual(fake.calls.count(("GET", "api.clerk.com/v1/users/user_surplus")), 2, "re-read before and after the delete")
        self.assertEqual([entry["status"] for entry in fake.invitations], ["revoked"])
        self.assertEqual(fake.sessions[0]["status"], "revoked")
        fixed = fake.users[admin["id"]]
        self.assertEqual([address["email_address"] for address in fixed["email_addresses"]], ["qa-admin+clerk_test@example.com"])
        self.assertEqual((fixed["phone_numbers"], fixed["first_name"]), ([], "QA"))
        recorded = json.loads(self.inventory.read_text())["identities"]
        self.assertEqual(set(recorded), {identity["key"] for identity in IDENTITIES})
        created = fake.users[recorded[missing["key"]]["user_id"]]
        self.assertEqual(created["external_id"], guard.EXTERNAL_PREFIX + missing["key"])
        output = json.loads(self.output.read_text())
        self.assertEqual(output["instance_id"], PINNED)
        self.assertEqual(set(output["identities"]), set(recorded))
        self.assertEqual(fake.instance["allowed_origins"], ["https://payroll.cornerstone.localhost:8443"])

    def test_provision_deletes_nothing_and_refuses_while_a_surplus_user_holds_an_identity_address(self):
        staff = next(identity for identity in IDENTITIES if identity["key"] == "payroll-admin")
        # An identity's old user with no inventory entry is surplus (no third "adopt" category).
        fake = FakeClerk(users=[user("user_oldstaff", staff["email"]), user("user_surplus", "demo.viewer+clerk_test@example.com")])
        self.assert_refused(fake, "surplus user holds the address of payroll-admin", mode="provision")
        self.assertEqual(set(fake.users), {"user_oldstaff", "user_surplus"})
        # Without the collision, provision creates the identities and still deletes nothing.
        fake = FakeClerk(users=[user("user_surplus", "demo.viewer+clerk_test@example.com")])
        self.run_setup("provision", fake)
        self.assertIn("user_surplus", fake.users)
        self.assertFalse(any(method == "DELETE" for method, _ in fake.calls))
        self.assertEqual(len(json.loads(self.output.read_text())["identities"]), len(IDENTITIES))

    def test_reconcile_replaces_an_identitys_unmanaged_user(self):
        staff = next(identity for identity in IDENTITIES if identity["key"] == "payroll-admin")
        fake = FakeClerk(users=[user("user_oldstaff", staff["email"])])
        self.run_setup("reconcile", fake)
        self.assertNotIn("user_oldstaff", fake.users)
        self.assertNotEqual(json.loads(self.output.read_text())["staff_user_id"], "user_oldstaff")

    def test_addresses_match_exactly(self):
        # Case differs from the manifest's address: not a fixture address, so unknown.
        self.assert_refused(FakeClerk(users=[user("user_case", "QA-Admin+clerk_test@example.com")]), "neither managed", mode="reconcile")
        self.assert_refused(FakeClerk(users=[user("user_case", "demo.viewer+clerk_test@example.com ")]), "neither managed", mode="reconcile")

    def test_an_incomplete_listing_refuses_before_any_write(self):
        inventory, users = self.inventory_with()
        guard.save_inventory(inventory)
        # Clerk's total says one more user than its pages return (a short page).
        self.assert_refused(FakeClerk(users=users, extra_total=1), "disagrees with Clerk's total", mode="provision")
        # Invitations: a page whose total_count exceeds what was listed.
        fake = FakeClerk(users=users, invitations=[{"id": "inv_1", "status": "pending"}], extra_total=0)
        fake.request_original = fake.request

        def short_invitations(method, url, headers=None, body=None):
            status, data = fake.request_original(method, url, headers, body)
            if "/v1/invitations" in url and method == "GET":
                data = {**data, "total_count": data["total_count"] + 5}
            return status, data
        fake.request = short_invitations
        self.assert_refused(fake, "disagrees with Clerk's total", mode="reconcile")

    def test_a_replaced_identity_that_had_totp_refuses_until_forgotten(self):
        inventory, users = self.inventory_with()
        inventory["totp_required"] = {"qa-admin": "2026-12-16T00:00:00Z"}
        guard.save_inventory(inventory)
        # qa-admin's user is gone; provision recreates it without TOTP.
        users = [entry for entry in users if entry["external_id"] != "cplp:qa-admin"]
        for mode in ("provision", "reconcile"):
            with self.assertRaisesRegex(guard.Refused, "qa-admin had TOTP and no longer has it"):
                self.run_setup(mode, FakeClerk(users=copy.deepcopy(users)))
        self.assertEqual(json.loads(self.inventory.read_text())["totp_required"], {"qa-admin": "2026-12-16T00:00:00Z"})

    def test_an_older_inventorys_totp_enrollment_still_refuses_a_recreated_identity(self):
        inventory, users = self.inventory_with()
        # The pre-totp_required shape: enrollment recorded only on the identity's entry.
        inventory["identities"]["qa-admin"]["totp_enrolled_at"] = "2026-12-01T00:00:00Z"
        guard.save_inventory(inventory)
        users = [entry for entry in users if entry["external_id"] != "cplp:qa-admin"]
        for mode in ("provision", "reconcile"):
            with self.assertRaisesRegex(guard.Refused, "qa-admin had TOTP and no longer has it"):
                self.run_setup(mode, FakeClerk(users=copy.deepcopy(users)))
        self.assertEqual(json.loads(self.inventory.read_text())["totp_required"], {"qa-admin": "2026-12-01T00:00:00Z"})

    def test_a_pending_totp_enrollment_whose_user_was_replaced_refuses_until_forgotten(self):
        # Clerk verified the code, then the finishing inventory write failed; the user was replaced since.
        inventory, users = self.inventory_with()
        pending = {"user_id": inventory["identities"]["qa-admin"]["user_id"], "started_at": "2026-12-16T00:00:00Z"}
        inventory["totp_pending"] = {"qa-admin": pending}
        guard.save_inventory(inventory)
        users = [entry for entry in users if entry["external_id"] != "cplp:qa-admin"]
        for mode in ("provision", "reconcile"):
            with self.assertRaisesRegex(guard.Refused, "qa-admin had TOTP and no longer has it"):
                self.run_setup(mode, FakeClerk(users=copy.deepcopy(users)))
        saved = json.loads(self.inventory.read_text())
        self.assertEqual(saved["totp_required"], {"qa-admin": "2026-12-16T00:00:00Z"})
        self.assertEqual(saved["totp_pending"], {})

    def test_a_pending_totp_enrollment_settles_on_whether_its_user_has_totp(self):
        inventory, users = self.inventory_with()
        started = {"started_at": "2026-12-16T00:00:00Z"}
        inventory["totp_pending"] = {key: {**started, "user_id": inventory["identities"][key]["user_id"]}
                                     for key in ("qa-admin", "qa-manager")}
        guard.save_inventory(inventory)
        # qa-admin's verification took (its user has TOTP); qa-manager's never did.
        for entry in users:
            entry["totp_enabled"] = entry["external_id"] == "cplp:qa-admin"
        self.run_setup("reconcile", FakeClerk(users=users))
        saved = json.loads(self.inventory.read_text())
        self.assertEqual(saved["totp_required"], {"qa-admin": "2026-12-16T00:00:00Z"})
        self.assertEqual(list(saved["totp_pending"]), ["qa-manager"])
        self.assertTrue(self.output.exists())

    def test_a_pending_invitation_outside_the_manifest_refuses_before_any_write(self):
        inventory, users = self.inventory_with()
        guard.save_inventory(inventory)
        for mode in ("provision", "reconcile"):
            fake = FakeClerk(users=copy.deepcopy(users), invitations=[
                {"id": "inv_fixture", "status": "pending", "email_address": "qa-employee-07+clerk_test@example.com"},
                {"id": "inv_real", "status": "pending", "email_address": "someone@shimizu-technology.com"}])
            self.assert_refused(fake, "addressed outside the manifest", mode=mode)
            self.assertEqual([entry["status"] for entry in fake.invitations], ["pending", "pending"])
        # Exactly: a case-different fixture address is outside the manifest too.
        fake = FakeClerk(users=users, invitations=[{"id": "inv_case", "status": "pending", "email_address": "QA-Employee-07+clerk_test@example.com"}])
        self.assert_refused(fake, "addressed outside the manifest", mode="reconcile")

    def test_provision_refuses_a_surplus_user_holding_an_identity_address_as_a_secondary(self):
        staff = next(identity for identity in IDENTITIES if identity["key"] == "payroll-admin")
        holder = user("user_surplus", "demo.viewer+clerk_test@example.com")
        holder["email_addresses"].append({"id": "idn_second", "email_address": staff["email"]})
        self.assert_refused(FakeClerk(users=[holder]), "surplus user holds the address of payroll-admin", mode="provision")

    def test_an_uncounted_invitation_list_refuses(self):
        inventory, users = self.inventory_with()
        guard.save_inventory(inventory)
        fake = FakeClerk(users=users, invitations=[{"id": "inv_1", "status": "pending"}])
        original = fake.request

        def bare_invitations(method, url, headers=None, body=None):
            status, data = original(method, url, headers, body)
            return (status, data["data"]) if method == "GET" and "/v1/invitations" in url else (status, data)
        fake.request = bare_invitations
        self.assert_refused(fake, "without total_count; refusing an uncounted list", mode="reconcile")

    def test_the_snapshot_holds_exactly_what_was_verified(self):
        fake = FakeClerk()
        self.snapshot(fake)
        self.assertEqual(guard.load_env_file(self.snap_env), {name: keys()[name] for name in guard.SNAPSHOT_KEYS})
        self.assertEqual(oct(self.snap_env.stat().st_mode & 0o777), "0o600")
        self.assertEqual(json.loads(self.snap_record.read_text())["frontend_host"], HOST)
        # A changed keys file afterwards changes nothing downstream: the snapshot stands.
        self.write_keys(keys(VITE_CLERK_PUBLISHABLE_KEY=publishable(OTHER_HOST)))
        self.assertEqual(guard.load_env_file(self.snap_env)["VITE_CLERK_PUBLISHABLE_KEY"], publishable(HOST))
        # A snapshot edited after verification no longer matches its record.
        self.snap_env.write_text(self.snap_env.read_text().replace(publishable(HOST), publishable(OTHER_HOST)))
        with self.assertRaisesRegex(guard.Refused, "CLERK_ISSUER is not|different frontend API hosts|no longer matches"):
            guard.connect(self.snap_env, fake, self.pin, {}, snapshot_record=self.snap_record)
        self.assertEqual(fake.mutations(), [])

    def test_the_keys_file_is_parsed_strictly(self):
        # Two VITE lines: a lenient reader could verify one host and build with the other.
        self.keys.write_text(self.keys.read_text() + f"VITE_CLERK_PUBLISHABLE_KEY={publishable(OTHER_HOST)}\n")
        self.assert_refused(FakeClerk(), "sets VITE_CLERK_PUBLISHABLE_KEY a second time")
        self.write_keys(keys())
        self.keys.write_text(self.keys.read_text() + "export CLERK_ISSUER=https://x\n")
        self.assert_refused(FakeClerk(), "is not KEY=value")

    def test_a_lost_totp_stops_the_reset(self):
        inventory, users = self.inventory_with()
        inventory["totp_required"] = {"qa-admin": "2026-12-16T00:00:00Z"}
        guard.save_inventory(inventory)
        with self.assertRaisesRegex(guard.Refused, "qa-admin had TOTP and no longer has it"):
            self.run_setup("reconcile", FakeClerk(users=users))
        self.assertFalse(self.output.exists())

    def test_the_inventory_of_another_instance_is_refused(self):
        guard.save_inventory({"version": 1, "instance_id": "ins_otherdev", "identities": {}})
        self.assert_refused(FakeClerk(), "belongs to another Clerk instance", mode="provision")


if __name__ == "__main__":
    unittest.main(verbosity=1)
