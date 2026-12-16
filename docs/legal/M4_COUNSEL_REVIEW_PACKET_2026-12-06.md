# Cornerstone Payroll employee app: review packet for [Firm]

**Status:** **PARALLEL SPECIALIST REVIEW — NOT A LAUNCH GATE.** Per Shimizu Technology's December 11, 2026 operating decision, outside legal and agency reviews run in parallel and no longer block the MoSa's Hotbox Milestone 4 employee-app pilot. Every question in §5.1 and §5.2 now has a researched working position in [M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md](M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md), every pilot document has been finalized in `docs/legal/final/` (versioned and editable), and all remaining specialist/agency questions are prioritized by risk in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md).
**Date:** December 6, 2026 (status updated December 11, 2026; refreshes the November 24, 2026 draft from PR #547).
**Prepared by:** Shimizu Technology, for Cornerstone Accounting and Business Management.
**Codebase baseline:** `Shimizu-Technology/cornerstone-payroll` `origin/main` at `3f963cc08` (December 6, 2026); finalized companion documents verified against `78df1e56d` (December 11, 2026).
**Sources:** [Milestone 4 build plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md), [Milestone 3 build plan](../MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md) §5.1, [Guam legal compliance research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md), [Product architecture decision](../PRODUCT_ARCHITECTURE_DECISION_2026-11-19.md) §6, [Two-step sign-in rollout runbook](../rollout/MFA_ROLLOUT_RUNBOOK.md), and [Employee app go-live runbook](../rollout/M4_GO_LIVE_RUNBOOK.md).

This packet sets out facts, questions, and drafting requirements for counsel. It is not legal advice and does not draw legal conclusions. Statutory references come from our research brief (attachment 1), which marks verification status for each source; where the brief marks a source `[Primary, not re-read]` or `[Not found]`, this packet preserves that mark.

> **Parallel review & sign-off map (updated December 11, 2026)**
>
> - **Finalized & ready for pilot activation (editable and versioned; parallel specialist review tracked in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md)):** our researched answers to §5.1 and §5.2 ([M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md](M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md)), final Employee App Terms and Privacy Notice (`Version 2026-12-11` in `docs/legal/final/` and `web/deploy/employee/legal/employee-terms-2026-12-11.html` / `employee-privacy-2026-12-11.html`), final electronic-delivery consents (`docs/legal/final/electronic-pay-statement-consent-2026-12-11.md` and `electronic-w2gu-consent-2026-12-11.md`; `delivery_consent` remains off for live clients while paper continues in M4), and final written pilot carve-out for MoSa's first admin (`docs/legal/final/pilot-carve-out-first-admin-2026-12-11.md`).
> - **For Cornerstone's CPA / Qualified Individual to sign or send (final quality, ready now):** the three agency inquiry letters ([agency-inquiry-letters-2026-12-11.md](final/agency-inquiry-letters-2026-12-11.md)), Cornerstone's Qualified Individual designation and WISP adoption with Shimizu's finalized platform addendum ([WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md](../security/WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md)), and internal Milestone 4 acceptance sign-off before any client admin invite.
> - **Parallel outside-counsel review (non-blocking for Wave 0 pilot):** long-form Client Service Agreement / DPA (§6.1), IRC § 7216 & Singapore hosting review (HIGH priority), Guam DRT/GDOL written replies before electronic-only delivery, and validation of our working positions in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md).

---

## 1. What we're asking [Firm] to do (parallel review)

Per our December 11, 2026 operating decision, outside review runs **in parallel** with the MoSa's pilot rather than acting as a launch gate. Our researched working positions and finalized versioned documents are already prepared so counsel can review, redline, and prioritize efficiently:

1. Prioritize the **HIGH-risk** items in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) first — especially IRC § 7216 / Singapore hosting (A4), the long-form Client Service Agreement & Data Processing Addendum (§6.1 / A5 / A6), and FTC Safeguards Rule scope (A3).
2. Review our researched positions on §5.1 and §5.2 ([M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md](M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md)) and flag any wording edits needed to our versioned Employee App Terms, Privacy Notice, electronic-delivery consents, or Wave 0 pilot carve-out (`docs/legal/final/`).
3. Review the written agency answers Cornerstone collects from Guam DRT, Guam DOL, and CSED (§7) before electronic-only delivery (tax year 2027) or Milestone 5 turns on.
4. Send a fee quote and rough timeline focused on the prioritized items in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md).

The questions in §5.3 do not block Milestone 4 and are included only so counsel can see what comes next.

---

## 2. Parties

| Party | Role |
|---|---|
| **Cornerstone Accounting and Business Management** ("Cornerstone") | A Guam CPA firm. Cornerstone runs payroll for its client employers: calculates pay, prepares returns, assists with EFTPS/Guam deposits, and prepares W-2GUs. Clients sign their own Form 941s; our research found no Form 8655 on file, so it treats Cornerstone as a payroll service provider rather than an IRS reporting agent (research Part 5). Cornerstone also prepares tax returns, which our research treats as covered by the FTC Safeguards Rule (research Q8). On December 6, 2026, Shimizu Technology asked Cornerstone's CPA / Qualified Individual to confirm Qualified Individual designation under 16 CFR 314.4(a) and whether Cornerstone already has a WISP; confirmation is recorded in WISP Addendum §13. |
| **Shimizu Technology** | Builds and operates Cornerstone Payroll (`payroll.shimizu-technology.com`, API, worker, employee API, and employee site) and hosts data through the sub-processors in §4. |
| **MoSa's Hotbox** ("MoSa's") | Cornerstone's live client and the first pilot employer for the employee app. MoSa's pays employees through its own bank's ACH; neither Cornerstone nor Shimizu holds MoSa's payroll funds (research Part 5; M4 plan §2). Three MoSa's admins will use the client portal and are also on MoSa's payroll: the pilot client's day-to-day admin (first pilot user) and the two pilot client owners. |
| **MoSa's employees** | Sign in to view only their own payroll records. Their employer owns the payroll record. |

---

## 3. What the employee app does in Milestone 4

The app is a phone-friendly web application on MoSa's own address (`mosas.shimizu-technology.com`). An employee receives an email invite from MoSa's (or a one-time printed sign-up code issued by Cornerstone staff), verifies their date of birth and the last 4 digits of their SSN, sets up or signs into their account with two-step sign-in, and sees only their own records.

**What it does (built and merged on `origin/main` `3f963cc08`, switched off per company):**

- **Mandatory two-step sign-in (MFA) for every user.** Enforced in production since December 5, 2026, 6:00 PM ChST (`REQUIRE_MFA=true` on Payroll web, worker, and employee API; Clerk "Require multi-factor authentication" ON; `api/app/services/mfa_policy.rb:22-53`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`). Default second factor is a **Clerk SMS verification code** (Guam is on Clerk's SMS allowlist) plus single-use backup codes, with optional authenticator app (TOTP) and optional passkey once SMS or TOTP is enrolled. Passkey-only sign-in without SMS or TOTP enrolled is refused by the API (`mfa_policy.rb:47-53`). Every protected action (contact edits, link claim/reactivation, switch changes, support view) requires a fresh second factor within 10 minutes (`mfa_policy.rb:31-45,65-67`). An authorized `super_admin` or `org_admin` can reset another user's two-step sign-in in-app after an out-of-band identity check and a fresh second factor (`api/app/services/two_step_sign_in_reset.rb`, live December 6, 2026 via PR #905).
- **Database-level company separation (PostgreSQL RLS).** Enforced in production since December 1, 2026 across all 213 protected tables (203 directly scoped + 10 parent-scoped; `api/lib/rls_tables.rb:7-103`).
- **Pay stubs.** Each paycheck, the same PDF stub Cornerstone prints (`api/app/services/pay_stub_generator.rb:182`, SSN truncated to last 4 digits), frozen when posted so later downloads match what the employee first saw. Corrections post as a separate "Corrected" stub.
- **Earlier 2026 QuickBooks pay history.** For January–August 2026 checks before MoSa's moved to Cornerstone Payroll, staff upload the original QuickBooks stub PDFs, match each page by hand to the employee and check, and post them as "Original QuickBooks stub" (`api/app/controllers/api/v1/admin/quickbooks_stub_uploads_controller.rb`). Unmatched or duplicate pages cannot be posted. Shimizu Technology's owner confirmed on November 24 that MoSa's QuickBooks stub PDFs do not print full SSNs; the automated SSN scan stays on as a safeguard (M4 plan §0).
- **2026 Form W-2GU copies.** Copies B and C post in the app **alongside** paper W-2GUs, which are still furnished on paper as usual. Copies post only once the company's W-2 readiness is marked current (`api/app/services/w2_gu_official_copies.rb`). The notice email uses the subject line `IMPORTANT TAX RETURN DOCUMENT AVAILABLE`, contains no amounts or SSNs, and links to `/taxes` (`api/app/services/employee_documents/tax_form_notice.rb:19,147-160`). Copies remain posted at least through October 15, 2027.
- **Contact changes and employer-approved address changes.** Employees can update mobile phone, personal email (with code verification), and emergency contacts after a fresh second-factor check. Home-address changes create a request reviewed by a client manager (nobody can approve their own address request; `api/app/controllers/api/v1/client/employee_change_requests_controller.rb:116,145`). Cornerstone sees every applied change on **Changes to confirm** (`api/app/controllers/api/v1/admin/employee_contact_changes_to_confirm_controller.rb`).
- **Role-separated client portal and staff-only printed codes.** Client logins now have `client_access_level` of `manager` (full client writes, email invites/resends, address approvals) or `viewer` (read-only; `api/app/models/user.rb:9,196-198`, `api/app/controllers/concerns/client_portal_access.rb:13-53`). Only Cornerstone staff can issue printed one-time sign-up codes, because printed codes bypass the email-on-file check at activation (`api/app/services/employee_links.rb:69-78`).
- **View-only "Sign in as" support access.** Restricted to `super_admin` users with `view_as_allowed` (`api/app/models/view_as_grant.rb:28-30`). Requires a fresh second-factor check and a written reason, lasts at most 30 minutes, shows a persistent "View only" banner, blocks all HTTP writes and database writes (`while_preventing_writes`), logs every start/read/end attributed to `real_user_id`, and appears in the client's **Support access** log (`docs/security/M4_SECURITY_VERIFICATION.md` §2.3).
- **Legal clickwrap and help links.** Sign-up and link claim require accepting the server-published Terms version and record the accepted version and digest (`web/src/employee/signup.tsx`, `docs/rollout/M4_EMPLOYEE_APP_SWITCH.md` "Loading the Terms version"). Current finalized HTML files (`Version 2026-12-11`) are at `web/deploy/employee/legal/employee-terms-2026-12-11.html` and `employee-privacy-2026-12-11.html` (and mirrored in `docs/legal/final/`).

**What Milestone 4 does not do:**

- **No bank changes.** Employees see "Direct deposit" or "Paper check" read-only and are told to ask their employer. `employee_portal.features.bank_requests` is locked off in code (`api/app/services/company_features.rb:9,170`).
- **No electronic-only delivery.** Paper stubs and paper W-2GUs continue for everyone in Milestone 4. `delivery_consent` stays off for live clients until counsel approves the disclosure wording and DRT confirms W-2GU treatment; earliest electronic-only W-2GU use is tax year 2027.
- **No application-sent text messages.** Payroll itself does not send pay, shift, or marketing texts. **Change since November 24:** Clerk sends **SMS verification codes** for two-step sign-in when a user enrolls SMS (see question B1 and C3 below, and draft Terms/Privacy wording to align).
- **No acting for another user at launch.** "Sign in as" is strictly view-only in Milestone 4 (`api/app/models/view_as_grant.rb:14`). Full acting-as support (M4-13) is deferred until after wave 1.
- **No client-managed employee lifecycle or M5 onboarding/W-4/document uploads for MoSa's wave 1.** Those switches stay off for MoSa's in wave 1.
- **No 1099 copies** (MoSa's has no contractors) and **no languages other than English.**

### Rollout order (updated for February 2027 pilot)

1. **Cornerstone internal sign-off (G6a + G8a):** Cornerstone staff reviewers independently run the desktop and phone acceptance scripts on the isolated production demo companies (**Harbor Finch Kitchen**, ID 14, and **Harbor Finch Catering**, ID 15; `demo: true`) with enforced RLS and global MFA on. Shimizu Technology's owner and Cornerstone's CPA / Qualified Individual run a read-only View-As check on MoSa's with zero invites sent. Cornerstone's CPA / Qualified Individual signs off internal G8a.
2. **Pilot client's day-to-day admin first (G6b / G8b):** After G2 (WISP) is adopted and the Wave 0 written pilot carve-out (signed by pilot client owners, the pilot client's day-to-day admin, Cornerstone, and Shimizu) is executed, the pilot client's day-to-day admin is invited as client manager and claims their own employee record.
3. **Pilot client owners (wave 0):** Next, the pilot client owners are invited as client admins and claim their own employee records. All three admins use the app through **one full pay period**.
4. **MoSa's employees (wave 1):** Target February 2027 (after 2026 year-end filings close by Feb 1), once all nine gates (G1–G9) and contact details (G7) are complete.

---

## 4. Data held and sub-processors

**Employee data already held by Cornerstone Payroll** (`web/src/pages/legal/PrivacyPolicy.tsx:56-80`): legal name, home address, phone, email, date of birth, SSN, job and employment details, pay rates and history, hours, W-4 elections, deductions (including garnishments), bank details if provided by an employer (none stored for MoSa's), staff notes, and payroll outputs (stubs, checks, W-2GUs).

**Added by the employee app:** the employee's login identity (sign-in email, credentials/passkeys/MFA factors held by Clerk), verified personal email and mobile number, emergency contacts, home-address change requests and approvals, accepted Terms version, optional delivery consent records (when enabled), and an audit log of employee sign-ins, views, and PDF downloads (`api/app/controllers/api/v1/employee_portal/base_controller.rb:17,44-46`).

**Field-level encryption in PostgreSQL:** SSNs, bank routing/account numbers, contractor EINs, tax ID history, sensitive change-request payloads, assisted W-4 session IDs, email-change verification challenges, notification delivery payloads, historical worker snapshots, and integration secrets are encrypted with Active Record Encryption before reaching Postgres (full table with file paths in attachment 3, §4.2). All traffic uses HTTPS (`api/config/environments/production.rb:31,34`).

### Sub-processors (checked against `web/src/pages/legal/PrivacyPolicy.tsx:4-25` and code on Dec 6, 2026)

| Provider | What it does | Data location |
|---|---|---|
| **Render** | Runs the Payroll API web service, background worker, and dedicated employee API (`cornerstone-payroll-employee-api`) | **Singapore** |
| **Neon** | Hosts the PostgreSQL database (RLS enforced on 213/213 protected tables) | **Singapore** |
| **Cloudflare** | DNS, network edge, and R2 private file storage for uploaded documents and generated files (stubs, checks, reports) | United States or other countries |
| **Netlify** | Hosts the static frontend bundles (staff/client site and separate employee site) | United States or other countries |
| **Clerk** | Sign-in, invitations, two-step verification (SMS codes to Guam, authenticator app, passkeys, backup codes), and sessions | United States or other countries |
| **Resend** | Sends transactional email (invitations, stub/W-2GU notices, portal alerts) | United States or other countries |
| **Google** | Optional "Sign in with Google" and Google Fonts | United States or other countries |
| **PostHog** | Optional privacy-scrubbed anonymous device-level usage analytics (`VITE_PUBLIC_POSTHOG_ENABLED`; mounted on both staff and employee builds in `web/src/employee-main.tsx:20`, off in staging and support sessions, `#token=` stripped first, IP discarded, no names/emails/IDs/amounts/text/recordings, honors DNT/GPC; pending counsel review per tracker #11) | United States (default `https://us.i.posthog.com`, `web/src/lib/analytics.ts:7`) |
| **OpenRouter** (and upstream model provider) | Optional AI-assisted tools for Cornerstone staff only (timecard images, pasted payroll emails, invoice drafts), only when enabled and invoked by staff | United States or other countries |

**Note for counsel on PostHog and Google/OpenRouter:** Unlike the November 24 draft, the employee web build now mounts the shared privacy-scrubbed PostHog module behind `VITE_PUBLIC_POSTHOG_ENABLED` (`web/src/employee-main.tsx:13-24`; see [COUNSEL_REVIEW_TRACKER.md](COUNSEL_REVIEW_TRACKER.md) item #11). Please confirm required notice disclosures for PostHog (before enabling it for real users), Sentry, Google, and OpenRouter, as well as the separate Cornerstone Tax app's hosting region and work-hour/return-data boundary (G2 check).

---

## 5. Questions for counsel

### 5.1 Needed before real employees go live (from research brief Part 3)

Six of the twelve launch questions in our research brief apply to Milestone 4:

**A1 (research Part 3, Q2). Electronic pay stubs.** "Under Guam UETA, is an employee's in-app click-through enough agreement to receive § 3212 pay statements electronically? Must a paper option stay available indefinitely?"

- Background: 22 GCA § 3212(a) requires itemized deductions on a pay statement or check stub given to the employee at payment. Guam UETA (18 GCA ch. 91) applies only where parties agree to transact electronically (§ 91105(b)), a party may refuse and cannot waive that right (§ 91105(c)), and a record is not capable of retention if printing/storage is inhibited (§ 91108) [Confirmed]. Guam DOL has published no guidance on electronic pay stubs [Not found].
- In Milestone 4, paper continues for everyone. We need this answer and §6.3 wording before any employee can switch to electronic-only.

**A2 (Q4). Retention.** "Which regulation sets GDOL's 'six (6) years,' and how does it square with the 3 years in § 3212 for pay-stub copies?"

- Background: the GDOL FLSA Handbook cites 6 years; we did not locate the underlying regulation [Not found] (research Q5). This sets retention periods for posted stubs, W-2GUs, former-employee access windows, the privacy notice, and the WISP disposal schedule.

**A3 (Q5). FTC Safeguards Rule.** "Is Shimizu Technology a 'financial institution' under the FTC Safeguards Rule because of payroll processing, or only Cornerstone's service provider? Same question for Cornerstone's payroll work, as distinct from its tax preparation."

- Background: Cornerstone's tax preparation is treated as covered, and Shimizu is at minimum a service provider overseen by contract under 16 CFR 314.4(f) (research Q8). Also confirm whether small-entity relief under 16 CFR 314.6 [Primary, not re-read] applies and whether Cornerstone Tax's hosting region or data flows affect Cornerstone's WISP or § 7216 analysis.

**A4 (Q6). IRC § 7216.** "Does § 7216 (or Guam's mirror) apply to payroll and W-2GU data that Cornerstone processes? Do any employee-app features need § 7216 consents?"

- Features in scope: posting W-2GU copies to employees, W-2GU notice emails, view-only "Sign in as", and future acting-for-user support (B3). Research cites Treas. Reg. § 301.7216-2 as [Primary, not re-read].

**A5 (Q7). Breach notification.** "Who is the 'owner or licensee' of employee data under 9 GCA § 48.30: the employer, Cornerstone, or both? Who sends breach notices?"

- Background: a maintainer that does not own the data notifies the owner "as soon as practicable following discovery" (§ 48.30(c)); the owner or licensee notifies Guam residents "without unreasonable delay" (§ 48.30(a)). Separately, 16 CFR 314.4(j) requires FTC notice within 30 days of discovering unauthorized acquisition of unencrypted customer information of 500+ consumers (research Q8).

**A6 (Q8). Client agreement & accountancy rules.** "What penalty allocation and liability caps are typical for Guam payroll service agreements? Cornerstone today assists with EFTPS deposits and prepares returns that clients sign, with no Form 8655 on file (Part 5). Does the Guam Board of Accountancy have rules on Cornerstone offering software?"

- The research brief found no Guam Board of Accountancy software rules [Not found].

### 5.2 Milestone 4 design questions (updated to Dec 6, 2026 facts)

**B1 (updated). Mandatory two-step sign-in (MFA) across every user, including employees.**
*What changed since November 24:* We retired the earlier plan to exempt employee-only logins and we do **not** need an interim compensating-controls memo. Since December 5, 2026 (6:00 PM ChST), `REQUIRE_MFA=true` is live on all three production services and Clerk "Require multi-factor authentication" is ON for every user — Cornerstone staff, client admins, and employees (`api/app/services/mfa_policy.rb:22-53`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`).

- **What is enforced today:**
  - First factor (password, Google, or email verification code) plus a **second factor** (default: Clerk SMS verification code to Guam numbers + single-use backup codes; optional authenticator app TOTP; optional passkey **only** after SMS or TOTP is enrolled).
  - The API requires both `two_factor_enabled == true` and `fva[1] >= 0` (`mfa_policy.rb:47-53`), refusing email-code-only new-device sessions and passkey-only sessions without SMS/TOTP.
  - Protected changes require a fresh second factor within 10 minutes.
  - Authorized admins (`super_admin`, `org_admin`) can reset a user's two-step sign-in in-app only after an out-of-band identity check (in person or callback to a number on file, never email/text alone) and the admin's own fresh second factor (`api/app/services/two_step_sign_in_reset.rb`).
- **Questions:**
  1. Does this two-step setup satisfy 16 CFR 314.4(c)(5) and 314.2(k) (two distinct factor categories) for staff, client admins, and employees — including when a user enrolls SMS plus a passkey?
  2. Does Clerk sending transactional SMS verification codes for two-step sign-in require specific SMS consent wording in the Employee App Terms / Privacy Notice (note that the current December 1 drafts say *"The app does not send text messages today"* and should be reconciled with Clerk SMS MFA), or trigger FCC/TCPA requirements (see also C3)?

**B2. Pilot client's day-to-day admin entering first under a written pilot carve-out.**
The pilot client's day-to-day admin manages MoSa's day to day and is on its payroll. After Cornerstone finishes internal acceptance (G6a + G8a) and adopts the WISP (G2), we plan to invite the pilot client's day-to-day admin first — before the pilot client owners and other employees — under a written pilot carve-out signed by the pilot client owners, the pilot client's day-to-day admin, Cornerstone, and Shimizu while parallel counsel review continues. All pre-invitation gates (G2 WISP, G3 MFA, G4 RLS, G5 employee platform, G8a acceptance, G9 security scan) are required before invitations go out.

- Is our finalized first-user carve-out ([pilot-carve-out-first-admin-2026-12-11.md](final/pilot-carve-out-first-admin-2026-12-11.md)), including its Section 8 liability cap, warranty disclaimer, and limited mutual indemnity, enforceable under Guam law while the long-form CSA/DPA is being finalized?
- What edits (if any) are needed before expanding from Wave 0 to Wave 1?

**B3. Support "Sign in as" (view-only now; acting-for-user later in M4-13).**
View-only "Sign in as" is built for `super_admin` users with `view_as_allowed` (fresh second factor, written reason, 30-minute limit, persistent banner, all writes refused, logged and visible in the client's **Support access** page; `api/app/models/view_as_grant.rb`). After wave 1, M4-13 plans an acting-for-user mode controlled by a per-company client setting ("Allow Cornerstone support to act for our users"), with dual attribution ("Changed by [Staff] for [Employee]"), user notification, and hard blocks on personal legal acts (terms, delivery consents, W-4/policy signatures, payroll approval, bank changes, sign-in security, user access).

- Does view-only "Sign in as" need explicit disclosure in the Employee Privacy Notice and CSA/DPA, given that Cornerstone staff already see payroll data in the admin app?
- For future acting-for-user mode (M4-13): is the client company toggle plus privacy notice and recorded reason enough, or is per-action employee consent required? What notice timing (before/during/after), audit attribution, and list of non-delegable acts should apply?

**B4. Original QuickBooks stubs (January–August 2026).**
Shimizu Technology's owner confirmed on November 24 that MoSa's QuickBooks stub PDFs do not print full SSNs, and the upload tool keeps an automated SSN scan safeguard.

- Anything to watch in posting historical QuickBooks stub PDFs that employees already received on paper?
- If another client's QuickBooks PDFs ever show more than 4 SSN digits, must they be redacted (Guam 9 GCA ch. 48 treats ≤ 5 digits as redacted; our stubs show 4) before posting, and should a redacted copy carry a different label than "Original QuickBooks stub"?

**B5. Client managers approving employees' home-address changes.**
Client managers (not Cornerstone) approve or reject employee address requests, and the new address updates the employee record (where W-2GUs are mailed). Nobody can approve their own request (`api/app/controllers/api/v1/client/employee_change_requests_controller.rb:116`). Cornerstone confirms each applied change on **Changes to confirm**, without blocking payroll runs.

- How should responsibility be allocated in the CSA if a client manager approves an inaccurate or fraudulent address?
- Should Cornerstone confirmation be required before mailing a W-2GU to a newly changed address?
- Should the app or employer send a notice to the employee's prior email/address when an address changes?

### 5.3 Later (not needed for Milestone 4)

| # | Question (research Part 3) | When it matters |
|---|---|---|
| C1 | **Q1, direct deposit:** 22 GCA § 3212(b) ("cash or check"), employee consent, payroll cards, and MoSa's December 2024 direct-deposit memo/form. | Before bank changes turn on (M5+). Counsel may still wish to flag any current-practice issue on MoSa's memo sooner. |
| C2 | **Q3, meal waivers:** written form, standing vs. per-shift waiver, and "more than 5 hours" vs. "5 hours or more". | Milestone 6 (timekeeping). |
| C3 | **Q9, SMS/TCPA:** informational vs. transactional texts under FCC 26-67, autodialer scope, and who is the "caller". | Note: Clerk SMS MFA codes are already live for two-step sign-in (see B1); broader pay/shift texts remain off until an application SMS provider is chosen. |
| C4 | **Q10–Q11, biometrics and geolocation** at clock-in, and BYOD phone rules. | Milestone 6 (timekeeping/kiosks). |
| C5 | **Q12, FUTA** confirmation and exceptions for Guam employers. | General payroll; not the employee app. |
| C6 | **Q13–Q16:** holding client funds, Cornerstone as I-9 representative, H-2B monthly reports, and UETA benefit notices. | Only if those services start. |

---

## 6. Documents to commission

### 6.1 Client Service Agreement (CSA) and Data Processing Addendum (DPA)

**Structure to settle first:** Should this be one three-party agreement (Client–Cornerstone–Shimizu) or two agreements (Cornerstone–Client plus Cornerstone–Shimizu)?

**Must cover** (M3 plan §5.1; research Q8, Q12):
- Entity roles: employer owns payroll data; Cornerstone is payroll service provider (not Form 8655 reporting agent unless separately executed); Shimizu is software operator/sub-processor.
- Confidentiality meeting Cornerstone's AICPA duty (ET § 1.700.040 [Secondary]).
- Security schedule mapped to 16 CFR 314.4 and service-provider oversight (§ 314.4(f)), incorporating attachment 3.
- Scope, employer/provider duties, penalty allocation, liability caps (A6), indemnity, insurance, Guam governing law.
- Permitted uses (no sale, no AI training without written consent), sub-processor list (§4) and change notice, and **Singapore hosting** for API servers and database.
- Breach notice to Cornerstone/client within a fixed window (e.g., 72 hours; Guam's "as soon as practicable" floor), cooperation on resident and FTC notices (A5).
- Audit rights / SOC 2 roadmap; retention, return, and deletion on termination with statutory retention carve-outs (A2).
- IRC § 7216 consent language if A4 requires it.
- Electronic records authorization and Milestone 4 responsibilities: client managers enter employee contacts, send email invites, and approve address requests (B5); Cornerstone staff alone issue printed codes; view-only "Sign in as" and future acting-for-user toggle (B3); bank changes off.
- "Not legal advice" clause.

### 6.2 Employee App Terms of Use and Employee Privacy Notice

Finalized `Version 2026-12-11` HTML files live in `web/deploy/employee/legal/employee-terms-2026-12-11.html` and `employee-privacy-2026-12-11.html` (mirrored in `docs/legal/final/employee-terms-2026-12-11.md` and `employee-privacy-2026-12-11.md`), replacing the December 1 drafts (kept in git history only). They become user-facing when published to `EmployeeTermsVersion` (`bin/rails employee_terms:publish`), and any later counsel edits ship cleanly as a new immutable version.

**Must cover:** eligibility and employer control of records; no employment contract; acceptable use and account security (including mandatory two-step sign-in and Clerk SMS verification codes — reconciling the current draft's "does not send text messages" line); data collected and why; who sees it (employer, Cornerstone, Shimizu, sub-processors in §4, government agencies, Singapore data location); view-only support sessions (and future acting-as rules per B3); PostHog analytics disclosure (tracker #11); retention and former-employee read-only access (A2); how to correct data (self-service contacts, employer-approved address, Cornerstone for legal name/SSN); security and breach notice (A5); separate consents for electronic-only delivery; accurate contact details (FTC Act § 5 accuracy requirement).

### 6.3 Electronic pay statement consent (Guam UETA)

Finalized `Version 2026-12-11` text lives at [docs/legal/final/electronic-pay-statement-consent-2026-12-11.md](final/electronic-pay-statement-consent-2026-12-11.md) (fixing the earlier draft seed's erroneous `14 GCA Ch. 10` citation to **18 GCA Chapter 91**). `delivery_consent` stays off for live clients while paper continues in Milestone 4; when enabled, the finalized text inserts as a new immutable `DeliveryDisclosure` row.

### 6.4 Electronic Form W-2GU consent disclosure (26 CFR 31.6051-1(j))

Finalized `Version 2026-12-11` template lives at [docs/legal/final/electronic-w2gu-consent-2026-12-11.md](final/electronic-w2gu-consent-2026-12-11.md) (not used for 2026 W-2GUs, which go on paper; earliest use is 2027 W-2GUs pending: building the withdrawal-confirmation email per `(j)(3)(v)(B)`, DRT written confirmation in §7.1, employer furnisher authorization, and populating the "Fill Before Activation" employer/Cornerstone business contact fields). Addresses `26 CFR 31.6051-1(a)/(d)` and `(j)(2)–(7)`, including paper absent consent (`(j)(3)(ii)`), scope/duration (`(j)(3)(iii)`), paper copy requests (`(j)(3)(iv)`), written withdrawal contact block (`(j)(3)(v)(A)`), written email confirmation with effective date (`(j)(3)(v)(B)`), employer contact-change notice (`(j)(3)(vii)`), print-and-attach notice (`(j)(3)(viii)`), material hardware/software change re-consent (`(j)(2)(iii)`), test-PDF affirmative demonstration (`(j)(2)(i)`), `IMPORTANT TAX RETURN DOCUMENT AVAILABLE` notice email, 30-day mail/in-person fallback on bounced email or withdrawal, and October 15 / 90-day posting floor.

---

## 7. Agency inquiries (final letters ready for Cornerstone's CPA / Qualified Individual to send)

Finalized letters are in [docs/legal/final/agency-inquiry-letters-2026-12-11.md](final/agency-inquiry-letters-2026-12-11.md) (attachment 5). Cornerstone's CPA / Qualified Individual places them on Cornerstone letterhead, signs, and sends them in parallel with the pilot so written replies are in hand before 2027 electronic-only delivery or Milestone 5.

1. **Guam Department of Revenue and Taxation (DRT, research Part 4B):** Part 1 (Milestone 4) asks whether DRT accepts electronic W-2GU employee copies (**Copies B and C**) with consent under 26 CFR 31.6051-1(j) and whether employee Copies B and C may truncate SSNs to the last 4 digits. Part 2 covers year-end filing questions (items 3–8).
2. **Guam DOL, Wage & Hour Division (research Part 4D):** Electronic pay statements and expected consent under 22 GCA § 3212(a), the regulation behind GDOL's 6-year retention period and whether online access satisfies "in or about the premises", plus later pay-practice items (direct deposit, meal waivers, frequency, minimum wage, late-wage statement, H-2B).
3. **Office of the Attorney General, Child Support Enforcement Division (research Part 4C):** Electronic new-hire reporting portal/file specification under 5 GCA §§ 34303, 34305(b) (needed for Milestone 5, not Milestone 4).

---

## 8. Timeline

- **Year-end filing comes first:** DRT filing (January 29, 2027 target) and SSA filing / paper W-2GU furnishing (February 1, 2027 statutory deadline) take priority whenever schedules compete.
- **Pilot target:** Internal Cornerstone acceptance (G6a + G8a) in early February 2027 (or sooner as staff time allows), then pilot client's day-to-day admin first, then pilot client owners, then one full admin pay period, then MoSa's wave 1 employees in **February 2027**. Dates move if acceptance slips.
- **Technical gates already closed on our side:** Clerk Pro and global mandatory MFA (`REQUIRE_MFA=true`, live December 5, 2026) with in-app admin two-step reset (#905, live December 6, 2026); PostgreSQL RLS enforced on all protected payroll tables (live December 1, 2026; normal enforced payroll observation in progress).
- **What would help most from [Firm]:** a quote and estimated turnaround prioritized around the HIGH-risk items in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) (IRC § 7216 / `48 U.S.C. § 1421i`, interim pilot carve-out liability terms, and long-form CSA/DPA).

---

## 9. Attachments to export as PDFs

1. [Guam legal compliance research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) (whole brief; Parts 3 and 4 focus) and [Researched counsel positions](M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md) + [Specialist review list](SPECIALIST_REVIEW_LIST.md).
2. [Milestone 4 build plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md) (§0 decisions, §3 gates, M4-9, M4-13).
3. [Shimizu Technology Platform Security Addendum (final 2026-12-11)](../security/WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md), once Cornerstone's CPA / Qualified Individual and Shimizu Technology's Qualified Individual sign §13.
4. [Milestone 3 build plan](../MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md) §5 only (legal and WISP prerequisites).
5. [Finalized agency inquiry letters](final/agency-inquiry-letters-2026-12-11.md) (or the letters as sent and any written replies received).
6. [Product architecture decision](../PRODUCT_ARCHITECTURE_DECISION_2026-11-19.md) §6 (release acceptance).
7. Finalized employee legal documents (`docs/legal/final/` and `web/deploy/employee/legal/employee-terms-2026-12-11.html` / `employee-privacy-2026-12-11.html`), written Wave 0 pilot carve-out (`docs/legal/final/pilot-carve-out-first-admin-2026-12-11.md`), and published `payroll.shimizu-technology.com/privacy` and `/terms`.
8. From Cornerstone, if Cornerstone's CPA / Qualified Individual approves: MoSa's December 2024 direct-deposit memo/form (for C1), Cornerstone's current MoSa's engagement letter, and Cornerstone's WISP (if already adopted).

**Parallel review note:** Outside counsel review runs in parallel and no longer blocks the MoSa's pilot; prioritize the HIGH-risk items in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) once `[Firm]` is engaged.
