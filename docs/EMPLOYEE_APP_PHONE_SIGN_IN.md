# Employee app: sign in with a phone number

**Decision (Leon, Dec 12, 2026):** restaurant employees who have no email can still use the employee app. They sign up and sign in with their mobile phone number and a text-message code. Email sign-in keeps working for everyone else.

**How:** a phone-only employee signs in with their **phone number and a password they choose** (first factor), then **a text code to that phone** (second step). Payroll's server checks the number and password with Clerk and starts the sign-in; Clerk asks for the text code. Clerk itself never accepts the phone number as a way to sign in, which is what stops a text code from replacing the password (§4, §14, §15).

**Status:** built behind a per-company setting that is off by default (`employee_portal.phone_sign_in`), and it works only while `REQUIRE_MFA` is on (§4). Turning the setting on first tries a phone sign-up at Clerk and stops if it fails. It was rehearsed end to end on Clerk's development instance on Dec 18, 2026 (§11), not yet in production. Turn-on steps: `docs/runbooks/PHONE_SIGN_IN_TURN_ON.md`.

## 1. What exists today

- Sign-up (`POST /api/v1/employee/activation`, `EmployeeLinks::Activate`) checks the invite (an emailed link token or a printed code), date of birth and SSN last 4, then asks for an email. It creates a Clerk **invitation** for that email and sends the person to Clerk's sign-up. Clerk invitations take only an email address.
- The Clerk instance is invite-only (`docs/PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md`). Nobody can sign up to Clerk without an invitation, and every invitation is an email.
- `/auth/me` binds the new Clerk account to the pending Payroll login (`PayrollInvitation#bind_from_metadata`) using the invitation's public metadata: Payroll user id, a one-time nonce, the link id and invite generation. The employee half (`EmployeeLinks::Bind`) re-checks the link under lock.
- `User` requires an email, unique, for every login.
- Printed codes are created only by staff (`EmployeeLinks.require_code_issuer!`) and skip the email-match rule, because staff checked the person in person.

## 2. Sign-up for a phone-only employee

1. **The invite.** Staff print a sign-up code (unchanged), and hand over the sheet or the client manager reads that code aloud. **Only a staff-printed code can start a phone sign-up.** Staff checked the person in person, and a phone number proves nothing about who the employee is. A code a client created is refused (`phone_code_only`), and so is an emailed invite link: a person who got an email invite has an email and signs up with it.
2. **Step 1 (unchanged).** Code or link, date of birth, SSN last 4.
3. **Step 2.** Where the company allows it, the email step shows **Use my phone number instead** (not on an emailed invite link). The person enters a mobile number, **chooses a password** (typed twice, at least 8 characters; Clerk applies its own rules, including refusing breached passwords) and agrees to the terms. One request, the same rate limits and lockout as today. A missing password is refused before the invite check (`password_required`); a password Clerk refuses comes back with Clerk's reason (`password_rejected`), only after the check passed. The password goes to Clerk only: Payroll never stores it, and `passw` is filtered from logs.
   - **Allowed places are configuration, not code** (`config/phone_sign_in_regions.yml`, turned on by `PHONE_SIGN_IN_REGIONS`, default `US,GU`): the United States and Guam today. The Northern Mariana Islands (+1 670) is in the file but off until Clerk confirms it can text those numbers. A number from anywhere else is refused before the invite check (`phone_number_unsupported`, naming the allowed places), so it reveals nothing about the invite. Adding a country is a new entry in the file, the env value, and the same country on Clerk's SMS allowlist. Turning a region off only stops new sign-ups.
4. **The API** (`EmployeeLinks::ActivateByPhone`) runs the same shared check (`EmployeeLinks::Verify`), then:
   - refuses if the company's phone setting is off, `REQUIRE_MFA` is off, the company or its organization is a demo, or Clerk's settings aren't right (`ClerkPhoneSignInGuard`, §4) (`phone_sign_in_off`), or the invite isn't a staff-printed code (`phone_code_only`); only someone who already passed the check sees these;
   - answers `sign_in` (one generic message) when the phone already belongs to another Payroll login or the link already routes to an existing login;
   - creates the pending `portal_employee` login with `sign_in_phone_e164` and no email, or reuses this same person's earlier unfinished phone sign-up (closed with its link). A reused login is re-checked and reattached under its own lock, and turns active only together with its new Clerk user. If the link has a pending email sign-up, it moves to the phone only once Clerk confirms its invitation is closed (an accepted one answers `sign_in`), the same rule as changing the email on a retry; email and phone are never both on one login (a database check);
   - creates the Clerk user itself through the Backend API (`POST /v1/users` with the phone number, the chosen password, **no email**, `skip_user_requirement` because the instance requires an email of everyone else, and public metadata: Payroll user id, a one-time nonce, link id, invite generation, `payroll_sign_in: "phone"`), then **reserves that phone as the text-code second step** (`PATCH /v1/phone_numbers/{id}`, `reserved_for_second_factor: true`). If the reserve fails, the new Clerk user is deleted. A Backend API user doesn't need an invitation, so the instance stays invite-only for everyone else.
5. **The app** opens its own phone sign-in (§3) with the number filled in. The person enters the password they just chose, then the code Clerk texts. The code is the proof they hold the phone, the password the proof they chose it.
6. **`/auth/me`** binds the account. For a phone sign-up it checks, under the same locks as today: the Clerk user is the exact one Payroll created (`users.pending_clerk_user_id`), the nonce matches and hasn't expired, the link is still open on the same generation and still passes the phone rule, its one verified phone is the phone on file, it has a password and no email, social, web3 or username login, and the session finished its second step (§4). Then the link turns active, exactly as for email.

**Binding window: 1 hour.** A phone sign-up binds only within an hour of the last check that passed (`PayrollInvitation::PHONE_NONCE_LIFETIME`). After that, holding the phone alone (a SIM swap, a borrowed phone, a recycled number) can't finish someone's unfinished sign-up; the person passes the check again, which renews the window.

Retries:

- **Same phone:** the person is sent to sign in again, and a new nonce is written to the same Clerk user (a new hour). If nobody has signed in with it yet, the password they just chose replaces the earlier one (Clerk ends that user's other sessions); once someone has, the password stays theirs. No second Clerk user is made (if Clerk no longer has the first one, a new one is made).
- **Different phone:** the Clerk user Payroll made for the old phone is deleted and a new one made, **unless someone has already signed in with it** (Clerk's `last_sign_in_at`). Then a retry never replaces it: like an accepted email invitation, the sign-up finishes by signing in, or staff reset it. So someone else holding the code, date of birth and SSN last 4 can't swap the number under a person who is part-way through two-step setup.
- **Phone held by someone else's closed sign-up:** a phone sign-up that closed before anyone signed in (never bound) gives up its number to the next sign-up with it (`EmployeeLinks.release_closed_phone_sign_ups!`). The same person's closed sign-up is reused instead.
- **Phone taken in Clerk:** if the only holder is a phone sign-up Clerk user that Payroll made, older than 15 minutes, with no email, and no Payroll login is bound to it or pending on it, Payroll deletes it and tries once more. Otherwise the answer is `sign_in`.

## 3. Sign-in

The app's sign-in screen offers **Sign in with my phone number** where the company allows it. The shared address, where the employer isn't known yet, offers it (there and at sign-up) only once at least one live company has the setting on (`GET /api/v1/employee/phone_sign_in`). Until then employees see no change anywhere. Clerk's own form is unchanged and never takes a phone number.

1. The person types the number and password into our form, which posts them to `POST /api/v1/employee/phone_sign_in` (`EmployeeLinks::PhoneSignIn`). Only the employee app's own addresses may call it: a missing or different `Origin` is refused before anything is checked.
2. Payroll finds the login with that number, asks Clerk to check the password (`POST /v1/users/{id}/verify_password`), reads the Clerk account, and refuses unless it is exactly the shape §4 requires and isn't locked or banned. Then it asks Clerk for a **ticket**: single use, good for 60 seconds.
3. The browser gives Clerk the ticket. Clerk answers `needs_second_factor` with the text code as a choice (an authenticator app, if set up, is another). The browser code refuses to go on if the text code isn't offered.
4. The person enters the code, and Clerk opens the session.

**Every refusal about the number looks the same.** An unknown number, a wrong password, a locked Clerk account, a closed login (unless it's a rehired person's and a staff-printed code for it is open), a staff, client or email login, and a company that turned the setting off all get `phone_sign_in_failed`, after the same Clerk call (a number that can't sign in is checked against a Clerk user that doesn't exist). Refusals wait for the next full 1.5 seconds, because Clerk answers about 0.08 seconds faster for a user it doesn't have.

**Limits** (`PhoneSignInAttempts`). Clerk doesn't limit or lock these password checks, so Payroll does. Each limit is per clock hour and counted before the password is checked, the same for unknown numbers:

| What is counted | Tries an hour |
| --- | --- |
| One number from one network | 10 |
| One network, any number | 100 |
| One number, any network | 50 |
| Everyone together | 2,000 |
| A device that finished a sign-in with this number before, text code included | Its own 10, and none of the limits above |
| All such devices for one number | 50 |

A right password counts too and doesn't start a count over, because each one can send a text. Counts are per clock hour, so tries just before and just after the hour can add up to twice a limit.

- **Locking someone out isn't cheap.** With a plain limit of 10 per number, anyone who knew an employee's number could have blocked them for an hour with 10 guesses. Now one network can spend only 10 of a number's 50, so it takes five networks, every hour. Even then the phone the employee normally signs in on keeps working, because it has its own count. That device mark (`PhoneSignInDevice`, kept in the browser for 180 days) is signed, belongs to one number and opens nothing: the password and text code are still needed. Only a session that has passed the text code gets one (with `GET /api/v1/employee/links`), so someone who knows only the password can't collect marks. **Accepted:** someone who copies a mark from a person's device can use it to confirm that person's number, slowly, within the limits. **What remains:** someone using five or more networks can keep an employee from signing in on a *new* device.
- **The counts are shared by every server process** (Solid Cache, in the database), and simultaneous tries are counted one at a time (a lock on each count: without it, the first tries of an hour could all count as the first). If the store is down, can't count, or isn't a shared one in production, sign-in is refused with "try again in a minute". Email sign-in isn't affected.
- `Rack::Attack` also stops one network at 20 a minute and 100 per 15 minutes, before any of this. One network is one IPv4 address, or one IPv6 /56 (what a provider usually gives one customer).
- A request with no usable number or password, or over a limit, is refused at once, without the 1.5-second wait, so it can't tie up the server.

**The password** is used for one call to Clerk. It is never stored, and it is filtered from request logs, Sentry and audit rows; no job carries it. The ticket is returned only in the response body, and the browser sends it to Clerk in a request body, never in a URL.

Phone logins may add an authenticator app or a passkey later. Email users see no change.

## 4. Two-step sign-in: a password, then a text code

How the app enforces two-step sign-in (`MfaPolicy`, `MfaEnforceable`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`): with `REQUIRE_MFA=true`, every request needs the session claim `two_factor_enabled == true` and `fva[1] >= 0` (a second factor verified this session). Step-up actions need a second factor within 10 minutes.

**A phone-only employee's two factors are the password (knowledge) and a text code to their phone (possession).** That is two real factors only if Clerk never accepts a text code to the phone *instead of* the password: no text-code sign-in and no password reset by text. Otherwise a SIM swap alone would pass both steps. With Clerk's **phone sign-in off**, neither can be started from the phone at all (§15). The code checks, failing closed:

- **`ClerkPhoneSignInGuard`** reads the instance's own public sign-in settings (the Frontend API environment every browser loads, from `CLERK_ISSUER`). It passes only when the phone is **not** a sign-in identifier, has **no first factors** (no `phone_code`, no `reset_password_phone_code`), takes `phone_code` as a second factor, passwords are on, and (in production) sign-up is invite-only; a development instance, which staging and local use, may be open. A pass is cached for 2 minutes; a refusal or an unreadable answer isn't, and refuses. The answer is kept for the rest of the request, and it's asked before any row lock. A failing guard stops new phone sign-ups (`phone_sign_in_off`), binding, and every phone login's requests (`mfa_enrollment_required`). Email users are never checked.
- **`PhoneSignInReadiness`** tries the real thing, because settings alone passed while sign-up was broken (§14). It runs when someone turns the company setting on, and as `bin/rails phone_sign_in:check`. It makes one throwaway Clerk account exactly as a sign-up does (phone and password, no email; a fictional number, no text sent), then requires all of: the phone can be reserved for the second step; a sign-in and a password reset from the phone are both refused; a ticket stops at the text code, with nothing else offered; and a reset by text from that half-finished sign-in is refused. Then it deletes the account. Any other answer, including "too many requests", stops the setting from being saved and says why.
- **`PhoneSecondFactor`** reads the session's own Clerk user (Backend API) for a phone login (`User#phone_sign_in?`). It requires the **company's setting and employee app still on** (turning either off stops that company's phone logins at once, and turning it on lets them back in; with two employers, the second one turning it off closes only that job, `phone_login_allowed_at?`, for pay and time-only access alike, while the first, whose company the login belongs to, stops the login everywhere), a **password**, a **second step** (a phone reserved for it, normally the sign-in phone, or an authenticator app), **no phone that has stopped being kept for the second step**, the guard passing, and, on every check, **the shape the account was linked with**: its one verified phone is the login's, and it has no email, social, web3 or username login. An email added later would bring a password reset by email that skips the phone, so such an account is refused until staff replace the login. A pass is remembered for 5 minutes per session; a refusal or a Clerk error isn't, and a Clerk error refuses. A Clerk user read once in a request is reused for the rest of it (`Current.clerk_user_snapshots`), so the binding's check under the row lock never calls Clerk again.
- `MfaPolicy.required_for?` and `verified_second_factor?` are unchanged for everyone else. `MfaPolicy.verified_for?` adds `PhoneSecondFactor` for phone logins only. `MfaEnforceable`, `/auth/me`, cable tickets and the sign-up binding all use it.

**Phone logins always need their second step, whatever `REQUIRE_MFA` says.** `MfaPolicy.required_for?` is true for a phone login, and step-up always asks for its second factor (`step_up_level(user:)`, `recently_step_up_verified?(user:)`, including W-9 signing and reactivation). New phone sign-ups additionally **work only while `REQUIRE_MFA` is on** (`EmployeeLinks.phone_sign_in_allowed?`). Production runs with `REQUIRE_MFA=true`.

## 5. Recovery and changing phones

- **Lost phone, same number (new SIM or new handset):** sign in with the password, then the text code on the new SIM. Nothing for staff to do.
- **Forgotten password:** there is no "forgot password" by text (that would be the SIM alone, §4). Staff use **Replace phone login** below after checking who the person is in person, and the person signs up again, with the same number if they like (it is freed), and a new password.
- **Two-step reset** (`TwoStepSignInReset`, admin users page) is **refused for a phone login** (`phone_login_use_replace`). Resetting it would leave the password alone guarding the account until someone enrolled a new second step, and someone who knows the password could enroll their own first. Staff use Replace phone login, after an in-person check, instead.
- **New number before sign-up finished:** the person can simply sign up again with the new number (the old Clerk user is deleted), unless they already signed in with the old one. Otherwise staff use **Resend** or **Reset sign-up**, which delete the Clerk user made for the old number (Resend stops and tells staff if someone already signed in with it), and give a new printed code.
- **New number on an active login: Replace phone login** (Employee app panel, `EmployeeLinks::ReplacePhoneLogin`). Only an organization admin (the same people who can reset two-step sign-in), after a fresh second factor of their own, never in a Sign in as session. They check who the person is **in person** and give a reason.
  1. **Payroll first**, in one transaction under the lock order (company, login, link). It checks that the link is active, that the login signs in by phone and opens no other employer, and that a new invite could be issued (employee active, invite-ready, app address set). The other-employer check reads other companies' links through the database's own function, failing closed. Then it closes the login as `phone_login_replaced` with its Clerk ID and number cleared, so its sessions are refused at once and the number is free, and revokes the link.
  2. **Clerk, after commit:** end the old Clerk user's sessions and delete it. A failure there is logged and left alone. No login points at that Clerk user any more, so it opens nothing, and a later sign-up with the number removes it.
  3. **A fresh printed code**, as a normal invite. It can't route back to the old login, which has no Clerk ID. The person signs up again with the new number.
  A phone login that also opens another employer (or has an open invite there) is refused; Shimizu handles that rare case.
- Changing the number or adding an email from inside the app is not offered: the Profile phone section is hidden everywhere, and for a phone login the email, connected-account, username and web3 sections are hidden too. Clerk's own pages could still add one; the server then refuses that account (`PhoneSecondFactor`, §4).
- **Adding an email later:** not in this release. A phone-only employee who gets an email keeps the phone login.

## 6. SIM-swap risk and mitigations

The risk: someone convinces the carrier to move the employee's number to their SIM and then receives the sign-in codes.

- A SIM swap alone isn't enough: the password is still needed, and Clerk refuses to start a sign-in or a password reset from the phone (§15).
- Sign-up needs a staff-printed code, date of birth and SSN last 4, under the existing lockout. A swapped SIM doesn't give those.
- Every binding, sign-up start and refusal is audited (`employee_links#sign_up_started`, `#activated`, `authentication#clerk_identity_bound`, `#mfa_required_denied`).
- Bank changes and W-4 changes already need step-up (a fresh second factor) and staff review; a SIM swap can't pass step-up.
- Phone sign-ups are off whenever `REQUIRE_MFA` is off, and a phone login always needs its second step (§4), so there is no single-factor window.
- Staff can't be talked into a two-step reset over the swapped phone: a phone-only login's reset needs an in-person check (§5).

**Accepted residual: leftover Clerk users.** Revoking or expiring an unfinished phone sign-up clears Payroll's pointer but doesn't call Clerk; the unused Clerk user is removed the next time anyone signs up with that number (after 15 minutes), or by Resend or Reset sign-up. It can't sign in to anything: no Payroll login points at it and its nonce is gone.

**Accepted residual: phone squatting.** Clerk marks a Backend API phone verified, so someone who passed the check for *some* link (a staff-printed code, date of birth and SSN last 4) could start a phone sign-up with someone else's number. That blocks the real owner's own phone sign-up (`sign_in`) while the squatter's sign-up stays open (staff Revoke, Resend or Reset it; a closed one frees the number). The owner can't sign in to it either: it needs the squatter's password. Each start is audited with the number's last 4 digits.

**Staff and client logins aren't affected.** Clerk's phone sign-in stays off for everyone, so a phone on a staff or client account is only ever a second step.

## 7. How staff and client managers see it

The employee app status row (`EmployeeAppRollout#employee_status`) gains `sign_in_method` (`"phone"` or `"email"`) and `sign_in_phone_last4`. The Employee app panel shows **Signs in with phone ending 1234** for an active phone login. The full number is never shown there. The company setting appears on the client's operating profile as **Employees can sign in with a phone number**, off by default, Cornerstone staff only.

## 8. Clerk settings

Production needs **no sign-in setting changed**. The MFA rollout runbook already sets what this design needs; confirm it before turn-on:

| Setting | Needed | Why |
| --- | --- | --- |
| Phone → Sign-in with phone | **Off** | On, Clerk resets a phone-only account's password by text and won't reserve its phone (§14) |
| Phone → Sign-up with phone | On, or at least the phone attribute enabled | Clerk must accept a phone on an account. The instance is invite-only, so nobody signs up with one by themselves |
| Multi-factor → SMS verification code | On | The second step |
| Email → Require email address | On (unchanged) | Payroll creates phone accounts with `skip_user_requirement` |
| Username | Off (unchanged) | Not used |
| Password | On (unchanged) | The first step |
| Restrictions → Access mode | Invite-only (unchanged) | Also stops Clerk's sign-up form from saying a number is taken |
| SMS allowlist | United States and Guam | Same list as `PHONE_SIGN_IN_REGIONS`. Add a country here before adding it there |

`CLERK_ISSUER` must be set on every API service (it already is, for token verification); the guard and the live check use it.

## 9. Text-message cost and limits

- **Guam costs $0.10 a text** and the United States $0.01 (Clerk's SMS allowlist page, Dec 17, 2026). Northern Mariana Islands isn't listed there, so +1 670 stays off (`PHONE_SIGN_IN_REGIONS`) until Clerk confirms it can be texted and the price.
- Each sign-in sends one text (and one more for each "resend code"). At $0.10, an employee who signs in weekly costs about $0.43 a month, and a 40-person restaurant about $17. Authenticator codes and passkeys cost nothing.
- Limits: Clerk throttles code sends per phone number and per IP. Payroll's activation endpoint keeps its Rack::Attack limits and the 24-hour lockout after repeated failed checks; creating the Clerk user happens only after the check passes.

## 10. Invites by text message

**Recommendation: no text-message invites in this release.** Clerk's own SMS only sends verification codes; it can't send an invite with our link. Texting invites would mean a new SMS provider (Twilio or similar: an account, a registered 10DLC or toll-free number, carrier registration that takes weeks, opt-out handling, about $0.01 a message plus fees), new consent language, and a new path where a link travels by text. Printed codes cover the phone-only employees: staff print the sheet, and the manager hands it over or reads the code aloud. If texting invites becomes necessary later, it's a separate decision with its own provider review.

## 11. Rollout and rehearsal

1. Rehearse on the Clerk development instance and a local copy, with `REQUIRE_MFA` on: printed code → phone and password → text code → bound; sign out and in; a wrong password, a wrong code, and too many tries; step-up; the 1-hour window; Replace phone login, then sign up again; the company setting turned off and on; and an email employee and a staff user signing in as before, at 390 and 1280 pixels.
   **Passed on Dec 18, 2026** (Clerk development instance, a local copy of the app, `REQUIRE_MFA` on, throwaway accounts since deleted; no sideways scrolling at 390 or 1280 pixels):

   | Case | Result |
   | --- | --- |
   | Printed code, phone and password, text code, linked (390, 1280) | Passed |
   | Sign out and back in (390, 1280) | Passed |
   | Wrong password, unknown number | The same answer and wording, in 1.5-second steps |
   | Wrong code; too many | Explained each time; Clerk ends the attempt after 4, and the app asks for a new code |
   | 11 tries in an hour | The 11th is refused, the same for an unknown number; a forged `X-Forwarded-For` or device mark doesn't help; the employee's own phone still signs in |
   | A protected change 14 minutes after signing in | Asked for a new text code, then saved |
   | Text code entered after the 1-hour window | Not linked; repeating the sign-up check linked it. The screen says "The employee app isn't available right now", as for any login that isn't linked |
   | Replace phone login, then a new number | The old number stopped working and its Clerk account was deleted; the new one linked |
   | Company setting off, then on | Off: sign-in refused, the open session shut, the button gone within a minute. On: the same session worked again |
   | Shared address | No phone button until a company has it on, then sign-in works there |
   | Email employee (password and authenticator, 390 and 1280), staff user (1280) | Signed in as before |
   | Logs | No password or ticket. Phone numbers appear only in debug-level SQL, which production doesn't write (it logs at `info`) |

   The text codes were Clerk's test codes, so no real text was sent. The development instance's session tokens carry `{"two_factor_enabled": "{{user.two_factor_enabled}}"}`, as production's do (added Dec 17, 2026, and meant to stay). With it, an email and password login still signed in, and the app's own token check accepted it, reading the claim as `false`. Sign-in on staging itself couldn't be checked: its address didn't resolve.
2. Then follow `docs/runbooks/PHONE_SIGN_IN_TURN_ON.md`.

## 12. What the code changes

| Area | Change |
| --- | --- |
| Migration | `users.email` nullable; `users.sign_in_phone_e164` (unique, E.164, check constraint); `users.pending_clerk_user_id`; `users.sign_in_phone_verified_at`; checks that a login without an email is a `portal_employee` with a phone (or a closed, never-bound sign-up that gave its number up), and never has both. |
| `User` | Email optional only for a `portal_employee` with a sign-in phone; phone must be +1 E.164 and unique; never both an email and a sign-in phone (validation and check constraint), so an admin can't add an email that would skip the phone second-step rule. `phone_sign_in?`. |
| Setting | `employee_portal.phone_sign_in` (boolean, default off, per company, not a firm default), `CompanyFeatures#phone_sign_in?`, shown in the public tenant branding so the app knows to offer it. |
| Sign-up | `EmployeeLinks::ActivateByPhone`; activation controller accepts `phone` and answers `next: "sign_in_phone"`. |
| Clerk | `ClerkInvitationService#create_phone_user`, `.phone_summary`; `PayrollInvitation#start_phone_sign_up`; phone branch of `bind_from_metadata`. |
| Binding | `EmployeeLinks::Bind` uses the phone rule (`sign_up_phone_refusal`) for a phone login and skips the contact-email save. |
| MFA | `MfaPolicy.verified_for?`, `PhoneSecondFactor` (the account's shape and the company setting) and `ClerkPhoneSignInGuard` (the phone never starts a sign-in); applied only to phone logins (`MfaEnforceable`, `/auth/me`, cable tickets, binding). Phone logins always need a second step and second-factor step-up, whatever `REQUIRE_MFA` says. |
| Clerk | `create_phone_user` (with the password), `reserve_phone_for_second_factor`, `update_user_password`. |
| Sign-in | `POST /api/v1/employee/phone_sign_in`, `EmployeeLinks::PhoneSignIn`, `PhoneSignInAttempts`, `PhoneSignInDevice`, `AppUrl.app_origin?`; `ClerkInvitationService#verify_password`, `#create_sign_in_ticket`; `phoneSignIn.tsx`, `clerkPhoneSignIn.ts`. |
| Turn-on check | `PhoneSignInReadiness`, run by the operating profile save and `phone_sign_in:check`. |
| Printed sheet | Says an employee with no email can use a phone number, only where the company allows it. |
| Staff view | `sign_in_method` and `sign_in_phone_last4` on the employee app status row. |
| Two-step reset | In-person check only for a phone login; never removes its sign-in phone. |
| Resend | Deletes an unused phone sign-up's Clerk user, or stops with "already created their account" if someone signed in with it. |
| Clerk profile | The Profile phone section is hidden in every app. |
| Replace phone login | Staff action for a new number on an active phone login: in-person check, Clerk user removed, login closed and its number freed, new printed code. Deactivation reason `phone_login_replaced` (migration widens `users_deactivation_reason_check`). |
| Regions | `PhoneSignInRegions` + `config/phone_sign_in_regions.yml` + `PHONE_SIGN_IN_REGIONS`; the database only checks E.164. |
| Claim | A phone login adds another employer (or reactivates) only from a staff-printed code where that employer allows phone sign-in (`phone_code_only`, `phone_sign_in_off`). |
| Employee app | Step 2 "Use my phone number instead"; our own phone sign-in form, with the number filled in after sign-up. |

Not in this release: in-app phone change, adding an email to a phone login, text-message invites, phone sign-up on demo companies, phone sign-up in staging (the staging tester gate is email-based).

## 13. First Clerk probe (Dec 17, 2026), replaced

The first probe turned Clerk's phone sign-in on and reported that the password, text code and reset rules all held. Its test account also had an email, and the result holds only for accounts like that. §14 has what happens without one, §15 the design that came out of it.

## 14. Rehearsal (Dec 17, 2026): phone-only sign-up didn't work with Clerk's phone sign-in on

Rehearsed on the Clerk development instance with phone sign-in on, email not required and SMS two-step on, a local copy of the app, a fictional company and Clerk's test numbers. All development settings were put back afterwards; a before/after comparison showed no differences.

**What Clerk does with an account that has a phone and no email:**

| Step | Phone only (what Payroll creates) | Phone plus an email (the §13 probe) |
| --- | --- | --- |
| Reserve the phone for the second step | Refused: 400 `identification_update_failed`, "You cannot set your last identification as second factor." | Works |
| Reset the password by text | Works: code sent, new password set, signed in with no second step | Refused: `strategy_for_user_invalid` |

So for a phone-only account, whoever receives its texts can take it over. Payroll stops before that: when the reserve fails it deletes the Clerk user and the employee sees "Something went wrong on our end. Try again in a minute." Trying again never helps. The settings check passed, so nothing warned staff first.

**Cases:**

| Case | Result |
| --- | --- |
| Printed-code sign-up with phone, password and text code (390px, 1280px) | Failed, as above |
| Phone number already in use (390px, 1280px) | Passed: a plain refusal that doesn't say who has it |
| Number from an unsupported country (390px) | Passed: refused, naming the allowed places |
| Email employee: sign-up (390px), sign-in by email code (390px) and by password (1280px) | Passed, with `REQUIRE_MFA` off locally because the development instance lacks the `two_factor_enabled` session claim; with it on, the app asked for two-step setup |
| Staff sign-in (password, then authenticator) and printing a code | Passed, same local setting |
| Sign out and back in by phone, wrong code, the 1-hour window, Replace phone login then sign up again | Not run: each needs a working phone login |

The sign-up error, the printed sheet and the missing warning are fixed in the §15 change.

## 15. Choosing the design (Dec 17, 2026)

Probed on the Clerk development instance with throwaway accounts shaped like the real ones: Clerk's test numbers, **no real email**, and a fresh signed-out client for each attack.

- **B, placeholder email:** phone, password and an address nobody should read. Phone sign-in off.
- **C, username:** phone, password and an opaque username, with Clerk's username sign-in on. Phone sign-in off.
- **D, server-checked (chosen):** phone and password only. Phone and username sign-in off. Payroll checks the password and gives Clerk a one-use ticket.

| Test | B. Placeholder email | C. Username | D. Server-checked |
| --- | --- | --- | --- |
| Reserve the phone for the second step | Works | Works | Works |
| Password, then text code | Works | Works | Works |
| Start a sign-in from the phone, signed out | Refused | Refused | Refused (`form_param_format_invalid`) |
| Reset the password by text, signed out | Refused | Refused | Refused (same) |
| Reset by text from a half-finished sign-in | Not tested separately | Not tested separately | Refused (`strategy_for_user_invalid`) |
| Other ways to start | Email code and email reset, to the placeholder | Password only | None at Clerk |
| After the person makes the phone "not a second step" in account settings | Not tested | **A text reset then sets a new password and signs in, with no second step** | Nothing can start from the phone; Payroll gives no ticket |
| Adding an email later in account settings | Not tested | Not tested | Clerk allows an email reset, with the text code still asked; Payroll refuses the account |
| Removing the second step | Not tested | Allowed from account settings (see the row above on what follows) | Needs a fresh second step; deleting the last phone is refused |
| Can a stranger learn who is registered? | Not tested; likely if the address can be guessed | Yes: Clerk says whether a username exists | No: one answer and fixed timing |
| Limits on password guessing | Clerk's own (not exercised) | Clerk's own (not exercised) | Payroll's own: Clerk has none for server checks |
| Production settings to change | None | Username sign-in on | None |

**Why D and not C.** C was the first preference, and D keeps what made it attractive: phone sign-in stays off, no **Use phone** link appears for staff, and rollback is our own setting. But the username turned out to be unnecessary. The reserve works without one as long as phone sign-in is off, and turning username sign-in on is what opens C's two problems, the lookup and the text reset after unreserving. Our server must map the phone to an account in either case, because a browser that could do it would be the lookup we don't want. B depends for good on an address that must never be readable.

**What D costs.** Payroll now handles the password for the length of one request. It is filtered from logs and never stored. Payroll must also do the rate limiting and refuse locked accounts, because a ticket works on an account Clerk has locked.

**Other facts the code relies on:**

- With phone sign-in on, the reserve fails even for an account that has a username. The setting is the cause, not only the missing email.
- A ticket for an account whose phone isn't reserved signs in with **no** second step. So Payroll checks the account before making a ticket, and refuses the session afterwards too.
- **Tickets**, checked on accounts with only a phone and password: the ticket lasts 60 seconds (one used after 77 was refused, `ticket_expired_code`). A second use is refused (`sign_in_token_already_used_code`), and so is an altered one (`ticket_invalid_code`). The finished session belongs to the user it was made for. Before the text code there is no session, and entering the password again, an authenticator code, a backup code or an email code doesn't make one. Trying a ticket at Clerk's sign-up stopped at its bot check, so that path wasn't settled; it should make no difference, because the account already exists.
- After 4 wrong codes Clerk ends the attempt.
- In open access mode Clerk's sign-up form says whether a number is taken. In invite-only mode, which production uses, taken and free numbers get the same refusal.
- Changing the password or the phone in account settings asks for a fresh second step.

**Still unknown:** whether the *production* instance accepts the test numbers the turn-on check uses. If it doesn't, the check fails and the setting stays off.
