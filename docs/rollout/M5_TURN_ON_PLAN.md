# M5 Per-Client Module Turn-On Plan

All 14 per-client module switches deployed on December 1, 2026, plus `hr.w4_digital` and `hr.signed_form_uploads` added after them, start **Off** for every live client. Nothing appears to clients or changes payroll behavior until a Cornerstone administrator turns a switch on under Settings → **How this client runs** → **Modules**.

Use this plan to decide which modules to turn on for a client, finish the required setup first, and turn a module back off cleanly if needed.

---

## Who Can Turn Switches On and Off

- **Who decides:** Cornerstone's principal (or assigned payroll lead) decides with the client owner before enabling any client-visible switch or agreeing on who owns new-hire reports, policies, credentials, or remittance payments.
- **Who clicks the switch in Payroll:** Only Cornerstone **admin**, **org admin**, and **super admin** users (`manage_organization` access) can turn switches on or off. Managers and accountants can view switch status, readiness checks, and **Change history**, but cannot toggle switches.
- **Practice copies:** Modules always stay off in practice copies. Test new modules on the demo company (**Harbor Finch Kitchen** / **Harbor Finch Market**) first using [M4_ACCEPTANCE_SCRIPT.md](M4_ACCEPTANCE_SCRIPT.md) Section G.

---

## What Employees See

None of the M5 HR or remittance switches change the employee mobile app. Employees do **not** see checklists, paper I-9 dates, new-hire reports, paper policy sign-offs, credentials, W-4 summaries, or remittance records on their phones. Everything in this release is for Cornerstone staff—and, only when **Client checklists** (`hr.checklists.client_view`) is turned on, for client managers and client viewers in the client portal.

---

## Switch Status Summary

Eleven switches are ready to pilot per client (Digital W-4 and Signed paper form uploads require Clerk Pro and admin second-factor enrollment in production). Five switches exist in the switch store for upcoming releases and must stay **Off**.

### Ready to Pilot Now (11 Switches)

| Switch key | Label in **Modules** | Parent required | Audience when on |
|---|---|---|---|
| `hr.checklists` | **Staff checklists** | None | Cornerstone payroll staff |
| `hr.checklists.client_view` | **Client checklists** | `hr.checklists` | Client managers (edit client-owned) & client viewers (read-only) |
| `hr.i9_dates` | **Paper I-9 dates** | `hr.checklists` | Staff; clients if `hr.checklists.client_view` is also on |
| `hr.new_hire_report` | **New-hire reporting** | `hr.checklists` | Staff; clients if `hr.checklists.client_view` is also on |
| `hr.policies` | **Policies** | `hr.checklists` | Staff; clients if `hr.checklists.client_view` is also on |
| `hr.credentials` | **Credentials** | `hr.checklists` | Staff; clients if `hr.checklists.client_view` is also on |
| `hr.w4_summary` | **Paper W-4 summary** | None (staff); requires `hr.checklists.client_view` for clients | Staff; clients if `hr.checklists.client_view` is also on |
| `hr.w4_digital` | **Digital W-4** | `hr.w4_summary` | Cornerstone payroll staff only (paper W-4 entry, exempt & NRA flags, renewal list, and daily exempt lapse job; admin second-factor step-up required) |
| `hr.signed_form_uploads` | **Signed paper form uploads** | None (form-gated: `hr.w4_digital` for W-4, `hr.i9_dates` for I-9; client W-4 access also requires `hr.w4_summary` + `hr.checklists.client_view`) | Staff (`:payroll_operations` for W-4; compliance admins `:manage_i9_verification` only for I-9); client managers for W-4 when client view is on (never I-9); client viewers metadata-only for W-4 (admin second-factor step-up required) |
| `payroll.remittance_estimates` | **Remittance estimates** | None | Cornerstone payroll staff only |
| `payroll.remittance_recording` | **Remittance recording** | None | Cornerstone payroll staff only |

### Reserved for Upcoming Releases — Leave Off (5 Switches)

| Switch key | Label in **Modules** | Parent | Why it stays Off |
|---|---|---|---|
| `hr.final_pay_proof` | **Final-pay proof** | `hr.checklists` | Final-pay proof workflow has not shipped yet. Also requires counsel confirmation on the Guam discharge-pay rule. |
| `hr.pto_handoff` | **PTO handoff** | None | Server-blocked until an effective payroll PTO setting ships. |
| `payroll.remittance_tax_dates` | **Tax deposit dates** | `payroll.remittance_estimates` | Reserved for the upcoming tax deposit due-date slice (R4) after DRT holiday rules are confirmed. |
| `payroll.remittance_client_view` | **Client remittance view** | `payroll.remittance_recording` | Reserved for the future client-facing remittance view (requires at least one full pay period on `payroll.remittance_recording` first). |
| `payroll.remittance_queue` | **Remittance queue** | `payroll.remittance_estimates` | Reserved for the upcoming cross-client remittance queue. |

---

## Per-Feature Turn-On Checklist

### 1. `hr.checklists` — Staff checklists
- **Prerequisites before turn-on:**
  - Confirm the client is a live (non-practice) company.
  - Decide whether to backfill recent hires/terminations using **Catch-up from (optional)** (up to 60 Guam days back). Preview the count before confirming.
  - Immediately after turning on, configure **Offboarding settings** (shown inside the **Modules** card): list up to 20 items under **Company property to collect** and choose **Support order or garnishment notice owner** (**Client** or **Cornerstone**).
- **Readiness checks required in UI:** None.
- **Who decides:** Cornerstone payroll lead / org admin.
- **What clients and employees see:** Nothing. Staff-only on each employee's **Pay setup** tab.
- **How to turn off safely:** Click **Turn off**, enter a **Reason for turning off**, and click **Confirm turn off**. Turning off `hr.checklists` automatically closes all open HR child switches (`hr.checklists.client_view`, `hr.i9_dates`, `hr.new_hire_report`, `hr.policies`, `hr.credentials`, `hr.final_pay_proof`). Existing checklist history stays visible read-only to staff; new tasks and notifications stop immediately.

### 2. `hr.checklists.client_view` — Client checklists
- **Prerequisites before turn-on:**
  - `hr.checklists` is **On**.
  - Cornerstone staff have walked through the client's enabled HR checklists and verified that task ownership (**Client** vs. **Cornerstone**) is set correctly so internal tasks are not misassigned.
  - Confirm client portal users are assigned the right access level (**Client manager** vs. read-only **Client viewer**).
- **Readiness checks required in UI:** `Staff checklist walkthrough passed for this client`.
- **Who decides:** Cornerstone principal and client owner.
- **What clients and employees see:**
  - **Client managers** see enabled HR cards on each employee's overview (checklists, I-9 dates, new-hire reporting, policies, credentials, and—if `hr.w4_summary` is on—**Paper W-4 summary**) and can update client-owned items. Cornerstone-owned policies and credentials show status only (no internal notes, staff names, or master-copy locations).
  - **Client viewers** see the same cards read-only.
  - **Employees** see nothing in the employee app.
- **How to turn off safely:** Click **Turn off** with a reason. Client portal screens immediately hide all HR cards and the client W-4 summary, and client-targeted credential expiry digests stop. Staff views and saved records stay intact.

### 3. `hr.i9_dates` — Paper I-9 dates
- **Prerequisites before turn-on:**
  - `hr.checklists` is **On**.
  - Confirm with the client that the employer retains all physical paper Form I-9s and understands Payroll stores dates and storage locations only—never SSNs, ID numbers, or document scans.
  - Decide whether to use **Catch-up from (optional)** (last 60 Guam days) for recent hires/rehires.
- **Readiness checks required in UI:** None.
- **Who decides:** Cornerstone payroll lead and client owner.
- **What clients and employees see:** Staff-only until `hr.checklists.client_view` is turned on. When client view is on, client managers can record client-owned Section 2 dates and locations; Cornerstone retains rehire form choice (**New paper I-9** vs. **Supplement B on the prior form**) and task waivers. Employees see nothing.
- **How to turn off safely:** Click **Turn off** with a reason. New I-9 tasks stop seeding; existing paper I-9 dates and retention reminders stay readable to staff.

### 4. `hr.new_hire_report` — New-hire reporting
- **Prerequisites before turn-on:**
  - `hr.checklists` is **On**.
  - Confirm in writing who submits Guam CSED new-hire reports for this employer: **Client** or **Cornerstone**.
  - Confirm the external submission method the submitter uses (mail, fax, or electronic) and what evidence reference to record.
  - Decide whether to use **Catch-up from (optional)** (last 60 Guam days).
- **Readiness checks required in UI:** `Who submits new-hire reports for this employer?` (**Client** or **Cornerstone**).
- **Who decides:** Cornerstone principal and client owner.
- **What clients and employees see:** Staff-only until `hr.checklists.client_view` is on. With client view on, client managers can record dates, manual submissions, and agency outcomes for client-owned tasks (never Cornerstone-owned tasks). Employees see nothing.
- **How to turn off safely:** Click **Turn off** with a reason. New reporting tasks stop seeding; past submission attempts and agency outcomes remain visible read-only to staff.

### 5. `hr.policies` — Policies
- **Prerequisites before turn-on:**
  - `hr.checklists` is **On**.
  - **Pre-activation setup (recommended):** Before turning on `hr.policies`, click **Set up policies (not active yet)** from **Modules** and enter each policy the client wants tracked (title, **Client** vs. **Cornerstone** owner, audience, sign-off due days, effective date, where the master copy is kept, and summary). Adding policies while off creates zero employee tasks or notifications.
  - Confirm physical paper copies and sign-off sheets are ready at the client's workplace.
- **Readiness checks required in UI:** None.
- **Who decides:** Cornerstone payroll lead and client owner.
- **What clients and employees see:** Staff-only until `hr.checklists.client_view` is on. With client view on, client managers can record paper sign-offs on client-owned policies and view compliance status. Employees see nothing in the employee app.
- **How to turn off safely:** Click **Turn off** with a reason. No new acknowledgment tasks are created; staff retain read-only policy history and compliance reports; clients stop seeing policies.

### 6. `hr.credentials` — Credentials
- **Prerequisites before turn-on:**
  - `hr.checklists` is **On**.
  - **Required server-checked setup:** Click **Set up credential types (not active yet)** from **Modules** and add at least one active credential type (for example, `DPHSS Ordinary Health Certificate` or `Food Safety Manager`, with owner, reminder days such as `30, 7, 0`, and renewal guidance). The server blocks turning on `hr.credentials` until at least one active credential type exists.
  - Confirm who receives expiry reminder digests (staff and/or client portal notification recipients) and verify email addresses are current.
- **Readiness checks required in UI:** Verified automatically on the server (at least one active credential type).
- **Who decides:** Cornerstone payroll lead and client owner.
- **What clients and employees see:** Staff-only until `hr.checklists.client_view` is on. With client view on, client managers can record, renew, verify, or mark client-owned credentials inactive and receive client expiry reminder digests (no employee names in email bodies). Employees see nothing in the employee app.
- **How to turn off safely:** Click **Turn off** with a reason. Daily expiry reminders and renewal-task creation stop immediately (at most one already-in-flight notification per person may still send). Historical credentials and any linked documents stay retained read-only for staff. Administrators can still edit credential types while off before turning it back on.

### 7. `hr.w4_summary` — Paper W-4 summary
- **Prerequisites before turn-on:**
  - Confirm W-2 employees have current effective-dated W-4 elections recorded and any scanned W-4 files on the Documents tab are properly marked staff-only vs. client-visible before exposing to clients.
- **Readiness checks required in UI:** None.
- **Who decides:** Cornerstone payroll lead (and client owner if `hr.checklists.client_view` is also on).
- **What clients and employees see:**
  - Staff see the read-only **Paper W-4 summary** card on every W-2 employee's **Pay setup** tab immediately.
  - Clients see it only if **both** `hr.w4_summary` and `hr.checklists.client_view` are **On**—with internal staff notes, source references, staff names, and staff-only documents stripped.
  - Employees see nothing in the employee app.
- **How to turn off safely:** Click **Turn off** with a reason. The confirmation explicitly notes: *"Turning this off hides the W-4 summary. Saved W-4 elections stay unchanged. Nothing is deleted."* Turning off `hr.w4_summary` also closes `hr.w4_digital`.

### 8. `hr.w4_digital` — Digital W-4 (staff paper entry, exempt & lapse)
- **Prerequisites before turn-on:**
  - `hr.w4_summary` is **On**.
  - Clerk Pro, MFA runbook steps 1–3, and the administrator's own second-factor enrollment are in place (`docs/plans/DIGITAL_W4_PLAN_2026-12.md` §7). Turning `hr.w4_digital` on requires a fresh second factor verified within 10 minutes, with no first-factor fallback.
  - Cornerstone staff have completed the paper W-4, exempt flag, and renewal-list walkthrough on the demo company.
- **Readiness checks required in UI:** `Staff paper W-4 and exempt walkthrough passed for this client`.
- **Who decides:** Cornerstone principal / org admin.
- **What clients and employees see:**
  - Strictly staff-only in W4-2b: enables structured staff paper W-4 entry (date received, form edition year, exempt flag with tax year, nonresident alien flag, original storage location, and pay-date timing choices from `W4Timing`), the staff **Exempt W-4 Renewals** list, and the daily 00:15 Guam-time exempt lapse job.
  - Client managers' W-4 entry stays unchanged until W4-3. Employees with Tax forms access can view withholding history. A separate switch controls self-service signing.
- **How to turn off safely:** Click **Turn off** with a reason. Staff W-4 entry reverts to the standard form and the renewal list hides. Saved W-4 elections stay intact, and the daily exempt lapse job continues to lapse any already-recorded exempt claims after their deadline so payroll is never stranded.

#### Assisted W-4 proxy setup before W4-6

Set the same dedicated, randomly generated `ASSISTED_W4_PROXY_SIGNING_SECRET` in the Netlify and Render dashboards.

- **Netlify staff site** (`cornerstone-payroll`, `1b8a6258-1c42-4257-aed5-84616b44b504`). Use the **Production** deploy context and **Functions** scope, then redeploy the staff site.
- **Render Payroll API web service** (`cornerstone-payroll-usw`). Set the runtime environment variable and deploy the service with it.

The production staff Edge Function signs Netlify's connection IP for the five assisted handoff writes. The rewrites stay in `_redirects` to preserve their ordering ahead of the SPA fallback and their host-only cookie handling. The Payroll API must have the secret for assisted signing to pass readiness. In production, launch and redemption also require a valid assertion signed by the staff site. A missing or mismatched staff-site secret blocks the handoff.

Before unlock, use a synthetic demo employee on the production staff origin. Verify that an assisted launch records the device's public IP in both the ID-check session and its `employee_w4#assisted_launched` compliance audit entry. Verify that the redemption cookie stays on the staff host.

#### Electronic W-4 go-live (W4-6)

**Modules → W-4 readiness** shows each company's checks for the two signing modes. A blocked check includes its reason. The app rechecks these prerequisites after activation, including at final signature. Paper entry, paper scan uploads, and the exempt lapse job keep their existing switches.

| Check | Self-service | Assisted in person |
|---|---|---|
| Digital W-4 | Turn on `hr.w4_summary`, then `hr.w4_digital` with the administrator's fresh second factor. | Same prerequisite. |
| Approved signing text | Record the company's `self_service` wording (item 12a) with `w4_ceremony:approve` ([steps](../runbooks/ELECTRONIC_FORM_SIGNING_ACTIVATION.md#electronic-w-4)). | Record a separate `assisted_in_person` version (item 12b) the same way. |
| Guam DRT answer or in-house position | Until Guam DRT answers, set `W4_AGENCY_POSITION_REFERENCE` to the recorded in-house position on both Payroll and the employee API. Readiness then says "In-house position (DRT not confirmed)". Once DRT answers, keep the agency's answer on the federal Form W-4, exemption date and agency letters in the private rollout record. Set `W4_DRT_ANSWER_REFERENCE` to its opaque reference on both Payroll and the employee API. The employee app switch verifies the employee API’s signed confirmation. | Uses the same Guam DRT answer or in-house position. |
| Two-step sign-in | Complete the [MFA rollout](MFA_ROLLOUT_RUNBOOK.md), including enrolled staff and employees and `REQUIRE_MFA` on both APIs. Turn-on and signing require a second factor verified within 10 minutes. | The administrator needs a fresh second factor to turn on assisted signing. The facilitator needs fresh step-up at launch and must use a second factor for real clients. The worker's in-person photo ID check is part of the approved assisted ceremony. |
| Withholding lock-in | Verify W4-5 against a synthetic locked worker before rollout. | Readiness checks that the W4-5 guard and withholding letter table are deployed. Review and Sign refuse a withholding decrease while a letter is in effect. |
| Staff-site proxy | Uses the employee API. | Configure and verify the signed launch and redemption requests as described above. |

The readiness panel labels draft wording and the simulated DRT approval for demo companies. They apply only to synthetic workers. Two-step sign-in is required for self-service demo acceptance. Assisted demo acceptance still requires the admin's fresh second factor, the lock-in guard, and the proxy configuration. The facilitator can use a fresh first factor during assisted demo testing while global MFA is off.

**Self-service turn-on**

1. Verify the W4-1 payroll release and W4-5 guard. Complete the employee wave for the client, confirm the M4 counsel gates and item 12a, record the DRT response, and name the Cornerstone reviewer. Record the synthetic walkthrough and obtain Leon's go before opening a real company.
2. Turn on Digital W-4 after the staff paper walkthrough. On **Employee app switch**, turn on the employee app and **Tax forms** first.
3. Check the company's W-4 readiness. On **Employee app switch**, turn on **Self-service Form W-4** with a reason and a fresh second factor. Confirm the saved change and the signing entry on the employee app.

**Assisted turn-on**

1. Complete the Digital W-4 paper walkthrough and turn on Digital W-4. Verify W4-5, item 12b, the DRT record, and the staff-site proxy.
2. Confirm a second eligible Cornerstone reviewer is available for staff-led sessions. In **Modules**, turn on **Assisted in-person W-4 signing** with the administrator's fresh second factor. Workers can use this flow without an employee app account.
3. Verify a facilitator can complete the ID check and handoff and that the worker signs in the isolated screen. Record the synthetic walkthrough and obtain Leon's go before opening a real company.

**Rollback**

Turn off **Self-service Form W-4** in **Employee app switch** or **Assisted in-person W-4 signing** in **Modules**, with a reason. Digital W-4 can stay on for paper entry and review. Turning off Digital W-4 blocks both signing paths and closes the assisted module. Use the dedicated self-service switch to require a fresh activation before employee signing resumes. Turning off Tax forms revokes the self-service W-4 activation. Turning off the employee app closes self-service and its other employee features. Reload on the employee side and verify signing and direct form requests are refused. Existing signed forms, evidence, reviews, and withholding elections stay in the system. Use paper for new submissions during the pause. Keep the database migration so it can retain the switch history.

**Demo-company acceptance script**

1. Use a local or staging demo company, an active synthetic W-2 worker with an employee login, a second synthetic W-2 worker without a login, and two eligible staff users. Use an isolated database and synthetic identity data. Verify both signing switches start off and the employee sees no signing action after opening **Tax forms → Withholding (W-4)**.
2. Follow the self-service turn-on order. With MFA off in this isolated environment, confirm W-4 readiness is blocked and the server refuses activation. Restore MFA, complete a fresh second factor, and verify all self-service checks pass. At 390 px and 1280 px, open **Withholding (W-4)** and verify **Complete my W-4** opens the form. Open it directly after switching off and verify it closes. Turn it back on for the signing checks.
3. Use a dedicated synthetic worker link for the SSN attempt check. Enter five mismatches and verify the next attempt is blocked, the paper option appears, and the audit entries contain no SSN digits. Use the request suite's controlled clock or wait until the oldest mismatch has left the rolling 24-hour window, then verify a fresh comparison is allowed.
4. Use the matching synthetic SSN and complete the form. Complete the fresh second factor and sign. Verify a pending review, a downloadable masked copy, and the retained election after Cornerstone applies the submission. Turn off self-service and verify the signing action is gone while the existing copy and election remain.
5. Follow the assisted turn-on order. Use the synthetic worker without a login. Verify the facilitator's fresh step-up and ID attestation, confirmed sign-out, single-use handoff, and worker-only signing screen. Check that a decrease for a locked worker never reaches signing and a permitted increase can proceed. Verify the signed masked copy and its review. Turn off assisted signing and confirm another launch is refused and the existing signed evidence and election remain.
6. Record the build, demo company, both viewport results, switch states, refusal codes, review result, and proxy evidence in the private rollout record. Keep names, SSNs, IPs, and payroll details out of public evidence.

### 8b. `hr.signed_form_uploads` — Signed paper form uploads (W4-2c)
- **Prerequisites before turn-on:**
  - Matching form module switch is **On** (`hr.w4_digital` for paper W-4 scans, `hr.i9_dates` for paper I-9 scans). Client portal W-4 scan access also requires both `hr.w4_summary` and `hr.checklists.client_view` to be **On**.
  - Clerk Pro, MFA runbook steps 1–3, and the administrator's own second-factor enrollment are in place. Turning `hr.signed_form_uploads` on requires a fresh second factor verified within 10 minutes, with no first-factor fallback.
  - Confirm the **production bucket has no `r2.dev` or custom-domain public access** (private R2 bucket only; `R2_PUBLIC_URL` unset).
  - Verify **a second PUT to the same key on staging R2 returns 412** (`If-None-Match: *` conditional write enforced so committed evidence objects cannot be overwritten).
  - Confirm with the client that uploaded scans are **supplemental copies only** and the employer must retain the physical signed paper original per IRS/DRT (at least 4 years after tax due or paid) and USCIS (later of 3 years after hire or 1 year after termination) retention schedules.
- **Readiness checks required in UI:**
  - `Signed paper form upload, download, private-bucket and role-restriction walkthrough passed for this client`
  - `Production bucket has no r2.dev or custom-domain public access`
  - `A second PUT to the same key on staging R2 returns 412`
- **Who decides:** Cornerstone principal / org admin.
- **What clients and employees see:**
  - Cornerstone `:payroll_operations` staff can upload and download supplemental W-4 scans when `hr.w4_digital` is on. Only Cornerstone compliance/admin roles (`:manage_i9_verification`, excluding `accountant` and `manager`) can access paper I-9 scans (8 CFR §274a.2(b)(4)).
  - Client managers can upload and download supplemental W-4 scans only when `hr.signed_form_uploads`, `hr.w4_digital`, `hr.w4_summary`, and `hr.checklists.client_view` are all **On**; client viewers see W-4 upload metadata only (`403` on upload and raw download). Client users (managers and viewers) cannot access Form I-9 scans (`403`) until per-user client I-9 manager designation exists.
  - Employees have a gated self-download API for their own W-4 scans (`/api/v1/employee/w4_uploads` behind `employee_portal.features.tax_forms`, `hr.w4_digital`, and `hr.signed_form_uploads`); the employee app W-4 screen lands in W4-4.
- **How to turn off safely:** Click **Turn off** with a reason. Upload and download endpoints immediately return `404` (`module_switched_off`) and the W-4 upload card hides. Saved upload rows and private-bucket objects remain append-only and untouched.

### 9. `payroll.remittance_estimates` — Remittance estimates (R1)
- **Prerequisites before turn-on:**
  - Confirm a pay schedule with an **automatic payday** under Settings → **Pay Schedule** (`Days after period ends` or existing legacy semimonthly schedule). Manual-pay-date or unconfirmed schedules are blocked by the server.
  - Confirm whether any non-tax deduction recipient in the last 90 days (e.g., 401(k) custodian, health/dental carrier) has an earlier contract or plan remittance deadline than Guam 22 GCA § 3217(b) (wage-due date + 5 calendar days).
  - Have written approval on file for calendar-day counting (referencing Cornerstone leadership approval and counsel guidance).
  - Note any generic child-support or garnishment payees—they always stay flagged for per-order deadline review.
- **Readiness checks required in UI:**
  - Server-verified confirmed pay schedule (shows a warning if payday exceeds 7 days after period end, since estimates cap at period end + 7 days).
  - `Calendar-day counting approval` (text reference).
  - `Earlier terms for recipients in the last 90 days`: choose **No earlier term** or **Earlier term applies** for every listed recipient.
- **Who decides:** Cornerstone principal / org admin.
- **What clients and employees see:** Nothing. Strictly staff-only inside **Checks & Payments** → **Payroll liability center** → **Due-date estimates**.
- **How to turn off safely:** Click **Turn off** with a reason. Hides the **Due-date estimates** panel immediately and closes any open child switches (`payroll.remittance_tax_dates`, `payroll.remittance_queue`). Existing Liability Center balances and typed due dates are untouched.

### 10. `payroll.remittance_recording` — Remittance recording (R2)
- **Prerequisites before turn-on:**
  - Confirm with the client who pays each liability recipient (**Cornerstone**, **Client**, or **Other payer**) for taxes, 401(k), insurance, child support, and garnishments.
  - Agree on how Cornerstone receives payment confirmation numbers or receipts when the client pays a recipient directly.
  - Agree on how staff verify wage availability dates (**Signed receipts**, **Client confirmation**, **Bank statement**, or **Other evidence**) if using **Attest wage delivery**.
- **Readiness checks required in UI:** `Approved payer for each recipient` (text reference).
- **Who decides:** Cornerstone principal and client owner.
- **What clients and employees see:** Nothing. Strictly staff-only inside **Checks & Payments** → **Payroll liability center**.
- **How to turn off safely:** Click **Turn off** with a reason. Stops new payment recordings and wage-delivery attestations and closes `payroll.remittance_client_view` if open. Recorded proof and ledger allocations remain intact, and staff can still click **Withdraw proof** on any unresolved unapplied proof even while the switch is off.

---

## Safe Turn-Off Rules (All Modules)

1. **Immediate and audited:** Turning any switch off takes effect immediately, requires a written **Reason for turning off** (up to 500 characters), and logs the Guam timestamp and staff user in **Change history** and the audit log.
2. **Parent closes children:** Turning off `hr.checklists` automatically turns off all open HR child switches (`hr.checklists.client_view`, `hr.i9_dates`, `hr.new_hire_report`, `hr.policies`, `hr.credentials`, `hr.final_pay_proof`). Turning off `hr.w4_summary` closes `hr.w4_digital`. Turning off `payroll.remittance_estimates` closes its children, and turning off `payroll.remittance_recording` closes `payroll.remittance_client_view`.
3. **Zero data deletion:** Turning a switch off never deletes saved HR tasks, I-9 dates, new-hire logs, policy acknowledgments, credentials, W-4 elections, or remittance records. Staff retain read-only history with a turned-off banner; clients stop seeing the module.
4. **In-flight notifications:** Turning a switch off stops new messages immediately. At most one message per recipient that was already handed to the email provider may still arrive; skipped notifications are counted under `Missed while on` in **Modules**.
5. **Re-enabling later:** Turning a switch back on creates a new activation ID. Use **Catch-up from (optional)** on `hr.checklists`, `hr.i9_dates`, or `hr.new_hire_report` if hires or terminations occurred during the off gap (within the last 60 Guam days).

---

## Recommended Rollout Order by Client Profile

Start on the demo company first (see [M4_ACCEPTANCE_SCRIPT.md](M4_ACCEPTANCE_SCRIPT.md) Section G). For each real client, run staff-only for at least one full pay cycle before turning on **Client checklists** (`hr.checklists.client_view`).

### Profile A: First Pilot Client — Restaurant Client with Tipped Staff

Restaurant clients typically have higher turnover, food-handler health certificates, tip-pool/handbook sign-offs, and frequent rehires. Roll out in four short waves:

1. **Wave 1 — Staff-only foundation (before or during Cycle 1):**
   - Turn on `hr.w4_summary` (zero setup friction; immediately helps verify W-4s and spot 2026 exempt claims needing Feb 16, 2027 renewal).
   - Turn on `hr.checklists` and save **Offboarding settings** (keys, uniform/apron, POS card/badge, and support-order notice owner).
   - Pre-configure credential types (such as `DPHSS Ordinary Health Certificate`, `DPHSS Temporary Health Certificate`, `Food Safety Manager`) while `hr.credentials` is still off, then turn on `hr.credentials` and load current staff certificates.
2. **Wave 2 — Paper compliance & policies (Cycle 2, still staff-only):**
   - Pre-configure core paper policies (employee handbook, tip-pool/service-charge policy, food safety/attendance) while `hr.policies` is off, then turn on `hr.policies`.
   - Once Cornerstone confirms who files new-hire reports and counsel answers the open I-9/CSED questions below, turn on `hr.i9_dates` and `hr.new_hire_report`.
3. **Wave 3 — Remittances (Cycle 2 or 3, staff-only):**
   - Confirm the restaurant's pay schedule has an automatic payday, document who sends each non-tax deduction (401(k), health/dental, child support/garnishments), and confirm earlier carrier/plan terms.
   - Turn on `payroll.remittance_recording` first (to capture real payment dates and payer), then `payroll.remittance_estimates` once the counting-rule approval is recorded.
4. **Wave 4 — Client portal access (after one clean staff cycle):**
   - After Cornerstone staff verify ownership labels and complete a walkthrough on the restaurant's records, turn on `hr.checklists.client_view` so the restaurant's managers can record paper sign-offs, health certificate renewals, and client-owned onboarding/offboarding tasks directly.

### Profile B: Small Office Client

Small office clients usually have salaried or steady hourly staff, low turnover, and no food-handler health certificates. Keep the rollout lighter:

1. **Wave 1 — Read-only visibility & basic checklists:**
   - Turn on `hr.w4_summary` to give staff printable W-4 evidence sheets and exempt-renewal visibility.
   - Turn on `hr.checklists` and configure **Offboarding settings** (office keys, laptop, email/software access, support-order owner).
2. **Wave 2 — Policies & remittances (if applicable):**
   - Pre-configure any handbook or confidentiality policies, then turn on `hr.policies`.
   - If the client has employee withholdings (401(k), insurance, garnishments), confirm the automatic pay schedule and payers, then turn on `payroll.remittance_recording` and `payroll.remittance_estimates`.
   - Skip `hr.credentials` unless the office tracks professional licenses (e.g., CPA, notary, trade license).
3. **Wave 3 — New-hire & I-9 tracking (before next hire):**
   - Turn on `hr.i9_dates` and `hr.new_hire_report` before the next hiring cycle once submitter ownership is confirmed.
4. **Wave 4 — Client view (optional):**
   - Turn on `hr.checklists.client_view` only if the office manager actively uses the client portal for HR tracking; otherwise leave off and keep HR tracking staff-only.

---

## Open Questions Needing Cornerstone's Answers (and Legal/Agency Confirmations)

Collect these answers before turning on the matching switches for real clients. Earlier legal and product questions are tracked in:
- [Guam Payroll & HR Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) (Parts 3 and 4)
- [HR Module Study & Plan](../HR_MODULE_ADP_STUDY_AND_PLAN_2026-11-18.md) (§11)
- [Counsel Review Tracker](../legal/COUNSEL_REVIEW_TRACKER.md)
- [BusinessCalendar Contract (C3)](../contracts/C3_BUSINESS_CALENDAR.md)
- [2027 Tax Table Verification](../tax/2027_TAX_TABLE_VERIFICATION.md)

### Questions for Cornerstone Leadership & Staff

1. **Guam new-hire reporting (`hr.new_hire_report`):**
   - For each pilot client, who physically submits the Guam CSED new-hire report: the client or Cornerstone?
   - For rehires, should the 60-day separation gap be measured from termination `effective_date` or `last_worked_on`, and which rehires does Guam CSED expect reported?
   - Which submission channels (mail, fax, electronic), formats, and twice-monthly electronic cadence does CSED currently accept? *(See also Legal Research Part 4C.)*
2. **Policies & paper sign-offs (`hr.policies`):**
   - Which specific paper policies does each pilot client ask employees to sign (for example, employee handbook, tip-pool/service-charge policy, food safety, attendance, confidentiality)?
   - For each policy, is the owner the **Client** or **Cornerstone**, and what default sign-off deadline (in days) should apply?
3. **Health certificates & credentials (`hr.credentials`):**
   - Which credential types should be configured per client (for example, DPHSS Ordinary Health Certificate with 1-year validity, DPHSS Temporary Health Certificate, Food Safety Manager certification, professional licenses)?
   - Are the default reminder intervals (`30, 7, 0` days before expiry) right, or do restaurant clients want an earlier reminder (such as `60, 30, 7, 0`)?
   - Who should receive expiry reminder digests: Cornerstone staff only at first, or client managers too?
4. **Remittance payers & earlier terms (`payroll.remittance_recording`, `payroll.remittance_estimates`):**
   - For each client, who actually sends the money for **401(k)/retirement**, **health/dental/life insurance**, **child support**, and **garnishments**—Cornerstone or the client?
   - Do any 401(k) plan documents, insurance carriers, or support orders require remittance *earlier* than Guam 22 GCA § 3217(b) (wage-due date + 5 days)?
   - When a client pays a carrier or custodian directly, how will they send confirmation numbers/receipts to Cornerstone so staff can record them?
5. **Paper I-9 workflow (`hr.i9_dates`):**
   - Who should own the **Record paper I-9 Section 1** checklist task: the employee (on paper, updated by client/staff) or the client who holds the paper?
   - Is offering **Waive checklist task** acceptable to Cornerstone for paper I-9 tracking?
6. **Pay schedules & AIRE cutoffs (live now):**
   - For any client migrating off a legacy pay schedule (such as 15th/month-end or >7-day offset), what is the agreed first affected earning period, payday offset (2–7 days for AIRE-connected clients), and Guam lock time?

### Open Legal / Agency Confirmations (Track Before Expanding Beyond Pilot)

1. **Guam 22 GCA § 3217(b) counting rule (counsel):** Confirm calendar days vs. business days and whether Guam holidays extend the 5-day remittance deadline before relying on `payroll.remittance_estimates` beyond staff-approved calendar-day estimates.
2. **I-9 Section 2 counting for 7-day employers (counsel):** Confirm how 7-day-a-week employers (such as restaurants) count the 3-business-day Section 2 deadline, including weekends and observed holidays, before moving beyond the current 3-calendar-day internal target.
3. **Guam DRT holiday treatment (DRT / counsel):** Confirm whether Guam DRT treats all 1 GCA § 1000 holidays (including Saturday-to-Friday observed shifts and ad hoc executive-order holidays) as extending Form 500 / W-1 deposit deadlines before turning on `payroll.remittance_tax_dates` (R4).
4. **Discharge final-pay rule (counsel):** Confirm the Guam discharge-pay rule and operational evidence standard before building/enabling `hr.final_pay_proof`.
5. **2027 withholding tables (IRS / Cornerstone):** Hold 2027 payroll activation until IRS publishes final 2027 Publication 15-T tables, Guam applicability is confirmed, the reviewed manifest is imported, and Cornerstone signs off. *(See [2027_TAX_TABLE_VERIFICATION.md](../tax/2027_TAX_TABLE_VERIFICATION.md).)*
