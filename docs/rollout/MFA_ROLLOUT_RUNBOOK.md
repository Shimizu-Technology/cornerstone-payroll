# Two-step sign-in rollout runbook (gate G3)

**Who does this:** the owner (Clerk, Render and Netlify logins) with one recovery admin as the second pair of eyes.
**When:** after Clerk Pro is enabled and enrollment is ready (owner decision, Dec 4, 2026: Clerk prod strategies are already configured; Require MFA stays off and `REQUIRE_MFA` stays unset until the flip). Pick a weekend, not a payroll cutoff day, and not while anyone is mid-entry on a pay period.
**What it does:** turns on `REQUIRE_MFA=true` so **every** user must sign in with a second factor — **text-message codes (SMS)** by default plus **backup codes**, with an optional **passkey** (Face ID, Touch ID, Windows Hello, or fingerprint) added after text codes so people don't need a text each time (an authenticator app is also allowed as an optional alternative, never required or primary): Cornerstone staff, client users and employees. This reverses the earlier decision (D9) that employee-only users were exempt.
**Gate:** G3 in [the M4 build plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md). Clerk Pro is bought at this gate.
**Cost:** Clerk Pro $25/month, or $20/month billed annually ([Clerk pricing](https://clerk.com/pricing), checked 2026-11-25).

This repo is public. Do not write names, emails, tokens, instance secrets or backup codes into this file, a PR, a ticket or a chat. Record names, results and screenshots in the access-controlled evidence location and refer to people by role. Backup codes are a second factor, so they never go in the evidence location either: they stay with the account holder (for a test account, in its custodian's credential vault), and the evidence records only that recovery was verified.

**Turning it on is configuration only:** Clerk dashboard settings (Steps 1–3), then `REQUIRE_MFA=true` with the two evidence variables on every API service (Step 6). No code change or deploy of new code.

---

## 0. What the system does

### 0.1 While `REQUIRE_MFA` is off (MFA-ready mode, today)

Clerk production already has MFA strategies enabled (verified Dec 4, 2026: SMS, authenticator, backup codes, passkey sign-in with "Passkeys satisfy MFA", Guam on the SMS allowlist, and the `two_factor_enabled` session claim), while Clerk's **Require multi-factor authentication** is off and `REQUIRE_MFA` is unset. Users can enroll early, and everything else works without enforcing MFA yet:

| Area | Behavior with `REQUIRE_MFA` unset or false | Code |
|---|---|---|
| Sign-in | First factor only (password, Google or email code) for everyone. No MFA prompt, no `mfa_required` denials. | `MfaPolicy.required_for?` (`api/app/services/mfa_policy.rb`) |
| Step-up before sensitive actions | A fresh **first** factor within 10 minutes. The API's 403 says `level: "first_factor"`, so Clerk asks the person to re-enter their password or an emailed code. Nobody is sent to enrollment. | `MfaPolicy.recently_step_up_verified?`, `step_up_level`; `api/app/controllers/concerns/recent_verification.rb` |
| Which actions step up | Turning on any part of a company's employee app, setting demo early access, starting a view-only "Sign in as" (view-as), and the employee app's protected changes (profile edits, electronic-delivery consent, claiming or reactivating a link). Turning things off, ending early access and the demo kill switch never step up. | `employee_app_switch/update.rb`, `admin/employee_app_switches_controller.rb`, `view_as_grants_controller.rb`, `employee_portal/*` |
| View-as | Available (it no longer waits for `REQUIRE_MFA`); still needs `VIEW_AS_READY=true`, the RLS guard in `raise` and `CLERK_AUTHORIZED_PARTIES`. | `api/app/models/view_as_grant.rb` |
| Employee app switch readiness | The check "Two-step sign-in is required" shows **Not required yet** (status `waived`) for **every company, demo and live**, with the detail "Two-step sign-in isn't required yet; it will be turned on for everyone before real employees use the app." It doesn't block turning on. | `employee_app_switch/readiness.rb` (`mfa_check`) |
| `production:readiness` | The MFA lines below report **WARN** (advisory), not FAIL, with a detail saying MFA is intentionally off pending the Clerk Pro rollout. The run passes on them. The Clerk key itself must still be accepted. | `api/app/services/production_readiness.rb` (`mfa_check`, `clerk_backend_check`) |
| Employee service attestation | Its signed `service_checks_passed` covers only the four `employee_web:` checks, so intentionally-off MFA (and the payroll tax-table checks) never mark the employee service unhealthy. | `ProductionReadiness#employee_service_checks`, `employee_app_switch/service_attestation.rb` |

Because the switch doesn't block real companies while MFA is off, **turning MFA on before real employees use the app is a process step, not a system gate.** Schedule the flip before any live company's employee app is opened to its employees.

### 0.2 When `REQUIRE_MFA=true`

| Fact | Where |
|---|---|
| `REQUIRE_MFA` is parsed as a boolean (`1/true/t/yes/y/on`). Default is off. | `MfaPolicy.enabled?` |
| MFA is required for **every** user, every role, employees included. | `MfaPolicy.required_for?` |
| A session counts as verified only if the token has the claim `two_factor_enabled == true` **and** `fva[1] >= 0`. A new-device email code alone (`fva` like `[1,0]` with no claim) is refused. | `MfaPolicy.verified_second_factor?`; spec `api/spec/requests/mfa_enforcement_spec.rb` |
| Every Clerk-authenticated request runs `enforce_mfa!`, and so does the employee API. A route-enumeration spec fails if any Clerk route lacks it. | `concerns/clerk_authenticatable.rb`, `concerns/mfa_enforceable.rb`, `employee_portal/base_controller.rb`, `api/spec/routing/clerk_mfa_coverage_spec.rb` |
| A denial returns 403 and writes a `security` audit event `authentication#mfa_required_denied`. The code says what to do next: `mfa_enrollment_required` when the login has no second factor yet (the apps send it to set one up), `mfa_required` when it has one but this session didn't use it (sign in again). | `mfa_enforceable.rb`, `MfaPolicy.denial_body`, `MfaPolicy.record_denial!` |
| `GET /api/v1/auth/me` returns `200 {mfa_required: true, mfa_verified: false}` (not a 403) so the staff app can show its prompt. | `auth_controller.rb` |
| Step-up needs a fresh **second** factor (`level: "second_factor"`); an unenrolled session gets `mfa_enrollment_required`. "Fresh" is measured when the request arrives: `fva` plus the time since the token was issued (`iat`), rounded up, strictly under 10 minutes. A token without a usable `iat` doesn't count. | `recent_verification.rb`, `MfaPolicy.factor_age_minutes` |
| The switch readiness MFA check is a hard check again: Payroll web **and** the employee service must both report `REQUIRE_MFA` with recorded evidence. | `readiness.rb` (`mfa_check`) |
| WebSocket tickets are refused without a verified second factor. | `cable_ticket_service.rb`; `application_cable/connection.rb` |

**Verified production probe (Dec 4, 2026):** Clerk production has SMS, authenticator, and backup codes ON; passkey sign-in ON with **Passkeys satisfy multi-factor authentication** ON; session claim `{"two_factor_enabled": "{{user.two_factor_enabled}}"}`; Guam on the SMS allowlist; phone numbers optional / sign-in with phone OFF; **Require multi-factor authentication** OFF; and `REQUIRE_MFA` unset.

| Sign-in / step-up case | `fva` | `two_factor_enabled` | Result under `MfaPolicy` |
|---|---|---|---|
| Password only (no SMS/authenticator enrolled) | `[0, -1]` | `false` | Refused (`mfa_enrollment_required`) |
| Passkey only (no SMS/authenticator enrolled) | `[0, -1]` | `false` | Refused (`mfa_enrollment_required`), same as password-only |
| Passkey sign-in with SMS (or authenticator) enrolled | `[0, 0]` | `true` | Accepted |
| Fresh passkey step-up with SMS (or authenticator) enrolled | `[1, 0]` | `true` | Accepted |

**Takeaway:** a passkey counts as the second step **only** when the user also has text codes (or an authenticator app) set up. All user-facing copy and notices therefore instruct people to set up text codes first, then optionally add a passkey.

### 0.3 Readiness lines that touch MFA

`bundle exec rails production:readiness` (`api/lib/tasks/production_readiness.rake`):

| Check | MFA off | MFA on: passes when |
|---|---|---|
| `MFA enforcement has instance-bound evidence` | WARN | `CLERK_MFA_ATTESTED_INSTANCE_ID` looks like `ins_…` and `CLERK_MFA_EVIDENCE_REF` is present (one line, ≤ 500 bytes) |
| `Clerk Backend API accepts the configured key and matches MFA evidence` | PASS if the key works and the instance matches; WARN if the key works but the instance doesn't match yet; **FAIL if Clerk rejects the key** | `GET https://api.clerk.com/v1/instance` returns 200 and its `id` equals `CLERK_MFA_ATTESTED_INSTANCE_ID` |
| `Clerk session token includes the MFA enrollment claim` | PASS (not checked) | `CLERK_MFA_SAMPLE_TOKEN_FILE` points to a correctly signed session token issued in the last 15 minutes whose `two_factor_enabled` is a JSON boolean |
| `Pre-flip MFA check: Clerk session token includes boolean two_factor_enabled claim` | WARN until a valid sample token is supplied (then PASS) | Same sample-token test, run whether or not the flag is on, so the claim can be proved before the flip |

Judge by line, not exit code. The `2027 payroll tax tables are verified` line is a payroll-calendar check and is unrelated to MFA.

What the checks **cannot** see: whether Clerk actually has SMS text codes, backup codes, passkey MFA, and the Guam SMS allowlist enabled, or who has enrolled. `docs/PRODUCTION_READINESS_CHECKLIST.md` says so directly: the evidence reference is a human attestation of the Clerk dashboard state. Step 4 produces that evidence.

---

## 1. Preconditions

Do not start until every box is checked.

- [ ] **The MFA-ready code is deployed** on Payroll web, worker and the employee service (`MfaPolicy.recently_step_up_verified?` exists in the deployed commit).
- [ ] **Rehearsal done** on the separate Clerk development instance (never the instance serving production), with Clerk's **Require multi-factor authentication** on: an enrolled staff user passes (text code, and passkey after SMS enrollment); an unenrolled staff user and an unenrolled employee each get Clerk's set-up-two-step step during sign-in (or the app's prompt); a new-device email code alone or a passkey without SMS/authenticator enrolled is refused; backup-code sign-in passes; the employee app's **My info → Sign-in & security** page shows Clerk's Security section. Record where the evidence is.
- [ ] **Clerk production is live** and the owner can sign in.
- [ ] **Two recovery admins** exist for Payroll, each with: a Clerk dashboard login that has its own two-step sign-in, a Payroll staff account that works today, and the ability to reach the Render dashboard or a named person who can. (`docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md`; `docs/PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md`.)
- [ ] **Roster written down**, by role not name: active staff users, active client users, and employee logins by company. The Payroll user list is the source; Clerk shows who has signed in.
- [ ] **Notices sent** at least 48 hours before the flip using [MFA_ROLLOUT_NOTICE_TEMPLATE.md](MFA_ROLLOUT_NOTICE_TEMPLATE.md): the staff and client version, and the employee version for every company whose employee app is on. Name a support contact who is reachable all weekend, and tell each client's managers so they can help their employees.
- [ ] **Rollback values written** in the access-controlled record: current `REQUIRE_MFA`, `CLERK_MFA_ATTESTED_INSTANCE_ID` and `CLERK_MFA_EVIDENCE_REF` (all empty or unset today) on each of the three services, and the Clerk **Require multi-factor authentication** setting (off today).
- [ ] **Quiet period agreed:** no payroll run, check printing or import in progress, no one mid-edit. Anyone signed in when the flag flips is shown the enrollment prompt on their next request and loses unsaved form changes.
- [ ] **Baseline readiness saved:** run `bundle exec rails production:readiness` in a Render shell on Payroll web and keep the output. Expect the MFA lines as WARN (§0.3) and nothing new failing.

---

## 2. Ordered steps

Times are guides. The order is not.

### Step 1: Buy Clerk Pro (owner)

Why first: Clerk's MFA "requires a paid plan for production use, but you can try it for free in development mode" ([Clerk: sign-up and sign-in options](https://clerk.com/docs/guides/configure/auth-strategies/sign-up-sign-in-options)). The pricing table lists MFA as Hobby "No", Pro "Yes" ([Clerk pricing](https://clerk.com/pricing)).

1. Clerk Dashboard → the **production** application → **Billing** → upgrade to **Pro**. Choose monthly or annual.
2. Confirm the plan shows Pro. Do this at least a day before the flip so enrollment can happen (Step 5).

Buying Pro changes nothing for users by itself.

### Step 2: Check the session token claim (owner)

1. Dashboard → **Sessions** → **Customize session token** → **Claims**.
2. Make sure this entry is present next to any existing claims, then **Save**:

   ```json
   {
     "two_factor_enabled": "{{user.two_factor_enabled}}"
   }
   ```

   This is the template from `docs/PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md`. Clerk's shortcode table lists `{{user.two_factor_enabled}}` as a boolean, and a standalone shortcode keeps its type in the token, so it arrives as a JSON `true` or `false` ([Clerk JWT templates: shortcodes](https://clerk.com/docs/guides/sessions/jwt-templates#available-shortcodes); [customize session tokens](https://clerk.com/docs/guides/sessions/customize-session-tokens)). Do **not** wrap it in other text; an interpolated shortcode becomes a string and the app treats only a boolean `true` as enrolled.
3. Keep custom claims under about 1.2 KB (Clerk's guidance).
4. Clerk refreshes the session token about every 60 seconds, so the claim can lag a change by up to a minute.

**This step must be finished and verified (Step 4) before the flip.** If the claim is missing, nobody is "enrolled" as far as the API is concerned, and every user, including enrolled ones, is refused after the flip.

### Step 3: Verify strategies in Clerk (owner)

Dashboard → **User & authentication** → **Multi-factor** ([Clerk docs](https://clerk.com/docs/guides/configure/auth-strategies/sign-up-sign-in-options#multi-factor-authentication)), plus **Phone** and **Passkeys**. Verified on Clerk production on Dec 4, 2026; re-confirm before the flip and **Save** if changed.

| Setting | Value | Why |
|---|---|---|
| SMS verification code | **On** (Guam on SMS allowlist) | **Default second factor** (owner decision, Dec 4, 2026; replaces earlier "no SMS" plan). Confirm **Guam** is enabled on Clerk's SMS country allowlist. Note Pro SMS usage pricing ($0.01/message). |
| Phone numbers (first-factor sign-in) | **Optional; sign-in with phone Off** | Mobile numbers are collected for two-step verification codes, not as a primary sign-in identifier. |
| Backup codes | **On** | Single-use recovery. Clerk requires another strategy first; generated at the end of two-step enrollment ([MFA recovery](https://clerk.com/docs/guides/secure/mfa-recovery)). |
| Passkey sign-in & **Passkeys satisfy multi-factor authentication** | **On** | Optional convenience **after** setting up text codes (or an authenticator) so users can verify with Face ID, Touch ID, Windows Hello, or fingerprint instead of waiting for a text each time. Verified Dec 4, 2026: passkey-only without SMS/TOTP gives `fva [0,-1]` / `two_factor_enabled false` (refused), while passkey with SMS/TOTP enrolled gives `[0,0]` / `true` and fresh passkey step-up `[1,0]` / `true` (accepted by `MfaPolicy`). |
| Authenticator application (TOTP) | **On (optional)** | Allowed for anyone who prefers an authenticator app, but never presented as required or as the main path. |
| **Require multi-factor authentication** | **Off for now; turn it On in Step 6** | Everyone is required once enabled, so this instance-wide toggle matches the app's rule and is wanted at the flip: Clerk then walks an unenrolled user through setting up the second step during sign-in, on the staff and employee sites alike. (The earlier advice to keep it off existed only because employees were exempt.) Turn it on at the flip, not before, so the enrollment window (Step 5) happens on people's own time. |

Also confirm, under the same Clerk instance, that **User & authentication → Email → Sign-in with email → Email verification code** is on (cutover runbook). It is how people who sign in with Google pass the first-factor step-up while MFA is off.

**Device Trust (formerly Client Trust):** this Clerk setting emails a code on a new device for password sign-ins by users with no second factor ([Clerk Device Trust](https://clerk.com/docs/guides/protect/device-trust)). Leave it as it is. The API does not accept that email code as a second factor (spec `mfa_enforcement_spec.rb`), so it neither helps nor hurts enforcement. Expect some people on new devices to see two prompts after enrolling; see [§5](#5-known-gaps).

### Step 4: Verify on test accounts (owner or recovery admin)

Use dedicated test accounts that are not a real person's login: one staff account (for example a manager or accountant) and one employee login on a demo company (Harbor Finch).

1. Sign in on the production site. The app still lets you in (the flag is off).
2. Open the account settings: on Payroll, **Account & security** (`/app/account-security`); on the employee app, **My info → Sign-in & security** (`/security`). Go to **Security → Two-step verification → SMS code**, add the test mobile number, enter the texted code, and **save the backup codes in the test-account custodian's credential vault** (the password manager entry that holds that test account's login). Backup codes are a second factor: never put them in the evidence location, a screenshot, a ticket or a chat. The evidence records only that recovery was verified (for example "backup-code sign-in passed on <date>", Step 8 row 2).
3. Get a fresh session token and decode it **locally**. Do not paste it into a website. In the browser console on that site: `await window.Clerk.session.getToken({skipCache: true})`. Check:
   - `two_factor_enabled` is the JSON boolean `true`;
   - `fva` has two integers, for example `[3, -1]` right after a password sign-in.
4. Sign out, sign in again with the password **and** the texted SMS code. Fetch a token again: `fva[1]` must now be `>= 0` (for example `[1, 0]`).
5. On that same SMS-enrolled test account, add a **passkey** under **Security → Passkeys**, sign out, and sign back in with the passkey. Fetch a fresh token and confirm `two_factor_enabled: true` and `fva: [0, 0]` (and a fresh passkey step-up produces `[1, 0]` / `true`).
6. Repeat on a test account with **no** SMS/authenticator enrolled (including passkey-only if verified): the claim must be the JSON boolean `false` (not missing, not the string `"false"`), with `fva[1] == -1`.
7. Run readiness with a sample token. The pre-flip line works with the flag off, so no Render variable changes yet:

   ```bash
   umask 077
   # put the token from item 4 into a private file, then:
   CLERK_MFA_SAMPLE_TOKEN_FILE=/path/to/private-file bundle exec rails production:readiness
   rm -f /path/to/private-file
   ```

   `Pre-flip MFA check: Clerk session token includes boolean two_factor_enabled claim` must say `PASS`. For the full set, run once more with the flag on **for this shell only** (nothing changes on Render):

   ```bash
   REQUIRE_MFA=true \
   CLERK_MFA_ATTESTED_INSTANCE_ID=ins_xxxxxxxx \
   CLERK_MFA_EVIDENCE_REF=<non-secret reference> \
   CLERK_MFA_SAMPLE_TOKEN_FILE=/path/to/private-file \
   bundle exec rails production:readiness
   ```

   All four MFA lines must say `PASS`. Fetch the token no more than 15 minutes before running. To read the instance ID without printing the key: `curl -s -H "Authorization: Bearer $CLERK_SECRET_KEY" https://api.clerk.com/v1/instance | ruby -rjson -e 'puts JSON.parse(STDIN.read)["id"]'`. Keep tokens out of shell history, logs and retained evidence.

   If any line fails, stop and fix the Clerk setting. Do not proceed.

### Step 5: Enrollment window (everyone, before the flip)

Goal: as many people as possible enroll and save backup codes **before** `REQUIRE_MFA=true`. Enrolling early takes a few minutes. Enrolling after the flip works too: Clerk's set-up step (Step 6 turns it on) or the app's prompt walks them through it, but they are blocked until they finish.

**Where people enroll:**

- **Staff and client users:** Payroll → **Account & security** (`/app/account-security`), which embeds Clerk's account settings. Clerk's hosted Account Portal (`https://accounts.shimizu-technology.com/user`) also works; check it loads the Security section on a test account first.
- **Employees:** the employee app → **My info → Sign-in & security** (`/security`), which embeds the same Clerk settings with the company's branding. After the flip, an employee who hasn't enrolled sees **Add your phone to keep your pay secure**, whose **Set up now** opens the same page.

Order of enrollment:

1. **Recovery admins first.** Each adds their mobile number for text codes, saves backup codes in separate storage (a password manager entry or printed copy kept apart from the phone), optionally adds a passkey after text codes are set up, signs out, signs back in with the texted code (and passkey if added), and confirms `fva[1] >= 0` as in Step 4. Each then removes and re-adds their own factor once (or has the other admin reset it, §3.3) to prove recovery works.
2. **Cornerstone staff.**
3. **Client users.** Send the notice and offer a 10-minute call.
4. **Employees**, company by company, with the employee notice. Their manager is the first line of help.
5. Track a simple table by role and company: notified, enrolled, signed in with second factor. Clerk shows each user's enrolled methods under **Users → the user → Two step verifications**.

**Go/no-go for the flip:** both recovery admins verified, plus every staff user who runs payroll. Client users and employees who have not enrolled are not a blocker; they enroll at their next sign-in, with support on call. Anyone without a phone that receives text messages can use an optional authenticator app (such as a password manager's one-time-code feature) or ask support.

### Step 6: Flip (owner)

Do these together, within a few minutes:

1. In the Render dashboard, set the same values on **Payroll web**, **Payroll worker** and **the employee API** (`cornerstone-payroll-employee-api`, when it exists):

   | Variable | Value |
   |---|---|
   | `REQUIRE_MFA` | `true` |
   | `CLERK_MFA_ATTESTED_INSTANCE_ID` | the production instance ID (`ins_…`) read from Clerk in Step 4 |
   | `CLERK_MFA_EVIDENCE_REF` | a non-secret pointer to the access-controlled evidence (for example a folder and date): the dashboard screenshots of Step 3, the Step 4 results and the Step 5 recovery-admin checks |

   The evidence ref must be one line and at most 500 bytes. Save each service, then **Manual Deploy → Deploy latest commit** (or restart) so the new environment loads; confirm `/up` returns 200 with HSTS.
2. In Clerk: **User & authentication → Multi-factor → Require multi-factor authentication → On**. Save.

The employee API must get the values at the same time as Payroll web: it enforces sign-in for employees itself, and the switch readiness MFA check stays failed until both services report `REQUIRE_MFA` with evidence. The Clerk instance does not change in this rollout, so no JWKS cache clear is needed.

**Between item 1 and item 2** (Render is on, Clerk's toggle isn't yet), Clerk doesn't ask anyone to set up a second step at sign-in, so the app does. An unenrolled employee who signs in, or is already signed in, gets `403 mfa_enrollment_required` from the employee API and sees **Add your phone to keep your pay secure**, whose **Set up now** opens **Sign-in & security** (`/security`). That page works without the employee session, so they can enroll there and select **Done**; the app picks up the new setup and goes straight to **One more step to keep your pay secure**, where Clerk's "Verify it's you" prompt opens by itself. Unenrolled staff and client users get **Add your phone to keep payroll secure** on the login page (**Set up now** opens account settings on Security); when those close, the same verify prompt opens. An enrolled person whose session predates their second factor gets `mfa_required`: the prompt opens by itself on that screen (Clerk `second_factor` reverification sets `fva[1]`), with **Having trouble? Sign out and start over** as the fallback. Nobody needs to sign out. Nobody is stuck on a screen with no way to enroll, so the gap is safe, but keep it to minutes.

### Step 7: Readiness runs (owner or recovery admin)

In a Render shell on Payroll web, and again on the employee API, with a fresh token from the enrolled test account (as in Step 4 item 7):

```bash
umask 077
# token file as in Step 4
CLERK_MFA_SAMPLE_TOKEN_FILE=/path/to/private-file bundle exec rails production:readiness
rm -f /path/to/private-file
```

Expected: every MFA line `PASS`; they are hard FAILs now, no longer WARNs. On the employee API all four `employee_web:` lines must still pass. The `2027 payroll tax tables are verified` line is unrelated. Save the final `EVIDENCE {...}` line with the release evidence (it is safe to retain, per `docs/PRODUCTION_READINESS_CHECKLIST.md`).

Then open **Employee app switch** for a company in Payroll: "Two-step sign-in is required" must show **Passed**.

### Step 8: Verify allowed and denied sessions

Use real browsers (a private window each). Record the result of each row in the evidence location.

| # | Session | Expected |
|---|---|---|
| 1 | Test staff account, enrolled, signed in with password + SMS text code (and again with passkey after SMS enrollment) | App loads; `GET /api/v1/auth/me` has `mfa_required: true, mfa_verified: true`. |
| 2 | Same account, sign in with a backup code instead of a text code | App loads. (Burns that code; regenerate afterwards.) |
| 3 | Test staff account with **no** second factor (or passkey-only without SMS/authenticator), signs in fresh | Clerk asks it to set up the second step during sign-in. If a session somehow reaches the app, it shows "Add your phone to keep payroll secure" with the set-up steps; every other API route returns 403 `mfa_enrollment_required`, with one `authentication#mfa_required_denied` audit event. |
| 4 | Staff account that was signed in before the flip, with a new-device email code but no SMS/authenticator | Denied (`mfa_enrollment_required`). The email code is not accepted as a second factor. |
| 5 | A client user, enrolled | Loads on its client subdomain; company scope unchanged. |
| 6 | Employee test account (demo company), enrolled | Pay screens load after password + SMS text code (or passkey with SMS enrolled). |
| 7 | Employee test account with **no** second factor | Clerk's set-up step at sign-in; a pre-flip session sees **Add your phone to keep your pay secure** (→ Sign-in & security), and `/api/v1/employee/*` returns 403 `mfa_enrollment_required`. After enrolling there and selecting **Done**, the app shows **One more step to keep your pay secure** and opens Clerk's verify prompt; after the text code or passkey it opens pay without signing out. |
| 8 | Step-up: turn on a switch, start a view-as, or edit a phone number on the employee app | Clerk asks for the **second** factor (`level: "second_factor"` — text code or passkey when SMS/TOTP is enrolled), not a password. |
| 9 | Live updates (WebSocket) for an enrolled staff user | Connects; for a non-enrolled user the ticket request returns 403. |
| 10 | A deactivated user | Still refused, unchanged. |

Roll back (§3.4) if rows 1, 2 or 6 fail, or if a recovery admin cannot sign in.

### Step 9: After the flip

- [ ] Watch the support contact for the first day. Check `authentication#mfa_required_denied` events at the end of the first day. Repeats from one Clerk session, address, surface and reason within a minute are recorded once, so several rows for one person mean separate attempts; someone still denied after enrolling can select **Verify now**, or **Having trouble? Sign out and start over**.
- [ ] Fill in the "Clerk production identity and MFA" row of `docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md` with the date, operator, reviewer and evidence location (no secrets).
- [ ] Add a short line to the production-readiness evidence set noting the date, the commit, and the readiness result.
- [ ] Reset the Step 4 test accounts or keep them documented as test accounts. Do not leave test tokens on disk.

---

## 3. Recovery

### 3.1 Someone lost or replaced their phone

1. **They have backup codes:** sign in with password, choose "Use another method", enter one backup code. Then, in account settings (Payroll **Account & security**, or the employee app's **Sign-in & security**), update their mobile number for text codes (and add a passkey on the new device if desired) and **regenerate backup codes** ([Clerk MFA recovery](https://clerk.com/docs/guides/secure/mfa-recovery)). Each code works once.
2. **They have no backup codes:** an admin resets their two-step sign-in from Payroll's **Users** page (3.3). At their next sign-in Clerk asks them to set it up again on the new phone.
3. **They are still signed in on another device** (a session with `fva[1]` still fresh): they can update their mobile number or add another method from account settings there before they lose that session.

Employees ask their manager first; the manager contacts Cornerstone support, who confirms identity before an admin resets anything.

### 3.2 Backup codes

- Each is single-use. Clerk generates a set when text codes (or another second factor) are enrolled and the user can regenerate them from their profile.
- Store them apart from the phone. A password manager entry or a printed copy in a safe place both work. Never keep them only in a note on the same phone.
- Removing a user's last second factor makes Clerk delete their backup codes and disable MFA for that user. If they re-enroll, they get new codes.

### 3.3 Who can reset a user's two-step sign-in

Clerk has no self-service reset in the sign-in flow. Payroll admins reset it from inside Payroll; the Clerk Dashboard is the fallback.

**In Payroll (primary path)**

- **Who:** super admins and organization admins (today the owner and the second admin), for the staff, client and employee app logins they can already manage on **Users**. Organization admins see only their own firm's logins and never a super admin's. Nobody can reset their own two-step sign-in this way; ask the other admin, or use the Dashboard. Because of this, only a super admin can make someone an organization admin (or super admin), or take the role away.
- **How:** **Users** → the person → **Reset two-step sign-in**. The dialog first reads what they have set up right now from Clerk (text codes, authenticator app, backup codes, passkeys and open sign-ins); **Check again** reads it again. What you were shown is good for 5 minutes, for you and that person in their current organization only. Before recording the reset, and again right before the first change in Clerk, Payroll reads their setup again and goes ahead only if Clerk shows the same factors and the same revision (Clerk's `updated_at` for the user, plus the IDs and timestamps of their phone numbers and passkeys). A re-enrolled phone or passkey changes its ID, so it counts as a change. A replaced authenticator app counts as a change whenever Clerk moves the user's `updated_at`, which it did in our tests; Clerk doesn't document that guarantee, so treat the check as certain for factor categories, phones and passkeys and as best effort for an authenticator swap. If anything changed, or the 5 minutes are up, nothing changes and the dialog shows their current setup to confirm. The limit: Clerk has no "remove only if unchanged" call, and its MFA reset removes text codes, the authenticator app and backup codes together. A factor set up in the fraction of a second between Payroll's last read and that call would be removed too, and the read-back afterwards shows what's left. It asks how you checked who they are (**a phone call to a number already on file** or **in person**) and for a tick confirming it wasn't by email or text alone. **Sign them out everywhere** is ticked by default; leave it ticked when a phone was lost or stolen. Then Clerk asks you for your own fresh second factor (a text code or passkey), even while `REQUIRE_MFA` is off. Payroll also asks Clerk that your own sign-in is still live, once before it starts and again right before the first change in Clerk; a session that was signed out or revoked, or one Clerk can't confirm, can't reset anyone.
- **What it does:** removes their text-code and authenticator-app setup with their backup codes (Clerk Backend API `DELETE /v1/users/{id}/mfa`), deletes every passkey (`DELETE /v1/users/{id}/passkeys/{passkey_id}`; Clerk emails them about each one), and with sign-out on ends every active and pending session (`/v1/sessions?user_id=…&status=active` and `status=pending`, dropping a session whose own status is different, because Clerk's `pending` filter lists every session; then `POST /v1/sessions/{id}/revoke` for each, carrying on past one that fails, then a fresh listing to confirm each one; a session whose revoke failed is also read by its ID, and is reported as ended only if Clerk shows it ended, otherwise as still signed in or couldn't confirm). Sign-out runs even when there's nothing left to remove. "Signed out" means every sign-in Payroll found was ended; a brand-new sign-in that starts while the confirming listings run can be missed, so after a lost or stolen phone, run **Sign them out everywhere** once more a minute later. Then it reads the account back.
- **Sign them out everywhere** is also its own button, without the identity questions. It does the same sign-out, reports each sign-in, and is always safe to run again.
- **Result:** the dialog lists text codes, the authenticator app, backup codes and passkeys separately, each as removed, still set up, or couldn't confirm (a missing or garbled answer from Clerk is never counted as removed), plus each sign-in that was or wasn't ended. A reset is one shot; Payroll never repeats one on its own. If anything didn't finish, or the answer never came back, the dialog offers **Check again** (reads their setup now), **Sign them out everywhere**, and **Reset again**, which shows their current setup and waits for you to confirm it before it runs. Then tell the person to sign in again. While `REQUIRE_MFA` is on, Payroll walks them through setting up text codes; while it's off, they can set it up again from their account settings.
- **Record:** before changing anything, each reset writes a `users#two_step_reset_requested` security event (who, for whom, their organization, the identity-check method, the sign-out choice and what was set up); afterwards it writes a `users#two_step_reset` event with each factor's result and the sign-out result. Sign them out everywhere on its own writes `users#sign_out_everywhere_requested` and `users#signed_out_everywhere` the same way. Each pair carries one operation ID and is filed under the person's organization as read when the first event is written. If the first event can't be written, nothing changes; if the second can't, the dialog says the reset may have partly run. No codes or secrets are stored.
- **Not available:** in staging (use the Dashboard there), while using **Sign in as**, or for a login that hasn't accepted its invitation yet.
- **Someone with nothing set up:** with **Sign them out everywhere** ticked, the reset still ends their sessions and removes nothing. With it unticked, Payroll says there's nothing to reset and changes nothing.

**In the Clerk Dashboard (fallback)**

Use this when Payroll can't reach Clerk, a step didn't finish, both admins are locked out of Payroll, or the person isn't a Payroll user.

- **Who:** the two recovery admins, because they hold Clerk dashboard access.
- **How:** Dashboard → **Users** → the user → **Two step verifications** → the menu next to **SMS code** (or **Authenticator app**, if they used one) → **Remove method**. There is no "reset all" button, and backup codes have no remove option (Clerk deletes them with the last factor). If a device was lost or stolen, also remove any passkey tied to that device. The Backend API alternative is `users.disableUserMFA(userId)` ([MFA recovery](https://clerk.com/docs/guides/secure/mfa-recovery)).
- **A Dashboard reset does not sign out existing sessions.** If the account may be compromised, also end its sessions (Users → the user → Sessions) before the person re-enrolls.
- **Log it by hand:** who, when, and how identity was checked (no secrets), since the Dashboard path writes no Payroll audit event.

**Either way**

- **Before resetting,** verify identity out of band: call back on a number already on file or speak in person; never reset on an email or text alone.
- **The two recovery admins reset each other.** That is why both must have separate Clerk logins, separate backup codes and a working second factor before the flip. If both are locked out, use the break-glass in 3.4.

### 3.4 Rollback and break-glass (no data is lost)

> **Blast radius (G-20 live-client fail-closed gate):** In production (`DEPLOYMENT_ENV=production`), setting `REQUIRE_MFA=false` now immediately closes **every live (non-demo) client's** employee app, employee activation/sign-up, View-As support sessions (both client and employee views), new employee invitations, and employee pay-stub posting (`403 employee_app_unavailable` on web/API requests, with a calm retryable message and no session/link loss). Staff payroll paths and demo companies remain available, and staff can still end an active View-As grant (`DELETE /api/v1/auth/view_as`). Plan to notify affected live clients before rolling back MFA, and keep `REQUIRE_MFA=false` only as long as necessary to recover staff access.

Neither setting writes payroll data, and enrolled factors stay in Clerk. Undo **both**: Clerk's toggle alone would still force enrollment at sign-in, and `REQUIRE_MFA` alone would still refuse unverified sessions.

1. Clerk: **Require multi-factor authentication → Off**. Save.
2. Render → Payroll web, worker and the employee API: set `REQUIRE_MFA=false`.
3. Redeploy or restart each. Within a couple of minutes staff and clients sign in with their first factor again, and the system is back in MFA-ready mode (§0.1): step-up asks for a password or email code, the switch shows two-step sign-in as **Not required yet**, and the readiness MFA lines are WARNs. Live-client employee app, View-As, employee invitations, and pay-stub posting stay failed closed until `REQUIRE_MFA=true` is restored on all three services.
4. Leave `CLERK_MFA_ATTESTED_INSTANCE_ID` and `CLERK_MFA_EVIDENCE_REF` in place or clear them; either is safe.
5. Fix the cause (3.3 for a locked user, Step 2 for a missing claim, Step 3 for strategy settings), then repeat from Step 4.
6. Do not downgrade Clerk Pro or delete the instance during an incident. The cutover runbook keeps the production instance intact for investigation.

Roll back immediately if: a recovery admin cannot sign in; enrolled users are refused (probably a missing or string-typed `two_factor_enabled` claim); or the readiness MFA lines fail after the flip.

---

## 4. Impact by group

| Group | Required? | Before the flip | After the flip | What they do |
|---|---|---|---|---|
| **Cornerstone staff** (super admin, org admin, admin, manager, accountant) | Yes | Add mobile number for text codes + save backup codes (plus optional passkey) in the window (Account & security). | Sign in with password or Google + texted code, or use a passkey (once text codes are set up). Step-up asks for a fresh text code or passkey. | Follow the staff notice. Recovery admins go first. |
| **Client users** (role client) | Yes | Enroll from the notice. | Same as staff, on their client address. | Notice plus a short call. |
| **Employees** (`employee`, `portal_employee`) | **Yes** | Enroll from the employee notice (My info → Sign-in & security). | Sign in with password, Google, or email code + texted code, or use a passkey (once text codes are set up). Protected changes ask for a fresh text code or passkey. | Employee notice; their manager helps first. |
| **Dual-role users** (staff or client with an employee link) | Yes, everywhere | Enroll like staff. One enrollment covers both sites. | Same as staff. | Staff notice. |
| **New invited users** after the flip | Yes | n/a | Clerk asks them to set up the second step during their first sign-in. | Add one line to invitation emails. |

Notes:

- Google sign-in does not skip the second factor. Only sessions with the claim `two_factor_enabled == true` and a verified second factor pass.
- Practice-company, demo and other special accounts are required too. List them in the roster.
- Existing browser sessions are not cut off by the flip alone, but their next API request returns 403 and the app shows its prompt.

---

## 5. Known gaps

| # | Gap | Severity | Effect | Suggested follow-up |
|---|---|---|---|---|
| 1 | **Enrolling probably does not refresh an existing session.** The check needs `fva[1] >= 0`, which Clerk sets when a second factor is used. Someone who enrolls from inside a pre-flip session may need to sign out and in. Confirm in the rehearsal. | Medium | A new enrollee is blocked and confused after doing everything right. | Confirmed in production (Dec 2026): the session stays at `fva[1] = -1`. Both apps now open Clerk's `second_factor` reverification on the same session right after setup (staff: when account settings close; employee: on return from Sign-in & security). That reverification is the same one step-up actions already rely on to set `fva[1]`; confirm it on a real phone after deploy. |
| 2 | **Clerk's set-up step on our sign-in forms.** With Clerk's Require MFA on, the embedded `<SignIn>` (staff `Login.tsx`, employee `ClerkAuth.tsx`, both `routing="hash"`) must show Clerk's set-up step for an unenrolled user. | Medium | If it doesn't, unenrolled users land on the app's own prompt instead, which still works. | Rehearse on the development instance (precondition). |
| 3 | **Invited users who have not enrolled can't reach the bind step until they do.** | Low | Their first visit includes the set-up step. | Add a line to invitation emails and the notice. |
| 4 | **Readiness checks the attestation, not the provider.** It cannot tell whether SMS, passkey, and backup-code settings are on in Clerk or who has enrolled. | Low–medium | The roster in Step 5 is manual. | Show enrolled/not enrolled in the staff user list from `two_factor_enabled`. |
| 5 | **Mid-session flip drops unsaved work.** The first 403 swaps the app to the prompt. | Low | Anyone mid-form loses it. | Procedural: quiet period. |
| 6 | **Two-prompt experience on new devices.** Device Trust's email code and the text-message code can both appear; the app ignores the email code for enforcement. | Low | Confusing but safe. | Mention in the notices. |
| 7 | **Live-client employee app fails closed when MFA is off (G-20).** While `REQUIRE_MFA` is off in production (`DEPLOYMENT_ENV=production`), every live (non-demo) company's employee app, View-As support view, employee invitations, and pay-stub posting fail closed (`403 employee_app_unavailable`). Demo companies under an approved early-access window are unaffected. | Guarded | Turning `REQUIRE_MFA=false` in an incident takes down live employee-app paths until MFA is restored (see §3.4 blast radius). | Keep `REQUIRE_MFA=true` on all three production services (staff web, worker, employee API) whenever live clients use the employee app. |
| 8 | **AIRE is out of scope.** This runbook covers Payroll only; AIRE uses its own Clerk setup and `REQUIRE_MFA`. | Info | No change to AIRE. | Separate runbook when AIRE is scheduled. |

---

## 6. Evidence to keep (private location, referenced by `CLERK_MFA_EVIDENCE_REF`)

- Clerk plan page showing Pro, and the Multi-factor / Phone / Passkeys pages showing SMS on (Guam on the SMS allowlist), backup codes on, passkey sign-in + **Passkeys satisfy multi-factor authentication** on, authenticator optional on, phone sign-in off, and **Require multi-factor authentication** on (after Step 6).
- The Customize session token claims page.
- Step 4 results for the enrolled and not-enrolled test accounts, staff and employee (decoded claim values only, no tokens).
- The Step 5 table (counts by role and company: enrolled, signed in with second factor).
- Final `EVIDENCE {...}` lines from Step 7 (Payroll web and the employee API) and the Step 8 result table.
- The recovery-admin exercises (3.3).

## Sources

- Repo: [M3 plan](../MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md), [M4 plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md), [identity cutover runbook](../PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md), [operator and recovery acceptance](../OPERATOR_AND_RECOVERY_ACCEPTANCE.md), [production readiness checklist](../PRODUCTION_READINESS_CHECKLIST.md), [M4 employee platform runbook](M4_EMPLOYEE_PLATFORM_RUNBOOK.md), [employee app switch](M4_EMPLOYEE_APP_SWITCH.md).
- Clerk (checked 2026-11-25): [pricing](https://clerk.com/pricing), [sign-up and sign-in options](https://clerk.com/docs/guides/configure/auth-strategies/sign-up-sign-in-options), [MFA recovery](https://clerk.com/docs/guides/secure/mfa-recovery), [customize session tokens](https://clerk.com/docs/guides/sessions/customize-session-tokens), [JWT template shortcodes](https://clerk.com/docs/guides/sessions/jwt-templates), [session tokens (`fva`)](https://clerk.com/docs/guides/sessions/session-tokens), [reverification](https://clerk.com/docs/guides/secure/reverification), [Device Trust](https://clerk.com/docs/guides/protect/device-trust).
- Clerk's docs do not say whether a Device Trust email code writes `fva[1] = 0` for a user with no second factor. The API refuses that case regardless (spec `mfa_enforcement_spec.rb`). Re-check on the development instance in the rehearsal.
