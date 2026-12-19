# Gate G6a internal rehearsal checklist (Harbor Finch demo companies)

**Gate:** G6a — Internal role, notice, and access rehearsal before inviting any real client user (`MILESTONE_PLAN_FULL.md` § M4; [M4_GO_LIVE_RUNBOOK.md](M4_GO_LIVE_RUNBOOK.md)).
**Date updated:** December 6, 2026 (`origin/main` `3f963cc08`).
**Environment:** Production Payroll + production Employee API/site using the **isolated demo companies only**:
- **Harbor Finch Kitchen** — company ID **14**, `demo: true`, employee host `https://harborfinch.shimizu-technology.com`
- **Harbor Finch Catering** — company ID **15**, `demo: true`, employee host `https://harborfinch-catering.shimizu-technology.com`

**Hard rule:** Keep all real MoSa's users (the first pilot admin, the pilot client owners, and all MoSa's employees) **uninvited** throughout G6a (`Invited = 0`, `Active = 0` on MoSa's). Copy this checklist into private evidence storage to record names, timestamps (ChST), deployed SHAs, and pass/fail results. Never commit persona emails, codes, tokens, or backup codes to this public repository.

**Time screens on the demo:** Harbor Finch Kitchen (ID 14) also has the time clock switched on, because it doubles as the time-tracking demo. Ignore the time screens (time clock, timesheets, hours approval) during this run. The MoSa's pilot covers the client portal and the employee app only, without time tracking.

---

## 0. Run header and preflight

| Field | Value |
|---|---|
| Lead / Operator & Reviewers | |
| Date & window (ChST) | |
| Deployed SHAs (Payroll web / worker / employee API / employee site) | |
| RLS status (`rls:status` — expect `enforced`, enforced tables matching `rls:status` EXPECT_RLS at the deployed SHA, kill switch `false`; for example 251/251 Payroll tables + 22 isolated Tax tables = 273 as of December 11, 2026) | |
| MFA status (expect `REQUIRE_MFA=true` on all 3 services, Clerk Require MFA ON) | |
| MoSa's (company 6) **Invited** / **Active** counts before and after G6a (expect `0 / 0`) | |

Preflight checks before starting:
- [ ] Harbor Finch Kitchen (ID 14) and Harbor Finch Catering (ID 15) are seeded (`demo: true`, `api/app/services/demo_company/roster.rb`) with switches on for `employee_portal_enabled`, `subdomain_enabled`, `stubs`, `tax_forms`, and `profile_requests` (`bank_requests` locked off).
- [ ] `PORTAL_EMAIL_NOTIFICATIONS_ENABLED=true` is confirmed (so demo notices actually deliver to allow-listed persona aliases; otherwise record notice rows as `Pending` with reason).
- [ ] Demo persona inbox aliases (allow-listed in `DemoOutbound`), passwords, and backup codes are in the access-logged vault, with **one reviewer using a persona at a time**.
- [ ] Record pre-run firm totals (live client count, KPIs, profitability, billing) for post-run comparison.

---

## 1. Role matrix rehearsal

Verify every role on Harbor Finch Kitchen (ID 14) and Harbor Finch Catering (ID 15). Each capability citation points to `api/app/policies/staff_role_policy.rb`, `api/app/models/user.rb`, `api/app/controllers/concerns/client_portal_access.rb`, or `api/app/services/employee_links.rb`.

### 1.1 Cornerstone staff roles

| # | Role | Rehearsal actions | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| R1 | **`super_admin`** (owner) | Open Settings → **Employee app switch** on ID 14 & 15; open **Users → Reset two-step sign-in** for a demo login; open **Sign in as** (View-As, requires `view_as_allowed`); check **Users** role dropdown for `org_admin`/`super_admin`. | Sees all readiness checks (`Passed`), switch controls, and **Stop demo employee access** (`staff_role_policy.rb:59`). Can reset two-step sign-in for anyone else, including another `super_admin` (only a self-reset is refused), with out-of-band check + fresh second factor (`TwoStepSignInReset.resettable_by?`). Can start 30-min read-only View-As on demo Client Manager and demo Employee 01 (`view_as_grant.rb:28-30`). Can grant/remove `org_admin`/`super_admin` (`staff_role_policy.rb:415-419`). | ☐ Pass ☐ Fail | |
| R2 | **`org_admin`** (Cornerstone principal) | Open **Employee app switch** on ID 14; open **Users → Reset two-step sign-in** on a demo client/employee login and on a `super_admin`; try changing a user to `org_admin` or `super_admin`; check **Sign in as** availability. | Can manage Employee app switch (`staff_role_policy.rb:59`). Can reset two-step sign-in for org staff, demo clients, and demo employees (cannot reset self or any `super_admin`; `TwoStepSignInReset.resettable_by?`). **Cannot** grant or remove `org_admin`/`super_admin` (`staff_role_policy.rb:415-419`). **Cannot** start View-As (`ViewAsGrant.allowed_staff?` requires `super_admin` + `view_as_allowed`, `view_as_grant.rb:28-30` — confirm expected behavior). | ☐ Pass ☐ Fail | |
| R3 | **`admin`** | Open **Users** (invite non-privileged user), **Audit logs**, **Employee app rollout** (email invite, printed code, unlock, revoke, reset sign-up). Try opening **Employee app switch** and **Reset two-step sign-in**. | Full org user management (excluding `org_admin`/`super_admin`), audit log view, and full rollout/printed-code/unlock/revoke/reset controls. **Cannot** access Employee app switch (`403`) or Reset two-step sign-in (`403`, button hidden). | ☐ Pass ☐ Fail | |
| R4 | **`manager`** (assigned to ID 14) | Open Harbor Finch Kitchen (ID 14) **Employee app rollout**, **Branding and Help settings**, **QuickBooks original stubs**, **Employees** (terminate/reactivate), **Changes to confirm**. Try opening **Users**, **Employee app switch**, or Harbor Finch Catering (ID 15, if unassigned). | Full client configuration and rollout management on ID 14 (email invites, **printed sign-up codes**, unlock, revoke, reset sign-up, branding/Help, QB upload, terminate/reactivate, confirm changes). **Cannot** open Users, Employee app switch, Reset two-step sign-in, or unassigned companies (`staff_role_policy.rb:27,31,40,59`). | ☐ Pass ☐ Fail | |
| R5 | **`accountant`** (assigned to ID 14, *without* `client_management`) | Run/approve/commit a demo pay period on ID 14, view stubs, open **Changes to confirm** and confirm one change, open **Employee app rollout** read-only. Try issuing an email invite, creating a printed code, unlocking/revoking an employee link, or editing Branding/Help. | Can run payroll, view stubs, confirm contact changes (`staff_role_policy.rb:147`), and view rollout status. **Refused (403 / controls hidden)** on inviting, printed codes, unlock, revoke, reset sign-up, and branding/Help (`staff_role_policy.rb:121,309-310`). | ☐ Pass ☐ Fail | |
| R6 | **`accountant` + delegated `client_management`** (on ID 14 only) | On ID 14, send an email invite, generate a printed sign-up code, and unlock/revoke a demo link. Switch to an assigned company *without* delegation (or try Employee app switch / Users). | Delegated `manage_client_configuration` and `manage_client_administration` work on ID 14 only (`staff_role_policy.rb:4,383-395`). Revoking `client_management` takes effect on the very next request (`User.uncached`). Still **cannot** open Employee app switch or Reset two-step sign-in. | ☐ Pass ☐ Fail | |

### 1.2 Client portal roles (Harbor Finch Kitchen, ID 14)

| # | Role | Rehearsal actions | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| R7 | **`client` (`client_access_level: "manager"`)** — *Client Manager* | Sign in with mandatory two-step sign-in. View Dashboard, Pay Periods, Employees, **Contact Details** (edit phone/email; test shared-email warning and placeholder block), **Employee app rollout** (send an **email** invite and **Resend invite**), **Change Requests** (approve/reject another employee's address request), **Employee app settings** (branding + Help contacts), and **Support access**. Try creating a **printed sign-up code**, unlocking/revoking/resetting sign-up, or approving own address request (Employee 10). | All client-manager writes succeed on ID 14. **Printed sign-up codes are refused** (`can_print_codes: false`, API 403: `"Only Cornerstone staff can create printed sign-up codes. Send an email invite instead."`, `employee_links.rb:69,76-78`). **Unlock, Revoke, and Reset sign-up** are hidden and refused (`403`, `employee_app_rollout_actions.rb:56`). **Own address request** has no Approve button (`"Another administrator or Cornerstone must review this request."`). Sees zero Catering (ID 15) or live-client data. | ☐ Pass ☐ Fail | |
| R8 | **`client` (`client_access_level: "viewer"`)** — *Client Viewer* | Invite or set `Client User` on ID 14 to `client_access_level: "viewer"`. Sign in with two-step sign-in. View Dashboard, Pay Periods, Contact Details, Employee app rollout, Change Requests, Support access. Try editing a contact, sending an invite, approving an address request, or posting a direct client API write. | Every screen loads read-only with write buttons hidden (`user.rb:196-198`). Every direct write in `/api/v1/client/*` returns **HTTP 403 `client_view_only`** (`"Your access is view-only. Ask your account manager for changes."`, `client_portal_access.rb:17,41-46`). Own notification preferences and document/thread read receipts still work. | ☐ Pass ☐ Fail | |

### 1.3 Employee and dual-role identities

| # | Identity / state | Demo persona (ID 14 / ID 15) | Rehearsal actions | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|---|
| R9 | **`portal_employee` — single employer** | Employee 01 (ID 14) | Complete email invite → DOB + SSN-4 → Terms → account creation + SMS two-step setup. View Home, Pay, PDF, W-2GU, My info, Help. Try opening the staff/client Payroll URL while signed in. | Sees only Employee 01's Kitchen records on `harborfinch.shimizu-technology.com`. Staff/client Payroll URL shows no staff or client pages (`employee_role_separation_spec.rb`). | ☐ Pass ☐ Fail | |
| R10 | **`portal_employee` — printed code + lockout + revoke** | Employee 07 (ID 14) | Fail DOB/SSN-4 5 times → staff unlocks → sign up with staff-issued 10-letter code + two-step → staff revokes access while signed in. | Generic error each try; locked for 24 h on 5th try; staff unlock restores activation; revoke immediately ends session (`"Your access has ended"` on next tap; signing in again shows no pay). | ☐ Pass ☐ Fail | |
| R11 | **`portal_employee` — two employers** | Employee 06 (ID 14 + ID 15) | Claim/sign up at both Harbor Finch Kitchen (ID 14) and Harbor Finch Catering (ID 15) using one Clerk login. Open each host separately. | `harborfinch.shimizu-technology.com` shows **only** Kitchen pay/branding; `harborfinch-catering.shimizu-technology.com` shows **only** Catering pay/branding. Swapping `X-Employee-Link-Id` across hosts returns 404. | ☐ Pass ☐ Fail | |
| R12 | **Dual-role client manager + employee** | Client Manager + Employee 10 (ID 14) | Staff invites Employee 10 (ticking same-person login confirmation). Client Manager signs in on `harborfinch.shimizu-technology.com` → **Add your employee access** (fresh second factor) → submits own address change request. | Same Clerk login works on both Payroll (client portal) and employee site with one MFA enrollment. Own address request cannot be self-approved; requires another client manager or Cornerstone. | ☐ Pass ☐ Fail | |
| R13 | **Terminated before app** | Employee 04 (ID 14) | Attempt to invite Employee 04 from rollout or employee panel. | Refused (`"Only active employees can be invited"`, `employee_links/invite.rb:38`). | ☐ Pass ☐ Fail | |
| R14 | **Former employee → rehire** | Employee 03 (ID 14) | Sign up with printed code → staff terminates with today's date → verify read-only former access → staff reactivates and issues a new printed code → sign back in. | Status flips to **Former**; employee sees `"You're viewing your past pay"` read-only (no contact/address edits, no Next payday). Reactivation sets **Not invited** (no auto-email). New code shows **Welcome back** and reuses the same login with pre-termination sessions fenced off. | ☐ Pass ☐ Fail | |

---

## 2. Notice and email delivery rehearsal

Every notice below must deliver **only** to allow-listed demo persona aliases (`DemoOutbound`), carry **zero** pay amounts, SSNs, or passwords, and match the audience rules in `api/app/services/portal_notifications.rb` and `api/app/services/employee_documents/tax_form_notice.rb`.

| # | Notice / email | Trigger | Intended recipient(s) | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|---|
| N1 | **Client portal invite** | `demo:invite_clients` or **Users → Invite User** (demo allow-listed address) | Invited client persona | Delivered with sign-in/accept link bound to Clerk invitation metadata + nonce (`users#invite_email_delivered` audited). | ☐ Pass ☐ Fail | |
| N2 | **Employee email invite (new sign-up)** | **Invite → Email** on Employee 01 | Employee 01 persona inbox | Branded email from Harbor Finch Kitchen stating link works once and expires in 14 days; links to `harborfinch.shimizu-technology.com`. | ☐ Pass ☐ Fail | |
| N3 | **Employee email invite (existing-login claim)** | **Invite → Email** on Employee 10 (Client Manager's email, confirmed same person) | Client Manager persona inbox | Points to signing in to add employee access (not creating a second account). | ☐ Pass ☐ Fail | |
| N4 | **Resend employee invite** | **Resend invite** on unused invite (Employee 01) | Employee 01 persona inbox | New link arrives and works; prior email link immediately fails with generic error. | ☐ Pass ☐ Fail | |
| N5 | **Pay stub ready / corrected notice** | Commit a Kitchen pay run / issue corrective paycheck for Employee 08 | Active linked employees with verified personal email | Generic notice (`"Your pay stub for <date>..."` / `"Your pay stub for <date> was corrected"`) with link to `/pay`; no amounts or SSN (`tax_form_notice.rb:137-143`). | ☐ Pass ☐ Fail | |
| N6 | **W-2GU tax document notice** | Post 2026 W-2GU copies for ID 14 (`employee_tax_forms/post_copies`) | Active/former linked employees with verified email | Subject is exact **`IMPORTANT TAX RETURN DOCUMENT AVAILABLE`**; body names Harbor Finch Kitchen, states paper copy still comes as usual, links to `/taxes`, zero amounts/SSN (`tax_form_notice.rb:19,147-160`). | ☐ Pass ☐ Fail | |
| N7 | **Address approval requested** | Employee 01 submits home-address change | **Client Managers only** (`client_managers_only: true`, `portal_notifications.rb:142`) | Delivered to Client Manager; **not** delivered to Client Viewer. | ☐ Pass ☐ Fail | |
| N8 | **Address request decided** | Client Manager approves/rejects Employee 01 / Employee 07 request | Submitting employee (`employee_address_decisions`, `portal_notifications.rb:163`) | Employee receives decision notice; no sensitive personal details leaked in subject. | ☐ Pass ☐ Fail | |
| N9 | **Contact changes to confirm (staff)** | Employee updates mobile/email or address is approved | Assigned Cornerstone staff (`contact_confirmations`, `portal_notifications.rb:42-45`) | Appears in staff digest/alert and increments the Pay Periods **Changes to confirm** banner. | ☐ Pass ☐ Fail | |
| N10 | **Employee app follow-ups (lockout / expiring)** | Employee 07 locks out (5 bad tries) / Employee 09 invite approaches expiry | Cornerstone staff (`employee_app_follow_ups`, `portal_notifications.rb:46-49,132-133`) | Staff receives follow-up alert and sees row under **To do** on **Employee app rollout**. | ☐ Pass ☐ Fail | |
| N11 | **Demo outbound containment (negative)** | Attempt to invite or notify a non-allow-listed outside email address on ID 14 | None | Refused before send; outbound Resend and Clerk logs show **zero** send requests to that address (`DemoOutbound`). | ☐ Pass ☐ Fail | |

---

## 3. Access, isolation, and stop-path outcomes

| # | Control | Check | Expected result | Pass/Fail | Notes |
|---|---|---|---|---|---|
| A1 | **Global MFA enforcement** | Sign in with an unenrolled test login; sign in with passkey-only (no SMS/TOTP); sign in with password + SMS code; perform a step-up action after >10 min idle. | Unenrolled and passkey-only sessions are refused (`mfa_enrollment_required` + `authentication#mfa_required_denied` audit). Password + SMS (or passkey with SMS/TOTP enrolled) succeeds. Step-up prompts for a **fresh second factor** (`level: "second_factor"`). | ☐ Pass ☐ Fail | |
| A2 | **In-app two-step reset (#905)** | As `super_admin` or `org_admin`, open **Users → Reset two-step sign-in** on a disposable demo employee/client login, record identity check, leave **Sign them out everywhere** checked, confirm with admin fresh second factor. | Clerk factors/passkeys removed and active sessions ended; paired `users#two_step_reset_requested` and `users#two_step_reset` audit events written; target user is prompted to re-enroll two-step on next sign-in. | ☐ Pass ☐ Fail | |
| A3 | **Enforced RLS & cross-tenant isolation** | As Client Manager on ID 14, try accessing ID 15 (Catering) or a live company ID by URL/API. Open Catering Employee 11's invite link on the Kitchen host. Sign in as Kitchen-only Employee 01 on the Catering host. | Every cross-company attempt returns uniform 404 (or unavailable/access-ended screen) with `Cache-Control: no-store` and zero cross-company rows; employee service logs show zero RLS guard errors and zero 5xx. | ☐ Pass ☐ Fail | |
| A4 | **Demo vs. live identity boundary** | Verify demo logins cannot be assigned to live companies, and a live login cannot claim/open a demo link (`employee_links.rb:230-235`, `company_assignment.rb:85-88`). | Refused at write and request boundaries. | ☐ Pass ☐ Fail | |
| A5 | **View-only Support access** | Start View-As (`super_admin` + `view_as_allowed`) on Client Manager and on Employee 01; attempt a write in each; check **Support access** as Client Manager. | Persistent "View only" banner; every write returns 403 `view_as_read_only`; both sessions appear in **Support access** without internal reasons; audit rows attribute `real_user_id`. | ☐ Pass ☐ Fail | |
| A6 | **Stop path (company switch & Demo kill switch)** | Turn off `employee_portal_enabled` on ID 14 → wait ~1 min → reload signed-in employee session → turn back on. (Optional/final: verify **Stop demo employee access** kill switch behavior if scheduled.) | Off: phone/desktop shows `"The employee app isn't available right now"` + `"Your pay stubs still come the usual way."` On: access returns without new invites. | ☐ Pass ☐ Fail | |
| A7 | **Zero real-firm bleed** | Compare firm live client count, KPIs, profitability, billing, filing logs, AIRE logs, Cornerstone Tax logs, and MoSa's rollout counts (`Invited = 0`, `Active = 0`) against preflight baseline. | Identical to baseline; zero filings, zero AIRE/Tax activity, zero real-client emails or invites. | ☐ Pass ☐ Fail | |

---

## 4. G6a Sign-off

| Field | Value |
|---|---|
| Rows passed / failed / pending | |
| Issues opened (IDs) | |
| G6a result (`PASS` / `HOLD — fixes required`) | |
| Verified by (owner / Cornerstone preparer / Cornerstone checker) and date (ChST) | |
| Approved to proceed to G8 / real-pilot read-only check (Cornerstone CPA / Qualified Individual) | |
