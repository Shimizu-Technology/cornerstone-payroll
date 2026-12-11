# Written Pilot Agreement & First-User Carve-Out (MoSa's Hotbox — Milestone 4)

- **Document Version:** `2026-12-11` (aligned with `EmployeeTermsVersion` `2026-12-11`)
- **Effective Date:** December 11, 2026
- **Status:** Final — ready for signature by MoSa's Hotbox (owners), First Pilot User (Client Manager), Cornerstone Accounting and Business Management, and Shimizu Technology.
- **Privacy note:** Store the completed, signed copy in Cornerstone's private compliance folder. **Never commit signed copies or personal emails/phone numbers to Git.**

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
   - viewing only the First Pilot User's **own** payroll records (pay stubs, historical 2026 QuickBooks pay history, and supplemental 2026 Form W-2GU copy once posted) and testing self-service contact updates and employer-reviewed home-address requests (which require approval by an Employer owner or Cornerstone—nobody can approve their own address change).
2. **Optional Wave 0 expansion to Employer Owners:** If checked in Section 10 below, this Agreement also covers Employer's two owners joining Wave 0 to claim their own employee records and complete one full admin pay period alongside the First Pilot User. **No other MoSa's employee may be invited until Wave 1 readiness gates are complete.**
3. **Features intentionally OFF during this pilot:**
   - **No bank/direct-deposit changes** in the app (hard-locked off);
   - **No electronic-only delivery** (`delivery_consent` off);
   - **No time tracking, geolocation, biometrics, or M5 onboarding/W-4/document uploads**;
   - **No acting-for-user support mode** ("Sign in as" is strictly view-only).

## 3. Paper Payroll Records Continue Unchanged

**Paper pay stubs, paper checks/payment advices, and paper 2026 Form W-2GUs continue for every MoSa's employee (including the First Pilot User and Employer owners) throughout this pilot.** The employee app provides an additional digital copy only and does not replace any statutory paper statement under 22 GCA § 3212(a) or federal/Guam W-2GU furnishing rules.

## 4. Terms, Privacy Notice, and Parallel Specialist Review

1. **Versioned, editable documents:** The First Pilot User and Employer acknowledge that the Employee App Terms of Use (`Version 2026-12-11`) and Employee Privacy Notice (`Version 2026-12-11`) apply to use of the employee app during this pilot.
2. **Parallel specialist review:** Outside legal and Guam agency reviews (tracked in `docs/legal/SPECIALIST_REVIEW_LIST.md`) are running in parallel rather than delaying this pilot. If specialist or agency feedback calls for updated wording, Shimizu and Cornerstone will publish a new immutable version of the Terms or Privacy Notice and notify Employer and pilot users.
3. **Voluntary participation; no employment impact:** Participation by the First Pilot User is completely voluntary and does not create or modify any employment contract, compensation, or terms of employment. Either the First Pilot User or Employer may end pilot participation at any time with zero adverse employment consequence.

## 5. Technical Safeguards Required Before Access Opens

Shimizu and Cornerstone confirm that before any pilot invitation is sent, the following production controls are active:

- **Mandatory two-step sign-in (MFA)** enforced globally (`REQUIRE_MFA=true`) for staff, client admins, and employees (SMS verification codes via Clerk or authenticator app, plus backup codes);
- **Database-level company separation (PostgreSQL RLS)** enforced across all protected payroll tables with the live-client fail-closed drift guard active;
- **Field-level encryption** of SSNs and bank numbers in PostgreSQL, HTTPS in transit, and SSN truncation to the last 4 digits on pay stubs and employee W-2GU copies;
- **Cornerstone WISP adoption (Gate G2)** including Shimizu's Platform Security Addendum (`2026-12-11`); and
- **Cornerstone internal acceptance (Gate G8a)** and live passive security scan (Gate G9).

## 6. Interim Confidentiality, Data Protection & CPA Third-Party Authorization

Until a long-form Client Service Agreement (CSA) and Data Processing Addendum (DPA) are executed by Employer, Cornerstone, and Shimizu:

1. **Ownership & CPA Confidentiality (`22 GCA § 35117`; `AICPA ET § 1.700.040`):** Employer owns its payroll records. Employer expressly authorizes Cornerstone to use Shimizu Technology and the Cornerstone Payroll platform (and the sub-processors listed in the Employee Privacy Notice, `Version 2026-12-11`) to process Employer's payroll and operate this pilot. Shimizu agrees to keep all Employer and employee payroll information strictly confidential and to use it solely to provide, secure, and support the platform—never to sell personal information, use it for advertising, or train AI models.
2. **Safeguards Incorporation (`16 CFR 314.4(f)(2)`):** Shimizu's **Platform Security Addendum to Cornerstone's WISP (`2026-12-11`)** is incorporated into this Agreement by reference and binds Shimizu to maintain the technical and administrative safeguards described therein.
3. **Hosting Location Disclosure:** Employer acknowledges that Cornerstone Payroll's application servers (Render), primary database (Neon), and encrypted document backups (AWS S3) are hosted in **Singapore**, and other sub-processors (Cloudflare, Netlify, Clerk, Resend, Google, and optional scrubbed PostHog/Sentry when enabled) operate in the United States or other countries.
4. **Payroll-Only Data Boundary (`IRC § 7216`):** Cornerstone Payroll is used solely for employer payroll processing and W-2GU furnishing during this pilot, not as a Chapter 1 income tax preparation repository.
5. **View-Only Support Access:** Employer authorizes designated Cornerstone `super_admin` staff (with support-view permission) to use time-limited (30-minute max), fresh-2FA, written-reason, strictly view-only "Sign in as" sessions to troubleshoot pilot issues. Every session is logged and visible in Employer's **Support access** page.
6. **Breach Notification (`9 GCA § 48.30`; `16 CFR 314.4(j)`):** If Shimizu discovers unauthorized access to or acquisition of unencrypted Employer or employee personal information, Shimizu will contain the event and notify Cornerstone and Employer **as soon as practicable and no later than 24 hours after confirmation** (and in all cases within 72 hours of discovery), and will cooperate fully in investigation and any resident notices (`9 GCA § 48.30(a)`) or FTC notices (`16 CFR 314.4(j)`).

## 7. Employer Responsibilities

1. **Payroll & Tax Responsibility:** Consistent with IRS rules (`IRS Pub 15-A`), Employer remains legally responsible for timely tax deposits, tax filings (Employer continues to sign its own Form 941s; Cornerstone acts as a Payroll Service Provider without Form 8655), ACH origination from Employer's own bank, and underlying employment/wage compliance.
2. **Client Manager Approvals:** Employer is responsible for the accuracy of employee contact records entered by its managers and for any employee home-address change approved by a MoSa's client manager.
3. **Printed Codes:** Only Cornerstone staff may generate one-time printed sign-up codes; Employer managers send email invitations only to employees' own personal email addresses.

## 8. Revocation & Immediate Off-Switch

Any party may revoke this Agreement or pause the pilot **immediately at any time** by written notice (email is sufficient). Upon notice, Cornerstone or Shimizu will revoke the First Pilot User's employee link or switch off `employee_portal_enabled` for MoSa's (taking effect within approximately one minute). Revoking pilot access does not affect underlying payroll processing or Employer's access to its payroll records.

## 9. Governing Law

This Agreement is governed by the laws of Guam.

---

## 10. Wave 0 Scope Election & Signatures

**Wave 0 scope (Employer owners check one):**
- [ ] **First Pilot User only** (MoSa's Client Manager)
- [ ] **First Pilot User + Employer Owners** (all three MoSa's client admins for one full admin pay period before Wave 1)

**1. MoSa's Hotbox (Employer — Owner Authorization)**
- Printed Name & Title: `________________________________________`
- Signature: `________________________________________` · Date: `______________`
- Co-Owner Printed Name & Title (optional): `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**2. First Pilot User (MoSa's Client Manager — Individual Employee Acknowledgment)**
*I have read this Pilot Agreement, the Employee App Terms of Use (Version 2026-12-11), and the Employee Privacy Notice (Version 2026-12-11). I understand my participation is voluntary, paper pay stubs and W-2GUs continue, and I may opt out at any time.*
- Printed Name: `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**3. Cornerstone Accounting and Business Management**
- Printed Name & Title: `________________________________________`
- Signature: `________________________________________` · Date: `______________`

**4. Shimizu Technology**
- Printed Name & Title: `Leon Shimizu, Owner`
- Signature: `________________________________________` · Date: `______________`
