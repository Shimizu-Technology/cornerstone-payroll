# Written Pilot Agreement & First-User Carve-Out (Pilot Client — Milestone 4)

- **Document Version:** `2026-12-12` (aligned with `EmployeeTermsVersion` `2026-12-12`)
- **Effective Date:** December 12, 2026
- **Supersedes:** [`2026-12-11`](pilot-carve-out-first-admin-2026-12-11.md). Changes: §6.3 now says the application servers, primary database and encrypted document backups are hosted in the United States (Oregon), not Singapore, after the region move on December 12, 2026; the Employee Privacy Notice, Platform Security Addendum and `EmployeeTermsVersion` references point at their `2026-12-12` versions. The Employee App Terms of Use text is unchanged (`Version 2026-12-11`). Under §4.2, Employer and pilot users are notified of the new version.
- **Status:** Final — ready for signature by MoSa's Hotbox (pilot client owners), pilot client's day-to-day admin (First Pilot User), Cornerstone Accounting and Business Management, and Shimizu Technology.
- **Privacy note:** Store the completed, signed copy in Cornerstone's private compliance folder. **Never commit signed copies or personal names, emails, or phone numbers to Git.**

---

## 1. Parties

This Pilot Agreement ("Agreement") is entered into as of the last signature date below by and among:

1. **MoSa's Hotbox** ("Employer" or "MoSa's"), acting through its authorized owner(s);
2. **First Pilot User** (MoSa's day-to-day Client Manager, signing individually as a pilot employee user);
3. **Cornerstone Accounting and Business Management** ("Cornerstone"), Employer's payroll service provider; and
4. **Shimizu Technology** ("Shimizu"), builder and operator of the Cornerstone Payroll software platform.

## 2. Purpose and Limited Pilot Scope

Employer, Cornerstone, and Shimizu are piloting the Milestone 4 Cornerstone Payroll **client portal** and **employee app** (`mosas.shimizu-technology.com`, no time tracking) prior to general employee rollout (Wave 1) and while parallel outside legal and agency reviews continue.

1. **Wave 0 — First Pilot User only (initial phase):** Access to the employee app is initially limited to the **First Pilot User** (who already manages payroll day-to-day for MoSa's) for:
   - testing and administering MoSa's client portal (`manager` role: reviewing contact details, viewing support-access logs, and preparing rollout settings); and
   - viewing only the First Pilot User's **own** payroll records (pay stubs, historical 2026 QuickBooks pay history, and supplemental 2026 Form W-2GU Copies B and C once posted) and testing self-service contact updates and employer-reviewed home-address requests (which require approval by an Employer owner or Cornerstone—nobody can approve their own address change).
2. **Optional Wave 0 expansion to Pilot Client Owners:** If checked in Section 11 below, this Agreement also covers Employer's two owners joining Wave 0 to claim their own employee records and complete one full admin pay period alongside the First Pilot User. **No other MoSa's employee may be invited until Wave 1 readiness gates are complete.**
3. **Features intentionally OFF during this pilot:**
   - **No bank/direct-deposit changes** in the app (hard-locked off);
   - **No electronic-only delivery** (`delivery_consent` off);
   - **No time tracking, geolocation, biometrics, or M5 onboarding/W-4/document uploads**;
   - **No acting-for-user support mode** ("Sign in as" is strictly view-only).

## 3. Paper Payroll Records Continue Unchanged

**Paper pay stubs, paper checks/payment advices, and paper 2026 Form W-2GUs continue for every MoSa's employee (including the First Pilot User and Employer owners) throughout this pilot.** The employee app provides an additional digital copy only and does not replace any statutory paper statement under `22 GCA § 3212(a)` or `26 CFR 31.6051-1(a)/(d)`.

## 4. Terms, Privacy Notice, and Parallel Specialist Review

1. **Versioned, editable documents:** The First Pilot User and Employer acknowledge that the Employee App Terms of Use (`Version 2026-12-11`) and Employee Privacy Notice (`Version 2026-12-12`) apply to use of the employee app during this pilot.
2. **Parallel specialist review:** Outside legal and Guam agency reviews (tracked in `docs/legal/SPECIALIST_REVIEW_LIST.md`) are running in parallel rather than delaying this pilot. If specialist or agency feedback calls for updated wording, Shimizu and Cornerstone will publish a new immutable version of the Terms or Privacy Notice and notify Employer and pilot users.
3. **Voluntary participation; no employment impact:** Participation by the First Pilot User is completely voluntary and does not create or modify any employment contract, compensation, or terms of employment. Either the First Pilot User or Employer may end pilot participation at any time with zero adverse employment consequence.

## 5. Technical and Operational Conditions Precedent (Required Before Invitations Are Sent)

No pilot invitation may be issued to the First Pilot User (or to pilot client owners) until **all** of the following conditions are satisfied:

1. **Controls already live in production as of signing (must remain active throughout the pilot):**
   - Mandatory two-step sign-in (MFA) enforced globally (`REQUIRE_MFA=true`) for staff, client admins, and employees (SMS verification codes via Clerk or authenticator app, plus backup codes);
   - Database-level company separation (PostgreSQL RLS) enforced across all protected payroll tables with the live-client fail-closed drift guard active; and
   - Field-level encryption of SSNs and bank numbers in PostgreSQL, HTTPS in transit, and SSN truncation to the last 4 digits on pay stubs and employee W-2GU copies.
2. **Pre-invitation gates to be completed before any pilot invitation is issued (not represented as complete on the signing date unless already signed off):**
   - **Gate G2:** Cornerstone's Qualified Individual adopts Cornerstone's firm-wide WISP together with Shimizu's Platform Security Addendum (`2026-12-12`);
   - **Gate G8a:** Cornerstone completes internal acceptance testing and signs off G8a;
   - **Gate G9:** Shimizu completes and archives the live passive OWASP ZAP baseline security scan on `mosas.shimizu-technology.com` and the production employee API; and
   - **Terms Activation:** `EmployeeTermsVersion` `2026-12-12` is published and active on the employee API.

## 6. Interim Confidentiality, Data Protection & CPA Third-Party Authorization

Until a long-form Client Service Agreement (CSA) and Data Processing Addendum (DPA) are executed by Employer, Cornerstone, and Shimizu:

1. **Ownership & CPA Confidentiality (`22 GCA § 35117`; `AICPA ET §§ 1.150.040, 1.700.040`):** Employer owns its payroll records. Employer expressly authorizes Cornerstone to use Shimizu Technology and the Cornerstone Payroll platform (and the sub-processors listed in the Employee Privacy Notice, `Version 2026-12-12`) to process Employer's payroll and operate this pilot. Shimizu agrees to keep all Employer and employee payroll information strictly confidential and to use it solely to provide, secure, and support the platform—never to sell personal information, use it for advertising, or train AI models.
2. **Safeguards Incorporation (`16 CFR 314.4(f)(2)`):** Shimizu's **Platform Security Addendum to Cornerstone's WISP (`2026-12-12`)** is incorporated into this Agreement by reference and requires Shimizu to maintain the implemented safeguards and use commercially reasonable efforts to complete the scheduled operational items described therein.
3. **Hosting Location Disclosure:** Employer acknowledges that Cornerstone Payroll's application servers (Render), primary database (Neon), and encrypted document backups (AWS S3) are hosted in the **United States (Oregon)**, and other sub-processors (Cloudflare, Netlify, Clerk, Resend, Google, and optional scrubbed PostHog/Sentry when enabled) operate in the United States or other countries.
4. **Payroll-Only Data Boundary (`IRC § 7216` / `48 U.S.C. § 1421i`):** Cornerstone Payroll is used solely for employer payroll processing and W-2GU furnishing during this pilot, not as a Chapter 1 income tax preparation repository.
5. **View-Only Support Access:** Employer authorizes designated Cornerstone `super_admin` staff (with support-view permission) to use time-limited (30-minute max), fresh-2FA, written-reason, strictly view-only "Sign in as" sessions to troubleshoot pilot issues. Every session is logged and visible in Employer's **Support access** page.
6. **Breach Notification (`9 GCA § 48.30`; `16 CFR 314.4(j)`):** If Shimizu discovers unauthorized access to or acquisition of unencrypted Employer or employee personal information, Shimizu will contain the event and notify Cornerstone and Employer **as soon as practicable and no later than 24 hours after confirmation** (and in all cases within 72 hours of discovery), and will cooperate reasonably in investigation and any required Guam resident notices (`9 GCA § 48.30(a)`).

## 7. Employer Responsibilities

1. **Payroll & Tax Responsibility:** Consistent with IRS rules (`IRS Pub 15-A`), Employer remains legally responsible for timely tax deposits, tax filings (Employer continues to sign its own Form 941s; Cornerstone acts as a Payroll Service Provider without Form 8655), ACH origination from Employer's own bank, and underlying employment/wage compliance.
2. **Client Manager Approvals:** Employer is responsible for the accuracy of employee contact records entered by its managers and for any employee home-address change approved by a MoSa's client manager.
3. **Printed Codes:** Only Cornerstone staff may generate one-time printed sign-up codes; Employer managers send email invitations only to employees' own personal email addresses.

## 8. Warranty Disclaimer, Limitation of Liability, and Limited Mutual Indemnity

1. **Pilot Warranty Disclaimer:** Because this is a limited Wave 0 pilot and paper payroll records continue unchanged as the authoritative copy, the employee app and pilot portal features are provided **"as is" and "as available."** To the maximum extent permitted by Guam law, Shimizu and Cornerstone disclaim all implied warranties regarding the pilot software and portal, including implied warranties of merchantability, fitness for a particular purpose, and uninterrupted or error-free operation.
2. **Scope of Section 8; Ordinary Payroll Services Unaffected:** The limitations and caps in this Section 8 apply **solely to claims arising out of or relating to the Milestone 4 pilot software and employee/client portal** under this Agreement. Nothing in this Section 8 limits or modifies Cornerstone's ordinary payroll-service obligations or liability under its separate payroll engagement with Employer.
3. **Exclusion of Indirect Damages; Direct Breach-Response Costs:** To the maximum extent permitted by Guam law, no party is liable to another under this Agreement for indirect, incidental, special, consequential, or punitive damages, or lost profits or business interruption, even if advised of the possibility of such damages. For clarity, reasonable, documented **breach-response costs** directly caused by a breach of unencrypted personal information (specifically: statutory breach notifications, independent forensic investigation, and commercially reasonable credit-monitoring services where required by law or reasonably necessary) are treated as **direct damages**, and are subject to the applicable liability cap in Section 8.4.
4. **Mutual Liability Caps (Pilot Software and Portal Only):** Except for (a) Employer's underlying statutory obligations for wages, payroll taxes, and employer-caused penalties, (b) a party's fraud or willful misconduct, (c) the First Pilot User's individual employee rights preserved under Section 8.6, or (d) liabilities that cannot be limited under Guam law, each party's aggregate cumulative liability arising out of or relating to the pilot software and portal under this Agreement—including confidentiality, security, and breach-response costs—is capped as follows:
   - **Shimizu Technology:** the greater of (i) total platform fees paid **to Shimizu by Cornerstone** for the Cornerstone Payroll platform during the twelve (12) months preceding the event giving rise to the claim, or (ii) **Twenty-Five Thousand U.S. Dollars ($25,000)**;
   - **Cornerstone Accounting and Business Management:** the greater of (i) total payroll-service fees paid **to Cornerstone by Employer** during the twelve (12) months preceding the event giving rise to the claim, or (ii) **Twenty-Five Thousand U.S. Dollars ($25,000)**; and
   - **MoSa's Hotbox (Employer):** the greater of (i) total payroll-service fees paid **by Employer to Cornerstone** during the twelve (12) months preceding the event giving rise to the claim, or (ii) **Twenty-Five Thousand U.S. Dollars ($25,000)** (excluding unpaid service fees and statutory wage/tax obligations).
5. **Limited Mutual Indemnity:** Subject to the applicable liability cap in Section 8.4:
   - **Shimizu** agrees to defend and indemnify Cornerstone and Employer from third-party claims to the extent directly caused by Shimizu's gross negligence, willful misconduct, or material breach of its confidentiality obligations or of **safeguards that are actually implemented** ("In place") under the WISP Platform Security Addendum incorporated in Section 6.2. For clarity, **scheduled operational items or open gaps** referenced in the WISP Platform Security Addendum (such as the scheduled annual penetration test G-7, quarterly access reviews G-9, or future automated disposal tooling) are operational targets and are **not** breach triggers or indemnity triggers under this Agreement;
   - **Cornerstone** agrees to defend and indemnify Shimizu and Employer from third-party claims to the extent directly caused by Cornerstone's gross negligence, willful misconduct, or unauthorized disclosure of client data outside this Agreement; and
   - **Employer** agrees to defend and indemnify Cornerstone and Shimizu from third-party claims (including employee wage, privacy, or tax claims) to the extent directly caused by inaccurate payroll/contact data supplied by Employer, unauthorized or erroneous client-manager approvals under Section 7.2, or Employer's violation of labor or tax law.
6. **Preservation of Individual Employee Rights:** Nothing in this Section 8 waives, limits, or reduces the First Pilot User's individual statutory or legal rights as an employee, including rights under Guam wage-and-hour law (`22 GCA Chapter 3`) and Guam breach-notification law (`9 GCA Chapter 48`).
7. **Interim Nature:** These risk-allocation terms apply during the Wave 0 pilot and will be superseded by the long-form Client Service Agreement and Data Processing Addendum reviewed by Guam counsel (tracked as a HIGH-priority item in `docs/legal/SPECIALIST_REVIEW_LIST.md`).

## 9. Revocation & Immediate Off-Switch

Any party may revoke this Agreement or pause the pilot **immediately at any time** by written notice (email is sufficient). Upon notice, Cornerstone or Shimizu will revoke the First Pilot User's employee link or switch off `employee_portal_enabled` for MoSa's (taking effect within approximately one minute). Revoking pilot access does not affect underlying payroll processing or Employer's access to its payroll records.

## 10. Governing Law

This Agreement is governed by the laws of Guam.

---

## 11. Wave 0 Scope Election & Signatures

**Wave 0 scope (pilot client owners check one):**
- [ ] **First Pilot User only** (pilot client's day-to-day Client Manager)
- [ ] **First Pilot User + Pilot Client Owners** (all three MoSa's client admins for one full admin pay period before Wave 1)

**1. MoSa's Hotbox (Employer — Pilot Client Owner Authorization)**
- Printed Name & Title: `________________________________________`
- Signature: `________________________________________` · Date: `______________`
- Co-Owner Printed Name & Title (optional): `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**2. First Pilot User (Pilot Client's Day-to-Day Admin — Individual Employee Acknowledgment)**
*I have read this Pilot Agreement, the Employee App Terms of Use (Version 2026-12-11), and the Employee Privacy Notice (Version 2026-12-12). I understand my participation is voluntary, paper pay stubs and W-2GUs continue, and I may opt out at any time.*
- Printed Name: `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**3. Cornerstone Accounting and Business Management**
- Printed Name & Title: `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**4. Shimizu Technology**
- Printed Name & Title: `________________________________________`
- Signature: `________________________________________` · Date: `______________`
