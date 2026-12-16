"""Stand-in for clerk_setup.py when LOCAL_PROD_CLERK_MODE=stub.

Makes no Clerk request. It writes the same non-secret output file
clerk_setup.py would (a fictional user id for every identity in fixtures.json),
and a record of the setup it stood in for. Every socket in this process is replaced by a recorder that
refuses the connection, so the record's clerk_requests lists anything that
tried to reach Clerk; up.sh and smoke.sh require it to be empty.

usage: clerk_stub.py OUTPUT.json RECORD.json ORIGIN [ORIGIN ...]
"""

import json
import os
import secrets
import socket
import sys

# Run with python3 -I, which leaves this directory off sys.path.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import clerk_guard  # noqa: E402  (reads files only; it opens no connection on import)

STAFF_KEY = "payroll-admin"
ATTEMPTS = []


def refuse(what):
    def recorder(*args, **_kwargs):
        ATTEMPTS.append({"call": what, "target": repr(args[:2])[:120]})
        raise OSError(f"Clerk stub mode: {what} refused")
    return recorder


socket.create_connection = refuse("socket.create_connection")
socket.getaddrinfo = refuse("socket.getaddrinfo")
socket.socket.connect = refuse("socket.connect")
socket.socket.connect_ex = refuse("socket.connect_ex")


def write_private(path, data):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2)
    os.chmod(path, 0o600)


def main():
    output, record, origins = sys.argv[1], sys.argv[2], sys.argv[3:]
    if not origins:
        sys.exit("usage: clerk_stub.py OUTPUT.json RECORD.json ORIGIN [ORIGIN ...]")
    existing = {}
    if os.path.exists(output):
        with open(output, encoding="utf-8") as handle:
            existing = json.load(handle)
    identities = clerk_guard.load_identities()["identities"]
    # Kept across reruns, so bootstrap's logins stay bound to one id each. A
    # record from before identities existed keeps its staff id for payroll-admin.
    known = {**({STAFF_KEY: existing["staff_user_id"]} if existing.get("staff_user_id") else {}), **existing.get("identities", {})}
    ids = {identity["key"]: known.get(identity["key"]) or f"user_stub{secrets.token_hex(8)}" for identity in identities}
    staff = next(identity for identity in identities if identity["key"] == STAFF_KEY)
    write_private(output, {"instance_id": "ins_localprodstub", "identities": ids, "staff_user_id": ids[STAFF_KEY],
                           "staff_email": staff["email"], "mode": "stub"})
    write_private(record, {"mode": "stub", "stood_in_for": "clerk_setup.py", "allowed_origins": origins,
                           "identities": sorted(ids), "clerk_requests": ATTEMPTS})
    if ATTEMPTS:
        sys.exit(f"Clerk stub mode: {len(ATTEMPTS)} Clerk request(s) were attempted")


if __name__ == "__main__":
    main()
