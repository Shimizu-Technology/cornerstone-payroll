"""Stand-in for clerk_setup.py when LOCAL_PROD_CLERK_MODE=stub.

Makes no Clerk request. It writes the same non-secret output file
clerk_setup.py would (a fictional staff user id), and a record of the setup
it stood in for. Every socket in this process is replaced by a recorder that
refuses the connection, so the record's clerk_requests lists anything that
tried to reach Clerk; up.sh and smoke.sh require it to be empty.

usage: clerk_stub.py OUTPUT.json RECORD.json ORIGIN [ORIGIN ...]
"""

import json
import os
import secrets
import socket
import sys

STAFF_EMAIL = "payroll.admin+clerk_test@example.com"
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
    # Kept across reruns, so bootstrap's staff login stays bound to one id.
    staff_user_id = existing.get("staff_user_id") or f"user_stub{secrets.token_hex(8)}"
    write_private(output, {"instance_id": "ins_localprodstub", "staff_user_id": staff_user_id,
                           "staff_email": STAFF_EMAIL, "mode": "stub"})
    write_private(record, {"mode": "stub", "stood_in_for": "clerk_setup.py", "allowed_origins": origins,
                           "staff_email": STAFF_EMAIL, "clerk_requests": ATTEMPTS})
    if ATTEMPTS:
        sys.exit(f"Clerk stub mode: {len(ATTEMPTS)} Clerk request(s) were attempted")


if __name__ == "__main__":
    main()
