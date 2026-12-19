"""Session tokens for LOCAL_PROD_CLERK_MODE=stub, signed by the mirror itself.

Stub mode has no Clerk to sign in through, so nothing could call the API as
one of the managed identities. Instead the stub home is its own issuer:

- keys STATE: a new RSA key in STATE/clerk-stub/signing-key.pem (mode 600),
  and its public half in STATE/clerk-stub/public/.well-known/jwks.json, which
  Caddy serves at https://clerk-stub.cornerstone.localhost:8443. In stub mode
  only, up.sh sets CLERK_API_BASE to that origin, so the API's token verifier
  reads its keys there (stub mode refuses every Clerk host anyway).
- token STATE IDENTITY AZP [--ttl SECONDS]: a session token for one managed
  identity in STATE/clerk.json, shaped like Clerk's: the stub issuer, the
  identity's stub user id as sub, azp the origin it was issued for, and a
  second factor verified at sign-in (two_factor_enabled, fva [0, 0]).
  Printed on standard output, for a pipe; never logged.
- request STATE IDENTITY AZP METHOD URL [--company ID] [--link ID] [--json BODY]
  [--token-file PATH]: one HTTPS request with such a token (or a saved one),
  through the home's CA bundle. Prints "<status> <body>".
- activate STATE STAFF_ORIGIN API_ORIGIN OUTPUT.json: stub mode's
  activate_tenants: qa-admin turns Kitchen's employee app and web address on
  through the staff API (PATCH /api/v1/admin/employee_app_switch, the switch
  page's call) and leaves Catering off, then reads both back.

A purge or reset deletes the key with its home, so every token it signed
stops working. keys(), token() and open_url(), which every subcommand and
every importer (test/acceptance.py) goes through, refuse (Refused) unless the
home was built in stub mode and its own generated settings (env/common.env,
read with validated_env.py's strict grammar) say DEPLOYMENT_ENV=local and
LOCAL_CLERK_MODE=stub: the API accepts these tokens only under exactly those
two settings (ClerkTokenVerifier), and nothing here can mint one otherwise.
open_url() also sends a request only over https to *.cornerstone.localhost,
and never follows a redirect, so no token or device token can leave the
mirror on a later hop.
"""

import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

# Run with python3 -I, which leaves this directory off sys.path.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import validated_env  # noqa: E402  (reads files only)

STUB_ISSUER = "https://local-prod-stub.clerk.accounts.dev"
REASON = "Local mirror activation (ops/local-prod activate_tenants, stub mode): Kitchen employee app on for synthetic audits."
TURN_ON = ["employee_portal_enabled", "subdomain_enabled"]


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


class Refused(Exception):
    """A stub-mode precondition failed; nothing was minted or sent."""


def require_stub(state):
    try:
        with open(os.path.join(state, "clerk-mode"), encoding="utf-8") as handle:
            mode = handle.read().strip()
    except OSError:
        mode = ""
    if mode != "stub":
        raise Refused(f"stub_session.py: {state} is not a Clerk stub-mode home")
    common = os.path.join(state, "env", "common.env")
    settings = validated_env.parse(common) if os.path.isfile(common) and not os.path.islink(common) else {}
    if settings.get("DEPLOYMENT_ENV") != "local" or settings.get("LOCAL_CLERK_MODE") != "stub":
        raise Refused(f"stub_session.py: {common} does not say DEPLOYMENT_ENV=local and LOCAL_CLERK_MODE=stub; stub tokens exist only there")


def paths(state):
    base = os.path.join(state, "clerk-stub")
    return base, os.path.join(base, "signing-key.pem"), os.path.join(base, "public", ".well-known", "jwks.json")


def openssl(*args, data=None):
    return subprocess.run(["openssl", *args], input=data, capture_output=True, check=True).stdout


def key_id(key):
    modulus = openssl("rsa", "-in", key, "-noout", "-modulus").decode().strip().split("=", 1)[1]
    return bytes.fromhex(modulus), "stub-" + hashlib.sha256(bytes.fromhex(modulus)).hexdigest()[:16]


def keys(state):
    require_stub(state)
    base, key, jwks = paths(state)
    if os.path.exists(key) and os.path.exists(jwks):
        return
    os.makedirs(os.path.dirname(jwks), mode=0o700, exist_ok=True)
    old = os.umask(0o077)
    try:
        openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key)
    finally:
        os.umask(old)
    os.chmod(key, 0o600)
    modulus, kid = key_id(key)
    document = {"keys": [{"kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid, "n": b64url(modulus), "e": "AQAB"}]}
    with open(jwks, "w", encoding="utf-8") as handle:
        json.dump(document, handle)
    # Caddy serves the public directory; the key stays private to the home.
    os.chmod(os.path.dirname(jwks), 0o755)
    os.chmod(os.path.dirname(os.path.dirname(jwks)), 0o755)
    os.chmod(jwks, 0o644)


def identity_id(state, identity):
    with open(os.path.join(state, "clerk.json"), encoding="utf-8") as handle:
        ids = json.load(handle)["identities"]
    if identity not in ids:
        sys.exit(f"stub_session.py: no managed identity {identity} in clerk.json")
    return ids[identity]


def token(state, identity, azp, ttl=600):
    require_stub(state)
    _, key, _ = paths(state)
    _, kid = key_id(key)
    now = int(time.time())
    header = {"alg": "RS256", "kid": kid, "typ": "JWT"}
    claims = {"iss": STUB_ISSUER, "sub": identity_id(state, identity), "azp": azp, "sid": f"sess_stub{secrets.token_hex(8)}",
              "iat": now, "nbf": now - 10, "exp": now + ttl, "two_factor_enabled": True, "fva": [0, 0], "v": 2}
    signing_input = f"{b64url(json.dumps(header, separators=(',', ':')).encode())}." \
                    f"{b64url(json.dumps(claims, separators=(',', ':')).encode())}"
    signature = openssl("dgst", "-sha256", "-sign", key, "-binary", data=signing_input.encode())
    return f"{signing_input}.{b64url(signature)}"


MIRROR_HOST = re.compile(r"\A([a-z0-9-]+\.)*cornerstone\.localhost\Z")


class NoRedirects(urllib.request.HTTPRedirectHandler):
    """A redirect is returned to the caller as its 3xx, never followed."""

    def redirect_request(self, *_args, **_kwargs):
        return None


def check_destination(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "https" or not MIRROR_HOST.match(parsed.hostname or "") or \
            parsed.username is not None or parsed.password is not None:
        raise Refused(f"stub_session.py: refusing to send a stub token to {parsed.scheme}://{parsed.hostname}: only https://*.cornerstone.localhost")


def open_url(state, request, handlers=()):
    """The one way a request carrying a stub token (or a kiosk device token)
    leaves this process: a stub-mode home, https to the mirror, no redirects.
    A 3xx comes back as an HTTPError with its status. handlers is for tests."""
    require_stub(state)
    check_destination(request.full_url)
    context = ssl.create_default_context(cafile=os.path.join(state, "certs", "ca-bundle.pem"))
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=context), NoRedirects(), *handlers)
    return opener.open(request, timeout=60)


def call(state, bearer, method, url, company=None, link=None, body=None, origin=None, handlers=()):
    # A stub token goes only to the mirror itself, over TLS, on one hop.
    check_destination(url)
    headers = {"Authorization": f"Bearer {bearer}", "Accept": "application/json"}
    # A browser sends its page's origin; the employee API resolves the tenant from it.
    if origin:
        headers["Origin"] = origin
    if company:
        headers["X-Company-Id"] = str(company)
    if link:
        headers["X-Employee-Link-Id"] = str(link)
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with open_url(state, request, handlers) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, error.read()
    try:
        return status, json.loads(raw or b"null")
    except json.JSONDecodeError:
        return status, raw.decode(errors="replace")[:400]


# The staff API's company list has no fixture key; match it the way
# qa_browser.mjs's findCompany does.
KNOWN = {"harbor-finch-kitchen": ("harborfinch", "Harbor Finch Kitchen"),
         "harbor-finch-catering": ("harborfinch-catering", "Harbor Finch Catering")}


def find_company(companies, key):
    slug, name = KNOWN[key]
    return next((company for company in companies if (company.get("test_workspace_manifest") or {}).get("demo_fixture_key") == key
                 or company.get("subdomain_slug") == slug or company.get("name") == name), None)


def switches(body):
    return {entry["key"]: entry["on"] for entry in ((body or {}).get("data") or {}).get("switches", [])}


def activate(state, staff_origin, api_origin, output):
    bearer = token(state, "qa-admin", staff_origin)
    outcome = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "actor": "qa-admin", "mode": "stub", "companies": {}, "checks": []}

    def record(name, ok, detail=""):
        outcome["checks"].append({"name": name, "passed": bool(ok), "detail": detail})
        print(f"{'PASS' if ok else 'FAIL'}  {name}{f'  ({detail})' if detail else ''}")

    status, body = call(state, bearer, "GET", f"{api_origin}/api/v1/admin/companies", origin=staff_origin)
    companies = (body or {}).get("companies") or (body or {}).get("data") or [] if isinstance(body, dict) else []
    kitchen, catering = (find_company(companies, key) for key in ("harbor-finch-kitchen", "harbor-finch-catering"))
    record("qa-admin lists Kitchen and Catering through the staff API", status == 200 and kitchen and catering, f"HTTP {status}")
    if kitchen and catering:
        url = f"{api_origin}/api/v1/admin/employee_app_switch"
        state_now = switches(call(state, bearer, "GET", url, company=kitchen["id"], origin=staff_origin)[1])
        for key in TURN_ON:
            if state_now.get(key):
                continue
            saved, answer = call(state, bearer, "PATCH", url, company=kitchen["id"], body={"changes": {key: True}, "reason": REASON}, origin=staff_origin)
            record(f"Kitchen {key} turns on through the staff API", saved == 200,
                   f"HTTP {saved}" + (f": {answer.get('error')}" if isinstance(answer, dict) and answer.get("error") else ""))
            state_now = switches(call(state, bearer, "GET", url, company=kitchen["id"], origin=staff_origin)[1])
        outcome["companies"][str(kitchen["id"])] = {"fixture": "harbor-finch-kitchen", "switches": state_now}
        record("Kitchen reads back with its employee app and web address on", all(state_now.get(key) is True for key in TURN_ON))
        catering_now = switches(call(state, bearer, "GET", url, company=catering["id"], origin=staff_origin)[1])
        outcome["companies"][str(catering["id"])] = {"fixture": "harbor-finch-catering", "switches": catering_now}
        record("Catering reads back with its employee app off", catering_now.get("employee_portal_enabled") is False)
    outcome["passed"] = bool(outcome["checks"]) and all(check["passed"] for check in outcome["checks"])
    with open(output, "w", encoding="utf-8") as handle:
        json.dump(outcome, handle, indent=2)
    os.chmod(output, 0o600)
    return outcome["passed"]


def main(argv):
    parser = argparse.ArgumentParser(prog="stub_session.py")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("keys").add_argument("state")
    tok = sub.add_parser("token")
    tok.add_argument("state")
    tok.add_argument("identity")
    tok.add_argument("azp")
    tok.add_argument("--ttl", type=int, default=600)
    req = sub.add_parser("request")
    for name in ("state", "identity", "azp", "method", "url"):
        req.add_argument(name)
    req.add_argument("--company")
    req.add_argument("--link")
    req.add_argument("--json")
    req.add_argument("--token-file")
    act = sub.add_parser("activate")
    for name in ("state", "staff_origin", "api_origin", "output"):
        act.add_argument(name)
    args = parser.parse_args(argv)
    try:
        run(args)
    except Refused as error:
        sys.exit(str(error))


def run(args):
    require_stub(args.state)
    if args.command == "keys":
        keys(args.state)
    elif args.command == "token":
        print(token(args.state, args.identity, args.azp, args.ttl))
    elif args.command == "request":
        if args.token_file:
            with open(args.token_file, encoding="utf-8") as handle:
                bearer = handle.read().strip()
        else:
            bearer = token(args.state, args.identity, args.azp)
        status, body = call(args.state, bearer, args.method, args.url, company=args.company, link=args.link,
                            body=json.loads(args.json) if args.json else None, origin=args.azp)
        print(status, json.dumps(body))
    elif args.command == "activate":
        sys.exit(0 if activate(args.state, args.staff_origin, args.api_origin, args.output) else 1)


if __name__ == "__main__":
    main(sys.argv[1:])
