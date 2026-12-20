# Counsel items 12a–12c: in-house finalization package (December 20, 2026)

Under the December 11, 2026 policy that outside reviews never block ([COUNSEL_REVIEW_TRACKER.md](COUNSEL_REVIEW_TRACKER.md)), the signing text for counsel items 12a, 12b and 12c is finalized in-house. Counsel and Guam DRT review continue in parallel ([SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md)).

**Finalizing text activates nothing.** No real company can sign electronically until three things happen: the gate changes in §4 ship in a reviewed PR, a versioned row is inserted for that company, and the owner explicitly approves that company. This package changes no code.

## 1. Finalized documents

| Item | Document | Stored as | Scope |
|---|---|---|---|
| 12a | [Self-service W-4 signing](final/w4-self-service-signing-2026-12-20.md) | `W4CeremonyVersion`, kind `self_service`, version `self-service-2027-final-2026-12-20` | One row per company |
| 12b | [In-person assisted W-4 signing](final/w4-assisted-in-person-signing-2026-12-20.md) | `W4CeremonyVersion`, kind `assisted_in_person`, version `assisted-in-person-2027-final-2026-12-20`, plus three code constants finalized as they stand | One row per company |
| 12c | [Electronic W-9 signing](final/w9-electronic-signing-2026-12-20.md) | `W9CeremonyVersion`, version `2024-03-final-2026-12-20` | One global row; per company through `hr.w9_digital` |

Each document gives the verbatim text, what changed from the draft, and the primary sources checked on December 20, 2026.

## 2. Primary sources checked

| Source | Result |
|---|---|
| 26 CFR 31.3402(f)(5)-1(c)(2)(i)–(v) (eCFR, current) | Verified. (c)(2)(i) holds the "reasonably certain … is the employee identified in the form" and access-logging rules. (c)(2)(iv)(A) holds the jurat wording **and** placement rules. (c)(2)(iv)(B) holds the signature rules. |
| 26 CFR 31.3402(f)(4)-1(a) | Verified. A certificate that has taken effect "continues in effect … until another withholding allowance certificate takes effect". |
| 26 CFR 31.6001-1(e)(2) | Verified. At least 4 years after the tax is due or paid, whichever is later. |
| Instructions for the Requester of Form W-9 (Rev. March 2024), "Electronic Submission of Forms W-9" | Verified. Five requirements, including "reasonably certain that the person accessing the system and submitting the form is the person identified". Not yet updated for Ann. 2026-20 on Dec 20, 2026. |
| 26 CFR 31.3406(h)-3(a), (e)(2), (f)(1), (g)(1) | Verified. Prescribes Form W-9 under penalties of perjury, the reasonable-reliance conditions, who may sign for a payee (IRC 6061–6063), and a 3-year retention floor (we keep 4 years under 31.6001-1(e)(2)). |
| Announcement 98-27, 1998-15 I.R.B. 30 | Verified. Perjury statement immediately after the certifications and before the signature. |
| **Announcement 2026-20**, 2026-52 I.R.B. 1381 | **Exists.** Allows an electronic W-9 signature "in any form, regardless of whether the requester has established an electronic system", under four requirements. Effective date differs: the advance copy says Dec 7, 2026; the Bulletin says Dec 21, 2026. We rely on Dec 21. |
| Publication 15-T, "Electronic Substitute to Form W-4" (2027 edition online) | Verified: exact text for Step 1(c)–4(c), no pop-ups, same five requirements. Nothing on in-person assisted signing. |
| IRC 3406(h)(10) | Not relevant. It is "Coordination with other sections" and says nothing about electronic W-9s. Don't cite it. |

## 3. Flagged risks

**R1. Guam DRT has not confirmed anything in writing.** Not for W-4s, not for W-9s, not for the mirror-code reading. Every position here assumes DRT applies the IRS rules by mirror under 48 U.S.C. 1421i. If DRT rejects electronic forms, any electronic W-4 or W-9 collected before its answer may need a paper replacement. Mitigation: paper stays available on every path; each electronic form has an agency copy and signing record; the DRT letter stays open in the parallel list.

**R2. Assisted in-person W-4 (12b) carries the highest audit risk.** The facilitator is usually the employer's own manager, who already knows the worker's SSN and date of birth. No IRS text addresses in-person assisted signing. The "reasonably certain" position rests on an attestation the facilitator makes about their own check. If an auditor doubts it, the employer's only evidence that the worker signed is that attestation and the session record. Mitigation: facilitator signed out before handoff; worker types the SSN; facilitator can never approve; ID type recorded; paper offered. Recommendation: turn on assisted signing for a real client only after self-service and paper are in use there, and review the first assisted forms at Cornerstone.

**R3. Misdirected W-9 PII.** A W-9 sent to the wrong address can reach a stranger, who could enter and sign someone else's TIN, or whose own TIN then sits on our records. The sender-chosen email flow (onboarding-forms spec v6) increases the chance. Mitigation live today: invites go only to the contractor's email on file; out-of-band attestation recorded on the invite; a fresh emailed 6-digit code; the "This wasn't meant for me" stop control before the form opens; Cornerstone staff review (client managers cannot approve e-signed W-9s yet). Planned with the sender-chosen email flow and onboarding slice 2 (not yet live): blocking staff, manager and coworker addresses; notice to an existing address on file; review by someone other than the sender; quarantine. Disposal of a stranger's TIN still needs counsel's procedure, and breach triage follows the WISP Addendum §10.

**R4. Ann. 2026-20 effective date.** The advance copy and the Bulletin disagree (Dec 7 vs Dec 21, 2026). Low impact: our flow meets Ann. 98-27's stricter rules.

**R5. No in-house reviewer is a lawyer.** These positions are research, not legal advice. The finalization is a business decision to proceed, recorded so a later answer can replace the text.

## 4. Code gates that would need to change (not changed here)

Today both W-4 and W-9 real-company gates require an outside answer that does not exist. The changes below let a recorded in-house position stand in **without writing it into a field that claims DRT answered**. They are for a separate reviewed PR, after the owner says yes.

### 4.1 W-4: `W4GoLiveGates#drt_check` (`api/app/services/w4_go_live_gates.rb:87-93`)

Today it passes for real companies only when `ENV["W4_DRT_ANSWER_REFERENCE"]` is set. That variable is global.

Change:

1. Add `W4_AGENCY_POSITION_REFERENCE` (in-house position, e.g. `docs/legal/M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md`). Add `agency_position_basis(env:)` returning `:drt_answer`, `:in_house` or `nil`. Keep `drt_answer_recorded?` meaning only a real DRT answer.
2. `drt_check` passes on either basis. Rename the check to "Guam DRT answer or in-house position". Success detail on the in-house basis: "In-house position recorded. Guam DRT has not answered; review continues in parallel." Update the staff UI copy override in `web/src/pages/EmployeeAppSwitch.tsx:253-254` (`CHECK_COPY.drt_answer` hard-codes "Guam DRT answer is recorded") so it never shows that label when only an in-house position is set.
3. `EmployeeAppSwitch::ServiceAttestation` (`service_attestation.rb:29, 88, 151`) signs `w4_agency_position_basis` alongside `w4_drt_answer_recorded`. `EmployeeAppSwitch::Readiness#w4_checks` (`readiness.rb:59-67`) accepts either basis from the employee API's fresh observation, so both services must carry the same variable, and its `detail` distinguishes `:drt_answer` from `:in_house` (never "Both APIs have a reference to the Guam DRT answer" on the in-house basis).
4. `ceremony_check` copy (`w4_go_live_gates.rb:95-114`): "Counsel-approved version X" becomes "Approved version X" plus the approval reference. The labels "(counsel item 12a/12b)" stay. Update the W-4 gate summary in `DemoCompany::EnableFeatures#gates_left_in_place` (`enable_features.rb:1678`).

Rejected: setting `W4_DRT_ANSWER_REFERENCE` to an in-house reference with no code change. It would pass today but would record that DRT answered when it didn't.

### 4.2 W-9: `W9CeremonyVersion#usable_for_company?` (`api/app/models/w9_ceremony_version.rb:35-39`)

Today: `approved? && drt_confirmed?` for every real company.

Change:

1. Migration: add `in_house_position_at` and `in_house_position_reference` to `w9_ceremony_versions`, with a pair check constraint like `w9_ceremony_drt_check` (`schema.rb`). The append-only triggers (`integrity.sql`, `w9_ceremony_versions_append_only`) stay. The row is inserted with these set.
2. `usable_for_company?`: `approved? && (drt_confirmed? || in_house_position?)`.
3. `.current` (`w9_ceremony_version.rb:47-51`) prefers an approved row with `drt_confirmed_at`, then an approved row with `in_house_position_at`, then any approved row, then `latest_first`.
4. Refusal copy: `W9InviteService.create!` (`w9_invite_service.rb:32-36`), `W9SigningService#usable_ceremony!` (`w9_signing_service.rb:216-218`) and the staff/client banner in `web/src/components/employees/ContractorW9Section.tsx:190-194` (shown when `employee_w9_actions.rb:67` returns `ceremony_gate_blocked`) say "approved signing wording and a recorded Guam DRT answer or in-house position" instead of requiring "recorded Guam DRT confirmation". `DemoCompany::EnableFeatures` (`enable_features.rb:21`) note updated.
5. Optional, not gating: print "Electronically signed [date] [time] ChST" beside the name on both PDF copies (`w9_official_pdf.rb:65-68`), matching the Ann. 2026-20 example.

### 4.3 Ceremony version activation (missing tooling)

There is no task that inserts an approved `W4CeremonyVersion` or `W9CeremonyVersion`. Only demo drafts are created by code. Add, modelled on `employee_terms:publish` (`api/lib/tasks/employee_terms.rake`):

- `w4_ceremony:approve COMPANY_ID= KIND= VERSION= TEXT_FILE= APPROVAL_REFERENCE= CONFIRM=<company name>`. It prints the target database and company, refuses demo and practice-copy companies (they use drafts), checks the text against the offered edition's jurat with `W4CeremonyVersion.valid_text?`, sets `approved_at` to now, and writes an audit row.
- `w9_ceremony:approve VERSION= TEXT_FILE= APPROVAL_REFERENCE= IN_HOUSE_POSITION_REFERENCE=` (global), with the same database-target check and audit, plus a check that `certification_text` equals `W9FormEdition.fetch(form_revision).certification_text` (`W9CeremonyVersion` has no `valid_text?` today).
- Both read the verbatim block from the `docs/legal/final/` file, so the stored digest matches the published text.

### 4.4 What else must be true per company (already enforced, unchanged)

- W-4 self-service: `hr.w4_digital` on, approved `self_service` row, `REQUIRE_MFA` on both services, a final edition offered. From Guam midnight on January 1, 2027, nothing is offered until #811 (2027 edition) merges. The 2027 rows need that edition's jurat (unchanged wording).
- W-4 assisted: also `hr.w4_assisted_signing` on, the W4-5 lock-in guard, and the proxy secret.
- W-9: `hr.w9_digital` on for that company.

## 5. Activation order (when the owner approves)

1. Merge the §4 gate PR. Merging changes nothing for real companies.
2. Insert the global W-9 row (§4.3). Then turn on `hr.w9_digital` for the one named company.
3. After #811 merges: insert that company's `self_service` row, then confirm the go-live checks pass in the staff UI.
4. Assisted (`assisted_in_person`) last, per R2.
5. Record each step, and who approved it, in the private rollout record. Don't record the owner's approval in this public repository.
