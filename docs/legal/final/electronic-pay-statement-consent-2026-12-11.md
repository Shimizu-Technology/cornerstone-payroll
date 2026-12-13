# Electronic Pay Statement Delivery Consent (Final — Version 2026-12-11)

- **Model:** `DeliveryDisclosure` (`api/app/models/delivery_disclosure.rb`)
- **Kind:** `pay_statements`
- **Version:** `2026-12-11` (compatible with `DeliveryDisclosure` and `EmployeeTermsVersion` versioning convention)
- **Title:** `Electronic Pay Statement Delivery Consent`
- **Effective Date:** December 11, 2026
- **Status upon activation:** `approved` (inserts a new immutable `delivery_disclosures` row; existing draft row `2026-11-25-draft-1` is never mutated)
- **Rollout posture:** `employee_portal.features.delivery_consent` remains **off** for live clients during Milestone 4; paper pay statements continue for everyone during the pilot.

> **Fill Before Activation (replace every bracketed business contact field before inserting the `DeliveryDisclosure` row — never insert personal employee data):**
> - `[Employer Payroll Department]` — employer's designated payroll department or role title
> - `[Employer Business Mailing Address]` — employer's business street/P.O. Box mailing address
> - `[Employer Business Phone]` — employer's business phone number
> - `[Employer Business Email]` — employer's business payroll email address
> - `[Cornerstone Business Mailing Address]` — Cornerstone Accounting and Business Management's business mailing address
> - `[Cornerstone Payroll Support Email]` — Cornerstone Accounting and Business Management's payroll support email address

- **Correction from prior draft (`api/app/services/delivery_disclosures/draft_seeds.rb:14`):** Fixes the Guam UETA citation from the erroneous `14 GCA Ch. 10` to **`18 GCA Chapter 91`**, adds a specific business contact for paper copy requests and written withdrawals, and adds a notice-and-reconsent clause for material hardware or software requirement changes.
- **Format note:** The text block below is formatted directly for `DisclosureBody` (`web/src/employee/consent.tsx:44-62`), where blank-line-separated blocks render line 1 as the section heading and lines 2+ as paragraph body text.

---

## Final Disclosure Text (verbatim template for `DeliveryDisclosure#text`)

```text
Purpose and scope
This separate consent covers electronic delivery of your itemized pay statements (pay stubs), including any corrected pay statements, through the Cornerstone Payroll employee app for your employment with your employer under 22 GCA § 3212(a) and the Guam Uniform Electronic Transactions Act (18 GCA Chapter 91). During the pilot period, paper pay statements continue for everyone even if you give consent; recording your consent records your preference for future electronic delivery once your employer enables it.

Your right to paper copies at no charge
You are not required to consent to electronic pay statements, and you cannot waive your right to refuse electronic delivery (18 GCA § 91105(c)). If you do not consent, or if you select Keep paper, you will continue to receive paper pay statements at no charge. Even if you consent, you may request a paper copy of any pay statement at any time at no charge by contacting your employer's payroll contact ([Employer Payroll Department], [Employer Business Mailing Address], [Employer Business Phone], [Employer Business Email]) or Cornerstone Accounting and Business Management (Payroll Department, [Cornerstone Business Mailing Address], 671-482-8671, [Cornerstone Payroll Support Email]). Requesting a paper copy does not withdraw your consent unless you also choose to withdraw consent.

Downloading, saving, and printing
Each posted pay statement is provided as a standard PDF file that you can view, download, save, and print freely without restrictions (18 GCA § 91108). Pay statements are posted on or before payday, and any revision is posted as a separate corrected pay statement.

Right to withdraw consent
You may withdraw your consent at any time in one tap inside the employee app under My info (no extra verification code is required to switch back to paper), or in writing (by mail or email) to your employer's payroll contact ([Employer Payroll Department], [Employer Business Mailing Address], [Employer Business Phone], [Employer Business Email]). Withdrawal is recorded immediately, carries no fee or penalty, and restores paper delivery for future pay statements.

How long consent lasts
Your consent stays in effect until you withdraw it, your employer stops offering electronic pay statements, or your employment ends. After your employment ends, you retain read-only app access to your posted pay statements for the period set by your employer (two years by default).

Keeping contact details current
Keep your personal email address and home mailing address current in the employee app under My info, or through your employer's payroll contact listed above, so availability notices and any paper statements reach you.

Hardware and software requirements and future changes
To view, download, save, and print electronic pay statements, you need an internet-connected phone, tablet, or computer, a current web browser (such as Safari, Chrome, Edge, or Firefox), an active personal email address for availability notices, and a standard PDF viewer (such as the viewer built into iOS, Android, Chrome, Safari, or Adobe Acrobat Reader), plus device storage or a printer if you choose to keep copies. If the hardware or software requirements needed to access, print, or retain electronic pay statements change in a way that creates a material risk you can no longer access your statements, you will be notified in writing and asked to re-confirm your consent before electronic-only delivery continues (and paper pay statements remain available at no charge if you do not re-consent).

What we record
When you give consent, you confirm it is you with two-step verification, and the platform records your user account, employee record, this disclosure version and cryptographic digest, the date and time, your IP address and browser details, and the date and time if you later withdraw consent.
```
