# Employee app: sign in with a phone number

**Decision (Leon, Dec 12, 2026):** restaurant employees who have no email can still use the employee app. They sign up and sign in with their mobile phone number and a text-message code. Email sign-in keeps working for everyone else.

**How (lead, Dec 17; confirmed on Clerk's development instance only for an account that also has an email, §13 and §14):** a phone-only employee signs in with their **phone number and a password they choose** (first factor), then **a text code to that phone** (second step). That is two real factors on one phone, like email users, with no authenticator app needed.

> **Not ready to turn on (rehearsed Dec 17, 2026).** Phone sign-up fails for an employee with no email. Clerk won't reserve a phone for the second step when it is the account's only identifier, and it will reset that account's password by text. Payroll refuses to create the login, so nothing unsafe is made, but nobody can sign up by phone. Sections 2 to 4, 6 and 8 describe the intended design; §14 has what was found and the choices. Don't apply §8 to production until that is settled. Turn-on steps: `docs/runbooks/PHONE_SIGN_IN_TURN_ON.md`.

**Status:** built behind a per-company setting that is off by default (`employee_portal.phone_sign_in`), and it works only while `REQUIRE_MFA` is on (§4). The migration (`20261217120000`) was checked against a production schema copy after the Oregon cutover. Nothing changes for any company until staff turn the setting on, and the Clerk dashboard changes in §8 are applied first.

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
   - **Allowed places are configuration, not code** (`config/phone_sign_in_regions.yml`, turned on by `PHONE_SIGN_IN_REGIONS`, default `US,GU,MP`): the United States, Guam and the Northern Mariana Islands today. A number from anywhere else is refused before the invite check (`phone_number_unsupported`, naming the allowed places), so it reveals nothing about the invite. Adding a country is a new entry in the file, the env value, and the same country on Clerk's SMS allowlist. Turning a region off only stops new sign-ups.
4. **The API** (`EmployeeLinks::ActivateByPhone`) runs the same shared check (`EmployeeLinks::Verify`), then:
   - refuses if the company's phone setting is off, `REQUIRE_MFA` is off, the company or its organization is a demo, or Clerk would take a text code as a first factor (`ClerkPhoneSignInGuard`, §4) (`phone_sign_in_off`), or the invite isn't a staff-printed code (`phone_code_only`); only someone who already passed the check sees these;
   - answers `sign_in` (one generic message) when the phone already belongs to another Payroll login or the link already routes to an existing login;
   - creates the pending `portal_employee` login with `sign_in_phone_e164` and no email, or reuses this same person's earlier unfinished phone sign-up (closed with its link). A reused login is re-checked and reattached under its own lock, and turns active only together with its new Clerk user. If the link has a pending email sign-up, it moves to the phone only once Clerk confirms its invitation is closed (an accepted one answers `sign_in`), the same rule as changing the email on a retry; email and phone are never both on one login (a database check);
   - creates the Clerk user itself through the Backend API (`POST /v1/users` with the phone number, the chosen password, and public metadata: Payroll user id, a one-time nonce, link id, invite generation, `payroll_sign_in: "phone"`), then **reserves that phone as the text-code second step** (`PATCH /v1/phone_numbers/{id}`, `reserved_for_second_factor: true`). If the reserve fails, the new Clerk user is deleted. A Backend API user doesn't need an invitation, so the instance stays invite-only for everyone else.
5. **The app** opens Clerk's sign-in with the phone filled in. The person enters their password; Clerk texts a code to the phone (the second step); the person enters it. The code is the proof they hold the phone, the password the proof they chose it.
6. **`/auth/me`** binds the account. For a phone sign-up it checks, under the same locks as today: the Clerk user is the exact one Payroll created (`users.pending_clerk_user_id`), the nonce matches and hasn't expired, the link is still open on the same generation and still passes the phone rule, its one verified phone is the phone on file, it has a password and no email, social, web3 or username login, and the session finished its second step (§4). Then the link turns active, exactly as for email.

**Binding window: 1 hour.** A phone sign-up binds only within an hour of the last check that passed (`PayrollInvitation::PHONE_NONCE_LIFETIME`). After that, holding the phone alone (a SIM swap, a borrowed phone, a recycled number) can't finish someone's unfinished sign-up; the person passes the check again, which renews the window.

Retries:

- **Same phone:** the person is sent to sign in again, and a new nonce is written to the same Clerk user (a new hour). If nobody has signed in with it yet, the password they just chose replaces the earlier one (Clerk ends that user's other sessions); once someone has, the password stays theirs. No second Clerk user is made (if Clerk no longer has the first one, a new one is made).
- **Different phone:** the Clerk user Payroll made for the old phone is deleted and a new one made, **unless someone has already signed in with it** (Clerk's `last_sign_in_at`). Then a retry never replaces it: like an accepted email invitation, the sign-up finishes by signing in, or staff reset it. So someone else holding the code, date of birth and SSN last 4 can't swap the number under a person who is part-way through two-step setup.
- **Phone held by someone else's closed sign-up:** a phone sign-up that closed before anyone signed in (never bound) gives up its number to the next sign-up with it (`EmployeeLinks.release_closed_phone_sign_ups!`). The same person's closed sign-up is reused instead.
- **Phone taken in Clerk:** if the only holder is a phone sign-up Clerk user that Payroll made, older than 15 minutes, with no email, and no Payroll login is bound to it or pending on it, Payroll deletes it and tries once more. Otherwise the answer is `sign_in`.

## 3. Sign-in

Clerk's normal sign-in screen accepts a phone number as well as an email. A phone-only employee types their number and their **password**, then the **code Clerk texts** to that phone. Clerk never offers a text code as the first step for a phone (§8), so the password always comes first. They may add an authenticator app or a passkey later; Clerk counts a passkey as the second step because text codes are set up. Email users see no change: their first factors (email code, email link, password, Google) are unchanged.

## 4. Two-step sign-in: a password, then a text code

How the app enforces two-step sign-in (`MfaPolicy`, `MfaEnforceable`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`): with `REQUIRE_MFA=true`, every request needs the session claim `two_factor_enabled == true` and `fva[1] >= 0` (a second factor verified this session). Step-up actions need a second factor within 10 minutes.

**A phone-only employee's two factors are the password (knowledge) and a text code to their phone (possession).** That is two real factors only if Clerk never accepts a text code to the phone *instead of* the password: no text-code sign-in and no password reset by text. Otherwise a SIM swap alone would pass both steps. Clerk's settings were meant to keep these separate (§8). They do for an account that also has an email, but **not for a phone-only one** (§14). The code checks, failing closed:

- **`ClerkPhoneSignInGuard`** reads the instance's own public sign-in settings (the Frontend API environment every browser loads, from `CLERK_ISSUER`). It passes only when the phone is a sign-in identifier, has **no first factors** (no `phone_code`, no `reset_password_phone_code`), takes `phone_code` as a second factor, passwords are on, and (in production) sign-up is invite-only; a development instance, which staging and local use, may be open. A pass is cached for 2 minutes; a refusal or an unreadable answer isn't, and refuses. The answer is kept for the rest of the request, and it's asked before any row lock. A failing guard stops new phone sign-ups (`phone_sign_in_off`), binding, and every phone login's requests (`mfa_enrollment_required`). Email users are never checked.
  **Known gap:** the instance settings look the same whether or not a phone-only account can reset its password by text, so a pass here doesn't rule that out (§14).
- **`PhoneSecondFactor`** reads the session's own Clerk user (Backend API) for a phone login (`User#phone_sign_in?`). It requires a **password**, a **second step** (a phone reserved for it, normally the sign-in phone, or an authenticator app), the guard passing, and, on every check, **the shape the account was linked with**: its one verified phone is the login's, and it has no email, social, web3 or username login. An email added later would bring a password reset by email that skips the phone, so such an account is refused until staff replace the login. A pass is remembered for 5 minutes per session; a refusal or a Clerk error isn't, and a Clerk error refuses. A Clerk user read once in a request is reused for the rest of it (`Current.clerk_user_snapshots`), so the binding's check under the row lock never calls Clerk again.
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

- A SIM swap alone isn't enough: the password is still needed, and Clerk offers no text-code sign-in. **This doesn't hold yet for password resets:** Clerk does reset a phone-only account's password by text while its phone isn't reserved (§14), which is why Payroll refuses to create such a login.
- Sign-up needs a staff-printed code, date of birth and SSN last 4, under the existing lockout. A swapped SIM doesn't give those.
- Every binding, sign-up start and refusal is audited (`employee_links#sign_up_started`, `#activated`, `authentication#clerk_identity_bound`, `#mfa_required_denied`).
- Bank changes and W-4 changes already need step-up (a fresh second factor) and staff review; a SIM swap can't pass step-up.
- Phone sign-ups are off whenever `REQUIRE_MFA` is off, and a phone login always needs its second step (§4), so there is no single-factor window.
- Staff can't be talked into a two-step reset over the swapped phone: a phone-only login's reset needs an in-person check (§5).

**Accepted residual: leftover Clerk users.** Revoking or expiring an unfinished phone sign-up clears Payroll's pointer but doesn't call Clerk; the unused Clerk user is removed the next time anyone signs up with that number (after 15 minutes), or by Resend or Reset sign-up. It can't sign in to anything: no Payroll login points at it and its nonce is gone.

**Accepted residual: phone squatting.** Clerk marks a Backend API phone verified, so someone who passed the check for *some* link (a staff-printed code, date of birth and SSN last 4) could start a phone sign-up with someone else's number. That blocks the real owner's own phone sign-up (`sign_in`) while the squatter's sign-up stays open (staff Revoke, Resend or Reset it; a closed one frees the number). The owner can't sign in to it either: it needs the squatter's password. Each start is audited with the number's last 4 digits.

**Follow-up: a server-side guard on staff and client phones.** The apps hide Clerk's Profile phone section, but Clerk's own Frontend API and hosted account pages can still add an unreserved phone to a staff or client login, which then works as a first factor (the second step is still required with `REQUIRE_MFA` on). A Clerk `user.updated` webhook that alerts on, or removes, an unreserved verified phone on any login that isn't a phone sign-in would close it. Until then, the dashboard check in §8 item 7 is repeated at each MFA evidence review.

## 7. How staff and client managers see it

The employee app status row (`EmployeeAppRollout#employee_status`) gains `sign_in_method` (`"phone"` or `"email"`) and `sign_in_phone_last4`. The Employee app panel shows **Signs in with phone ending 1234** for an active phone login. The full number is never shown there. The company setting appears on the client's operating profile as **Employees can sign in with a phone number**, off by default, Cornerstone staff only.

## 8. Clerk dashboard changes (lead applies; this PR changes no Clerk config)

Apply on the **development** instance first (Cornerstone Payroll app → Development, Frontend API `viable-wombat-55.clerk.accounts.dev`; staging and local sign-in use it), rehearse (§11), then production. Names are the dashboard's own (checked Dec 17, 2026).

1. **User & authentication → Phone:**
   - **Sign-in with phone:** **on**. This turns on **Sign-up with phone** too; leave it on (the instance stays invite-only, so nobody signs up by phone except through Payroll).
   - **Require phone:** off.
   - Under Sign-in with phone, **SMS verification code: off.** This is what keeps a text code from ever being the first step (Clerk then lists no first factors for phones). Required: `ClerkPhoneSignInGuard` refuses every phone login while it's on.
   - **Verify at sign-up:** leave as it is (Payroll creates phone users through the Backend API).
2. **SMS allowlist** (the "Manage allowlist settings" link on the Phone tab): **United States, Guam, Northern Mariana Islands**, the same list as `PHONE_SIGN_IN_REGIONS` (default `US,GU,MP`). Whenever a region is added to `PHONE_SIGN_IN_REGIONS`, add the same country here first.
3. **User & authentication → Email:** **Require email address: off.** Without this, Clerk refuses to create a phone-only user (`form_data_missing` for `email_address`, seen on the development instance). Email stays on and stays a way to sign in; the instance stays invite-only and every invitation is still an email, so staff and client sign-up doesn't change.
4. **User & authentication → Password:** on (it is). There is no password-reset-by-text option on this tab. Clerk still allows that reset for an account with an unreserved phone and doesn't list it in the instance settings, so the guard can't see it (§14).
5. **Multi-factor:** **SMS verification code: on** (production has it; development doesn't yet). Authenticator application and backup codes on. **Require multi-factor authentication:** on (the G3 flip; production has it).
6. **Restrictions → Access mode:** stays **Invite-only** in production. Payroll creates phone users through the Backend API, which invite-only doesn't block.
7. **Effect on existing users:** with Sign-in with phone on, every verified phone on a Clerk user is a sign-in identifier. That includes a staff or client user's text-code two-step phone (the probe confirmed a phone reserved for two-step sign-in still works as an identifier). A phone **reserved** for two-step sign-in only ever reaches their **password** first, then their second step, the same two factors as their email. An **unreserved** phone is different: a text code may be enough to set a new password (§14). So the check below is a hard gate, not a tidy-up. The apps hide Clerk's Profile phone section, so nobody adds a phone there by mistake. Before turning it on, run the unreserved-phone check in `docs/runbooks/PHONE_SIGN_IN_TURN_ON.md`; it must find none. Repeat it at each MFA evidence review. Clerk's sign-in form also gains a **Use phone** link for everyone, including staff and companies where the setting is off.
8. **No change:** sessions, `CLERK_AUTHORIZED_PARTIES`, Device Trust (it is skipped for accounts with a second step, which every phone login has).

`CLERK_ISSUER` must be set on every API service (it already is, for token verification); the guard reads Clerk's settings from it.

## 9. Text-message cost and limits

- Clerk's SMS allowlist page (read Dec 17, 2026) puts the United States and Canada in its $0.01 tier and **Guam in its $0.10 tier**. The Northern Mariana Islands isn't listed by that name, so whether +1 670 can be texted, and the price, is unconfirmed. Confirm both with Clerk before turning this on.
- Each sign-in sends one text (and one more for each "resend code"). At $0.10, an employee who signs in weekly costs about $0.43 a month, and a 40-person restaurant about $17. Authenticator codes and passkeys cost nothing.
- Limits: Clerk throttles code sends per phone number and per IP. Payroll's activation endpoint keeps its Rack::Attack limits and the 24-hour lockout after repeated failed checks; creating the Clerk user happens only after the check passes.

## 10. Invites by text message

**Recommendation: no text-message invites in this release.** Clerk's own SMS only sends verification codes; it can't send an invite with our link. Texting invites would mean a new SMS provider (Twilio or similar: an account, a registered 10DLC or toll-free number, carrier registration that takes weeks, opt-out handling, about $0.01 a message plus fees), new consent language, and a new path where a link travels by text. Printed codes cover the phone-only employees: staff print the sheet, and the manager hands it over or reads the code aloud. If texting invites becomes necessary later, it's a separate decision with its own provider review.

## 11. Rollout and rehearsal

1. Merge and run the migration (the Oregon cutover is done).
2. Apply §8 on the Clerk development instance. Rehearse with a test company and one of Clerk's test numbers (`+1 XXX 555 0100`–`0199`, code `424242`, never texted): printed code → phone, password → sign in with phone and password → text code → bound; sign out and in; step-up; a wrong password; replace phone login (in person) and sign up again with a new number. Confirm an email employee and a staff user sign in exactly as before.
   **Result, Dec 17:** stopped at phone sign-up (§14).
3. After §14 is settled and the whole rehearsal passes, follow `docs/runbooks/PHONE_SIGN_IN_TURN_ON.md`.

## 12. What the code changes

| Area | Change |
| --- | --- |
| Migration | `users.email` nullable; `users.sign_in_phone_e164` (unique, E.164, check constraint); `users.pending_clerk_user_id`; `users.sign_in_phone_verified_at`; checks that a login without an email is a `portal_employee` with a phone (or a closed, never-bound sign-up that gave its number up), and never has both. |
| `User` | Email optional only for a `portal_employee` with a sign-in phone; phone must be +1 E.164 and unique; never both an email and a sign-in phone (validation and check constraint), so an admin can't add an email that would skip the phone second-step rule. `phone_sign_in?`. |
| Setting | `employee_portal.phone_sign_in` (boolean, default off, per company, not a firm default), `CompanyFeatures#phone_sign_in?`, shown in the public tenant branding so the app knows to offer it. |
| Sign-up | `EmployeeLinks::ActivateByPhone`; activation controller accepts `phone` and answers `next: "sign_in_phone"`. |
| Clerk | `ClerkInvitationService#create_phone_user`, `.phone_summary`; `PayrollInvitation#start_phone_sign_up`; phone branch of `bind_from_metadata`. |
| Binding | `EmployeeLinks::Bind` uses the phone rule (`sign_up_phone_refusal`) for a phone login and skips the contact-email save. |
| MFA | `MfaPolicy.verified_for?`, `PhoneSecondFactor` (password plus a second step) and `ClerkPhoneSignInGuard` (no text-code first factor); applied only to phone logins (`MfaEnforceable`, `/auth/me`, cable tickets, binding). Phone logins always need a second step and second-factor step-up, whatever `REQUIRE_MFA` says. |
| Clerk | `create_phone_user` (with the password), `reserve_phone_for_second_factor`, `update_user_password`. |
| Staff view | `sign_in_method` and `sign_in_phone_last4` on the employee app status row. |
| Two-step reset | In-person check only for a phone login; never removes its sign-in phone. |
| Resend | Deletes an unused phone sign-up's Clerk user, or stops with "already created their account" if someone signed in with it. |
| Clerk profile | The Profile phone section is hidden in every app. |
| Replace phone login | Staff action for a new number on an active phone login: in-person check, Clerk user removed, login closed and its number freed, new printed code. Deactivation reason `phone_login_replaced` (migration widens `users_deactivation_reason_check`). |
| Regions | `PhoneSignInRegions` + `config/phone_sign_in_regions.yml` + `PHONE_SIGN_IN_REGIONS`; the database only checks E.164. |
| Claim | A phone login adds another employer (or reactivates) only from a staff-printed code where that employer allows phone sign-in (`phone_code_only`, `phone_sign_in_off`). |
| Employee app | Step 2 "Use my phone number instead"; phone sign-in screen with the number filled in. |

Not in this release: in-app phone change, adding an email to a phone login, text-message invites, phone sign-up on demo companies, phone sign-up in staging (the staging tester gate is email-based).

## 13. Password plus a text code: first Clerk probe (Dec 17, 2026)

**Superseded in part by §14.** The probe account also had an email. Points (3) and (4) below hold only for an account like that, not for the phone-only accounts Payroll creates.

**What Clerk had to allow, all four at once:**

1. The phone as a **sign-in identifier with a password** first factor.
2. **No text code as a first factor** for phones, so a SIM swap can't replace the password.
3. The **same number reserved for the second step and still the sign-in identifier.**
4. **No password reset by text code**, which would let a SIM swap set a new password.

**How it was checked.** On the Cornerstone Payroll app's **Development** instance (`ins_3A6TXd462tktM0a7ZM0LTlq5dbG`, Frontend API `viable-wombat-55.clerk.accounts.dev`), with the lead's authorization, never production:

- **Settings applied for the probe:** Phone → Sign-in with phone on (Sign-up with phone came on with it), SMS verification code as a sign-in method **off**; Multi-factor → SMS verification code on. Clerk saved them as phone `used_for_first_factor: true`, `first_factors: []`, `second_factors: ["phone_code"]`. That is (1) and (2).
- **Probe** (`scripts/clerk_phone_password_probe.py --create --with-email`). The email was needed only because the instance still requires one (§8 item 3, not changed). The probe made one throwaway user with Clerk's test number +1 201 555 0142 (never texted) and a random password, then:
  - reserved the phone for the second step: `reserved_for_second_factor: true`, `default_second_factor: true`, `two_factor_enabled: true`, still the primary phone;
  - started a sign-in with the phone number: `needs_first_factor`, first factors `["password", "email_code"]`, **no `phone_code`**. That is (3): the reserved phone still identifies the user. A phone-only user wasn't tested here (§14);
  - entered the password: `needs_second_factor`, second factors `["phone_code"]`;
  - entered the text code (test code `424242`): `complete`;
  - deleted the user.
- **(4), tried directly** (a second run the same day, after Gemini noted that "not offered" isn't proof). From a fresh client, a sign-in started with `strategy: reset_password_phone_code` and the phone, and Clerk **refused to send the code** (`prepare_first_factor` → 400 `strategy_for_user_invalid`). The control, `reset_password_email_code` with the test email, **was** allowed ("code sent"). So the probe can see a reset Clerk allows, reset by text is off for this configuration, and an account that gains an email would get an email reset. That is why `PhoneSecondFactor` refuses any phone login whose Clerk account has an email (§4). The Password tab has no reset-by-text switch, and the guard refuses if `reset_password_phone_code` ever appears among the phone's first factors.
- **Restored afterwards, both times:** every development setting is back as it was. A diff of the instance's public settings before and after each run showed no differences. Nothing stays changed on the development instance; §8 lists what to apply for the rehearsal.

**What the code does with it:** §2 (sign-up with a password, phone reserved for the second step), §4 (`ClerkPhoneSignInGuard`, `PhoneSecondFactor`), §5 (recovery). The earlier design (text code first, then an authenticator app) is gone. Phone-only employees no longer need an authenticator app.

## 14. Rehearsal (Dec 17, 2026): phone-only sign-up doesn't work

Rehearsed on the Clerk development instance with §8 items 1, 3 and SMS two-step applied, a local copy of the app, a fictional company and Clerk's test numbers. All development settings were put back afterwards; a before/after comparison showed no differences.

**What Clerk does with an account that has a phone and no email:**

| Step | Phone only (what Payroll creates) | Phone plus an email (the §13 probe) |
| --- | --- | --- |
| Reserve the phone for the second step | Refused: 400 `identification_update_failed`, "You cannot set your last identification as second factor." | Works |
| Reset the password by text | Works: code sent, new password set, signed in with no second step | Refused: `strategy_for_user_invalid` |

So for a phone-only account, whoever receives its texts can take it over. Payroll stops before that: when the reserve fails it deletes the Clerk user and the employee sees "Something went wrong on our end. Try again in a minute." Trying again never helps. `ClerkPhoneSignInGuard` passes with these settings, so nothing warns staff first.

**Choices tried with throwaway accounts:**

| Choice | Result |
| --- | --- |
| A. Reserve with a temporary email, then remove it | Doesn't work. Clerk refuses to remove the email (`identification_deletion_failed`). |
| B. Keep a placeholder email on the Clerk account | The reserve works and reset by text is refused. But Clerk offers an email code to that address as a first step, so the address must be one we control that never delivers, and the rule "a phone login has no email" (§2, §4) has to be redesigned. |
| C. An authenticator app as the second step, phone not reserved | Reset by text still works, but Clerk then asks for the authenticator code, so a SIM swap alone doesn't get in. Employees need an authenticator app, and the app must be set up before the account opens anything. |
| D. A Clerk username as the other identifier | Not tried; it needs another Clerk setting. |

**Cases:**

| Case | Result |
| --- | --- |
| Printed-code sign-up with phone, password and text code (390px, 1280px) | Failed, as above |
| Phone number already in use (390px, 1280px) | Passed: a plain refusal that doesn't say who has it |
| Number from an unsupported country (390px) | Passed: refused, naming the allowed places |
| Email employee: sign-up (390px), sign-in by email code (390px) and by password (1280px) | Passed, with `REQUIRE_MFA` off locally because the development instance lacks the `two_factor_enabled` session claim; with it on, the app asked for two-step setup |
| Staff sign-in (password, then authenticator) and printing a code | Passed, same local setting |
| Sign out and back in by phone, wrong code, the 1-hour window, Replace phone login then sign up again | Not run: each needs a working phone login |

**Smaller things to fix with the design:** the sign-up error should say phone sign-up isn't available and to ask the manager, not "try again"; the printed code sheet doesn't say a phone number works in place of an email; and the probe must be run without `--with-email`, since that option hides the problem.
