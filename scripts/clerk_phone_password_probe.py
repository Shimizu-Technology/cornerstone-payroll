#!/usr/bin/env python3
# Probes a Clerk DEVELOPMENT instance for docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §13:
# can one phone number be a password sign-in identifier and also the SMS
# second factor, with no text-code first factor?
#
#   CLERK_SECRET_KEY=sk_test_... CLERK_PUBLISHABLE_KEY=pk_test_... python3 -I scripts/clerk_phone_password_probe.py [--create]
#
# Without --create it only reads the instance's public sign-in settings. With
# --create it makes one throwaway user (Clerk's test number +1 201 555 0142,
# which is never texted), reserves the number for the second factor, starts a
# sign-in, tries the password, and deletes the user. Refuses live keys and
# never prints a key.
import base64, http.cookiejar, json, os, secrets, sys, urllib.parse, urllib.request, urllib.error

sk = os.environ.get("CLERK_SECRET_KEY", "")
pk = os.environ.get("CLERK_PUBLISHABLE_KEY", "")
if not (sk.startswith("sk_test_") and pk.startswith("pk_test_")):
    sys.exit("Set CLERK_SECRET_KEY and CLERK_PUBLISHABLE_KEY to a development instance (sk_test_/pk_test_).")
fapi = base64.b64decode(pk.split("_", 2)[2] + "==").decode().rstrip("$")

# One Clerk client across the Frontend API calls: its cookies (and the
# Authorization header Clerk returns to non-browser clients) carry the sign-in.
JAR = http.cookiejar.CookieJar()
OPENER = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(JAR))
CLIENT = {}

def call(method, url, body=None, headers=None, form=False):
    data = None
    h = {"User-Agent": "cornerstone-payroll-clerk-probe/1.0", **(headers or {})}
    if body is not None:
        if form:
            data = "&".join(f"{k}={urllib.parse.quote(str(v))}" for k, v in body.items()).encode(); h["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(body).encode(); h["Content-Type"] = "application/json"
    client_call = "/v1/client" in url
    if CLIENT.get("auth") and client_call:
        h["Authorization"] = CLIENT["auth"]
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with (OPENER.open if client_call else urllib.request.urlopen)(req, timeout=20) as r:
            if r.headers.get("Authorization") and client_call:
                CLIENT["auth"] = r.headers["Authorization"]
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b"{}")
        except Exception: return e.code, {}
B = {"Authorization": f"Bearer {sk}"}
api = "https://api.clerk.com/v1"

# 1. Instance settings as the frontend sees them.
st, db = call("POST", f"https://{fapi}/v1/dev_browser")
dbt = db.get("token") or db.get("id")
q = f"?__clerk_db_jwt={dbt}" if dbt else ""
st, env = call("GET", f"https://{fapi}/v1/environment{q}")
if st >= 300 or "user_settings" not in env:
    sys.exit(f"Couldn't read the instance settings (HTTP {st}).")
us = env.get("user_settings", {})
attrs = us.get("attributes", {})
pn = attrs.get("phone_number", {}); pw = attrs.get("password", {}); em = attrs.get("email_address", {})
print("reset password strategies:", [f for f in (us.get("first_factors") or []) if f.startswith("reset_password")] or "none listed",
      "| password settings:", us.get("password_settings", {}).get("allowed_special_characters") is not None)
print("phone_number:", {k: pn.get(k) for k in ("enabled","required","used_for_first_factor","first_factors","used_for_second_factor","second_factors","verifications","verify_at_sign_up")})
print("password:", {k: pw.get(k) for k in ("enabled","required")})
print("email:", {k: em.get(k) for k in ("enabled","required","used_for_first_factor","first_factors")})
print("sign_up mode:", us.get("sign_up", {}).get("mode"), "| mfa required:", us.get("sign_up", {}).get("mfa", {}) if isinstance(us.get("sign_up"), dict) else None)

if "--create" not in sys.argv:
    sys.exit(0)

# 2. Throwaway user: Clerk test number (never texted), random password.
phone = "+12015550142"
pwd = "Probe-" + secrets.token_urlsafe(18)
body = {"phone_number": [phone], "password": pwd, "skip_password_checks": True,
    "public_metadata": {"payroll_probe": "phone_password_sms_mfa"}}
# --with-email: for an instance that still requires an email (Clerk's test
# subaddress, never mailed). The phone questions don't depend on it.
if "--with-email" in sys.argv:
    body["email_address"] = ["phone-probe+clerk_test@example.com"]
st, u = call("POST", f"{api}/users", body, B)
print("create user:", st, (u.get("errors") or [{}])[0].get("code") if st >= 300 else "ok")
if st >= 300:
    print(json.dumps(u.get("errors"), indent=1)[:800]); sys.exit(0)
uid = u["id"]; pid = u["phone_numbers"][0]["id"]
try:
    # 3. Reserve that same phone for the second factor.
    st, p = call("PATCH", f"{api}/phone_numbers/{pid}", {"reserved_for_second_factor": True}, B)
    print("reserve for second factor:", st, (p.get("errors") or [{}])[0].get("code") if st >= 300 else {k: p.get(k) for k in ("reserved_for_second_factor","default_second_factor")})
    st, u2 = call("GET", f"{api}/users/{uid}", None, B)
    print("user after:", {"two_factor_enabled": u2.get("two_factor_enabled"), "primary_phone_is_it": u2.get("primary_phone_number_id") == pid,
        "phones": [{k: x.get(k) for k in ("reserved_for_second_factor","default_second_factor")} for x in u2.get("phone_numbers", [])]})
    # 4. What sign-in offers for that phone identifier.
    st, si = call("POST", f"https://{fapi}/v1/client/sign_ins{q}", {"identifier": phone}, form=True)
    resp = si.get("response", si)
    print("sign-in start:", st, (si.get("errors") or [{}])[0].get("code") if st >= 300 else
          {"status": resp.get("status"), "first_factors": [f.get("strategy") for f in resp.get("supported_first_factors") or []]})
    # Wanted: "password" and no "phone_code"; any "reset_password_phone_code"
    # means a text code alone can set a new password (possession only).
    if st < 300:
        sid = resp["id"]
        st, a = call("POST", f"https://{fapi}/v1/client/sign_ins/{sid}/attempt_first_factor{q}", {"strategy": "password", "password": pwd}, form=True)
        r = a.get("response", a)
        print("password attempt:", st, (a.get("errors") or [{}])[0].get("code") if st >= 300 else
              {"status": r.get("status"), "second_factors": [f.get("strategy") for f in r.get("supported_second_factors") or []]})
        if st < 300 and r.get("status") == "needs_second_factor":
            # Clerk's test numbers take the fixed code 424242 and are never texted.
            st, p2 = call("POST", f"https://{fapi}/v1/client/sign_ins/{sid}/prepare_second_factor{q}", {"strategy": "phone_code"}, form=True)
            print("prepare text-code second step:", st, (p2.get("errors") or [{}])[0].get("code") if st >= 300 else "sent")
            st, a2 = call("POST", f"https://{fapi}/v1/client/sign_ins/{sid}/attempt_second_factor{q}", {"strategy": "phone_code", "code": "424242"}, form=True)
            r2 = a2.get("response", a2)
            print("text-code second step:", st, (a2.get("errors") or [{}])[0].get("code") if st >= 300 else {"status": r2.get("status")})
    # Requirement (4): try a password reset by text code, and by email code
    # as the control, each from a fresh client (cookies cleared). Clerk's test
    # number and test email are never texted or mailed.
    for strategy, extra in (("reset_password_phone_code", {}), ("reset_password_email_code", {})):
        JAR.clear()
        CLIENT.clear()
        # A development instance ties the client to its dev browser token, so each try gets a new one.
        _, fresh = call("POST", f"https://{fapi}/v1/dev_browser")
        ftok = fresh.get("token") or fresh.get("id")
        rq = f"?__clerk_db_jwt={ftok}" if ftok else ""
        ident = phone if strategy == "reset_password_phone_code" else "phone-probe+clerk_test@example.com"
        st, rs = call("POST", f"https://{fapi}/v1/client/sign_ins{rq}", {"identifier": ident, "strategy": strategy, **extra}, form=True)
        rr = rs.get("response", rs)
        code = (rs.get("errors") or [{}])[0].get("code") if st >= 300 else None
        print(f"reset start ({strategy}):", st, code or {"status": rr.get("status"),
              "first_factors": [f.get("strategy") for f in rr.get("supported_first_factors") or []]})
        if st < 300 and rr.get("id"):
            st, pr = call("POST", f"https://{fapi}/v1/client/sign_ins/{rr['id']}/prepare_first_factor{rq}", {"strategy": strategy,
                **({"phone_number_id": pid} if strategy == "reset_password_phone_code" else {"email_address_id": (u.get("email_addresses") or [{}])[0].get("id", "")})}, form=True)
            print(f"reset prepare ({strategy}):", st, (pr.get("errors") or [{}])[0].get("code") if st >= 300 else "code sent (would allow a reset)")
finally:
    # 5. Clean up.
    st, _ = call("DELETE", f"{api}/users/{uid}", None, B)
    print("delete user:", st)
