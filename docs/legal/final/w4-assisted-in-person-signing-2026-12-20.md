# In-Person Assisted Form W-4 Signing (Final — Version 2026-12-20)

Counsel tracker item **12b**. Finalized in-house under the December 11, 2026 policy that outside reviews never block ([COUNSEL_REVIEW_TRACKER.md](../COUNSEL_REVIEW_TRACKER.md)). Counsel and Guam DRT review continue in parallel. **This item carries the highest audit risk of 12a–12c** (flagged risk R2 in [M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md](../M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md)).

- **Model:** `W4CeremonyVersion`, one row **per company**
- **Kind:** `assisted_in_person`
- **Version:** `assisted-in-person-2027-final-2026-12-20` (2026 edition, if needed: `assisted-in-person-2026-final-2026-12-20`)
- **Status upon activation:** `approved`. `approval_reference` = `in-house finalization 2026-12-20, docs/legal/final/w4-assisted-in-person-signing-2026-12-20.md`.
- **Replaces:** `assisted-in-person-2026-12-draft` and `assisted-in-person-2027-draft-v1` (never mutated).
- **Rollout posture:** no real company is activated by this document. `hr.w4_assisted_signing` stays off for real companies until the owner approves a named company.

This item has four parts. Only part 1 is stored in the versioned row. Parts 2–4 are code constants finalized here **as they stand on `main` at `fe94d637d`**, so finalizing them needs no code change. Changing any of them later needs a reviewed PR and a new version of this document.

## Primary sources checked (December 20, 2026)

| Requirement | Source | How assisted signing meets it |
|---|---|---|
| Reasonably certain the person furnishing the form is the employee named | 26 CFR 31.3402(f)(5)-1(c)(2)(i) | The facilitator compares the photo on a government photo ID to the person present and the name on it to the worker record, attests to that with a fresh second factor, and is signed out of the device before the worker's single-use session opens. The worker types the SSN; a mismatch is recorded and limited. |
| Jurat placement and wording | 31.3402(f)(5)-1(c)(2)(iv)(A) | Same Sign screen order as self-service. |
| Signature identifies, authenticates, verifies, final entry | 31.3402(f)(5)-1(c)(2)(iv)(B) | The worker types their legal name and selects **Sign W-4**. The facilitator cannot approve that form (`EmployeeChangeRequest#reviewable_by?`). |
| Document every access | 31.3402(f)(5)-1(c)(2)(i) | Session row: facilitator, ID type, attestation time, launch grant digest, IP, browser, visited steps, and the handoff lock time (written only after a server-verified Clerk sign-out). |
| Hard copy on request, with the employer's statement | 31.3402(f)(5)-1(c)(2)(v) | Staff "Copy for tax agency" PDF with the signing record. |
| Nobody can be required to sign electronically | 15 U.S.C. 7001(b)(2); Guam UETA, 18 GCA Ch. 91 | The worker notice and the ceremony text both offer a signed paper Form W-4. |

**No IRS text addresses in-person assisted signing.** A search of Publication 15-T found no "in person" guidance. The position that a facilitator's photo-ID check plus the worker's own entry and signature makes it "reasonably certain" is our reading of (c)(2)(i), not a stated IRS rule.

## Part 1. Final ceremony text (verbatim `W4CeremonyVersion#text`)

```text
Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.

To submit this Form W-4 you must make the declaration above, and you make it by selecting Sign W-4. Your electronic signature counts the same as signing the paper form. Only you may enter your choices and sign. The person who checked your ID must not enter answers or sign for you. You can give your employer a signed paper Form W-4 instead.
```

## Part 2. Worker notice above the selections (code constant)

`W4AssistedSigning::ASSISTED_GENERAL_NOTICE` (`api/app/services/w4_assisted_signing.rb:13`), final as is:

> You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you. You can still give your employer a paper Form W-4 instead.

## Part 3. Facilitator attestation (code constant)

`web/src/components/employees/AssistedW4Section.tsx:353`, final as is:

> I verified this person in front of me against their government photo ID and matched the name to the worker record for **[worker name]**.

The app records the ID **type** only, never the ID number or an image.

## Part 4. Acceptable photo ID types (code constant)

`EmployeeW4AssistedSession` (`api/app/models/employee_w4_assisted_session.rb`), final as is: `guam_driver_license`, `guam_id`, `us_passport`, `passport_card`, `military_id`, `permanent_resident_card`, `employment_authorization_card`, `compact_passport_fsm_rmi_palau`, `other_government_photo_id`.

`other_government_photo_id` is kept so a worker with an unlisted government photo ID isn't pushed to paper. It is the weakest choice; the parallel review list asks counsel whether to drop it.

## Operating rules that go with this version

1. The facilitator must not enter any answer, read the worker's choices aloud as advice, or touch the device between handoff and **Sign W-4**. If the worker needs help reading the form, offer the paper Form W-4 and its instructions instead.
2. A facilitator who is related to the worker, or who supervises the worker's pay, should hand the check to another manager or to Cornerstone where one is available.
3. The facilitator never approves a form they facilitated (enforced in code).
4. Keep the signed paper alternative visible. A worker who hesitates signs on paper.
