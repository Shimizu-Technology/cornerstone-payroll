"""The Clerk target guard: every Clerk call ops/local-prod makes goes through it.

It refuses to make any Clerk request that changes anything unless all of these
hold, checked in this order (everything local first, then read-only requests):

1. The operator-approved instance id comes from ops/local-prod/clerk-instance.pin
   in this checkout, never from the credentials. A CLERK_INSTANCE_ID in the
   keys file that differs from the pin is refused.
2. In audit mode (LOCAL_PROD_AUDIT_RUN set) the keys come only from
   ~/.config/shimizu/clerk-payroll-local.env; any override is refused.
3. The secret key is sk_test_. Both publishable keys (CLERK_PUBLISHABLE_KEY and
   VITE_CLERK_PUBLISHABLE_KEY) decode to one *.clerk.accounts.dev frontend API
   host, and CLERK_ISSUER is https://<that host>.
4. GET /v1/instance with the secret key reports exactly the pinned id and
   environment_type "development".
5. The frontend host's public JWKS (https://<host>/.well-known/jwks.json) and
   the Backend API's GET /v1/jwks (with the verified secret key) hold the same
   key ids with the same key material, which ties the frontend host to the
   instance whose secret key was just verified.

The keys file is read once, with a strict grammar (repeated keys refused), and
snapshot() writes exactly the values it verified to a mode-600 snapshot in the
home, with a non-secret record of the target. Everything after that (Rails'
env files, both web builds' publishable key, clerk_setup.py, the browser
scripts' loaded-host check) reads the snapshot, never the keys file again.

The Client it returns sends only the verified secret key, and refuses every
mutating request until scan_users has read every page of users, consistently
with Clerk's total, and found no unknown user (managed identities and
mirror-owned surplus fixture users only; see classify). Keys are never printed.
"""

import base64
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

LP_DIR = Path(__file__).resolve().parent
PIN_FILE = LP_DIR / "clerk-instance.pin"
FIXTURES_FILE = LP_DIR / "fixtures.json"
FIXTURES_LOCK = LP_DIR / "fixtures.lock"
DEFAULT_KEYS_FILE = Path.home() / ".config/shimizu/clerk-payroll-local.env"
INVENTORY_FILE = Path(os.path.realpath(Path.home())) / ".cplp/clerk-inventory.json"
API = "https://api.clerk.com/v1"
INSTANCE_ID = re.compile(r"\Ains_[A-Za-z0-9]+\Z")
FRONTEND_HOST = re.compile(r"\A[a-z0-9-]+(?:\.[a-z0-9-]+)*\.clerk\.accounts\.dev\Z")
SHA256 = re.compile(r"\A[0-9a-f]{64}\Z")
EXTERNAL_PREFIX = "cplp:"
PAGE = 100
# Overrides an audit run refuses: the keys come from DEFAULT_KEYS_FILE alone.
AUDIT_OVERRIDES = ("LOCAL_PROD_CLERK_ENV", "CLERK_ENV_FILE")


class Refused(Exception):
    """A reason to stop before (or instead of) touching Clerk."""


# validated_env.py's grammar: KEY=value, KEY='value' or KEY="value", nothing else.
ENV_LINE = re.compile(r"""\A([A-Z_][A-Z0-9_]*)=(?:'([^']*)'|"([^"$`\\]*)"|([^\s'"$`\\]*))\Z""")
SNAPSHOT_KEYS = ("CLERK_SECRET_KEY", "CLERK_PUBLISHABLE_KEY", "VITE_CLERK_PUBLISHABLE_KEY", "CLERK_ISSUER")


def load_env_file(path):
    """Strict: blank lines, # comments and KEY=value lines only; a repeated key is refused."""
    values = {}
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle.read().split("\n"), 1):
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            match = ENV_LINE.match(line)
            if not match:
                raise Refused(f"{Path(path).name}:{number} is not KEY=value, KEY='value' or KEY=\"value\"")
            if match.group(1) in values:
                raise Refused(f"{Path(path).name}:{number} sets {match.group(1)} a second time")
            values[match.group(1)] = next(group for group in match.groups()[1:] if group is not None)
    return values


def load_pin(path=None):
    """The pin file's key=value lines (comments ignored); instance_id is required."""
    path = Path(path or PIN_FILE)
    if not path.is_file() or path.is_symlink():
        raise Refused(f"{path.name} is missing: the operator-approved Clerk instance id is required (README, Operator setup)")
    values = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, sep, value = line.partition("=")
        if not sep or name.strip() in values:
            raise Refused(f"{path.name}:{number} is not a single key=value line")
        values[name.strip()] = value.strip()
    if not INSTANCE_ID.match(values.get("instance_id", "")):
        raise Refused(f"{path.name} names no approved instance (instance_id=ins_...); operator setup is pending")
    evidence = values.get("mfa_evidence_sha256", "")
    if evidence and not SHA256.match(evidence):
        raise Refused(f"{path.name}: mfa_evidence_sha256 is not a SHA-256")
    return values


def keys_path(given, env=os.environ):
    """The keys file to read: in audit mode only the default, with no override set."""
    if env.get("LOCAL_PROD_AUDIT_RUN"):
        for name in AUDIT_OVERRIDES:
            if env.get(name):
                raise Refused(f"{name} is refused in audit mode (LOCAL_PROD_AUDIT_RUN is set)")
        if Path(given) != DEFAULT_KEYS_FILE:
            raise Refused(f"audit mode reads Clerk keys only from {DEFAULT_KEYS_FILE}")
    return Path(given)


def publishable_host(key):
    """pk_test_<base64 of "host$"> -> host; anything else is refused."""
    if not key.startswith("pk_test_"):
        raise Refused("a publishable key is not a development (pk_test_) key")
    encoded = key[len("pk_test_"):]
    try:
        decoded = base64.b64decode(encoded + "=" * (-len(encoded) % 4), validate=True).decode()
    except (ValueError, UnicodeDecodeError):
        raise Refused("a publishable key does not decode to a frontend API host") from None
    if not decoded.endswith("$") or not FRONTEND_HOST.match(decoded[:-1]):
        raise Refused("a publishable key does not name a Clerk development frontend API host")
    return decoded[:-1]


class Transport:
    """Real HTTPS. Tests pass a recorder with the same request() method."""

    def request(self, method, url, headers=None, body=None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(url, data=data, method=method)
        for name, value in (headers or {}).items():
            request.add_header(name, value)
        if data is not None:
            request.add_header("Content-Type", "application/json")
        # Clerk's edge refuses urllib's default agent.
        request.add_header("User-Agent", "cornerstone-local-prod/1")
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                text = response.read().decode()
                return response.status, (json.loads(text) if text else {})
        except urllib.error.HTTPError as error:
            text = error.read().decode()[:2000]
            try:
                return error.code, json.loads(text)
            except ValueError:
                return error.code, {"raw": text[:300]}


def jwks_material(document):
    """{kid: (kty, alg, n, e, crv, x, y)} for a JWKS document; refuses an empty or malformed one."""
    keys = (document or {}).get("keys")
    if not isinstance(keys, list) or not keys:
        raise Refused("a JWKS document has no keys")
    material = {}
    for key in keys:
        kid = key.get("kid")
        if not kid or kid in material:
            raise Refused("a JWKS document has a key without a unique kid")
        material[kid] = tuple(key.get(name) for name in ("kty", "alg", "n", "e", "crv", "x", "y"))
    return material


class Target:
    def __init__(self, instance_id, secret, frontend_host):
        self.instance_id = instance_id
        self.secret = secret
        self.secret_sha256 = hashlib.sha256(secret.encode()).hexdigest()
        self.frontend_host = frontend_host

    def record(self):
        """What may be written down: no key, only its SHA-256."""
        return {"instance_id": self.instance_id, "frontend_host": self.frontend_host, "secret_sha256": self.secret_sha256}


def verify(keys, pin, transport):
    """Every check in the module docstring; returns the verified Target or raises Refused."""
    pinned = pin["instance_id"]
    claimed = keys.get("CLERK_INSTANCE_ID", "")
    if claimed and claimed != pinned:
        raise Refused("CLERK_INSTANCE_ID in the keys file differs from clerk-instance.pin")
    secret = keys.get("CLERK_SECRET_KEY", "")
    if not secret.startswith("sk_test_"):
        raise Refused("CLERK_SECRET_KEY is not a development (sk_test_) key")
    hosts = {publishable_host(keys.get(name, "")) for name in ("CLERK_PUBLISHABLE_KEY", "VITE_CLERK_PUBLISHABLE_KEY")}
    if len(hosts) != 1:
        raise Refused("CLERK_PUBLISHABLE_KEY and VITE_CLERK_PUBLISHABLE_KEY name different frontend API hosts")
    host = hosts.pop()
    if keys.get("CLERK_ISSUER", "").rstrip("/") != f"https://{host}":
        raise Refused("CLERK_ISSUER is not the publishable keys' frontend API host")

    auth = {"Authorization": f"Bearer {secret}"}
    status, instance = transport.request("GET", f"{API}/instance", auth)
    if status != 200:
        raise Refused(f"GET /instance answered {status}")
    if instance.get("environment_type") != "development":
        raise Refused("the Clerk instance is not a development instance")
    if instance.get("id") != pinned:
        raise Refused("the secret key belongs to another Clerk instance than clerk-instance.pin names")

    status, backend = transport.request("GET", f"{API}/jwks", auth)
    if status != 200:
        raise Refused(f"GET /jwks answered {status}")
    status, frontend = transport.request("GET", f"https://{host}/.well-known/jwks.json")
    if status != 200:
        raise Refused(f"the frontend API's JWKS answered {status}")
    if jwks_material(backend) != jwks_material(frontend):
        raise Refused("the frontend API host's JWKS differs from the verified instance's JWKS")
    return Target(pinned, secret, host)


def lock_sha256(relative):
    """The SHA-256 fixtures.lock records for a repository-relative path."""
    for line in FIXTURES_LOCK.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[2] == relative and SHA256.match(parts[1]):
            return parts[1]
    raise Refused(f"fixtures.lock does not list {relative}")


def load_identities(path=FIXTURES_FILE, verify_lock=True):
    """fixtures.json's identities and fixture addresses, after checking it against its fixtures.lock hash."""
    path = Path(path)
    if verify_lock and hashlib.sha256(path.read_bytes()).hexdigest() != lock_sha256("ops/local-prod/fixtures.json"):
        raise Refused("ops/local-prod/fixtures.json does not match fixtures.lock")
    data = json.loads(path.read_text(encoding="utf-8"))
    identities = data["identities"]
    keys = [identity["key"] for identity in identities]
    emails = [identity["email"] for identity in identities]
    if len(set(keys)) != len(keys) or len(set(emails)) != len(emails):
        raise Refused("fixtures.json repeats a key or an address")
    for address in emails + data.get("fixture_addresses", []):
        if not address.endswith("+clerk_test@example.com"):
            raise Refused(f"fixtures.json lists {address}, which is not a +clerk_test@example.com address")
    return data


def primary_email(user):
    primary = user.get("primary_email_address_id")
    for address in user.get("email_addresses") or []:
        if address.get("id") == primary:
            return address.get("email_address") or ""
    return ""


def fixture_addresses(identities):
    """Every address the manifest lists: the identities' and the other fixture addresses."""
    return {identity["email"] for identity in identities["identities"]} | set(identities.get("fixture_addresses", []))


def classify(user, identities, inventory):
    """("managed", key), ("surplus", None) or ("unknown", None): the spec's two categories.

    managed: the inventory lists this user id for key, and its external_id is cplp:<key>.
    surplus (mirror-owned): not managed, its primary address is exactly (case and
      all) one of the manifest's fixture addresses, and its external_id is unset or
      cplp:..., e.g. an invited fixture employee who signed up, or an identity's old
      user whose inventory entry is gone.
    Anything else is unknown.
    """
    by_id = {entry["user_id"]: key for key, entry in inventory.get("identities", {}).items()}
    external = user.get("external_id") or ""
    key = by_id.get(user.get("id"))
    if key:
        return ("managed", key) if external == EXTERNAL_PREFIX + key else ("unknown", None)
    if primary_email(user) in fixture_addresses(identities) and (external == "" or external.startswith(EXTERNAL_PREFIX)):
        return ("surplus", None)
    return ("unknown", None)


def load_inventory(instance_id, path=None):
    path = Path(path or INVENTORY_FILE)
    if not path.exists():
        return {"version": 1, "instance_id": instance_id, "identities": {}}
    if path.is_symlink():
        raise Refused(f"{path} is a symlink")
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("instance_id") != instance_id:
        raise Refused(f"{path} belongs to another Clerk instance than clerk-instance.pin names")
    # An older inventory recorded enrollment only on the identity's entry, which a
    # replaced user overwrites; carry it into the per-identity requirement first.
    required = data.setdefault("totp_required", {})
    for key, entry in data.get("identities", {}).items():
        if entry.get("totp_enrolled_at"):
            required.setdefault(key, entry["totp_enrolled_at"])
    return data


def save_inventory(inventory, path=None):
    path = Path(path or INVENTORY_FILE)
    path.parent.mkdir(mode=0o700, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(inventory, handle, indent=2, sort_keys=True)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


class Client:
    """Backend API calls with the verified key only. Mutations wait for scan_users."""

    def __init__(self, target, transport):
        self.target = target
        self.transport = transport
        self.users_scanned = False

    def call(self, method, path, body=None, allow=(200,)):
        if method != "GET" and not self.users_scanned:
            raise Refused(f"{method} {path.split('?')[0]} refused: the user list has not been checked for unknown users")
        status, data = self.transport.request(method, f"{API}{path}", {"Authorization": f"Bearer {self.target.secret}"}, body)
        if status not in allow:
            detail = json.dumps(data)[:300] if data else ""
            raise Refused(f"Clerk {method} {path.split('?')[0]} failed: {status} {detail}")
        return status, data

    def get(self, path, allow=(200,)):
        return self.call("GET", path, allow=allow)[1]

    def pages(self, path, total=None, counted=False, **query):
        """Every item of a paginated list, offset by offset, checked for completeness.

        The count must agree with Clerk's own total: a list response's
        total_count on every page, or `total` (a callable, read before and after
        paging). With counted, every page must be the {data, total_count} shape
        (invitations); a bare array refuses. Repeated ids, a changing total or a
        short read refuse.
        """
        items, offset, totals = [], 0, set()
        if total:
            totals.add(total())
        while True:
            params = urllib.parse.urlencode({**query, "limit": PAGE, "offset": offset})
            page = self.get(f"{path}?{params}")
            if isinstance(page, dict):
                if not isinstance(page.get("total_count"), int):
                    raise Refused(f"{path} answered a page without total_count")
                totals.add(page["total_count"])
                batch = page.get("data")
            elif counted:
                raise Refused(f"{path} answered a page without total_count; refusing an uncounted list")
            else:
                batch = page
            if not isinstance(batch, list):
                raise Refused(f"{path} answered something other than a list")
            items.extend(batch)
            if len(batch) < PAGE:
                break
            offset += PAGE
        if total:
            totals.add(total())
        ids = [item.get("id") for item in items]
        if len(set(ids)) != len(ids) or None in ids:
            raise Refused(f"{path} listed an item twice or without an id; the list is inconsistent")
        if len(totals) > 1 or (totals and totals.pop() != len(items)):
            raise Refused(f"{path} listed {len(items)} item(s), which disagrees with Clerk's total; the list is incomplete")
        return items

    def user_count(self):
        count = self.get("/users/count").get("total_count")
        if not isinstance(count, int):
            raise Refused("GET /users/count answered no total_count")
        return count

    def scan_users(self, identities, inventory):
        """Every page of users, classified; any unknown user stops everything."""
        users = self.pages("/users", total=self.user_count, order_by="created_at")
        classified = [(user, *classify(user, identities, inventory)) for user in users]
        unknown = [user["id"] for user, kind, _ in classified if kind == "unknown"]
        if unknown:
            raise Refused(f"{len(unknown)} Clerk user(s) are neither managed identities nor mirror-owned fixture users "
                          f"({', '.join(unknown[:5])}); nothing was changed")
        self.users_scanned = True
        return classified


def connect(keys_file, transport=None, pin_file=None, env=os.environ, snapshot_record=None):
    """Pin, keys and every check; returns a Client bound to the verified target.

    With snapshot_record (clerk_setup.py reading the home's snapshot), the
    target verified again must be the one the snapshot recorded.
    """
    pin = load_pin(pin_file or PIN_FILE)
    keys = load_env_file(keys_file if snapshot_record else keys_path(keys_file, env))
    transport = transport or Transport()
    target = verify(keys, pin, transport)
    if snapshot_record is not None:
        recorded = json.loads(Path(snapshot_record).read_text(encoding="utf-8"))
        if recorded != target.record():
            raise Refused("the Clerk snapshot no longer matches the target it recorded; rerun up.sh")
    return pin, Client(target, transport)


def write_private(path, text):
    path = Path(path)
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def snapshot(keys_file, env_out, record_out, transport=None, pin_file=None, env=os.environ):
    """Read the keys once, verify them, and write exactly the verified values.

    env_out (mode 600) holds the four settings the mirror uses, in the
    validated_env.py grammar; record_out holds the non-secret target. Nothing
    downstream reads the keys file again.
    """
    pin = load_pin(pin_file or PIN_FILE)
    keys = load_env_file(keys_path(keys_file, env))
    target = verify(keys, pin, transport or Transport())
    for name in SNAPSHOT_KEYS:
        if not re.match(r"\A[A-Za-z0-9_:/.$-]+\Z", keys[name]):
            raise Refused(f"{name} has characters the env grammar can't carry")
    write_private(env_out, "".join(f"{name}='{keys[name]}'\n" for name in SNAPSHOT_KEYS))
    write_private(record_out, json.dumps(target.record(), indent=2) + "\n")
    return target


EVIDENCE_DIR = DEFAULT_KEYS_FILE.parent
EVIDENCE_NAME = re.compile(r"\Aclerk-payroll-local-mfa-\d{4}-\d{2}-\d{2}\.png\Z")


def mfa_env(pin_file=None, evidence_dir=None):
    """The MFA attestation settings up.sh writes, from the pin alone (no request).

    CLERK_MFA_EVIDENCE_REF names the dated screenshot and its SHA-256, which
    must match the one the pin records.
    """
    pin_file = Path(pin_file or PIN_FILE)
    pin = load_pin(pin_file)
    name, want = pin.get("mfa_evidence", ""), pin.get("mfa_evidence_sha256", "")
    if not EVIDENCE_NAME.match(name) or not want:
        raise Refused(f"{Path(pin_file).name} records no MFA evidence (mfa_evidence and mfa_evidence_sha256); operator setup is pending")
    path = Path(evidence_dir or EVIDENCE_DIR) / name
    if not path.is_file() or path.is_symlink():
        raise Refused(f"the MFA evidence screenshot {path} is missing")
    have = hashlib.sha256(path.read_bytes()).hexdigest()
    if have != want:
        raise Refused(f"{path} does not match mfa_evidence_sha256 in {Path(pin_file).name}")
    return {"CLERK_MFA_ATTESTED_INSTANCE_ID": pin["instance_id"], "CLERK_MFA_EVIDENCE_REF": f"{path} sha256:{have}"}


if __name__ == "__main__":
    # clerk_guard.py verify KEYS_FILE                       every check (read-only requests); prints the record
    # clerk_guard.py snapshot KEYS_FILE ENV_OUT RECORD_OUT   verify, then write the verified snapshot
    # clerk_guard.py mfa-env                                 the MFA attestation settings (no request)
    try:
        if sys.argv[1:2] == ["verify"] and len(sys.argv) == 3:
            print(json.dumps(connect(sys.argv[2])[1].target.record(), indent=2))
        elif sys.argv[1:2] == ["snapshot"] and len(sys.argv) == 5:
            snapshot(sys.argv[2], sys.argv[3], sys.argv[4])
        elif sys.argv[1:] == ["mfa-env"]:
            for name, value in mfa_env().items():
                print(f"{name}='{value}'")
        else:
            sys.exit("usage: clerk_guard.py verify KEYS_FILE | snapshot KEYS_FILE ENV_OUT RECORD_OUT | mfa-env")
    except Refused as error:
        sys.exit(f"[local-prod] FAIL Clerk target guard: {error}")
