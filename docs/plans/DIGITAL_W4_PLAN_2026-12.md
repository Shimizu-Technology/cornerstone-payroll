# Digital W-4 plan (December 2026)

**Status:** plan, round 4, approved, with Dec 2 additions (§18). Leon decided the first five open questions on Dec 1, 2026, approved the round 3 additions on Dec 2, and added four decisions (8–11) on Dec 2 (§13): in-person assisted W-4 signing, uploading signed paper originals (W-4, W-9 and I-9), Digital W-9 for contractors (slice W9-1), and scoping Digital I-9 as a separate later project. Round 2 applied the first cross-family review (§15); round 3 applied the re-check (§16); round 4 applied the final check (§17). No code in this PR.
**Base:** `main` at `41d16a399` (release train #724, which carried #708 HR tasks, #709 W-4 summary, #713 Worksheet 1A engine and #721 pay-change timing); Dec 2 additions written against `main` at `06285514a` (after #727 merged round 4, while W4-1 and W4-2a sit on feature branches and W4-2b is in progress on `feat/w4-2b-paper-exempt-lapse`).
**Scope:** M5-10b in the M5 build plan §3.8 (`tmp/plan-audit-20261130/m5/M5_BUILD_PLAN.md`, a local planning file that is not committed), plus the Dec 2 additions (§18). Employees fill in and e-sign Form W-4 in the employee app, or in person on a manager's or Cornerstone staff member's locked device (assisted mode). A client manager or Cornerstone staff member can still enter a paper W-4 and upload a scan or PDF of the signed original (for W-4, W-9 or paper I-9). Contractors can e-sign Form W-9 or have a signed paper W-9 uploaded for 1099-NEC preparation. Digital Form I-9 is scoped here as a separate later project and is not built in these slices. Cornerstone reviews every W-4 and W-9, and an applied W-4 becomes the effective-dated withholding election payroll uses.
**Public repo:** every name in this document is made up. Cornerstone means the payroll firm, not a person.

## 0. Summary

- A W-4 the employee signs in the app (or in person in assisted mode) counts as **received** the moment it is signed. Review comes after receipt and doesn't change it. The receipt date starts the IRS 30-day clock, so the plan tracks receipt and review separately (M5 review finding B6, in the local planning files).
- Staff can **apply** a signed form or **treat it as invalid** with a reason. They can't edit it. A wrong value needs a new employee signature.
- Self-service signing needs a fresh **second factor** that can't be waived. Today's step-up falls back to a password or email code when `REQUIRE_MFA` is off (`api/app/services/mfa_policy.rb:35-44`), and the employee-app readiness check shows MFA as "waived" in that case (`api/app/services/employee_app_switch/readiness.rb:184-202`). Neither fallback applies to self-service W-4 signing.
- **In-person assisted signing (decision 8, slice W4-4b):** a client manager or Cornerstone staff member can open the W-4 on their own device for an employee who isn't tech-savvy or has no account or email (for example, kiosk-only workers who clock in at a workplace kiosk). The employee completes and signs the form themselves on a locked, isolated handoff session with automatic sign-out and nothing cached afterwards. An in-person photo ID check attested by the manager replaces the employee's second factor. Assisted mode is behind its own switch (`hr.w4_assisted_signing`, off by default) and gated on counsel approval before real use; legal never blocks building or merging.
- **Upload the signed original (decision 9, slice W4-2c):** for a paper W-4, W-9 or I-9, Cornerstone staff or a client manager can upload a scan or PDF of the signed paper form instead of using the digital flow. Uploads land in private, append-only R2 storage (`employee_signed_form_uploads`) with RLS, `RLS_CALLER_INVENTORY` entries, `Cache-Control: private, no-store`, no public URLs, and existing file-safety checks with no virus scanner (matching the org decision in `docs/MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md` §1.11). Employees can view and download their own copy. Uploads aren't gated on counsel or DRT — only on the module switch.
- **Digital W-9 for contractors (decision 10, slice W9-1):** a small independent slice for e-signed Form W-9 (Rev. March 2024) under IRS electronic W-9 rules plus the upload-original option. It feeds 1099-NEC preparation (`employees.w9_on_file`, TIN, address and `Form1099InputsFingerprint`) and has zero payroll engine effect.
- **Digital I-9 (decision 11):** planned as a later, separate project under 8 CFR §274a.2(e)–(i) and not built in these slices. Paper I-9 scan uploads ship in W4-2c behind `hr.i9_dates`.
- The form shows the official IRS text from Step 1(c) through Step 4(c), the Exempt checkbox and the 2026 form's worksheets, word for word. The employee **enters or confirms Step 1(a)–(b)** themselves, because Pub 15-T lets an electronic form skip that entry only when the stored data came from an earlier signed W-4 or Form I-9. The jurat comes right after the selections and right before the signature, and the signature is the last thing the employee enters.
- Every signed form is kept as an append-only evidence record: the canonical payload and its SHA-256, a filled copy of the official IRS PDF with the SSN masked, the signing session details, and the receipt date. Nothing new stores a full SSN on W-4 evidence.
- A W-4 governs payroll by **pay date**. The plan keys every effective date to pay dates, including off-cycle runs, and sets the hard stop at the first wage payment on or after the 30th day after receipt.
- Payroll needs two engine changes: **exempt** (no income tax withheld; FICA continues; Box 1 wages unchanged) and an approval check that catches a stale W-4 for **every** W-2 employee. Both are protected payroll changes and ship in the first slice.
- Staff features sit behind a new per-client switch, `hr.w4_digital`, which is off by default. Turning it on needs a fresh second factor from the admin. It doesn't wait on counsel, so Cornerstone can record paper 2027 exempt renewals and upload signed paper originals as soon as W4-2b and W4-2c ship.
- Employee self-service e-signing sits behind the existing locked toggle `employee_portal.features.w4_requests`, which unlocks last. Self-service e-signing needs MFA actually enforced (not waived), counsel-approved signing text and DRT's answer on file (§7).
- Per Leon's decision 5 and Dec 2 timing direction ("I don't want to wait, I want to do it when we're ready to do it"), slices ship as soon as each is tested and reviewed inside the open deploy windows, with modules off by default (§11).

## 1. What exists today

| Piece | Where | What it does now | Gap for a digital W-4 |
|---|---|---|---|
| W-4 elections | `api/app/models/employee_w4_election.rb`, `api/db/schema.rb` (`employee_w4_elections`) | Append-only, effective-dated rows: filing status, Step 2 checkbox, Step 3, 4(a), 4(b), 4(c) (`additional_withholding`), form version, signed date, source reference. Sources: `default_withholding staff client_approved client_direct employee_creation legacy_profile quickbooks_history`. Append-only is enforced by model callbacks (`before_update`/`before_destroy :prevent_mutation`), not by a database trigger. | No exempt flag or exempt year. No receipt date or receipt method. No nonresident-alien flag. No link to a signature or request. No database-level append-only guard. |
| Profile attributes | `EmployeeW4Election::PROFILE_ATTRIBUTES`, `SNAPSHOT_ATTRIBUTES`, `DEFAULT_PROFILE_ATTRIBUTES` | Each attribute is also an `employees` cache column. `EmployeeW4ElectionChangeService#sync_employee_cache!` and `#complete_values` call `employee.public_send(attribute)`. `PayrollCalculator#employee_value` fetches from the profile. `PayrollCalculationContext.paycheck_input_fingerprint` hashes `profile_attributes`. | Adding an attribute without an `employees` column crashes those paths, and adding anything to `profile_attributes` changes every existing fingerprint (§5.1). |
| Election selection | `Employee#w4_election_on` (`api/app/models/employee.rb:733`), `PayrollCalculator#w4_election_for_calculation` (`api/app/services/payroll_calculator.rb:988`) | Picks the latest row with `effective_on <= pay_date` and `w4_signed_on <= pay_date`. | Selection is by **pay date**. Pay-rate changes use the period end date (#721). The two must not be mixed up (§4). |
| Change service | `api/app/services/employee_w4_election_change_service.rb` | Appends a row only when the values change. Requires an effective date and reason, plus receipt evidence when replacing a default. | No receipt date. The request path hardcodes `client_approved` (`api/app/models/employee_change_request.rb:338-343`). |
| Change requests | `api/app/models/employee_change_request.rb`, `employee_change_requests` | Kinds `create` and `update`. Statuses `pending approved rejected cancelled superseded`. A sensitive payload is encrypted. Review needs `:manage_client_configuration` (`authorized_review_actor!`). | A unique index allows only **one pending request per employee** (`idx_employee_change_requests_one_pending`). Several methods assume any employee-originated request is an address change (§5.3). |
| Review groups | `OperatingProfileCatalog::ALWAYS_REVIEWED_GROUPS = %w[bank w4 identity]` (`api/app/services/operating_profile_catalog.rb:66`) | Cornerstone always reviews W-4 changes, even for client-managed companies. | Keep this rule. |
| Verification queue | `EmployeeVerificationItem` (`w4_change` kind) | Client-direct W-4 entries create a Cornerstone verification item. | Keep this for paper entries made by client managers in client-managed companies. |
| Stale W-4 check at approval | `api/app/services/employee_document_readiness.rb:71-79` and `api/app/services/payroll_readiness_policy.rb` (`fingerprint_scoped?`, `staleness_reason`) | `EmployeeDocumentReadiness` compares the election id only for intake-exception employees, skips when no election exists, and doesn't skip verified correction paychecks. `PayrollReadinessPolicy` compares the full paycheck input fingerprint, which includes the W-4 profile, for `readiness_gate_enforced` employees and every employee of a client-managed company, and skips verified correction paychecks. `PayrollCalculationContext.capture` writes the fingerprint only for those scoped employees (`payroll_calculation_context.rb:78`). | W-2 employees of approval-first companies who aren't readiness-gated aren't covered. A first W-4 replacing "no election" isn't caught. The fix goes in `EmployeeDocumentReadiness`, not `fingerprint_scoped?` (§4.4). |
| Schedule prediction | `PayrollSubmissions::Catalog#next_scheduled_entry`, `#derivable?` (`api/app/services/payroll_submissions/catalog.rb`) | Predicts the next period for semimonthly schedules and for weekly or biweekly schedules with an anchor date. | Returns nothing for monthly, unanchored weekly or biweekly, and manual schedules. The plan needs a fallback (§4.5). |
| Engine | `api/app/services/guam_tax_calculator_v2.rb`, `worksheet_1a.rb` (#713) | Handles the Worksheet 1A Step 2 checkbox and Steps 3–4. Rejects form versions before 2020 (`Employee::MIN_SUPPORTED_W4_FORM_VERSION = 2020`). Item-level `withholding_tax_override`, `withholding_tax_adjustment` and `additional_withholding_override` are applied after the calculation (`payroll_calculator.rb:178-183`, `:960-971`). | No exempt path and no nonresident-alien adjustment. No rule for how the item overrides interact with exempt. |
| W-4 summary (#709) | `api/app/services/employee_w4_summary_builder.rb`, `hr.w4_summary` | Read-only printable summary. It flags exempt claims by **matching text** in notes and titles, and hardcodes the renewal date as Feb 15 (`:810`). | Replace the text match with the real exempt flag, take deadlines from `W4FormEdition` (the 2026 form's date is Feb 16, 2027), and add labels for the new sources. |
| HR tasks (#708) | `api/app/services/hr_task_catalog.rb`, `employee_hr_tasks` | Owner-labelled onboarding and offboarding tasks behind module switches. | Add an employee-owned "Complete your W-4" task. |
| Pay-change timing (#721) | `EmployeeCompensationChangeService.effective_date_options`, `EmployeeForm.tsx` | Names the open payroll and its pay date, and requires an explicit choice when the change would skip an open run (409 `payroll_timing_confirmation_required`). | Reuse the layout, keyed on pay date. |
| Module switches | `ModuleSwitch::KEYS` (`api/app/services/module_switch.rb`) | `hr.w4_summary` exists. `ModuleSwitch.on?` is always false in practice copies, and `transition` refuses them (`:64-66`, `:193`). | Add `hr.w4_digital`. Acceptance can't run in a practice copy; it uses the demo company (§7). |
| Employee app switches | `EmployeeAppSwitch` (`FEATURES`, `SWITCHES`, `eligible_company?` requires `operating?`), `OperatingProfileCatalog::LOCKED_TOGGLE_MILESTONES` (`operating_profile_catalog.rb:76`) | `employee_portal.features.w4_requests` is locked until milestone 5. A catalog entry's `requires` can only name other catalog settings (`operating_profile_catalog.rb:674-680`), not a `ModuleSwitch` key. | Add `w4_requests` to `FEATURES` and `SWITCHES`, check `hr.w4_digital` inside `EmployeeAppSwitch::Readiness`, and add a W-4 MFA check that can't be waived (§7). |
| Evidence patterns | `employee_terms_versions`; `delivery_disclosures` (`20261126000400_prevent_delivery_disclosure_mutation.rb`); `remittance_*` tables (`20261130170000_create_remittance_evidence.rb:69-79`); `OfficialPdfOverlay` | Versioned, digested wording with draft and approved status; disclosures made immutable by a trigger; `BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE` triggers on remittance evidence; Prawn plus CombinePDF over a vendored IRS PDF. | Reuse the patterns. Don't add a kind to `DeliveryDisclosure::KINDS` (§2.1). |
| View-as (M4) | [M4 plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md) "Never allowed, even when acting" | A W-4 signature is already on the list of things only the employee can do. | Enforce it on the new endpoint. |
| Keyed SSN digest | `TaxIdDigest` | HMAC-SHA256 keyed from `secret_key_base` with a fixed salt, used for filing-input fingerprints. | Rotating `secret_key_base` would change every digest. Long-lived W-4 and W-9 evidence needs its own versioned keys (§5.5, §5.10). |
| Private file storage & safety checks | `R2StorageService` (`r2_storage_service.rb`), `ClientDocumentFileValidator` (`client_document_file_validator.rb`), `ClientDocumentScanner::Noop` (`client_document_scanner.rb`), `EmployeePortalFrozenDocuments`, `client_documents` | Private Cloudflare R2 storage (local disk in dev/test/staging via `StagingStoragePolicy`), not ActiveStorage. `ClientDocumentFileValidator` checks byte size, extension, `Marcel::MimeType` magic bytes and declared MIME. Org decision: no virus scanner (`Noop` leaves `scan_status = not_scanned`; M3 build plan §1.11). `client_documents` serves Client Inbox and allows archiving/deletion of unreferenced files. | High-sensitivity signed paper W-4, W-9 and I-9 originals need a dedicated append-only table (`employee_signed_form_uploads`) with DB triggers, RLS, PDF/image-only allowlist, SHA-256 download check and employee self-view (§5.9). |
| Contractor W-9 & 1099 prep | `Employee::CONTRACTOR_ONLY_ATTRIBUTES` (`w9_on_file`, `contractor_type`, `business_name`, encrypted `contractor_ein`); `Form1099NecAggregator`; `Form1099InputsFingerprint`; `EmployeeDocumentRequirement` (`contractor_tax_form`) | `w9_on_file` is a boolean on `employees`. Missing W-9 raises `PAYEE_W9_MISSING` in 1099-NEC prep and blocks "Mark 1099s ready". `Form1099InputsFingerprint` hashes contractor name, TIN, address and `w9_on_file`. | No digital W-9 form, Part II perjury ceremony, append-only evidence record or signed paper W-9 upload (§3.10, §5.10). |
| Paper I-9 tracking | `EmployeeI9Record` (`employee_i9_records`), `PaperI9Tracking`, `HrTaskCatalog` (`i9_section_1`, `i9_section_2`, `i9_reverification`), `hr.i9_dates` | Tracks paper I-9 Section 1/2/Supplement B dates, paper location and retention (`EmployeeI9Record#retention_details`: later of 3 years after hire or 1 year after termination). | No scan upload yet (W4-2c adds it behind `hr.i9_dates`). Full electronic I-9 under 8 CFR §274a.2(e)–(i) is a separate later project (§3.11). |
| Kiosk & no-account workers | `AuditActor` (`kiosk` type), `EmployeeAccountLink` (`employee_account_links`) | Some clients have kiosk-only workers who clock in at a workplace kiosk and have no employee-app account or email address. Employee-portal routes require an active `EmployeeAccountLink` and Clerk session. | Assisted in-person W-4 signing needs a manager-launched, locked single-use handoff session that works without an `EmployeeAccountLink` (§3.8, §5.8). |

## 2. Legal requirements and the controls that meet them

The governing rule is Treas. Reg. §31.3402(f)(5)-1(c). Guam's territorial income tax mirrors the Internal Revenue Code under 48 U.S.C. §1421i, with Guam in place of the United States. Subsection (c) puts its administration and enforcement "by or under the supervision of the Governor", and (e) substitutes "Governor or his delegate" for "Secretary or his delegate". The Governor's delegate for tax is Guam DRT; the statute doesn't name DRT. Subsection (d)(1) mirrors Subtitle A and chapters 24 and 25 (income tax withholding on wages) but doesn't list chapter 21, which is why Social Security and Medicare stay federal and with the IRS. That last point is an inference from the list, not a stated rule. So the W-4 rules below apply to Guam income tax withholding by mirror, with DRT in the IRS's place. That reading is an inference, and DRT should confirm it (§12.3).

| # | Requirement | Source | Control |
|---|---|---|---|
| L1 | "Ensure that the information received is the information sent" | Reg (c)(2)(i) | The server builds a canonical JSON payload from the submitted values and returns it to the client for display. The client signs that exact payload by echoing its SHA-256. The server rejects the request if the hash differs. The stored payload, hash and rendered PDF hash never change afterward (database triggers, §5.2). |
| L2 | "Document all occasions of employee access that result in the furnishing" | Reg (c)(2)(i) | Each signature row records the user, employee account link, Clerk session id (hashed), IP, user agent, second-factor verification time, signing time and the form pages viewed. The audit log records `employee_w4#signed`. |
| L3 | Reasonably certain the person furnishing it is the employee named | Reg (c)(2)(i) | **Self-service:** the signer must be on their own active employee link, freshly verified with a second factor within 10 minutes (`MfaPolicy.recently_verified_second_factor?` only, never the first-factor fallback). View-as, client and staff sessions are refused. The typed name must match the legal name on record (§9.1). The SSN the employee enters must match the record through the keyed fingerprint (§3.1). **In-person assisted mode (decision 8, counsel-gated):** replaces the employee's second factor with an in-person government photo ID check attested by the facilitating manager or Cornerstone staff member, inside a locked single-use device handoff session where the manager's session is signed out first; the employee still enters Step 1(a)–(b) with the SSN fingerprint check and matches the legal name on record (§3.8). |
| L4 | The employer receives exactly the same information as the current official form | Reg (c)(2)(ii) | The payload has a field for every entry on the official form, including Step 1(a)–(b), the Step 3 lines and total, the worksheets' resulting entries, the Exempt checkbox and the NRA status. The stored PDF is the official IRS form filled in (SSN masked; §5.5). |
| L5 | The employee sees the same information as the current form, including the exempt claim with both certifications | Reg (c)(2)(iii); Pub 15-T "Electronic Substitute to Form W-4" | The official text from Step 1(c) through Step 4(c), the Exempt section and the worksheets appears word for word. No pop-ups or hover boxes hold that text. Any collapsible section is open by default. Page references in the IRS text ("see page 3") become links to the matching screen, as Pub 15-T expects for an electronic form. The employee must view every page before signing (the server checks `visited_steps`). The flow links to the official form on IRS.gov. Plain-language help sits beside the IRS text and never replaces it. |
| L5a | An employer "need not require an employee to resubmit" the SSN and other personal information only if it's stored, linked to the employee's action, and came from a prior complete Form W-4 or a Form I-9 signed under penalty of perjury. If the SSN is used separately to verify identity, the employee resubmits it for that purpose | Pub 15-T "Electronic Substitute to Form W-4" | Payroll can't show that provenance for most records (client managers type them). So the employee **enters** their name, address and SSN in Step 1(a)–(b). The name and address fields may be suggested from the record but stay editable and must be confirmed. The full SSN is typed, checked against the record through the keyed fingerprint, and never stored (§3.1, §5.5). |
| L6 | Exempt checkbox immediately below or after Step 4(c), stating both conditions. The 2026 form says an exempt claimant completes only Steps 1(a), 1(b) and 5. An exempt claim with any other entry except filing status is an unauthorized addition, and the form must be treated as invalid | Form W-4 (2026) instructions; Pub 15-T; Reg §31.3402(f)(5)-1(b)(2) | The Exempt block comes right after 4(c) and shows the IRS certification text. Checking it clears and locks Steps 1(c) through 4, following the form's instruction (the regulation would also tolerate a filing status). The signed payload and PDF leave Step 1(c) blank. The election row stores `filing_status = single` only as an engine placeholder, enforced by a check constraint, and the review screen says so (§5.1). |
| L7 | A field for nonresident-alien status, and the NRA instructions in Notice 1392 | Pub 15-T; Notice 1392 | A required question: "Are you a nonresident alien for tax purposes?" with a link to Notice 1392. If yes, the flow follows Notice 1392 (Rev. January 2020): Exempt is blocked ("Do not claim that you are exempt"); Step 1(c) is fixed at "Single or Married filing separately"; Step 2 is only for the employee's own multiple jobs, never a spouse's, and the Notice's rules on which W-4 carries "NRA" are shown when 2(b) or 2(c) is chosen; the flow doesn't link to the IRS Tax Withholding Estimator; Step 3 shows the Notice's warning that only certain nonresident aliens (from Canada, Mexico, South Korea or India) may claim it, and staff confirm any entry; Step 4(b) shows the Notice's caution that itemized deductions may be limited. The standard-deduction amount Pub 15-T adds for nonresident aliens is the employer's step, not an employee entry (§9). The filled official PDF prints "Nonresident Alien" below Step 4(c), on only one W-4 where the Notice says so. An ITIN isn't accepted in Step 1(b). A treaty exemption uses Form 8233 instead of a W-4 and stays on paper. See §9 for withholding. |
| L8 | Step 3 not limited to dollar increments; other credits allowed | Pub 15-T | Step 3 accepts cents. The employee can type their own Step 3 total, and the total as entered is what gets used. The review screen doesn't flag a total that differs from the child and dependent lines. |
| L9 | Jurat in the paper form's words, a notice that signing makes the declaration, placed immediately after the selections and immediately before the signature | Reg (c)(2)(iv)(A) | Signing ceremony in §2.1. |
| L10 | The e-signature identifies and authenticates the employee and is the final entry | Reg (c)(2)(iv)(B) | In self-service mode, the second-factor check happens **before** the signing screen opens. In assisted mode, the manager's in-person ID check and device lock happen **before** Step 1 opens, and the employee completes and signs the form themselves without the manager entering answers or signing. In both modes, the typed legal name and the Sign button are the last inputs, and nothing can be edited after them. |
| L11 | Hard copy on request, with a statement that the named employee furnished it | Reg (c)(2)(v) | A staff-only "Copy for tax agency" PDF (§5.5): the filled official form, the "Employers Only" block completed, plus a second page holding the employer's statement and the signing record. |
| L12 | Only the current-year form has effect; next year's form may be given for next year | Reg (a)(3) | A code registry `W4FormEdition` holds each year's template file and hash, the IRS text, the renewal deadline and the Step 3 child amount. The current Guam-year edition is offered. Once the next year's **final** edition is published and its registry PR merges, an employee may sign it, effective for the first wage payment of the next year. That window is a product choice; reg (a)(3) lets an employee give next year's form in the current year, and (f)(3)-1(c) says it can't take effect before next year. Draft IRS forms are never offered. |
| L13 | Invalid forms: alteration, unauthorized additions, or the employee clearly states the form is false | Reg §31.3402(f)(2)-1(f)(3), (f)(5)-1(b); Pub 15 §9 | Alteration can't happen because the text is fixed and there's no free text. Staff can mark a form invalid using reason codes. Payroll then keeps the prior valid election, or Single with no adjustments if there is none. The employee is asked for a new form. |
| L14 | A new hire's first form takes effect from the first payroll period ending, or the first wage payment made without regard to a payroll period, on or after the date it's furnished. A replacement takes effect no later than the start of the first payroll period ending, or the first payment made without regard to a payroll period, on or after the 30th day after receipt. The employer may apply it earlier | IRC §3402(f)(3); Reg §31.3402(f)(3)-1; Pub 15 §9 | Timing rules in §4, keyed to pay dates and covering off-cycle runs. For a new hire's first form, a period that ended before signing but is paid after would also use it, one payroll earlier than §3402(f)(3)(A) requires; counsel confirms that's acceptable (§12.1). |
| L15 | Exempt lasts one calendar year. With no new form by the deadline, withhold as Single with no adjustments | Reg §31.3402(f)(4)-1(b); Form W-4 2026 instructions (Feb 16, 2027); 2027 draft (Feb 15, 2028) | Renewal deadlines are stored per edition. A lapse job runs after the deadline (§4.6). |
| L16 | Lock-in letter: copy to the employee within 10 business days; begin on the date the letter gives (no earlier than 45 days after the notice under the regulation; the IRS Q&A says 60 for the 2020-and-later form); if the employee's current non-exempt W-4 already withholds more, keep it; disregard later W-4s that claim exempt or lower withholding, and use ones that raise it; a modification takes effect on the date it gives (the Q&A says Letter 2808C is effective on receipt); the rule still applies to rehires within 12 months; after a release with no new W-4, withhold as Single; online W-4 systems must block a locked-in employee from decreasing withholding | Reg §31.3402(f)(2)-1(g)(2)(iii)–(ix); Reg §31.3402(f)(4)-1(d); Pub 15 §9; IRS withholding compliance Q&A (Q6 for the 2020 form) | Lock-in journey in §3.6. For Guam income tax the issuing agency would be DRT (§2 intro); whether DRT runs a lock-in program is a DRT question (§12.3). |
| L17 | Keep employment tax records, W-4s included, for at least 4 years after the due date of the tax for the return period they relate to, or the date the tax is paid, whichever is later; keep electronic records accurate and reproducible | Reg §31.6001-1(e)(2); Pub 15 "Recordkeeping" ("at least 4 years"); Pub 15-T; 15 U.S.C. §7001(d) | The retention clock for an election starts from the last pay date it governed, not the signing date. Append-only rows and PDFs; no deletion path is built. Former employees keep access to their copies for the former-access window. |
| L18 | Nobody can be required to use electronic signatures | 15 U.S.C. §7001(b)(2); Guam UETA, 18 GCA Ch. 91 (§91101 et seq.) | Paper always stays available. The app says so on the first screen. Clients can't make the e-W-4 mandatory. |
| L19 | E-SIGN consumer consent (§7001(c)) | 15 U.S.C. §7001(c), §7006(1) | Probably doesn't apply: the employee gives the form to the employer, and employment isn't a consumer transaction. That's an inference, so counsel confirms it (§12.1). The electronic **copy** given back to the employee is a convenience, not a legally required delivery. |
| L20 | Electronic storage of scanned paper originals (W-4, W-9, I-9) | 26 CFR §31.6001-1(e)(2); Rev. Proc. 97-22 (1997-1 C.B. 652); IRS Pub 15; 8 CFR §274a.2(b)(2)(i), (e) | Private, append-only R2 storage (`employee_signed_form_uploads`, §5.9) with DB immutability triggers, SHA-256 verification on download, indexing by employee/form/date and legible original bytes (PDF/PNG/JPEG/WebP). Retained on each form's schedule (at least 4 years after tax due or paid for W-4 and W-9; later of 3 years after hire or 1 year after termination for I-9). Whether an employer may discard the physical paper after verified upload is a counsel and DRT confirmation item (§12.1, §12.3). |
| L21 | Electronic Form W-9 for contractors | IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9", implementing IRS Announcements 98-27 and 2001-91); Form W-9 (Rev. March 2024); IRC §3406 | Exact same information as paper Form W-9 (Lines 1–7 including Line 3b, Part I TIN, Part II Certification verbatim perjury statement with the option to cross out item 2 if subject to backup withholding), canonical JSON + SHA-256 integrity check, access logging, payee/agent identity verification, electronic signature as the final entry, hard copy on IRS or DRT request, and 4-year retention after the related 1099 / backup withholding return is due or paid (§3.10, §5.10). |
| L22 | Electronic Form I-9 (future separate project; not built in these slices) | 8 CFR §274a.2(b)(1)(iii), (b)(2)(i)–(ii), (b)(3), (e)–(i); 8 U.S.C. §1324b | Section 1 by the employee (no later than the first day of employment for pay; Supplement A for a preparer/translator); Section 2 by the employer or authorized representative within **3 business days** of the first day of employment (or on the first day if employment lasts fewer than 3 business days); retention for **3 years after hire or 1 year after termination, whichever is later**; 3-business-day agency inspection readiness; consistent document-copying rule; and §274a.2(e)–(i) electronic retention, documentation, security/permanent audit trail, and employee/employer signature-attestation standards (§3.11). |

### 2.1 Signing ceremony (draft wording; counsel approves before real use)

Screen order (self-service): Step 1 → Step 2 → Step 3 → Step 4 → Exempt → **Review** → **Confirm it's you** (second factor) → **Sign**.

Screen order (in-person assisted, W4-4b): Manager step-up & in-person photo ID attestation → **Device lock & manager sign-out** → Employee completes Step 1 → Step 2 → Step 3 → Step 4 → Exempt → **Review** → **Sign** → Receipt & automatic session teardown (§3.8).

The **Sign** screen contains only:

1. The read-only selections (and in assisted mode, a one-line identity note: "Identity verified in person by <manager name> using <ID type>"), then directly below them the IRS Step 5 text, word for word:
   > Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.
2. The program notice that reg (c)(2)(iv)(A) requires (draft):
   > When you select **Sign W-4**, you are making the declaration above. Your electronic signature counts the same as signing the paper form. You can still give your employer a paper Form W-4 instead.
   *(In assisted mode, the draft notice adds: "You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you.")*
3. **Type your full legal name** (matching rules in §9.1).
4. The **Sign W-4** button. This is the final entry. Once the server accepts it, the next screen confirms receipt and shows the date received, the payroll it should apply to at the latest, and (in self-service mode) a link to the PDF copy. In assisted mode, no PDF opens or caches on the manager's device (§3.8).

Store the ceremony text in a new immutable, versioned table, `w4_ceremony_versions`, modelled on `employee_terms_versions`: version, text, digest, `draft` or `approved`, and an approval record (W4-4b adds `ceremony_kind`: `self_service` or `assisted_in_person`, so counsel can approve each ceremony independently without one holding up the other). A new wording or an approval inserts a new row; nothing updates in place. **Don't** add `w4_jurat` to `DeliveryDisclosure::KINDS`: that list drives the M4 consent screens, `DeliveryConsent`, `DeliveryPreference`, the consent controller, the staff summary and `EmployeeAppSwitch::Readiness#consent_check`, which fails while any kind is a draft and labels every non-W-2GU kind "pay statement". The signature row records the ceremony version and digest. The demo company may use the draft. A real company's signing endpoint refuses while the matching ceremony text is still a draft.

## 3. User journeys

Each journey names the screen, who acts, and what is saved. "Payroll" means the company's pay schedule in Payroll.

### 3.1 New hire in onboarding (employee app)

1. The client manager adds the hire as today. With `hr.w4_digital` and the employee app on, an employee-owned HR task, **Complete your W-4**, is seeded (new `HrTaskCatalog` entry, owner `employee`, switch `hr.w4_digital`).
2. Once the employee activates their account, the home screen shows **Complete your W-4** with "Due before your first payday, <date>". If the employee works for more than one Cornerstone client, the card and every form screen name the employer, and the flow is bound to the active `employee_account_link_id` (§9.1).
3. **Step 1(a)–(b).** The employee enters their name, address and SSN (L5a). Name and address are suggested from the record but editable; the screen shows "Name on record: …" above the name field. The SSN is typed in full, checked against `employees.ssn_encrypted` through the keyed fingerprint, and discarded; only the last four and the fingerprint are kept. If the typed SSN doesn't match the record, signing is blocked: "That SSN doesn't match what your employer has on file. Ask your manager to check it, or give them a paper W-4." An address that differs from the record is kept on the W-4 as entered and shown to the reviewer; the employee is offered My info to update the address, which is a separate request.
4. Steps 1(c)–4 and Exempt, then Review → Confirm it's you → Sign. A first screen points out the Exempt option for employees who expect no income tax liability, so they don't fill in Steps 2–4 first.
5. The server saves the signature evidence and a `w4` change request (`pending`), with `received_on` set to the Guam date of signing. The HR task changes to "Submitted, Cornerstone is reviewing".
6. Cornerstone reviews it (§3.7). A first W-4 applies from the first wage payment on or after the date it was signed. The effective date is `max(hire_date, w4_signed_on, day after the latest closed pay date)` (§4.3).
7. **If no W-4 arrives by the first payroll**, the existing `default_withholding` election applies (Single, no adjustments), as today. The HR task stays open and shows on the run as "Using default withholding: no W-4 yet."

### 3.2 Existing employee updates their W-4

1. Tax forms → **Withholding (W-4)** shows the current election in plain words: filing status, Step 2 checked or not, Steps 3–4 amounts, starting payroll. It also shows the history of past W-4s with PDF links.
2. **Change my W-4** starts the same flow, prefilled with the **current values** for Steps 1(c)–4 so the employee can see what they're changing. Step 1(a)–(b) is entered as in §3.1. They still have to visit every step.
3. On sign, the confirmation reads (biweekly example): "Received Dec 3. Cornerstone usually applies it to your next payroll, paid Dec 20. By law it applies no later than the payroll paid Jan 3." The dates come from §4.
4. If a W-4 is already waiting for review, the new one **supersedes** it (`superseded`). Both are kept as evidence, and the 30-day clock follows the newest. If staff later mark the newer form invalid, the form it superseded is **reinstated**: in the same transaction as `reject!`, it returns to `pending` with its own `received_on` and `due_on`, because Pub 15 says to treat an invalid form as not furnished and withhold under the earlier valid one. If its `due_on` has already passed, it's due at once and the overdue-review block (§4.4.2) applies. Only the form directly superseded by the rejected one is reinstated; a form that was itself marked invalid never comes back.
5. A pending address request doesn't block signing, and a pending W-4 doesn't block an address request (§5.3).

### 3.3 Exempt claim and yearly renewal

1. The employee checks **Exempt**. Steps 1(c)–4 clear and lock, and the certification text is shown. The election saves with `withholding_exempt = true` and `exempt_tax_year` set to the edition year.
2. In early January (dates in §8), every employee with an exempt election for the past year gets: "Your exemption ends <deadline>. To stay exempt, sign a new W-4 by then. If you don't, withholding starts as Single with no adjustments." The client manager and Cornerstone see a list.
3. A renewal signed in January uses the new year's edition and gets `exempt_tax_year` = the new year. It follows normal replacement timing (§4.3); the prior year's exempt election keeps governing until the lapse date, so a timely renewal leaves no gap.
4. On the day after the deadline, the **lapse job** appends a `system_exempt_lapse` election: Single, no adjustments (§4.6). The approval stale check (§4.4) then forces a recalculation of any run already calculated with the old election.
5. **2027 renewals (due Feb 16, 2027).** Staff can record paper renewals with the real exempt flag as soon as W4-1, W4-2a and W4-2b ship (and upload signed scans once W4-2c ships) and `hr.w4_digital` is on for the client. That needs no counsel approval and no DRT answer. Digital renewal is possible if slices W4-1 through W4-6 (and/or W4-4b for assisted mode) land in the open windows and the client's switches are on before the deadline (§11). If e-signing isn't on for a client in time, that client's renewals stay on paper.

### 3.4 Staff or client manager enters a paper W-4

1. The existing employee form keeps its W-4 fields. With `hr.w4_digital` on, a paper W-4 entered by Cornerstone staff also requires the fields below. In W4-2b these fields are **staff-only**: client managers keep today's W-4 entry unchanged until W4-3 routes their paper W-4s through the `w4` review queue (approval-first) or the verification item (client-managed).
   - **Date received**: the day the employer got the paper. It can't be after today or before the signed date.
   - **Form year**: picked from the editions in the registry.
   - **Exempt** (checkbox), with the exempt year.
   - **Nonresident alien** (checkbox).
   - **Where the signed original is kept**: "Client office", "Cornerstone file" or (from W4-2c) "Uploaded scan in Payroll", plus an optional short free-text location. Free text is checked by the SSN pattern guard from #708.
2. The election saves with `receipt_method = paper`. From W4-3, a client manager's entry in an approval-first company becomes a `w4` change request reviewed by Cornerstone; when the same edit also changes other fields, the W-4 fields go in their own `w4` request. In a client-managed company it saves as `client_direct` and creates the existing `w4_change` verification item.
3. **Upload the signed original (decision 9, W4-2c):** staff or a client manager may upload a scan or PDF of the signed paper W-4 alongside the paper entry or attach one later to an existing `paper` election (§3.9). Uploads use the existing file safety checks (`ClientDocumentFileValidator`-equivalent PDF/image byte and magic-byte validation) with no virus scanner (`ClientDocumentScanner::Noop`), respecting the org decision in `docs/MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md` §1.11.
4. Staff can fix a **data-entry mistake** on a paper entry with a correction row that references the original and gives a reason. They can never correct an e-signed form.
5. A paper W-4 from a locked-in employee follows the lock-in rules in §3.6.

### 3.5 Correction or rejection

- **Employee made a mistake.** The employee signs a new W-4. If the old one is still pending, it's superseded. If it was already applied, the new one goes through normal timing. A "withdraw" button isn't offered: once signed, the form is received.
- **Staff treat it as invalid.** The reason codes are:
  - `employee_says_false`: the employee told the employer orally or in writing that it's false;
  - `identity_doubt`: the signer may not be the employee;
  - `not_current_edition`;
  - `lock_in_decrease`: see §3.6 (paper forms only; the app blocks these before signing);
  - `other`: a note is required, checked by the SSN pattern guard.

  The request becomes `rejected`, with the reason and staff note recorded. Payroll keeps the prior valid election, or the default if there is none. The employee sees "We couldn't use the W-4 you signed on Dec 3: <plain reason>. Your withholding hasn't changed. Please sign a new one or give your manager a paper W-4." The client manager gets a status line without the reason text.
- **Staff entered wrong values on a paper form.** A correction row (§3.4.4). If a committed payroll already used the wrong values, the existing corrective-paycheck process handles it. This plan doesn't add one.

### 3.6 Lock-in letter

1. Staff (`:manage_client_configuration`) open the employee's **Withholding** card, then **Record withholding letter**. Each letter is its own append-only row in `employee_withholding_letters` (§5.7), whether or not it changes the election. They enter:
   - the agency (IRS or DRT; for Guam income tax the plan expects DRT, which DRT confirms, §12.3);
   - the letter type: initial lock-in, modification (Letter 2808C in the IRS Q&A, or the agency's equivalent), or release;
   - the letter date and the date the letter says to begin;
   - the filing status and adjustments the letter sets;
   - a reference without the SSN.
2. **Initial lock-in.** The system compares the letter's withholding with the employee's current W-4 (comparison rule in step 6).
   - If the current W-4 is non-exempt and already withholds more than the letter, Payroll keeps the current W-4. The letter is recorded with "Current W-4 withholds more; kept." No election is appended.
   - Otherwise the system appends an `agency_lock_in` election effective on the begin date the letter gives. Staff can't pick another date; the letter sets it. A begin date less than 45 days after the letter date gets a warning to check the letter, since the regulation doesn't allow it.
   - Either way the employee shows **Locked by tax agency**. The flag is derived from the letters for a given date, not stored on the employee row: a lock-in is active on date D when the latest letter whose begin date is on or before D is an initial lock-in or modification. A release counts only from its own effective date, so recording a future-dated release doesn't end the lock-in early.
3. **Modification.** Appends an `agency_lock_in` election effective on the date the modification letter gives. If it gives none, the next payroll paid after receipt, since the IRS treats Letter 2808C as effective on receipt.
4. An HR task, **Give the employee a copy of the letter**, is due in 10 business days. Its owner is whoever received the letter (an open question for Cornerstone, §12.2).
5. **While a lock-in is active, the employee app blocks a decrease before signing.** "Active" is evaluated on the signing date (step 2), so a release that hasn't reached its effective date doesn't lift the block; a W-4 signed before the release takes effect is checked against the lock-in, and the employee furnishes a new one after the release (step 7). At the Review step the server runs the comparison. If the new W-4 claims exempt, would withhold less, or the comparison is ambiguous, the app stops before the Sign screen: "A tax agency letter sets your withholding. You can only sign a W-4 that withholds more. Contact Cornerstone if you think this is wrong." An increase can be signed and goes to review as usual. A paper W-4 that decreases is received, kept, and marked invalid with `lock_in_decrease`.
6. **Comparison rule.** The engine computes withholding per paycheck under both elections at a grid of wages for the employee's pay frequency: the employee's last six paychecks, plus fixed points from the lowest to the highest band of the current Worksheet 1A tables. "Withholds more" means at least as much at every grid point and more at one or more. Anything else counts as ambiguous and is treated as not more. The review screen shows the grid.
7. **Release.** A release letter appends `agency_release` and ends the flag. After release, Payroll uses a W-4 the employee furnishes after the release; until one arrives, Single with no adjustments, as reg §31.3402(f)(4)-1(d) requires. Payroll doesn't fall back to a W-4 from before the lock-in.
8. Rehire within 12 months: the lock-in carries over. The rehire screen shows it.

### 3.7 Cornerstone review

1. A new staff queue, **W-4s to review**, sits in the M5 firm queue when that exists, or under Employees until then. Staff with `:payroll_operations` can see it. It's sorted by **apply-by payroll** (§4) and shows client, employee, date received, signing mode (self-service, assisted in person, or paper), what changed in plain words, the apply-by payroll and its pay date, and any flags: lock-in, NRA, exempt, off-island address, address differs from the record, multiple employers.
2. Opening a W-4 shows:
   - the filled official form (and, for a paper request with an uploaded scan, a link to download the signed original);
   - for assisted-in-person forms, the facilitator's name and role, the ID type checked, and the attestation timestamp;
   - a "what changes" comparison with the current election;
   - withholding per paycheck before and after, computed for the next payroll at the employee's current pay (a preview, not saved);
   - payroll timing choices, reusing #721's layout (§4.3).
3. Actions: **Apply starting <payroll>** or **Treat as invalid** (§3.5). Both need `:manage_client_configuration`, which is what `EmployeeChangeRequest#authorized_review_actor!` already enforces. Accountants see the queue but don't decide. Applying writes the election with source `employee_esigned` (`receipt_method = employee_esign` for self-service or `assisted_esign` for assisted in person) or `paper`, and links the request and signature. There's no edit. Nobody can review a W-4 they signed or facilitated in assisted mode. An NRA W-4 is applied as signed and then handled through the manual procedure in §9.
4. The review copy shows the SSN as last four only. The full SSN appears only on the agency copy (L11) or on an uploaded scan of a signed paper original (§3.9).

### 3.8 In-person assisted W-4 signing (decision 8, W4-4b)

For employees who aren't tech-savvy or who have no app account or email — for example, kiosk-only workers who clock in at a workplace kiosk — a client manager or Cornerstone staff member can open the W-4 on their own device so the employee can complete and sign it in person. Assisted mode does not require `employee_portal_enabled` or an `EmployeeAccountLink`.

1. **Manager preparation and in-person ID check.** From the employee's **Withholding** tab (when `hr.w4_assisted_signing` is on for the company), the manager or Cornerstone staff member selects **Start assisted W-4 signing**.
   - The facilitator passes a fresh step-up verification (`RecentVerification` / `useStepUpRequest`; second factor once `REQUIRE_MFA=true`, first factor while off in demo/staging).
   - The facilitator views the employee's government photo ID in person, picks the **ID type checked** from a controlled list (`guam_driver_license`, `guam_id`, `us_passport`, `passport_card`, `military_id`, `permanent_resident_card`, `employment_authorization_card`, `compact_passport_fsm_rmi_palau`, `other_government_photo_id`) — **no photo of the ID and no ID number are collected or stored** — and checks the attestation: *"I examined <employee>'s ID in person. I will hand this device to <employee> so they complete and sign this Form W-4 themselves. I may explain the form, but I will not enter their answers or sign for them."*
2. **Device handoff and session lock.** Tapping **Lock device and hand to employee** calls the server to mint a short-lived, single-use, single-employee assisted session (`employee_w4_assisted_sessions`, §5.8): 15-minute idle timeout, 30-minute hard expiry, opaque token returned once and stored server-side only as its SHA-256 digest.
   - **No manager data visible:** before rendering Step 1, the browser clears all in-memory API/query caches and manager UI state, **signs out the manager's Clerk session**, and opens the locked full-screen assisted route holding only the single-use assisted token in JavaScript memory (never in `localStorage`, `sessionStorage`, URL query parameters, or persistent cookies). No navigation bar, company switcher, employee roster, or other employee's data exists in memory or DOM. Hitting Back or opening another tab lands on a signed-out screen.
3. **Employee fills in and signs.** The employee holds the device and completes the same verbatim IRS flow as §3.1:
   - Step 1(a)–(b) with full SSN typed, verified against `employees.ssn_encrypted` via the keyed fingerprint and discarded (if the SSN isn't on file or doesn't match, signing stops and points to a paper W-4);
   - Steps 1(c)–4, Exempt, NRA and worksheets, with `autocomplete="off"` and `autocorrect="off"` on every field;
   - Review (including the lock-in decrease block in §3.6 step 5);
   - **Sign** screen (§2.1): shows the read-only selections, the one-line in-person ID verification note (replacing the employee's second-factor screen), the verbatim IRS Step 5 perjury jurat, the counsel-approved assisted-signing notice, **Type your full legal name** (§9.1 matching rules), and **Sign W-4** as the final entry.
4. **Receipt, automatic sign-out, and nothing cached.** On submit, the server validates the single-use token (active, not idle-expired, not hard-expired, matching `company_id` and `employee_id`), payload SHA-256, `visited_steps`, SSN fingerprint match, name match, approved assisted ceremony text (draft allowed in demo only) and active `hr.w4_assisted_signing` switch. In one transaction (Company → Employee → request lock order), it consumes the assisted session (`completed`), inserts the append-only `employee_w4_signatures` row (`signing_mode = assisted_in_person`, `auth_level = assisted_in_person_id_check`, facilitator identity, ID type, attestation time, session and device evidence, timestamps), supersedes any pending `w4` request, and creates the new `pending` `w4` change request (`received_on` = Guam date).
   - The browser immediately wipes all form state and the token from memory and shows a plain receipt: *"W-4 received on <date>. You can hand this device back to <manager name>."* No SSN, no dollar amounts, and no PDF are shown or downloaded onto the manager's device. If the employee has an email on file, they receive the standard receipt email (no W-4 values); if they want a paper copy, the manager can print the masked copy after signing back in.
   - Tapping **Finish & close**, waiting out a short post-receipt countdown, hitting **Cancel**, or hitting the 15-minute idle / 30-minute hard timeout invalidates the server token (if still active), clears in-memory state, sends `Clear-Site-Data: "cache", "storage"` where supported, and lands on a clean signed-out screen (*"Session ended. Sign in again to return to Payroll."*). Every assisted API response sends `Cache-Control: no-store`.
5. **Cornerstone review.** The signed form enters **W-4s to review** (§3.7). The facilitating manager or staff member (`assisted_by_user_id`) is blocked from reviewing it (`same_person_reviewer?`). Applying writes the election with `source = employee_esigned` and `receipt_method = assisted_esign`.

### 3.9 Uploading the signed paper original (decision 9, W4-2c)

For any of the three forms — W-4, W-9 or paper I-9 — Cornerstone staff (`:payroll_operations`) or a client manager can upload a scan or PDF of the signed paper original instead of using a digital signing flow, whichever is more convenient.

1. **Paper W-4 upload (behind `hr.w4_digital`, W4-2c).**
   - When Cornerstone staff record a paper W-4 (W4-2b, `source = paper`), they can attach the signed PDF or photo/scan in the same form, or upload it later from the employee's Withholding history against any existing `paper` election.
   - From W4-3, a client manager submitting a paper W-4 in an approval-first company can attach the signed original to their pending `w4` change request; when Cornerstone applies that request, both the request and the resulting `paper` election resolve the same upload without mutating either append-only table. In a client-managed company, the upload attaches directly to the `client_direct` / `paper` election.
   - Because `employee_w4_elections` is append-only, the upload row (`employee_signed_form_uploads`, §5.9) points at `employee_w4_election_id` (or `employee_change_request_id` from W4-3), never updating the election row.
   - **Employee self-view:** once the employee app's W-4 screen lands (W4-4), an employee sees and can download **their own** uploaded W-4 scan under Tax forms → **Withholding (W-4)** history alongside any e-signed W-4 PDFs.
2. **Paper I-9 upload (behind `hr.i9_dates`, W4-2c).**
   - On an employee's existing paper I-9 record (`EmployeeI9Record`), Cornerstone staff or a client manager can upload a scan or PDF of the signed paper Form I-9 (`form_kind = i9`, linked to `employee_i9_record_id`). If an employer keeps copies of supporting documents consistently for all hires (8 CFR §274a.2(b)(3)), they may upload those with the I-9 scan. The upload follows the I-9 retention schedule (`EmployeeI9Record#retention_details`: later of 3 years after hire or 1 year after termination).
3. **Paper W-9 upload (behind `hr.w9_digital`, W9-1).**
   - On a contractor's record (`employment_type = contractor`), Cornerstone staff or a client manager can upload a scan or PDF of the signed paper Form W-9 (`form_kind = w9`), linked to the contractor's W-9 record (`employee_w9_submissions`, `source = paper_upload`, §5.10).
4. **Safety checks, immutability, and replacement scans.**
   - **Allowed formats and size:** PDF, PNG, JPEG (`jpg`/`jpeg`) and WebP only (`application/pdf`, `image/png`, `image/jpeg`, `image/webp`); maximum **10 MB** per file, enforced on actual read bytes. No Office files, ZIPs, SVGs, CSVs or executables.
   - **No virus scanner:** respects the org decision (`docs/MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md` §1.11). Uses the existing file safety checks (`ClientDocumentFileValidator`-equivalent non-empty byte check, byte-size cap, allowlisted extension, `Marcel::MimeType` magic-byte detection matching the extension, declared MIME compatibility, `%PDF-` / image structure check and filename sanitization) and keeps the `ClientDocumentScanner` adapter boundary intact (`scan_status = not_scanned` via `ClientDocumentScanner::Noop`).
   - **Append-only and private:** uploads are stored in the private R2 bucket (`R2StorageService`), never given public or pre-signed URLs, protected by DB `BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE` triggers, served only through authorized endpoints with `Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff`, `Content-Disposition: attachment`, SHA-256 verification on download (`EmployeePortalFrozenDocuments#stored_bytes` pattern) and audit logging.
   - **Unreadable scan:** there is no delete button. If a scan is blurry or missing a page, staff or a client manager uploads a clearer scan linked via `replaces_upload_id`; the earlier upload stays retained in history.

### 3.10 Contractor Digital W-9 (decision 10, W9-1)

A small independent slice for 1099 contractors (`employment_type = contractor`). It feeds 1099-NEC preparation (`Form1099NecAggregator`, `Form1099InputsFingerprint`, `Form1099FilingReadiness`, `YearEnd::Checklist`) and has **no payroll engine effect**.

1. **Request or upload.** With `hr.w9_digital` on for a client, Cornerstone staff (`:payroll_operations`) or a client manager opens a contractor's record and chooses either **Send digital W-9 request** or **Upload signed paper W-9** (§3.9).
2. **Contractor access and verification.**
   - If the contractor has an active `EmployeeAccountLink`, they can sign inside the portal with a fresh step-up check (`RecentVerification`).
   - Otherwise, Payroll emails a single-use, 14-day W-9 request link (`employee_w9_invites`, token stored as SHA-256 digest) to the contractor's email on file. Before the signing screen opens, the contractor confirms identity with a fresh 6-digit one-time verification code sent to that email (10-minute expiry, 5-attempt lockout). Whether a one-time link plus email code satisfies the IRS "reasonably certain" rule or requires a full MFA login is confirmed with counsel (§12.1).
3. **Official Form W-9 (Rev. March 2024) content.** The flow collects every field on the paper form word for word:
   - Line 1 (name of entity/individual as shown on income tax return) and Line 2 (business name / disregarded entity name, if different);
   - Line 3a (federal tax classification: Individual/sole proprietor, C Corporation, S Corporation, Partnership, Trust/estate, LLC with tax code C/S/P, or Other with description);
   - Line 3b (foreign partners, owners, or beneficiaries checkbox when applicable);
   - Line 4 (exempt payee code and FATCA exemption code, optional);
   - Lines 5–6 (street address, city, state, ZIP) and Line 7 (optional account numbers);
   - Part I (SSN or EIN, validated for format and matched to Line 3a rules);
   - **Part II Certification:** exact verbatim IRS perjury statement (items 1–4). A contractor who has been notified by the IRS that they are currently subject to backup withholding can explicitly cross out item 2, as Form W-9 instructions require; anyone who cannot certify U.S. person status (item 3) is stopped and told to furnish paper Form W-8BEN or W-8BEN-E instead.
4. **Signing ceremony.** Immediately after the selections and verbatim Part II certification comes the program notice (`w9_ceremony_versions`), **Type your full legal name** (plus title when signing for a business entity), and **Sign W-9** as the final entry. The client echoes the canonical payload's SHA-256.
5. **Evidence and TIN handling.** The server saves an append-only `employee_w9_submissions` row (`source = contractor_esigned`) with `tin_last4` and a keyed HMAC fingerprint (`W9_TIN_FINGERPRINT_KEY_V1`, matching §5.5), renders a masked official Form W-9 PDF (TIN last four only) via `OfficialPdfOverlay`, and creates a `pending` `employee_w9_review_requests` row holding the incoming TIN encrypted only until review completes (§5.10). A staff-only, audit-logged **Copy for tax agency / payer record** reproduces the full TIN from `employees.ssn_encrypted` or `employees.contractor_ein` on demand only if its keyed fingerprint still matches.
6. **Cornerstone review and 1099-NEC handoff.** Cornerstone staff (`:manage_client_configuration`) can **Apply** or **Mark invalid** (never edit). Applying writes the confirmed identity fields (`first_name`/`last_name` or `business_name`, `contractor_type`, address, `ssn_encrypted` or `contractor_ein`) and `w9_on_file = true` onto `employees`, scrubs the temporary encrypted TIN from the review row, and marks any `contractor_tax_form` readiness requirement verified. Because `Form1099InputsFingerprint` hashes all of those fields including `w9_on_file`, any prior "1099s ready" sign-off automatically becomes stale and `PAYEE_W9_MISSING` clears. If item 2 was crossed out (backup withholding under IRC §3406), the review queue flags it prominently for manual handling; `PayrollCalculator` and `GuamTaxCalculatorV2` are not touched.

### 3.11 Future project: Digital Form I-9 (decision 11; not built in these slices)

Digital Form I-9 is planned as a **separate, later project** with its own design plan and PR series. Nothing in slices W4-1 through W4-6 or W9-1 builds electronic Form I-9 completion (only paper I-9 scan uploads ship in W4-2c behind `hr.i9_dates`).

Scope captured for that future project:
- **Section 1:** completed by the employee no later than the first day of employment for pay, either on their own device in the employee app or in in-person assisted mode; includes **Supplement A (Preparer and/or Translator Certification)** whenever anyone assists or translates Section 1.
- **Section 2:** completed by the employer (or an authorized representative) after examining original acceptable identity and work-authorization documents within **3 business days** of the employee's first day of employment (or on the first day if employment lasts fewer than 3 business days, 8 CFR §274a.2(b)(1)(iii)), including Supplement B for rehires/reverification and Guam-relevant List A options (such as FSM/RMI/Palau Compact passports with Form I-94).
- **Electronic I-9 standards (8 CFR §274a.2(e)–(i)):** integrity, accuracy and reliability controls; tamper-evident prevention and detection; inspection and QA program; comparable indexing and legible hardcopy reproduction for 3-business-day agency inspection (§274a.2(b)(2)(ii)); written business-process documentation (§274a.2(f)); authorized-only access, backup/recovery, user training and a secure permanent audit trail recording date, actor and action for every create, complete, update, modification, alteration or correction (§274a.2(g)); and compliant electronic signature attestations for both the employee (§274a.2(h)) and the employer/representative (§274a.2(i)).
- **Retention:** **3 years after the date of hire or 1 year after the date employment is terminated, whichever is later** (8 CFR §274a.2(b)(2)(i)), matching `EmployeeI9Record#retention_details`. Any copies of supporting documents follow the non-discriminatory consistency rule (8 CFR §274a.2(b)(3); 8 U.S.C. §1324b) and the same retention period.
- **Deferred open question:** **Section 2 remote examination procedures** (standard authorized-representative physical examination vs the DHS E-Verify live-video alternative procedure for E-Verify employers in good standing, §12.1 and §12.2).

## 4. Effective dates

### 4.1 Why pay dates

Payroll selects the election by pay date: `w4_election_on(pay_date)` takes the latest row with `effective_on <= pay_date` and `w4_signed_on <= pay_date`. So for a W-4, `effective_on` means "the first pay date this election governs". Every rule below uses pay dates. Period start and end dates never become an election's `effective_on`.

Example of the trap this avoids: P1 covers Dec 1–14 and is paid Dec 19; P2 covers Dec 15–28 and is paid Jan 2. An election meant for P2 with `effective_on = Dec 15` would also govern P1, because Dec 15 ≤ Dec 19.

### 4.2 Terms

- `received_on`: the Guam date the employer received the form. E-signed forms use the signing date. Paper forms use the date entered.
- `due_on = received_on + 30 days` for a replacement. For a new hire's first W-4, `due_on = received_on`, because the law makes a first form effective from the first payment on or after it's furnished (L14). For an exempt renewal received on or before the old exemption's deadline, `due_on` is the earlier of `received_on + 30 days` and the day after the deadline (§4.6).
- A replacement W-4 is **due** for every run, of any `run_purpose`, whose pay date is on or after `due_on`, except system-generated correction paychecks, which recompute an earlier paycheck under the election that governed it. This is slightly stricter than the law, which looks at period end dates for regular runs; it is never later, and it covers off-cycle bonus, commission, tips, final and adjustment runs without a special case.
- **Hard stop:** a replacement's `effective_on` can't be later than `due_on`. Every run paid on or after `due_on` then uses it.
- **Apply-by payroll:** the first run, saved or predicted, whose pay date is on or after `due_on`. Shown to the employee and the reviewer; used for sorting and reminders.

### 4.3 Defaults

Because the election is picked by pay date, every run paid on the same date (a regular run and an off-cycle run, say) always uses the same election. So the reviewer picks a **target pay date**, not a single run, and all runs paid that day move together. The terms below use:

- **Runs on the schedule:** saved runs of every `run_purpose` (except system correction paychecks, §4.2) plus the predicted scheduled runs from `PayrollSubmissions::Catalog` (§4.5). A predicted run counts like a draft.
- **Closed pay date:** a pay date with at least one approved or committed run.
- **L:** the latest pay date of a run on the schedule before the target. Every run paid on or before L stays on the old election.

| Case | `effective_on` | Allowed |
|---|---|---|
| First W-4 for a new hire | `max(hire_date, w4_signed_on, received_on, day after the latest closed pay date)`. With no closed pay date on or after receipt, it governs every wage payment on or after receipt | That value only. Earlier is before the form existed or rewrites a closed run; later would leave a payment on default withholding after the form arrived. If a run paid after signing is already approved, the reviewer can unapprove it first; a committed one keeps default withholding. |
| Replacement (Leon's decision 1) | Target pay date T = the earliest pay date on or after `received_on`, after every closed pay date, on which every run is draft or predicted. `effective_on = max(w4_signed_on, received_on, L + 1 day)`, which is never after T. A form never governs a payroll paid before the employer received it, even when it was signed earlier (a paper form signed Jan 1 and received Feb 1) | Any target pay date from the earliest one after every closed pay date (calculated runs allowed) to the apply-by payroll. A target whose `effective_on` would be after `due_on` is refused. |
| Run already calculated | Its pay date is offered with "Recalculation needed" (as #721). Calculated runs sharing that pay date are listed together | Allowed. Approval of each stays blocked until recalculation (§4.4). |
| Run approved or committed | Its pay date is closed and isn't offered. No pay date on or before a closed pay date can be targeted, because an election applies to every pay date from `effective_on` on. A later pay date can be targeted unless it would put `effective_on` after `due_on` (the hard stop in the row above) | An approved run needs the existing authorized unapprove first. Committed runs are never changed. If `due_on` falls before a run that's already approved, the queue shows "Unapprove and recalculate <payroll>, or this W-4 will be late." |
| Exempt renewal signed in December on the next year's edition | `max(Jan 1, received_on, day after the latest closed pay date)` | Not before Jan 1 (reg (a)(3)). Never on or before a closed pay date (§4.3). |
| Exempt renewal signed in January or later | Normal replacement timing, as above | The prior year's exempt election governs until the lapse date (§4.6), so there's no gap. `effective_on` is never before `w4_signed_on`, so a January renewal can't be dated Jan 1. A late exempt claim applies only to future wages; taxes already withheld aren't refunded (Pub 15 §9). |
| Next-year edition (not exempt) signed in December | `max(Jan 1, received_on, day after the latest closed pay date)` | Not before Jan 1 (reg (a)(3)). Never on or before a closed pay date (§4.3). |
| Agency letter or lapse (no signature) | The letter's begin date (§3.6) or the day after the deadline (§4.6) | Set by the system or the letter; no reviewer choice. These rows have no signed date (§5.1). |

The reviewer sees each option as a pay date with its payrolls (name, period, status), never as a raw date. The request stores the chosen pay period ids for display; the engine uses only `effective_on`. If a run's pay date is edited after a W-4 is applied, the paycheck fingerprint changes and the stale check (§4.4) forces recalculation.

### 4.4 Enforcement at calculate, approve and commit (protected payroll change)

1. **Stale election, every W-2 employee.** Change only `EmployeeDocumentReadiness.require_payroll_ready!`'s `stale_withholding` check (`employee_document_readiness.rb:71-76`), which `PayPeriodLifecycleService#validate_employee_document_readiness!` runs at approve and commit. `PayrollReadinessPolicy#fingerprint_scoped?` **doesn't change**. Widening it would make every item calculated before deploy fail `staleness_reason`'s missing-fingerprint check (`payroll_readiness_policy.rb:232-234`) and would also change its other callers: payment-delivery sync (`payroll_item.rb:116`), materialization (`pay_period_lifecycle_service.rb:375`), correction-rate preservation (`pay_periods_controller.rb:469`) and the fingerprint capture itself (`payroll_calculation_context.rb:78`). The narrow change:
   - drop the `intake_exception.blank?` guard, so every employee is checked;
   - keep the contractor skip;
   - skip items where `PayrollReadinessPolicy.verified_correction_paycheck?` is true, since they recompute an earlier paycheck under the election that governed it;
   - read `tax_rule_snapshot["w4"]` the way `EmployeeW4SummaryBuilder#payroll_item_w4_snapshot` does:
     - `w4` missing, not a Hash, or a Hash without the `election_id` key: a snapshot from before Sep 8, which only exists on committed runs. Skip.
     - `"election_id" => nil`: calculated with default withholding and no election. If `w4_election_on(pay_date)` now returns an election, block: the first W-4 arrived after calculation.
     - `"election_id" => <id>` that differs from `w4_election_on(pay_date)&.id`: block.
   - keep the existing message ("Recalculate payroll after confirming or changing withholding setup for: <names>.") so current specs and screens keep matching.

   Every item calculated since Sep 8 already records `election_id` (`payroll_calculator.rb:601`). So a run that was calculated before W4-1 deploys is blocked only if that employee's governing election actually changed after calculation, which is exactly the case the check exists for. Nothing else in flight is newly blocked.
2. **Overdue review.** A pending W-4 is due for a run (§4.2) when the run's pay date is on or after its `due_on`. Approval of that run is **blocked**: "Review <name>'s W-4 received Dec 3. By law it applies to this payroll." For an earlier run, a non-blocking notice: "<name> has a W-4 waiting for review. It can wait until the Jan 3 payroll." The check uses saved runs only, so it works on every schedule, including monthly and manual ones.
3. An NRA election without an income tax amount entered for the item blocks approval of that item only (§9).
4. Regression cases for a W-4 received while the run is draft, calculated and approved (M5 B6). They're listed in §10.

### 4.5 Schedules Payroll can't predict

`PayrollSubmissions::Catalog#derivable?` predicts only semimonthly schedules and anchored weekly or biweekly ones. For monthly, unanchored weekly or biweekly, and manual schedules:

- the apply-by payroll reads "the first payroll paid on or after <due_on>" until a run with that pay date exists;
- the default target is the earliest saved run that isn't calculated; if none exists, "the next payroll you create" with `effective_on = max(w4_signed_on, day after the latest saved pay date)`;
- the overdue block (§4.4.2) works unchanged because it reads saved runs;
- the queue badge turns red 5 business days before `due_on` when no run is saved, so staff ask the client about the next pay date.

### 4.6 Exempt lapse

- Deadlines live in `W4FormEdition`: 2026 edition → Feb 16, 2027; 2027 edition → Feb 15, 2028 (from the July 2026 draft; checked again against the final form). DRT confirms the Guam dates.
- A job runs daily at 00:15 Guam time. For each employee where the Y deadline has passed and the election that governs the day after the deadline (`w4_election_on(deadline + 1)`) is exempt with `exempt_tax_year = Y`, it appends `system_exempt_lapse` effective the day after the deadline. A replacement that takes effect later doesn't stop the lapse: the expired exemption would otherwise govern the runs in between. Elections are picked by `effective_on`, then creation order (`employee.rb:732-741`), so the later replacement still governs from its own date. The lapse row is: Single, no adjustments, `withholding_exempt = false`. Pub 15 requires this default rather than a return to an earlier non-exempt W-4; counsel confirms in §12.1.
- The job skips an employee who has a W-4 claiming exempt for the new year that was received on or before the deadline but isn't decided yet (a pending `w4` request). That pending renewal is **due** for every run paid after the deadline, so the overdue-review block (§4.4.2) stops approval of those runs until Cornerstone decides it. If it's marked invalid after the deadline has passed and no other valid renewal exists, `reject!` appends the `system_exempt_lapse` row in the same transaction, effective the later of the day after the deadline and the day after the latest closed pay date (§4.3), so the stale-withholding check (§4.4.1) blocks approval at once until the run is recalculated. Waiting for the next daily run would leave a window to approve a post-deadline payroll with no income tax withheld.
- As a second guard, `EmployeeDocumentReadiness` refuses approval and commit when the election governing a run's pay date is exempt and that pay date is after the edition's deadline. The engine never withholds $0 on an expired exemption, whatever the job's timing.
- The job is idempotent: one lapse row per employee per year, enforced by a partial unique index.
- `EmployeeW4SummaryBuilder` reads the deadline from `W4FormEdition` instead of the hardcoded Feb 15.

## 5. Data model

Every new column and table is additive and tenant-keyed. Each table gets RLS policies and a `RLS_CALLER_INVENTORY` entry in the same PR. RLS enforcement is already live (Dec 1), so they don't wait for the old Dec 9–11 window.

### 5.1 `employee_w4_elections` (extend)

Each column lands in the slice that also creates whatever it references, so every slice ships on its own with the module off.

| Column | Type | Slice | Rule |
|---|---|---|---|
| `received_on` | date, null | W4-1 | Required for sources `employee_esigned` and `paper`. Must be on or after `w4_signed_on`. |
| `receipt_method` | string, null | W4-1 (expanded W4-4b) | `employee_esign`, `paper`, `agency_letter`, `system`; W4-4b adds `assisted_esign` via an additive check-constraint expansion. Older rows stay null. |
| `withholding_exempt` | boolean, not null, default false | W4-1 | If true: `filing_status = single` (placeholder, L6); Step 2 false; Steps 3, 4(a), 4(b), 4(c) zero; `exempt_tax_year` not null; NRA false. Check constraint. |
| `exempt_tax_year` | integer, null | W4-1 | |
| `nonresident_alien` | boolean, not null, default false | W4-1 | If true: exempt false and `filing_status` in (`single`, `married_separate`). |
| `employee_w4_signature_id` | bigint, null | W4-3 | Composite FK `(employee_w4_signature_id, company_id)` to `employee_w4_signatures (id, company_id)`, added with that table. Check: required when `source = employee_esigned`. |
| `employee_change_request_id` | bigint, null | W4-3 | Composite FK `(employee_change_request_id, company_id)` to `employee_change_requests (id, company_id)`. That target needs a unique index on `employee_change_requests (id, company_id)`, which doesn't exist today (`schema.rb:1339-1346`); W4-3 adds it first. |
| `employee_withholding_letter_id` | bigint, null | W4-5 | Composite FK to `employee_withholding_letters (id, company_id)` (§5.7). Check: required when `source` is `agency_lock_in` or `agency_release`. No such rows exist before W4-5, so the check validates on an empty set. |

New `source` values: `employee_esigned`, `paper` (new paper entries by staff or client; existing `staff` and `client_direct` rows stay as they are), `agency_lock_in`, `agency_release`, `system_exempt_lapse`. W4-1 adds them all to the check constraint and `SOURCES`; nothing writes the agency sources before W4-5 or `employee_esigned` before W4-3.

**Signed date by source.**

- `effective_before_signature?` checks `staff client_approved client_direct employee_creation employee_esigned paper`. Only sources that come from a signed form are in the list.
- `agency_lock_in`, `agency_release` and `system_exempt_lapse` have no employee signature. `complete_values` sets `w4_signed_on` and `w4_source_reference` to nil for them instead of carrying the prior election's values forward (`employee_w4_election_change_service.rb:113-125`). The letter row (§5.7) is the evidence for agency rows. A nil `w4_signed_on` passes `Employee#w4_election_on`, which accepts `w4_signed_on IS NULL`.

**Keep the employee cache and fingerprints intact.**

- `PROFILE_ATTRIBUTES`, `SNAPSHOT_ATTRIBUTES` and `DEFAULT_PROFILE_ATTRIBUTES` don't change. They mirror `employees` columns, and the change service, the calculator and the fingerprint all depend on that.
- Add `EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES = %i[withholding_exempt exempt_tax_year nonresident_alien]`. They live on the election only, with no `employees` cache columns. `sync_employee_cache!` ignores them; `complete_values` takes their baseline from the prior election, or false and nil.
- `EmployeeW4ElectionChangeService#initialize` today slices its input to `PROFILE_ATTRIBUTES` (`employee_w4_election_change_service.rb:8`), which would drop the new values. It slices to `PROFILE_ATTRIBUTES + ELECTION_ONLY_ATTRIBUTES` plus an evidence list (`received_on`, `receipt_method`, and each link column once its slice adds it). Evidence values go straight onto the new row and never into `complete_values`, `changed_from?` or the cache.
- `received_on`, `receipt_method` and the link columns are evidence. They're in neither list and never reach the engine or a fingerprint.
- `changed_from?` compares `SNAPSHOT_ATTRIBUTES + ELECTION_ONLY_ATTRIBUTES`, so a change to exempt alone still appends a row.
- The engine reads the election-only values from the governing election (`w4_election_for_calculation`), and from the calculation context snapshot for historical replays. `PayrollCalculationContext` records `withholding_exempt` and `nonresident_alien` in the snapshot and passes them to `GuamTaxCalculatorV2` from both `tax_calculator` (`payroll_calculator.rb:70`) and `snapshotted_tax_calculator` (`:1044`).
- `paycheck_input_fingerprint`, `tax_rule_snapshot["w4"]` and the `calculation_context_snapshot` that `PayrollCalculationContext.capture` writes (`payroll_calculation_context.rb:65-72`, `employee_snapshot` at `:343-352`) include the two booleans **only when true**. `IssueCorrectivePaycheckService#review_digest` (`issue_corrective_paycheck_service.rb:595-597`) hashes the stored `calculation_context_snapshot` and `tax_rule_snapshot`, so omitting false values from both keeps its digest unchanged too. Every existing fingerprint and digest stays byte-identical, which a spec proves against stored 2026 snapshots. (`AnnualTaxConfig#rules_digest` and `#review_digest` hash the tax configuration, not the W-4, so they aren't affected.)

The rows stay append-only. W4-1 adds a database trigger (`BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE`, as in `20261130170000_create_remittance_evidence.rb`) on top of the existing callbacks.

### 5.2 `employee_w4_signatures` (new in W4-3, extended in W4-4b; append-only evidence)

| Column | Slice | Notes |
|---|---|---|
| `company_id`, `employee_id` | W4-3 | Tenant key `(id, company_id)` |
| `employee_account_link_id`, `user_id` | W4-3 (nullable in W4-4b) | Required when `signing_mode = self_service`; null when `signing_mode = assisted_in_person` (an assisted employee may have no account or link) |
| `form_year`, `form_template_sha256` | W4-3 | From `W4FormEdition` |
| `ceremony_version_id`, `ceremony_digest` | W4-3 | The `w4_ceremony_versions` row shown (W4-4b adds `ceremony_kind` to `w4_ceremony_versions`: `self_service` or `assisted_in_person`) |
| `payload` (jsonb), `payload_sha256` | W4-3 | Canonical, sorted keys. Every form entry, Step 1(a)–(b) as entered, `ssn_last4`, `ssn_fingerprint` and `ssn_fingerprint_key_version` |
| `ssn_matched_record` | W4-3 | boolean; always true for e-signed rows, because a mismatch blocks signing in both self-service and assisted modes |
| `typed_name` | W4-3 | |
| `signed_at`, `received_on` | W4-3 | Guam date |
| `ip_address`, `user_agent`, `session_ref_sha256` | W4-3 | Device IP, user agent, and hashed session ref (Clerk session hash for self-service; assisted session hash for assisted mode) |
| `second_factor_verified_at`, `auth_level` | W4-3 (expanded W4-4b) | W4-3 enforces `auth_level = 'second_factor'` with `second_factor_verified_at NOT NULL`. W4-4b expands `auth_level` to `IN ('second_factor', 'assisted_in_person_id_check')` and allows `second_factor_verified_at` to be null only when `signing_mode = 'assisted_in_person'` |
| `visited_steps` (jsonb) | W4-3 | Server-recorded step views with times |
| `pdf_storage_key`, `pdf_sha256`, `renderer_version` | W4-3 | The filled official form with the SSN masked to the last four |
| `signing_mode` | W4-4b | string, not null, default `'self_service'`; check `IN ('self_service', 'assisted_in_person')` |
| `assisted_session_id` | W4-4b | bigint, null; composite FK `(assisted_session_id, company_id)` to `employee_w4_assisted_sessions (id, company_id)` (§5.8), unique where not null |
| `assisted_by_user_id` | W4-4b | bigint, null; FK to `users` `on_delete: :restrict` (the client manager or Cornerstone staff member who checked ID and launched the session) |
| `assisted_by_role` | W4-4b | string, null; `'client_manager'` or `'cornerstone_staff'` |
| `assisted_id_type` | W4-4b | string, null; controlled enum of government photo ID types viewed in person (§3.8). Never an ID number or image |
| `assisted_id_attested_at` | W4-4b | datetime, null; when the facilitator checked the in-person attestation |

W4-4b adds a check constraint enforcing the exact split: when `signing_mode = 'self_service'`, `auth_level = 'second_factor'`, `employee_account_link_id`, `user_id` and `second_factor_verified_at` are required and all `assisted_*` columns are null; when `signing_mode = 'assisted_in_person'`, `auth_level = 'assisted_in_person_id_check'` and `assisted_session_id`, `assisted_by_user_id`, `assisted_by_role`, `assisted_id_type` and `assisted_id_attested_at` are required (and `second_factor_verified_at` is null).

Triggers refuse `UPDATE`, `DELETE` and `TRUNCATE`, as on the remittance evidence tables. There is no `withdrawn` column because a signed W-4 can't be withdrawn. RLS policies scope by `company_id`; the employee endpoints also check that the row belongs to the signed-in employee's own link (or, for an assisted-signed W-4 later viewed by an employee who activates an account, `employee_id = link.employee_id`). W-4 JSON and PDF responses send `Cache-Control: no-store`. PDFs are served only through authorized download endpoints, never public storage URLs.

### 5.3 `employee_change_requests` (extend, W4-3; assisted hook in W4-4b)

- Add `request_kind = 'w4'` to the check constraint.
- Add `employee_w4_signature_id` (null; required when the kind is `w4` and the request came from the employee app or, from W4-4b, an assisted-signing session), with a composite FK to `employee_w4_signatures (id, company_id)`.
- Add a unique index on `(id, company_id)`, so `employee_w4_elections` (§5.1) and `employee_signed_form_uploads` (§5.9) can point at a request with a composite FK.
- **Replace the one-pending index** with two partial unique indexes. `(employee_id) WHERE status = 0 AND request_kind <> 'w4'` **keeps the existing name** `idx_employee_change_requests_one_pending`, so the two `RecordNotUnique` rescues that match on that name (`address_requests_controller.rb:7-11`, `client_employee_update_service.rb:1214-1217`) keep working unchanged. `(employee_id) WHERE status = 0 AND request_kind = 'w4'` gets a new name, `idx_employee_change_requests_one_pending_w4`. This keeps today's rule for every other request (Leon's decision 3).
- `proposed_changes` holds the W-4 values. `original_values` holds the id of the election being replaced. `review_notes` holds the invalid reason code and note.
- **Callers that read "the" pending request.** With two pending requests possible, each must exclude `w4` where it means the non-W-4 one:
  - `EmployeeProfiles::Profile#requests` (`profile.rb:29-31`) feeds `pending` (`:11`), `other_request_pending` (`:21`) and `AddressRequestsController#create`'s 409 check (`address_requests_controller.rb:14`). It adds `where.not(request_kind: "w4")`, so a pending W-4 never makes the address screen say another request is pending.
  - `ClientEmployeeUpdateService#ensure_no_pending_request!` (`client_employee_update_service.rb:1161`) adds the same filter.
  - `EmployeeChangeRequest.supersede_pending_address!` (`employee_change_request.rb:99`) adds it too. Otherwise `find_by` can return the W-4 row, `profile_address?` is false, and the real address request is never superseded.
- **Code paths that assume an employee request is an address change.**
  - `profile_address_origin?` **stays as it is**, so it's still true for a link-originated W-4. Only the address validation is skipped: `validate :validate_profile_address_origin, on: :create, if: -> { profile_address_origin? && request_kind != "w4" }` (`:78`). The self-review block keeps working.
  - The self-review and company-lock checks also name `w4` explicitly, so a client manager's paper W-4 request (no link) and an assisted-signing request (from W4-4b) are covered too: `authorized_review_actor!` blocks the same person when `profile_address_origin? || request_kind == "w4"` (`:216`), and in W4-4b also blocks `employee_w4_signature&.assisted_by_user_id == actor.id`; the admin controller's `can_review` uses the same condition (`employee_change_requests_controller.rb:112`); `reject!` takes the Company lock under the same condition (`:187`).
  - `client_address_reviewer?` needs `profile_address?`, which is false for `w4`, so a client manager can never review a W-4.
  - `notify_decision!` sends the address-decision notification for any link-originated request. It checks `request_kind == "w4"` first and sends the W-4 notifications instead (§8).
  - `verify_original_values!` compares each proposed key with `employee.public_send(key)`. For `w4`, compare the referenced prior election id with `w4_election_on` for the target pay date instead. If another election was appended in between, show the reviewer what changed and require a confirmation before applying; never crash on an election-only attribute.
  - `apply_proposed_changes!` calls `EmployeeW4ElectionChangeService` with source `employee_esigned` (or `paper`) and the chosen `effective_on`, not the hardcoded `client_approved`.
  - `authorized_review_actor!` keeps `:manage_client_configuration` and `same_person_reviewer?`, which match §6.
- **Lock order: Company, then Employee, then the request.** Contact writers and `supersede_pending_address!` already lock Company → Employee → request (`employee_change_request.rb:90-95`, `address_requests_controller.rb:51-55`). Every W-4 path uses the same order:
  - **Signing** (one transaction): `Company.lock.find(company_id)`; lock the employee row; lock the pending `w4` request, if any, and mark it `superseded`; insert the signature row; insert the new request.
  - **`apply!` and `reject!` on a `w4` request**: Company; employee; the request; then re-check that it's still `pending`. Today `apply!` locks the request before the employee (`:159-163`) and `reject!` locks Company only for address-origin requests (`:187`). The `w4` branch uses the order above. Other kinds keep their current order, which can't deadlock because every path holds the Company lock first.
  - Two signatures at once queue on the Company lock. A sign-versus-apply race resolves to whichever commits first, and the other gets a clear "This W-4 was replaced" or "already decided" error.

### 5.4 Code registry, not a table: `W4FormEdition`

`api/app/services/w4_form_edition.rb` holds one entry per year:

- the template path (`lib/assets/irs_form_w4_<year>.pdf`) and its SHA-256;
- the page count (the 2026 final form has 5 pages, including the 15-line Step 4(b) Deductions Worksheet with the new tips, overtime, car-loan-interest and senior lines) and field map;
- the Step 3 child amount ($2,200 for 2026);
- the Step 1(c)–4(c), Exempt, worksheet and jurat text, stored as frozen strings and checked against the template by a spec;
- the exempt renewal deadline;
- the date it becomes available.

Adding a year is a reviewed PR each December, part of the annual tax update. Pub 15-T gives up to 90 days to adopt new IRS guidelines.

### 5.5 No new SSN storage (Leon's decision 4)

- The payload holds the last four digits and an HMAC fingerprint. The fingerprint uses a **dedicated, versioned key** (`W4_SSN_FINGERPRINT_KEY_V1` in Rails credentials), not `TaxIdDigest`, whose key comes from `secret_key_base`. The key version is stored with each row, so rotating to v2 never breaks old evidence.
- The stored PDF is masked.
- The staff "Copy for tax agency" PDF is generated on demand for admin staff (`:manage_client_configuration`), never stored, and audit-logged. It fills the full SSN from `employees.ssn_encrypted` **only if** the record's fingerprint under the row's key version still matches the signature. If the SSN on record has changed since signing, the copy keeps the SSN masked and adds: "SSN on record changed on <date>. The SSN on this W-4 can't be reproduced. Ask the employee for a new W-4." Payroll never puts a newer SSN on an older W-4.
- Because `ssn_encrypted` holds only the current SSN, the original full SSN on an old W-4 can't be reproduced after the record changes. That's the accepted cost of not storing it.
- The agency copy completes the "Employers Only" block: employer name and address, first date of employment, and EIN.

### 5.6 `employee_w4_drafts` (new, W4-4)

The saved draft from §9.1, so a reload or app switch during the second-factor step doesn't lose the employee's entries.

| Column | Notes |
|---|---|
| `company_id`, `employee_id`, `employee_account_link_id`, `user_id` | Tenant key `(id, company_id)`. Unique on `employee_account_link_id`: one draft per link |
| `form_year` | From `W4FormEdition` |
| `entries` (jsonb) | The form entries so far. Never a raw SSN |
| `ssn_last4`, `ssn_fingerprint`, `ssn_fingerprint_key_version`, `ssn_checked_at` | Set when the typed SSN matches the record (§3.1). The SSN itself is discarded after the check |
| `visited_steps` (jsonb) | Server-recorded step views with times, copied into the signature row on signing |
| `expires_at` | 24 hours after the last save. Not null |

- It's a working copy, so rows update in place; there's no append-only trigger. A draft is never evidence and never counts as received.
- Deleted on signing (in the signing transaction), when the employee switches employer mid-flow, when the link ends, and by a daily cleanup of expired rows. An expired draft is never loaded.
- RLS policies and a `RLS_CALLER_INVENTORY` entry in W4-4. The employee endpoints also check the draft belongs to the signed-in employee's own active link. Responses send `Cache-Control: no-store`.
- Signing doesn't trust the draft: the server rebuilds the canonical payload from the submitted values and checks the echoed hash (L1).

### 5.7 `employee_withholding_letters` (new, W4-5)

Lock-in, modification and release letters, stored on their own because a letter doesn't always produce an election (§3.6 step 2: "Current W-4 withholds more; kept").

| Column | Notes |
|---|---|
| `company_id`, `employee_id`, `recorded_by_id` | Tenant key `(id, company_id)` |
| `agency` | `irs` or `drt` |
| `letter_type` | `lock_in`, `modification` or `release` |
| `letter_date`, `received_on`, `begin_on` | `begin_on` is null only for a modification that gives no date (§3.6 step 3) |
| `filing_status`, `adjustments` (jsonb) | What the letter sets; null for a release |
| `outcome` | `election_appended` or `current_w4_kept` |
| `reference` | Pattern-checked, no SSN |
| `comparison_grid` (jsonb) | The grid from §3.6 step 6 when a current W-4 was compared |
| `corrects_letter_id` | Optional self-reference with `company_id`, for a data-entry correction (a new row; the original stays) |

- Append-only: `BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE` triggers, as on the remittance evidence tables.
- RLS policies and a `RLS_CALLER_INVENTORY` entry in W4-5.
- An `agency_lock_in` or `agency_release` election points at its letter through `employee_withholding_letter_id` (§5.1). The letter doesn't point at the election, so there's no circular key.
- "Locked by tax agency" is derived for a date D: after corrections, the latest letter whose begin date (a release's effective date) is on or before D is a `lock_in` or `modification`. A release recorded today with a later effective date doesn't end the lock-in until that date (§3.6 step 2). The rehire screen (§3.6 step 8) evaluates it on the rehire date and the pre-sign decrease block (§3.6 step 5) on the signing date, through the same query.

### 5.8 `employee_w4_assisted_sessions` (new in W4-4b)

Tracks each manager-launched, single-use, locked device handoff session for in-person assisted W-4 signing (§3.8).

| Column | Notes |
|---|---|
| `company_id`, `employee_id` | Tenant key `(id, company_id)` |
| `assisted_by_user_id`, `assisted_by_role` | FK to `users` (`on_delete: :restrict`); `'client_manager'` or `'cornerstone_staff'` |
| `token_digest` | string, unique, not null; SHA-256 of the single-use opaque token (plaintext returned once in JS memory, never persisted) |
| `assisted_id_type`, `assisted_id_attested_at` | Controlled enum of government photo ID types viewed in person and attestation timestamp; never an ID number or image |
| `manager_step_up_at`, `manager_auth_level` | Facilitator's step-up verification timestamp and level (`second_factor` or `first_factor`) |
| `manager_session_ref_sha256`, `device_ip_address`, `device_user_agent` | Device and session context captured at launch |
| `status` | `'active'`, `'completed'`, `'cancelled'`, `'expired'` (check constraint) |
| `started_at`, `handoff_locked_at`, `last_activity_at` | Timestamps; `last_activity_at` refreshes on each employee step |
| `idle_expires_at`, `expires_at` | 15-minute sliding idle timeout and 30-minute hard expiry |
| `ended_at`, `end_reason` | Recorded on sign, cancel, or timeout (`signed`, `cancelled`, `idle_timeout`, `hard_timeout`, `replaced`) |
| `visited_steps` (jsonb) | Server-recorded step views during the assisted session, copied into `employee_w4_signatures` on sign |

- Partial unique index on `(company_id, employee_id) WHERE status = 'active'`: at most one open assisted session per employee at a time. Starting a new one explicitly expires any earlier open session (`end_reason = replaced`).
- RLS policies on `company_id`, registered in `api/lib/rls_tables.rb` (`RLS_PROTECTED_TABLES`) and `docs/RLS_CALLER_INVENTORY.md` in W4-4b.
- Because the manager's Clerk session is signed out before handoff, assisted endpoints authenticate solely via `token_digest` under a narrow `TenantScope.as_system` lookup (documented in `docs/RLS_CALLER_INVENTORY.md`, matching `EmployeePortal::BaseController#require_employee_link!`), immediately entering `TenantScope.for_company(session.company_id)` before reading or writing any tenant data. Every response sends `Cache-Control: no-store`.
- Rows are retained for audit history (no deletion; status transitions only from `active` to a terminal state).

### 5.9 `employee_signed_form_uploads` (new in W4-2c, append-only evidence)

Dedicated private storage metadata for scans and PDFs of signed paper W-4, W-9 and I-9 originals (§3.9). Kept separate from `client_documents` (which is mutable/archivable for the Client Inbox) so tax and identity scans remain strictly append-only and isolated from general portal files.

| Column | Slice | Notes |
|---|---|---|
| `company_id`, `employee_id` | W4-2c | Tenant key `(id, company_id)` |
| `form_kind` | W4-2c | string, not null; check `IN ('w4', 'w9', 'i9')` |
| `employee_w4_election_id` | W4-2c | bigint, null; composite FK `(employee_w4_election_id, company_id)` to `employee_w4_elections (id, company_id)` (target unique index already exists on `main`). Links the scan to a `paper` W-4 election without updating the append-only election row |
| `employee_i9_record_id` | W4-2c | bigint, null; composite FK `(employee_i9_record_id, company_id)` to `employee_i9_records (id, company_id)` (target unique index already exists on `main`) |
| `employee_change_request_id` | W4-3 | bigint, null; composite FK `(employee_change_request_id, company_id)` to `employee_change_requests (id, company_id)`, added in W4-3 with the target unique index (§5.3) so a client manager's pending paper W-4 request can carry its scan before Cornerstone applies it |
| `replaces_upload_id` | W4-2c | bigint, null; self-referential composite FK `(replaces_upload_id, company_id)` to `employee_signed_form_uploads (id, company_id)`, for uploading a clearer scan without altering or deleting the earlier one |
| `uploaded_by_id` | W4-2c | bigint, not null; FK to `users` `on_delete: :restrict` |
| `received_on` | W4-2c | date, not null; Guam date the employer received the paper form |
| `form_year` | W4-2c | integer, null; form edition year when `form_kind = 'w4'` |
| `original_filename` | W4-2c | string, not null; sanitized on download (no path separators, control or bidi characters) |
| `content_type` | W4-2c | string, not null; check `IN ('application/pdf', 'image/png', 'image/jpeg', 'image/webp')` |
| `byte_size` | W4-2c | bigint, not null; check `byte_size > 0 AND byte_size <= 10485760` (10 MB max, checked on actual read bytes) |
| `sha256` | W4-2c | string, not null; 64-character lowercase hex digest computed on upload and verified on every download |
| `storage_key` | W4-2c | string, unique, not null; private R2 key (`signed_forms/company_<id>/<form_kind>/<YYYY>/<MM>/<uuid>.<ext>` via `StagingStoragePolicy.new_key`) |
| `scan_status` | W4-2c | string, not null, default `'not_scanned'`; check `IN ('not_scanned', 'pending', 'clean', 'infected', 'error')`. `ClientDocumentScanner::Noop` writes `'not_scanned'` (no virus scanner per org decision), keeping the scanner adapter seam intact |
| `notes` | W4-2c | text, null, max 500 chars; SSN-pattern-guarded |

- **Target check constraints:** `form_kind = 'w4'` requires `employee_i9_record_id IS NULL` and (in W4-2c) `employee_w4_election_id IS NOT NULL` (expanded in W4-3 to `num_nonnulls(employee_w4_election_id, employee_change_request_id) = 1`); `form_kind = 'i9'` requires `employee_i9_record_id IS NOT NULL` and W-4 links null; `form_kind = 'w9'` requires W-4 and I-9 links null (linked from `employee_w9_submissions` in W9-1). `replaces_upload_id IS DISTINCT FROM id`.
- **Append-only triggers:** `BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE` (same pattern as `20261130170000_create_remittance_evidence.rb` and W4-1). No delete or soft-delete path. Retained per form rules: at least 4 years after the due date or payment date of the last tax/return governed for W-4 and W-9 (26 CFR §31.6001-1(e)(2)), and the later of 3 years after hire or 1 year after termination for I-9 (8 CFR §274a.2(b)(2)(i)).
- **Private storage & download headers:** stored via `R2StorageService` in the private bucket (never ActiveStorage public URLs, never `R2StorageService#signed_url`). Downloaded only through authorized API endpoints that re-check tenant, role, ownership and switch, verify bytes against `sha256` (`EmployeePortalFrozenDocuments#stored_bytes` pattern), write an `AuditLog` entry, and return `Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff` and `Content-Disposition: attachment`.
- **File safety checks (no virus scanner):** reuses `ClientDocumentFileValidator`-equivalent checks narrowed to PDF and raster images (non-empty, ≤10 MB read bytes, allowlisted extension, `Marcel::MimeType` magic bytes matching extension, declared MIME compatibility, `%PDF-` header / valid image header, filename sanitization).
- **RLS:** enabled and forced on `company_id` in the W4-2c migration (`pg_temp.install_company_policy`), registered in `api/lib/rls_tables.rb` (`RLS_PROTECTED_TABLES`) and `docs/RLS_CALLER_INVENTORY.md` in the same PR.

### 5.10 Digital W-9 records (new in W9-1; no payroll engine columns)

W9-1 depends only on W4-2c (`employee_signed_form_uploads`), not on W4-3's `employee_change_requests` changes. It adds four tables, each with RLS and `RLS_CALLER_INVENTORY` entries in W9-1:

1. **`w9_ceremony_versions`** (global, immutable, `RLS_GLOBAL_TABLES`): version, verbatim Form W-9 (Rev. March 2024) Part II certification text and program notice, SHA-256 digest, `draft` or `approved`, and approval record. `BEFORE UPDATE OR DELETE` and `BEFORE TRUNCATE` triggers.
2. **`employee_w9_invites`** (tenant-keyed, `RLS_PROTECTED_TABLES`): `company_id`, `employee_id` (contractor), `invited_by_id`, `recipient_email`, `token_digest` (unique SHA-256; 14-day expiry), `otp_digest` (keyed HMAC for the 6-digit email verification code), `otp_expires_at`, `otp_attempts` (max 5), `status` (`pending`, `completed`, `revoked`, `expired`), `expires_at`, `completed_at`. Token lookup uses a narrow `TenantScope.as_system` read documented in `RLS_CALLER_INVENTORY`, immediately scoping into `TenantScope.for_company`.
3. **`employee_w9_submissions`** (tenant-keyed `(id, company_id)`, `RLS_PROTECTED_TABLES`, **strictly append-only**):
   - `company_id`, `employee_id`, `source` (`contractor_esigned` or `paper_upload`), `form_revision` (`'2024-03'`);
   - `signed_form_upload_id` (nullable composite FK `(signed_form_upload_id, company_id)` to `employee_signed_form_uploads (id, company_id)` from W4-2c; required when `source = 'paper_upload'`);
   - `ceremony_version_id`, `ceremony_digest`, `invite_id`, `employee_account_link_id` (for `contractor_esigned`);
   - `payload` (jsonb: Lines 1–7, Line 3a/3b, Line 4 exemptions, `tin_type` `ssn`/`ein`, `tin_last4`, `tin_fingerprint`, `tin_fingerprint_key_version` using a dedicated versioned key `W9_TIN_FINGERPRINT_KEY_V1`, `backup_withholding_certified` boolean), `payload_sha256`;
   - `typed_name`, `signer_title`, `signed_at`, `received_on`, `ip_address`, `user_agent`, `session_ref_sha256`, `auth_method`, `verified_at`;
   - `pdf_storage_key`, `pdf_sha256`, `renderer_version` (filled official Form W-9 PDF with TIN masked to the last four, for `contractor_esigned`).
   - Triggers refuse `UPDATE`, `DELETE` and `TRUNCATE`. Never stores a raw SSN or EIN.
4. **`employee_w9_review_requests`** (tenant-keyed, `RLS_PROTECTED_TABLES`):
   - `company_id`, `employee_id`, `employee_w9_submission_id` (composite FK to `employee_w9_submissions (id, company_id)`), `status` (`pending`, `applied`, `rejected`, `superseded`), `reviewed_by_id`, `reviewed_at`, `review_reason_code`, `review_notes`, `applied_at`;
   - `pending_tin_encrypted` (ActiveRecord `encrypts`, holding the contractor's submitted SSN or EIN only while `status = 'pending'`; scrubbed to `nil` in the same transaction as `apply!` after writing `employees.ssn_encrypted` or `employees.contractor_ein` + `w9_on_file = true`, or on `reject!`/`supersede!`).
   - Partial unique index on `(employee_id) WHERE status = 'pending'`: at most one pending W-9 review per contractor at a time. Applying updates `employees` (`w9_on_file`, identity, address, TIN), which automatically invalidates `Form1099InputsFingerprint` and clears `PAYEE_W9_MISSING` with zero changes to `PayrollCalculator` or `GuamTaxCalculatorV2`.

## 6. Permissions

| Action | Employee / contractor (own) | Client manager | Client viewer | Cornerstone staff | View-as session |
|---|---|---|---|---|---|
| Sign an e-W-4 (self-service) | Yes (W-2 own link), with a fresh second factor | No | No | No | No ("Only <name> can do this.") |
| Launch in-person assisted W-4 signing (W4-4b) | Employee fills in and signs on the locked device after manager sign-out | Yes (own company, after step-up + ID check attestation) | No | Yes (`:payroll_operations`, after step-up + ID check attestation) | No |
| See own W-4 history, e-signed PDFs and uploaded paper W-4 copies | Yes, while active and during the former-access window | n/a | n/a | n/a | Read only |
| See that a W-4 was submitted, its status and apply-by payroll | n/a | Yes | Yes | Yes (`:payroll_operations`) | Read only |
| See W-4 values and the masked PDF | Own only | Yes, under existing `hr.w4_summary` rules (open question §12.2) | Read only, same rules | Yes (`:payroll_operations`) | Read only |
| Enter a paper W-4 | No | Yes, reviewed or verified as today; the new receipt, exempt and NRA fields from W4-3 | No | Yes (`:payroll_operations`); the new fields from W4-2b | No |
| Upload a signed paper original (W-4, W-9 or paper I-9; W4-2c / W9-1) | No | Yes (own company's workers) | No | Yes (`:payroll_operations`) | No |
| Download an uploaded signed original (full scan, audit-logged) | Own W-4 (and own I-9 if employee copy view is added) | Yes (own company's workers), audit-logged | Metadata/status only; no raw scan download | Yes (`:payroll_operations`), audit-logged | Read only (`:payroll_operations`), audit-logged |
| Apply or mark invalid a W-4 request | No | No (W-4 is always reviewed by Cornerstone) | No | Yes (`:manage_client_configuration`, matching `authorized_review_actor!`) | No |
| Record or release an agency letter | No | No | No | Yes (`:manage_client_configuration`) | No |
| Generate the full-SSN agency copy (W-4 or W-9) | No | No | No | Yes (`:manage_client_configuration`), audit-logged | No |
| Send a Digital W-9 request (W9-1) | No | Yes (own company's contractors) | No | Yes (`:payroll_operations`) | No |
| E-sign Form W-9 (W9-1) | Yes (contractor, via verified invite link or own portal link) | No | No | No | No |
| Review & apply or mark invalid a Digital W-9 (W9-1) | No | No (contractor TIN / W-9 stays staff-reviewed) | No | Yes (`:manage_client_configuration`) | No |
| Turn `hr.w4_digital`, `hr.w4_assisted_signing` or `hr.w9_digital` on or off | No | No | No | Org admin, through Company modules, with a fresh second factor | No |

Staff can't sign or "fix" an e-signed W-4 or W-9. Nobody reviews their own W-4 or any W-4 they facilitated in assisted mode (`same_person_reviewer?` and `assisted_by_user_id != actor.id`). Client viewers see upload metadata (received date, form kind, status) without downloading raw scans that carry handwritten SSNs or TINs. Whether accountants should also decide W-4s is a Cornerstone question (§12.2).

## 7. Switches and gates

The staff/paper side, uploaded originals, self-service e-signing, assisted in-person signing, and Digital W-9 each have their own gate. Counsel approval, DRT's answer and enforced MFA gate **electronic signing** only. They don't gate staff paper entry, the exempt flag, the lapse job or uploading signed paper originals, so Cornerstone can record paper 2027 exempt renewals and upload signed scans as soon as W4-2b and W4-2c ship. **Legal never blocks building or merging**; it gates turning the e-signing switches on for real workers.

- **`hr.w4_digital`** (new `ModuleSwitch` key in W4-2a, label "Digital W-4", parent `hr.w4_summary`, default off, per client). It turns on receipt dates, the exempt and NRA fields on paper entry, and the exempt lapse job for that client (W4-2b); paper W-4 scan uploads (W4-2c); the review queue (W4-3); and the agency-letter screen (W4-5).
  - `CHECKS` (recorded at switch-on, as for other keys): `staff_script`: "Staff paper W-4 and exempt walkthrough passed for this client".
  - Hard blocker, like `CREDENTIALS_BLOCKER`: the admin turning it on has a second factor verified within 10 minutes, with no first-factor fallback (Leon's decision 5). `ModuleSwitch.turn_on!` (`module_switch.rb:129`) has no session today, so W4-2a adds a `session_claims:` keyword. `CompanyModuleSwitchesController#update` (`company_module_switches_controller.rb:39`) passes `@clerk_token_payload`, as `EmployeeAppSwitch::Update` does with `@session_claims`. For `hr.w4_digital`, `turn_on!` raises unless `MfaPolicy.recently_verified_second_factor?(session_claims)`; other keys ignore it. The demo company follows the same rule.
  - The check must be able to ask for a second factor. It stays out of `activation_blocker`, which hides the Turn on button (`CompanyModules.tsx:160`). `turn_on!` raises a dedicated `ModuleSwitch::StepUpRequired`; the controller answers `mfa_enrollment_required` when the admin has no second factor enrolled, or Clerk's `reverification-error` 403 with `level: "second_factor"` hardcoded, not `MfaPolicy.step_up_level`, which falls back to `first_factor` while `REQUIRE_MFA` is off (`mfa_policy.rb:31-33`, `recent_verification.rb:26-39`). `CompanyModules.tsx` sends the `hr.w4_digital` turn-on through `useStepUpRequest` (`useStepUpRequest.ts:47`) so the admin can verify and retry.
  - **Production prerequisite: Clerk Pro.** Production runs on Clerk's free plan, which has no second factor (`MFA_ROLLOUT_RUNBOOK.md`), so `MfaPolicy.recently_verified_second_factor?` can't pass for anyone. Turning on `hr.w4_digital` in production, even for the demo company, needs Clerk Pro, MFA runbook steps 1–3 (the `two_factor_enabled` session claim and authenticator apps) and the admin's own enrollment. It doesn't need step 6 (`REQUIRE_MFA=true` for everyone). If Clerk Pro isn't in place when W4-2a/W4-2b ship, the switch waits (Leon's decision 7: not bought yet as of Dec 2). The admin step-up is not waived.
  - `ModuleSwitch` refuses practice copies, so acceptance runs in the demo company.
- **Upload signed original gates (decision 9, W4-2c / W9-1):**
  - **Not gated on counsel, DRT or a virus scanner** — gated only by the corresponding per-client module switch (all off by default):
    - Paper W-4 scan uploads: `hr.w4_digital` (W4-2c);
    - Paper I-9 scan uploads: `hr.i9_dates` (existing `ModuleSwitch` key, W4-2c);
    - Paper W-9 scan uploads: `hr.w9_digital` (W9-1).
- **Self-service W-4 e-signing gates (W4-4 / W4-6).** Two places check them, so nothing depends on the switch order alone:
  - **The signing endpoint** (W4-4), on every request, whatever the switches say: `MfaPolicy.enabled?`; a second factor verified within 10 minutes; the employee's own active link; not view-as; an `approved` `self_service` `w4_ceremony_versions` row (draft only in the demo company); a current edition; and an SSN that matches the record.
  - **`employee_portal.features.w4_requests`** (existing, locked until milestone 5). It stays locked until W4-6. Unlocking it:
    - removes it from `LOCKED_TOGGLE_MILESTONES`;
    - adds it to `EMPLOYEE_APP_SWITCH_IDS`, `EmployeeAppSwitch::FEATURES` and `EmployeeAppSwitch::SWITCHES`;
    - adds checks to `EmployeeAppSwitch::Readiness` for this feature: `ModuleSwitch.on?(company, "hr.w4_digital")` (a catalog `requires` entry can't name a module switch); the `self_service` ceremony text `approved` (draft allowed for the demo company); DRT's answer recorded; and a **W-4 MFA check that fails, rather than shows "waived", when `REQUIRE_MFA` is off**.
    - records two checks at switch-on: `counsel_text` ("Counsel-approved W-4 signing text version (tracker item 12a)") and `drt_answer` ("DRT's answer on the federal W-4, the exempt date and agency letters is recorded").
- **In-person assisted W-4 signing gates (decision 8, W4-4b):**
  - **`hr.w4_assisted_signing`** (new `ModuleSwitch` key in W4-4b, label "Assisted in-person W-4 signing", parent `hr.w4_digital`, default off, per client). Turning it on requires the admin's fresh second factor (`MfaPolicy.recently_verified_second_factor?`), same as `hr.w4_digital`.
  - **Does not require `employee_portal_enabled` or `employee_portal.features.w4_requests`** (so kiosk-only and no-account rosters can use it once approved).
  - **Counsel gate (not for real employees until counsel approves):** turning `hr.w4_assisted_signing` on for any real client requires recorded checks for `counsel_assisted_text` ("Counsel-approved assisted in-person W-4 signing ceremony and ID-check process (tracker item 12b)") and `drt_answer`. On every assisted signing request, the endpoint independently enforces an `approved` `assisted_in_person` `w4_ceremony_versions` row (draft allowed in the demo company only), a valid unconsumed `employee_w4_assisted_sessions` token, SSN fingerprint match, and active `hr.w4_assisted_signing`.
- **Digital W-9 gates (decision 10, W9-1):**
  - **`hr.w9_digital`** (new `ModuleSwitch` key in W9-1, label "Digital W-9", default off, per client, admin fresh second factor to turn on).
  - Paper W-9 uploads (`employee_signed_form_uploads`, `form_kind = w9`) work as soon as `hr.w9_digital` is on — no counsel or DRT gate.
  - Contractor W-9 e-signing (`contractor_esigned`) is gated at the signing endpoint and invite endpoint on an `approved` `w9_ceremony_versions` row (tracker item 12c; draft allowed in the demo company only) and recorded DRT confirmation for Guam 1099-NEC W-9s.
- **Digital I-9 gates (decision 11):** deferred to the separate Digital I-9 project with its own per-client switch and 8 CFR §274a.2(e)–(i) counsel/compliance gates.
- **Staff-side go-live** (`hr.w4_digital` for a real client): the W4-1 engine release verified in production, the W4-2b/W4-2c staff walkthrough passed in the demo company, Clerk Pro with MFA runbook steps 1–3 and the admin enrolled, and the admin's fresh second factor. No counsel or DRT gate.
- **Employee self-service e-signing go-live gates** (added to the M4 go-live runbook as a W-4 section):
  - G3 MFA on;
  - G1 counsel items for the employee app, plus tracker item 12a approved;
  - the M4 employee wave accepted for that client;
  - DRT answer recorded;
  - the W4-1 engine release verified in production;
  - Cornerstone's review owner named.
- **Order per client:** staff side first (paper receipt dates, exempt flag, lapse job, uploaded signed originals, then the queue), then Digital W-9 / assisted signing / employee self-service e-signing as each feature's gates pass, without waiting for W-2 filing (Leon's decision 5 and Dec 2 timing rule).

## 8. Notifications

All go through `PortalNotifications`. Email bodies never contain W-4 or W-9 values, the SSN/TIN or amounts; they say what happened and link into the app.

| Event | Employee / contractor | Client manager (per-client recipients) | Cornerstone |
|---|---|---|---|
| W-4 signed (self-service or assisted in person) | In-app confirmation (self-service) plus email "We received your W-4 on <date>" (when an email is on file) | "<name> signed a new W-4. Cornerstone is reviewing it." | Queue item; daily digest |
| Apply-by payroll is the next run and review is still open | | | Queue badge turns red. Email to the client's assigned staff. |
| W-4 applied | "Your new W-4 applies starting with the <date> payroll." (when email/app on file) | Status line | |
| W-4 marked invalid | Reason in plain words plus next step | Status only | |
| Exempt renewal reminder | First business day of January, and again one week before the deadline | List on the first business day of January | Same list |
| Exempt lapsed | "Withholding started on <date> because no new W-4 arrived." | Status line | Queue note |
| Agency letter recorded | No automatic message; the copy task covers it (§3.6) | Task, if they own it | Task, if Cornerstone owns it |
| Missing W-4 at the first payroll (new hire) | Home card | HR task | Run notice |
| Digital W-9 requested / signed / applied / invalid (W9-1) | Email with one-time W-9 link or verification code; receipt confirmation; applied or invalid notice (no TIN or values) | Status line ("W-9 requested / received / on file") | W-9 review queue item; backup-withholding flag if Part II item 2 crossed out |

## 9. Edge cases

- **Multiple jobs.**
  - The form offers all three Step 2 options. The IRS estimator link opens in a new tab, and its result goes into 4(c). (Not offered to nonresident aliens; L7.)
  - The Multiple Jobs Worksheet and the Deductions Worksheet are shown with their IRS text and do the arithmetic. The employee can override any line, and only the resulting entries are saved.
  - Two jobs at two different Cornerstone clients are two employers with two W-4s. Nothing is ever copied between companies.
- **Nonresident aliens (Leon's decision 5: accept, apply manually).** The engine has no Pub 15-T nonresident-alien wage adjustment, and this plan doesn't add one. The manual procedure:
  1. The employee signs (or hands in) a W-4 with NRA = yes. The form follows Notice 1392 (L7).
  2. Cornerstone reviews and applies it as signed (`nonresident_alien = true`). The employee sees "Cornerstone figures your withholding by hand."
  3. For each payroll, Cornerstone figures income tax withholding with the Pub 15-T nonresident-alien procedure for that year (add the amount from the nonresident-alien table for the pay frequency to wages, standing in for the standard deduction nonresident aliens can't claim, then apply Worksheet 1A with the W-4 entries) on its own worksheet, and enters the result as the item's `withholding_tax_override` with the note "NRA, Pub 15-T <year>".
  4. Calculation runs for the whole period. Only the NRA item is held: approval is blocked for that item until the override is entered (§4.4.3). Social Security and Medicare are calculated as usual unless Cornerstone records an exemption on paper.
  5. The added table amount is for figuring withholding only; it doesn't change Box 1 wages.
  6. A treaty exemption on Form 8233 stays on paper and outside this flow.
  If clients turn out to have several NRA employees, the wage adjustment becomes its own protected engine PR.
  Guam has many H-2B workers and citizens of the Freely Associated States. Whether they're nonresident aliens for Guam income tax is a counsel question (§12.1), not one for the app to guess.
- **Exempt and item overrides.** For an exempt election the engine's income tax is zero and Step 4(c) is zero. A `withholding_tax_override`, `withholding_tax_adjustment` or `additional_withholding_override` on an exempt employee's item blocks calculation of that item: "<name> claimed exempt. To withhold income tax they need a new W-4." `fit_taxable_wages` is computed as usual, so Box 1 wages don't change.
- **Invalid forms.** §3.5. The UI prevents the invalid combinations the regulation lists, such as exempt with other entries. Staff reason codes cover the rest.
- **Missing SSN, or SSN not valid for employment.** Signing is blocked with "Your SSN isn't on file. Give your manager a paper W-4." The Step 1 caution about SSNs valid for employment appears word for word.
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
- **Demo company and practice copies.** The demo company can use the draft ceremony text and synthetic people. Practice copies can't turn on module switches at all. Neither sends real email.

### 9.1 Phones, names and multiple employers

- **Layout.** The flow must work at 390 px with a screen reader: one step per page, the official text in normal reading order, never inside tooltips. The 15-line Deductions Worksheet stacks one line per row with the amount field under its label, so nothing scrolls sideways.
- **Second factor on a phone.** The reviewed draft is saved on the server, keyed to the employee link, before the second-factor step. If iOS reloads the tab or the employee switches apps to get a code, they come back to the Confirm screen with their entries intact. Drafts expire 24 hours after the last save and are never treated as received (§5.6).
- **Typed name matching.** Compare after Unicode NFC normalization, ignoring case, repeated spaces and periods. A middle name may be typed in full, as an initial or left out. Suffixes (Jr., Sr., II, III) may be left out. Hyphens and spaces in a surname are interchangeable. Accented letters and the glottal-stop apostrophe may be typed as on record or without the mark (Ñ or N, Å or A, the apostrophe or nothing). The screen shows "Name on record: …" above the field. Anything else is refused with "Type your name as it appears on record, or ask your manager to correct the record."
- **Multiple employers.** The employer name appears in the header of every step and on the Sign screen. The signature binds to the active `employee_account_link_id`; switching employer mid-flow discards the draft.
- **Pending address correction.** Doesn't block signing. The W-4 carries the address the employee typed.

## 10. Test plan

**Model and database**
- Check constraints: exempt with other entries, exempt with a filing status other than the placeholder, NRA with exempt or a status other than single or married separate, receipt date before signed date, missing receipt date on new sources, one lapse row per employee per year.
- Append-only and truncate triggers on signatures, elections, withholding letters, signed form uploads (`employee_signed_form_uploads`), W-9 submissions (`employee_w9_submissions`) and ceremony version tables (`w4_ceremony_versions`, `w9_ceremony_versions`).
- RLS isolation for each new table (`employee_signed_form_uploads`, `employee_w4_signatures`, `w4_ceremony_versions`, `employee_w4_drafts`, `employee_w4_assisted_sessions`, `employee_withholding_letters`, `w9_ceremony_versions`, `employee_w9_invites`, `employee_w9_submissions`, `employee_w9_review_requests`) across tenants under `raise`, and each one listed in `api/lib/rls_tables.rb` and `docs/RLS_CALLER_INVENTORY.md`.
- Each slice's migrations run on a database that has only the earlier slices: W4-1 has no FK to a later table; W4-2c links only to tables already on `main` (`employee_w4_elections`, `employee_i9_records`); W4-3 adds the `employee_change_request_id` composite FK to `employee_signed_form_uploads` alongside the target unique index; W4-4b adds `assisted_session_id` alongside `employee_w4_assisted_sessions`; W9-1 links only to W4-2c's `employee_signed_form_uploads` (§5.1, §5.2, §5.3, §5.9, §5.10).
- `ELECTION_ONLY_ATTRIBUTES` never reach `sync_employee_cache!`, and changing exempt alone appends a row.
- `EmployeeW4ElectionChangeService` keeps `withholding_exempt`, `exempt_tax_year`, `nonresident_alien`, `received_on` and `receipt_method` from its input instead of dropping them.
- `agency_lock_in`, `agency_release` and `system_exempt_lapse` rows save with nil `w4_signed_on` and `w4_source_reference` even when the prior election had both, and `effective_before_signature?` ignores them; `paper` and `employee_esigned` rows dated before signing are refused.
- Drafts: no raw SSN in `entries`; an expired draft isn't loaded; signing deletes the draft; switching employer discards it.

**Engine (golden, protected)**
- Exempt gives zero Guam income tax withholding, while Social Security, Medicare and Additional Medicare are unchanged, and `fit_taxable_wages` (Box 1) is unchanged.
- Each item override on an exempt employee blocks that item.
- NRA items without an override block approval of that item only; the rest of the run calculates and approves.
- The 30 Worksheet 1A golden vectors (`spec/fixtures/worksheet_1a/projected_2027_golden.json`) and the existing 2026 withholding specs pass unchanged.
- Existing paycheck input fingerprints, `calculation_context_snapshot`, `tax_rule_snapshot["w4"]` and corrective-paycheck review digests stay byte-identical when both new booleans are false.
- Snapshot replay of an exempt run.

**Timing**
- Arrears isolation: P1 (Dec 1–14, paid Dec 19) keeps the old W-4 when P2 (Dec 15–28, paid Jan 2) is the target.
- New hire who signs after the hire date: the row saves with `effective_on = w4_signed_on`, and the first payroll paid on or after that date uses it.
- New hire whose first W-4 is reviewed after a payroll paid after signing was committed: `effective_on` is the day after that pay date, the committed run keeps default withholding, and the save doesn't fail. With that run approved instead, the reviewer is offered the unapprove path.
- New hire's first W-4 is due at once: approval of the next run is blocked until it's reviewed.
- Same pay date: a regular run and an off-cycle run both paid Dec 19 move together. With both draft, both use the new W-4. With one calculated, it shows "Recalculation needed" and the other uses the new W-4. With one approved or committed, Dec 19 isn't offered and the target is the next pay date.
- Predicted runs: with no saved run between signing and the target, a predicted scheduled pay date before the target still sets L, so the election doesn't reach back to it.
- Exempt renewal signed Jan 10, 2027 on the 2027 edition: `effective_on` follows normal timing (never Jan 1), the 2026 exempt election governs until then, and no run is withheld as Single in between. Signed in December on the 2027 final edition: `effective_on = Jan 1`.
- Exempt renewal received before the deadline but still pending: the lapse job skips it, approval of a run paid after the deadline is blocked until review, and marking it invalid lets the next lapse run append the row.
- An off-cycle bonus run paid on or after `due_on` is blocked while the W-4 is pending.
- The hard stop refuses an `effective_on` after `due_on`.
- Apply-by payroll for weekly, biweekly, semimonthly and monthly schedules, with month ends and Feb 28/29; the fallback for monthly, unanchored and manual schedules.
- Receipt on a pay date and on a period end date.
- Next-year edition in December, exempt and not: `effective_on` is Jan 1, or the day after the latest closed pay date when a January run is already approved.
- A paper form signed Jan 1 and received Feb 1: no payroll paid before Feb 1 is offered or uses it.
- Exempt lapse when a non-exempt replacement takes effect after the deadline: the lapse row is appended, governs the runs between the deadline and the replacement, and the replacement governs from its own date.

**Approval regressions** (M5 B6): a W-4 received while the run is
- draft: the default picks the run, and the calculation uses the new W-4;
- calculated: approval is blocked until recalculation, then passes;
- approved: not offered; after an authorized unapprove, recalculation and reapproval, it uses the new W-4;
- committed: never changed.

Also: the overdue-review block on the apply-by run; the stale check for a non-gated, non-intake-exception employee in an approval-first company; contractors skipped; `election_id` key present and nil blocks once an election exists, while a missing key skips; verified correction paychecks skipped. **Deploy regression:** a run calculated before W4-1 (items without a paycheck input fingerprint) approves unchanged after deploy unless an employee's governing election changed; `PayrollReadinessPolicy.stale_calculation_employees_for` returns the same rows before and after W4-1.

**Change requests**
- A pending address request and a W-4 coexist.
- A second W-4 supersedes the first.
- Marking the second invalid reinstates the first to pending with its own `received_on` and `due_on`; if that `due_on` has passed, approval of a run paid on or after it is blocked. A form already marked invalid isn't reinstated.
- Two concurrent signatures: one supersedes the other, no unique-index error reaches the user.
- Sign versus apply race: the loser gets a clear error, and nothing is applied twice.
- A W-4 request skips address validation and address notifications.
- A pending W-4 doesn't make the address screen show `other_request_pending`, doesn't make `AddressRequestsController#create` return 409, and doesn't block `ClientEmployeeUpdateService`.
- A direct address edit supersedes the pending address request even when a pending W-4 exists (`supersede_pending_address!`).
- A collision on the non-W-4 pending index still hits both rescues by the name `idx_employee_change_requests_one_pending`.
- The employee who signed, and a client manager who entered a paper W-4 request, can't review it; `can_review` is false for them.
- `reject!` on a `w4` request takes the Company lock. Signing, `apply!` and `reject!` lock Company → Employee → request, and a concurrent contact edit plus W-4 apply finish without a deadlock.
- An election appended between signing and review asks the reviewer to confirm rather than crashing.
- An accountant can see the queue but can't apply.

**Signing API**
- MFA off is refused.
- First-factor-only step-up is refused.
- Step-up older than 10 minutes is refused.
- View-as, client and staff sessions are refused.
- A former employee is refused.
- A tampered payload hash is refused.
- An unvisited step is refused.
- A draft ceremony text on a real company is refused.
- A name mismatch is refused; the §9.1 name variants are accepted.
- An SSN that doesn't match the record is refused.
- With `hr.w4_digital` on but the ceremony text still a draft, a real company's signing endpoint refuses, while staff paper entry, the exempt flag and the lapse job all work.
- An employee with links at two companies signs only for the active link, and neither company sees the other's W-4.

**Switches**
- Turning on `hr.w4_digital` without a second factor verified in the last 10 minutes, or with only a first factor, is refused; other module keys turn on as before without `session_claims`.
- `hr.w4_digital` turns on with no approved ceremony text and no DRT answer; `employee_portal.features.w4_requests` readiness fails until both are recorded and MFA is enforced.

**Lock-in**
- Pre-sign block of a decrease and of an ambiguous comparison; an increase signs.
- An existing W-4 that withholds more is kept when the letter is recorded: a letter row saves with `outcome = current_w4_kept` and no election is appended.
- "Locked by tax agency" follows the latest letter, including a correction row and a release.
- Initial lock-in begins on the letter's date; a modification on its date; a release falls to Single with no adjustments when no new W-4 exists.
- A future-dated release: the day before its effective date the employee is still locked and a decreasing W-4 is blocked before signing; on the effective date the lock-in ends and the block lifts.
- Carry-over on rehire within 12 months.

**Exempt**
- The lapse job on the deadline date and the day after; idempotence; a renewal before the deadline prevents the lapse.
- The summary builder uses the edition deadline (Feb 16, 2027 for the 2026 form).

**PDF**
- The filled official form matches the template hash.
- Field positions are checked against a reference image for each edition.
- The stored copy is masked. The agency copy has the full SSN and the Employers Only block, isn't stored, and is audit-logged.
- After the SSN on record changes, the agency copy stays masked and shows the mismatch notice.
- A printed check on paper with a real printer before go-live.

**Uploaded signed originals (W4-2c)**
- Allowed formats only: PDF, PNG, JPEG and WebP pass; Office docs, ZIPs, SVGs, CSVs, executables, empty files, files over 10 MB (measured on actual read bytes) and extension/magic-byte mismatches are refused.
- Works with `ClientDocumentScanner::Noop` (`scan_status = not_scanned`), with no virus scanner required; scanner gate still blocks `infected`, `error` and `pending` if a scanner adapter is ever enabled later.
- Private R2 key prefix (`signed_forms/...`), no public URLs and `R2StorageService#signed_url` never called; downloads return `Cache-Control: private, no-store`, `X-Content-Type-Options: nosniff` and `Content-Disposition: attachment`, verify SHA-256 against the stored digest (returning an error if storage bytes differ), and write an `AuditLog` entry.
- Append-only: `UPDATE`, `DELETE` and `TRUNCATE` are refused by DB triggers; uploading a clearer scan with `replaces_upload_id` preserves the earlier upload row and bytes.
- Linking: attaches to an existing or newly created `paper` `employee_w4_elections` row without updating the election; attaches to an `employee_i9_records` row behind `hr.i9_dates`; from W4-3 attaches to a pending client-manager `w4` change request and stays linked after `apply!` without mutating either table.
- Permissions & switches: returns 404 `module_switched_off` when the form's switch (`hr.w4_digital`, `hr.i9_dates`, `hr.w9_digital`) is off; works without counsel approval or DRT answer; client viewer sees metadata/status only and gets 403 on raw download; employee downloads only their own W-4 copy (W4-4+); view-as blocks upload.

**In-person assisted W-4 signing (W4-4b)**
- Launch requires active `hr.w4_assisted_signing`, facilitator step-up verification, controlled `assisted_id_type` and explicit attestation; refused for client viewers and view-as sessions; works for employees with no `EmployeeAccountLink`, no email and `employee_portal_enabled = false`.
- Handoff isolation: single-use opaque token stored only as `token_digest` in `employee_w4_assisted_sessions`; starting a second session for the same employee expires the earlier one; token fails after sign (single-use), cancel, 15-minute idle timeout or 30-minute hard expiry; every response sets `Cache-Control: no-store`.
- Signing rules: SSN fingerprint match, legal name match (§9.1), `visited_steps`, payload SHA-256, verbatim jurat, lock-in decrease block and approved `assisted_in_person` ceremony text (real companies refused while draft; demo allowed) are all enforced identically to self-service.
- Evidence & self-review: signature saves `signing_mode = assisted_in_person`, `auth_level = assisted_in_person_id_check`, facilitator identity/role, `assisted_id_type`, `assisted_id_attested_at`, `assisted_session_id` and timestamps with null `second_factor_verified_at`; check constraint rejects mixed self-service/assisted columns; `assisted_by_user_id` is blocked from reviewing or applying the resulting request (`can_review = false`).
- Election writes `source = employee_esigned` and `receipt_method = assisted_esign`.

**Digital W-9 (W9-1)**
- Switch & gates: returns 404 when `hr.w9_digital` is off; paper W-9 upload works without counsel/DRT gate; e-signing refuses real companies while `w9_ceremony_versions` is draft or DRT answer is unrecorded (demo allowed).
- Contractor verification: one-time invite token expires after 14 days, is single-use, and requires a valid 6-digit email verification code (10-minute expiry, 5-attempt lockout); authenticated portal link uses `RecentVerification`.
- Form W-9 (Rev. March 2024): Lines 1–7, Line 3a/3b, Line 4 exemptions, Part I SSN/EIN validation, verbatim Part II perjury text, explicit item 2 cross-out for backup withholding (flagged in review queue), and non-U.S. person (item 3) block directing to paper Form W-8BEN/W-8BEN-E.
- Evidence & TIN handling: `employee_w9_submissions` is append-only (triggers refuse `UPDATE`/`DELETE`/`TRUNCATE`) and never stores a raw TIN; stored PDF masks the TIN; staff-only full-TIN agency copy checks the keyed fingerprint (`W9_TIN_FINGERPRINT_KEY_V1`) and audits access; `employee_w9_review_requests.pending_tin_encrypted` is scrubbed to nil on `apply!`, `reject!` and `supersede!`.
- 1099-NEC handoff & engine isolation: applying updates `employees` (`w9_on_file = true`, identity, address, encrypted SSN/EIN), invalidates `Form1099InputsFingerprint` / `Form1099FilingReadiness` and clears `PAYEE_W9_MISSING`; paper W-9 upload links `employee_w9_submissions.signed_form_upload_id` to `employee_signed_form_uploads`; W-2 payroll calculation specs and fingerprints are completely untouched.

**Browser (Chromium, 390 px and 1280 px, synthetic data, local build)**
- Employee new-hire flow, update and exempt.
- The draft survives a reload during the second-factor step.
- The Deductions Worksheet at 390 px without sideways scrolling.
- Staff queue: apply and mark invalid.
- Staff paper entry with receipt date, exempt and NRA (W4-2b); uploading a signed paper W-4 scan and downloading it as staff, client manager and the employee (W4-2c / W4-4); client manager paper entry with scan routed to the queue (W4-3). In W4-2b the new paper fields don't appear for a client manager.
- Assisted in-person W-4 handoff (W4-4b): manager Clerk session is signed out and caches cleared before Step 1 renders; manager routes return 401/signed-out if opened during or after handoff; no token in `localStorage`/`sessionStorage`; `autocomplete="off"` on all fields; receipt screen hides SSN/amounts and auto-signs-out cleanly.
- Digital W-9 flow (W9-1): contractor invite + verification code, Rev. March 2024 fields including Line 3b and item 2 cross-out, review/apply updating 1099-NEC readiness, and paper W-9 upload.
- Client viewer read-only (and denied raw scan download).
- View-as refusal.
- Keyboard-only and screen-reader passes on the signing steps.

**Acceptance** (`application-qa`, in the demo company): Cornerstone runs the staff script (including paper original upload and W-9 review), and Leon or an operator runs the employee self-service, assisted-in-person and contractor W-9 journeys with synthetic workers. The results are recorded in the go-live record before each switch goes on for a real client.

## 11. PR slicing and schedule

Each PR is behind switches that are off by default. Each needs its own CI and review, and ships as soon as it is tested and reviewed inside the open deploy windows — per Leon's decision 5 and Dec 2 direction: *"I don't want to wait, I want to do it when we're ready to do it."* Protected payroll paths need the `freeze-exception` label rules from round 5.

**Change control (Dec 1, 2026):** freezes Dec 24–Jan 1 and Jan 12–16; only filing-blocking fixes after Jan 23. Open windows: now–Dec 23, Jan 5–9, Jan 18–23. Database enforcement (RLS) went live on Dec 1 with the release train, ahead of the planned Dec 9–11 window, so new tables and columns no longer wait for it. Each new table ships with its RLS policy, `api/lib/rls_tables.rb` entry and `docs/RLS_CALLER_INVENTORY.md` entries in the same PR.

The slices run with no dependency cycles, and each one ships on its own with switches off. W4-1 has no switch and no UI. W4-2 was split into W4-2a (switch, on `feat/w4-2a-digital-w4-switch`), W4-2b (staff paper entry, exempt and lapse, in progress on `feat/w4-2b-paper-exempt-lapse`), and W4-2c (upload signed original, right after W4-2b). No migration references a table from a later slice: every composite FK lands in the slice that creates its target (or later, once both tables exist). Counsel approval, DRT's answer and enforced MFA gate only the e-signing pieces (W4-4, W4-4b, W4-6 and W9-1 e-signing), never W4-2a/b/c or paper uploads (§7).

| PR | Depends on | Contents | Target window | Acceptance |
|---|---|---|---|---|
| **W4-1 Election and engine foundations** (protected; `feat/w4-1-election-engine`) | `main` | Election columns `received_on`, `receipt_method`, `withholding_exempt`, `exempt_tax_year`, `nonresident_alien`; the new `source` values; constraints and trigger (§5.1). No link columns. `ELECTION_ONLY_ATTRIBUTES` split; the change service accepts the election-only and evidence values; `complete_values` clears the signed date for non-signature sources. Exempt support in `GuamTaxCalculatorV2` and the Worksheet 1A paths, with the override rules. Snapshot and fingerprint fields only when true, in `capture` too. The narrow `EmployeeDocumentReadiness` stale check (§4.4.1); `fingerprint_scoped?` unchanged. NRA item hold (§4.4.3). `W4Timing` service (due date, apply-by payroll, target pay dates, schedule fallback). `W4FormEdition` registry with the 2026 edition. No switch, no UI. | Now–Dec 23 | §10 engine and timing tests pass. Existing fingerprints and digests are byte-identical. Existing W-4 edits behave the same. A run calculated before deploy approves unless its W-4 changed. |
| **W4-2a Digital W-4 switch** (`feat/w4-2a-digital-w4-switch`) | `main` | `hr.w4_digital` switch with its staff check and the admin second-factor blocker (`session_claims:` plumbing in `turn_on!`, `CompanyModules.tsx` step-up wiring). | Now–Dec 23 | Switch turns on only with admin fresh second factor; other module keys unchanged. |
| **W4-2b Staff paper entry, exempt and lapse** (`feat/w4-2b-paper-exempt-lapse`, in progress) | W4-1, W4-2a | Staff-only paper fields when `hr.w4_digital` is on: receipt date, form year, exempt, NRA, where the original is kept; source `paper`. Client managers' W-4 entry is unchanged. `EmployeeW4SummaryBuilder`: real exempt flag, `SOURCE_LABELS`, `APPROVAL_STATUS_LABELS`, `client_owner_label` for the new sources, deadlines from `W4FormEdition`. Exempt lapse job and the renewal lists. No counsel or DRT dependency. | Now–Dec 23 | A staff paper exempt entry produces a zero-income-tax paycheck in the demo company. Lapse job tests pass. With the switch off, nothing changes. |
| **W4-2c Upload signed original** (new; right after W4-2b) | W4-2b | `employee_signed_form_uploads` table with RLS, `RLS_CALLER_INVENTORY` entries, and `BEFORE UPDATE OR DELETE` / `BEFORE TRUNCATE` triggers (§5.9). Composite FKs only to tables already on `main` (`employee_w4_elections`, `employee_i9_records`, self `replaces_upload_id`). Private R2 storage (`signed_forms/...`), PDF/PNG/JPEG/WebP ≤10 MB validation using existing `ClientDocumentFileValidator`-equivalent checks and `ClientDocumentScanner::Noop` (no virus scanner), `Cache-Control: private, no-store`, SHA-256 download check, audit logging. Paper W-4 scan upload UI behind `hr.w4_digital` and paper I-9 scan upload UI behind `hr.i9_dates`. No counsel or DRT gate. | Now–Dec 23 (or Jan 5–9) | §10 upload tests pass (magic bytes, size cap, append-only, RLS, role access, SHA-256 check). Paper W-4 and paper I-9 scans upload and download cleanly in the demo company with switches on, and return 404 with switches off. |
| **W4-3 Review pipeline and evidence** | W4-2c | `employee_w4_signatures` and `w4_ceremony_versions` tables with RLS, `RLS_CALLER_INVENTORY` entries and triggers. `(id, company_id)` unique index on `employee_change_requests`, then the election link columns and their composite FKs, plus the optional `employee_change_request_id` composite FK on `employee_signed_form_uploads` so client-manager paper W-4 requests carry scans before apply. Change-request `w4` kind, split pending index (existing name kept for the non-W-4 index), the four caller filters, the coupling fixes and the lock order (§5.3). Official PDF renderer (masked copy and agency copy). Staff review queue and screen. Overdue-review approval block (§4.4.2). Client-manager paper W-4s go through the queue (approval-first) or the verification item (client-managed). | Jan 5–9 | Staff apply and invalid journeys pass at 390 px and 1280 px. Approval blocks on overdue review. Address requests behave as before with a W-4 pending. API returns 404 `module_switched_off` with the switch off. |
| **W4-4 Employee app form and signing** | W4-3 | `employee_w4_drafts` table with RLS and `RLS_CALLER_INVENTORY` (§5.6). Withholding screen under Tax forms (showing both e-signed W-4 PDFs and the employee's own uploaded paper W-4 scans from W4-2c), the step flow with verbatim IRS text and worksheets, Step 1 entry with the SSN fingerprint check, review, second-factor confirmation, saved draft, signing ceremony, confirmation, history and PDF copy. Signing endpoint with every server check, including enforced MFA and approved ceremony text (§7). | Jan 5–9 | All signing API refusals pass. Employee downloads own uploaded W-4 scan. Browser flow for new hire, update and exempt at 390 px. Screen-reader pass. Still unreachable for real companies (toggle locked). |
| **W4-4b In-person assisted W-4 signing** (new; own slice after W4-4) | W4-4 | `hr.w4_assisted_signing` switch (parent `hr.w4_digital`, off by default, admin second factor, counsel-gated for real clients). `employee_w4_assisted_sessions` table with RLS and `RLS_CALLER_INVENTORY` (§5.8). Additive assisted-evidence columns on `employee_w4_signatures` (§5.2), `ceremony_kind` on `w4_ceremony_versions` (§2.1), `assisted_esign` added to `employee_w4_elections.receipt_method` (§5.1). Manager step-up + ID-type attestation UI, device lock + Clerk sign-out + cache wipe handoff, locked full-screen employee W-4 flow reusing W4-4 step components, auto sign-out and no-cache teardown, and facilitator self-review block (§3.8). | Jan 18–23 (or as soon as W4-4 lands in an open window) | §10 assisted-signing API and browser tests pass at 390 px and 1280 px. Works for employees with no app account or email. Manager session signed out before Step 1; zero cached state after sign/cancel/timeout. Real companies refused while counsel text is draft. |
| **W4-5 Lock-in, notifications and tasks** | W4-4 | `employee_withholding_letters` table with RLS, `RLS_CALLER_INVENTORY` and triggers (§5.7), then the election's `employee_withholding_letter_id` FK. Letter record, modification and release, the comparison grid and the pre-sign decrease block. All §8 notifications. HR tasks: Complete your W-4 (new hire and rehire), Give the employee a copy of the letter. | Jan 18–23 | Lock-in tests pass. Notification copy reviewed (no values in email). Task owners are correct for client and Cornerstone. |
| **W4-6 Unlock and go-live** | W4-5 | Unlock `employee_portal.features.w4_requests` with the `EmployeeAppSwitch` wiring: `hr.w4_digital` on, approved self-service ceremony text, DRT answer, and the W-4 MFA check that can't be waived. Runbook section (gates for self-service and assisted signing, order, rollback: turn off; signed forms and elections stay). Counsel tracker items 12a/12b. Acceptance script. | Jan 18–23 | Gates recorded. Demo-company acceptance passed. Leon gives the go. |
| **W9-1 Digital W-9** (new; independent small slice) | W4-2c | `hr.w9_digital` switch (off by default, admin second factor). `w9_ceremony_versions`, `employee_w9_invites`, `employee_w9_submissions` (append-only, linking to W4-2c's `employee_signed_form_uploads`) and `employee_w9_review_requests` with RLS, triggers and `RLS_CALLER_INVENTORY` (§5.10). Paper W-9 upload UI (no counsel gate). Contractor Form W-9 (Rev. March 2024) e-sign flow, masked PDF overlay, full-TIN agency copy, Cornerstone review/apply updating contractor `employees` fields + `w9_on_file` and invalidating `Form1099InputsFingerprint`. Zero payroll engine changes. Counsel tracker item 12c. | Any open window after W4-2c (Jan 5–9 or Jan 18–23) | §10 W-9 tests pass. Applied W-9 clears `PAYEE_W9_MISSING` and marks stale 1099 sign-off. Paper W-9 upload works behind `hr.w9_digital`. E-signing refuses real companies while counsel text is draft. |
| **Future project: Digital Form I-9** (separate plan; not in these slices) | Separate project | Dedicated design plan and PR series covering Section 1 (self-service and assisted mode) + Supplement A (Preparer/Translator), Section 2 within 3 business days, 8 CFR §274a.2(e)–(i) electronic retention/audit/signature standards, 3-year-hire / 1-year-termination retention, and remote Section 2 procedures once decided (§3.11). | Post-W4/W9 (separate schedule) | Separate plan, counsel review and acceptance. |

**Why W4-4b is its own slice rather than folded into W4-4 or W4-6:** W4-4 already carries the entire employee-app W-4 form, worksheets, draft persistence and MFA-enforced signing endpoint; W4-6 is a small unlock/go-live slice. Putting assisted mode in **W4-4b** keeps W4-4 reviewable, reuses W4-4's step components directly, isolates the sensitive device-handoff/Clerk-sign-out security boundary for focused review, and lets self-service W-4 and assisted W-4 pass counsel gates independently.

**What this means for the Feb 16, 2027 exempt renewals.** If W4-1, W4-2a, W4-2b and W4-2c land by Dec 23, staff record 2027 renewals on paper with the real exempt flag, upload scans of the signed paper forms, and the lapse job runs on Feb 17. That path waits on nobody outside Shimizu and Cornerstone: not counsel, not DRT. If the remaining W-4 slices land by Jan 23, and counsel approval, DRT's answer and MFA are in place, the employee app (and/or assisted mode, if counsel approves 12b) can be switched on for a client before the deadline and its employees can renew digitally. Otherwise that client's renewals stay on paper; nothing else waits on them. Switches are configuration, not deploys, but switch-ons for real clients still follow the open windows.

If a slice misses its window, it moves to the next open window; nothing merges into a freeze without a `freeze-exception`.

## 12. Open questions

### 12.1 For counsel (through Cornerstone)

1. Does the signing ceremony in §2.1, with second-factor verification, a typed name and the button, meet §31.3402(f)(5)-1(c)(2)(iv) and the Guam UETA (18 GCA Ch. 91)? Please approve the program notice wording.
2. Do E-SIGN §7001(c) consumer-consent rules, or Guam UETA equivalents, apply to an employee giving a W-4, or to the electronic copy we give back? We think not (§2, L19).
3. Is it acceptable to show the SSN as the last four in the employee's copy and the stored copy, with the full SSN only on the agency copy, given the "exactly the same information" rule? And is the plan's Step 1(a)–(b) handling (employee types the SSN; it's checked and discarded) enough under Pub 15-T?
4. Do the federal rules (30-day effect, exempt renewal, lock-in, electronic system) apply to Guam territorial withholding unchanged through 48 U.S.C. §1421i?
5. When an exemption lapses, is it right to use Single with no adjustments even if an earlier non-exempt W-4 is on file?
6. Nonresident-alien status for H-2B workers and FAS citizens working in Guam: what should Cornerstone assume, and is any Guam-specific guidance available?
7. Retention: the plan keeps W-4s for at least 4 years after the due date of the last tax they governed, or its payment date if later (reg §31.6001-1(e)(2)). Is a longer period needed, and should former employees keep app access beyond the current window?
8. Should client managers see W-4 values (dependents, other income, deductions), or only the status?
9. Does this change anything in tracker item 5 (Safeguards Rule) or item 6 (§7216)?
10. A new hire's first W-4 signed after a pay period ends but before that period's pay date: is it acceptable to apply it to that paycheck (§4.3), one payroll earlier than §3402(f)(3)(A) requires?
11. **In-person assisted W-4 signing (§3.8, decision 8):** Does a manager's attested in-person photo ID check (recording only the ID type, not an image or number), combined with the employee entering their SSN (fingerprint-matched against the record), matching their legal name, reading the exact jurat and signing themselves inside a locked, manager-signed-out handoff session, meet 26 CFR §31.3402(f)(5)-1(c)(2)(i) and (iv)(B) and Guam UETA (18 GCA Ch. 91) without an employee login or second factor? Please approve the assisted-signing manager attestation, employee notice wording and acceptable ID-type list.
12. **Uploaded signed paper originals (§3.9, decision 9):** Once a legible PDF or image scan of a signed paper W-4, W-9 or Form I-9 is stored in our append-only private R2 store with SHA-256 verification and indexing (Rev. Proc. 97-22 for tax records; 8 CFR §274a.2(e) for I-9s), may the employer discard the physical paper original, or should employers keep the paper copy too?
13. **Digital W-9 for contractors (§3.10, decision 10):** Does the Form W-9 (Rev. March 2024) Part II electronic ceremony and one-time invite link plus email verification code (for contractors without an app login) meet the IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9") and Guam UETA, or should contractors also require MFA? Please approve the W-9 ceremony notice text.
14. **Future Digital I-9 project — Section 2 remote examination (§3.11, decision 11):** For remote hires in the later Digital I-9 project, what controls are required if clients use an authorized representative (physical examination, employer retains liability) versus the DHS E-Verify live-video alternative procedure (limited to E-Verify employers in good standing at the hiring site, consistent use, fraudulent-document training, retained copies)?

Track these as **tracker item 12a: Self-service e-W-4 signing text and process** (blocking real-employee self-service e-W-4), **tracker item 12b: In-person assisted e-W-4 signing** (blocking real-employee `hr.w4_assisted_signing`), and **tracker item 12c: Digital W-9 signing text and verification** (blocking real-contractor W-9 e-signing). Per the legal-review rule, building and merging don't wait for counsel; only real-worker e-signing go-live does. Uploading signed paper originals (W4-2c) is not gated on counsel.

### 12.2 For Cornerstone

1. How are exempt employees withheld today, and how many 2026 exempt claims are there? Which clients would you want on digital renewal before Feb 16 if the slices land in time?
2. Who reviews W-4s at Cornerstone, and how fast? (The plan assumes two business days.) Should accountants be able to apply W-4s, or only admins and managers as today?
3. On rehire, do you require a new W-4, or keep using the old one until a new one arrives?
4. Should client managers see W-4 details or only the status?
5. Do any clients have nonresident-alien employees? How many, and how are they withheld now? Does the manual procedure in §9 match what you do?
6. Where are paper W-4 originals kept today, at the client or at Cornerstone?
7. Have any clients received a lock-in letter? Who received it, the client or Cornerstone, and from which agency?
8. Are there employees who work off-island for a Guam client?
9. Which client should pilot this after the employee app pilot?
10. Which clients have kiosk-only or no-email workers who will need in-person assisted W-4 signing once counsel approves it?
11. For signed paper originals (W-4, W-9, I-9), will client managers or Cornerstone staff usually upload the scan?
12. Roughly how many 1099 contractors need Forms W-9 collected each year, and do most contractors have an email address for a one-time W-9 link?
13. For the later Digital I-9 project, are any clients enrolled in E-Verify in good standing (relevant to the DHS remote Section 2 alternative procedure)?

### 12.3 For Guam DRT (Cornerstone sends, with the existing DRT questions)

1. Confirm that the federal Form W-4 is the Guam withholding certificate, with no W-4GU, and that an electronic W-4 meeting 26 CFR §31.3402(f)(5)-1(c) is acceptable for Guam.
2. Confirm the exempt renewal dates for Guam: Feb 16, 2027 (2026 form) and Feb 15, 2028 (2027 form).
3. Does DRT run a lock-in program for Guam income tax withholding, and what do its letters look like? Can the IRS issue one for Guam wages?
4. Must employers send DRT any W-4 copies (for example exempt claims), apart from new-hire reporting to CSED?
5. Confirm that DRT accepts electronically signed Forms W-9 meeting the IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9") for Guam 1099-NEC filings, and accepts legible electronic reproductions (Rev. Proc. 97-22) of signed paper Forms W-4 and W-9.

## 13. Decisions (Leon, Dec 1, 2026)

1. **Default timing: APPROVED.** A new W-4 applies to the next payroll that isn't calculated yet, with the IRS 30-day rule as the hard stop (§4.3). Gusto and ADP do the same ("takes effect the next time your employer runs payroll").
2. **Review model: APPROVED.** Cornerstone reviews every electronic W-4 and can only apply it or mark it invalid, never edit it. This matches `ALWAYS_REVIEWED_GROUPS` and the IRS rule that the employee's entries are what count. It's also where a lock-in decrease on paper or an NRA form gets caught.
3. **Data model: APPROVED.** W-4 is a change-request type (`w4`). The one-pending rule splits so a W-4 never blocks or is blocked by an address request. Signature evidence goes in one new append-only `employee_w4_signatures` table (§5).
4. **SSN in evidence: APPROVED.** Store only the last four digits and a keyed fingerprint, keep a masked PDF, and generate the full-SSN copy on demand for admin staff (§5.5).
5. **Engine scope and timing: CHANGED.** Don't wait until after W-2 filing. Build exempt support and the rest as soon as ready, and ship each slice once it's tested and reviewed, inside the open deploy windows (§11). The module stays off by default per client, and turning it on needs a second factor that can't be waived. Digital exempt renewals for Feb 16, 2027 become possible if the slices land and are switched on in time. NRA forms are accepted but applied manually (§9).

**Added Dec 2, 2026:**

6. **Round 3 additions: APPROVED.** (a) A new hire's first W-4 is due on receipt and blocks the next payroll until Cornerstone reviews it (§3.1, §4.3). (b) A pending exempt renewal received by the deadline holds off the lapse, and blocks approval of runs paid after the deadline until it's decided (§4.6). (c) DRT's answer gates only employee e-signing, not staff paper entry (§7). (d) Enforced MFA gates only e-signing; turning on `hr.w4_digital` still needs the admin's fresh second factor (§7).
7. **Clerk Pro: NOT YET.** Building continues on schedule and each slice ships with its switches off. `hr.w4_digital` can't be turned on in production, even for the demo company, until Clerk Pro, MFA runbook steps 1–3 and the admin's enrollment are in place. The admin step-up is not waived. Demo-company acceptance before then runs on staging or locally.
8. **In-person assisted signing: ADDED.** A client manager or Cornerstone staff member can open Form W-4 on their own device for an employee who isn't tech-savvy or has no app account or email (for example, kiosk-only workers who clock in at a workplace kiosk). The employee completes and signs the form themselves under 26 CFR §31.3402(f)(5)-1(c) (manager may explain but never enters answers or signs). An in-person photo ID check attested by the manager replaces the employee's second factor, with full evidence recorded (assisted mode, facilitator identity, ID type checked, device/session, timestamps) and a strict device handoff (session lock, manager session signed out before Step 1 so no manager data is visible, automatic sign-out, nothing cached afterwards; §3.8, §5.2, §5.8). Built as its own slice (**W4-4b**) behind `hr.w4_assisted_signing` (off by default); gated on counsel approval before real use (§7, §12.1). Legal never blocks building or merging.
9. **Upload the signed original: ADDED.** For any of these forms — W-4, W-9 and paper I-9 — Cornerstone staff or a client manager can upload a scan or PDF of the signed paper form instead of using the digital flow, whichever is more convenient. Stored in a dedicated private, append-only R2-backed table (`employee_signed_form_uploads`, §5.9) with RLS and `RLS_CALLER_INVENTORY` entries, PDF/PNG/JPEG/WebP ≤10 MB, no public URLs, `Cache-Control: private, no-store`, SHA-256 download check, role-based access (employee can view and download their own copy; client viewer sees metadata only), and existing file safety checks with no virus scanner (matching the org decision in `docs/MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md` §1.11). Links to W4-2b's `paper` election without mutating it, follows each form's retention rules, ships in **W4-2c** right after W4-2b, and is gated only by the module switch (not counsel or DRT).
10. **Digital W-9 for contractors: ADDED.** Small independent slice (**W9-1**) for e-signed Form W-9 (Rev. March 2024) under the IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9"), plus the upload-the-original option via `employee_signed_form_uploads`. Feeds 1099-NEC preparation (`employees.w9_on_file`, identity/TIN/address, `Form1099InputsFingerprint`) with **no payroll engine effect** (§3.10, §5.10). Behind `hr.w9_digital` (off by default); e-signing is gated on counsel approval and DRT confirmation, while paper W-9 upload needs only the switch.
11. **Digital I-9: SCOPED AS SEPARATE LATER PROJECT.** Not built in these slices (only paper I-9 scan uploads ship in W4-2c behind `hr.i9_dates`). The separate project will cover Section 1 by the employee (own device or assisted mode, with Supplement A for a preparer/translator), Section 2 by the employer within 3 business days, full 8 CFR §274a.2(e)–(i) electronic I-9 standards (integrity, permanent audit trail, documentation, security, employee and employer signature attestations), and the retention rule (3 years after hire or 1 year after termination, whichever is later; 8 CFR §274a.2(b)(2)(i)). Section 2 remote examination procedures remain an open question (§3.11, §12.1, §12.2).

*Timing (Leon, Dec 2, 2026):* *"I don't want to wait, I want to do it when we're ready to do it."* Every slice ships as soon as it is tested and reviewed inside the open windows (decision 5), with its switches off by default.

## 14. Sources

- Treas. Reg. §31.3402(f)(5)-1 (electronic W-4, invalid forms, current-year form): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(5)-1
- Treas. Reg. §31.3402(f)(3)-1 (when a W-4 takes effect): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(3)-1
- IRC §3402(f)(3) (first and later certificates; payments made without regard to a payroll period): https://www.law.cornell.edu/uscode/text/26/3402
- Treas. Reg. §31.3402(f)(4)-1 (exempt period and renewal; (d) after a lock-in ends): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(4)-1
- Treas. Reg. §31.3402(f)(2)-1 (false statements; lock-in under paragraph (g)): https://www.law.cornell.edu/cfr/text/26/31.3402(f)(2)-1
- Treas. Reg. §31.6001-1(e)(2) (record retention): https://www.law.cornell.edu/cfr/text/26/31.6001-1
- IRS Pub 15 (2026), section 9 and Recordkeeping: https://www.irs.gov/publications/p15
- IRS Pub 15-T (2026): electronic submission, Electronic Substitute to Form W-4, Worksheet 1A, nonresident-alien procedure: https://www.irs.gov/publications/p15t
- Form W-4 (2026): https://www.irs.gov/pub/irs-pdf/fw4.pdf
- Form W-4 (2027 draft, do not file): https://www.irs.gov/pub/irs-dft/fw4--dft.pdf
- IRS Notice 1392, Rev. January 2020 (nonresident aliens): https://www.irs.gov/pub/irs-pdf/n1392.pdf
- IRS Withholding Compliance Q&A (lock-in letters, online W-4 systems): https://www.irs.gov/businesses/small-businesses-self-employed/withholding-compliance-questions-and-answers
- IRS additional guidance for substitute Form W-4: https://www.irs.gov/forms-pubs/additional-guidance-for-substitute-submissions-of-form-w-4
- IRS Form W-9 (Rev. March 2024): https://www.irs.gov/pub/irs-pdf/fw9.pdf
- IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9", implementing IRS Announcements 98-27 and 2001-91): https://www.irs.gov/pub/irs-pdf/iw9.pdf
- IRS Rev. Proc. 97-22 (1997-1 C.B. 652; electronic storage systems for paper tax records)
- IRC §3406 (backup withholding): https://www.law.cornell.edu/uscode/text/26/3406
- 8 CFR §274a.2 (Form I-9 verification, 3-business-day Section 2 deadline, retention, consistent copying, and (e)–(i) electronic retention, documentation, security and electronic signature standards): https://www.law.cornell.edu/cfr/text/8/274a.2
- 8 U.S.C. §1324b (unfair immigration-related employment practices / selective document copying): https://www.law.cornell.edu/uscode/text/8/1324b
- USCIS Handbook for Employers (M-274) and Remote Examination of Documents: https://www.uscis.gov/i-9-central/handbook-for-employers-m-274 · https://www.uscis.gov/i-9-central/remote-examination-of-documents
- E-SIGN Act, 15 U.S.C. §7001 and §7006: https://www.law.cornell.edu/uscode/text/15/7001 · https://www.law.cornell.edu/uscode/text/15/7006
- Organic Act mirror code, 48 U.S.C. §1421i: https://www.law.cornell.edu/uscode/text/48/1421i
- Guam Uniform Electronic Transactions Act, 18 GCA Ch. 91 (§91101 et seq.), P.L. 33-15 (signed Apr 1, 2015): https://archives.guamlegislature.gov/Public%20Laws/Public_Laws_33rd/P.L.%20No.%2033-15.pdf
- Guam DRT forms: https://www.guamtax.com/forms/ · DRT forms index: https://govguamdocs.com/revtax/index_revtax.htm
- Government of Guam new-employee packet using the federal W-4 (Dec 2025): https://hr.doa.guam.gov/wp-hr-content/uploads/2025/12/DOA-NEW-EMPLOYEE-PROCESSING-FORMS-Dec-2025-Updated.pdf
- ADP Employee Access job aid (archived): https://web.archive.org/web/20230307215057/https://support.adp.com/adp_payroll/content/hybrid/MyADP/EA_Change_FedTax_Withholding.pdf
- Gusto W-4 help (archived): https://web.archive.org/web/20240328210509/https://support.gusto.com/article/106622106100000/View-and-update-Form-W-4-withholding-elections
- Gusto state withholding forms (archived): https://web.archive.org/web/20260104234619/https://support.gusto.com/article/201398639100000/State-and-local-withholding-forms
- Rippling: no public help article found. A third-party description: https://finni.help.usepylon.com/articles/1244496605-how-to-update-your-w-4-form-when-your-employment-situation-changes

**What the vendors do, briefly.** ADP lets employers hide the edit button, links to the IRS estimator, locks SSN and date of birth, asks NRA status first, then has the employee review and e-sign, and emails both sides. Gusto applies changes at the next payroll with no admin approval and stores only the latest W-4, which is weak against the 4-year rule. It doesn't collect state forms. This plan keeps ADP's ordering, Gusto's "next payroll" timing, and adds review and full history.

**Not verified:** Guam-specific withholding rules in the GCA (DRT's online law compilation dates from 2007), and any DRT employer withholding circular. Pub 80 (the territories' employer guide) is discontinued; Pub 15 has said so since its 2024 edition, and the last Pub 80 is the 2023 one. Pub 15 tells Guam employers to "contact your local tax department," which is why §12.3 exists.

## 15. Review response (round 2)

A Gemini 4 Neon review of round 1 returned READY AFTER FIXES with 4 critical, 5 high, 6 medium and 1 low finding. Each code claim was checked on `origin/main` at `41d16a399`, and each legal claim against the primary source.

| # | Finding | Result | Where |
|---|---|---|---|
| C1 | `effective_on` from period start leaks into an earlier arrears payroll; new-hire `effective_on = hire_date` fails `effective_before_signature?` | Confirmed (`employee.rb:733-742`, `employee_w4_election.rb:59-68`). Applied: pay-date keys, `due_on` hard stop, new hire `max(hire_date, w4_signed_on)`. Used "day after the last pay date left on the old election" instead of the reviewer's `P.pay_date` option, so off-cycle runs between are handled the same way. | §4 |
| C2 | Prefilled read-only Step 1(a)–(b) needs provenance from a prior W-4 or I-9 | Confirmed in Pub 15-T (its wording is "need not require an employee to resubmit"). Applied: the employee enters Step 1(a)–(b); the SSN is checked against the record through the fingerprint and discarded. | L5a, §3.1 |
| C3 | New fields in `PROFILE_ATTRIBUTES` crash the cache sync and calculator and change fingerprints | Confirmed. Applied: `ELECTION_ONLY_ATTRIBUTES`, evidence columns kept out, booleans in fingerprints only when true. | §5.1 |
| C4 | `w4_jurat` in `DeliveryDisclosure::KINDS` breaks M4 consent | Confirmed (11 callers; `readiness.rb:320-337`). Applied: separate `w4_ceremony_versions` table. | §2.1 |
| H5 | Lock-in rules | Applied (a)–(e): pre-sign block (Q&A Q6), existing-higher kept ((g)(2)(vi)), letter dates govern, release default ((f)(4)-1(d)), grid comparison. Partly corrected: Pub 15 §9 doesn't name Letter 2800C or give 45 or 60 days. The 45-day floor is in reg (g)(2)(iv); the 60 days and Letter 2808C come from the IRS Q&A. | §3.6, L16 |
| H6 | Switch wiring | Confirmed (`module_switch.rb:64-66`, `employee_app_switch.rb:93-95`, `operating_profile_catalog.rb:674-680`, `readiness.rb:184-202`). Applied: demo-company acceptance, readiness checks, `FEATURES`, MFA check that can't be waived. | §7 |
| H7 | `EmployeeChangeRequest` coupling traps, capability mismatch, lock order | Confirmed (`employee_change_request.rb:112-114, 203-209, 211-224, 241-252, 389-400`; `staff_role_policy.rb:14, 24`). Applied, with apply/invalid on `:manage_client_configuration` to match the existing review path. | §5.3, §6 |
| H8 | Stale-check edge cases and unpredictable schedules | Confirmed (`payroll_readiness_policy.rb:210`, `employee_w4_summary_builder.rb:290`, `catalog.rb:156-164`). Applied, and the plan now credits the fingerprint check that already exists. | §1, §4.4, §4.5 |
| H9 | Legal precision | Applied: retention clock, Notice 1392, 2026 five-page form and exempt Step 1(c), off-cycle payments, next-year form timing, §1421i(c)–(e), Pub 80, Guam UETA (P.L. 33-15). Partly corrected: the "due or paid, whichever is later" wording is in reg §31.6001-1(e)(2), not Pub 15, which says only "at least 4 years"; the Deductions Worksheet has 15 lines, not 14; Notice 1392 doesn't say the standard deduction is excluded from Step 4(b) (Step 4(b) is itemized deductions, and the standard-deduction amount is the employer's Pub 15-T step); §1421i gives administration to the Governor and doesn't name DRT. | §2, §9, §14 |
| M10 | Security and privacy | Applied: dedicated versioned key, no SSN splicing, Employers Only block, triggers, RLS ownership, `no-store`. | §5.2, §5.5 |
| M11 | Engine and snapshot details, #713 citations | Applied. The "2,124 vectors" figure had no source; the golden file has 30. | §5.1, §9, §10 |
| M12 | Mobile UX | Applied (worksheet line count corrected to 15). | §9.1 |
| M13 | Decision recommendations | Superseded by Leon's Dec 1 decisions. | §13 |
| M14 | PR slicing cycle and missing tests | Confirmed (round 1's W4-1 needed W4-2's switch). Applied: six slices in a line; all listed tests added. | §10, §11 |
| L15 | Small citation fixes | Applied. | §1, §9, §14 |

**Disputed:** no finding was rejected outright. The partial corrections above are where the review cited the wrong source or detail; the fix it asked for still applied.

**Primary-source check (Dec 1, 2026):** Pub 15-T and Pub 15 (2026), Form W-4 (2026 final and July 2026 draft of 2027), Notice 1392, the IRS withholding compliance Q&A, 26 CFR §§31.3402(f)(2)-1, (f)(3)-1, (f)(4)-1, (f)(5)-1 and 31.6001-1, IRC §3402, 48 U.S.C. §1421i, and P.L. 33-15. The Guam Compiler of Laws site timed out, so the codified 18 GCA Ch. 91 text wasn't checked.

## 16. Review response (round 3)

A Gemini 4 Neon re-check of round 2 returned READY AFTER FIXES: 4 high, 1 medium and 1 low finding. It confirmed the six round-2 corrections and closed C2, C3, C4, H9, M10–M13 and L15. Each code claim below was checked on `origin/main` at `1709e37bb`.

| # | Finding | Result | Where |
|---|---|---|---|
| H1 | Forward schema dependencies: W4-1's election FKs point at tables from W4-3, and `employee_change_requests` has no `(id, company_id)` unique index for a composite FK. W4-2's switch blocker needs `w4_ceremony_versions` from W4-3, and gating staff paper entry on counsel's e-sign text would hold up the Feb 16 paper renewals | Confirmed (`schema.rb:1339-1346`; round 2 §7 and §11). Applied: link columns and the unique index moved to W4-3 and W4-5 with their targets; the ceremony, DRT and enforced-MFA gates moved to the signing endpoint (W4-4) and the employee toggle (W4-6). `hr.w4_digital` keeps the admin's fresh second factor (Leon's decision 5) | §0, §3.3, §5.1, §5.3, §7, §11 |
| H2 | Widening `fingerprint_scoped?` blocks every in-flight run and changes four other callers; `EmployeeDocumentReadiness` skips non-intake employees and doesn't skip correction paychecks | Confirmed (`payroll_readiness_policy.rb:178-183, 207-209, 232-234`; `payroll_calculation_context.rb:78`; `payroll_item.rb:116`; `pay_period_lifecycle_service.rb:375`; `pay_periods_controller.rb:469`; `employee_document_readiness.rb:71-76`). Applied the narrow `stale_withholding` change and left `fingerprint_scoped?` alone. Runs calculated before deploy are blocked only if their W-4 actually changed | §1, §4.4, §10 |
| H3 | Change-request coupling: excluding `w4` from `profile_address_origin?` drops the self-review block; lock order differs from the address writers; four callers read "the" pending request; two rescues match the index name | Confirmed (`employee_change_request.rb:78, 96-99, 159-163, 187, 216`; `employee_change_requests_controller.rb:112`; `profile.rb:11, 21, 29-31`; `address_requests_controller.rb:7-14, 51-55`; `client_employee_update_service.rb:1161, 1214-1217`). Applied: address validation skipped by condition, `w4` named in the self-review and lock checks, Company → Employee → request for every W-4 path, caller filters, existing index name kept | §5.3, §10 |
| H4 | Effective-date edges: same-pay-date runs, January renewals, new hire after a committed payroll, non-signature sources, predicted runs | Confirmed (`employee.rb:733-742`; `employee_w4_election.rb:59-62`; `employee_w4_election_change_service.rb:113-125`; `employee_w4_summary_builder.rb:270-275`). Applied (a)–(e) | §4.2, §4.3, §4.6, §5.1, §10 |
| M5 | No tables for lock-in letters or signing drafts | Applied: `employee_withholding_letters` (W4-5) and `employee_w4_drafts` (W4-4) | §5.6, §5.7, §11 |
| L6 | `turn_on!` has no session for the MFA blocker; W4-2 paper fields for client managers before review exists; change service drops new attributes; `capture` and the review digest; §1 table row | Confirmed (`module_switch.rb:129`; `company_module_switches_controller.rb:39`; `employee_w4_election_change_service.rb:8`; `payroll_calculation_context.rb:65-72, 343-352`; `issue_corrective_paycheck_service.rb:595-597`). Applied. The §1 row had its text in the wrong columns rather than an extra cell; fixed | §1, §3.4, §5.1, §6, §7, §11 |

**Disputed:** none.

**Added while applying these (not in the review):**

- A new hire's first W-4 is now due on receipt (`due_on = received_on`), so the overdue block stops the next payroll until Cornerstone reviews it. The 30-day clock applied to it before, which would let payroll run on default withholding after a first form arrived; L14 says a first form takes effect from the first payment on or after it's furnished.
- An exempt renewal received by the deadline but still pending holds off the lapse job, and becomes due for every run paid after the deadline. Without this, a timely renewal that Cornerstone hadn't reviewed yet would be lapsed to Single.
- DRT's answer moved off `hr.w4_digital` along with counsel's text. Paper entry and the lapse job use the IRS deadlines, which is what Cornerstone uses on paper today.

## 17. Round 4 notes (Gemini final check, Dec 2)

Fixed in this plan: the closed-pay-date rule in §4.3 no longer blocks every later pay date while one run is approved; a rejected late exempt renewal lapses in the same transaction, with an approval guard for expired exemptions (§4.6); the `hr.w4_digital` step-up flow and the Clerk Pro prerequisite (§7); §3.1's new-hire date now matches §4.3.

Build-time notes for the slices (not plan changes):
- **Late replacement after a committed run (W4-3):** when a committed run paid on or after `due_on` already exists, use `max(w4_signed_on, day after the latest committed pay date)` with a late-application audit note, as for new hires and lapses, instead of refusing the form.
- **Agency lock-in over default withholding (W4-5):** `validate_default_replacement!` (`employee_w4_election_change_service.rb:75-92`) requires a received, signed election; exempt the agency sources or accept `employee_withholding_letter_id` as the evidence.
- **Link ownership for W-4 requests (W4-3):** skipping `validate_profile_address_origin` for `w4` also skips its link-ownership check (`employee_change_request.rb:247-250`); keep a W-4 link-ownership validation.
- **Overdue-review check (W4-3):** run §4.4.2 at both `approve!` and `commit!`, and define "first W-4" as no election other than `default_withholding` (`employee.rb:226`, `employee_intake_policy.rb:52`).
- **DRT answer storage (W4-6):** `EmployeeAppSwitch` records computed checks, not typed ones (`employee_app_switch/update.rb:20`, `readiness.rb:50-65`); decide where `drt_answer` is attested, and waive it in the demo company like draft ceremony text.
- **Client serializers (W4-3):** don't send W-4 rejection notes to client managers (`client/employee_change_requests_controller.rb:103`, `client/employees_controller.rb:930`).

## 18. Additions (Dec 2)

Leon added four decisions on Dec 2, 2026 (decisions 8–11 in §13), with the timing rule *"I don't want to wait, I want to do it when we're ready to do it."* Each slice ships on its own inside the open deploy windows with its switches off by default, and no migration references a table from a later slice.

| Decision | Summary | Slice & dependency | Gate before real use | Where updated |
|---|---|---|---|---|
| **8. In-person assisted W-4 signing** | Manager or Cornerstone staff launches a locked, single-use handoff session on their own device for non-tech-savvy or no-account/kiosk-only employees. Manager signs out before Step 1 (caches cleared, no manager data visible), attests to an in-person photo ID check (replacing employee MFA), and cannot review the resulting W-4. Employee enters Step 1(a)–(b) with SSN fingerprint match, reads the verbatim jurat and signs themselves; auto sign-out and nothing cached afterwards. | **W4-4b** (after W4-4; own slice so W4-4 stays focused and device-handoff security gets dedicated review) | `hr.w4_assisted_signing` (off by default, parent `hr.w4_digital`), admin second factor, **counsel approval (tracker item 12b)** and DRT answer. Does not require `employee_portal_enabled`. Legal never blocks building or merging. | §0, §1, §2 (L3, L10, §2.1), §3.7, §3.8, §5.1, §5.2, §5.3, §5.8, §6, §7, §8, §10, §11, §12, §13 |
| **9. Upload the signed original** | Staff or client managers can upload a PDF/PNG/JPEG/WebP scan (≤10 MB) of a signed paper W-4, W-9 or I-9 into private, append-only R2 storage (`employee_signed_form_uploads`, DB immutability triggers, RLS + `RLS_CALLER_INVENTORY`, no public/presigned URLs, `Cache-Control: private, no-store`, SHA-256 check on download). Links to W4-2b's `paper` election without mutating it; employee can download their own copy; client viewer gets metadata only. Uses existing `ClientDocumentFileValidator`-equivalent safety checks and `ClientDocumentScanner::Noop` (no virus scanner, per org decision). | **W4-2c** (right after W4-2b, which is in progress on `feat/w4-2b-paper-exempt-lapse`; W4-3 adds the pending-request FK; W9-1 wires W-9 upload) | **Module switch only** (`hr.w4_digital` for W-4, `hr.i9_dates` for paper I-9, `hr.w9_digital` for W-9). Not gated on counsel, DRT or a virus scanner. | §0, §1, §2 (L20), §3.4, §3.9, §5.9, §6, §7, §10, §11, §12, §13 |
| **10. Digital W-9 for contractors** | E-signed Form W-9 (Rev. March 2024) under IRS Instructions for the Requester of Form W-9 ("Electronic Submission of Forms W-9") plus the upload-original option. Append-only `employee_w9_submissions` + masked PDF + keyed TIN fingerprint; Cornerstone reviews/applies to `employees` (`w9_on_file`, identity/TIN/address), feeding 1099-NEC prep (`Form1099InputsFingerprint`, clearing `PAYEE_W9_MISSING`) with **zero payroll engine effect**. | **W9-1** (independent small slice after W4-2c; no dependency on W4-3 or payroll engine) | `hr.w9_digital` (off by default, admin second factor). Paper W-9 upload needs only the switch; contractor e-signing waits on **counsel approval (tracker item 12c)** and DRT confirmation. | §0, §1, §2 (L21), §3.10, §5.10, §6, §7, §8, §10, §11, §12, §13, §14 |
| **11. Digital Form I-9** | Planned as a **later, separate project** — not built in these slices (only paper I-9 scan uploads ship in W4-2c behind `hr.i9_dates`). Covers Section 1 (self-service or assisted, with Supplement A for preparer/translator), Section 2 within 3 business days, 8 CFR §274a.2(e)–(i) electronic retention/documentation/security/audit-trail/signature standards, and retention for 3 years after hire or 1 year after termination, whichever is later (8 CFR §274a.2(b)(2)(i)). Remote Section 2 procedures remain an open question. | Separate future project (own plan and PR series) | Separate project switches and 8 CFR §274a.2(e)–(i) legal gates. | §0, §1, §2 (L22), §3.11, §7, §11, §12, §13, §14 |
