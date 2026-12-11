# Cornerstone Payroll Employee App: Researched Positions on Counsel Questions (§5.1 & §5.2)

**Date:** December 11, 2026
**Status:** Operational working positions supporting the MoSa's Hotbox Milestone 4 employee-app pilot (parallel specialist review active; no longer a launch gate per December 11, 2026 operating decision).
**Codebase baseline:** `Shimizu-Technology/cornerstone-payroll` `origin/main` at `78df1e56d` (December 11, 2026).
**Scope:** Answers every question in [M4_COUNSEL_REVIEW_PACKET_2026-12-06.md](M4_COUNSEL_REVIEW_PACKET_2026-12-06.md) §5.1 (A1–A6) and §5.2 (B1–B5) using primary statutory, regulatory, and agency sources verified in November–December 2026, paired with how the live application behaves in code. Items that still merit targeted lawyer, CPA, or agency confirmation are tracked in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md).

> **Important disclaimer:** This document is structured legal-compliance research and operational risk analysis prepared by Shimizu Technology's engineering and research team, not formal legal advice from licensed Guam counsel. Every position states its primary sources, verification status, confidence level, and operational fallback.

---

## Confidence & Source Legend

- **Confidence: High** — Supported directly by clear primary statutory or regulatory text verified during this research, with no material ambiguity for the M4 pilot posture.
- **Confidence: Medium** — Primary federal or Guam text is clear, but agency guidance (Guam DOL, Guam DRT, FTC, or IRS) or fact-specific application to Cornerstone/Shimizu leaves a residual interpretive question.
- **Confidence: Low** — Primary Guam guidance is absent, conflicting, or heavily fact-dependent; relies on conservative operational controls until a specialist or agency confirms.
- **Source tags:** `[Confirmed primary]` (primary text read or verified verbatim), `[Verified summary]` (primary citation verified via official agency/eCFR/Compiler summary), `[Unverified]` (could not be confirmed from a primary source; flagged explicitly).

---

## Part 1: Answers to §5.1 Questions (A1–A6)

### A1. Electronic Pay Statements (Guam UETA & 22 GCA § 3212(a))

**Question:** Under Guam UETA, is an employee's in-app click-through enough agreement to receive 22 GCA § 3212 pay statements electronically? Must a paper option stay available indefinitely?

**Researched Position:**
1. **Yes, an explicit, standalone in-app click-through consent satisfies Guam UETA's agreement requirement — provided the stub is freely downloadable and printable, and paper remains available for anyone who declines or withdraws.**
2. **Yes, a paper option must remain available indefinitely** for any employee who refuses electronic delivery or withdraws consent.
3. **Pilot posture:** Paper pay statements continue for **every** MoSa's employee during Milestone 4 (`employee_portal.features.delivery_consent` remains off for live clients), so the app provides an additional digital copy at launch rather than replacing paper.

**Primary Sources & Legal Reasoning:**
- **22 GCA § 3212(a)** `[Confirmed primary]`: Requires that all deductions from an employee's pay and all sums payable or paid to the employer from that pay be shown on the employee's "pay statement or check stub," with a copy given to the employee at the time of payment. The statute does not specify paper-only delivery.
- **Guam UETA — 18 GCA Chapter 91 (§§ 91101–91120)** `[Confirmed primary]`:
  - **18 GCA § 91105(b):** Guam UETA applies only between parties who have agreed to conduct transactions by electronic means; agreement is determined from the context and surrounding circumstances, including the parties' conduct. A clear, separate click-through consent tied to an explicit disclosure creates unambiguous evidence of agreement.
  - **18 GCA § 91105(c):** A party who agrees to conduct a transaction electronically **may refuse to conduct other transactions by electronic means**, and **this right may not be waived by agreement**. Therefore, an employer cannot force mandatory electronic-only pay statements or prevent an employee from returning to paper.
  - **18 GCA § 91108(a), (c):** When law requires a record to be provided or delivered in writing, an electronic record satisfies the requirement only if it is **capable of retention by the recipient at the time of receipt**. If the sender inhibits the recipient's ability to print or store the electronic record, it is **not enforceable against the recipient**. Our employee app serves standard downloadable PDFs (`api/app/controllers/api/v1/employee_portal/statements_controller.rb:50-64`) with no DRM, print-blocking, or save-blocking.
  - **Codebase citation correction:** The earlier draft seed (`api/app/services/delivery_disclosures/draft_seeds.rb:14`) mistakenly cited `(14 GCA Ch. 10)` for Guam UETA. The confirmed citation is **18 GCA Chapter 91**. The finalized consent in [docs/legal/final/electronic-pay-statement-consent-2026-12-11.md](final/electronic-pay-statement-consent-2026-12-11.md) corrects this to **18 GCA Chapter 91**.
- **Federal E-SIGN Act — 15 U.S.C. §§ 7001, 7002, 7006(1)** `[Verified summary]`: E-SIGN § 7001(a) validates electronic records in interstate commerce; § 7002 permits jurisdictions enacting uniform UETA (such as Guam's 18 GCA Ch. 91) to supersede E-SIGN's general rule. Under § 7006(1), a "consumer" is an individual obtaining products or services primarily for personal, family, or household purposes — which generally does not cover an employer-employee wage relationship. Even so, modeling our consent on E-SIGN § 7001(c) (hardware/software notice, material-change re-consent, right to paper, one-tap withdrawal, no fee) exceeds both UETA and E-SIGN standards.
- **Guam DOL guidance:** `[Unverified]` — Guam DOL has published no formal guidance on electronic pay statements. Letter 2 in [docs/legal/final/agency-inquiry-letters-2026-12-11.md](final/agency-inquiry-letters-2026-12-11.md) asks GDOL Wage & Hour Division to confirm in writing.

**Confidence:** **High** for M4 pilot (paper continues for everyone); **Medium** for future electronic-only pay statements pending GDOL written confirmation.

---

### A2. Record Retention (GDOL 6-Year Rule vs. 22 GCA § 3212 3-Year Rule vs. FLSA & IRS)

**Question:** Which regulation sets GDOL's "six (6) years," and how does it square with the 3 years in 22 GCA § 3212 for pay-stub copies?

**Researched Position:**
1. **Found the primary Guam regulation:** **17 GAR, Division 1, Chapter 4, § 4104(b)** (Guam Department of Labor, Minimum Wage and Hour Regulations — *Employer's Records*) explicitly requires: *"Such records shall be preserved by the employer for a period of at least six (6) years."* This is the administrative regulation promulgated under **22 GCA § 3110** (which directs employers to preserve employee records for periods prescribed by the Wage and Hour Commissioner).
2. **How it squares with 22 GCA § 3212(a) (3 years):** The two periods are **cumulative minimums, not conflicting limits**. 22 GCA § 3212(a) sets a statutory 3-year floor specifically for employer copies of itemized pay statements/check stubs, whereas 17 GAR § 4104(b) sets a broader 6-year retention floor for comprehensive payroll and wage records (including deductions, earnings, rates, and daily/weekly hours). Because modern pay statements contain the same wage and deduction line items required under § 4104(a), retaining **all payroll records and posted pay statements for at least 6 years** satisfies every Guam and federal minimum simultaneously.
3. **Reconciling with FTC Safeguards Rule disposal (`16 CFR 314.4(c)(6)(i)`):** The Safeguards Rule requires secure disposal within **2 years after last use**, *except* where retention is **"required to be retained by law or regulation"** or needed for legitimate business operations. Because 17 GAR § 4104(b) requires 6 years, IRS rules require at least 4 years, and Form I-9 requires the later of 3 years after hire or 1 year after termination, statutory retention overrides the 2-year Safeguards disposal clock until the applicable legal retention period expires (plus any active legal hold).

**Primary Sources & Benchmarks:**
- **17 GAR, Div. 1, Ch. 4, § 4104(a)–(b)** `[Verified summary]` (Guam Compiler of Laws): 6-year minimum retention for employer wage, hour, rate, addition, and deduction records under 22 GCA § 3110.
- **22 GCA § 3110 & § 3212(a)** `[Confirmed primary]`: § 3110 requires records to be kept "in or about the premises" for the period prescribed by regulation; § 3212(a) requires keeping pay-statement copies for 3 years.
- **FLSA — 29 CFR §§ 516.1, 516.5, 516.6, 516.7** `[Verified summary]`: No particular form required (§ 516.1; electronic records allowed if clear and reproducible); 3 years for payroll records (§ 516.5); 2 years for basic timecards, wage-rate tables, and deduction records (§ 516.6); records kept at a central/off-site location must be made available within **72 hours** of DOL notice (§ 516.7).
- **IRS Publication 15 & Form W-2/W-3 Instructions** `[Confirmed primary]`: Keep employment tax records (W-4, W-2 copies, returns, deposits, undeliverable W-2s) for **at least 4 years** after the tax is due or paid, whichever is later.
- **Guam UETA — 18 GCA § 91112(a), (c)** `[Confirmed primary]`: Electronic records satisfy legal retention rules if accurate and accessible for later reference, and retention may be performed using a third-party service provider.
- **Guam "in or about the premises" (`22 GCA § 3110`):** `[Unverified]` whether cloud portal access from the employer's premises satisfies § 3110 without local copies; asked in Letter 2 to GDOL.

**Confidence:** **High** on adopting a 6-year minimum retention standard for payroll records and pay statements; **Medium** on confirming with GDOL that on-premises cloud access satisfies § 3110 and confirming exact post-retention disposal timing with counsel.

---

### A3. FTC Safeguards Rule Scope (16 CFR Part 314) & Small-Entity Relief (16 CFR 314.6)

**Question:** Is Shimizu Technology a "financial institution" under the FTC Safeguards Rule because of payroll processing, or only Cornerstone's service provider? Same question for Cornerstone's payroll work, as distinct from its tax preparation. Does small-entity relief (`16 CFR 314.6`) apply?

**Researched Position:**
1. **Cornerstone Accounting (tax preparation + payroll):** **Treat as a covered "financial institution"** under `16 CFR 314.2(h)` and `12 CFR 225.28(b)(6)/(14)`. Tax preparation for individuals is explicitly listed by the FTC as a covered financial activity, and the IRS requires tax professionals to maintain a Written Information Security Plan (Pubs 4557 and 5708).
2. **B2B payroll employee records vs. GLBA "consumers" (`16 CFR 314.2(b)–(e)`):** Under `16 CFR 314.2(b)(1)` and `(c)`–`(e)`, a "consumer" / "customer" is an individual who obtains a financial product or service **primarily for personal, family, or household purposes**. Because payroll processing is a business-to-business (B2B) service provided to MoSa's Hotbox rather than a personal financial product provided to each worker, **MoSa's employees are likely NOT Cornerstone's "consumers" or "customers"** under the Safeguards Rule (unless Cornerstone also prepares an employee's individual Form 1040). Consequently, a security incident limited strictly to employer payroll records would **probably not trigger FTC Safeguards breach notification under `16 CFR 314.4(j)`** (see A5). Even so, because Cornerstone shares staff, devices, and client relationships across tax and payroll, **Cornerstone's firm-wide WISP should still cover Cornerstone Payroll as an in-scope system.**
3. **Shimizu Technology:** Primarily acts as a **"service provider"** to Cornerstone under `16 CFR 314.2(r)` (receiving, maintaining, and processing information through services provided directly to a covered financial institution). Under `16 CFR 314.4(f)`, Cornerstone must select capable service providers, require safeguards by written contract (`§ 314.4(f)(2)`), and periodically assess them (`§ 314.4(f)(3)`). Whether a B2B payroll SaaS vendor with no direct consumer financial relationship could independently qualify as a financial institution under `12 CFR 225.28(b)(14)` is `[Unverified]`. **Operational posture:** Shimizu has **implemented or scheduled** the full `16 CFR 314.4` control set through the [WISP Platform Security Addendum](../security/WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md).
4. **Small-Entity Exemption (`16 CFR 314.6` — fewer than 5,000 consumers):** `[Verified summary]` If Cornerstone maintains customer information on **fewer than 5,000 consumers**, `16 CFR 314.6` exempts an entity **ONLY** from four specific provisions:
   - Written risk assessment (`§ 314.4(b)(1)`);
   - Continuous monitoring or annual penetration testing + semi-annual vulnerability scanning (`§ 314.4(d)(2)`);
   - Written incident response plan (`§ 314.4(h)`); and
   - Annual written report to the board or senior officer (`§ 314.4(i)`).
   - **It does NOT exempt small entities from:** designating a **Qualified Individual** (`§ 314.4(a)`), **MFA** (`§ 314.4(c)(5)`), **encryption in transit and at rest** (`§ 314.4(c)(3)`), **access controls & logging** (`§ 314.4(c)`), **data disposal** (`§ 314.4(c)(6)`), **service-provider oversight contracts** (`§ 314.4(f)`), or **30-day FTC breach notification for 500+ consumers** (`§ 314.4(j)`).
   - **Honest operational status:** Because the external annual penetration test (Gap G-7), live passive production ZAP scan (Gate G9), and first quarterly access review (Gap G-9) are **scheduled rather than already completed**, Cornerstone effectively relies on `16 CFR 314.6` relief for those scheduled items until each is completed.
5. **Cornerstone Tax boundary:** In the current codebase (`78df1e56d`), Tax Practice tables (`22` tables in `RlsTables::RLS_TAX_PROTECTED_TABLES`) are database-isolated from Payroll with separate audit logging (`tax_audit_logs`), separate AWS storage/backup/malware-scanning infrastructure (off by default, `docs/runbooks/TAX_STORAGE_AND_MALWARE_SCANNING.md`), and a separate hosting-region confirmation requirement before live Tax activation.

**Confidence:** **High** on our implemented-or-scheduled operational posture and `§ 314.6` boundaries; **Medium** on formal FTC classification of B2B payroll SaaS under `16 CFR 314.2(h)` and on whether employees of a B2B payroll client are excluded from `§ 314.2(b)` "consumers" (tracked in Specialist Review List).

---

### A4. IRC § 7216 & Guam Mirror Code (`48 U.S.C. § 1421i`) — Tax Return Information & Offshore Hosting

**Question:** Does IRC § 7216 (or Guam's mirror) apply to payroll and W-2GU data that Cornerstone processes? Do any employee-app features need § 7216 consents?

**Researched Position (CRITICAL — Flagged HIGH-Risk on Specialist Review List):**
1. **Pure employer payroll processing is generally outside Chapter 1 — with a critical caveat:**
   - Under **26 U.S.C. § 7216** and **Treas. Reg. § 301.7216-1(b)(1)** `[Confirmed primary]`, a "tax return" is specifically a return of **income tax imposed by Chapter 1** of the IRC (e.g., Forms 1040, 1120, 1120-S, 1065).
   - Employment tax returns (Form 941) and wage statements (Form W-2/W-2GU) are filed under **Subtitle C (Chapters 21 & 24)** and IRC § 6051, not Chapter 1. Preparing an employer's payroll, issuing pay stubs, and furnishing an employee's own Form W-2GU to that employee on the employer's behalf are employer payroll functions, not Chapter 1 tax return preparation.
2. **Where § 7216 *does* trigger (HIGH-RISK BOUNDARY):**
   - Cornerstone is a CPA firm that **also prepares Chapter 1 income tax returns** (business income tax returns for clients like MoSa's, and potentially individual Form 1040 returns for client owners or employees).
   - Under **Treas. Reg. § 301.7216-1(b)(3)** `[Verified summary]`, "tax return information" is defined broadly to include any information — including payroll figures, wages, and Form W-2 data — **furnished in any form or manner for, or in connection with, the preparation of a Chapter 1 tax return**.
3. **CRITICAL FINDING — Federal Offshore Rule (`Treas. Reg. §§ 301.7216-2(d), 301.7216-3`) AND Guam Mirror-Code Substitution (`48 U.S.C. § 1421i`):**
   - **Federal rule:** Under **Treas. Reg. § 301.7216-2(d)(1)** `[Verified summary]`, a tax return preparer may disclose tax return information *without* taxpayer consent to an auxiliary service provider (such as cloud hosting or software infrastructure) **only if the auxiliary service provider is located within the United States**. Disclosing § 7216-covered tax return information outside the United States requires **prior signed written taxpayer consent under Treas. Reg. § 301.7216-3** (following **Rev. Proc. 2013-14** for Form 1040 taxpayers, and **Treas. Reg. § 301.7216-3(b)(4)** for offshore disclosure of Social Security numbers with adequate data protection safeguards). Because Cornerstone Payroll's Render API servers, Neon database, and AWS S3 backup bucket are in **Singapore**, any § 7216-covered tax return information stored in Payroll triggers the offshore-disclosure rule federally.
   - **Guam Territorial Income Tax mirror-code open question (`48 U.S.C. § 1421i(e)`) `[Unverified — HIGH RISK]`:** Guam filers file Guam Territorial Income Tax returns under the Organic Act mirror code (**48 U.S.C. § 1421i**), under which **"Guam" is generally substituted for "United States"** wherever appropriate to give the mirror code proper effect. If Guam DRT or a court interprets `"located in the United States"` in mirrored `Treas. Reg. §§ 301.7216-2(d)` and `301.7216-3` to mean **`"located in Guam"`**, then **U.S.-mainland cloud providers (Cloudflare R2, Clerk, Resend, Netlify, Google, PostHog, Sentry) — as well as Singapore servers (Render, Neon, AWS S3) — would all count as "outside" Guam** for § 7216-covered Guam tax return information! Moving Tax storage to a U.S. AWS region (e.g., `us-west-2`) solves the *federal* offshore rule, but **might not** solve a strict Guam mirror-code substitution without prior written taxpayer consents under `§ 301.7216-3` and `§ 301.7216-3(b)(4)` or written Guam tax-counsel/DRT confirmation.
   - **Operational firewall shipped now:**
     - **Do NOT** use Cornerstone Payroll as a repository for Chapter 1 income tax preparation files, and **do NOT** pull individual employee W-2GUs from Cornerstone Payroll to prepare an employee's or owner's Form 1040 without obtaining a compliant § 7216 consent (or having the taxpayer independently provide their paper/downloaded W-2GU for their 1040 engagement).
     - Keep Cornerstone's Tax Practice module (`RLS_TAX_PROTECTED_TABLES`) inert/off for live clients until Guam tax counsel confirms both federal and Guam mirror-code `§ 7216` consent and hosting requirements.
4. **Milestone 4 Employee App features:**
   - Posting an employee's own W-2GU Copies B and C, sending the `IMPORTANT TAX RETURN DOCUMENT AVAILABLE` email (no amounts or SSNs), and view-only "Sign in as" support by authorized Cornerstone staff to troubleshoot the payroll app are payroll-furnishing and operational support functions on the employer's behalf — not unauthorized disclosure/use of a taxpayer's Chapter 1 return.

**Confidence:** **Medium** on pure M4 employee-app payroll isolation; **Low / HIGH-RISK** on any Chapter 1 tax-return overlap under federal `§ 7216` (Singapore servers) AND Guam mirror-code `48 U.S.C. § 1421i` (Singapore + U.S.-mainland servers; flagged #1 in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md)).

---

### A5. Guam Breach Notification Law (9 GCA Chapter 48) & FTC 30-Day Notice (16 CFR 314.4(j))

**Question:** Who is the "owner or licensee" of employee data under 9 GCA § 48.30: the employer, Cornerstone, or both? Who sends breach notices?

**Researched Position:**
1. **Guam 9 GCA Chapter 48 is the main breach-notification obligation for payroll data:** As analyzed in A3, MoSa's employees are likely **not** Cornerstone's "consumers" under `16 CFR 314.2(b)(1)` (payroll is B2B to the employer, not a personal/household financial product provided to each employee — unless Cornerstone prepares an employee's individual tax return). Therefore, a breach limited to MoSa's payroll records would **probably not trigger FTC Safeguards notification under `16 CFR 314.4(j)`** (even if 500+ employee records were involved), making **Guam's breach-notification law (`9 GCA Chapter 48`)** the primary statutory obligation. Cornerstone's WISP still retains the 30-day FTC procedure for any incident reaching 500+ individual tax-prep consumers.
2. **Statutory roles under 9 GCA §§ 48.20–48.30** `[Confirmed primary / Verified 2024–2026 no structural change]`:
   - **Employer (e.g., MoSa's Hotbox):** Clearly the **owner** of its employees' payroll records under `9 GCA § 48.30(a)`. The employer has the primary legal duty to notify affected Guam residents **"without unreasonable delay"** (subject to scope assessment, system restoration, and law-enforcement delay under `§ 48.30(d)`) whenever unencrypted, unredacted personal information (name + SSN with >5 digits visible, Guam ID/driver's license, or financial account number + access code, or encrypted data with compromised key under `§ 48.30(b)`) is accessed and acquired by an unauthorized person and causes or is reasonably believed to cause identity theft or fraud.
   - **Shimizu Technology:** Clearly an entity that **maintains** computerized data it does not own or license under `9 GCA § 48.30(c)`. Shimizu's statutory duty is to **notify the owner/licensee (Cornerstone and the affected employer) "as soon as practicable following discovery."** Our WISP Platform Addendum and interim pilot agreement commit Shimizu to notify within **24 hours of confirming an incident** (and within 72 hours of discovery).
   - **Cornerstone Accounting:** Likely a **maintainer** under `§ 48.30(c)` for client payroll data, though a court or the Guam Attorney General could argue a CPA firm holding client files under an engagement is a **"licensee"** under `§ 48.30(a)`.
3. **Practical breach-notice allocation shipped now:**
   - **Shimizu** immediately contains, investigates, preserves logs, and notifies Cornerstone and affected employers within 24 hours of confirmation (72 hours max from discovery).
   - **The employer** (assisted by Cornerstone and outside counsel) controls resident notices under `9 GCA § 48.30(a)` unless the employer authorizes Cornerstone in writing to send them on its behalf.
   - **Cornerstone** (through its Qualified Individual, with counsel) handles any required FTC Safeguards notice under `16 CFR 314.4(j)` if an incident involves 500+ individual consumers.
   - **Technical encryption safe harbor:** Field-level Active Record Encryption on SSNs and bank numbers (`api/app/models/employee.rb:175-177`) plus SSN truncation to the last 4 digits on pay stubs and employee W-2GUs (`9 GCA § 48.20` defines "redact" as ≤5 digits accessible) significantly reduces statutory trigger exposure unless the encryption key itself is compromised.
   - **Penalty exposure:** Guam Attorney General enforcement only — actual damages or civil penalties up to **$150,000 per breach** or series of similar breaches (`9 GCA § 48.50`). Guam law requires no separate territorial regulator filing.

**Confidence:** **High** on Guam `9 GCA Ch. 48` as the primary payroll breach statute, Shimizu's maintainer role (`§ 48.30(c)`), and the employer's owner role (`§ 48.30(a)`); **Medium** on whether Cornerstone could be treated as a "licensee" (contractual allocation required in CSA/DPA — tracked as HIGH priority on Specialist Review List).

---

### A6. Client Service Agreement, Payroll Service Provider vs. Reporting Agent & Guam Board of Accountancy Rules

**Question:** What penalty allocation and liability caps are typical for Guam payroll service agreements? Cornerstone today assists with EFTPS deposits and prepares returns that clients sign, with no Form 8655 on file. Does the Guam Board of Accountancy have rules on Cornerstone offering software?

**Researched Position:**
1. **IRS classification — Payroll Service Provider (PSP), NOT Reporting Agent (`IRS Pub 15-A`, `Rev. Proc. 2012-32`, `Form 8655`):** `[Verified summary]`
   - Because clients sign their own Form 941s and Cornerstone has **no Form 8655** on file, Cornerstone operates as a **Payroll Service Provider (PSP)** rather than an IRS Reporting Agent.
   - Under IRS outsourcing rules (`IRS Pub 15`, `Pub 15-A`, IRS *Outsourcing Payroll Duties*), the **employer remains ultimately liable** for timely federal employment tax deposits and filings, and for penalties/interest if taxes are not deposited.
   - **Actionable caution:** Because Cornerstone has no Form 8655, Cornerstone should **not** sign or electronically transmit Form 941 as a Reporting Agent unless Form 8655 is executed and Rev. Proc. 2012-32's onboarding + **quarterly written EFTPS verification notices** are implemented. Even as a PSP, stating in the CSA/pilot agreement that the employer remains legally responsible for tax deposits and should maintain its own EFTPS Inquiry PIN is industry best practice.
2. **Typical payroll CSA penalty allocation & liability caps:** `[Unverified for Guam-specific local market norms; standard U.S. payroll/CPA practice]`
   - **Tax principal:** Always the employer's obligation.
   - **Penalties & interest:** Provider absorbs penalties/interest caused *solely* by provider calculation or filing error (conditioned on timely funding, accurate client inputs, and prompt forwarding of agency notices within e.g. 5–10 business days); employer bears penalties caused by late/inaccurate hours, late approvals, NSF/late funding, or misclassified workers.
   - **Liability cap:** Commonly 12 months of fees paid under the agreement (or a fixed minimum floor such as $25,000 / applicable insurance proceeds) for general claims, with negotiated carve-outs for willful misconduct or fraud. The finalized Wave 0 pilot carve-out includes an interim mutual liability cap, pilot warranty disclaimer, and limited mutual indemnity (§8).
   - **Agreement structure recommendation:** **Two separate agreements** — (1) a **Cornerstone–Client Payroll & Portal Service Agreement** plus (2) a **Cornerstone–Shimizu Platform & Data Processing Agreement (DPA)**. Two agreements cleanly preserve Cornerstone's CPA-client relationship and match `16 CFR 314.4(f)` service-provider oversight.
3. **Guam Board of Accountancy (GBOA) rules (`22 GCA Chapter 35` & `25 GAR`) & AICPA ET §§ 1.150.040 and 1.700.040:** `[Verified summary]`
   - **22 GCA § 35117 (Confidential Communications):** Prohibits a Guam CPA licensee from voluntarily disclosing confidential client information without explicit client permission.
   - **22 GCA § 35118 (Licensees' Working Papers; Clients' Records):** Governs ownership, retention, and return of client records.
   - **AICPA ET § 1.150.040 (*Use of a Third-Party Service Provider*):** Requires a CPA member using a third-party service provider to assist in providing professional services to **inform the client (preferably in writing)** before sharing confidential client information; note that ET § 1.150.040 includes a narrow exception for purely administrative support services (such as software application hosting or record storage), though providing written notice anyway is best practice when the vendor also provides technical support.
   - **AICPA ET § 1.700.040 (*Disclosing Information to a Third-Party Service Provider*):** Requires the CPA firm to enter into a **contractual confidentiality agreement** with the third-party service provider (or obtain specific client consent) before disclosing confidential client information, and maintain due care/supervision.
   - **Offering software:** `[Unverified]` — We found no Guam Board of Accountancy rule prohibiting a CPA firm from offering a client/employee software portal operated by a contracted technology vendor, provided client confidentiality (`22 GCA § 35117`), third-party notice/confidentiality (`ET §§ 1.150.040, 1.700.040`), and records-access rules (`22 GCA § 35118`) are met. Confirm directly with a Guam CPA / GBOA if Cornerstone later white-labels or resells software independently of CPA services.

**Confidence:** **High** on IRS PSP vs. Reporting Agent rules and `22 GCA § 35117` / `ET §§ 1.150.040, 1.700.040` confidentiality requirements; **Medium** on Guam-specific CSA liability cap norms and GBOA software-offering nuances.

---

## Part 2: Answers to §5.2 Milestone 4 Design Questions (B1–B5)

### B1. Mandatory Two-Step Sign-In (MFA) & Clerk SMS Verification Codes

**Questions:**
1. Does our live two-step setup (`REQUIRE_MFA=true`, Clerk Require MFA ON) satisfy `16 CFR 314.4(c)(5)` and `314.2(k)` for staff, client admins, and employees — including when a user enrolls SMS plus a passkey?
2. Does Clerk sending transactional SMS verification codes require specific SMS consent wording in the Employee App Terms / Privacy Notice, or trigger FCC/TCPA requirements?

**Researched Position:**
1. **MFA compliance under `16 CFR 314.4(c)(5)` and `314.2(k)`:** `[Confirmed primary]`
   - **Exact rule (`16 CFR 314.2(k)`):** MFA means authentication through verification of at least **two** of three categories: **(1) knowledge** (e.g., password), **(2) possession** (e.g., phone/token/authenticator app), or **(3) inherence** (e.g., biometrics).
   - **Password + SMS / TOTP:** Clearly satisfies `§ 314.2(k)` (**knowledge + possession**).
   - **Passkey + SMS / TOTP:** Our API refuses passkey-only sign-in unless SMS or TOTP is enrolled (`api/app/services/mfa_policy.rb:52-58`, requiring `two_factor_enabled == true` and `fva[1] >= 0`). A device-bound/synced passkey unlocked via Face ID, Touch ID, or device PIN combines possession + inherence/knowledge, and adding SMS or TOTP adds a second verified factor. **One subtle technical edge case to note:** if a user signs in via **email one-time code** (possession of email inbox) + **SMS code** (possession of phone) without a password or biometric, a strict auditor could argue both are possession factors. Encouraging **authenticator app (TOTP)** or **password/Google + SMS/TOTP** for staff and client admins, and documenting the SMS security tradeoff in the WISP Risk Assessment, strengthens the posture.
   - **Regulatory trend note on SMS:** While `16 CFR 314.2(k)` permits SMS as a possession factor, FTC and NIST guidance note SMS is weaker against SIM-swapping than TOTP/passkeys. Our app already supports TOTP and passkeys once enrolled, enforces 10-minute step-up verification for sensitive actions (`mfa_policy.rb:10,44-50`), and requires out-of-band identity verification before any admin two-step reset (`api/app/services/two_step_sign_in_reset.rb`).
2. **Clerk SMS verification codes & TCPA (`47 CFR 64.1200`, `FCC 24-24`, `FCC 26-67`):** `[Verified summary]`
   - **No marketing / telemarketing:** Clerk SMS codes are purely **user-initiated, transactional security messages** (one-time passcodes) sent only when a user actively enrolls their mobile number for two-step sign-in or signs in. Under TCPA (`47 CFR 64.1200(a)`), telemarketing written consent does **not** apply; voluntarily providing a mobile number to enroll in SMS two-step sign-in establishes **prior express consent** for transactional security codes.
   - **`FCC 24-24` (effective April 11, 2025) & `FCC 26-67` (effective November 25, 2026):** `FCC 24-24` established the **10-business-day** maximum window for honoring consent revocation requests (including standard keywords like `STOP`). `FCC 26-67` subsequently narrowed the "revoke-all" rule so informational/transactional opt-outs may be scoped by message category and permitted senders to designate exclusive opt-out methods. If a user prefers not to receive SMS codes, they can switch their second factor in account security settings to an **authenticator app (TOTP)** instead of SMS.
   - **Reconciling Terms & Privacy Notice wording (FTC Act § 5 accuracy):** The December 1 draft Terms and Privacy Notice inaccurately stated *"The app does not send text messages today."* **Fixed in the finalized December 11 Terms and Privacy Notice:** Both now clearly distinguish between (a) **account security verification text messages** sent by our sign-in provider (Clerk) when a user enrolls a mobile phone number for two-step sign-in (with standard carrier rates notice and authenticator-app alternative), and (b) **payroll, schedule, or marketing texts**, which Cornerstone Payroll does **not** send today and would require separate opt-in consent if ever introduced.

**Confidence:** **High** on reconciling Terms/Privacy wording and on Password/Passkey + SMS/TOTP compliance; **Medium** on the email-code + SMS edge case under `16 CFR 314.2(k)` and long-term FTC scrutiny of SMS MFA for staff accounts.

---

### B2. Written Pilot Carve-Out for Pilot Client's Day-to-Day Admin (Wave 0)

**Question:** Is a limited first-user carve-out for the pilot client's day-to-day admin acceptable while parallel specialist review continues? What must it say? Does Cornerstone need a signed CSA/DPA with Shimizu first?

**Researched Position:**
1. **Yes, a written pilot agreement / carve-out is appropriate for Wave 0 (pilot client's day-to-day admin, and if elected, pilot client owners) while the full long-form CSA/DPA is finalized in parallel — conditioned on closing all pre-invitation gates (G2 WISP adoption, G8a internal acceptance, G9 live ZAP scan, and Terms activation) alongside live G3 MFA and G4 RLS.**
2. **Why it works legally:**
   - MoSa's Hotbox (as employer and data owner) authorizes the pilot in writing through the pilot client owners, satisfying `22 GCA § 35117` (client permission for Cornerstone to share data with Shimizu's platform) and `AICPA ET §§ 1.150.040, 1.700.040` (written client notice and contractual confidentiality for a third-party service provider).
   - The pilot client's day-to-day admin (First Pilot User) signs acknowledging the pilot scope (own payroll record + MoSa's client portal administration), that paper pay stubs and paper W-2GUs continue unchanged, that the final Employee App Terms and Privacy Notice (`Version 2026-12-11`) apply and may be updated after parallel specialist review, and that participation is voluntary and revocable at any time with zero employment impact.
   - **Interim CSA/DPA coverage (`16 CFR 314.4(f)(2)`) & risk allocation:** Because `16 CFR 314.4(f)(2)` requires Cornerstone to bind service providers by contract to maintain safeguards — and because binding Shimizu without commercial risk limits would create unlimited liability — the pilot carve-out explicitly **incorporates Shimizu Technology's WISP Platform Security Addendum (`2026-12-11`)** by reference, makes pre-invitation gates conditional (§5), includes interim confidentiality, Singapore hosting disclosure, non-sale/no-AI-training commitments, and 24-hour/72-hour breach-notification duties, **and includes an interim pilot warranty disclaimer, mutual liability cap, and limited mutual indemnity (§8)** until the long-form CSA/DPA is executed.
3. **Finalized document ready to print and sign:** [docs/legal/final/pilot-carve-out-first-admin-2026-12-11.md](final/pilot-carve-out-first-admin-2026-12-11.md).

**Confidence:** **High** as an interim pilot instrument for Wave 0; **Medium** as a substitute for a full commercial CSA/DPA before Wave 1 or additional clients (tracked as HIGH priority on Specialist Review List).

---

### B3. Support "Sign in as" (View-Only Now; Acting-for-User Deferred to M4-13)

**Question:** Does view-only "Sign in as" need explicit disclosure in the Employee Privacy Notice and CSA/DPA? What controls and notice should govern future acting-for-user mode (M4-13)?

**Researched Position:**
1. **View-only "Sign in as" (live in code, `api/app/models/view_as_grant.rb`):**
   - **Yes — disclose explicitly** in both the Employee Privacy Notice and the CSA/DPA/pilot carve-out. Even though authorized Cornerstone staff can already inspect payroll data in the admin portal, FTC Act § 5 transparency and `16 CFR 314.4(c)` access-control accountability favor telling employees plainly how support sessions work.
   - **Verified code behavior:** Restricted to `super_admin` users with `view_as_allowed` (`view_as_grant.rb:33-35`), requires a fresh step-up second factor and a written reason (up to 500 chars), expires automatically in **30 minutes** (`LIFETIME = 30.minutes`), enforces `mode: "view_only"` with all HTTP/database writes refused, disables PostHog analytics and Sentry frontend capture during the session (`web/src/lib/analytics.ts:243-269`, `docs/runbooks/SENTRY_ERROR_TRACKING.md:7`), records every start/read/end attributed to the real staff user (`view_as_grant.rb:88-96`), and displays sessions in the employer's **Support access** log.
   - **Shipped:** Disclosed clearly in the finalized Employee Privacy Notice (`Version 2026-12-11`).
2. **Future acting-for-user mode (M4-13 — NOT active in Milestone 4):**
   - **Do NOT rely on a company toggle alone for personal legal acts.** When M4-13 is built after Wave 1, keep the hard technical blocks on all non-delegable personal acts: accepting Terms, giving or withdrawing electronic-delivery consent, signing tax/onboarding forms (W-4, W-9, I-9), approving payroll, changing bank/direct-deposit details, modifying sign-in security/MFA, or changing user access permissions.
   - For permitted administrative assistance (e.g., helping an employee fix a phone typo on a support call): require the per-company opt-in toggle, a fresh staff second factor, a recorded reason, dual attribution in audit logs, and an **automatic post-action email/in-app notification** to the employee describing what changed and how to report unauthorized edits. Have employment/privacy counsel review M4-13 before enabling it for live clients.

**Confidence:** **High** for view-only "Sign in as" in M4; **Medium** for M4-13 acting-for-user (deferred until post-Wave 1).

---

### B4. Historical QuickBooks Pay Stubs (January–August 2026)

**Question:** Anything to watch in posting historical QuickBooks stub PDFs? If a future client's QuickBooks PDFs show more than 4 SSN digits, must they be redacted, and should redacted copies carry a different label?

**Researched Position:**
1. **For MoSa's Hotbox (January–August 2026):** Low risk. Shimizu Technology's owner verified that MoSa's QuickBooks PDFs do not print full SSNs, staff manually match every page to the employee and check (blocking unmatched/duplicate pages), and the upload tool runs an automated SSN scan safeguard (`api/app/controllers/api/v1/admin/quickbooks_stub_uploads_controller.rb`). Because employees already received paper copies at payment, posting PDFs provides convenient archival access rather than altering historical wage records.
2. **For future clients whose legacy QuickBooks PDFs show >4 SSN digits:**
   - **Yes — redact before posting.** Under **9 GCA § 48.20** `[Confirmed primary]`, personal information is considered "redacted" only if **no more than 5 digits of an SSN** are accessible (showing only the last 4 digits — `XXX-XX-1234` — satisfies both Guam's breach-redaction threshold and IRS TTIN standards under `26 CFR 301.6109-4`). Never post a PDF containing a full 9-digit SSN in the employee app.
   - **Labeling:** Keep the original unredacted employer archival file (if needed for audit) securely offline/admin-only, and label any redacted employee-facing PDF accurately — e.g., **"Historical QuickBooks stub (SSN redacted)"** rather than claiming it is an unaltered "Original QuickBooks stub." That avoids any evidentiary confusion in a wage dispute while keeping employee copies safe.

**Confidence:** **High** for MoSa's (no full SSNs); **High** on redacting and clearly labeling any future client's redacted historical PDFs.

---

### B5. Client Managers Approving Employees' Home-Address Changes

**Question:** How should responsibility be allocated in the CSA if a client manager approves an inaccurate or fraudulent address? Should Cornerstone confirmation be required before mailing a W-2GU to a newly changed address? Should the app send a notice to the employee's prior email/address when an address changes?

**Researched Position:**
1. **Responsibility allocation in CSA/pilot agreement:** The **employer** controls employee master-record accuracy and designates which client managers hold `manager` access (`api/app/models/user.rb`, `api/app/controllers/concerns/client_portal_access.rb`). Because the app blocks self-approval (`api/app/controllers/api/v1/client/employee_change_requests_controller.rb:116`) and requires a fresh second factor from the employee to submit the request, responsibility for verifying and approving a home-address change rests with the **employer** — and the CSA/pilot carve-out states that the employer is responsible for client-manager approvals.
2. **Cornerstone confirmation before mailing W-2GUs:** Under `26 CFR 31.6051-1(a)/(d)`, the employer must furnish W-2GUs (Copies B and C) to the employee's last known address (or via electronic delivery with consent under `(j)`). Cornerstone's **Changes to confirm** workflow (`api/app/controllers/api/v1/admin/employee_contact_changes_to_confirm_controller.rb`) already flags every applied address change for Cornerstone staff review without blocking payroll runs. **Operational rule:** As part of the **Year-End W-2GU Readiness Checklist**, Cornerstone staff should clear all pending **Changes to confirm** address items before generating final paper W-2GU print batches so W-2GUs are not mailed to unreviewed addresses.
3. **Prior-email notification on address change (recommended anti-fraud enhancement):** Sending an automated security alert to the employee's verified email on file (and, if changed within 30 days of year-end, noting the prior address on **Changes to confirm**) is a low-cost anti-fraud safeguard against W-2 redirection. Not legally mandated by Guam or federal statute, so it does not block the pilot, but is logged as a recommended follow-up hardening item.

**Confidence:** **High** on employer responsibility and year-end confirmation checklist; **Medium** on whether any additional notice is warranted beyond standard fraud hygiene.

---

## Summary Matrix

| Question | Topic | Working Position | Confidence | Parallel Specialist Follow-Up |
|---|---|---|---|---|
| **A1** | Electronic pay stubs (`22 GCA § 3212(a)`, `18 GCA Ch. 91`) | Explicit click-through + downloadable/printable PDF + indefinite paper option; paper continues in M4 | High (M4) / Medium (e-only) | Guam DOL (Letter 2) + Guam employment lawyer |
| **A2** | Record retention (`17 GAR § 4104(b)` vs `22 GCA § 3212(a)`) | Found `17 GAR § 4104(b)` (6 years); keep payroll & stubs 6 years, tax 4+ years, I-9 per `8 CFR 274a.2` | High | Guam DOL (Letter 2) on "in or about the premises" |
| **A3** | FTC Safeguards Rule (`16 CFR 314`, `314.6`) | Cornerstone covered; MoSa's employees likely not Cornerstone "consumers"; § 314.4 controls implemented or scheduled (relying on § 314.6 until scheduled items complete) | High (controls) / Medium (scope) | Privacy/regulatory counsel + Cornerstone WISP adoption |
| **A4** | IRC § 7216 & Guam mirror code (`48 U.S.C. § 1421i`) | Pure payroll outside Ch. 1, **BUT** Ch. 1 overlap triggers `§ 301.7216-2(d)`/`-3`/`-3(b)(4)` for Singapore servers — AND under Guam mirror code ("Guam" for "United States"), potentially U.S.-mainland sub-processors too | Medium (M4) / **Low (HIGH-RISK overlap)** | **CPA / tax counsel (TOP PRIORITY)** |
| **A5** | Breach notice (`9 GCA § 48.30`, `16 CFR 314.4(j)`) | `9 GCA Ch. 48` is main payroll breach law (employees likely not GLBA consumers); Employer = owner; Shimizu = maintainer (24h/72h); Cornerstone = maintainer/possible licensee | High (Shimizu/Employer) / Medium (Cornerstone) | **Guam lawyer in CSA/DPA (HIGH PRIORITY)** |
| **A6** | CSA, PSP vs Reporting Agent, GBOA (`22 GCA § 35117`, `ET §§ 1.150.040, 1.700.040`) | Cornerstone = PSP (no Form 8655); two-agreement CSA + DPA structure; written client notice & confidentiality | High (IRS/confidentiality) / Medium (caps/GBOA) | **Guam lawyer + CPA (HIGH PRIORITY for CSA/DPA)** |
| **B1** | Mandatory MFA (`16 CFR 314.2(k)`) & Clerk SMS (`FCC 24-24`, `26-67`) | Password/passkey + SMS/TOTP meets § 314.2(k); Clerk SMS is transactional 2FA; Terms/Privacy wording reconciled | High | Privacy/comms lawyer (low residual) |
| **B2** | Pilot client admin's Wave 0 carve-out | Conditional written pilot agreement with liability cap, disclaimer & limited indemnity incorporating WISP Addendum | High (Wave 0) / Medium (beyond Wave 0) | **Guam lawyer (HIGH PRIORITY — verify carve-out liability terms & draft CSA/DPA)** |
| **B3** | Support "Sign in as" (view-only now; M4-13 later) | Disclosed in Privacy Notice & carve-out; M4-13 deferred with hard blocks on personal legal acts | High (view-only) / Medium (M4-13) | Guam lawyer before enabling M4-13 |
| **B4** | QuickBooks historical stubs | MoSa's has no full SSNs; redact >4 SSN digits (`9 GCA § 48.20`) & label "(SSN redacted)" for future clients | High | Privacy lawyer only if future clients have unredacted PDFs |
| **B5** | Client-approved address changes | Employer owns approval accuracy; clear Changes to confirm before W-2GU mailing; alert email recommended | High | Guam lawyer in CSA; optional product notice follow-up |
