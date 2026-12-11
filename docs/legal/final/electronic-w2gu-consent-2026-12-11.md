# Electronic Form W-2GU Delivery Consent (Final — Version 2026-12-11)

- **Model:** `DeliveryDisclosure` (`api/app/models/delivery_disclosure.rb`)
- **Kind:** `w2gu`
- **Version:** `2026-12-11` (compatible with `DeliveryDisclosure` and `EmployeeTermsVersion` versioning convention)
- **Title:** `Electronic Form W-2GU Delivery Consent`
- **Effective Date:** December 11, 2026
- **Status upon activation:** `approved` (inserts a new immutable `delivery_disclosures` row; existing draft row `2026-11-25-draft-1` is never mutated)
- **Rollout posture:** For tax year 2026, **paper Form W-2GUs continue for every employee**. Earliest electronic-only Form W-2GU delivery is tax year 2027.

> **Activation Prerequisites (must be completed before enabling `employee_portal.features.delivery_consent` for W-2GU; item 1 is done):**
> 1. ~~**Build withdrawal confirmation email before activating this consent**~~ — **Built (2026-12-11).** `Api::V1::EmployeePortal::DeliveryConsentsController#withdraw` now schedules `DeliveryConsents::WithdrawalConfirmation`, which emails the employee's verified address on file (through `SendDeliveryConsentWithdrawalConfirmationJob`, with retries and a recurring sweep) stating which consent was withdrawn, the Guam date the withdrawal takes effect, that paper copies will be furnished, and how to consent again (`26 CFR 31.6051-1(j)(3)(v)(B)`). Each withdrawal sends at most one email, and every outcome is audited (`employee_delivery_consents#withdrawal_confirmation_sent`, `_skipped`, `_failed`). With no verified email, the app tells the employee to ask their employer for written confirmation. Email only goes out while `PORTAL_EMAIL_NOTIFICATIONS_ENABLED=true`, so confirm that setting is on before activation. This consent itself is still switched off.
> 2. **Guam DRT written confirmation:** Obtain written DRT confirmation on electronic Form W-2GU furnishing and truncated SSNs (Letter 1 in [agency-inquiry-letters-2026-12-11.md](agency-inquiry-letters-2026-12-11.md)).
> 3. **Employer furnisher authorization:** Obtain written authorization from the employer (as statutory furnisher under `26 U.S.C. § 6051` and `26 CFR 31.6051-1(a)/(j)`) before enabling electronic-only W-2GU furnishing.
> 4. **Verify live email bounce tracking:** Confirm `RESEND_WEBHOOK_SECRET` and signed bounce webhooks are live and verified (`docs/EMPLOYEE_APP_W2GU_COPIES.md`).

> **Fill Before Activation (replace every bracketed business contact field before inserting the `DeliveryDisclosure` row — never insert personal employee data):**
> - `[Employer Payroll Department]` — employer's designated payroll department or role title
> - `[Employer Business Mailing Address]` — employer's business street/P.O. Box mailing address
> - `[Employer Business Phone]` — employer's business phone number
> - `[Employer Business Email]` — employer's business payroll email address
> - `[Cornerstone Business Mailing Address]` — Cornerstone Accounting and Business Management's business mailing address
> - `[Cornerstone Payroll Support Email]` — Cornerstone Accounting and Business Management's payroll support email address

- **Compliance note (`26 CFR 31.6051-1(a), (d), (j)`):** Addresses paper furnishing absent consent (`(a)`, `(d)`, `(j)(3)(ii)`), scope and duration (`(j)(3)(iii)`), paper copy requests (`(j)(3)(iv)`), withdrawal procedures and written email confirmation with effective date (`(j)(3)(v)(A)–(B)`, `(j)(2)(ii)`, `(j)(7)`), termination of electronic furnishing (`(j)(3)(vi)`), employee contact updates and employer notice of contact-info changes (`(j)(3)(vii)`), hardware/software requirements, posting duration (`(j)(6)`), and print-and-attach notice (`(j)(3)(viii)`), plus material hardware/software change re-consent (`(j)(2)(iii)`), test-PDF affirmative demonstration (`(j)(2)(i)`), and `IMPORTANT TAX RETURN DOCUMENT AVAILABLE` notice + 30-day bounced-notice fallback (`(j)(5)`). Parallel specialist review remains active in [SPECIALIST_REVIEW_LIST.md](../SPECIALIST_REVIEW_LIST.md).
- **Format note:** The text block below is formatted directly for `DisclosureBody` (`web/src/employee/consent.tsx:44-62`), where blank-line-separated blocks render line 1 as the section heading and lines 2+ as paragraph body text.

---

## Final Disclosure Text (verbatim template for `DeliveryDisclosure#text`)

```text
Paper copy unless you consent
You are not required to consent to receive Form W-2GU (Guam Wage and Tax Statement) electronically. If you do not give consent, or if you select Keep paper, your employer will furnish a paper Form W-2GU as required by law (26 CFR 31.6051-1(a), (d), and (j)(3)(ii)). During the pilot period (including tax year 2026), paper Form W-2GU copies continue for everyone even if you give consent.

Scope and duration of consent
Your consent applies to Form W-2GU (Copies B and C), including any corrected Form W-2c if applicable, furnished for the current tax year and each following tax year until you withdraw your consent, your employer stops offering electronic Form W-2GU furnishing, or your employment ends (26 CFR 31.6051-1(j)(3)(iii)).

How to request a paper copy
Even after consenting to electronic delivery, you may request a paper copy of your Form W-2GU at any time at no charge by contacting your employer's payroll contact ([Employer Payroll Department], [Employer Business Mailing Address], [Employer Business Phone], [Employer Business Email]) or Cornerstone Accounting and Business Management (Payroll Department, [Cornerstone Business Mailing Address], 671-482-8671, [Cornerstone Payroll Support Email]). Requesting a paper copy does not withdraw your consent for future years unless you also withdraw consent (26 CFR 31.6051-1(j)(3)(iv)).

How to withdraw consent, written confirmation, and effective date
You may withdraw your consent at any time in one tap inside the employee app under Tax forms or My info (no extra verification code is required to switch back to paper), or in writing (by mail or email) addressed to your employer's payroll department ([Employer Payroll Department], [Employer Business Mailing Address], [Employer Business Phone], [Employer Business Email]) or Cornerstone Accounting and Business Management (Payroll Department, [Cornerstone Business Mailing Address], 671-482-8671, [Cornerstone Payroll Support Email]) (26 CFR 31.6051-1(j)(3)(v)(A)). Your withdrawal will be confirmed in writing by email to your verified email address on file (and shown immediately in the app), stating the date your withdrawal takes effect (26 CFR 31.6051-1(j)(3)(v)(B)). Withdrawal takes effect prospectively upon receipt for any Form W-2GU not yet furnished, restores paper delivery at no charge, and ensures any affected paper Form W-2GU is furnished within 30 days after receipt if after the regular due date (26 CFR 31.6051-1(j)(2)(ii) and (j)(7)). Withdrawal does not apply to a Form W-2GU already furnished electronically before withdrawal took effect.

When electronic furnishing ends
Electronic furnishing of future Form W-2GUs ends if you withdraw consent, if your employer stops offering electronic Form W-2GU statements, or when your employment ends (26 CFR 31.6051-1(j)(3)(vi)). Former employees receive paper Form W-2GUs mailed to their last mailing address on file, while any electronic Form W-2GU copies already posted in the app remain accessible through the required availability period.

Availability notice and how long your form stays posted
When your Form W-2GU is posted in the employee app, an email notice is sent to your verified personal email address with the subject line IMPORTANT TAX RETURN DOCUMENT AVAILABLE and a link to Tax forms (never amounts or your Social Security number). While electronic W-2GU consent is active, these availability email notices stay turned on. If an availability email bounces as undeliverable, your employer or Cornerstone will send you a paper notice and copy by mail or in person within 30 calendar days (26 CFR 31.6051-1(j)(5)(ii)). Every posted Form W-2GU stays available to view, download, and print in the employee app through at least October 15 of the year following the tax year (or the next business day if October 15 falls on a weekend or legal holiday), and any corrected form stays available through the later of that October 15 date or 90 days after posting (26 CFR 31.6051-1(j)(6)).

Updating contact information and notice of employer contact changes
Keep your personal email address and home mailing address up to date in the employee app under My info, or by notifying your employer's payroll contact listed above. If your employer's or Cornerstone's contact information for payroll or tax-form requests changes, your employer or Cornerstone will notify you in writing (by email to your verified address on file and by updating the app's Help section) with the new contact details (26 CFR 31.6051-1(j)(3)(vii)).

Hardware, software, and printing requirements
To access, view, download, print, and retain Form W-2GU (PDF), you need an internet-connected phone, tablet, or computer, a current web browser (such as Safari, Chrome, Edge, or Firefox), an active personal email account for availability notices, and a standard PDF viewer capable of opening standard PDF files, plus device storage or a printer to keep copies for your tax records. You may be required to print your electronic Form W-2GU and attach it to a Guam or federal income tax return if you file on paper (26 CFR 31.6051-1(j)(3)(viii)). If hardware or software requirements change in a way that creates a material risk that you can no longer access, print, or retain your Form W-2GU, you will be notified in writing and asked to re-confirm your consent in a manner showing you can access the updated format (26 CFR 31.6051-1(j)(2)(iii)).

Confirming you can open PDF files and what we record
Before your electronic Form W-2GU consent can be recorded, you must open the test PDF provided in this app, enter the 6-character confirmation code shown inside it to confirm your device can open our PDF files (26 CFR 31.6051-1(j)(2)(i)), and confirm it is you with two-step verification. The platform records your user account, employee record, this disclosure version and cryptographic digest, your PDF access-proof verification, the date and time, your IP address and browser details, and the date and time if you later withdraw consent.
```
