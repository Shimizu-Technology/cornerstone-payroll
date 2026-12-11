# Certified Payroll Requirements Call — Question List (JMC & Payroll Bureau)

**Purpose:** Practical walkthrough guide for the discovery call between the **JMC operations/payroll team**, the **Cornerstone payroll bureau lead**, and product/engineering. Every answer feeds directly into Phase 1 scoping and module configuration — no code assumptions are locked before this call.

**Top-priority items** (marked `[Priority]` below): the 3 sample documents plus questions **Q2, Q4, Q8, Q13, Q15, and B1** determine what must ship in Phase 1 versus later phases.

---

## Part 1: Three Documents to Collect Before or At the Call `[Priority]`

Request redacted or representative copies of:
1. **Two recent weekly certified payroll reports** (WH-347 PDFs and/or portal upload spreadsheets exported from QuickBooks Enterprise) — ideally one week with a worker splitting across two projects or trades.
2. **One real daily field ticket** (completed or blank template) showing every field currently filled out and who signs it.
3. **One or two active contract Wage Determinations** (for example, `GU20260001` vs. NDAA `GU20260002` / `GU20260010`, or **USDOL WD `2015-5693`** attached to a GovGuam DOA Form 295 contract) plus the list of trade classifications JMC actually uses on site.

---

## Part 2: Questions for the JMC Operations & Payroll Team

### A. Crews, Headcount & H-2B Workforce
- **Q1. How many employees do you pay in a typical week (and at peak), and how many active job sites or crews run at the same time?**  
  *Why it matters:* Sizes phone/kiosk clock rollout, crew-level review tools, and pricing tier.
- **Q2. `[Priority]` Do you employ any H-2B workers today, or plan to within the next 12 months?**  
  *Why it matters:* If yes, Guam H-2B rules (highest-of-DBA-or-CCPWR wage floor, `22 GCA § 3106` local wage parity, GDOL approved-site/trade locks, `$80/wk` board-and-lodging deduction gate, and the monthly GDOL Workplace Report due by the 7th) move up in priority. If no, `payroll.certified_payroll.h2b_guam` stays switched off for Phase 1.

### B. Prime Contractors, Agencies & Submission Portals
- **Q3. `[Priority]` What mix of projects do you run — federal military (e.g., NAVFAC Marianas / USACE), other federal/federally assisted, Government of Guam construction (including GSA/DPW bids carrying DOA Form 295 / `5 GCA §§ 5801–5805` with USDOL WD `2015-5693`, `5 GCA Ch. 55`, or layered federal + GovGuam clauses), and private commercial?**  
  *Why it matters:* Real GovGuam construction solicitations (for example, June 2026 GSA IFB `GSA-031-26`) use DOA Form 295 (`5 GCA §§ 5801–5805` + WD `2015-5693` + 10 paid holidays + invoice certifications) rather than a GDOL Chapter 55 schedule, and federally assisted GovGuam jobs can layer both federal and local rules. Confirms which layered project regimes and mixed public/private week splits are needed on day one.
- **Q4. `[Priority]` For each prime contractor or agency, how must certified payrolls be submitted — paper/PDF Form WH-347, LCPtracker upload, eMars, RMS attachment, or a prime-specific spreadsheet?**  
  *Why it matters:* Decides whether Phase 1 requires only Form WH-347 PDF (Rev. Jan 2025, exp. `01/31/2028`), an LCPtracker code-mapped CSV/Excel export, or both — and whether primes require **"No Work Performed"** statements during idle weeks.
- **Q5. Who is authorized to sign the weekly Statement of Compliance, and do your primes accept authenticated electronic signatures or require wet ink?**  
  *Why it matters:* Sets signer user roles and MFA e-signature vs. wet-sign download defaults (under `29 CFR 5.5`, scanned/pasted signature images are not valid e-signatures).

### C. Projects, Wage Determinations & Trade Splits
- **Q6. How many active prevailing-wage contracts do you run concurrently, and how often do new projects or option-year/modification WD updates arrive?**  
  *Why it matters:* Confirms how frequently operators add projects and mid-contract WD revisions (`29 CFR 1.6(c)(2)(iii)`).
- **Q7. Have you ever needed a missing-trade conformance (`SF-1444`) or retroactive back-pay adjustment after award (for example, Laborers on a non-NDAA `GU20260001` contract, which lists no Laborer classification)?**  
  *Why it matters:* Confirms whether retroactive conformance workflows belong in Phase 2 or later.
- **Q8. `[Priority]` How often does one worker split a single week — or a single workday — across two projects, or across two trade classifications (for example, Laborer in the morning and Equipment Operator in the afternoon)?**  
  *Why it matters:* Determines how prominent mid-shift project/trade switching (`timekeeping_work_lines`) must be on the phone/kiosk clock, and confirms whether mixed-rate overtime uses the default **weighted-average regular rate** (`29 CFR 778.115`) or a documented advance **rate-in-effect** agreement (`29 U.S.C. 207(g)(2)`).

### D. Fringe Benefits, Deductions & Apprentices
- **Q9. When a Wage Determination includes fringe benefits, do you pay them as cash in the paycheck ("cash in lieu"), contribute to bona fide benefit plans (health insurance, 401(k), funded vacation), or use a mix?**  
  *Why it matters:* Cash-in-lieu ships in Phase 1 (excluded from the `0.5×` OT multiplier per `29 CFR 5.32`). Funded/unfunded plans require annualization across all private + DBRA hours (Phase 3) and DOL approval for unfunded plans.
- **Q10. What payroll deductions do you withhold besides taxes (health insurance, 401(k), employee loans/advances, uniforms, tools, housing/meals, garnishments)?**  
  *Why it matters:* Identifies Copeland Act (`29 CFR 3.5` vs. `3.6`) and Guam written-authorization (`22 GCA § 3204`) checks needed before go-live.
- **Q11. Do you employ any registered apprentices (for example, through a DOL OA-registered program on Guam)?**  
  *Why it matters:* Decides whether `payroll.certified_payroll.apprentices` (step rates, 90-day probation tracking, daily job-site ratios) is needed early or deferred to Phase 3.

### E. Time Clock, Connectivity & Daily Field Tickets
- **Q12. How do crews record time today (dedicated time clock hardware, phone app, foreman paper sheets), and do crews work inside base/job-site dead zones without reliable cellular data?**  
  *Why it matters:* Determines phone vs. shared kiosk vs. foreman-entry rollout and offline resilience requirements.
- **Q13. `[Priority]` Walking through your real daily field ticket: what is on it (crew hours by trade, work performed, weather, equipment, materials), who fills it out, and does the prime contractor's superintendent sign it on site?**  
  *Why it matters:* Clarifies whether "automated daily field tickets" means a **Daily Crew Report** (feeding payroll & WH-347 audit backup), a **T&M Extra-Work Ticket** (for change-order billing with prime sign-off), or both.

### F. Pay Schedule, QuickBooks Process & Cutover
- **Q14. What is your legal workweek (for example, Monday–Sunday or Sunday–Saturday) and what day is payday?**  
  *Why it matters:* Confirms weekly cutoff timing against Guam's 7-day payday rule (`22 GCA § 3201`) and the federal 7-day post-payday certified payroll deadline (`29 CFR 3.4(a)`).
- **Q15. `[Priority]` Walk through how weekly payroll and certified payroll run today in QuickBooks Enterprise: which add-ons (if any) are used, what gets retyped by hand, how many hours it takes each week, and roughly what QuickBooks + add-ons cost per year?**  
  *Why it matters:* Identifies the highest-friction manual steps to eliminate and anchors fair software/service pricing.
- **Q16. Which active federal contracts will still be open when you switch over, and what payroll sequence numbers and YTD/historical records must carry over?**  
  *Why it matters:* Plans YTD W-2GU continuity, mid-project sequential WH-347 numbering (`next_payroll_sequence_number`), and access to prior records for the 3-year post-prime-completion / 6-year GDOL retention window.

---

## Part 3: Questions for the Cornerstone Payroll Bureau Lead

These settle the operating boundary between the **client** and the **Cornerstone payroll bureau**, plus rollout and commercial readiness:

- **B1. `[Priority]` Operating model split:** Which weekly steps will JMC's incoming payroll operator handle in the client portal versus what Cornerstone bureau staff will review, run, or file (timecard approval, WD setup/updates, pay run calculation, WH-347 generation, portal upload, tax deposits/quarterly returns)?
- **B2. Statement of Compliance signing responsibility:** Confirm that an authorized officer or payroll supervisor **at JMC** (not an outside bureau staff member, unless explicitly authorized as an agent who pays/supervises payment under `29 CFR 5.5(a)(3)(ii)(C)`) will execute the Statement of Compliance e-signature, and that the service agreement spells out liability clearly.
- **B3. Official WH-347 template verification:** Confirm the bureau's current reference WH-347 PDF matches **OMB 1235-0008, Rev. January 2025, exp. `01/31/2028`** (not older `09/30/2026` editions missing the `Final` checkbox, WD number/mod field, apprentice level, and Columns 6B/6C), and share a copy so engineering can verify exact printed column headers (6B/6C weekly totals) and Statement of Compliance Box 5 wording before locking PDF coordinates.
- **B4. Wage Determination maintenance ownership:** When a contract receives a SAM.gov modification, option exercise, IDIQ anniversary update, or GovGuam renewal WD update, who enters and verifies the new WD revision in Cornerstone (client project manager vs. bureau staff)?
- **B5. Parallel-run acceptance bar:** How many consecutive weekly parallel runs against QuickBooks Enterprise should match to the penny (gross, weighted OT, cash fringe, taxes, net pay, and WH-347 totals) before JMC cuts over?
- **B6. Commercial packaging & pricing inputs:** Should Certified Payroll be offered as a standalone company add-on (`company.certified_payroll`) priced per company + active worker/project tier, and what bureau service fee (if any) applies for managed certified payroll review? *(Keep commercial pricing decisions out of code; track separately in firm pricing docs.)*
- **B7. Broader Guam construction pipeline:** Beyond JMC, do other prospective construction clients (for example, through local contractor associations or trade schools) have immediate needs for GovGuam DOA Form 295 (`5 GCA §§ 5801–5805` / WD `2015-5693`) or `5 GCA Ch. 55` reports, registered apprentices, funded fringe plans, or H-2B monthly reporting? That informs the sequencing of Phases 2–4 after Phase 1 launches.
