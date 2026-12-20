# Electronic Form W-9 Signing (Final — Version 2026-12-20)

Counsel tracker item **12c**. Finalized in-house under the December 11, 2026 policy that outside reviews never block ([COUNSEL_REVIEW_TRACKER.md](../COUNSEL_REVIEW_TRACKER.md)). Counsel and Guam DRT review continue in parallel. **Guam DRT has not confirmed in writing that it accepts electronic Forms W-9** (flagged risk R1 in [M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md](../M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md)).

- **Model:** `W9CeremonyVersion` (`api/app/models/w9_ceremony_version.rb`). **Global**: one row serves every company. Each company is still controlled by its own `hr.w9_digital` switch.
- **Version:** `2024-03-final-2026-12-20`
- **Form revision:** `2024-03` (Form W-9, Rev. March 2024)
- **Status upon activation:** `approved`. `approval_reference` = `in-house finalization 2026-12-20, docs/legal/final/w9-electronic-signing-2026-12-20.md`.
- **DRT fields:** `drt_confirmed_at` and `drt_confirmation_reference` stay **empty** until DRT actually answers. Don't put an in-house reference in them. The gate change that lets an in-house position stand in is in the finalization package, §4.2.
- **Replaces:** draft `2024-03-draft-1` (never mutated).
- **Rollout posture:** inserting this row does nothing for real contractors until the gate change ships **and** the owner turns on `hr.w9_digital` for a named company.

## Primary sources checked (December 20, 2026)

| Requirement | Source | How the text and flow meet it |
|---|---|---|
| Electronic system: information received is information sent; document all access; reasonably certain the person submitting is the person named on the form; same information as the paper form; hard copy on request; final entry is an electronic signature under penalties of perjury | Instructions for the Requester of Form W-9 (Rev. March 2024), "Electronic Submission of Forms W-9"; Announcement 98-27, 1998-15 I.R.B. 30 | Canonical payload hash; emailed-invite access events from `invite_sent` to `signed` with IP and browser (the employee-portal path, `portal_step_up`, logs `signed` with IP, browser and step-up time); an emailed 6-digit code that opens a 30-minute signing session; typed legal name (and title for an entity) as the final entry; agency copy with signing record. |
| Perjury statement immediately after the certifications and immediately before the signature | Announcement 98-27, (3)(B) | Part II text, then this notice, then typed name and **Sign Form W-9**. |
| Electronic signature "in any form" if: the payee effects it; it authenticates and verifies; it's the final entry; the form reasonably demonstrates it was signed by the payee (name, time and date stamp, and a statement that it was electronically signed). A typed name alone isn't enough | **Announcement 2026-20**, 2026-52 I.R.B. 1381 (Dec. 21, 2026), modifying and amplifying Ann. 98-27 and 2001-91 | Met by the same flow. See the signature-block note below. |
| Prescribed form under penalties of perjury; reasonable reliance; who may sign for a payee; retention floor | 26 CFR 31.3406(h)-3(a), (e)(2), (f)(1), (g)(1) | Rev. March 2024 Part II text verbatim; signer may be the payee or a person authorized to sign for them; records kept 4 years (longer than the 3-year floor). |
| Keep W-9s 4 years | 26 CFR 31.6001-1(e)(2); IRS independent-contractor forms guidance | Append-only submission records. |

**Effective date of Announcement 2026-20.** The advance copy on IRS.gov (`irs.gov/pub/irs-drop/a-26-20.pdf`) says it applies to Forms W-9 submitted on or after **December 7, 2026**. The Internal Revenue Bulletin text (`irs.gov/irb/2026-52_IRB`) says **December 21, 2026**. We rely on the later date. Our flow meets Announcement 98-27's stricter "electronic system" rules regardless, so the date matters only for wording. The Requester Instructions on IRS.gov had not been updated to mention it on December 20, 2026.

**Signature-block note.** Announcement 2026-20's example of a signed form shows the signer's name, a time and date stamp, and a statement that it was electronically signed, together in the signature block. Today the masked copy prints the typed name and the date in the signature block, and "Electronically signed - TIN masked" in the page header. The agency copy has a full signing record on page 2. That likely "reasonably demonstrates" the signature already. A small, non-gating PR should still print "Electronically signed [date] [time] ChST" beside the name on both copies.

## Final text (verbatim)

`W9CeremonyVersion#certification_text` is the Rev. March 2024 Part II text, unchanged from `W9FormEdition::CERTIFICATION_TEXT_2024_03` (`api/app/services/w9_form_edition.rb`).

`W9CeremonyVersion#program_notice`:

```text
When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury. Your electronic signature is the final entry on this form. Only the person named on line 1, or a person authorized to sign for that person or entity, may sign. Your electronic signature counts the same as signing the paper Form W-9 (Rev. March 2024). You do not have to sign online. You may give the requester a signed paper Form W-9 instead. If you were not expecting this form, do not sign it. Close this page and contact the requester.
```

### Changes from the draft notice

1. States that the signature is the final entry and who may sign, matching Announcement 2026-20 requirements (1) and (3).
2. Adds a plain warning not to sign an unexpected form. The **This wasn't meant for me** stop button sits earlier, on the email-verification step before the form opens, so this notice (shown on the Sign screen) tells signers to close the page and contact the requester.
3. "a person authorized to sign for that person or entity" covers trusts, estates and authorized agents, per 26 CFR 31.3406(h)-3(f)(1) and Form W-9 line 3a.
4. Short sentences and no contractions, for workers who read English as a second language.

## Mailbox-to-payee binding (finalized position)

A code sent to the same mailbox as the link proves control of the mailbox, not who the payee is. The position finalized here is that the following together make it "reasonably certain" under the Requester Instructions:

1. The sender confirms, out of band, that the address came from the contractor and belongs to them. The confirmation, sender and time are recorded on the invite (`email_binding_confirmed_at`, `email_binding_confirmed_by`).
2. A fresh 6-digit code, emailed by Payroll to that address, is verified at signing.
3. The signer types their legal name, and an authorized signer's title for a business.
4. The address can't belong to a staff member, a client manager, or another worker at the same company. (Enforced once the onboarding-forms work ships; until then only the address on file can be used.)
5. If a different address is already on file, that address is told, and someone other than the sender reviews the form.
6. A misdirected form can be quarantined and is never shown again outside an incident review.

Items 4–6 come from the onboarding-forms spec. Until they ship, `W9InviteService.create!` sends only to the address on file, which is narrower and still covered by this position.
