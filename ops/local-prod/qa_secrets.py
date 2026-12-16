"""The mirror's QA secrets, kept only in the login Keychain (macOS `security`).

  qa_secrets.py kiosk-pins EMPLOYEE [EMPLOYEE ...]  new 6-digit PINs, stored as
      cornerstone-local-kiosk-pin-<employee>; prints {"<employee>": "<pin>"} for
      a pipe into bootstrap (refuses a terminal)
  qa_secrets.py kiosk-pin EMPLOYEE                  the stored PIN, for a pipe only
  qa_secrets.py totp-store KEY                      reads a TOTP seed on stdin and stores it as
      cornerstone-local-qa-<role> (not yet an enrollment)
  qa_secrets.py totp-pending KEY USER_ID            records, before Clerk is asked to verify a code, that
      USER_ID (KEY's user in the inventory) may be about to enroll; clerk_setup.py settles it
      if the finishing record below never gets written
  qa_secrets.py totp-enrolled KEY                   records the enrollment in ~/.cplp/clerk-inventory.json,
      only once Clerk has verified a code from the stored seed
  qa_secrets.py totp-code KEY                       the current 6-digit code (never the seed),
      waiting for a time step no earlier call used, since Clerk refuses a code twice
  qa_secrets.py totp-forget KEY                     an operator's deliberate confirmation that KEY's
      TOTP is gone: clears its requirement in the inventory (and the Keychain seed), so a
      reset can finish and the next sign-in enrolls again

Values reach `security` on its stdin (security -i), never on a command line, and
are never printed except the PINs and codes the pipe asks for.
"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import struct
import subprocess
import sys
import time
from pathlib import Path

ACCOUNT = "cornerstone-local-prod"
CPLP = Path(os.path.realpath(Path.home())) / ".cplp"
INVENTORY = CPLP / "clerk-inventory.json"
KEY = re.compile(r"\A[a-z0-9-]+\Z")
SEED = re.compile(r"\A[A-Z2-7]+=*\Z")
STEP = 30
# Ones a person would guess first (Timekeeping::KioskPinPolicy refuses these for generated PINs too).
COMMON = {"123456", "654321", "000000", "111111", "121212", "112233", "123123", "696969", "159753"}


def refuse(message):
    sys.exit(f"[local-prod] FAIL {message}")


def checked(name):
    if not KEY.match(name):
        refuse(f"{name!r} is not a fixture key")
    return name


def totp_item(key):
    return f"cornerstone-local-qa-{checked(key).removeprefix('qa-')}"


def pin_item(employee):
    return f"cornerstone-local-kiosk-pin-{checked(employee)}"


def keychain_store(item, value):
    if not re.match(r"\A[A-Za-z0-9=]+\Z", value):
        refuse("refusing to store a value with characters security -i would split")
    command = f"add-generic-password -U -a {ACCOUNT} -s {item} -w {value}\n"
    result = subprocess.run(["security", "-i"], input=command, text=True, capture_output=True)
    if result.returncode != 0 or "error" in result.stderr.lower():
        refuse(f"Keychain refused {item}")


def keychain_read(item):
    result = subprocess.run(["security", "find-generic-password", "-a", ACCOUNT, "-s", item, "-w"], text=True, capture_output=True)
    if result.returncode != 0 or not result.stdout.strip():
        refuse(f"Keychain item {item} is missing")
    return result.stdout.strip()


def require_pipe():
    if sys.stdout.isatty():
        refuse("this prints a secret; pipe it into the command that needs it")


def simple(pin):
    steps = {int(b) - int(a) for a, b in zip(pin, pin[1:])}
    return pin in COMMON or len(set(pin)) <= 2 or steps in ({1}, {-1}, {0})


def new_pin():
    while True:
        pin = f"{secrets.randbelow(10 ** 6):06d}"
        if not simple(pin):
            return pin


def totp(seed, counter):
    key = base64.b32decode(seed + "=" * (-len(seed) % 8))
    digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 10 ** 6:06d}"


def fresh_counter(key):
    """A time step no earlier call for this key used (the record holds counters, never codes)."""
    record = CPLP / f"totp-last-{checked(key)}"
    last = int(record.read_text()) if record.exists() else -1
    counter = int(time.time()) // STEP
    if counter <= last:
        time.sleep((last + 1) * STEP - time.time() + 1)
        counter = int(time.time()) // STEP
    CPLP.mkdir(mode=0o700, exist_ok=True)
    record.write_text(str(counter))
    return counter


def load_inventory():
    if not INVENTORY.exists():
        refuse(f"{INVENTORY} is missing: provision the identities first (up.sh)")
    return json.loads(INVENTORY.read_text(encoding="utf-8"))


def record_pending(key, user_id):
    inventory = load_inventory()
    entry = inventory.get("identities", {}).get(checked(key)) or refuse(f"{key} is not in {INVENTORY}")
    if entry.get("user_id") != user_id:
        refuse(f"the signed-in user is not {key}'s user in {INVENTORY}")
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    inventory.setdefault("totp_pending", {})[key] = {"user_id": user_id, "started_at": stamp}
    save_inventory(inventory)


def record_enrollment(key):
    inventory = load_inventory()
    entry = inventory.get("identities", {}).get(key) or refuse(f"{key} is not in {INVENTORY}")
    inventory.get("totp_pending", {}).pop(key, None)
    entry["totp_enrolled_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    entry["totp_item"] = totp_item(key)
    # Kept per identity, not per user: a replaced user must enroll again before a reset finishes.
    inventory.setdefault("totp_required", {})[key] = entry["totp_enrolled_at"]
    save_inventory(inventory)


def forget_totp(key):
    inventory = load_inventory()
    inventory.setdefault("totp_required", {}).pop(checked(key), None)
    inventory.get("totp_pending", {}).pop(key, None)
    inventory.get("identities", {}).get(key, {}).pop("totp_enrolled_at", None)
    inventory.setdefault("totp_forgotten", {})[key] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    save_inventory(inventory)
    subprocess.run(["security", "delete-generic-password", "-a", ACCOUNT, "-s", totp_item(key)], capture_output=True)


def save_inventory(inventory):
    tmp = INVENTORY.with_name(INVENTORY.name + ".tmp")
    tmp.write_text(json.dumps(inventory, indent=2, sort_keys=True), encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, INVENTORY)


def main(argv):
    if not argv:
        refuse(__doc__.strip().splitlines()[2])
    command, args = argv[0], argv[1:]
    if command == "kiosk-pins" and args:
        require_pipe()
        pins = {employee: new_pin() for employee in args}
        for employee, pin in pins.items():
            keychain_store(pin_item(employee), pin)
        print(json.dumps(pins))
    elif command == "kiosk-pin" and len(args) == 1:
        require_pipe()
        print(keychain_read(pin_item(args[0])))
    elif command == "totp-store" and len(args) == 1:
        seed = sys.stdin.read().strip().upper().replace(" ", "")
        if not SEED.match(seed):
            refuse("the TOTP seed on stdin is not base32")
        keychain_store(totp_item(args[0]), seed)
    elif command == "totp-pending" and len(args) == 2:
        record_pending(*args)
    elif command == "totp-enrolled" and len(args) == 1:
        keychain_read(totp_item(args[0]))
        record_enrollment(args[0])
    elif command == "totp-forget" and len(args) == 1:
        forget_totp(args[0])
    elif command == "totp-code" and len(args) == 1:
        print(totp(keychain_read(totp_item(args[0])), fresh_counter(args[0])))
    else:
        refuse(f"unknown command or arguments: {command}")


if __name__ == "__main__":
    main(sys.argv[1:])
