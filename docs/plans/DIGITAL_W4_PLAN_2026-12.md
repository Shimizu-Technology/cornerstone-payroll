# Digital W-4 plan (December 2026)

**Status:** plan for review. No code in this PR.
**Base:** `main` at `41d16a399` (release train #724, which carried #708 HR tasks, #709 W-4 summary, #713 Worksheet 1A engine and #721 pay-change timing).
**Scope:** M5-10b in the M5 build plan §3.8 (`tmp/plan-audit-20261130/m5/M5_BUILD_PLAN.md`, a local planning file that is not committed). Employees fill in and e-sign Form W-4 in the employee app. A client manager or Cornerstone staff member can still enter a paper W-4. Cornerstone reviews the form, and the result becomes the effective-dated withholding election payroll uses.
**Public repo:** every name in this document is made up. Cornerstone means the payroll firm, not a person.

## 0. Summary

- A W-4 the employee signs in the app counts as **received** the moment it is signed. Review comes after receipt and doesn't change it. The receipt date starts the IRS 30-day clock, so the plan tracks receipt and review separately (M5 review finding B6, in the local planning files).
- Staff can **accept** a signed form or **treat it as invalid** with a reason. They can't edit it. A wrong value needs a new employee signature.
- Signing needs a fresh **second factor**, even if someone turns the switch on while MFA is off. Today's step-up falls back to a password or email code when `REQUIRE_MFA` is off (`api/app/services/mfa_policy.rb:35-44`). The W-4 signature can't use that fallback.
- The form shows the official IRS text from Step 1(c) through Step 4(c), plus the Exempt section, word for word. The jurat comes right after the selections and right before the signature, and the signature is the last thing the employee enters.
- Every signed form is kept as an append-only evidence record: the canonical payload and its SHA-256, a filled copy of the official IRS PDF, the signing session details, and the receipt date. Nothing new stores a full SSN.
- Payroll needs two engine changes before an employee can use the form: **exempt** (no income tax withheld; FICA continues) and an approval check that catches a stale W-4 for **every** employee, not only intake exceptions. Both are protected payroll changes and get their own PR and window.
- Everything sits behind a new per-client switch, `hr.w4_digital`, which is off by default. The existing locked employee toggle `employee_portal.features.w4_requests` unlocks last. Turning either on requires MFA to be on, counsel to have approved the wording, and DRT's answer to be on file.

Five decisions for Leon are in §13.

## 1. What exists today

| Piece | Where | What it does now | Gap for a digital W-4 |
|---|---|---|---|
| W-4 elections | `api/app/models/employee_w4_election.rb`, `api/db/schema.rb` (`employee_w4_elections`) | Append-only, effective-dated rows: filing status, Step 2 checkbox, Step 3, 4(a), 4(b), 4(c) (`additional_withholding`), form version, signed date, source reference. Sources: `default_withholding staff client_approved client_direct employee_creation legacy_profile quickbooks_history`. | No exempt flag or exempt year. No receipt date or receipt method. No nonresident-alien flag. No link to a signature or request. |
| Election selection | `Employee#w4_election_on` (`api/app/models/employee.rb:733`), `PayrollCalculator` (`api/app/services/payroll_calculator.rb:993`) | Picks the latest row with `effective_on <= pay_date` and `w4_signed_on <= pay_date`. | Selection is by **pay date**. Pay-rate changes use the period end date (#721). The two must not be mixed up. |
| Change service | `api/app/services/employee_w4_election_change_service.rb` | Appends a row only when the values change. Requires an effective date and reason, plus receipt evidence when replacing a default. | No receipt date. The request path hardcodes `client_approved` (`api/app/models/employee_change_request.rb:338-344`). |
| Change requests | `api/app/models/employee_change_request.rb`, `employee_change_requests` | Kinds `create` and `update`. Statuses `pending approved rejected cancelled superseded`. A sensitive payload is encrypted. | A unique index allows only **one pending request per employee** (`idx_employee_change_requests_one_pending`). A pending address request would block a W-4. |
| Review groups | `OperatingProfileCatalog::ALWAYS_REVIEWED_GROUPS = %w[bank w4 identity]` (`api/app/services/operating_profile_catalog.rb:66`) | Cornerstone always reviews W-4 changes, even for client-managed companies. | Keep this rule. |
| Verification queue | `EmployeeVerificationItem` (`w4_change` kind) | Client-direct W-4 entries create a Cornerstone verification item. | Keep this for paper entries made by client managers. |
| Stale W-4 check at approval | `api/app/services/employee_document_readiness.rb:71-79` | Blocks approval when the election changed after calculation, but only for intake-exception employees. | Must cover every W-2 employee before e-W-4 goes live. |
| Engine | `api/app/services/guam_tax_calculator_v2.rb`, `worksheet_1a.rb` (#713) | Handles the Worksheet 1A Step 2 checkbox and Steps 3–4. Rejects form versions before 2020 (`Employee::MIN_SUPPORTED_W4_FORM_VERSION = 2020`). | No exempt path and no nonresident-alien adjustment. |
| W-4 summary (#709) | `api/app/services/employee_w4_summary_builder.rb`, `hr.w4_summary` | Read-only printable summary. It flags exempt claims by **matching text** in notes and titles. | Replace the text match with the real exempt flag once it exists. |
| HR tasks (#708) | `api/app/services/hr_task_catalog.rb`, `employee_hr_tasks` | Owner-labelled onboarding and offboarding tasks behind module switches. | Add an employee-owned "Complete your W-4" task. |
| Pay-change timing (#721) | `EmployeeCompensationChangeService.effective_date_options`, `EmployeeForm.tsx` | Names the open payroll and its pay date, and requires an explicit choice when the change would skip an open run (409 `payroll_timing_confirmation_required`). | Reuse the pattern, keyed on pay date. |
| Switches | `ModuleSwitch::KEYS` (`api/app/services/module_switch.rb`), `LOCKED_TOGGLE_MILESTONES` | `hr.w4_summary` exists. `employee_portal.features.w4_requests` is locked until milestone 5 and requires `employee_portal_enabled`. | Add `hr.w4_digital`. Unlock `w4_requests` last. |
| Evidence patterns | `delivery_disclosures` and `delivery_consents` (versioned text plus digest, IP, user agent); `Form1099NecOfficialCopies` (fills the vendored IRS PDF with Prawn) | Reuse both patterns. | |
| View-as (M4) | [M4 plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md) "Never allowed, even when acting" | A W-4 signature is already on the list of things only the employee can do. | Enforce it on the new endpoint. |

## 2. Legal requirements and the controls that meet them

The governing rule is Treas. Reg. §31.3402(f)(5)-1(c). Guam applies it through the mirror code (48 U.S.C. §1421i(a), (d)(1), (e)), with Guam in place of the United States and DRT in place of the IRS. That reading is an inference, and DRT should confirm it (§12.3).

| # | Requirement | Source | Control |
|---|---|---|---|
| L1 | "Ensure that the information received is the information sent" | Reg (c)(2)(i) | The server builds a canonical JSON payload from the submitted values and returns it to the client for display. The client signs that exact payload by echoing its SHA-256. The server rejects the request if the hash differs. The stored payload, hash and rendered PDF hash never change afterward (append-only trigger). |
| L2 | "Document all occasions of employee access that result in the furnishing" | Reg (c)(2)(i) | Each signature row records the user, employee account link, Clerk session id (hashed), IP, user agent, second-factor verification time, signing time and the form pages viewed. The audit log records `employee_w4#signed`. |
| L3 | Reasonably certain the person furnishing it is the employee named | Reg (c)(2)(i) | The signer must be on their own active employee link, freshly verified with a second factor within 10 minutes (`MfaPolicy.recently_verified_second_factor?` only, never the first-factor fallback). View-as, client and staff sessions are refused. The typed name must match the legal name on record. |
| L4 | The employer receives exactly the same information as the current official form | Reg (c)(2)(ii) | The payload has a field for every entry on the official form, including Step 3(a) and 3(b) lines, the 3 total, the exempt box and the NRA status. The stored PDF is the official IRS form filled in. |
| L5 | The employee sees the same information as the current form, including the exempt claim with both certifications | Reg (c)(2)(iii); Pub 15-T "Electronic Substitute to Form W-4" | The official text from Step 1(c) through Step 4(c) and the Exempt section appears word for word. No pop-ups or hover boxes hold that text. Any collapsible section is open by default. The employee must view every page before signing (the server checks `visited_steps`). The flow links to the official form on IRS.gov. Plain-language help sits beside the IRS text and never replaces it. |
| L6 | Exempt checkbox immediately below or after Step 4(c), stating both conditions | Pub 15-T | The Exempt block comes right after 4(c) and shows the IRS certification text. Checking it clears and locks Steps 2–4. Reg (b) makes an exempt claim with other entries an invalid form; filing status is the only other entry allowed. |
| L7 | A field for nonresident-alien status | Pub 15-T | A required question: "Are you a nonresident alien for tax purposes?" with a link to IRS Notice 1392. If yes, exempt is blocked, filing status is fixed at Single, and Step 3 is blocked unless the employee states a treaty exception. Staff confirm those exceptions. See §9 for withholding. |
| L8 | Step 3 not limited to dollar increments; other credits allowed | Pub 15-T | Step 3 accepts cents. The employee can type their own 3 total, and the 3 total as entered is what gets used. |
| L9 | Jurat in the paper form's words, a notice that signing makes the declaration, placed immediately after the selections and immediately before the signature | Reg (c)(2)(iv)(A) | Signing ceremony in §2.1. |
| L10 | The e-signature identifies and authenticates the employee and is the final entry | Reg (c)(2)(iv)(B) | The second-factor check happens **before** the signing screen opens. The typed name and the Sign button are the last inputs, and nothing can be edited after them. |
| L11 | Hard copy on request, with a statement that the named employee furnished it | Reg (c)(2)(v) | A staff-only "Copy for tax agency" PDF: the filled official form with the full SSN fetched at render time, plus a second page holding the employer's statement and the signing record. |
| L12 | Only the current-year form has effect; next year's form may be given for next year | Reg (a)(3) | A code registry `W4FormEdition` holds each year's template file and hash, jurat text, exempt text and renewal deadline, and the Step 3 child amount. Only the current Guam-year edition is offered. From Dec 1, the next year's **final** edition can be signed, effective Jan 1. Draft IRS forms are never offered. |
| L13 | Invalid forms: alteration, unauthorized additions, or the employee clearly states the form is false | Reg §31.3402(f)(2)-1(f)(3), (f)(5)-1(b); Pub 15 §9 | Alteration can't happen because the text is fixed and there's no free text. Staff can mark a form invalid using reason codes. Payroll then keeps the prior valid election, or Single with no adjustments if there is none. The employee is asked for a new form. |
| L14 | A new hire's first form applies from the first wage payment; a replacement applies no later than the start of the first payroll period ending on or after the 30th day after receipt; it may apply earlier | Reg §31.3402(f)(3)-1(a)-(b); Pub 15 §9 | Timing rules in §4. |
| L15 | Exempt lasts one calendar year. With no new form by the deadline, withhold as Single with no adjustments | Reg §31.3402(f)(4)-1(b); Form W-4 2026 instructions (Feb 16, 2027); 2027 draft (Feb 15, 2028) | Renewal deadlines are stored per edition. A lapse job runs after the deadline (§4.4). |
| L16 | Lock-in letter: copy to the employee within 10 business days; start on the date the letter gives; ignore later W-4s that lower withholding; honor ones that raise it; the rule still applies to rehires within 12 months; online systems must block decreases | Pub 15 §9; [IRS withholding compliance Q&A](https://www.irs.gov/businesses/small-businesses-self-employed/withholding-compliance-questions-and-answers) | Lock-in journey in §3.6. For Guam, which agency issues these letters is open (§12.3). |
| L17 | Keep W-4s at least 4 years; keep electronic records accurate and reproducible | Pub 15 "Recordkeeping"; Pub 15-T; 15 U.S.C. §7001(d) | Append-only rows and PDFs. No deletion path is built. Former employees keep access to their copies for the former-access window. |
| L18 | Nobody can be required to use electronic signatures | 15 U.S.C. §7001(b)(2) | Paper always stays available. The app says so on the first screen. Clients can't make the e-W-4 mandatory. |
| L19 | E-SIGN consumer consent (§7001(c)) | 15 U.S.C. §7001(c), §7006(1) | Probably doesn't apply: the employee gives the form to the employer, and employment isn't a consumer transaction. That's an inference, so counsel confirms it (§12.1). The electronic **copy** given back to the employee is a convenience, not a legally required delivery. |

### 2.1 Signing ceremony (draft wording; counsel approves before real use)

Screen order: Step 1 → Step 2 → Step 3 → Step 4 → Exempt → **Review** → **Confirm it's you** (second factor) → **Sign**.

The **Sign** screen contains only:

1. The read-only selections, then directly below them the IRS Step 5 text, word for word:
   > Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.
2. The program notice that reg (c)(2)(iv)(A) requires (draft):
   > When you select **Sign W-4**, you are making the declaration above. Your electronic signature counts the same as signing the paper form. You can still give your employer a paper Form W-4 instead.
3. **Type your full legal name** (it must match the name on record, ignoring case and extra spaces).
4. The **Sign W-4** button. This is the final entry. Once the server accepts it, the next screen confirms receipt and shows the date received, the payroll it should apply to at the latest, and a link to the PDF copy.

Store the ceremony text as a versioned, digested `delivery_disclosures` row (new kind `w4_jurat`; the status is `draft` until counsel approves). The signature row records that version and digest. Practice and demo companies may use the draft. A real company's signing endpoint refuses while the text is still a draft.

## 3. User journeys

Each journey names the screen, who acts, and what is saved. "Payroll" means the company's pay schedule in Payroll.

### 3.1 New hire in onboarding (employee app)

1. The client manager adds the hire as today. With `hr.w4_digital` and the employee app on, an employee-owned HR task, **Complete your W-4**, is seeded (new `HrTaskCatalog` entry, owner `employee`, switch `hr.w4_digital`).
2. Once the employee activates their account, the home screen shows **Complete your W-4** with "Due before your first payday, <date>".
3. The employee works through the steps. Step 1(a) and 1(b) are **prefilled from the record** and read-only: name, address and SSN shown as `***-**-1234`. Pub 15-T allows prefilled personal data. A **This isn't right** link opens My info for address changes, or says "Ask your manager to correct your name or SSN" for those.
4. Review → Confirm it's you → Sign.
5. The server saves the signature evidence and a `w4` change request (`pending`), with `received_on` set to the Guam date of signing. The HR task changes to "Submitted, Cornerstone is reviewing".
6. Cornerstone reviews it (§3.7). A first W-4 applies from the first wage payment, so the default effective date is the hire date.
7. **If no W-4 arrives by the first payroll**, the existing `default_withholding` election applies (Single, no adjustments), as today. The HR task stays open and shows on the run as "Using default withholding: no W-4 yet."

### 3.2 Existing employee updates their W-4

1. Tax forms → **Withholding (W-4)** shows the current election in plain words: filing status, Step 2 checked or not, Steps 3–4 amounts, starting date. It also shows the history of past W-4s with PDF links.
2. **Change my W-4** starts the same flow, prefilled with the **current values** so the employee can see what they're changing. They still have to visit every step.
3. On sign, the confirmation reads: "Received Dec 3. Cornerstone will apply it to the Dec 20 payroll or earlier. By law it applies no later than the Jan 16 payroll." The dates come from §4.
4. If a W-4 is already waiting for review, the new one **supersedes** it (`superseded`). Both are kept as evidence, and the 30-day clock follows the newest.

### 3.3 Exempt claim and yearly renewal

1. The employee checks **Exempt**. Steps 2–4 clear and lock, and the certification text is shown. The election saves with `withholding_exempt = true` and `exempt_tax_year` set to the edition year.
2. In early January (exact dates in §8), every employee with an exempt election for the past year gets: "Your exemption ends <deadline>. To stay exempt, sign a new W-4 by then. If you don't, withholding starts as Single with no adjustments." The client manager and Cornerstone see a list.
3. A renewal signed in January uses the new year's edition and gets `exempt_tax_year` = the new year.
4. On the day after the deadline, the **lapse job** appends a `system_exempt_lapse` election effective that day: Single, no adjustments, as Pub 15 requires (§4.4). The approval stale check (§4.3) then forces a recalculation of any run already calculated with the old election.
5. **2027 renewals stay on paper** (M5 plan §3.8). This feature won't be live before Feb 16, 2027, so the first electronic renewal is for 2028, due Feb 15, 2028 per the 2027 draft form.

### 3.4 Staff or client manager enters a paper W-4

1. The existing employee form keeps its W-4 fields. With `hr.w4_digital` on, entering a paper W-4 also requires:
   - **Date received**: the day the employer got the paper. It can't be after today or before the signed date.
   - **Form year**: picked from the editions in the registry.
   - **Exempt** (checkbox), with the exempt year.
   - **Nonresident alien** (checkbox).
   - **Where the signed original is kept**: "Client office" or "Cornerstone file", plus a short free-text location. Free text is checked by the SSN pattern guard from #708.
2. The election saves with `receipt_method = paper`. A client manager's entry in an approval-first company becomes a `w4` change request reviewed by Cornerstone. In a client-managed company it saves as `client_direct` and creates the existing `w4_change` verification item.
3. No upload in this plan. Scanned W-4s wait for the scanner decision (M5 review: "Require clean original bytes for every new sensitive upload").
4. Staff can fix a **data-entry mistake** on a paper entry with a correction row that references the original and gives a reason. They can never correct an e-signed form.

### 3.5 Correction or rejection

- **Employee made a mistake.** The employee signs a new W-4. If the old one is still pending, it's superseded. If it was already applied, the new one goes through normal timing. A "withdraw" button isn't offered: once signed, the form is received.
- **Staff treat it as invalid.** The reason codes are:
  - `employee_says_false`: the employee told the employer orally or in writing that it's false;
  - `identity_doubt`: the signer may not be the employee;
  - `not_current_edition`;
  - `lock_in_decrease`: see §3.6;
  - `other`: a note is required, checked by the SSN pattern guard.

  The request becomes `rejected`, with the reason and staff note recorded. Payroll keeps the prior valid election, or the default if there is none. The employee sees "We couldn't use the W-4 you signed on Dec 3: <plain reason>. Your withholding hasn't changed. Please sign a new one or give your manager a paper W-4." The client manager gets a status line without the reason text.
- **Staff entered wrong values on a paper form.** A correction row (§3.4.4). If a committed payroll already used the wrong values, the existing corrective-paycheck process handles it. This plan doesn't add one.

### 3.6 Lock-in letter

1. Staff (`:manage_client_configuration`) open the employee's **Withholding** card, then **Record withholding letter**. They enter:
   - the agency (IRS or DRT; which one applies to Guam wages is a DRT question);
   - the letter date;
   - the date the letter says to start;
   - the filing status and adjustments the letter sets;
   - a reference without the SSN.
2. The system appends an `agency_lock_in` election effective on the start date. The employee row is flagged **Locked by tax agency**.
3. An HR task, **Give the employee a copy of the letter**, is due in 10 business days. Its owner is whoever received the letter (an open question for Cornerstone, §12.2).
4. While a lock-in is active, the employee app still lets the employee sign a W-4. It's received and kept as evidence. The app warns: "A tax agency letter sets your withholding. A new W-4 can only increase it."
5. Review shows the **withholding per paycheck under both** at the employee's current pay, computed by the engine. Staff can apply the new W-4 only if it withholds more. Otherwise they reject it with `lock_in_decrease`.
6. A later letter modifying or releasing the lock-in (Letter 2808C or similar) is recorded the same way. A modification takes effect immediately. A release appends `agency_release` and ends the flag.
7. Rehire within 12 months: the lock-in carries over. The rehire screen shows it.

### 3.7 Cornerstone review

1. A new staff queue, **W-4s to review**, sits in the M5 firm queue when that exists, or under Employees until then. It's sorted by **apply-by payroll** (§4) and shows client, employee, date received, what changed in plain words, the apply-by payroll and its pay date, and any flags: lock-in, NRA, exempt, off-island address, Step 3 without a matching child count.
2. Opening a W-4 shows:
   - the filled official form;
   - a "what changes" comparison with the current election;
   - withholding per paycheck before and after, computed for the next payroll at the employee's current pay (a preview, not saved);
   - payroll timing choices, reusing #721's layout.
3. Actions: **Apply starting <payroll>** or **Treat as invalid** (§3.5). Applying writes the election with source `employee_esigned` and links the request and signature. There's no edit.
4. The review copy shows the SSN as last four only. Full SSN is limited to the agency copy (L11).

## 4. Effective dates

### 4.1 Terms

- `received_on`: the Guam date the employer received the form. E-signed forms use the signing date. Paper forms use the date entered at entry.
- **Apply-by payroll**: the first payroll on the employee's schedule whose **period end date** is on or after `received_on + 30 days`. The new W-4 must govern that payroll at the latest (L14). Pay periods come from the company's `PayPeriod` rows. If no row exists yet, `PayrollSubmissions::Catalog#next_scheduled_entry` predicts the period, as #721 does.
- **Election `effective_on`**: Payroll selects by pay date (`w4_election_on(pay_date)`). To make a W-4 govern payroll P, set `effective_on = max(P.start_date, w4_signed_on)`, which is never after P's pay date. Keep the existing validation that the effective date isn't before the signed date.

### 4.2 Defaults

| Case | Default the reviewer sees | Allowed range |
|---|---|---|
| First W-4 for a new hire | Hire date, so it applies from the first wage payment | Hire date only. Earlier is meaningless; later is late. |
| Replacement | The **earliest payroll whose run isn't calculated yet** and whose pay date is on or after the signed date (recommended; decision 1 in §13) | From that payroll up to the apply-by payroll. Later is refused. |
| Run already calculated | Offered with "Recalculation needed" (as #721) | Allowed. Approval stays blocked until recalculation (§4.3). |
| Run approved or committed | Not offered | An approved run needs the existing authorized unapprove first. Committed runs are never changed. |
| Exempt renewal | Jan 1 of the new year, or the next payroll if signed later | A late exempt claim applies only to future wages. Taxes already withheld aren't refunded (Pub 15 §9). |
| Next-year edition signed in December | Jan 1 | Not before Jan 1 (reg (a)(3)). |

The timing component from #721 is reused: payroll name, pay date and status for each option, and a 409-style explicit confirmation when a choice skips an open run. The difference from pay changes is that the W-4 keys on **pay date**, which the screen states.

### 4.3 Enforcement at calculate, approve and commit (protected payroll change)

1. **Stale election, every employee.** Widen `employee_document_readiness.rb:71-79` so the check covers all W-2 employees, not only intake exceptions. If `w4_election_on(pay_date)` differs from `tax_rule_snapshot.w4.election_id`, approval is blocked with "Recalculate payroll: <name>'s W-4 changed." Snapshots from before Sep 8 lack the `election_id` key and are skipped; they only exist on committed runs.
2. **Overdue review.** A W-4 waiting for review whose apply-by payroll is the run being approved, or an earlier one, **blocks approval**: "Review <name>'s W-4 received Dec 3. By law it applies to this payroll." For any earlier run, a non-blocking notice: "<name> has a W-4 waiting for review. It can wait until the Jan 16 payroll."
3. Regression cases for a W-4 received while the run is draft, calculated and approved (M5 B6). They're listed in §10.

### 4.4 Exempt lapse

- Deadlines live in `W4FormEdition`: 2026 edition → Feb 16, 2027; 2027 edition → Feb 15, 2028 (2027 draft). DRT confirms the Guam dates.
- A job runs daily at 00:15 Guam time. For each employee whose current election is exempt with `exempt_tax_year = Y`, where the Y deadline has passed and no later election exists, it appends `system_exempt_lapse` effective the day after the deadline: Single, no adjustments, `exempt = false`. Pub 15 requires this default rather than a return to an earlier non-exempt W-4; counsel confirms in §12.1.
- The job is idempotent: one lapse row per employee per year, enforced by a partial unique index.

## 5. Data model

Every new column and table is additive and tenant-keyed. Each table gets RLS policies and a `RLS_CALLER_INVENTORY` entry in the same PR. New tables land after the Dec 9–11 database lockdown.

### 5.1 `employee_w4_elections` (extend)

| Column | Type | Rule |
|---|---|---|
| `received_on` | date, null | Required for sources `employee_esigned` and `paper`. Must be on or after `w4_signed_on`. |
| `receipt_method` | string, null | `employee_esign`, `paper`, `agency_letter`, `system`. Older rows stay null. |
| `withholding_exempt` | boolean, default false | If true: Step 2 false; Steps 3, 4(a), 4(b), 4(c) zero; `exempt_tax_year` not null; NRA false. Enforced by a check constraint. |
| `exempt_tax_year` | integer, null | |
| `nonresident_alien` | boolean, default false | If true: exempt false and filing status `single`. |
| `employee_w4_signature_id` | bigint, null | Composite FK with `company_id`. |
| `employee_change_request_id` | bigint, null | Composite FK with `company_id`. |
| `agency_letter` | jsonb, null | Agency, letter date, start date, reference (pattern-checked, no SSN). Only on `agency_lock_in` and `agency_release` rows. |

New `source` values: `employee_esigned`, `paper` (new paper entries by staff or client; existing `staff` and `client_direct` rows stay as they are), `agency_lock_in`, `agency_release`, `system_exempt_lapse`. Update the check constraint, `SOURCES`, `PROFILE_ATTRIBUTES` (for exempt, NRA and receipt fields), the summary builder's owner labels, and `effective_before_signature?` for the new sources.

The rows stay append-only (`prevent_mutation`). The election snapshot inside `tax_rule_snapshot["w4"]` adds `withholding_exempt` and `nonresident_alien`. They're added to the review digest only when true, so every existing 2026 digest stays byte-identical (the #713 vector suite proves this).

### 5.2 `employee_w4_signatures` (new, append-only evidence)

| Column | Notes |
|---|---|
| `company_id`, `employee_id`, `employee_account_link_id`, `user_id` | Tenant key `(id, company_id)` |
| `form_year`, `form_template_sha256` | From `W4FormEdition` |
| `ceremony_disclosure_id`, `ceremony_digest` | The `delivery_disclosures` row (`w4_jurat`) shown |
| `payload` (jsonb), `payload_sha256` | Canonical, sorted keys. Every form entry, Step 1 name and address as shown, `ssn_last4`, and `ssn_fingerprint` (HMAC-SHA256 of the full SSN with a server key, so evidence can prove which SSN was on record **without** storing it) |
| `typed_name` | |
| `signed_at`, `received_on` | Guam date |
| `ip_address`, `user_agent`, `session_ref_sha256` | |
| `second_factor_verified_at`, `auth_level` | `auth_level` is always `second_factor`, enforced by a check constraint |
| `visited_steps` (jsonb) | Server-recorded step views with times |
| `pdf_storage_key`, `pdf_sha256`, `renderer_version` | The filled official form with the SSN masked to the last four |

An update or delete trigger refuses every change, matching the `delivery_consents` approach plus the election's append-only rule. There is no `withdrawn` column because a signed W-4 can't be withdrawn.

### 5.3 `employee_change_requests` (extend)

- Add `request_kind = 'w4'` to the check constraint.
- Add `employee_w4_signature_id` (null; required when the kind is `w4` and the request came from the employee app).
- **Replace the one-pending index** with two partial unique indexes: `(employee_id) WHERE status = 0 AND request_kind <> 'w4'` and `(employee_id) WHERE status = 0 AND request_kind = 'w4'`. This keeps today's rule for every other request (decision 3 in §13).
- `proposed_changes` holds the W-4 values. `original_values` holds the election they replace. `review_notes` holds the invalid reason code and note.
- In `apply_proposed_changes!`, a `w4` request calls `EmployeeW4ElectionChangeService` with source `employee_esigned` (or `paper`) and the chosen `effective_on`, not the hardcoded `client_approved`.

### 5.4 Code registry, not a table: `W4FormEdition`

`api/app/services/w4_form_edition.rb` holds one entry per year:

- the template path (`lib/assets/irs_form_w4_<year>.pdf`) and its SHA-256;
- the Step 3 child amount;
- the jurat, exempt and Step 1(c)–4(c) text, stored as frozen strings and checked against the template by a spec;
- the exempt renewal deadline;
- the date it becomes available.

Adding a year is a reviewed PR each December, part of the annual tax update. Pub 15-T gives up to 90 days to adopt new IRS guidelines.

### 5.5 No new SSN storage

- The payload holds the last four digits and an HMAC fingerprint.
- The stored PDF is masked.
- The staff "Copy for tax agency" PDF reads the SSN from the existing encrypted `employees.ssn_encrypted` at render time and isn't stored. The download is audit-logged.
- If the SSN on record has changed since signing, the copy says so: "SSN on record changed on <date>; fingerprint at signing doesn't match." Staff then know to ask for a new W-4.

## 6. Permissions

| Action | Employee (own link) | Client manager | Client viewer | Cornerstone staff | View-as session |
|---|---|---|---|---|---|
| Sign an e-W-4 | Yes, with a fresh second factor | No | No | No | No ("Only <name> can do this.") |
| See own W-4 history and PDF copies | Yes, while active and during the former-access window | n/a | n/a | n/a | Read only |
| See that a W-4 was submitted, its status and apply-by payroll | n/a | Yes | Yes | Yes | Read only |
| See W-4 values and the masked PDF | Own only | Yes, under existing `hr.w4_summary` rules (open question §12.2) | Read only, same rules | Yes | Read only |
| Enter a paper W-4 | No | Yes (reviewed or verified as today) | No | Yes (`:payroll_operations`) | No |
| Apply or mark invalid an e-W-4 | No | No (W-4 is always reviewed by Cornerstone) | No | Yes (`:payroll_operations`) | No |
| Record or release an agency letter | No | No | No | Yes (`:manage_client_configuration`) | No |
| Download the full-SSN agency copy | No | No | No | Yes (`:manage_client_configuration`), audit-logged | No |
| Turn `hr.w4_digital` on or off | No | No | No | Org admin, through Company modules | No |

Staff can't sign or "fix" an e-signed form. Client managers can't approve an employee's own W-4, including for their own record (existing `same_person_reviewer?`).

## 7. Switches and gates

- **`hr.w4_digital`** (new `ModuleSwitch` key, label "Digital W-4", parent `hr.w4_summary`, default off, per client). It turns on receipt dates on paper entry, the review queue, the agency-letter screen and the exempt lapse job for that client.
  - `CHECKS` (recorded at switch-on, as for other keys):
    - `counsel_text`: "Counsel-approved W-4 signing text version (tracker item 12)";
    - `drt_answer`: "DRT's answer on the federal W-4, the exempt date and agency letters is recorded";
    - `staff_script`: "Staff W-4 review walkthrough passed for this client".
  - Hard blocker, like `CREDENTIALS_BLOCKER`: the switch can't turn on for a real company unless `MfaPolicy.enabled?` is true and the `w4_jurat` disclosure is `approved`. Practice and demo copies may use the draft.
- **`employee_portal.features.w4_requests`** (existing, locked until milestone 5). It stays locked until PR W4-5. Unlocking it removes it from `LOCKED_TOGGLE_MILESTONES`, adds it to `EMPLOYEE_APP_SWITCH_IDS` and `EmployeeAppSwitch::SWITCHES`, and adds `hr.w4_digital` to its `requires`.
- **Server checks on every sign request**, whatever the switches say: MFA on, a second factor verified within 10 minutes, the employee's own active link, not view-as, an approved ceremony text, and a current edition.
- **Go-live gates** (added to the M4 go-live runbook as a W-4 section):
  - G3 MFA on;
  - G1 counsel items for the employee app, plus the new tracker item 12 approved;
  - the M4 employee wave accepted for that client;
  - DRT answer recorded;
  - the PR W4-1 engine release verified;
  - Cornerstone's review owner named.
- **Order per client:** staff side first (paper receipt dates and the queue), then the employee app for the pilot client, then the rest. Switches go on from February, after W-2 filing, in line with M5 decision 5.

## 8. Notifications

All go through `PortalNotifications`. Email bodies never contain W-4 values, the SSN or amounts; they say what happened and link into the app.

| Event | Employee | Client manager (per-client recipients) | Cornerstone |
|---|---|---|---|
| W-4 signed | In-app confirmation plus email "We received your W-4 on <date>" | "<name> signed a new W-4. Cornerstone is reviewing it." | Queue item; daily digest |
| Apply-by payroll is the next run and review is still open | | | Queue badge turns red. Email to the client's assigned staff. |
| Applied | "Your new W-4 applies starting with the <date> payroll." | Status line | |
| Marked invalid | Reason in plain words plus next step | Status only | |
| Exempt renewal reminder | First business day of January, and again one week before the deadline | List on the first business day of January | Same list |
| Exempt lapsed | "Withholding started on <date> because no new W-4 arrived." | Status line | Queue note |
| Agency letter recorded | No automatic message; the copy task covers it (§3.6) | Task, if they own it | Task, if Cornerstone owns it |
| Missing W-4 at the first payroll (new hire) | Home card | HR task | Run notice |

## 9. Edge cases

- **Multiple jobs.**
  - The form offers all three Step 2 options. The IRS estimator link opens in a new tab, and its result goes into 4(c).
  - The Multiple Jobs Worksheet and Deductions Worksheet are shown with their IRS text and do the arithmetic. The employee can override any line, and only the resulting entries are saved.
  - Two jobs at two different Cornerstone clients are two employers with two W-4s. Nothing is ever copied between companies.
- **Nonresident aliens.**
  - The NRA field is required (L7). The engine has no nonresident-alien adjustment from Pub 15-T.
  - Recommendation: accept NRA forms, but Cornerstone applies them through the alternate process until a client actually has NRA employees. Then add the Pub 15-T NRA wage adjustment as its own protected engine PR. In the meantime an NRA W-4 shows "Cornerstone handles this one manually."
  - Guam has many H-2B workers and citizens of the Freely Associated States. Whether they're nonresident aliens for Guam income tax is a counsel question (§12.1), not one for the app to guess.
- **Invalid forms.** §3.5. The UI prevents the invalid combinations the regulation lists, such as exempt with other entries. Staff reason codes cover the rest.
- **Missing SSN, or SSN not valid for employment.** Signing is blocked with "Your SSN isn't on file. Give your manager a paper W-4." The Step 1(c) caution about SSNs valid for employment appears word for word.
- **Rehire.** The prior election stays on record but isn't assumed valid: a rehire seeds the **Complete your W-4** task. Until a new W-4 arrives, payroll uses the last election if Cornerstone confirms that's their practice (§12.2), or the default otherwise. Lock-ins carry over within 12 months.
- **Terminated before review.** Review still happens. A form applied before final pay governs final pay.
- **Two W-4s before review.** The newest supersedes the older one, which is kept.
- **Pre-2020 W-4 on file.** The engine already refuses form versions before 2020. That doesn't change, and the employee's next W-4 uses the current edition.
- **December.** Signing the next year's edition is possible only after the IRS publishes the final form and the registry PR merges. Until then the current-year form is offered.
- **Guam vs off-island.**
  - The app assumes Guam work and Guam income tax withholding.
  - An employee whose mailing address is outside Guam gets a review flag ("Off-island address: confirm work location"), not a block.
  - An employee working off-island for a Guam employer is a Cornerstone question.
  - The app never collects a state withholding form.
- **Clock and dates.** Every date is Guam business time (`PayrollBusinessClock`). A signature at 11:58 pm Guam time is received that day.
- **Practice copies and the demo company.** Can use the draft ceremony text and synthetic people. They never send real email.
- **Accessibility and phones.** The flow must work at 390 px with a screen reader: one step per page, and the official text in normal reading order, never inside tooltips.

## 10. Test plan

**Model and database**
- Check constraints: exempt with other entries, NRA with exempt or non-single, receipt date before signed date, missing receipt date on new sources, one lapse row per employee per year.
- Append-only triggers on signatures and elections.
- RLS isolation for the new table across tenants under `raise`.

**Engine (golden, protected)**
- Exempt gives zero Guam income tax withholding, while Social Security, Medicare and Additional Medicare are unchanged.
- NRA rows are refused by automatic calculation until the NRA PR lands.
- The 2,124 #713 vectors and the 2026 digests stay byte-identical.
- Snapshot replay of an exempt run.

**Timing**
- Apply-by payroll for weekly, biweekly, semimonthly and monthly schedules, with month ends and Feb 28/29.
- Receipt on a pay date and on a period end date.
- Predicted periods when no `PayPeriod` row exists.
- Hire-date first W-4.
- Next-year edition in December.

**Approval regressions** (M5 B6): a W-4 received while the run is
- draft: the default picks the run, and the calculation uses the new W-4;
- calculated: approval is blocked until recalculation, then passes;
- approved: not offered; after an authorized unapprove, recalculation and reapproval, it uses the new W-4;
- committed: never changed.

Also: the overdue-review block on the apply-by run, and the stale check for a non-intake employee.

**Signing API**
- MFA off is refused.
- First-factor-only step-up is refused.
- Step-up older than 10 minutes is refused.
- View-as, client and staff sessions are refused.
- A former employee is refused.
- A tampered payload hash is refused.
- An unvisited step is refused.
- A draft ceremony text on a real company is refused.
- A name mismatch is refused.
- A pending address request plus a W-4 coexist, and a second W-4 supersedes the first.

**PDF**
- The filled official form matches the template hash.
- Field positions are checked against a reference image for each edition.
- The stored copy is masked. The agency copy has the full SSN, isn't stored, and is audit-logged.
- A printed check on paper with a real printer before go-live.

**Exempt and lock-in**
- The lapse job on the deadline date and the day after; idempotence; a renewal before the deadline prevents the lapse.
- A lock-in blocks a decrease, allows an increase (using the engine comparison) and carries over on rehire.

**Browser (Chromium, 390 px and 1280 px, synthetic data, local build)**
- Employee new-hire flow, update and exempt.
- Staff queue: apply and mark invalid.
- Client manager paper entry with receipt date.
- Client viewer read-only.
- View-as refusal.
- Keyboard-only and screen-reader passes on the signing steps.

**Acceptance** (`application-qa`, in a practice copy): Cornerstone runs the staff script, and Leon or an operator runs the employee journey with a synthetic employee. The results are recorded in the go-live record before the switch goes on for a real client.

## 11. PR slicing

Each PR is behind switches that are off. Each needs its own CI and review. Protected payroll paths need the `freeze-exception` label rules from round 5. Suggested windows follow M5 decision 5: Dec 18–23 and Jan 5–9 for non-payroll work after the Dec 9–11 lockdown, nothing in the freezes (Dec 24–Jan 4, Jan 12–16), filing-only after Jan 23. Engine work goes in the first window after W-2 filing.

| PR | Contents | Acceptance |
|---|---|---|
| **W4-1 Election and engine foundations** (protected) | Election columns and constraints (§5.1). Exempt support in `GuamTaxCalculatorV2` and the Worksheet 1A paths. Snapshot fields. Widened stale check (§4.3.1). `W4Timing` service (apply-by payroll and options). Paper entry gains receipt date, form year, exempt and NRA when `hr.w4_digital` is on. | All §10 engine and timing tests pass. #713 vectors are byte-identical. A staff paper exempt entry produces a zero-income-tax paycheck in a practice copy. Existing W-4 edits behave the same with the switch off. |
| **W4-2 Receipt, evidence and review** | `employee_w4_signatures` table with RLS. Change-request `w4` kind and the split pending index. `W4FormEdition` registry with the 2026 edition (and 2027 once final). Official PDF renderer (masked copy plus agency copy). `w4_jurat` draft disclosure. `hr.w4_digital` switch with checks and blocker. Staff review queue and screen (apply or mark invalid, timing picker, before/after preview). Overdue-review approval block (§4.3.2). | Staff apply and invalid journeys pass at 390 px and 1280 px. Approval blocks on overdue review. With the switch off, nothing changes (API 404 `module_switched_off`). |
| **W4-3 Employee app form and signing** | Withholding screen under Tax forms, the step flow with verbatim IRS text and worksheets, review, second-factor confirmation, signing ceremony, confirmation, history and PDF copy. Signing endpoint with every server check (§7). | All signing API refusals pass. Browser flow for new hire, update and exempt at 390 px. Screen-reader pass. Still unreachable for real companies (toggle locked). |
| **W4-4 Renewals, lock-in, notifications and tasks** | Exempt lapse job and reminders. Agency letter record and release with the decrease block. All §8 notifications. HR tasks: Complete your W-4 (new hire and rehire), Give the employee a copy of the letter. Summary builder uses the real exempt flag in place of text matching for new rows. | Lapse, reminder and lock-in tests pass. Notification copy reviewed (no values in email). Task owners are correct for client and Cornerstone. |
| **W4-5 Unlock and go-live** | Unlock `employee_portal.features.w4_requests`. Runbook section (gates, order, rollback: turn off; signed forms and elections stay). Counsel tracker item 12. Acceptance script. | Gates recorded. Practice-copy acceptance passed. Leon gives the go. |

## 12. Open questions

### 12.1 For counsel (through Cornerstone)

1. Does the signing ceremony in §2.1, with second-factor verification, a typed name and the button, meet §31.3402(f)(5)-1(c)(2)(iv) and Guam's electronic-signature law? Please approve the program notice wording.
2. Do E-SIGN §7001(c) consumer-consent rules, or Guam UETA equivalents, apply to an employee giving a W-4, or to the electronic copy we give back? We think not (§2, L19).
3. Is it acceptable to show the SSN as the last four in the employee's view and stored copy, with the full SSN only on the agency copy, given the "exactly the same information" rule?
4. Do the federal rules (30-day effect, exempt renewal, lock-in, electronic system) apply to Guam territorial withholding unchanged through 48 U.S.C. §1421i?
5. When an exemption lapses, is it right to use Single with no adjustments even if an earlier non-exempt W-4 is on file?
6. Nonresident-alien status for H-2B workers and FAS citizens working in Guam: what should Cornerstone assume, and is any Guam-specific guidance available?
7. How long to keep signed W-4s and the signing records after employment ends, and whether former employees should keep app access to them beyond the current window.
8. Should client managers see W-4 values (dependents, other income, deductions), or only the status?
9. Does this change anything in tracker item 5 (Safeguards Rule) or item 6 (§7216)?

Add these as **tracker item 12: Electronic W-4 signing text and process**, blocking "Real-employee e-W-4."

### 12.2 For Cornerstone

1. How are exempt employees withheld today, how many 2026 exempt claims are there, and do you confirm the 2027 renewals stay on paper?
2. Who reviews W-4s at Cornerstone, and how fast? (The plan assumes two business days.)
3. Should a new W-4 apply to the next payroll that isn't calculated yet (recommended), or wait closer to the 30-day limit?
4. On rehire, do you require a new W-4, or keep using the old one until a new one arrives?
5. Should client managers see W-4 details or only the status?
6. Do any clients have nonresident-alien employees? How many, and how are they withheld now?
7. Where are paper W-4 originals kept today, at the client or at Cornerstone?
8. Have any clients received a lock-in letter? Who received it, the client or Cornerstone?
9. Are there employees who work off-island for a Guam client?
10. Which client should pilot this after the employee app pilot?

### 12.3 For Guam DRT (Cornerstone sends, with the existing DRT questions)

1. Confirm that the federal Form W-4 is the Guam withholding certificate, with no W-4GU, and that an electronic W-4 meeting 26 CFR §31.3402(f)(5)-1(c) is acceptable for Guam.
2. Confirm the exempt renewal dates for Guam: Feb 16, 2027 (2026 form) and Feb 15, 2028 (2027 draft).
3. Does DRT issue lock-in letters for Guam withholding, or does the IRS? What form do they take?
4. Must employers send DRT any W-4 copies (for example exempt claims), apart from new-hire reporting to CSED?

## 13. Decisions needed from Leon

1. **Default timing.** Recommended: apply a new W-4 to the next payroll that isn't calculated yet, with the 30-day apply-by payroll as the hard limit. The alternative is to wait for staff to pick a date. Earlier is legal and is what Gusto and ADP do ("takes effect the next time your employer runs payroll").
2. **Review model.** Recommended: Cornerstone reviews every e-W-4, but can only apply it or mark it invalid, never edit. This matches `ALWAYS_REVIEWED_GROUPS` and the IRS rule that the employee's entries are what count. The alternative is auto-apply with an after-the-fact check, which Gusto does but which leaves no place to catch a lock-in decrease or an NRA form.
3. **Data model.** Recommended: extend `employee_change_requests` with a `w4` kind and split the one-pending index so a W-4 never blocks or is blocked by an address request, and add one new append-only `employee_w4_signatures` table. The alternative is a separate W-4 submissions table, which duplicates the review and notification plumbing.
4. **SSN in evidence.** Recommended: store only the last four digits and a keyed fingerprint, keep a masked PDF, and render the full-SSN agency copy on demand for admin staff only. The alternative, storing the full PDF, adds a new copy of every SSN.
5. **Engine scope and timing.** Recommended: build exempt in the engine (W4-1) and merge it in the first window after W-2 filing. Keep 2027 renewals on paper. Accept NRA forms but apply them manually until a client has NRA employees. The alternative is to build the NRA adjustment now, which is more protected engine work for a case that may not exist.

## 14. Sources

- Treas. Reg. §31.3402(f)(5)-1 (electronic W-4, invalid forms, current-year form): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(5)-1
- Treas. Reg. §31.3402(f)(3)-1 (when a W-4 takes effect): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(3)-1
- Treas. Reg. §31.3402(f)(4)-1 (exempt period and renewal): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(4)-1
- Treas. Reg. §31.3402(f)(2)-1 (false statements; sending W-4s to the IRS): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(2)-1
- IRS Pub 15 (2026), section 9 and Recordkeeping: https://www.irs.gov/publications/p15
- IRS Pub 15-T (2026): electronic submission, Electronic Substitute to Form W-4, Worksheet 1A: https://www.irs.gov/publications/p15t
- Form W-4 (2026): https://www.irs.gov/pub/irs-pdf/fw4.pdf
- Form W-4 (2027 draft, do not file): https://www.irs.gov/pub/irs-dft/fw4--dft.pdf
- IRS Notice 1392 (nonresident aliens): https://www.irs.gov/pub/irs-pdf/n1392.pdf
- IRS Withholding Compliance Q&A (lock-in letters, online W-4 systems): https://www.irs.gov/businesses/small-businesses-self-employed/withholding-compliance-questions-and-answers
- IRS additional guidance for substitute Form W-4: https://www.irs.gov/forms-pubs/additional-guidance-for-substitute-submissions-of-form-w-4
- E-SIGN Act, 15 U.S.C. §7001 and §7006: https://www.law.cornell.edu/uscode/text/15/7001 · https://www.law.cornell.edu/uscode/text/15/7006
- Organic Act mirror code, 48 U.S.C. §1421i: https://www.law.cornell.edu/uscode/text/48/1421i
- Guam DRT forms: https://www.guamtax.com/forms/ · DRT forms index: https://govguamdocs.com/revtax/index_revtax.htm
- Government of Guam new-employee packet using the federal W-4 (Dec 2025): https://hr.doa.guam.gov/wp-hr-content/uploads/2025/12/DOA-NEW-EMPLOYEE-PROCESSING-FORMS-Dec-2025-Updated.pdf
- ADP Employee Access job aid (archived): https://web.archive.org/web/20230307215057/https://support.adp.com/adp_payroll/content/hybrid/MyADP/EA_Change_FedTax_Withholding.pdf
- Gusto W-4 help (archived): https://web.archive.org/web/20240328210509/https://support.gusto.com/article/106622106100000/View-and-update-Form-W-4-withholding-elections
- Gusto state withholding forms (archived): https://web.archive.org/web/20260104234619/https://support.gusto.com/article/201398639100000/State-and-local-withholding-forms
- Rippling: no public help article found. A third-party description: https://finni.help.usepylon.com/articles/1244496605-how-to-update-your-w-4-form-when-your-employment-situation-changes

**What the vendors do, briefly.** ADP lets employers hide the edit button, links to the IRS estimator, locks SSN and date of birth, asks NRA status first, then has the employee review and e-sign, and emails both sides. Gusto applies changes at the next payroll with no admin approval and stores only the latest W-4, which is weak against the 4-year rule. It doesn't collect state forms. This plan keeps ADP's ordering and locked identity fields, Gusto's "next payroll" timing, and adds review and full history.

**Not verified:** Guam-specific withholding rules in the GCA (DRT's online law compilation dates from 2007), and any DRT employer withholding circular. Pub 80 returned 404. Pub 15 tells Guam employers to "contact your local tax department," which is why §12.3 exists.
