# Electronic Form W-2GU Delivery Consent (Final — Version 2026-12-11)

- **Model:** `DeliveryDisclosure` (`api/app/models/delivery_disclosure.rb`)
- **Kind:** `w2gu`
- **Version:** `2026-12-11` (compatible with `DeliveryDisclosure` and `EmployeeTermsVersion` versioning convention)
- **Title:** `Electronic Form W-2GU Delivery Consent`
- **Effective Date:** December 11, 2026
- **Status upon activation:** `approved` (inserts a new immutable `delivery_disclosures` row; existing draft row `2026-11-25-draft-1` is never mutated)
- **Rollout posture:** For tax year 2026, **paper Form W-2GUs continue for every employee**. Earliest electronic-only Form W-2GU delivery is tax year 2027 after Guam DRT confirms acceptance in writing (Letter 1 in [agency-inquiry-letters-2026-12-11.md](agency-inquiry-letters-2026-12-11.md)) and live bounce tracking (`RESEND_WEBHOOK_SECRET`) is verified.
- **Compliance additions over prior draft (`api/app/services/delivery_disclosures/draft_seeds.rb`):** Explicitly covers all `26 CFR 31.6051-1(j)(2)–(7)` elements, including the printing/tax-return attachment warning (`(j)(3)(vii)`/`(viii)`), the October 15 posting duration for **both active and former employees** plus the 90-day floor for corrected forms (`(j)(6)`), the mandatory `IMPORTANT TAX RETURN DOCUMENT AVAILABLE` email notice and 30-day bounced-notice mail/in-person fallback (`(j)(5)`), employer contact-change notice (`(j)(3)(v)`), and recorded audit fields.
- **Format note:** The text block below is formatted directly for `DisclosureBody` (`web/src/employee/consent.tsx:44-62`), where blank-line-separated blocks render line 1 as the section heading and lines 2+ as paragraph body text.

---

## Final Disclosure Text (verbatim for `DeliveryDisclosure#text`)

```text
Paper copy unless you consent
You are not required to consent to receive Form W-2GU (Guam Wage and Tax Statement) electronically. If you do not give consent, or if you select Keep paper, your employer will furnish a paper Form W-2GU as required by law (26 CFR 31.6051-1(j)). During the pilot period (including tax year 2026), paper Form W-2GU copies continue for everyone even if you give consent.

Scope and duration of consent
Your consent applies to Form W-2GU (Copies B and C), including any corrected Form W-2c if applicable, furnished for the current tax year and each following tax year until you withdraw your consent, your employer stops offering electronic Form W-2GU furnishing, or your employment ends.

How to request a paper copy
Even after consenting to electronic delivery, you may request a paper copy of your Form W-2GU at any time at no charge by asking your employer or contacting Cornerstone Accounting and Business Management. Requesting a paper copy does not withdraw your consent for future years unless you also withdraw consent.

How to withdraw consent and when it takes effect
You may withdraw your consent at any time in one tap inside the employee app under Tax forms or My info (no extra verification code is required to switch back to paper), or in writing to your employer. Your withdrawal is confirmed immediately in the app, restores paper delivery at no charge, and takes effect for any Form W-2GU not yet furnished when we receive your withdrawal (with paper furnished within 30 days after receipt if after the regular due date, per 26 CFR 31.6051-1(j)(2)(ii) and (j)(7)). Withdrawal does not apply to a Form W-2GU already furnished electronically before withdrawal took effect.

When electronic furnishing ends
Electronic furnishing of future Form W-2GUs ends if you withdraw consent, if your employer stops providing electronic Form W-2GU statements, or when your employment ends. Former employees receive paper Form W-2GUs mailed to their last mailing address on file, while any electronic Form W-2GU copies already posted in the app remain accessible through the required availability period.

Availability notice and how long your form stays posted
When your Form W-2GU is posted in the employee app, we send an email notice to your verified personal email address with the subject line IMPORTANT TAX RETURN DOCUMENT AVAILABLE and a link to Tax forms (never amounts or your Social Security number). While electronic W-2GU consent is active, these availability email notices stay turned on. If an availability email bounces as undeliverable, your employer or Cornerstone will send you a paper notice and copy by mail or in person within 30 calendar days. Every posted Form W-2GU stays available to view, download, and print in the employee app through at least October 15 of the year following the tax year (or the next business day if October 15 falls on a weekend or legal holiday), and any corrected form stays available through the later of that October 15 date or 90 days after posting (26 CFR 31.6051-1(j)(6)).

Keeping contact details current
Keep your personal email address and home mailing address up to date in the employee app under My info, or by notifying your employer directly. Your employer updates its support contact details in the app's Help section if its contact information changes.

Hardware, software, and printing requirements
To access, view, download, print, and retain Form W-2GU (PDF), you need an internet-connected phone, tablet, or computer, a current web browser (such as Safari, Chrome, Edge, or Firefox), an active personal email account for availability notices, and a standard PDF viewer capable of opening standard PDF files, plus device storage or a printer to keep copies for your tax records. You may need to print your electronic Form W-2GU and attach it to a Guam or federal income tax return if you file on paper. If hardware or software requirements change in a way that creates a material risk that you can no longer access, print, or retain your Form W-2GU, you will be notified and asked to re-confirm your consent.

Confirming you can open PDF files and what we record
Before your electronic Form W-2GU consent can be recorded, you must open the test PDF provided in this app, enter the 6-character confirmation code shown inside it to prove your device can open our PDF files, and confirm it is you with two-step verification. We record your user account, employee record, this disclosure version and cryptographic digest, your PDF access-proof verification, the date and time, your IP address and browser details, and the date and time if you later withdraw consent.
```
