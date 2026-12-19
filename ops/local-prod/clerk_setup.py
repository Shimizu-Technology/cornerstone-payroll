"""Provision and reconcile the mirror's identities in the "Cornerstone Payroll Local"
Clerk development instance, only through clerk_guard.py.

  clerk_setup.py provision SNAPSHOT.env SNAPSHOT.json OUTPUT.json ORIGIN [ORIGIN ...]
  clerk_setup.py reconcile SNAPSHOT.env SNAPSHOT.json OUTPUT.json ORIGIN [ORIGIN ...]

SNAPSHOT.env and .json are what `clerk_guard.py snapshot` wrote for this home;
the keys file itself is never read here. Both modes verify the target again
(it must be the one the snapshot recorded) and read every page of users,
consistently with Clerk's total; an unknown user anywhere stops the run before
anything is changed. Then:

provision (a plain up.sh): set the allowed origins to the local HTTPS hosts,
create the identities fixtures.json lists that don't exist yet (external_id
cplp:<key>), record each in ~/.cplp/clerk-inventory.json. It deletes nothing,
so it refuses while a surplus user holds an identity's address (an audit
reset replaces it).

reconcile (every audit run's start and reset), each step followed by a re-read:
  1. delete mirror-owned surplus fixture users, each re-read first to confirm it
     is still one, and confirmed gone after;
  2. revoke pending invitations;
  3. remove extra email addresses and phone numbers, and reset names, the primary
     address and external_id to the manifest;
  4. revoke all sessions;
  5. then provision as above, re-read every user and invitation and compare them
     with the manifest, and refuse to finish while an identity that ever had
     TOTP lacks it, including one replaced by a new user (the requirement is
     kept per identity in the inventory; `qa_secrets.py totp-forget KEY`
     clears it deliberately, and the next sign-in enrolls again). A pending enrollment
     (marked before Clerk verified it) counts once its user has TOTP or was replaced.

OUTPUT.json gets non-secret ids only: the instance, each identity's user id and
the staff login. Keys never leave the keys file.
"""

import json
import os
import sys
import urllib.parse
from datetime import datetime, timezone

# Run with python3 -I, which leaves this directory off sys.path.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import clerk_guard as guard  # noqa: E402
from clerk_guard import Refused  # noqa: E402

STAFF_KEY = "payroll-admin"


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def write_output(path, pin, inventory, identities):
    users = {key: inventory["identities"][key]["user_id"] for key in (i["key"] for i in identities["identities"])}
    staff = next(i for i in identities["identities"] if i["key"] == STAFF_KEY)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"instance_id": pin["instance_id"], "identities": users, "staff_user_id": users[STAFF_KEY],
                   "staff_email": staff["email"], "mode": "real"}, handle, indent=2)
    os.chmod(path, 0o600)


def set_origins(client, origins):
    instance = client.get("/instance")
    if sorted(instance.get("allowed_origins") or []) != sorted(origins):
        client.call("PATCH", "/instance", {"allowed_origins": origins}, allow=(200, 204))
        if sorted(client.get("/instance").get("allowed_origins") or []) != sorted(origins):
            raise Refused("the instance's allowed origins did not take")


def delete_surplus(client, user_id, identities, inventory):
    """Re-read, confirm it is still surplus, delete, confirm it is gone."""
    status, user = client.call("GET", f"/users/{user_id}", allow=(200, 404))
    if status == 404:
        return
    kind, _ = guard.classify(user, identities, inventory)
    if kind != "surplus":
        raise Refused(f"user {user_id} is no longer a mirror-owned surplus fixture user ({kind}); not deleting it")
    client.call("DELETE", f"/users/{user_id}", allow=(200, 404))
    if client.call("GET", f"/users/{user_id}", allow=(200, 404))[0] != 404:
        raise Refused(f"user {user_id} still exists after deletion")


def pending_invitations(client, identities=None):
    """Every pending invitation (Clerk's counted shape: paginated=true). With
    identities, refuses (before any write) one addressed outside the manifest."""
    invitations = client.pages("/invitations", counted=True, status="pending", paginated="true")
    if identities is not None:
        addresses = guard.fixture_addresses(identities)
        foreign = [invitation["id"] for invitation in invitations if invitation.get("email_address") not in addresses]
        if foreign:
            raise Refused(f"{len(foreign)} pending invitation(s) are addressed outside the manifest ({', '.join(foreign[:5])}); "
                          "nothing was changed")
    return invitations


def revoke_invitations(client, identities):
    for invitation in pending_invitations(client, identities):
        client.call("POST", f"/invitations/{invitation['id']}/revoke", allow=(200, 400, 404))
    left = pending_invitations(client)
    if left:
        raise Refused(f"{len(left)} invitation(s) are still pending after revocation")


def reset_identity(client, identity, user_id):
    """Only the manifest address (primary), no phone, the manifest names and external_id."""
    user = client.get(f"/users/{user_id}")
    mine = next((a for a in user.get("email_addresses") or [] if a.get("email_address") == identity["email"]), None)
    if mine is None:
        _, mine = client.call("POST", "/email_addresses",
                              {"user_id": user_id, "email_address": identity["email"], "verified": True, "primary": True})
    client.call("PATCH", f"/users/{user_id}", {
        "first_name": identity["first_name"], "last_name": identity["last_name"],
        "external_id": guard.EXTERNAL_PREFIX + identity["key"], "primary_email_address_id": mine["id"],
    })
    user = client.get(f"/users/{user_id}")
    for address in user.get("email_addresses") or []:
        if address["id"] != mine["id"]:
            client.call("DELETE", f"/email_addresses/{address['id']}", allow=(200, 404))
    for phone in user.get("phone_numbers") or []:
        client.call("DELETE", f"/phone_numbers/{phone['id']}", allow=(200, 404))
    problems = identity_problems(client.get(f"/users/{user_id}"), identity)
    if problems:
        raise Refused(f"{identity['key']}: {', '.join(problems)} after the reset")


def identity_problems(user, identity):
    problems = []
    if guard.primary_email(user) != identity["email"]:
        problems.append("its primary address differs")
    if len(user.get("email_addresses") or []) != 1:
        problems.append("it has extra addresses")
    if user.get("phone_numbers"):
        problems.append("it has phone numbers")
    if (user.get("first_name"), user.get("last_name")) != (identity["first_name"], identity["last_name"]):
        problems.append("its name differs")
    if user.get("external_id") != guard.EXTERNAL_PREFIX + identity["key"]:
        problems.append("its external_id differs")
    return problems


def active_sessions(client, user_id):
    return client.pages("/sessions", user_id=user_id, status="active")


def revoke_sessions(client, user_id):
    for session in active_sessions(client, user_id):
        client.call("POST", f"/sessions/{session['id']}/revoke", allow=(200, 400, 404))
    if active_sessions(client, user_id):
        raise Refused(f"user {user_id} still has active sessions after revocation")


def create(client, identity, inventory):
    _, user = client.call("POST", "/users", {
        "email_address": [identity["email"]], "first_name": identity["first_name"], "last_name": identity["last_name"],
        "external_id": guard.EXTERNAL_PREFIX + identity["key"], "skip_password_requirement": True,
    })
    inventory["identities"][identity["key"]] = {"user_id": user["id"], "email": identity["email"], "created_at": now()}
    guard.save_inventory(inventory)


def missing_identities(identities, classified):
    """The identities to create; refuses (before any write) when a surplus user holds one's address."""
    present = {key for _, kind, key in classified if kind == "managed"}
    # Every address a surplus user holds, not only its primary.
    held = {address.get("email_address") for user, kind, _ in classified if kind == "surplus"
            for address in user.get("email_addresses") or []}
    missing = [identity for identity in identities["identities"] if identity["key"] not in present]
    blocked = [identity["key"] for identity in missing if identity["email"] in held]
    if blocked:
        raise Refused(f"a mirror-owned surplus user holds the address of {', '.join(blocked)}; "
                      "an audit reset (audit.sh) replaces it, or delete it in the dashboard")
    return missing


def provision(client, identities, inventory, classified):
    for identity in missing_identities(identities, classified):
        create(client, identity, inventory)


def final_check(client, identities, inventory, full):
    """Re-read every user (and, in a reconcile, invitations); compare with the manifest."""
    classified = client.scan_users(identities, inventory)
    managed = {key: user for user, kind, key in classified if kind == "managed"}
    missing = [i["key"] for i in identities["identities"] if i["key"] not in managed]
    if missing:
        raise Refused(f"identities missing after provisioning: {', '.join(missing)}")
    if full:
        extra = [user["id"] for user, kind, _ in classified if kind != "managed"]
        if extra:
            raise Refused(f"{len(extra)} user(s) beyond the managed identities remain: {', '.join(extra[:5])}")
        for identity in identities["identities"]:
            problems = identity_problems(managed[identity["key"]], identity)
            if problems:
                raise Refused(f"{identity['key']}: {', '.join(problems)}")
        if pending_invitations(client):
            raise Refused("pending invitations remain")
    return managed


def settle_pending_totp(managed, inventory):
    """An enrollment qa_secrets.py marked pending but never finished becomes a requirement
    when its user has TOTP now (Clerk verified it), or when that user was replaced (it may
    have). One whose same user still lacks TOTP never finished: the next sign-in enrolls."""
    pending = inventory.get("totp_pending", {})
    settled = [key for key, entry in pending.items() if key in managed
               and (managed[key].get("totp_enabled") or managed[key]["id"] != entry.get("user_id"))]
    for key in settled:
        inventory.setdefault("totp_required", {}).setdefault(key, pending.pop(key)["started_at"])
    if settled:
        guard.save_inventory(inventory)


def lost_totp(managed, inventory):
    """Identities that ever enrolled TOTP (kept per key, across a replaced user) without it now."""
    settle_pending_totp(managed, inventory)
    required = inventory.get("totp_required", {})
    return sorted(key for key, user in managed.items() if key in required and not user.get("totp_enabled"))


def run(mode, snapshot_env, snapshot_record, output, origins, transport=None, pin_file=None, env=os.environ):
    pin, client = guard.connect(snapshot_env, transport, pin_file, env, snapshot_record=snapshot_record)
    identities = guard.load_identities()
    inventory = guard.load_inventory(pin["instance_id"])
    # Read before anything changes, in both modes, so an unreadable, incomplete
    # or foreign invitation list changes nothing. Only reconcile revokes.
    pending_invitations(client, identities)
    classified = client.scan_users(identities, inventory)
    if mode == "provision":
        missing_identities(identities, classified)

    set_origins(client, origins)
    if mode == "reconcile":
        for user, kind, _ in classified:
            if kind == "surplus":
                delete_surplus(client, user["id"], identities, inventory)
        revoke_invitations(client, identities)
        classified = client.scan_users(identities, inventory)
    provision(client, identities, inventory, classified)
    if mode == "reconcile":
        for identity in identities["identities"]:
            user_id = inventory["identities"][identity["key"]]["user_id"]
            reset_identity(client, identity, user_id)
            revoke_sessions(client, user_id)
    managed = final_check(client, identities, inventory, full=mode == "reconcile")
    lost = lost_totp(managed, inventory)
    if lost:
        raise Refused(f"{', '.join(lost)} had TOTP and no longer has it (removed, or the user was replaced); this reset "
                      "won't finish until an operator confirms with `qa_secrets.py totp-forget <key>` (README), "
                      "after which the next sign-in enrolls again")
    write_output(output, pin, inventory, identities)
    unenrolled = [key for key in managed if not managed[key].get("totp_enabled")]
    if unenrolled:
        print(f"[local-prod] identities without TOTP yet (enrolled on first sign-in): {', '.join(sorted(unenrolled))}")


def main():
    if len(sys.argv) < 6 or sys.argv[1] not in ("provision", "reconcile"):
        sys.exit("usage: clerk_setup.py provision|reconcile SNAPSHOT.env SNAPSHOT.json OUTPUT.json ORIGIN [ORIGIN ...]")
    origins = sys.argv[5:]
    if any(not urllib.parse.urlsplit(origin).hostname.endswith(".localhost") for origin in origins):
        sys.exit("[local-prod] FAIL allowed origins must be local .localhost origins")
    try:
        run(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], origins)
    except Refused as error:
        sys.exit(f"[local-prod] FAIL Clerk {sys.argv[1]}: {error}")


if __name__ == "__main__":
    main()
