# Employee app: sign in with a phone number

**Decision (Leon, Dec 12, 2026):** restaurant employees who have no email can still use the employee app. They sign up and sign in with their mobile phone number and a text-message code. Email sign-in keeps working for everyone else.

**Status:** built behind a per-company setting that is off by default (`employee_portal.phone_sign_in`). The PR adds a migration, so it holds until after the Oregon region cutover. Nothing changes for any company until staff turn the setting on, and the Clerk dashboard changes in §8 are applied first.

## 1. What exists today

- Sign-up (`POST /api/v1/employee/activation`, `EmployeeLinks::Activate`) checks the invite (an emailed link token or a printed code), date of birth and SSN last 4, then asks for an email. It creates a Clerk **invitation** for that email and sends the person to Clerk's sign-up. Clerk invitations take only an email address.
- The Clerk instance is invite-only (`docs/PRODUCTION_IDENTITY_CUTOVER_RUNBOOK.md`). Nobody can sign up to Clerk without an invitation, and every invitation is an email.
- `/auth/me` binds the new Clerk account to the pending Payroll login (`PayrollInvitation#bind_from_metadata`) using the invitation's public metadata: Payroll user id, a one-time nonce, the link id and invite generation. The employee half (`EmployeeLinks::Bind`) re-checks the link under lock.
- `User` requires an email, unique, for every login.
- Printed codes are created only by staff (`EmployeeLinks.require_code_issuer!`) and skip the email-match rule, because staff checked the person in person.

## 2. Sign-up for a phone-only employee

1. **The invite.** Staff print a sign-up code (unchanged), and hand over the sheet or the client manager reads that code aloud. **Only a staff-printed code can start a phone sign-up.** Staff checked the person in person, and a phone number proves nothing about who the employee is. A code a client created is refused (`code_retired`), and so is an emailed invite link: a person who got an email invite has an email and signs up with it.
2. **Step 1 (unchanged).** Code or link, date of birth, SSN last 4.
3. **Step 2.** Where the company allows it, the email step shows **Use my phone number instead**. The person enters a US or Guam mobile number (+1 only) and agrees to the terms. One request, the same rate limits and lockout as today.
4. **The API** (`EmployeeLinks::ActivateByPhone`) runs the same shared check (`EmployeeLinks::Verify`), then:
   - refuses if the company's phone setting is off or the company is a demo (`phone_sign_in_off`), or the invite isn't a staff-printed code (`code_retired`); only someone who already passed the check sees these;
   - answers `sign_in` (one generic message) when the phone already belongs to another Payroll login, the link already has a login, or an email sign-up is already in progress for this link (staff reset it first);
   - creates or reuses the pending `portal_employee` login with `sign_in_phone_e164` and no email;
   - creates the Clerk user itself through the Backend API (`POST /v1/users` with only the phone number, no password, and public metadata: Payroll user id, a one-time nonce, link id, invite generation, `payroll_sign_in: "phone"`). A Backend API user doesn't need an invitation, so the instance stays invite-only for everyone else.
5. **The app** opens Clerk's sign-in with the phone filled in. Clerk texts a code; the person enters it. That code is the proof they hold the phone: the Clerk user has no email, no password and no social login, so a text code is the only way to get a session for it.
6. **`/auth/me`** binds the account. For a phone sign-up it checks, under the same locks as today: the Clerk user is the exact one Payroll created (`users.pending_clerk_user_id`), the nonce matches and hasn't expired, the link is still open on the same generation and still passes the phone rule, its only sign-in identifier is the verified phone on file, it has no email, password, social or username login, and (with `REQUIRE_MFA` on) its second step isn't a text code to that same phone (§4). Then the link turns active, exactly as for email.

A retry with the same phone sends the person to sign in again instead of creating another Clerk user. A retry with a different phone deletes the Clerk user Payroll made for the old phone (it never had a binding) and makes a new one. If Clerk says the phone is taken by an older, never-bound Clerk user that Payroll made for a phone sign-up that no longer exists, Payroll deletes it and tries once more; otherwise the answer is `sign_in`.

## 3. Sign-in

Clerk's normal sign-in screen accepts a phone number as well as an email. A phone-only employee types their number, gets a text code, and enters it. With `REQUIRE_MFA` on, Clerk then asks for the authenticator code (or a backup code, or a passkey once the authenticator is set up). Email users see no change: their first factors (email code, email link, password, Google) are unchanged.

## 4. Two-step sign-in when the first factor is a text code

How the app enforces it today (`MfaPolicy`, `MfaEnforceable`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`): with `REQUIRE_MFA=true`, every request needs the session claim `two_factor_enabled == true` and `fva[1] >= 0` (a second factor verified this session). Step-up actions need a second factor within 10 minutes. Off, nobody needs a second factor.

**A text code is the phone-only employee's first factor, so it can't also be their second.** Two codes to the same phone prove one thing (the SIM) twice. A SIM swap would pass both.

**Their second factor is an authenticator app** (for example Google Authenticator, Microsoft Authenticator, or the Passwords app on an iPhone), **or text codes to a different phone** (a second number they control). They should also save backup codes. After that they may add a passkey (Face ID or a fingerprint) for everyday sign-in; Clerk counts a passkey as the second step only when an authenticator or text codes are also set up.

How the code enforces it, without changing anything for email users:

- `MfaPolicy.required_for?` and `verified_second_factor?` are unchanged, so email users' rules are unchanged.
- For a login that signs in by phone (`User#phone_sign_in?`), `MfaPolicy.verified_for?` also runs `PhoneSecondFactor.verified?`. The session token can't say which second factor an account has, so it asks Clerk's Backend API for the session's own Clerk user: there must be an authenticator app, or a phone reserved for two-step sign-in **other than** the sign-in phone, and the sign-in phone must never be reserved for two-step sign-in. A pass is remembered for 5 minutes per session; a refusal or a Clerk error isn't, and a Clerk error refuses (phone logins only). The refusal is `mfa_enrollment_required`, so the app sends the person to set up another second step.
- `MfaEnforceable`, `/auth/me`, cable tickets and the sign-up binding all use `verified_for?`. Step-up endpoints run after `enforce_mfa!`, so a phone login that fails the rule never reaches them.
- At binding, the MFA check runs on the Clerk user being bound (the session's own subject), before anything is saved, so a person whose only second step is the sign-in phone is sent to set up another.

**Assumption to confirm in the dev rehearsal:** Clerk sends second-step text codes only to phones reserved for two-step sign-in (`reserved_for_second_factor`), which is how Clerk's own SMS two-step setup marks them. If Clerk ever sends a second-step code to an unreserved sign-in phone, this rule can't see it; the rehearsal checks that enrolling text codes on the sign-in number is either refused by Clerk or refused by Payroll.

With `REQUIRE_MFA` off (today), a phone-only employee signs in with a text code alone, the same strength as an email user signing in with an email code alone.

**Decision for Leon:** once `REQUIRE_MFA` is on, phone-only employees need an authenticator app (or a second phone), while the rollout runbook keeps the authenticator optional for everyone else. I recommend the authenticator app plus a passkey for everyday use, with staff help at enrollment.

## 5. Recovery and changing phones

- **Lost phone, same number (new SIM or new handset):** sign in with the text code, then the authenticator. If the authenticator was on the lost handset, use a backup code, then set up the authenticator again.
- **No backup codes:** staff use the existing **Reset two-step sign-in** tool (`TwoStepSignInReset`, admin users page). It already looks up Clerk users by phone. The person then signs in with a text code and sets the authenticator up again.
- **New phone number:** the person can't sign in with the old number. Staff use **Reset sign-up** on the employee's link, give them a new printed code, and the person signs up again with the new number (date of birth and SSN last 4 again). The old Clerk user is deleted when the new sign-up starts. Changing the number from inside the app (Clerk's own add-phone flow) is not offered for phone-only logins in this release.
- **Adding an email later:** not in this release. A phone-only employee who gets an email keeps the phone login.

## 6. SIM-swap risk and mitigations

The risk: someone convinces the carrier to move the employee's number to their SIM and then receives the sign-in codes.

- With `REQUIRE_MFA` on, a SIM swap alone isn't enough: the authenticator (or the second phone, or a passkey) is still needed (§4).
- Sign-up needs a staff-printed code, date of birth and SSN last 4, under the existing lockout. A swapped SIM doesn't give those.
- Every binding, sign-up start and refusal is audited (`employee_links#sign_up_started`, `#activated`, `authentication#clerk_identity_bound`, `#mfa_required_denied`).
- Bank changes and W-4 changes already need step-up (a fresh second factor) and staff review; a SIM swap can't pass step-up.
- Until `REQUIRE_MFA` is on, a phone-only employee is single-factor, as email users are today. Turn phone sign-in on for a company only after the G3 MFA flip, or accept that window knowingly.

## 7. How staff and client managers see it

The employee app status row (`EmployeeAppRollout#employee_status`) gains `sign_in_method` (`"phone"` or `"email"`) and `sign_in_phone_last4`. The Employee app panel shows **Signs in with phone ending 1234** for an active phone login. The full number is never shown there. The company setting appears on the client's operating profile as **Employees can sign in with a phone number**, off by default, Cornerstone staff only.

## 8. Clerk dashboard changes (lead applies; this PR changes no Clerk config)

Apply on the **development** instance first and rehearse (§10), then production.

1. **User & authentication → Phone:**
   - **Phone number:** on (already on, optional).
   - **Require phone number at sign-up:** off.
   - **Use phone number for sign-in:** **on** (today it's off).
   - **Verification methods → SMS verification code:** on.
   - **Allowed countries for SMS:** United States (+1) and Guam (+1 671). Guam is already on the SMS allowlist for MFA; confirm the US is too. Nothing else.
2. **User & authentication → Email:** **Require email address at sign-up:** off. Email stays on and stays an identifier. The instance stays invite-only, and every invitation is still an email, so staff and client sign-up doesn't change.
3. **Multi-factor:** unchanged (SMS, authenticator, backup codes on; passkeys satisfy MFA on). Authenticator app must stay on, since it's the phone-only employee's usual second factor.
4. **Sessions:** no change. The phone second-step rule reads the Clerk account through the Backend API, not a session claim.
5. **Restrictions → Access mode:** stays **Invite-only**. Payroll creates phone users through the Backend API, which invite-only doesn't block.
6. **Attack protection:** keep bot protection on the sign-in form. Clerk applies its own per-number SMS throttling.
7. **Effect on existing users:** turning on phone sign-in lets any Clerk user with a verified phone that is *not* reserved for two-step sign-in use a text code as a first factor. Phones added for two-step sign-in are reserved, so staff and clients who use text codes for their second step are unaffected. Before the change, check in the dashboard (Users, filter by phone) that no staff or client login has an unreserved phone; remove or reserve any you find.

`CLERK_AUTHORIZED_PARTIES` doesn't change: phone sign-in happens on the same employee app origins (the employee host and enabled client subdomains, which `TenantSubdomainRegistry` adds).

## 9. Text-message cost and limits

- Clerk Pro charges per SMS: about **$0.01 per message to US and Canada numbers**, international at market rate (clerk.com/pricing, checked Dec 12, 2026). Confirm in Clerk billing whether Guam (+1 671) bills at the US rate or as international before turning it on for a Guam client.
- Each sign-in sends one text (and one more for each "resend code"). A phone-only employee who signs in weekly costs roughly $0.05 a month; a 40-person restaurant about $2 a month. Authenticator codes and passkeys cost nothing.
- Limits: Clerk throttles code sends per phone number and per IP. Payroll's activation endpoint keeps its Rack::Attack limits and the 24-hour lockout after repeated failed checks; creating the Clerk user happens only after the check passes.

## 10. Invites by text message

**Recommendation: no text-message invites in this release.** Clerk's own SMS only sends verification codes; it can't send an invite with our link. Texting invites would mean a new SMS provider (Twilio or similar: an account, a registered 10DLC or toll-free number, carrier registration that takes weeks, opt-out handling, about $0.01 a message plus fees), new consent language, and a new path where a link travels by text. Printed codes cover the phone-only employees: staff print the sheet, and the manager hands it over or reads the code aloud. If texting invites becomes necessary later, it's a separate decision with its own provider review.

## 11. Rollout and rehearsal

1. Merge after the region cutover; run the migration.
2. Apply §8 on the Clerk development instance. Rehearse with a test company: printed code → phone sign-up → text code → set up authenticator → bound; sign out and in; step-up; reset two-step; reset sign-up and new number. Try to enroll text codes on the sign-in number itself and confirm it is refused (by Clerk or by Payroll). Confirm an email employee and a staff user are unchanged.
3. Apply §8 on production. Turn on `employee_portal.phone_sign_in` for one restaurant client. Watch the audit log for `mfa_required_denied` from phone logins.

## 12. What the code changes

| Area | Change |
| --- | --- |
| Migration | `users.email` nullable; `users.sign_in_phone_e164` (unique, E.164, check constraint); `users.pending_clerk_user_id`; `users.sign_in_phone_verified_at`; a check that a login without an email is a `portal_employee` with a phone. |
| `User` | Email optional only for a `portal_employee` with a sign-in phone; phone must be US/Guam E.164 and unique. `phone_sign_in?`. |
| Setting | `employee_portal.phone_sign_in` (boolean, default off, per company, not a firm default), `CompanyFeatures#phone_sign_in?`, shown in the public tenant branding so the app knows to offer it. |
| Sign-up | `EmployeeLinks::ActivateByPhone`; activation controller accepts `phone` and answers `next: "sign_in_phone"`. |
| Clerk | `ClerkInvitationService#create_phone_user`, `.phone_summary`; `PayrollInvitation#start_phone_sign_up`; phone branch of `bind_from_metadata`. |
| Binding | `EmployeeLinks::Bind` uses the phone rule (`sign_up_phone_refusal`) for a phone login and skips the contact-email save. |
| MFA | `MfaPolicy.verified_for?` and `PhoneSecondFactor`; applied only to phone logins (`MfaEnforceable`, `/auth/me`, cable tickets, binding). |
| Staff view | `sign_in_method` and `sign_in_phone_last4` on the employee app status row. |
| Employee app | Step 2 "Use my phone number instead"; phone sign-in screen with the number filled in. |

Not in this release: in-app phone change, adding an email to a phone login, text-message invites, phone sign-up on demo companies, phone sign-up in staging (the staging tester gate is email-based).
