# Employee app: sign in with a phone number

**Decision (Leon, Dec 12, 2026):** restaurant employees who have no email can still use the employee app. They sign up and sign in with their mobile phone number and a text-message code. Email sign-in keeps working for everyone else.

**Status:** built behind a per-company setting that is off by default (`employee_portal.phone_sign_in`), and it works only while `REQUIRE_MFA` is on (§4). The migration (`20261217100000`) was checked against a production schema copy after the Oregon cutover. Nothing changes for any company until staff turn the setting on, and the Clerk dashboard changes in §8 are applied first.

## 1. What exists today

- Sign-up (`POST /api/v1/employee/activation`, `EmployeeLinks::Activate`) checks the invite (an emailed link token or a printed code), date of birth and SSN last 4, then asks for an email. It creates a Clerk **invitation** for that email and sends the person to Clerk's sign-up. Clerk invitations take only an email address.
- The Clerk instance is invite-only (`docs/PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md`). Nobody can sign up to Clerk without an invitation, and every invitation is an email.
- `/auth/me` binds the new Clerk account to the pending Payroll login (`PayrollInvitation#bind_from_metadata`) using the invitation's public metadata: Payroll user id, a one-time nonce, the link id and invite generation. The employee half (`EmployeeLinks::Bind`) re-checks the link under lock.
- `User` requires an email, unique, for every login.
- Printed codes are created only by staff (`EmployeeLinks.require_code_issuer!`) and skip the email-match rule, because staff checked the person in person.

## 2. Sign-up for a phone-only employee

1. **The invite.** Staff print a sign-up code (unchanged), and hand over the sheet or the client manager reads that code aloud. **Only a staff-printed code can start a phone sign-up.** Staff checked the person in person, and a phone number proves nothing about who the employee is. A code a client created is refused (`phone_code_only`), and so is an emailed invite link: a person who got an email invite has an email and signs up with it.
2. **Step 1 (unchanged).** Code or link, date of birth, SSN last 4.
3. **Step 2.** Where the company allows it, the email step shows **Use my phone number instead** (not on an emailed invite link). The person enters a mobile number and agrees to the terms. One request, the same rate limits and lockout as today.
   - **Allowed places are configuration, not code** (`config/phone_sign_in_regions.yml`, turned on by `PHONE_SIGN_IN_REGIONS`, default `US,GU,MP`): the United States, Guam and the Northern Mariana Islands today. A number from anywhere else is refused before the invite check (`phone_number_unsupported`, naming the allowed places), so it reveals nothing about the invite. Adding a country is a new entry in the file, the env value, and the same country on Clerk's SMS allowlist. Turning a region off only stops new sign-ups.
4. **The API** (`EmployeeLinks::ActivateByPhone`) runs the same shared check (`EmployeeLinks::Verify`), then:
   - refuses if the company's phone setting is off, `REQUIRE_MFA` is off, or the company or its organization is a demo (`phone_sign_in_off`), or the invite isn't a staff-printed code (`phone_code_only`); only someone who already passed the check sees these;
   - answers `sign_in` (one generic message) when the phone already belongs to another Payroll login or the link already routes to an existing login;
   - creates the pending `portal_employee` login with `sign_in_phone_e164` and no email, or reuses this same person's earlier unfinished phone sign-up (closed with its link). A reused login is re-checked and reattached under its own lock, and turns active only together with its new Clerk user. If the link has a pending email sign-up, it moves to the phone only once Clerk confirms its invitation is closed (an accepted one answers `sign_in`), the same rule as changing the email on a retry; email and phone are never both on one login (a database check);
   - creates the Clerk user itself through the Backend API (`POST /v1/users` with only the phone number, no password, and public metadata: Payroll user id, a one-time nonce, link id, invite generation, `payroll_sign_in: "phone"`). A Backend API user doesn't need an invitation, so the instance stays invite-only for everyone else.
5. **The app** opens Clerk's sign-in with the phone filled in. Clerk texts a code; the person enters it. That code is the proof they hold the phone: the Clerk user has no email, no password and no social login, so a text code is the only way to get a session for it.
6. **`/auth/me`** binds the account. For a phone sign-up it checks, under the same locks as today: the Clerk user is the exact one Payroll created (`users.pending_clerk_user_id`), the nonce matches and hasn't expired, the link is still open on the same generation and still passes the phone rule, its only sign-in identifier is the verified phone on file, it has no email, password, social or username login, and (with `REQUIRE_MFA` on) its second step isn't a text code to that same phone (§4). Then the link turns active, exactly as for email.

**Binding window: 1 hour.** A phone sign-up binds only within an hour of the last check that passed (`PayrollInvitation::PHONE_NONCE_LIFETIME`). After that, holding the phone alone (a SIM swap, a borrowed phone, a recycled number) can't finish someone's unfinished sign-up; the person passes the check again, which renews the window.

Retries:

- **Same phone:** the person is sent to sign in again, with a new nonce written to the same Clerk user (a new hour); no second Clerk user is made (if Clerk no longer has the first one, a new one is made).
- **Different phone:** the Clerk user Payroll made for the old phone is deleted and a new one made, **unless someone has already signed in with it** (Clerk's `last_sign_in_at`). Then a retry never replaces it: like an accepted email invitation, the sign-up finishes by signing in, or staff reset it. So someone else holding the code, date of birth and SSN last 4 can't swap the number under a person who is part-way through two-step setup.
- **Phone held by someone else's closed sign-up:** a phone sign-up that closed before anyone signed in (never bound) gives up its number to the next sign-up with it (`EmployeeLinks.release_closed_phone_sign_ups!`). The same person's closed sign-up is reused instead.
- **Phone taken in Clerk:** if the only holder is a phone sign-up Clerk user that Payroll made, older than 15 minutes, with no email, and no Payroll login is bound to it or pending on it, Payroll deletes it and tries once more. Otherwise the answer is `sign_in`.

## 3. Sign-in

Clerk's normal sign-in screen accepts a phone number as well as an email. A phone-only employee types their number, gets a text code, and enters it. With `REQUIRE_MFA` on, Clerk then asks for the authenticator code (or a backup code, or a passkey once the authenticator is set up). Email users see no change: their first factors (email code, email link, password, Google) are unchanged.

## 4. Two-step sign-in when the first factor is a text code

How the app enforces it today (`MfaPolicy`, `MfaEnforceable`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`): with `REQUIRE_MFA=true`, every request needs the session claim `two_factor_enabled == true` and `fva[1] >= 0` (a second factor verified this session). Step-up actions need a second factor within 10 minutes. Off, nobody needs a second factor.

**A text code is the phone-only employee's first factor, so it can't also be their second.** Two codes to the same phone prove one thing (the SIM) twice. A SIM swap would pass both.

**Their second factor is an authenticator app** (for example Google Authenticator, Microsoft Authenticator, or the Passwords app on an iPhone), **or text codes to a different phone** (a second number they control). They should also save backup codes. After that they may add a passkey (Face ID or a fingerprint) for everyday sign-in; Clerk counts a passkey as the second step only when an authenticator or text codes are also set up.

How the code enforces it, without changing anything for email users:

- `MfaPolicy.required_for?` and `verified_second_factor?` are unchanged, so email users' rules are unchanged.
- For a login that signs in by phone (`User#phone_sign_in?`), `MfaPolicy.verified_for?` also runs `PhoneSecondFactor.verified?`. The session token can't say which second factor an account has, so it asks Clerk's Backend API for the session's own Clerk user: there must be an authenticator app, or a phone reserved for two-step sign-in **other than** the sign-in phone, and the sign-in phone must never be reserved for two-step sign-in. A pass is remembered for 5 minutes per session; a refusal or a Clerk error isn't, and a Clerk error refuses (phone logins only). The refusal is `mfa_enrollment_required`, so the app sends the person to set up another second step.
- `MfaEnforceable`, `/auth/me`, cable tickets and the sign-up binding all use `verified_for?`. A Clerk user read once in a request is reused for the rest of it (`Current.clerk_user_snapshots`), so the binding's check under the row lock and the denial message never call Clerk again. Step-up endpoints run after `enforce_mfa!`, so a phone login that fails the rule never reaches them.
- At binding, the MFA check runs on the Clerk user being bound (the session's own subject), before anything is saved, so a person whose only second step is the sign-in phone is sent to set up another.

**Assumption to confirm in the dev rehearsal:** Clerk sends second-step text codes only to phones reserved for two-step sign-in (`reserved_for_second_factor`), which is how Clerk's own SMS two-step setup marks them. If Clerk ever sends a second-step code to an unreserved sign-in phone, this rule can't see it; the rehearsal checks that enrolling text codes on the sign-in number is either refused by Clerk or refused by Payroll.

**Phone logins always need their second step, whatever `REQUIRE_MFA` says.** `MfaPolicy.required_for?` is true for a phone login, step-up always asks for its second factor (`step_up_level(user:)`, `recently_step_up_verified?(user:)`, including the W-9 signing check), so turning `REQUIRE_MFA` off later (an incident rollback, say) never leaves a phone login on a text code alone. New phone sign-ups additionally **work only while `REQUIRE_MFA` is on** (`EmployeeLinks.phone_sign_in_allowed?`). With it off, a text code would be the whole sign-in and, through first-factor step-up, the whole step-up too, so a SIM swap alone would open the account and pass bank and W-4 changes. Production already runs with `REQUIRE_MFA=true`; anywhere it's off, the setting reads as off, sign-up answers `phone_sign_in_off`, and binding refuses.

**Decision for Leon:** once `REQUIRE_MFA` is on, phone-only employees need an authenticator app (or a second phone), while the rollout runbook keeps the authenticator optional for everyone else. I recommend the authenticator app plus a passkey for everyday use, with staff help at enrollment.

## 5. Recovery and changing phones

- **Lost phone, same number (new SIM or new handset):** sign in with the text code, then the authenticator. If the authenticator was on the lost handset, use a backup code, then set up the authenticator again.
- **No backup codes:** staff use the existing **Reset two-step sign-in** tool (`TwoStepSignInReset`, admin users page). For a phone-only login it accepts only an **in-person** identity check: a call to the number on file proves nothing a swapped SIM couldn't. It removes the second steps but never the sign-in phone, which is the login itself. The person then signs in with a text code and sets the authenticator up again.
- **New number before sign-up finished:** the person can simply sign up again with the new number (the old Clerk user is deleted), unless they already signed in with the old one. Otherwise staff use **Resend** or **Reset sign-up**, which delete the Clerk user made for the old number (Resend stops and tells staff if someone already signed in with it), and give a new printed code.
- **New number on an active login: Replace phone login** (Employee app panel, `EmployeeLinks::ReplacePhoneLogin`). Only an organization admin (the same people who can reset two-step sign-in), after a fresh second factor of their own, never in a Sign in as session. They check who the person is **in person** and give a reason.
  1. **Payroll first**, in one transaction under the lock order (company, login, link). It checks that the link is active, that the login signs in by phone and opens no other employer, and that a new invite could be issued (employee active, invite-ready, app address set). The other-employer check reads other companies' links through the database's own function, failing closed. Then it closes the login as `phone_login_replaced` with its Clerk ID and number cleared, so its sessions are refused at once and the number is free, and revokes the link.
  2. **Clerk, after commit:** end the old Clerk user's sessions and delete it. A failure there is logged and left alone. No login points at that Clerk user any more, so it opens nothing, and a later sign-up with the number removes it.
  3. **A fresh printed code**, as a normal invite. It can't route back to the old login, which has no Clerk ID. The person signs up again with the new number.
  A phone login that also opens another employer (or has an open invite there) is refused; Shimizu handles that rare case.
- Changing the number or adding an email from inside the app is not offered: the Profile phone section is hidden, and Clerk's sign-in phone stays the one on file.
- **Adding an email later:** not in this release. A phone-only employee who gets an email keeps the phone login.

## 6. SIM-swap risk and mitigations

The risk: someone convinces the carrier to move the employee's number to their SIM and then receives the sign-in codes.

- With `REQUIRE_MFA` on, a SIM swap alone isn't enough: the authenticator (or the second phone, or a passkey) is still needed (§4).
- Sign-up needs a staff-printed code, date of birth and SSN last 4, under the existing lockout. A swapped SIM doesn't give those.
- Every binding, sign-up start and refusal is audited (`employee_links#sign_up_started`, `#activated`, `authentication#clerk_identity_bound`, `#mfa_required_denied`).
- Bank changes and W-4 changes already need step-up (a fresh second factor) and staff review; a SIM swap can't pass step-up.
- Phone sign-in is off whenever `REQUIRE_MFA` is off (§4), so there is no single-factor window.
- Staff can't be talked into a two-step reset over the swapped phone: a phone-only login's reset needs an in-person check (§5).

**Accepted residual: leftover Clerk users.** Revoking or expiring an unfinished phone sign-up clears Payroll's pointer but doesn't call Clerk; the unused Clerk user is removed the next time anyone signs up with that number (after 15 minutes), or by Resend or Reset sign-up. It can't sign in to anything: no Payroll login points at it and its nonce is gone.

**Accepted residual: phone squatting.** Clerk marks a Backend API phone verified, so someone who passed the check for *some* link (a staff-printed code, date of birth and SSN last 4) could start a phone sign-up with someone else's number. That blocks the real owner's own phone sign-up (`sign_in`) while the squatter's sign-up stays open (staff Revoke, Resend or Reset it; a closed one frees the number), and if the owner signed in with a text code within the hour they would land in the squatter's own employee record, not anyone else's. Each start is audited with the number's last 4 digits.

**Follow-up: a server-side guard on staff and client phones.** The apps hide Clerk's Profile phone section, but Clerk's own Frontend API and hosted account pages can still add an unreserved phone to a staff or client login, which then works as a first factor (the second step is still required with `REQUIRE_MFA` on). A Clerk `user.updated` webhook that alerts on, or removes, an unreserved verified phone on any login that isn't a phone sign-in would close it. Until then, the dashboard check in §8 item 7 is repeated at each MFA evidence review.

## 7. How staff and client managers see it

The employee app status row (`EmployeeAppRollout#employee_status`) gains `sign_in_method` (`"phone"` or `"email"`) and `sign_in_phone_last4`. The Employee app panel shows **Signs in with phone ending 1234** for an active phone login. The full number is never shown there. The company setting appears on the client's operating profile as **Employees can sign in with a phone number**, off by default, Cornerstone staff only.

## 8. Clerk dashboard changes (lead applies; this PR changes no Clerk config)

Apply on the **development** instance first and rehearse (§10), then production.

1. **User & authentication → Phone:**
   - **Phone number:** on (already on, optional).
   - **Require phone number at sign-up:** off.
   - **Use phone number for sign-in:** **on** (today it's off).
   - **Verification methods → SMS verification code:** on.
   - **Allowed countries for SMS:** **United States, Guam and Northern Mariana Islands**, matching `PHONE_SIGN_IN_REGIONS` (default `US,GU,MP`). Guam is already on the list for MFA; add the US and the Northern Mariana Islands. Whenever a region is added to `PHONE_SIGN_IN_REGIONS`, add the same country here first.
2. **User & authentication → Email:** **Require email address at sign-up:** off. Email stays on and stays an identifier. The instance stays invite-only, and every invitation is still an email, so staff and client sign-up doesn't change.
3. **Multi-factor:** unchanged (SMS, authenticator, backup codes on; passkeys satisfy MFA on). Authenticator app must stay on, since it's the phone-only employee's usual second factor.
4. **Sessions:** no change. The phone second-step rule reads the Clerk account through the Backend API, not a session claim.
5. **Restrictions → Access mode:** stays **Invite-only**. Payroll creates phone users through the Backend API, which invite-only doesn't block.
6. **Attack protection:** keep bot protection on the sign-in form. Clerk applies its own per-number SMS throttling.
7. **Effect on existing users:** turning on phone sign-in lets any Clerk user with a verified phone that is *not* reserved for two-step sign-in use a text code as a first factor. Phones added for two-step sign-in are reserved, so staff and clients who use text codes for their second step are unaffected. Before the change, check in the dashboard (Users, filter by phone) that no staff or client login has an unreserved phone; remove or reserve any you find. Afterwards, the apps hide Clerk's Profile phone section (staff, client, tax and employee apps), so nobody adds one by mistake; two-step text codes are still set up under Two-step verification. With `REQUIRE_MFA` on, an unreserved phone is only a first factor, and the second step is still required. Repeat the dashboard check at each MFA evidence review.
8. **Require multi-factor authentication:** on (the G3 flip). Phone sign-in needs it.
9. **Password:** no change. Payroll creates phone users with `skip_password_requirement`, so a required password at sign-up doesn't block them.
10. **Allowed SMS countries vs. what Payroll accepts:** they must match. Payroll accepts only the regions in `PHONE_SIGN_IN_REGIONS` (Canada, the Caribbean, Puerto Rico, the US Virgin Islands, American Samoa, toll-free and service numbers are refused), so keep Clerk's list the same.

`CLERK_AUTHORIZED_PARTIES` doesn't change: phone sign-in happens on the same employee app origins (the employee host and enabled client subdomains, which `TenantSubdomainRegistry` adds).

## 9. Text-message cost and limits

- Clerk Pro charges per SMS: about **$0.01 per message to US and Canada numbers**, international at market rate (clerk.com/pricing, checked Dec 12, 2026). Confirm in Clerk billing whether Guam (+1 671) bills at the US rate or as international before turning it on for a Guam client.
- Each sign-in sends one text (and one more for each "resend code"). A phone-only employee who signs in weekly costs roughly $0.05 a month; a 40-person restaurant about $2 a month. Authenticator codes and passkeys cost nothing.
- Limits: Clerk throttles code sends per phone number and per IP. Payroll's activation endpoint keeps its Rack::Attack limits and the 24-hour lockout after repeated failed checks; creating the Clerk user happens only after the check passes.

## 10. Invites by text message

**Recommendation: no text-message invites in this release.** Clerk's own SMS only sends verification codes; it can't send an invite with our link. Texting invites would mean a new SMS provider (Twilio or similar: an account, a registered 10DLC or toll-free number, carrier registration that takes weeks, opt-out handling, about $0.01 a message plus fees), new consent language, and a new path where a link travels by text. Printed codes cover the phone-only employees: staff print the sheet, and the manager hands it over or reads the code aloud. If texting invites becomes necessary later, it's a separate decision with its own provider review.

## 11. Rollout and rehearsal

1. Merge and run the migration (the Oregon cutover is done).
2. Apply §8 on the Clerk development instance. Rehearse with a test company: printed code → phone sign-up → text code → set up authenticator → bound; sign out and in; step-up; reset two-step (in person; the sign-in phone stays); reset sign-up and new number. Try to enroll text codes on the sign-in number itself and confirm it is refused (by Clerk or by Payroll). Confirm the Profile phone section is hidden for a staff user, and that an email employee and a staff user are otherwise unchanged.
3. Apply §8 on production. Turn on `employee_portal.phone_sign_in` for one restaurant client. Watch the audit log for `mfa_required_denied` from phone logins.

## 12. What the code changes

| Area | Change |
| --- | --- |
| Migration | `users.email` nullable; `users.sign_in_phone_e164` (unique, E.164, check constraint); `users.pending_clerk_user_id`; `users.sign_in_phone_verified_at`; checks that a login without an email is a `portal_employee` with a phone (or a closed, never-bound sign-up that gave its number up), and never has both. |
| `User` | Email optional only for a `portal_employee` with a sign-in phone; phone must be +1 E.164 and unique; never both an email and a sign-in phone (validation and check constraint), so an admin can't add an email that would skip the phone second-step rule. `phone_sign_in?`. |
| Setting | `employee_portal.phone_sign_in` (boolean, default off, per company, not a firm default), `CompanyFeatures#phone_sign_in?`, shown in the public tenant branding so the app knows to offer it. |
| Sign-up | `EmployeeLinks::ActivateByPhone`; activation controller accepts `phone` and answers `next: "sign_in_phone"`. |
| Clerk | `ClerkInvitationService#create_phone_user`, `.phone_summary`; `PayrollInvitation#start_phone_sign_up`; phone branch of `bind_from_metadata`. |
| Binding | `EmployeeLinks::Bind` uses the phone rule (`sign_up_phone_refusal`) for a phone login and skips the contact-email save. |
| MFA | `MfaPolicy.verified_for?` and `PhoneSecondFactor`; applied only to phone logins (`MfaEnforceable`, `/auth/me`, cable tickets, binding). Phone logins always need a second step and second-factor step-up, whatever `REQUIRE_MFA` says. |
| Staff view | `sign_in_method` and `sign_in_phone_last4` on the employee app status row. |
| Two-step reset | In-person check only for a phone login; never removes its sign-in phone. |
| Resend | Deletes an unused phone sign-up's Clerk user, or stops with "already created their account" if someone signed in with it. |
| Clerk profile | The Profile phone section is hidden in every app. |
| Replace phone login | Staff action for a new number on an active phone login: in-person check, Clerk user removed, login closed and its number freed, new printed code. Deactivation reason `phone_login_replaced` (migration widens `users_deactivation_reason_check`). |
| Regions | `PhoneSignInRegions` + `config/phone_sign_in_regions.yml` + `PHONE_SIGN_IN_REGIONS`; the database only checks E.164. |
| Claim | A phone login adds another employer (or reactivates) only from a staff-printed code where that employer allows phone sign-in (`phone_code_only`, `phone_sign_in_off`). |
| Employee app | Step 2 "Use my phone number instead"; phone sign-in screen with the number filled in. |

Not in this release: in-app phone change, adding an email to a phone login, text-message invites, phone sign-up on demo companies, phone sign-up in staging (the staging tester gate is email-based).

## 13. Lead proposal (Dec 12): password plus a text code

**Proposal:** a phone-only employee signs in with their phone number and a password they choose (first factor, knowledge), then a text code to the same phone (second step, possession). That is how email users work, and it needs no authenticator app.

**What Clerk has to allow, all four at once:**

1. The phone as a **sign-in identifier with a password** first factor.
2. **No text code as a first factor.** Otherwise a SIM swap does text code, then text code, and the password never comes into it. This is an instance-wide setting, which is fine: nobody else signs in by phone.
3. The **same number reserved for the second step** (`reserved_for_second_factor: true`) **and still the sign-in identifier.**
4. **No password reset by text code.** If Clerk offers "forgot password" by a phone code (`reset_password_phone_code`), a SIM swap alone sets a new password the attacker knows while already holding the text-code second step. The account is then on possession alone, for every sign-in and step-up after. So the instance must not offer password reset by phone, and Clerk must be able to turn that off without turning off reset by email for everyone else. This is as much a requirement as (1)–(3). The probe now reports any `reset_password` first factors.

**What I could verify (Dec 12):**

- (1) and (2) are separate settings in Clerk's model. The production instance's public settings (`GET https://clerk.shimizu-technology.com/v1/environment`, read-only, what every browser loads) show the phone attribute as separate fields: `used_for_first_factor` (the identifier), `first_factors` (`phone_code` as a first factor) and `second_factors`. Today production has `used_for_first_factor: false`, `first_factors: []`, `second_factors: ["phone_code"]`, and password on. So "identifier on, `first_factors` empty, `second_factors: ["phone_code"]`" is a shape Clerk stores. The dashboard has to offer it as "use phone number for sign-in" on, with "SMS verification code" off as a sign-in method.
- (3) is **not documented**. Clerk's docs define `reserved_for_second_factor` only as "reserved for multi-factor authentication" and never say whether a reserved number still works as an identifier. I couldn't test it: the development instance the local key points at has phone numbers turned off entirely (`phone_number.enabled: false`), and this task doesn't change Clerk configuration.

**How to settle (3) and (4) in 10 minutes:**

1. On the Clerk **development** instance, turn on: Phone number → use for sign-in; verification by SMS code; SMS as a second factor; and turn **off** SMS code as a sign-in method. Leave password on.
2. Run `CLERK_SECRET_KEY=... CLERK_PUBLISHABLE_KEY=... python3 -I scripts/clerk_phone_password_probe.py --create` with the development keys. It refuses anything but `sk_test_`/`pk_test_` keys and never prints them. It:
   - creates one throwaway user with Clerk's test number +1 201 555 0142 (never texted) and a random password;
   - reserves that number for the second step;
   - starts a sign-in with the number and reports which first factors Clerk offers (wanted: `password` only);
   - tries the password and reports the second factors (wanted: `phone_code`);
   - deletes the user.

**A side effect to weigh:** if (3) holds, turning on "use phone number for sign-in" instance-wide makes every staff and client phone that is reserved for their own second step a sign-in identifier too. With their password, that is the same two factors they have today. But with a phone password reset available, a SIM swap of a staff member's two-step phone would become a full takeover. Requirement (4) closes that for everyone.

**If (1)–(4) hold, the code change** (about a day, all behind the same setting):

- Sign-up step 2 also asks for a password. The backend creates the Clerk user with the phone and that password, then reserves the phone for the second step. Payroll never stores the password.
- Binding (`phone_identity?`) requires `password_enabled: true` instead of false. The sign-in phone then counts as reserved (`ClerkInvitationService.phone_summary` lists it under `second_factor_phones`), so the identity check reads it from there.
- The activation request carries a password: it goes to Clerk only, is filtered from logs, and a password Clerk refuses is answered without saying anything about the invite.
- `PhoneSecondFactor` accepts the sign-in phone reserved for the second step **only together with a password**. An authenticator app or a second phone still count.
- A fail-closed instance check (cached, read from the public environment) refuses phone logins whenever `phone_number.first_factors` includes `phone_code` or any password reset by phone is offered, so a dashboard slip can't turn it back into possession alone.
- After a two-step reset (which un-reserves the phone), the person must be able to reserve the same number again. The rehearsal checks this, because the Profile phone section is hidden and Clerk might refuse the number as already taken.
- Clerk settings change from §8 item 1: phone **used for sign-in: on**, **SMS verification code as a sign-in method: off**, SMS as a second factor: on.
- Recovery: a forgotten password is reset by staff in person (Clerk Backend API), since reset by phone is off (requirement 4).

**If any of (1)–(4) doesn't hold,** a single number can't be both the identifier and the second step. Phone-only employees then need an authenticator app or a second phone, which is this PR's current design.

**Until then this PR keeps the current design** (text code first, authenticator or another phone second), because it doesn't depend on (3).
