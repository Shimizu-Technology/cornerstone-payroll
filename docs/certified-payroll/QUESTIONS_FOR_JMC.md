# Certified Payroll — Questions for the JMC Call

**Who:** JMC operations and payroll, the Cornerstone payroll bureau lead, and product/engineering.
**Why:** Most of the module is being built now on demo data (see [BUILD_PLAN.md](BUILD_PLAN.md)). These answers decide what gets built first, a few export formats, and how JMC is set up. Nothing here stops the foundations.

Question IDs are stable; [BUILD_PLAN.md §8](BUILD_PLAN.md#8-mapping-questions-to-slices) maps each one to the slices it blocks or reorders.

---

## Top 10 for the call

| # | ID | Question | What it decides |
|---|---|---|---|
| 1 | **Q4** | For each prime or agency, how do you submit certified payrolls: WH-347 PDF, LCPtracker, eMars, an RMS attachment, or the prime's own spreadsheet? Do any require "No Work Performed" reports in idle weeks? | **Blocks** the portal templates (CP-2.3). Sets each project's submission channel. |
| 2 | **Q13** | Walk us through a real daily field ticket: what's on it, who fills it out, and does the prime's superintendent sign it? | **Blocks** field tickets (CP-2.6): crew report, extra-work ticket, or both. |
| 3 | **Q8** | How often does one worker split a day or week across two projects or two trades? | Whether phone/kiosk mid-shift switching (CP-2.7) comes early, and whether any worker has an advance "rate in effect" overtime agreement. |
| 4 | **Q12** | How do crews record time today (time clock, phone, foreman sheets)? Any sites without reliable cell signal? | Whether JMC starts on manual/CSV hours (CP-1.1) or the native clock (CP-1.2). |
| 5 | **Q3** | What mix of projects do you run: federal military, other federal or federally assisted, Government of Guam (DOA Form 295 / WD 2015-5693, or 5 GCA Ch. 55), private? | Whether the GovGuam invoice certification (CP-2.4) comes early; which wage regimes each project carries. |
| 6 | **Q9** | When a wage determination includes fringes, do you pay them as cash on the check, into benefit plans (health, 401(k), vacation), or a mix? | Cash in lieu ships first. Plans move Phase 3 forward. |
| 7 | **Q2** | Do you employ H-2B workers now, or plan to in the next 12 months? | Whether the Guam H-2B pack (Phase 4) moves up. |
| 8 | **B1** | Which weekly steps will JMC's own payroll operator do in the client portal, and which will bureau staff do (time approval, WD updates, pay run, WH-347, portal upload, tax filings)? | **Blocks** client-portal screens and release (CP-5.3). Sets roles. |
| 9 | **Q16** | Which contracts will still be open at switchover, what certified payroll number is each on, and what history must carry over? | **Blocks** historical carry-over (CP-5.1). Sets starting sequence numbers. |
| 10 | **Q17** *(new)* | Are any foremen or supervisors paid salary while also doing hands-on work on covered sites? | Whether salaried workers on covered work need a full calculation path or the default blocker is enough (SR-16). |

## Documents to ask for

Redacted or sample copies are fine; we replace names and IDs before anything enters the repo.

1. Two recent weekly certified payrolls (WH-347 PDFs and/or portal upload files), ideally one week where a worker splits projects or trades. Used for golden tests and the parallel-run bar. **Blocks** CP-2.3 and CP-5.2.
2. One daily field ticket, filled in or blank. **Blocks** CP-2.6.
3. One or two active wage determinations and the list of trade classifications used on site. Used for demo data and JMC setup.

---

## Remaining questions (if time allows)

**Signing and pay schedule**
- **Q5.** Who signs the weekly Statement of Compliance, and do your primes accept electronic signatures or require wet ink? *(Sets the default signing path; both are built.)*
- **Q14.** What is your workweek (for example Monday–Sunday) and payday? Are any GovGuam-only jobs paid biweekly or semimonthly? *(Configuration; weekly pay is required on federal and Ch. 55 work.)*
- **Q18** *(new)*. Do workers on prevailing-wage jobs get paid holidays or PTO, and at what rate? *(Holiday handling; SR-17.)*

**Projects and rates**
- **Q6.** How many prevailing-wage contracts run at once, and how often do WD modifications arrive? *(Configuration.)*
- **Q7.** Have you needed a missing-trade conformance (SF-1444) or retroactive back pay after award? *(Reorders CP-2.5.)*
- **Q19** *(new)*. When a worker has a field rate that differs from their shop rate (for example $22 on a job versus $15 in the shop), how is that rate agreed and recorded for each job: offer letter, union scale, per project, per trade? *(Decides how certified hours pick the worker's base rate; until it's recorded, hours with more than one possible rate can't be calculated. CALCULATION_DESIGN.md §1.5.)*

**Deductions and apprentices**
- **Q10.** What do you deduct besides taxes (health, 401(k), loans or advances, uniforms, tools, housing, garnishments)? Do any loans or advances carry interest or fees, and do you hold signed authorizations? *(Classifies deductions for the Copeland Act check, CP-1.4b; unclassified deductions block covered paychecks until classified.)*
- **Q11.** Do you employ registered apprentices? *(Reorders CP-3.4 and CP-3.5.)*

**Today's process and size**
- **Q1.** How many employees in a typical and a peak week, and how many sites or crews at once? *(Rollout size.)*
- **Q15.** Walk through how payroll and certified payroll run today: which software and add-ons, what gets retyped, hours per week, yearly cost. *(Cutover plan and pricing inputs.)*

## For the bureau lead

- **B2.** Confirm a JMC officer or payroll supervisor (not bureau staff, unless documented as JMC's agent) signs the Statement of Compliance, and the service agreement says so. *(Blocks release.)*
- **B3.** Share the bureau's current WH-347 copy. Engineering verifies the January 2025 edition against the DOL original anyway (CP-1.6).
- **B4.** Who enters and checks new WD revisions: JMC or bureau staff? *(Permissions.)*
- **B5.** How many consecutive weekly parallel runs must match to the cent before cutover? *(Blocks CP-5.2.)*
- **B6.** Packaging and bureau fee for certified payroll. *(Commercial; kept out of the repo.)*
- **B7.** Do other construction prospects need GovGuam reports, apprentices, fringe plans or H-2B reporting soon? *(Reorders Phases 2–4.)*
