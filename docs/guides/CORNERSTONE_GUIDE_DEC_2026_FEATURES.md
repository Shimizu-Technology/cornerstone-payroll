# Cornerstone Staff Guide — December 2026 Features

This guide covers the features released on December 1, 2026. It is written for Cornerstone accountants, managers, and administrators.

Every feature is grouped into two buckets:
- **Off by default per client (M5 HR and remittance modules):** Nothing changes for any client until a Cornerstone admin turns the module on in client settings.
- **Live now for all clients (payroll, filing, and operations):** Available immediately in your normal workspace.

---

## Quick Reference

| Feature | Where to find it | On by default? | Who can use it |
|---|---|---|---|
| Per-client module switches | Settings → **How this client runs** → **Modules** | All switches **Off** | All payroll staff view; admins toggle |
| HR onboarding & offboarding checklists | **Employees** → employee → **Pay setup** | **Off** (`hr.checklists`) | Staff; clients only if **Client checklists** is on |
| Paper I-9 dates & Guam new-hire reporting | **Employees** → employee → **Pay setup** (inside checklists) | **Off** (`hr.i9_dates`, `hr.new_hire_report`) | Staff; clients only if **Client checklists** is on |
| Policies with paper sign-offs | **Modules** → **Open policies & compliance report**; employee **Pay setup** | **Off** (`hr.policies`) | Staff view/record; managers/admins manage policies |
| Credentials & health certificates | **Modules** → **Open credential types & overview**; employee **Pay setup** | **Off** (`hr.credentials`) | Staff view/record; managers/admins manage types |
| Paper W-4 summary | **Employees** → employee → **Pay setup** → **Paper W-4 summary** | **Off** (`hr.w4_summary`) | Staff; clients only if **Client checklists** is also on |
| Remittance due-date estimates (R1) | **Checks & Payments** → **Payroll liability center** → **Due-date estimates** | **Off** (`payroll.remittance_estimates`) | Payroll staff only |
| Remittance payment & wage-delivery recording (R2) | **Checks & Payments** → **Payroll liability center** | **Off** (`payroll.remittance_recording`) | Payroll staff only |
| 2027 Worksheet 1A withholding engine | Administration → **Tax Configuration** | **On** (2027 payroll held until verified) | Admins |
| Form 941 deposit schedule & line 16 | **Reports** → **Quarterly Compliance Packet** | **On** | Staff save; managers/admins confirm |
| W-2GU Box 12 tips (TP) & overtime (TT) | **Year-End Filing** → **Box 12 TP & TT classifications** | **On** (2026+ W-2 clients) | Payroll staff with filing review access |
| Guam wage-law warnings & payday exceptions | **Pay Periods**, **Employees**, Settings → **Pay Schedule** | **On** | Staff review warnings; super admins approve payday exceptions |
| Overrides report | **Reports** → **Overrides** | **On** | Managers, admins, and delegated client-management staff |
| Pay-change start-date timing & stale payroll flag | **Employees** (edit pay rate) & **Pay Periods** | **On** | Staff and client managers (when client-managed) |
| Live Activity & safe-to-deploy check | Administration → **Live Activity** | **On** | Admins (deploy verdict is super admin only) |

---

## Part 1: Per-Client Modules (All Off by Default)

### 1. Per-Client Module Switches

**What it's for:** Lets Cornerstone turn HR and remittance features on or off one client at a time, with a readiness check at turn-on and a written reason at turn-off.

**Where it is:** Select the client in the sidebar → Settings → **How this client runs** → scroll to the **Modules** card.

**Who can see and use it:**
- **Accountants and managers** (payroll operations access): Can view every switch, its status, and its **Change history** (read-only).
- **Admins, org admins, and super admins:** Can turn switches on and off.
- **Client users (managers and viewers):** Cannot see this page.

**Default state:** All 14 switches start **Off** for every live client. Modules always stay off in practice copies.

**How to use it:**
1. Open Settings → **How this client runs** for the client and scroll to **Modules**.
2. Click **Turn on** next to the switch you want. If a parent switch is required (for example, **Staff checklists** must be on before **Paper I-9 dates**), the card tells you which switch to enable first.
3. Fill in any required readiness checks. For **Staff checklists**, **Paper I-9 dates**, or **New-hire reporting**, you can optionally enter a **Catch-up from (optional)** date within the last 60 Guam days to preview and add checklists for recent hires or status changes.
4. Click **Confirm turn on**. Changes take effect immediately and record Guam timestamps in **Change history**.
5. To disable a module, click **Turn off**, enter a **Reason for turning off**, and click **Confirm turn off**. Turning off a parent switch automatically closes its open child switches.

**What it does NOT do:**
- Does not change payroll calculations, tax filings, or scheduled operating profile versions.
- Does not delete saved records when turned off—staff keep read-only history, while clients stop seeing the module.
- Five switches listed in **Modules** (**Final-pay proof**, **PTO handoff**, **Tax deposit dates**, **Client remittance view**, and **Remittance queue**) are reserved for upcoming releases. Leave them **Off**.

---

### 2. HR Onboarding & Offboarding Checklists

**What it's for:** Tracks onboarding paperwork and employee separation steps (former-employee app access, client portal access, collecting company property, stopping credential reminders, handling support-order notices, and confirming personal contact details for the W-2GU) separately from payroll readiness.

**Where it is:**
- **Staff:** **Employees** → select an employee → **Pay setup** tab (**Onboarding**, **Offboarding**, and **Other HR tasks** cards).
- **Offboarding setup (staff):** Settings → **How this client runs** → **Modules** → **Offboarding settings** card (appears once **Staff checklists** is on).
- **Clients (only when Client checklists is on):** **Employees** → select an employee (cards appear on the employee overview).

**Who can see and use it:**
- **Payroll staff:** Can view and update tasks. Completing or waiving a task as staff requires a note.
- **Managers, admins, and delegated client-management staff:** Can configure **Offboarding settings** (**Company property to collect** and **Support order or garnishment notice owner**).
- **Client managers** (when `hr.checklists.client_view` is on): Can view all tasks and complete client-owned tasks. Cornerstone-owned tasks show as read-only.
- **Client viewers** (when `hr.checklists.client_view` is on): Read-only view of checklist status.

**Default state:** **Off** (`hr.checklists` and `hr.checklists.client_view`).

**How to use it:**
1. Turn on **Staff checklists** (`hr.checklists`).
2. In **Offboarding settings**, list up to 20 items under **Company property to collect** (one per line, such as keys, uniform, POS card), choose the **Support order or garnishment notice owner** (**Client** or **Cornerstone**), and click **Save offboarding settings**. Changes apply to newly created offboarding checklists.
3. When a new hire, rehire, or termination occurs, Payroll automatically creates the relevant checklist tasks on the employee's **Pay setup** tab.
4. Click **Update task** on a row, choose **Done** or **Waived** (staff only), enter a **Note** (never enter SSNs or document numbers), and click **Save status** (or **Mark done** for client managers).

**What it does NOT do:**
- Never blocks adding an employee to payroll, calculating, approving, or committing a pay run.
- Does not store scans of onboarding packets or send electronic forms to employees.
- Does not record final-pay proof yet (that switch is reserved for a later release).

---

### 3. Paper I-9 Date Tracking & Guam New-Hire Reporting

**What it's for:**
- **Paper I-9 dates** (`hr.i9_dates`): Tracks completion dates, reverification dates, rehire Supplement B vs. new form choice, paper storage location, and paper retention reminders for Form I-9.
- **New-hire reporting** (`hr.new_hire_report`): Tracks the 20-day Guam Child Support Enforcement Division (CSED) new-hire report target, manual submissions (including multi-employee submissions), and agency outcomes.

**Where it is:** **Employees** → select an employee → **Pay setup** tab, inside the **Onboarding** and **Other HR tasks** checklists (**Record paper I-9 Section 1**, **Record paper I-9 Section 2**, **Record I-9 reverification**, and **Record Guam new-hire report**).

**Who can see and use it:**
- **Payroll staff:** Can record dates, choose **New paper I-9** vs. **Supplement B on the prior form** on rehires, mark a new-hire report as **Mark as not reportable** (with reason), waive I-9 checklist tasks, and review overdue/short-separation rehires routed to Cornerstone.
- **Client managers** (when **Client checklists** is on): Can record details on client-owned tasks and include other client-owned eligible hires on the same manual submission. Cannot choose rehire I-9 form type, waive tasks, or mark a hire not reportable.
- **Client viewers** (when **Client checklists** is on): Read-only view.

**Default state:** **Off** (`hr.i9_dates` and `hr.new_hire_report`; both require **Staff checklists**).

**How to use Paper I-9 dates:**
1. Open the employee's **Pay setup** tab and click **Record details** on **Record paper I-9 Section 1** or **Record paper I-9 Section 2**.
2. For Section 1, enter **Section 1 completed on** and **Completed by**, then click **Save details**.
3. For Section 2, enter **First work day** (check **Employment is expected to last fewer than three business days** if applicable), **Section 2 completed on**, **Completed by**, optional **Next reverification due on (if applicable)**, and **Paper location (optional)**. For a rehire, pick **Paper form for this rehire** first (**Supplement B on the prior form** requires a recorded prior Section 2 completion within three years).
4. If a reverification date was entered, a **Record I-9 reverification** task tracks the **Reverified on** date.
5. Never type SSNs or identity document numbers in notes or paper location fields—the form rejects them.

**How to use Guam New-Hire Reporting:**
1. Click **Record details** on **Record Guam new-hire report**.
2. Under **Reporting action**, select **Save hire dates** to enter **First day reporting to work** and **First compensated day** (the earlier date sets the 20-day target), or choose **Record a manual submission** to log a report sent outside Payroll.
3. For a manual submission, select the **Channel** (**Mail**, **Fax**, **Electronic**, or **Other**), enter the postmark or transmission date, **Submitted by**, and **Evidence reference**. Tick any **Other employees on this same submission** if one batch covered multiple hires.
4. Once CSED responds, click **Record details**, choose **Record agency outcome**, and select **Accepted**, **Rejected**, or **Resubmit**. A **Rejected** or **Resubmit** outcome reopens the task.

**What it does NOT do:**
- Does **not** transmit new-hire reports to Guam CSED or submit I-9s to E-Verify or DHS.
- Does **not** store images or scans of Form I-9, passports, or ID cards—the employer keeps all paper forms.
- Uses a 3-calendar-day internal target for I-9 Section 2 (not a legal business-day calculation pending counsel confirmation).

---

### 4. Policies with Paper Sign-Offs

**What it's for:** Keeps a versioned register of company policies (such as an employee handbook, tip-pool policy, or food-safety rules), tracks which employees still need to sign on paper, and shows a per-version compliance report.

**Where it is:**
- **Company policy setup & compliance report:** Settings → **How this client runs** → **Modules** → click **Set up policies (not active yet)** (before turn-on) or **Open policies & compliance report** (once on or with history).
- **Per-employee sign-offs:** **Employees** → select an employee → **Pay setup** tab (staff) or employee overview (client, when **Client checklists** is on) → **Policies & paper acknowledgments** card.

**Who can see and use it:**
- **Managers, admins, and delegated client-management staff:** Can add policies (**Add policy**), publish new immutable versions (**Publish new version**), and **Archive** policies.
- **Accountants (payroll operations):** Can view policies, view the **Compliance report**, and record paper acknowledgments on employee records.
- **Client managers** (when `hr.policies` and `hr.checklists.client_view` are on): Can view policies and record paper sign-offs on client-owned policies. Cornerstone-owned policies show status only (no internal notes or staff names).
- **Client viewers** (when both switches are on): Read-only status view.

**Default state:** **Off** (`hr.policies`; requires **Staff checklists**). Staff can set up initial policies before turning the module on—nothing is sent or assigned to employees until **Policies** is turned on.

**How to use it:**
1. From **Modules**, open **Set up policies (not active yet)** (or **Open policies & compliance report** if already on).
2. Click **Add policy**. Enter **Policy title**, **Owner** (**Client** or **Cornerstone**), **Audience** (**All active employees**, **Hourly employees**, or **Salaried employees**), **Sign-off due (days)**, **Initial version label** (e.g., `v1`), **Effective date**, **Where the master policy copy is kept**, and **Summary**. Click **Save policy** (if not active yet) or **Publish policy** (if active).
3. When **Policies** is turned on, publishing a policy or a new version (with **Require employees in audience to sign this new version on paper** checked) creates acknowledgment tasks for covered employees.
4. When an employee signs on paper, open their record → **Policies & paper acknowledgments** → click **Record paper sign-off**, enter **Date signed on paper** and **Where the signed paper is kept**, and click **Save paper acknowledgment**.
5. On the company **Policies & paper acknowledgments** page, click **Compliance report** on any policy to see who is **Acknowledged** vs. **Pending** for each version.

**What it does NOT do:**
- Does **not** collect electronic signatures from employees or upload/store scanned policy PDFs.
- Policies are archive-only and cannot be deleted; published versions are immutable.

---

### 5. Credentials & Health Certificates

**What it's for:** Tracks printed issue and expiration dates, renewal history, verification, and upcoming expiry reminders for employee credentials—such as Guam DPHSS Ordinary Health Certificates, Food Safety Manager certificates, or trade licenses.

**Where it is:**
- **Company setup & overview:** Settings → **How this client runs** → **Modules** → click **Set up credential types (not active yet)** (required before turn-on) or **Open credential types & overview**.
- **Per-employee records:** **Employees** → select an employee → **Pay setup** tab (staff) or employee overview (client, when **Client checklists** is on) → **Credentials & health certificates** card.

**Who can see and use it:**
- **Managers, admins, and delegated client-management staff:** Can add and archive credential types.
- **Accountants (payroll operations):** Can view the overview and add, renew, verify, waive, or mark employee credentials inactive.
- **Client managers** (when `hr.credentials` and `hr.checklists.client_view` are on): Can view and manage client-owned credentials. Cornerstone-owned credentials show status only.
- **Client viewers** (when both switches are on): Read-only view.

**Default state:** **Off** (`hr.credentials`; requires **Staff checklists** and at least one active credential type).

**How to use it:**
1. Before turning on `hr.credentials`, open **Set up credential types (not active yet)** from **Modules**.
2. Click **Add credential type**. Enter the **Credential type name** (defaults to `DPHSS Ordinary Health Certificate`), **Category** (`Health certificate`, `License`, `Certification`, `Permit`, or `Other`), **Owner** (`Client` or `Cornerstone`), **Reminder days before expiry** (defaults to `30, 7, 0`), and optional **Renewal guidance (optional)**. Click **Save credential type**.
3. Return to **Modules** and turn on **Credentials**.
4. Open an employee's **Pay setup** tab → **Credentials & health certificates** → click **Add credential**.
5. Choose the **Credential type**, enter **Printed issued date**, **Printed expiration date (optional)**, **Certificate number last 4 (optional)**, and **Where the paper copy is kept**. Optionally link an existing file from the employee's Documents tab under **Link existing document (optional — no new upload)**, tick **Mark original certificate verified now** if you inspected the original, and click **Save credential**.
6. When a credential is renewed, click **Renew** on the existing row and click **Save renewal**. The prior certificate stays in history as **Replaced**. You can also click **Verify**, **Waive**, or **Mark inactive** (with a required reason).
7. A daily reminder check runs at 3:45 AM Guam time, creates renewal tasks, and sends digest alerts without employee names in the email body. Terminated employees are automatically excluded from reminders.

**What it does NOT do:**
- Never blocks payroll, even when a health certificate is expired.
- Does **not** upload new files (it only links existing non-archived files already on the Documents tab, and once linked that document link cannot be changed).
- Does **not** shift expiration dates for weekends or holidays—status (`Current`, `Expiring soon`, `Expired`) follows the exact printed date against Guam today.

---

### 6. Paper W-4 Summary (Read-Only, Printable)

**What it's for:** Gives staff (and optionally clients) a single, printable evidence sheet showing which effective-dated Form W-4 election applies on any chosen pay date, what payroll actually used, completeness hints, linked W-4 files, and a flag for 2026 exempt claims needing paper renewal by February 15, 2027.

**Where it is:**
- **Staff:** **Employees** → select a W-2 employee → **Pay setup** tab → **Paper W-4 summary** card.
- **Clients** (only when both **Paper W-4 summary** and **Client checklists** are on): **Employees** → select a W-2 employee → **Paper W-4 summary** card.

**Who can see and use it:**
- **All payroll staff:** Read-only view and print, including paper source references and internal notes.
- **Client managers and client viewers** (when both `hr.w4_summary` and `hr.checklists.client_view` are on): Read-only view and print. Internal staff references, change reasons, staff personal names, and staff-only documents are hidden from clients.

**Default state:** **Off** (`hr.w4_summary`). Turning it off hides the summary without deleting or changing any saved W-4 elections.

**How to use it:**
1. Open a W-2 employee's **Pay setup** tab and scroll to **Paper W-4 summary**.
2. By default, **Effective on pay date** uses the next open pay period's pay date (or Guam today). Change the date to check what payroll used on any past or future pay date.
3. Review the active election, any mismatch alerts (for example, if an election was entered after payroll ran, or if a run is **Calculated, not committed**), **Completeness hints**, and any **2027 exempt-status renewal** banner.
4. Use **Documents-tab W-4 files** to download linked W-4 files or click **Open Documents tab**.
5. Click **Print W-4 summary** (or **Print** on any row in **Election history**) to open the **Printable W-4 on file summary** dialog for printing or saving as PDF.

**What it does NOT do:**
- Completely read-only: does not edit W-4 elections, alter tax withholding calculations, or add a file upload flow.
- Does not apply to 1099 contractors.
- Exempt renewal detection relies on exempt status being noted on the record or $0 federal withholding on 2026 W-2 paychecks—always verify against the employee's signed paper Form W-4.

---

### 7. Remittance Due-Date Estimates (R1)

**What it's for:** Estimates the latest remittance date for non-tax employee withholdings (such as 401(k), insurance, or voluntary deductions) under Guam 22 GCA § 3217(b) (wage-due date plus 5 calendar days), shows 6-month liability posting coverage, and flags deductions that are not tracked in the Liability Center.

**Where it is:** **Checks & Payments** → **Payroll liability center** → expand **Due-date estimates**.

**Who can see and use it:**
- **Payroll staff only** (accountants, managers, admins).
- **Client users:** Cannot see this panel.

**Default state:** **Off** (`payroll.remittance_estimates`). Turning it on requires a confirmed pay schedule with an automatic payday, a written **Calendar-day counting approval**, and an earlier-term review (**No earlier term** or **Earlier term applies**) for each non-generic recipient in the last 90 days.

**How to use it:**
1. Open **Checks & Payments** and expand **Due-date estimates** inside **Payroll liability center**.
2. Check the 6-month posting coverage summary at the top and review **Deductions not tracked here** (any deductions listed there must be tracked outside Payroll).
3. Review each recipient row for its **Estimated latest date**, wage-delivery status, payment status, and any flags (such as **Estimated date passed** or **Your typed due date is later than the estimate**).
4. Pay attention to suppressed rows that require manual review: tax deposits (out of scope for R1), employer-only contributions, non-regular runs, possible final wages, generic child-support/garnishment payees (check each court order), or recipients where an earlier plan/carrier term applies.
5. Use **Previous** / **Next** to page through results (50 per page).

**What it does NOT do:**
- Read-only and informational: does not change existing Liability Center statuses, typed due dates, or legal deadlines.
- Does not estimate IRS or Guam DRT tax deposit dates yet (those belong to the upcoming **Tax deposit dates** module).
- Does not move money or schedule payments.

---

### 8. Remittance Payment & Wage-Delivery Recording (R2)

**What it's for:** Records who paid a payroll liability (Cornerstone, Client, or Other payer), the payment date, method, confirmation/reference number, verification level, and exact receipt breakdown across pay periods and categories. Also records when wages were made available to employees (**Attest wage delivery**).

**Where it is:** **Checks & Payments** → **Payroll liability center** (below the obligations table).

**Who can see and use it:**
- **Payroll staff only** (accountants, managers, admins).
- **Client users:** Cannot see or use this panel.

**Default state:** **Off** (`payroll.remittance_recording`). Turning it on requires recording the **Approved payer for each recipient** check in **Modules**.

**How to use it:**
1. To log a remittance payment, click **Record payment** in **Payroll liability center**.
2. Select the **Recipient**, **Payer** (**Cornerstone**, **Client**, or **Other payer**), **Payer name**, **Payment date**, **Total payment**, **Method**, **Confirmation number** / **Payment reference**, and **How was the payment date confirmed?** (**Reference only**, **Electronic confirmation**, or **Independently verified** with a **Verification source**).
3. If Cornerstone paid using an existing prepared check or payment in Payroll, pick it under **Payroll instrument on the receipt**.
4. Enter the recipient's breakdown under **Receipt breakdown by payroll and category**. Any amount that cannot be applied to open obligations stays **unapplied** for review. If unpaid prepared reservations differ from the receipt, you can select eligible ones and tick **Void the selected reservations if the proof differs** (checks that already have a print package prepared cannot be auto-replaced).
5. Click **Save payment evidence**. If the receipt looks like an already-recorded payment, Payroll warns you; confirming records it as unapplied until you verify it was a separate payment and apply it via **Correct evidence** (or remove it via **Withdraw proof**).
6. To fix a recorded entry, click **Correct evidence**. To remove unapplied proof that has no active allocations, click **Withdraw proof** and choose a reason (**Entered in error**, **Duplicate**, **Payment returned**, or **Not for this payroll period**)—this works even after `payroll.remittance_recording` is turned off.
7. When voiding a non-employee check in **Checks & Payments**, choose **What happened to the money?** (**Money stayed with the recipient (reallocate)** for electronic payments, or **Payment returned or never sent**).
8. To log when employees received wages for a pay period, click **Attest wage delivery**, choose the **Payroll**, **Wages available on** date, and **Evidence** (**Signed receipts**, **Client confirmation**, **Bank statement**, or **Other evidence**), then click **Save attestation**.

**What it does NOT do:**
- Does **not** initiate ACH transfers, wire payments, EFTPS deposits, or bank debits.
- Does **not** add client-paid or outside-Payroll checks to the Payroll check register or bank reconciliation.

---

## Part 2: Live Now for All Clients

### 9. 2027 Worksheet 1A Withholding Engine (Guarded Until Verified)

**What it's for:** Prepares Payroll for 2027+ federal/Guam income tax withholding using exact IRS Publication 15-T Worksheet 1A standard and Step 2(c) schedules, without changing 2026 tax calculations.

**Where it is:** Administration → **Tax Configuration**.

**Who can see and use it:**
- **Admins, org admins, and super admins:** Can view tax years, inspect both schedules, edit unsourced draft tables, and verify once the supported-year gate opens.
- **Accountants, managers, and clients:** Cannot access **Tax Configuration**.

**Default state:** **On** in code, but **2027 live payroll stays blocked** (`Withholding unavailable` / `Draft — payroll blocked`) until final 2027 IRS Publication 15-T tables are imported from a reviewed manifest and verified.

**How to use it (when final 2027 IRS tables are published):**
1. The platform administrator imports the final IRS PDF and reviewed JSON manifest using the manifest importer (which checks SHA-256 hashes and rejects unchanged 2026 tables unless explicitly confirmed).
2. Open Administration → **Tax Configuration** and select `2027`.
3. Expand each filing status (`single`, `married`, `head of household`) to compare **Standard schedule** and **Step 2(c) checkbox schedule** values against 2026, and verify the FICA rates and Worksheet 1A source/rule hashes.
4. Once Cornerstone signs off and the 2027 release switch is opened, enter the **Verification source note (required)** and click **Verify 2027 tax tables**.
5. Recalculate any existing 2027 draft pay runs before approval or commitment.

**What it does NOT do:**
- Does **not** allow editing imported 2027+ tables in the browser—changes to imported rules require a reviewed manifest re-import.
- Does **not** alter 2026 tax calculations or set 2027 401(k) retirement limits (retirement limits stay in their separate panel on **Tax Configuration**).

---

### 10. Form 941 Deposit Schedule Determination & Line 16

**What it's for:** Determines each client's Form 941 Line 16 deposit status (**Box 1**, **Box 2** monthly, or **Box 3 · Schedule B** semiweekly) from confirmed lookback evidence and $100,000 next-day trigger history, using actual check dates for quarterly reporting.

**Where it is:** **Reports** → **Quarterly Compliance Packet** → **Federal deposit determination · [year]** card (and the **Federal Form 941** card and **Quarterly Filing Workflow** below it).

**Who can see and use it:**
- **Payroll staff (filing review access):** Can enter and save lookback evidence (**Save for review**).
- **Managers, admins, and delegated client-management staff** (someone *other* than the person who last edited the evidence): Can click **Confirm saved schedule** or **Record second look**.
- **Super admins only:** Can confirm their own evidence if needed (**Confirm with override**, requiring a reason of at least 10 characters); doing so adds a **Needs a second look** badge until another eligible reviewer records a second look.
- **Client users:** Cannot edit or confirm determinations.

**Default state:** **On** now. Until a client's annual determination is confirmed, Form 941 leaves Line 16 as **Pending evidence** (blank on draft PDFs) unless an in-app payday independently reaches $100,000.

**How to use it:**
1. Open **Reports** → **Quarterly Compliance Packet**, pick the client, year, and quarter, and click **Open deposit evidence** in **Federal deposit determination · [year]**.
2. Choose **Lookback basis** (**Filed Forms 941**, **Form 944 lookback**, or **New employer**).
3. Enter the originally filed **Filed line 12 ($)** amounts and **Source reference** for the four lookback quarters (July 2024–June 2025 for 2026; July 2025–June 2026 for 2027), or the Form 944 line 9 / business start date as applicable.
4. Under **[prior year] next-day deposit obligation**, enter the **Earliest prior-year $100,000 trigger date** or tick **No next-day deposit obligation in [prior year]**, and enter **Prior-year source reference**.
5. Expand **Next-day trigger and prior-quarter overrides** if a current-year $100,000 trigger occurred or if the packet asks for a filed prior-quarter Line 12 amount.
6. Click **Save for review**.
7. A different manager or admin opens the saved determination and clicks **Confirm saved schedule**. (If a super admin used **Confirm with override**, another eligible manager/admin later opens it and clicks **Record second look** to clear the **Needs a second look** badge.)
8. When Line 16 resolves to **Box 3 · Schedule B**, click **Review Schedule B** and mark both Form 941 and Schedule B ready before recording filing evidence. For Q4, retain the signed worksheet reference, reviewed final Line 12, and Line 13 deposits on the federal filing task.

**What it does NOT do:**
- Does **not** file Form 941 or Schedule B electronically with the IRS—all federal PDFs are marked draft.
- Does **not** make EFTPS tax deposits.

---

### 11. W-2GU Box 12 Reviewed Tips (TP) & Qualified Overtime (TT)

**What it's for:** Lets staff review and record reporting-only 2026+ W-2GU Box 12 **TP** (qualified cash tips) and **TT** (FLSA-qualified overtime half-time premium) classifications for native paychecks and imported QuickBooks history, and blocks W-2 close-out and EFW2 file generation until every flagged item and Box 14b occupation code gap is resolved.

**Where it is:** **Year-End Filing** → select tax year `2026` (or later) → scroll to **Box 12 TP & TT classifications**.

**Who can see and use it:**
- **Payroll staff with filing review access** (accountants, managers, admins): Can enter, edit, and remove classifications, preview the CSV, and download the CSV.
- **Client users:** Cannot access **Year-End Filing**.

**Default state:** **On** for all 2026+ W-2 clients.

**How to use it:**
1. Open **Year-End Filing** for the client and year, and scroll to **Box 12 TP & TT classifications**.
2. Filter by **Needs review** to see employees with **Tips unreviewed**, **OT unreviewed**, **Wage vs tip correction needed**, or **Box 14b gap** badges.
3. Click **Enter review** (or **Edit review** / **Re-review** if the underlying payroll source changed) on a native paycheck or historical YTD balance row.
4. Enter verified **Box 12 TP — Cash tips ($)** (voluntary tips only—exclude mandatory service charges) and/or **Box 12 TT — Qualified OT ($)** (only the FLSA 0.5x half-time premium on >40-hour workweeks). Leave a field blank if not yet reviewed, or click **Set reviewed $0.00** for verified nonqualifying pay.
5. Choose the **Classification method** and enter an **Evidence reference** (5–2,000 characters, such as POS report or weekly time/rate worksheet). Click **Save classification**.
6. If mandatory service charges were booked in Box 7 tips, select the mandatory service charge method and enter `$0.00` for tips—Payroll keeps close-out blocked with **Wage vs tip correction needed** until a payroll correction or historical adjustment moves them out of Box 7.
7. If an employee has a **Box 14b gap**, update their tipped occupation code date ranges on their employee record so every tipped work period is covered (using `000` for nonqualifying periods).
8. Click **Preview CSV** or **Download CSV** to double-check annual TP, TT, and evidence totals before marking W-2s ready.

**What it does NOT do:**
- Never modifies committed paychecks, payroll taxes, or imported historical paychecks.
- Never auto-calculates TT from an earnings label or multiplier alone.
- Does **not** transmit W-2GUs or EFW2 files to SSA or Guam DRT.

---

### 12. Guam Wage-Law Warnings & Pay Schedule Payday Exceptions

**What it's for:**
- Warns staff when a regular pay run's payday is more than 7 calendar days after period end (Guam 22 GCA § 3201) or when an hourly rate, alternate rate, or salary equivalent falls below the Guam minimum wage effective at period end (excluding tips).
- Caps new pay-date offset schedules at 7 calendar days (unless a super admin approves a documented exception) and blocks new non-retirement pre-tax Section 125/benefit deduction setups.

**Where it is:**
- **Pay-period creation/edit & pay run:** **Pay Periods** → open a pay run → **Guam wage-law warnings** section (and unreviewed warnings inside the Commit dialog).
- **Employee pay rate edit:** **Employees** → edit employee (warns when a rate is below the Guam minimum wage on the pay-change date).
- **One-run adjustment warning:** Pay run → edit an employee row → adding a pre-tax deduction that looks like health/Section 125 insurance shows a tax-treatment warning.
- **Pay schedule & exceptions:** Settings → **Pay Schedule** (**Pay Schedule & Workweek**).

**Who can see and use it:**
- **Payroll staff:** Can see wage-law warnings on pay runs and record a review (**Record review** → **Review reason** → **Save review**).
- **Managers, admins, and delegated client-management staff:** Can update **Pay Schedule & Workweek** for offsets up to 7 calendar days (minimum 2 days for AIRE-connected clients).
- **Super admins only:** Can save a **Days after period end** offset of 8–31 days by entering a **Payday exception reason** and optional **Exception end date (optional)**.
- **Client managers:** See minimum-wage warnings when editing employee rates if client-managed; cannot approve payday exceptions.

**Default state:** **On** now. Existing legacy pay schedules (such as 15th and month-end) and existing legacy pre-tax deductions continue working, but new schedules cannot choose the retired 15th/month-end rule and new pre-tax setups are limited to retirement.

**How to use it:**
1. On a pay run showing **Guam wage-law warnings**, inspect each warning (late payday or rate below Guam minimum wage / missing weekly hours for salary).
2. Fix the pay date, rate, or salary weekly hours if it was a mistake, or click **Record review**, enter a **Review reason** (1–1,000 characters), and click **Save review**. Any unreviewed warnings also appear in the Commit confirmation dialog.
3. To set up or confirm a client's pay schedule, open Settings → **Pay Schedule**, select **Pay-date rule** (`Days after period ends` or `Manual pay date`), enter **Days after period end** (0–7 days, or 2–7 days if AIRE-connected), add **Confirmation source / notes**, and click **Confirm & save schedule**.
4. If a client requires an 8–31 day payday offset, a super admin enters **Payday exception reason** and optional **Exception end date (optional)**. Affected pay runs still display the late-payday warning with the exception reason.

**What it does NOT do:**
- Wage-law warnings are **non-blocking**—they never stop you from calculating, approving, or committing a pay run once reviewed.
- Does not change historical pay runs or retroactively disable existing legacy Section 125 deductions.

---

### 13. Overrides Report

**What it's for:** Gives managers and admins one cross-client report of exceptions, break-glass overrides, wage-warning reviews, payday exceptions, super-admin single-person deposit confirmations, readiness overrides, and payroll adjustments, with CSV export.

**Where it is:** **Reports** → click **Overrides** (below the report catalog).

**Who can see and use it:**
- **Managers, admins, org admins, super admins, and accountants with delegated Client management access:** Can view and export rows for clients they can access. Break-glass reasons and audit-log links require audit history access.
- **Plain accountants (without Client management) and client users:** Cannot access this report.

**Default state:** **On** now. Defaults to the last 90 days in Guam time (ChST) and supports date windows up to 2 years.

**How to use it:**
1. Open **Reports** and click **Overrides**.
2. Filter by **Client**, **Type**, **Status** (such as items needing a second look), **From (ChST)**, and **Through (ChST)**. Tick **Include practice clients** only if you want demo and practice clients included.
3. Click **Open record** on any row to jump directly to the underlying pay run, schedule, employee, or Form 941 determination.
4. Click **Export CSV** to download the filtered report (exports are audited and SSN-like patterns are masked).

**What it does NOT do:**
- Read-only reporting view: you cannot approve, edit, or delete overrides from this page (use **Open record** to take action on the source screen).

---

### 14. Pay-Change Start-Date Timing & Stale-Payroll Flag

**What it's for:** Prevents a pay raise from silently missing an open payroll when someone saves a rate change using today's date, and blocks approving or committing a calculated pay run until stale paychecks are recalculated.

**Where it is:**
- **Editing a pay rate:** **Employees** → select an employee → edit pay rate → **When does this pay change take effect?** section.
- **Flagged pay run:** **Pay Periods** → open a calculated or approved pay run → **Recalculate payroll — employee details changed after calculation** banner, employee rate details, and the **Recalculate** button (primary header button when stale, and inside **More payroll actions**).

**Who can see and use it:**
- **Payroll staff** and **client managers** (on client-managed companies) see the pay-change timing prompt when editing rates.
- **Payroll staff** see the stale-payroll banner and recalculate the pay run.

**Default state:** **On** now.

**How to use it:**
1. When changing an employee's pay rate, check **When does this pay change take effect?**—it shows the old and new rate and names the next open payroll and its pay date.
2. Choose **Start with the [period] payroll (paid [date])**, **Today ([date])**, or **Start with a later payroll / pick a date**, and enter **Reason for this pay change**.
3. If your chosen date would skip an open or calculated payroll, an amber box names the affected payroll and asks whether to start with that payroll instead. Click **Use [date]** to include that payroll, or **Keep [date]** to confirm that the earlier payroll stays at the old rate, then save.
4. If a pay change affects an already-calculated run, open the run: **Approve** is disabled and **Recalculate** becomes the primary action beside it (also available in **More payroll actions**). Click **Recalculate** so the paychecks pick up the updated rate (saved aggregate hours are preserved unless you edit them).
5. If a pay change takes effect *after* the open period ends, the run lists that upcoming rate change so reviewers can see why the current run still uses the prior rate.

**What it does NOT do:**
- Does **not** prorate mid-period pay raises—each payroll uses the rate in effect on the pay period end date.
- Does **not** alter approved or committed pay runs (approved runs must be unapproved before recalculating).

---

### 15. Live Activity & Safe-to-Deploy Check

**What it's for:** Shows admins who is currently signed in, what payroll or import work is mid-flight across clients, 30-day usage trends, and (for super admins) whether it is quiet enough to deploy updates or run maintenance.

**Where it is:** Administration → **Live Activity**.

**Who can see and use it:**
- **Org admins and admins:** Can see **Who's online now**, **Uncommitted pay runs**, **Mid-flight tasks**, **Awaiting review**, and 30-day usage scoped to their own organization.
- **Super admins:** See platform-wide activity, **Background jobs & mid-flight tasks**, and the **Safe to deploy?** panel (**Looks quiet**, **Use caution**, or **Not yet**) with Guam time, AIRE active-hours awareness (5:00 AM–8:00 PM ChST), and the copyable `GET /admin/activity/deploy_readiness` endpoint.
- **Managers, accountants, client users, and view-as sessions:** Cannot access this page.

**Default state:** **On** now. Auto-refreshes every 30 seconds while the browser tab is visible.

**How to use it:**
1. Open Administration → **Live Activity**.
2. Use **Auto-refresh on** / **Auto-refresh off** or click **Refresh** for an immediate check.
3. Under **Who's online now**, switch between `5m`, `15m`, and `60m` windows and filter by **All**, **Staff**, or **Clients**.
4. Review **Uncommitted pay runs** (click **Open run** to jump to a run), **Background jobs & mid-flight tasks**, and **Awaiting review**.
5. Scroll to the 30-day usage section and toggle between **Chart** and **Table** views if needed.
6. Before a deployment or maintenance window, super admins check the **Safe to deploy?** verdict (or poll the deploy-readiness URL via **Copy URL**). If a refresh fails, the panel switches to **Stale** so an old verdict is never relied on.

**What it does NOT do:**
- Does **not** capture form inputs, keystrokes, search terms, employee names, SSNs, pay amounts, or session recordings—only allowlisted app area labels and client context.
- Does **not** pause or stop running jobs or block users from signing in.

---

### 16. Built-In Holiday Calendar (Background Service)

A built-in 2026–2027 holiday calendar (`BusinessCalendar`) also shipped tonight covering U.S. federal holidays, Government of Guam legal holidays, and IRS/D.C. employment tax deposit holidays. It has no screen of its own yet; it provides the verified holiday tables for upcoming tax deposit date features and will be extended to 2028 during 2027.
