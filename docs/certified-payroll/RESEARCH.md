# Certified Payroll & Prevailing Wage Research (Federal + Guam)

**Date:** December 11, 2026  
**Scope:** Federal Davis-Bacon and Related Acts (DBRA), 29 CFR Parts 1/3/5, Form WH-347 (2023–2026), CWHSSA overtime, Government of Guam prevailing wage rules, Guam H-2B interaction, and commercial construction payroll patterns.  
**Status:** Research reference for product design. Not legal advice. Open legal or agency-specific edge cases are tracked in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) so implementation ships configurable without blocking on external review.

## Confidence & Source Legend

Every finding below carries an explicit confidence level:

- **High (`[Primary]`)**: Verified directly against the statute, regulation (eCFR / Cornell LII / Guam Code Annotated), official agency PDF, or official `.gov` notice.
- **Medium-High (`[Primary, via search]`)**: Official `.gov` page, SAM.gov wage determination, or DOL release verified via search snippets where automated script fetches are blocked or require an interactive browser session.
- **Medium (`[Secondary]`)**: Legal trackers, industry association summaries, or vendor documentation; confirm against contract clauses or primary agency records before locking hard-coded rules.
- **Unverified / Contract-Specific (`[Confirm per contract]`)**: Varies by prime contractor, contracting agency, or contract modification and must remain configurable per project.

---

## 1. Federal Framework: Davis-Bacon and Related Acts (DBRA)

### 1.1 Statutory Scope & Thresholds
- **Davis-Bacon Act (40 U.S.C. §§ 3141–3148; 29 CFR 3.3(c)):** Applies to federal and federally assisted construction, alteration, or repair contracts (including painting and decorating) exceeding **$2,000**. Requires payment of locally prevailing basic hourly wages and bona fide fringe benefits to all laborers and mechanics employed directly on the site of the work, unconditionally and at least once a week. — **High (`[Primary]`)**
- **Contract Work Hours and Safety Standards Act (CWHSSA, 40 U.S.C. § 3702; 29 CFR 5.5(b)):** Applies to federal and federally assisted construction contracts exceeding **$100,000**. Requires 1.5× basic rate overtime for hours over 40 in a workweek for all laborers and mechanics, explicitly including **watchpersons and guards**. — **High (`[Primary]`)**
- **Copeland "Anti-Kickback" Act (40 U.S.C. § 3145; 29 CFR Part 3):** Requires weekly certified payroll statements and strictly limits payroll deductions so workers receive full wages earned without kickbacks or unauthorized rebates. — **High (`[Primary]`)**

### 1.2 29 CFR Parts 1, 3, and 5 — Core Operating Rules

#### Part 1: Wage Determinations & Mid-Contract Updates (29 CFR § 1.6)
- **Agency selection, not contractor choice:** The contracting agency selects the applicable general or project Wage Determination (WD) and incorporates the exact WD number and modification into the solicitation and prime contract. Prime contractors flow the WD down to every subcontractor. — **High (`[Primary]`)**
- **Standard lock rules (29 CFR 1.6(c)):** On a discrete, fixed-project contract, the WD generally locks at bid opening (subject to the 10-day rule before bid opening and the 90-day award window after bid opening) and governs for the life of that contract. — **High (`[Primary]`)**
- **Mandatory mid-contract WD updates (29 CFR 1.6(c)(2)(iii), 2023 Final Rule):** A revised WD **must** be incorporated after award in three situations:
  1. **Out-of-scope modifications / change orders:** When a contract is modified to add substantial construction work outside the general scope of the original contract.
  2. **Exercised options:** When the agency exercises an option to extend the contract term.
  3. **Annual anniversary updates (IDIQ / indefinite-duration / on-call contracts):** Contracts not tied to completion of a single fixed project must incorporate the latest WD on each contract anniversary date (and any qualifying modification/option resets the anniversary date).
  - *System impact:* A single project cannot store one static WD rate table; it must support **effective-dated WD revisions**. — **High (`[Primary]`)**

#### Part 3: Weekly Submissions, Privacy Split, and Copeland Act Deductions (29 CFR §§ 3.3–3.6)
- **Weekly deadline (29 CFR 3.4(a)):** Contractors and subcontractors must submit weekly certified payrolls **within 7 days after the regular payment date** of the payroll period for every week in which covered contract work is performed. — **High (`[Primary]`)**
- **Prime-to-subcontractor chain (29 CFR 5.5(a)(3)(ii)(A)):** The prime contractor is legally responsible for submitting certified payrolls for all subcontractors. In practice, subcontractors submit to the prime (or the prime's compliance portal), which reviews and forwards to the agency. — **High (`[Primary]`)**
- **Privacy split — internal basic records vs. weekly transmittal (29 CFR 3.4(b); 5.5(a)(3)(i)(B), (ii)(B)):**
  - *Internal basic records* must maintain each worker's full name, full SSN, last known address, **telephone number, and email address** (phone and email were added by the 2023 Final Rule).
  - *Weekly certified payrolls* transmitted to the agency **must omit** full SSNs, home addresses, phone numbers, and email addresses, using only an individual identifying number (such as the last 4 digits of the SSN). Primes may still collect full SSNs and contact data from subcontractors for the prime's own compliance records, outside the weekly agency transmittal. — **High (`[Primary]`)**
- **Permissible deductions without DOL approval (29 CFR 3.5):** Legal tax/FICA withholdings; bona fide wage prepayments; court-ordered garnishments/child support (not favoring the employer); voluntary employee-authorized benefit/insurance/retirement contributions with no employer profit or kickback; ordinary union dues under CBA/written consent; customary board/lodging/facilities meeting regulatory rules; savings bonds/credit union shares; and non-profit employee loan/advance repayments. — **High (`[Primary]`)**
- **Deductions requiring prior Secretary of Labor approval (29 CFR 3.6):** Any other deduction (for example, tool purchases, non-exempt uniform/gear deductions, or unusual employer charges) requires prior written DOL approval confirming: (1) zero direct or indirect employer profit/benefit, (2) lawful deduction, (3) advance voluntary written consent (not a condition of employment) or CBA provision, and (4) convenience/interest of the employee. — **High (`[Primary]`)**

#### Part 5: 2023 Final Rule & 2024–2026 Legal/Regulatory Changes
The August 23, 2023 Final Rule (88 FR 57526, effective October 23, 2023) enacted durable changes that remain active in 2026, alongside key 2024–2026 developments:

1. **Active 2023 Final Rule provisions (`29 CFR Parts 1, 3, 5`):**
   - Worker phone and email required in internal basic records (`5.5(a)(3)(i)(B)`). — **High (`[Primary]`)**
   - Contracts, subcontracts, bids, proposals, amendments, modifications, and extensions added to the 3-year post-prime-completion retention mandate, backed by an **evidence-preclusion sanction** barring non-produced records in administrative proceedings (`5.5(a)(3)(i), (iii), (iv)(B)`). — **High (`[Primary]`)**
   - Codified fringe benefit annualization, 500-hour DCPP safe harbor, apprenticeship fringe limits, and prohibition on crediting contractor administrative/compliance expenses (`5.25(c)`, `5.29(g)`, `5.33`). — **High (`[Primary]`)**
   - Mid-contract WD updates for options, change orders, and annual IDIQ anniversaries (`1.6(c)(2)(iii)`). — **High (`[Primary]`)**
   - Apprentice locality reciprocity/portability (`5.5(a)(4)(i)(D)`) and removal of the legacy standalone trainee exception. — **High (`[Primary]`)**
   - Electronic signature and electronic submission portal rules explicitly codified (`3.3(b)`, `5.5(a)(3)(ii)(A), (E)`). — **High (`[Primary]`)**
   - Stronger enforcement: mandatory interest on back wages (`5.5(a)(1)(vi)`), cross-withholding across other federal contracts held by the same prime plus DOL priority over sureties/Prompt Payment Act (`5.5(a)(2)`), and an anti-retaliation clause (`5.5(a)(11)`). — **High (`[Primary]`)**
2. ***Associated General Contractors of America (AGC) v. U.S. DOL* (N.D. Tex. No. 5:23-CV-272-H):**
   - On **June 24, 2024**, the court issued a **nationwide preliminary injunction** blocking three 2023 rule provisions: (a) "operation of law" incorporation when a contracting agency omits DBA clauses (`29 CFR 5.5(e)`), (b) the tightened material-supplier definition (`29 CFR 5.2`), and (c) expanded coverage of delivery truck drivers' on-site time beyond *de minimis* (`29 CFR 5.2`). — **High (`[Primary]` via DOL.gov notice)**
   - Following a 2025 litigation stay requested by DOL and DOL's subsequent decision not to oppose AGC's motion, the court entered **final judgment in June 2026 permanently vacating** those three provisions nationwide. The rest of the 2023 Final Rule remains in force. *(Note: eCFR text may continue displaying printed 5.5(e)/5.2 wording until formally removed via rulemaking, but DOL cannot enforce those three vacated provisions.)* — **Medium (`[Secondary]` — AGC, Construction Dive, KTS Law, PacerMonitor; confirm docket order directly if a project involves delivery-driver or omitted-clause disputes)**
3. **Revocation of Executive Order 14026 & Non-Applicability of EO 13658 on Guam:**
   - On **March 14, 2025**, **EO 14236** revoked EO 14026 (which had imposed a $17.75/hr federal contractor minimum wage floor for 2025). DOL ceased enforcing EO 14026 and 29 CFR Part 23. — **Medium-High (`[Primary, via search]` — DOL.gov)**
   - **EO 13658 does not apply to Guam:** Under **29 CFR §§ 10.2 and 10.3(c)**, the geographic scope of EO 13658 is limited to the **50 States and the District of Columbia** — U.S. territories including Guam are excluded. — **High (`[Primary]` — 29 CFR 10.2)**
   - *Guam impact:* Several Guam Davis-Bacon classifications sit below $17.75/hr (for example, `GU20260002` Common Laborer at `$12.58/hr` and `GU20260010` Common Laborer at `$11.45/hr`). With EO 14026 revoked and EO 13658 inapplicable to Guam, the governing federal floor is the contract's WD rate (subject to Guam's higher H-2B CCPWR + local wage parity when H-2B workers are employed, or any layered GovGuam regime).
4. **CWHSSA Liquidated Damages Inflation Adjustment:**
   - Increased from $32 to **$33 per calendar day per affected worker** effective January 15, 2025 (90 FR 1859; 29 CFR 5.5(b)(2) & 5.8(a)). Verify each January whether DOL publishes a subsequent Federal Civil Penalties Inflation Adjustment Act update. — **High (`[Primary]`)**

---

### 1.3 Form WH-347 (2023–2026 Revisions & Electronic Fillable Tool)

Form WH-347 is **optional** (29 CFR 3.3(b)), but any alternative payroll report must supply all required weekly data elements and reproduce the exact Statement of Compliance text.

- **Current edition (2025–2028):** **OMB Control No. 1235-0008**, **Revised January 2025**, **Expiration Date: 01/31/2028** (superseding legacy copies carrying `09/30/2026` or earlier expirations). — **Medium-High (`[Primary, via search]` — DOL.gov)**
- **Electronic/online version (launched December 16, 2025):** DOL WHD released an **online fillable Form WH-347** (`dol.gov/agencies/whd/forms/wh347-web`) and an **Annotated Guide PDF** (`wh347-annotated-guide.pdf`). The DOL web tool runs client-side in the browser with basic sum math and PDF print/save, but it does **not** store project/worker master data, validate Wage Determinations, annualize fringes, bulk-import CSVs, or execute an authenticated electronic signature. It does **not** replace agency portals (like LCPtracker) or a payroll system's WH-347 generator. — **Medium-High (`[Primary, via search]` — DOL.gov)**
- **Key fields on the January 2025 (exp. 01/31/2028) layout:**
  - *Header:* **"Final Certified Payroll"** checkbox (new); Prime Contractor vs. Subcontractor indicator; Business Name & Address; Project Name, Project/Contract Number, and Project Location; **Wage Determination Number (and revision/mod)** (new); Certified Payroll Number (sequential per project); Week Ending Date.
  - *Worker rows (one row per worker per classification on this project):* Entry number; Worker Name; Individual Identifying Number (e.g., last 4 of SSN — **never full SSN, address, phone, or email**); **Journeyworker vs. Registered Apprentice (with apprentice level)** (new); Labor Classification; Daily Straight-Time (`ST`) and Overtime (`OT`) hours across the 7 workweek days; Total Hours (`ST` and `OT`); **Column 6A** Basic Hourly Rate of Pay (`ST` and `OT`); **Column 6B** **Total Fringe Benefit Credit** (weekly total dollar amount of bona fide plan credits for the project week, matching `project_hours × hourly_plan_credit` from Page 2); **Column 6C** **Payment in Lieu of Fringe Benefits** (weekly total dollar amount paid in cash in lieu of fringes for the project week, not an hourly rate — confirm exact printed headers for Columns 6B and 6C against the official printed Jan 2025 PDF before locking renderer coordinates); Gross Amount Earned (**This Project** and **All Work**); Deductions (FICA, Withholding Tax, Other itemized, Total Deductions); Net Wages Paid for Week (**All Work**).
  - *Page 2 — Statement of Compliance:* Structured around **six certification checkboxes** covering: (1) accuracy/completeness of submitted payroll and wages/fringes ≥ WD rates, (2) maintenance and availability of complete internal basic records, (3) accuracy of reported classifications for work actually performed, (4) registered apprentice compliance and ratios (when apprentices are employed, naming the registered program), (5) **fringe benefit payment compliance — required whenever the applicable Wage Determination includes a fringe benefit requirement (whether satisfied via bona fide plans, cash in lieu of fringes, or a combination)**, with the Page 2 "Hourly Credit for Fringe Benefits" breakdown table completed whenever plan credits are claimed, and (6) no unauthorized deductions/rebates under 29 CFR Part 3 — plus Certifying Official Name, Title, Signature, Date, Phone, and Email. — **Medium-High (`[Primary, via search]` — DOL.gov / WH-347 instructions)**

---

### 1.4 Weekly Statement of Compliance & Electronic Signatures

- **Required signer (29 CFR 5.5(a)(3)(ii)(C)):** Must be signed by the contractor, subcontractor, or an authorized agent who pays or supervises the payment of the persons employed under the contract. — **High (`[Primary]`)**
- **Legal liability (29 CFR 5.5(a)(3)(ii)(F)):** Willful falsification subjects the contractor/subcontractor and certifying official to criminal prosecution under **18 U.S.C. § 1001** (fines and up to 5 years imprisonment) and civil treble damages under the **False Claims Act (31 U.S.C. § 3729)**, in addition to contract termination and 3-year federal debarment. — **High (`[Primary]`)**
- **Electronic signature standard (29 CFR 3.3(b); 5.5(a)(3)(ii)(A), (E)):**
  - Must be either an **original handwritten (wet) signature** or a **legally valid electronic signature** — an electronic process that verifies the signer's identity and records their affirmative intent to certify the specific payroll record. No notarization is required.
  - A **scanned photocopy of a wet signature** or a **pasted static signature image** on a PDF does **not** satisfy the electronic signature standard. — **High (`[Primary]` for e-sig rule; Medium-High `[Primary, via search]` for scanned/pasted image exclusion)**
  - Electronic submission portals must preserve certified payroll accessibility for the contractor, agency, and DOL for 3 years after prime completion, and allow alternative submission if a contractor has access barriers. — **High (`[Primary]`)**

---

### 1.5 Fringe Benefit Crediting & Annualization (29 CFR §§ 5.25–5.33)

- **Three permissible ways to meet the WD obligation (29 CFR 5.31):**
  1. Pay the WD basic hourly rate in cash + irrevocable contributions to bona fide fringe plans totaling at least the WD fringe rate.
  2. Pay the WD basic hourly rate + the WD fringe rate **all in cash** ("cash in lieu of fringes").
  3. Pay a combination of cash and bona fide fringe plan credits totaling at least `WD Base + WD Fringe`.
  - **Asymmetry rule:** Excess cash paid *above* the WD basic hourly rate **can** offset a fringe shortfall, **but** excess fringe contributions **cannot** be used to pay less than the WD basic hourly cash rate. — **High (`[Primary]`)**
- **Funded vs. unfunded plans (29 CFR 5.5(a)(1)(i), 5.26, 5.28, 5.29(d)–(e)):**
  - *Funded plans* (group health insurance, 401(k)/pension trust, funded vacation trust): Creditable without prior DOL approval if contributions are made **irrevocably** to an unaffiliated trustee or third-party carrier with no right of recapture (`29 CFR 5.26`) and paid regularly, **not less often than quarterly** (`29 CFR 5.5(a)(1)(i)`).
  - *Unfunded plans* (e.g., contractor-paid vacation, holiday, or sick pay paid from general operating funds): Require **prior written approval from the Secretary of Labor** proving an enforceable, financially responsible commitment communicated in writing to workers (`29 CFR 5.5(a)(1)(v)`). — **High (`[Primary]`)**
- **Non-creditable expenses (29 CFR 5.29(f), 5.33):**
  - Statutory employer obligations (FICA, FUTA, workers' compensation, state/territorial unemployment) are **never** creditable as DBRA fringes. Neither are travel/subsistence (unless expressly listed on the WD) or industry promotion funds.
  - Under **29 CFR 5.33(b)**, a contractor **cannot** credit its own internal administrative or Davis-Bacon compliance-tracking costs (even if outsourced to a compliance vendor). Only reasonable charges by an independent third-party carrier/trustee/TPA directly tied to administering and delivering the benefit itself (e.g., claims processing) are creditable (`5.33(a)`). — **High (`[Primary]`)**
- **Annualization rule (29 CFR 5.25(c)):** Contractors cannot load the annual cost of a benefit plan solely onto hours worked on Davis-Bacon jobs:
  $$\text{Allowable Hourly Fringe Credit} = \frac{\text{Total plan contribution / anticipated cost for the period}}{\text{Total hours worked on ALL projects (private + DBRA) in that period}}$$
  - Calculated **per worker** whenever contributions vary across workers (`5.25(c)(1)`).
  - **DCPP safe harbor (no DOL approval needed, 29 CFR 5.25(c)(2)–(3)):** Contributions to a **defined contribution pension plan** (e.g., 401(k) or profit-sharing plan) are exempt from annualization *without* requesting a DOL exception if the plan provides **immediate participation**, vests **within the first 500 hours worked**, is not continuous in nature, and does not compensate private work. Any other annualization exception requires a written request to `DBAannualization@dol.gov`.
  - **Apprenticeship training plan credit (29 CFR 5.29(g)):** Limited to actual reasonable costs of a registered program (instruction, books, tools), cannot cross-subsidize other crafts, and annualization divides only by hours worked in that same craft classification. — **High (`[Primary]`)**

---

### 1.6 Apprentices, Probation, and Job-Site Ratios (29 CFR § 5.5(a)(4))

- **Registration prerequisite (29 CFR 5.5(a)(4)(i)(A)):** Sub-journeyworker rates are lawful **only** for workers individually registered in a bona fide apprenticeship program registered with the U.S. DOL Office of Apprenticeship (OA) or a recognized State Apprenticeship Agency (SAA) — or within their **first 90 days of probationary employment** after written OA/SAA certification of probationary eligibility. — **High (`[Primary]`)**
- **No standalone trainee exception:** The 2023 Final Rule removed the legacy standalone "trainees" sub-clause from `29 CFR 5.5(a)(4)`. Unregistered helpers/trainees cannot be paid sub-journeyworker rates unless a helper classification is explicitly listed on the WD or approved via conformance. — **High (`[Primary]`)**
- **Apprentice fringe benefits (29 CFR 5.5(a)(4)(i)(B)):** Paid according to the apprenticeship program's written standards. If the program standards are silent on fringe benefits, the contractor must pay the **full WD fringe benefit** for that classification. — **High (`[Primary]`)**
- **Daily job-site ratio cap (29 CFR 5.5(a)(4)(i)(C)):** The ratio of apprentices to journeyworkers **on the job site** in any craft classification cannot exceed the ratio permitted under the registered program (or the project locality's ratio under `(i)(D)`). Any apprentice working **in excess of the ratio** — or any unregistered worker — must be paid the **full journeyworker WD rate** for that work. — **High (`[Primary]`)**
- **Locality reciprocity / portability (29 CFR 5.5(a)(4)(i)(D)):** When working outside the locality where the contractor's apprenticeship program is registered, the contractor must follow the ratios and percentage wage rates applicable in the **project's locality** (falling back to its home program's standards only if no local standards apply). — **High (`[Primary]`)**
- **Documentation retention (29 CFR 5.5(a)(3)(i)(D)):** Retain written proof of program registration, each apprentice's individual registration/probationary certificate, and the prescribed ratio and step wage schedule. — **High (`[Primary]`)**

---

### 1.7 SAM.gov Wage Determinations for Guam & Conformances

- **Guam statewide structure on SAM.gov (`sam.gov/content/wage-determinations`):** Guam has statewide Davis-Bacon general WDs split primarily between **general federal construction** and **NDAA 2010 Guam Realignment Fund / Defense Policy Review Initiative (DPRI)** military buildup projects:

| 2026 General Decision Number | Current Mod & Date | Construction Type(s) | Scope / Funding |
|---|---|---|---|
| `GU20260001` | Mod 1 (`05/18/2026`) | Building, Heavy, Highway, and Residential | General federal / federally assisted Guam construction (**excludes** NDAA 2010 Guam Realignment Fund / DPRI) |
| `GU20260002` | Mod 1 (`05/18/2026`) | Building | Strictly NDAA 2010 Guam Realignment Fund / DPRI building projects |
| `GU20260003` | Mod 1 (`05/18/2026`) | Residential | Strictly NDAA 2010 Guam Realignment Fund / DPRI residential projects |
| `GU20260007` | Mod 1 (`05/18/2026`) | Highway | Strictly NDAA 2010 Guam Realignment Fund / DPRI highway projects |
| `GU20260010` | Mod 1 (`05/18/2026`) | Heavy | Strictly NDAA 2010 Guam Realignment Fund / DPRI heavy projects |

- **Confidence:** **High (`[Primary]` — verified directly against all five SAM.gov Mod 1 WD JSONs published `05/18/2026`; Mod 0 for all five was `01/02/2026`).** Every project's exact WD number, modification number, and trade rates must still be entered from the signed contract and verified against live SAM.gov (`sam.gov` -> Wage Determinations -> Davis-Bacon Act).
- **Verified Guam 2026 Mod 1 (`05/18/2026`) rates (illustrative snapshot — never hard-code):**
  - `GU20260001` (non-NDAA general; `SUGU2020-001`): Lists 13 skilled trades, all with `$0.00` fringe — e.g., Carpenter `$15.48`, Cement Mason `$14.92`, Electrician `$18.52`, Heavy Equipment Operator `$16.58`, Heavy Equipment Mechanic `$18.32`, Pipefitter `$16.52`, Plumber `$16.52`, Sheet Metal Worker `$16.73`, Painter `$12.86`. **Notable gap: `GU20260001` contains NO Laborer classification**; any laborer work on a `GU20260001` contract requires an **SF-1444 conformance** (`29 CFR 5.5(a)(1)(iii)`).
  - `GU20260002` (NDAA Building; `SUGU2022-001`): Carpenter `$18.03` (`$0.00` fringe), Cement Mason/Concrete Finisher `$16.49` (`$0.00`), Electrician `$18.59` (`$0.00`), Form Worker `$15.48` (`$0.00`), Laborer: Common or General `$12.58` (`$0.00`), Laborer: Landscape `$13.03` (`$0.00`), Plumber `$19.37` (`$0.00`), Truck Driver: Dump Truck `$16.68` (`$0.00`), Sheet Metal Worker `$17.76 + $0.30` fringe, HVAC Mechanic (HVAC Unit Installation) `$19.36 + $1.09` fringe.
  - `GU20260003` (NDAA Residential; `SUGU2022-003`): Carpenter `$18.58`, Cement Mason/Concrete Finisher `$19.20`, Electrician `$19.91`, Laborer: Common or General `$11.97`, Painter `$14.33`, Plumber `$20.00` (all `$0.00` fringe).
  - `GU20260007` (NDAA Highway; `SUGU2020-003`): Carpenter (Form Work Only) `$18.90` (`$0.00`), Electrician `$16.99 + $3.19` fringe, Laborer: Common or General `$13.54` (`$0.00`), Operator: Backhoe/Excavator/Trackhoe `$16.47` (`$0.00`), Operator: Loader `$16.75` (`$0.00`), Truck Driver: Dump Truck `$16.27` (`$0.00`).
  - `GU20260010` (NDAA Heavy; `SUGU2021-002`): Carpenter (Form Work Only) `$17.48 + $1.25` fringe, Operator: Backhoe/Excavator/Trackhoe `$17.58 + $1.09` fringe, Ironworker: Reinforcing `$15.61 + $0.30` fringe, Electrician `$19.88` (`$0.00`), Laborer: Common or General `$11.45` (`$0.00`), Truck Driver: Dump Truck `$16.62` (`$0.00`).
- **Cadence:** General WD identifiers roll over each January (`GU2025xxxx` -> `GU2026xxxx` -> `GU2027xxxx`; 2026 Mod 0 published `01/02/2026`), and DOL posts modifications on SAM.gov as issued — not strictly on Fridays (all five 2026 Guam Mod 1 revisions were published on **Monday, `05/18/2026`**). — **High (`[Primary]` — SAM.gov WD JSONs)**
- **Missing classification conformance (29 CFR 5.5(a)(1)(iii)):** If a worker performs trade duties not listed on the contract's WD, the contractor cannot invent a rate or split an existing trade. The contracting officer submits **SF-1444** to `DBAconformance@dol.gov`. DOL responds within 30 days, and the approved rate applies **retroactively to day 1** of work in that classification — meaning the payroll system must support retroactive back-pay adjustments tied to conformed rates. — **High (`[Primary]`)**

---

### 1.8 Multiple Classifications per Worker per Day & Split Weeks

- **Classification follows actual work performed (29 CFR 5.5(a)(1)(i)):** Workers must be paid for the classification of work they *actually perform*, regardless of skill level or job title. If a worker spends 4 hours as a Common Laborer and 4 hours as a Heavy Equipment Operator on the same day, the system must record two distinct daily time segments and apply each classification's base + fringe rate to its respective hours. — **High (`[Primary]`)**
- **Failure-to-segregate risk:** If time records do not clearly separate hours by classification, DOL WHD enforces payment at the **highest** classification rate performed for all unsegregated hours. — **Medium (`[Secondary]` — standard WHD enforcement guidance)**
- **WH-347 presentation for split classifications / split projects:**
  - On a single project's WH-347, a worker who worked two classifications appears on **two separate rows** (one per classification), showing only that project's daily ST/OT hours and project gross on each row.
  - The "All Work" gross pay, total deductions, and net pay reflect the worker's **entire weekly paycheck** (across all federal and private jobs) so auditors can tie the WH-347 directly to the worker's actual check or direct deposit. — **Medium-High (`[Primary, via search]` — WH-347 instructions)**

---

### 1.9 Overtime Under CWHSSA & FLSA (40 U.S.C. § 3702; 29 CFR §§ 5.32, 778.115)

- **Threshold:** 1.5× basic hourly rate for hours worked over **40 in a single workweek** (no federal daily overtime requirement; Guam also uses a 40-hour weekly threshold). — **High (`[Primary]`)**
- **Fringe exclusion from the 0.5× OT premium (29 CFR 5.32):**
  - Bona fide fringe benefit plan contributions **and** cash paid in lieu of fringes are **excluded** from the regular/basic rate used to compute the 0.5× overtime premium, provided the basic rate used is **at least the WD basic hourly rate**.
  - The **full straight-time hourly fringe** (plan credit + cash in lieu) is still owed for **every overtime hour worked**.
  - *Worked example (`GU20260010` Mod 1 Carpenter, Form Work Only):* WD = `$17.48` base + `$1.25` fringe (paid in cash).
    - Straight-time hour = `$17.48 + $1.25 = $18.73/hr`.
    - Overtime hour = `(1.5 × $17.48) + $1.25 = $27.47/hr` (NOT `1.5 × $18.73 = $28.10/hr`, unless the employer agreed to treat all `$18.73` as basic cash pay).
  - **Excess cash offsetting fringe (`40 U.S.C. § 3142(e)`; `29 CFR 5.32(c)`):** When an employer pays a cash rate above the WD basic rate and uses the excess to satisfy a WD fringe obligation, the portion properly designated as cash in lieu of fringes (up to the WD fringe amount) may be excluded from the regular rate for overtime under `40 U.S.C. § 3142(e)` (provided the basic rate used for OT never falls below the WD basic rate). Paying overtime on the full cash rate instead is always legally compliant (zero underpayment risk), but overpays relative to `40 U.S.C. § 3142(e)` — so Cornerstone must expose this as an explicit configurable choice rather than silently picking one. — **High (`[Primary]`)**
  - Employee-paid benefit deductions are *not* excluded: OT is calculated on gross straight-time cash wages before employee deductions (`29 CFR 5.32(a)`). — **High (`[Primary]`)**
- **Mixed rates / multiple classifications in one workweek:**
  1. **Weighted Average Regular Rate (Default — 29 CFR 778.115; 29 CFR 5.32):**
     $$\text{Weighted Regular Rate} = \frac{\sum (\text{Basic Cash Rate}_i \times \text{Total Hours}_i)}{\text{Total Weekly Hours}}$$
     $$\text{OT Premium} = 0.5 \times \text{Weighted Regular Rate} \times \text{Total Weekly OT Hours}$$
     Plus full straight-time fringe on every regular and OT hour. Never falls below the applicable WD basic rate floor for the OT hours. — **High (`[Primary]`)**
  2. **Rate-in-Effect Method (Optional — 29 U.S.C. § 207(g)(2)):** Allowed **only** if the employer and worker enter an **advance agreement** (before the work is performed) to pay the 0.5× OT premium based on the specific classification's basic rate in effect during the exact hours worked past hour 40. — **High (`[Primary]`)**
  - *System impact:* Cornerstone must support **weighted average** as the compliant default and **rate-in-effect** as an explicit per-company/per-project opt-in requiring documented worker agreement evidence.

---

### 1.10 Record Retention (Federal + Guam Overlap)

- **Federal DBRA rule (29 CFR 3.4(b); 5.5(a)(3)(i), (ii)(G), (iii)):** Retain regular payrolls, basic records (including full SSN, address, phone, email), submitted certified payrolls, apprenticeship records, **and** contracts, subcontracts, bids, proposals, amendments, modifications, and extensions for **at least 3 years after all work on the prime contract is completed**. — **High (`[Primary]`)**
- **Subcontractor trap:** For a subcontractor, the 3-year clock does **not** begin when the subcontract ends; it begins when the **prime contractor finishes the entire prime contract**, which can be years later. — **High (`[Primary]`)**
- **Guam retention overlap (GDOL FLSA Handbook; delegated by `22 GCA § 3110`):** `22 GCA § 3110` delegates employer recordkeeping requirements and retention periods to GDOL; the **6-year** payroll record retention period comes from the **GDOL FLSA Handbook** (documented in [GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md)), not from a statutory number written directly in `§ 3110`. — **Medium-High (`[Primary]` for statutory delegation in `22 GCA § 3110`; `[Primary — Agency Handbook]` for GDOL's 6-year period)**
- **Platform retention lock rule:** Lock all certified payroll records, underlying time segments, wage snapshots, and signed compliance artifacts until **the later of**:
  - `pay_date + 6 years`, **OR**
  - `prime_contract_completed_on + 3 years` (indefinite hold while `prime_contract_completed_on` is unknown/open).

---

### 1.11 Electronic Submission Portals (LCPtracker, eMars, NAVFAC/USACE RMS)

- **LCPtracker-style portal mechanics:**
  - Not a payroll engine — it is an agency/prime compliance gate. Subcontractors enter payrolls manually or upload structured Excel/CSV files (`LCPUpload` or custom mapped templates).
  - *Strict validation:* Every upload row must match the prime's exact **Project ID**, exact **Craft** and **Classification** strings (dictionary-matched, not free text), daily ST/OT/DT hours, base rate, cash/plan fringe columns, gross/net, and itemized deductions. Validation errors block certification until fixed.
  - *Batching practice:* Large multi-project files frequently time out or hit portal row limits; industry practice splits exports into batches of **≤ 200–500 rows** (typically one file per project per week).
  - *Workflow states:* Sequential per-project payroll numbering (`#1, #2, ...`), **"No Work Performed"** statements for active contract weeks with zero hours, **"Final"** flag on the closing week, and prime contractor review/rejection/approval prior to agency lock. — **Medium (`[Secondary]` — LCPtracker & agency upload guides)**
- **Guam military construction (NAVFAC Marianas / USACE):**
  - Military construction projects (Naval Base Guam, Camp Blaz, Andersen AFB) use **RMS (Resident Management System)** for daily quality control, submittals, and contract administration, while weekly certified payrolls are commonly collected through **LCPtracker**, prime-specific portals, or WH-347 PDFs per each contract's Division 01 clauses.
  - Exact submission channel varies by prime contractor and contract and must be configured per project. — **Unverified / Contract-Specific (`[Confirm per contract]`)**

---

## 2. Guam-Specific Prevailing Wage, Procurement & H-2B Rules

### 2.1 Government of Guam Public Works & Construction Regimes (`5 GCA Ch. 55` vs. `5 GCA §§ 5801–5805` / DOA Form 295)

Two distinct Guam statutory regimes can appear on Government of Guam construction projects, and **real-world GovGuam construction solicitations actively use the procurement wage-determination clause (`5 GCA §§ 5801–5805`)**:

#### A. Statutory Public Works Prevailing Wage — 5 GCA Chapter 55 ("Little Davis-Bacon")
Verified directly against **5 GCA §§ 55101–55108 (P.L. 10-143)**:
- **Coverage (§ 55101(a), § 55107):** Every Government of Guam contract (bid or cost-plus) for construction, alteration, repair, painting, or decorating of public buildings or public works. — **High (`[Primary]`)**
- **Prevailing wage & fringes (§ 55101(a)–(b)):** Advertised specifications must state minimum wages based on prevailing wages determined by the **Director of the Guam Department of Labor (GDOL)** for similar work on Guam. Mirrors federal DBA: wages include basic hourly rate plus bona fide fringe benefits (cash, funded trustee plan, or enforceable unfunded plan), and fringe benefits are excluded from overtime rate computation. — **High (`[Primary]`)**
- **Weekly pay, site posting, and weekly wage statements (§ 55101(a), § 55108):** Requires unconditional on-site pay at least once a week, prominent site posting, and directs GDOL to require weekly statements of wages paid. **Critical practical gap:** No published GDOL Chapter 55 construction wage schedule or implementing 17 GAR chapter was found online. — **High (`[Primary]` for statute)**
- **Enforcement (§§ 55102–55103):** Contract termination with excess completion cost charged to contractor/surety, direct payment to workers by the Treasurer of Guam from withheld contract funds, and a **3-year GovGuam debarment list**. — **High (`[Primary]`)**

#### B. GovGuam Procurement Wage & Benefit Clause Used in Practice — 5 GCA §§ 5801–5805 (DOA Form 295 + USDOL WD `2015-5693`)
Verified directly from a June 16, 2026 GovGuam General Services Agency construction solicitation (**IFB No. GSA-031-26**, *Restoration of Astumbo Senior Center*):
- **Real-world construction usage:** GSA-031-26 uses **DOA Form 295 (Revised October 15, 2025)**, which incorporates **5 GCA §§ 5801–5805** and attaches **USDOL Service Contract Act Wage Determination No. 2015-5693 (Rev. 27, 05/13/2026)** for Guam and the CNMI — with **no 5 GCA Chapter 55 clause and no GDOL Chapter 55 schedule**. — **High (`[Primary]` — read directly from GSA-031-26 IFB PDF)**
- **Requirements under `5 GCA §§ 5801–5805` (DOA Form 295):**
  - Pay employees directly delivering contract work at least the latest **USDOL Wage Determination for Guam and the CNMI** at contract award (updated on contract renewal), flowing down to all subcontractors (`§ 5801`).
  - Provide health and similar benefits at least equal to the USDOL WD fringe value, **plus a minimum of ten (10) paid holidays per year** (`§ 5802`).
  - Provide **written compliance certification with each invoice** (upon written request by GovGuam), listing covered employees and positions (`§ 5805` / DOA Form 295 clause).
  - GDOL investigates violations with penalties of **$100 to $1,000 per day** until corrected, back wages/benefits, and procurement probation (`§§ 5803–5804`). — **High (`[Primary]` — GSA-031-26 DOA Form 295 & 5 GCA Ch. 5)**
- **Layered regimes on federally assisted GovGuam jobs:** A GovGuam public-works project receiving federal grant or highway funds (e.g., DPW/FHWA/FEMA) can carry **both** a federal Davis-Bacon WD (`GU20260001` or project WD) **and** local GovGuam procurement/wage clauses (plus Guam H-2B CCPWR if H-2B workers are on site). Therefore, `5 GCA §§ 5801–5805` / USDOL WD `2015-5693` is **in scope** for GovGuam construction, and Cornerstone must model **layered project regimes** resolved under a **highest-rate-wins** rule rather than a single mutually exclusive funding enum.

### 2.2 Guam Local Labor Laws Active on Federal Construction Jobs (22 GCA Chapter 3)
Federal Davis-Bacon coverage does **not** displace Guam's baseline employment standards (previously verified in [GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md)):
- **Guam minimum wage:** **$9.25/hr** (`22 GCA § 3105`) — hard floor for any non-covered shop, yard, or administrative hours. — **High (`[Primary]`)**
- **Overtime:** 1.5× regular rate over 40 hours/week (`22 GCA § 3107(a)`); no Guam daily overtime mandate for construction. — **High (`[Primary]`)**
- **Pay timing & remittance:** Regular wages due within **7 days** after pay period end (`22 GCA § 3201`); **immediate** payment upon discharge (`§ 3201(a)`); third-party withheld amounts (insurance, 401(k), garnishments) must be remitted within **5 days** after payday (`§ 3217(b)`). — **High (`[Primary]`)**
- **Deductions:** Written employee authorization or statutory mandate required; **never fines** (`22 GCA §§ 3203–3204`). — **High (`[Primary]`)**
- **Meal breaks & split shifts:** Unpaid 30-minute meal period for shifts over 5 hours (mutual-consent waiver only if workday ≤ 6 hours, `22 GCA § 3107(c)`); split shifts must fall within 14 consecutive hours in a 24-hour period (`§ 3107(b)`). Already modeled in Cornerstone's `Timekeeping::PolicyEvaluator`. — **High (`[Primary]`)**
- **Wage parity & anti-kickback for non-immigrant workers:** U.S.-resident workers (U.S. citizens, permanent residents, COFA/CNMI residents) doing substantially similar work must earn at least as much as non-immigrant (H-2B) workers (`22 GCA § 3106`; knowing favoritism is a second-degree felony under `§ 3223`). Deductions from non-immigrant pay for off-island transmittal are strictly prohibited (`22 GCA § 3212(b)`). — **High (`[Primary]`)**

### 2.3 Guam H-2B Construction Workers & Interaction with Davis-Bacon

- **Guam-specific H-2B governance (`20 CFR 655.3`; `22 GCA Ch. 7`; `17 GAR Ch. 7`):** Federal U.S. DOL H-2B labor certification rules (including the mainland 3/4 guarantee and `20 CFR 655.20` earnings statement rules) **do not apply to Guam**. Temporary Labor Certifications (Form GDOL 750 / GDOL 750-MIL) are issued by the **Governor of Guam** and administered by **Guam DOL's Alien Labor Processing & Certification Division (ALPCD)**. — **High (`[Primary]` — 20 CFR 655.3 & GDOL H-2B Program Booklet 2026, rev. 8/22/26)**
- **Guam H-2B statutory exemptions (USCIS Policy Manual):**
  - **National H-2B numerical cap exemption (Guam & CNMI):** Active through **December 31, 2029**.
  - **NDAA military realignment temporary-need exemption (FY 2024 NDAA):** Active for employment start dates through **December 30, 2029** (petitions with start dates on/after December 31, 2029 revert to standard temporary-need rules unless extended). Requires a DoD realignment nexus letter via ALPCD plus approved GDOL TLC before filing Form I-129 with USCIS. — **Medium-High (`[Primary, via search]` — USCIS.gov)**
- **Guam Common Construction Prevailing Wage Rates (CCPWR) — Effective August 24, 2026:** Verified directly from *Guam DOL H-2B Program Booklet 2026 (rev. 8/22/26)*, page 20 (updated biennially under `8 CFR 214.2(h)(6)(v)(F)(2)`; remains in effect until superseded, with no fixed expiration date):

| Occupation | Hourly Rate (eff. 8/24/2026) | Occupation | Hourly Rate (eff. 8/24/2026) |
|---|---:|---|---:|
| Camp Cook | $15.41 | Reinforcing Metal Workers | $17.87 |
| Carpenters | $19.10 | Painters | $16.70 |
| Cement Masons | $17.38 | Pipefitters | $19.04 |
| Electricians | $21.36 | Plumbers | $19.04 |
| HVAC & Refrigeration Mechanics | $21.75 | Sheet Metal Workers | $18.77 |
| Construction Equipment Mechanics | $23.44 | Structural Steel Workers | $17.51 |
| Heavy Equipment Operators | $20.62 | Welders | $21.16 |

  — **High (`[Primary]` — read directly from official GDOL 2026 PDF, p. 20)**

- **Five operational collision points when H-2B workers perform Davis-Bacon work on Guam (`[Primary]`):**
  1. **Highest-rate-wins (`max(DBA, CCPWR)`):** On Guam, the 8/24/2026 H-2B CCPWR frequently **exceeds** federal Davis-Bacon rates — not only on non-NDAA `GU20260001`, but even on NDAA `GU20260002` and `GU20260010` (for example, CCPWR Carpenters `$19.10` and Electricians `$21.36` vs. `GU20260002` Mod 1 Carpenter `$18.03` / `$0.00` fringe and Electrician `$18.59` / `$0.00` fringe, or `GU20260010` Mod 1 Carpenter Form Work Only `$17.48` + `$1.25` fringe = `$18.73` total). Conversely, another WD classification's base + fringe total may exceed CCPWR. For every hour worked on a covered job, the employer must satisfy **all** active wage floors (`>= DBA base + fringe` AND `>= CCPWR`).
  2. **Local worker wage parity pull-up (`22 GCA §§ 3106, 3223`):** Any U.S.-resident worker doing substantially similar work must earn at least as much as the employer's H-2B workers. Thus, when CCPWR pulls H-2B carpenters up to $19.10 on a DBA project, local carpenters on that job must also earn at least $19.10 even if the federal WD is lower.
  3. **Strict job-site and trade locks (`17 GAR §§ 7118, 7120`):** An H-2B worker may work **only** on job sites approved on the employer's GDOL **Project Summary Sheet** (each backed by a 4% wage bond or payment bond) and perform **only** the occupation on their approved TLC. Mid-week trade switches or punching into an unapproved site violate `17 GAR § 7118`.
  4. **Board, lodging, and remittance deduction caps (`17 GAR §§ 7105, 7108`; `22 GCA § 3212(b)`; `29 CFR 3.5`):** Employers certified for more than 5 H-2B workers must make lodging and meals available. Deductions cannot exceed **actual cost**, are capped at **$80/week** without documented GDOL approval, require **signed written employee consent filed with GDOL**, must satisfy Copeland Act rules on DBA jobs, and **zero** off-island remittance deductions are permitted.
  5. **Dual reporting & severe penalties (`17 GAR §§ 7107, 7110, 7113`):** Alongside weekly certified payrolls, H-2B employers must file GDOL's **Employer's Workplace Monthly Report** by the **7th of each month** (worker demographics, visa/SSN, TLC dates, projects worked, fully allocated lodging/meal/transport costs, true accounting of deductions, transfers/departures) plus 15-day advance **Exit Clearance** with a full-wage-paid attestation. Violations carry up to **$500/violation**, up to **$10,000 fine and/or 6 months imprisonment** for a second negligent violation within 12 months ("persistent violator"), and up to **3-year TLC debarment**.

---

## 3. How Established Payroll & Compliance Systems Handle Certified Payroll

All product summaries below are **Medium (`[Secondary]`)** except DOL's online WH-347 tool (**Medium-High `[Primary, via search]`**).

| Product | Category | Project & WD Setup | Time Entry & Splits | Fringe & OT Handling | Outputs & Portal Submissions |
|---|---|---|---|---|---|
| **LCPtracker** | Agency / prime compliance portal (not a payroll engine) | Prime/agency configures project ID, WD tables, craft dictionary, and apprentice ratios. | Receives weekly rows via manual entry or mapped Excel/CSV upload (`LCPUpload`). | Validates base + cash/plan fringe totals and ratios; flags shortfalls as hard errors. | Prime review/approval queue, in-portal e-signature, WH-347 PDF generation, agency archival. |
| **eMars (Compliant Client)** | Agency / prime compliance portal | Project WD configuration; optional Daily Reporter module. | Upload or manual weekly entry; Daily Reporter cross-checks daily crew logs against payroll. | 25+ automated DBRA/SCA audit checks; up to 10 itemized fringes/deductions per worker. | WH-347, state forms, audit exception reports. |
| **Foundation Software / Payroll4Construction** | Construction ERP + managed payroll bureau | Native job-costing + effective-dated prevailing wage tables by job, trade, and union. | Multi-job, multi-trade daily timecards (mobile/field or office). | Built-in fringe annualization, cash-in-lieu vs. funded plan credits, automatic multi-rate weighted OT. | Native WH-347 PDFs plus formatted export files for LCPtracker, eMars, and state portals. |
| **Trimble Viewpoint (Vista / Spectrum)** | Enterprise / mid-market construction ERP | Deep job/phase/cost-code hierarchy with effective-dated wage tables and union/prevailing rules. | Crew/field daily timecards split by job, phase, and trade classification. | Automated fringe benefit accrual/liability, annualization, and multi-rate OT calculation. | WH-347 printouts and configurable portal export templates. |
| **Sage 100 Contractor** | Small-to-midsize construction accounting | Job-costed payroll with prevailing wage rate tables attached per job/trade. | Daily payroll time entry coded to job, cost code, and pay group/trade. | Handles prevailing base + fringe cash/plan splits; portal exports often require add-on mapping tools. | Built-in WH-347 printing; third-party/add-on mappers for LCPtracker/eMars. |
| **Points North (CPR)** | Cloud compliance overlay for generic payroll | Imports project & WD tables alongside payroll runs pulled from QBO, Gusto, or ADP. | Relies on upstream payroll/time tool coding; requires manual cleanup if job/trade splits are incomplete. | Computes fringe credits and compliance checks on imported pay data. | WH-347, state forms, and LCPtracker/eMars export files. |
| **Miter / eBacon / Sunburst CPS** | Modern construction payroll or QuickBooks add-on | Project & prevailing-wage rate tables linked to jobs and trades. | Native field mobile/kiosk time clocks with job/trade selection (Miter, eBacon) or QB time import (Sunburst). | Native prevailing-wage cash/fringe splits, fringe annualization, and automated OT rules. | WH-347 PDFs and direct LCPtracker/eMars CSV/Excel exports. |
| **DOL Online WH-347 (`wh347-web`)** | Free federal browser form (Dec 2025) | Manual re-entry every week; no database or saved project/WD tables. | Manual daily hour typing per worker row. | Basic arithmetic totals only; zero WD, fringe, or ratio validation. | Local PDF print/save only; still requires separate wet or legally valid e-signature. |

### 3.1 Five Architectural Patterns Shared Across Serious Construction Payroll Systems
1. **Atomic daily work unit (`worker × work_date × project × classification`):** Every compensable hour is tagged with its exact date, project (or non-covered private/shop bucket), and trade classification (plus apprentice level if applicable). This single grain drives paycheck calculation, job costing, daily site audit proof, and weekly certified payroll reports without double entry.
2. **Effective-dated prevailing rate tables separated from employee base rates:** An employee's regular base rate (e.g., for private or shop work) is preserved separately from project WD rate tables. When a worker works a covered project/trade, the rate resolver takes `max(employee_base_rate, project_wd_base_rate, applicable_h2b_ccpwr_and_parity_floor)` plus required fringe handling — and preserves historical rates when a mid-contract WD revision takes effect.
3. **Code-mapping layer for external compliance portals:** Because portals like LCPtracker reject any craft name or deduction column that doesn't match the prime's exact dictionary, mature systems keep internal classifications clean and store a **per-project portal mapping table** (`internal_classification -> portal_craft + portal_classification`, `deduction_type -> portal_column`).
4. **Sequential per-project report lifecycle:** Each covered project tracks its own weekly report sequence (`#1, #2, ...`), supports **"No Work Performed"** filings for idle weeks during an active contract, marks the concluding report **"Final"**, locks immutable calculation snapshots at certification, and ties project gross back to whole-paycheck ("All Work") gross, deductions, and net pay.
5. **Clear separation between Daily Field Reports and T&M Field Tickets:**
   - **Daily Field Report / Crew Timesheet** (Raken, Rhumbix, Miter, eMars Daily Reporter): Foreman records crew attendance, hours by project/trade/cost code, work performed, weather, and equipment hours, with foreman sign-off. Feeds payroll directly and serves as contemporaneous audit proof for WH-347.
   - **Time & Materials (T&M) Extra-Work Field Ticket** (Procore, Rhumbix): Foreman logs out-of-scope labor, materials, and equipment with photos and captures the **prime contractor superintendent's on-site signature** to substantiate change-order billing.
   - Confirming which of these (or both) a prospective client means by "daily field tickets" avoids building the wrong workflow in Phase 1.

---

## 4. Primary & Secondary Source Index

### Primary Sources (Read Directly or Verified at Official Repository)
- **Davis-Bacon Act & Copeland Act:** 40 U.S.C. §§ 3141–3148 (including `§ 3142(e)` overtime/fringe exclusion), 3145 — <https://www.law.cornell.edu/uscode/text/40/3142>
- **CWHSSA:** 40 U.S.C. § 3702 — <https://www.law.cornell.edu/uscode/text/40/3702>
- **29 CFR Part 1 (§ 1.6):** Wage determination lock rules & mid-contract option/anniversary/change-order updates — <https://www.ecfr.gov/current/title-29/part-1/section-1.6>
- **29 CFR Part 3 (§§ 3.3, 3.4, 3.5, 3.6):** Copeland Act weekly submissions, 7-day rule, 3-year retention, permissible vs. Secretary-approved deductions — <https://www.law.cornell.edu/cfr/text/29/part-3>
- **29 CFR Part 5 (§§ 5.5, 5.8, 5.25, 5.26, 5.29, 5.31, 5.32, 5.33):** DBRA contract clauses (including `5.5(a)(1)(i)` quarterly fringe deposit rule), Statement of Compliance, e-signatures, apprentices/ratios/reciprocity, CWHSSA OT & $33/day liquidated damages (90 FR 1859), fringe annualization & 500-hr DCPP safe harbor, administrative expense exclusion — <https://www.ecfr.gov/current/title-29/subtitle-A/part-5>
- **29 CFR Part 10 (§§ 10.2, 10.3(c)):** EO 13658 geographic definition ("50 States and the District of Columbia" — excludes Guam) — <https://www.ecfr.gov/current/title-29/subtitle-A/part-10>
- **FLSA Mixed-Rate Regular Rate:** 29 CFR § 778.115 & 29 U.S.C. § 207(g)(2) — <https://www.ecfr.gov/current/title-29/part-778/section-778.115>
- **SAM.gov 2026 Guam General Wage Determinations (Mod 0 `01/02/2026`, Mod 1 `05/18/2026`):** `GU20260001`, `GU20260002`, `GU20260003`, `GU20260007`, `GU20260010` — <https://sam.gov/content/wage-determinations>
- **Guam H-2B Carve-Out:** 20 CFR § 655.3 — <https://www.law.cornell.edu/cfr/text/20/655.3>
- **Guam Prevailing Wages in Public Contracts:** 5 GCA Chapter 55 (§§ 55101–55108) — <https://statecodesfiles.justia.com/guam/2024/title-5/division-5/chapter-55/chapter-55.pdf>
- **Guam Procurement Wage & Benefit Determinations:** 5 GCA Chapter 5, Article 13 (§§ 5801–5805) and GovGuam GSA Construction Solicitation **IFB No. GSA-031-26** (*Restoration of Astumbo Senior Center*, issued June 16, 2026, DOA Form 295 Rev. 10/15/2025, incorporating USDOL WD `2015-5693` Rev. 27 dated `05/13/2026`).
- **Guam Fair Labor Standards & Wage Parity:** 22 GCA Chapter 3 (§§ 3105–3110, 3201–3223) — <https://statecodesfiles.justia.com/guam/2024/title-22/division-1/chapter-3/chapter-3.pdf> (and GDOL FLSA Handbook for 6-year retention period).
- **Guam DOL H-2B Program Booklet 2026 (rev. 8/22/26):** Official 8/24/2026 CCPWR schedule (p. 20), NDAA exemption, and 17 GAR Chapter 7 (§§ 7101–7121) — <https://dol.guam.gov/wp-content/uploads/H-2B-Program-Booklet-2026-rev-8-22-26.pdf>

### Primary Sources (Verified via Official `.gov` Search Summaries)
- **U.S. DOL Form WH-347 (Rev. Jan 2025, OMB 1235-0008, exp. 01/31/2028), Annotated Guide & Online Fillable Form (Dec 16, 2025):** <https://www.dol.gov/agencies/whd/forms/wh347> , <https://www.dol.gov/agencies/whd/forms/wh347-web> , <https://www.dol.gov/newsroom/releases/whd/whd20251216-0>
- **U.S. DOL EO 14026 Revocation Notice (EO 14236, Mar 14, 2025):** <https://www.dol.gov/agencies/whd/government-contracts/eo14026>
- **U.S. DOL 2023 DBRA Final Rule & June 24, 2024 Preliminary Injunction Notice:** <https://www.dol.gov/agencies/whd/government-contracts/construction/rulemaking-davis-bacon>
- **USCIS H-2B Guam/CNMI Cap Exemption (Dec 31, 2029) & FY 2024 NDAA Temporary-Need Exemption (Dec 30, 2029):** <https://www.uscis.gov/working-in-the-united-states/temporary-workers/h-2b-temporary-non-agricultural-workers>
- **GDOL ALPCD Portal:** <https://dol.guam.gov/compliance/alpcd/>

### Secondary Sources (Marked Where Relied On)
- ***AGC of America v. U.S. DOL* (N.D. Tex. No. 5:23-CV-272-H) June 2026 Final Judgment:** AGC, Construction Dive, KTS Law, PacerMonitor summaries.
- **Portal Workflows, LCPtracker Upload Format & Commercial Payroll Comparisons:** LCPtracker, eMars, Foundation Software / Payroll4Construction, Trimble Viewpoint, Sage 100 Contractor, Points North, Sunburst CPS, Miter, eBacon, Raken, Rhumbix, and agency upload guides.
