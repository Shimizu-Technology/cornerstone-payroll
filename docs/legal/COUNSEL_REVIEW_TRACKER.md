# Counsel review tracker

Items that need a lawyer's review or approval before **real employees** use the feature they belong to. Work on these items is not held for counsel: the code is built, reviewed, merged and deployed **switched off**, using clearly marked draft wording. Counsel's approved text replaces the draft before a company is switched on for real employees (gate G1 in `docs/MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md` §3).

The demo company uses the same draft wording, so it can be tested end to end before counsel replies.

| # | Item | Where it lives | Status | Blocks |
|---|---|---|---|---|
| 1 | Employee App Terms of Use and Privacy Notice | Employee sign-up and claim clickwrap checkbox (`web/src/employee/signup.tsx`) and the **Terms and privacy** links on Help (`web/src/employee/help.tsx`). The checkbox and Help links use the server-published version. The API requires that version and records it in the sign-up or claim audit. Both draft texts are in `web/deploy/employee/legal/`. Counsel must review both before any real employee is invited. Review against [PR #547, counsel packet §6.2](https://github.com/Shimizu-Technology/cornerstone-payroll/pull/547/files), including roles, support access, subprocessors, security and breach notice, retention and former-employee access, corrections, delivery consent, and contact details. | Draft wording; awaiting counsel | First real-employee invitation |
| 2 | Electronic pay statement consent (Guam UETA) | Draft text: `api/db/migrate/20261126000300_seed_draft_delivery_disclosures.rb` and `api/app/services/delivery_disclosures/draft_seeds.rb`. Screen: **Electronic pay statements** on My info (`web/src/employee/consent.tsx`), behind `employee_portal.features.delivery_consent`. Approved text goes in as a **new** disclosure version; existing rows can't be edited. | Draft wording; awaiting counsel | Electronic-only pay statements (paper continues in the pilot) |
| 3 | Electronic W-2GU consent disclosure (26 CFR 31.6051-1(j)) | Same files as item 2. Screen: **Electronic Form W-2GU** on My info and Tax forms (`web/src/employee/consent.tsx`), with the test-PDF step. M4-5 W-2GU copies: `docs/EMPLOYEE_APP_W2GU_COPIES.md`. | Draft wording; awaiting counsel | Electronic-only W-2GU (paper continues in the pilot) |
| 4 | W-2GU "tax document available" notice email | M4-5 notice email: `api/app/services/employee_documents/tax_form_notice.rb`, sent by `DispatchEmployeeTaxFormNoticesJob` | Wording follows the regulation; counsel to confirm | Real-employee W-2GU posting |
| 5 | Safeguards Rule review, including whether two-step sign-in must cover employees viewing their own records | M4-1 / two-step sign-in rollout | Awaiting counsel | Real-employee go-live |
| 6 | IRC § 7216 review | Employee app and Cornerstone's use of tax-return data | Awaiting counsel | Real-employee go-live |
| 7 | Breach notification obligations | Incident response section of the WISP addendum | Awaiting counsel | Real-employee go-live |
| 8 | Client Service Agreement and Data Processing Addendum (Cornerstone ↔ Shimizu Technology) | Contract, outside the code | Awaiting counsel | Real-employee go-live (or a counsel-cleared pilot carve-out) |
| 9 | DRT answer on electronic W-2GU copies and truncated SSNs | Agency inquiry (sent by Cornerstone) | Draft letter ready | Electronic-only W-2GU |
| 10 | Pilot carve-out for the first real user, if used instead of full review | Signed by the client's owners and the first user | Not started | First real user only |
| 11 | Public Privacy Policy & Employee Privacy Notice — Analytics (PostHog) disclosure | `web/src/pages/legal/PrivacyPolicy.tsx` (`#cookies` — Analytics paragraph and service providers table; also linked as the employee Privacy Notice until counsel publishes a separate document in item #1). Describes anonymous device-level usage events through PostHog (app surface, staff role on the staff site only, page route templates with IDs removed, no names, emails, company or user IDs, no text or form contents, no session recordings, IP addresses discarded, honoring Do Not Track / Global Privacy Control). | Draft wording; awaiting counsel | Enabling `VITE_PUBLIC_POSTHOG_ENABLED=true` for real users |
| 12a | Self-service Form W-4 signing text and process | See item 12a below. | Draft wording; awaiting counsel | Real-employee self-service W-4 activation and signing |
| 12b | In-person assisted Form W-4 signing ceremony, facilitator photo-ID attestation, acceptable ID-type list, and isolated device handoff | Draft wording and ceremony versioning: `api/app/models/w4_ceremony_version.rb` (`ceremony_kind = 'assisted_in_person'`), `api/app/models/employee_w4_assisted_session.rb`, `api/app/services/w4_assisted_signing.rb`, and isolated signing UI `web/src/pages/AssistedW4SignPage.tsx` (behind `hr.w4_assisted_signing`, off by default, requires company-specific counsel approval and recorded Guam DRT guidance for real companies). Covers 26 CFR §31.3402(f)(5)-1(c)(2)(i), (iv) and (v), Guam UETA (18 GCA Ch. 91), facilitator photo-to-person and ID-name-to-worker attestation (recording only ID type, never ID number or image), server-verified manager Clerk sign-out before single-use launch-grant redemption, strict Sign screen order, and controlled full-SSN agency reproduction via `employee_tax_id_history`. | Draft wording; awaiting counsel | Real-employee `hr.w4_assisted_signing` activation (demo company may test draft wording) |
| 12c | Electronic Form W-9 (Rev. March 2024) signing ceremony, mailbox-to-payee verification, and Guam DRT acceptance | Draft wording and ceremony versioning: `api/app/models/w9_ceremony_version.rb`, `api/app/services/w9_form_edition.rb`, `api/app/services/w9_signing_service.rb`, `api/app/services/w9_invite_service.rb`, and contractor UI `web/src/pages/PublicW9SignPage.tsx` (behind `hr.w9_digital`, off by default). Covers IRS Announcement 98-27 / Pub. 1179 Part II perjury certification, item 2 backup withholding strikeout, "Applied For" 60-day follow-up rule, Form W-8/8233 redirect for non-U.S. persons, out-of-band email binding + 6-digit OTP verification, and Guam DRT confirmation that electronic Form W-9 records are accepted under mirror-code administration. Approved wording and DRT confirmation are inserted as a new immutable `w9_ceremony_versions` row. | Draft wording; awaiting counsel and DRT confirmation | Real-contractor electronic W-9 invites and e-signing (demo company may test draft wording; signed paper W-9 uploads behind `hr.w9_digital` + `hr.signed_form_uploads` are not blocked) |
| 12d | W-4 agency lock-in and renewal notices | Draft decrease notice in `api/app/services/w4_lock_in_guard.rb`, letter date guidance in the staff recorder, and renewal and lapse copy in `api/app/services/portal_notifications/email.rb`. Confirm Guam agency terminology, the employee copy deadline and the effective-date language, and what to tell a worker whose form cannot be used. | Draft wording; awaiting counsel | Real use of the new draft notices |

## How an item is closed

1. Counsel's approved text or answer is recorded (privately; the review packet and cover email are drafted separately and are not in this public repository).
2. The draft wording in the app is replaced in a normal pull request, reviewed and deployed.
3. This table's status becomes **Approved** with the date and the pull request.

## Related

- Build plan: `docs/MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md` (§3 gates, §4 M4-6, M4-8, §8a)
- Demo company plan: `docs/DEMO_COMPANY_PLAN_2026-11-25.md`
- Go-live runbook (where each item gates a step): `docs/rollout/M4_GO_LIVE_RUNBOOK.md` §1 and G1

## Paper follow-up after an undeliverable tax form notice

Confirm the Guam-specific requirements for Form W-2GU, including whether a
mailed availability notice alone suffices and how a verified corrected address
affects the obligation. Pending counsel review, staff should mail the paper
form and its availability notice within 30 calendar days of the
undeliverable event. The app keeps the employee's consent and records mailing
through the Year-end checklist. See [26 CFR 31.6051-1(j)(5)(ii)](https://www.govinfo.gov/content/pkg/CFR-2025-title26-vol17/pdf/CFR-2025-title26-vol17-sec31-6051-1.pdf).

## 12a. Self-service Form W-4 signing text

Review the draft version `self-service-2026-12-draft`. It presents the IRS Step 5 jurat, a notice that selecting **Sign W-4** makes that declaration, and the option to furnish a paper Form W-4. The switch and signing API require a current, company-scoped `self_service` ceremony with a recorded counsel approval, a Guam DRT answer reference, Digital W-4, and enforced two-step sign-in. Signing needs a fresh second factor. Demo companies can use clearly labeled draft wording and a simulated DRT approval. Record counsel’s approval as a new immutable version. See the [digital W-4 plan, §2.1 and §12.1](../plans/DIGITAL_W4_PLAN_2026-12.md).

## 12b. Assisted in-person Form W-4 signing

Review the draft version `assisted-in-person-2026-12-draft`, facilitator in-person photo-ID attestation wording, controlled acceptable government photo ID list (`guam_driver_license`, `guam_id`, `us_passport`, `passport_card`, `military_id`, `permanent_resident_card`, `employment_authorization_card`, `compact_passport_fsm_rmi_palau`, `other_government_photo_id`), and assisted-mode employee notice (*"You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you. You can still give your employer a paper Form W-4 instead."*). For real companies, activation and assisted signing require a current, company-scoped `assisted_in_person` version with recorded counsel approval and the recorded Guam DRT answer. Both also require Digital W-4, the W4-5 pre-sign lock-in guard, and a configured proxy secret. The production handoff verifies the staff-site assertion. Demo companies may use labeled draft wording and a simulated DRT approval. Turning on the feature requires the administrator’s fresh second factor. Real-client launches require the facilitator’s fresh second factor. See the [digital W-4 plan, §2.1, §3.8, §7 and §12.1](../plans/DIGITAL_W4_PLAN_2026-12.md).
