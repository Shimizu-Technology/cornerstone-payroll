# Self-Service Form W-4 Signing Text (Final — Version 2026-12-20)

Counsel tracker item **12a**. Finalized in-house under the December 11, 2026 policy that outside reviews never block ([COUNSEL_REVIEW_TRACKER.md](../COUNSEL_REVIEW_TRACKER.md)). Counsel and Guam DRT review continue in parallel. An answer from either changes wording through a new immutable version, not the design.

- **Model:** `W4CeremonyVersion` (`api/app/models/w4_ceremony_version.rb`), one row **per company**
- **Kind:** `self_service`
- **Version:** `self-service-2027-final-2026-12-20` (for the 2026 edition, if a company is activated before January 1, 2027: `self-service-2026-final-2026-12-20`)
- **Status upon activation:** `approved`. `approval_reference` = `in-house finalization 2026-12-20, docs/legal/final/w4-self-service-signing-2026-12-20.md`. `approved_at` = the time the owner approves activation for that company, never earlier.
- **Replaces:** the built-in drafts `self-service-2026-12-draft` and `self-service-2027-draft-v1`, which are never mutated.
- **Rollout posture:** no real company is activated by this document. Activation for a real company needs the owner's explicit approval for that company, plus the gate changes in [M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md](../M4_12A_12C_IN_HOUSE_FINALIZATION_2026-12-20.md) §4.
- **Format:** `W4CeremonyVersion.valid_text?` splits the text at the first blank line. The first block must equal the offered edition's `jurat` exactly (`W4FormEdition`, the same sentence on the 2026 and 2027 forms). The second block is the notice.

## Primary sources checked (December 20, 2026)

| Requirement | Source | How the text and flow meet it |
|---|---|---|
| Jurat in the paper form's words; tell the employee the declaration must be made and is made by signing; instructions and jurat immediately after the selections and immediately before the signature | 26 CFR 31.3402(f)(5)-1(c)(2)(iv)(A) | Block 1 is the Step 5 jurat word for word. Block 2 says the declaration must be made and is made by selecting **Sign W-4**. The Sign screen order (selections → jurat → notice → typed name and button) is fixed in code. |
| Signature identifies the employee, authenticates and verifies, is the final entry | 31.3402(f)(5)-1(c)(2)(iv)(B) | Typed legal name and **Sign W-4** are the last entries. Nothing is editable after them. |
| Reasonably certain the person furnishing the form is the employee named; document every access that results in furnishing | 31.3402(f)(5)-1(c)(2)(i) | The signer is on their own active employee login with a second factor verified within 10 minutes, and the SSN they type matches. View-as, staff and client sessions are refused. Each signature records login, session hash, IP, browser and factor time. |
| Same information as the official form; exempt claim with both certifications | 31.3402(f)(5)-1(c)(2)(ii)–(iii); Publication 15-T, "Electronic Substitute to Form W-4" | Unchanged from the reviewed W-4 build (digital W-4 plan, §2 L4–L8). |
| Hard copy on request, with the employer's statement | 31.3402(f)(5)-1(c)(2)(v) | Staff "Copy for tax agency" PDF with the signing record. |
| Nobody can be required to sign electronically | 15 U.S.C. 7001(b)(2); Guam UETA, 18 GCA Ch. 91 | The notice offers paper. Clients can't make the electronic W-4 mandatory. |
| Guam applies the same rules by mirror, with DRT in the IRS's place | 48 U.S.C. 1421i | Inference, not a DRT statement. See flagged risk R1. |

## Final text (verbatim `W4CeremonyVersion#text`)

```text
Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.

To submit this Form W-4 you must make the declaration above, and you make it by selecting Sign W-4. Your electronic signature counts the same as signing the paper form. Only you may complete and sign this form. You can give your employer a signed paper Form W-4 instead.
```

### Changes from the draft notice

Draft: "When you select Sign W-4, you are making the declaration above. Your electronic signature counts the same as signing the paper form. You can still give your employer a paper Form W-4 instead."

1. Adds that the declaration **must** be made. The regulation requires the program to say both that it must be made and that signing makes it. The draft said only the second.
2. Adds "Only you may complete and sign this form." A manager may send the request but may not fill it in.
3. "a signed paper Form W-4" instead of "a paper Form W-4".
4. "submit" instead of the IRS term "furnish", for plain language. The regulation requires saying that the declaration must be made and is made by signing, which the text still says.

## What this version does not change

Screen order, second-factor timing, SSN match, typed-name matching, effective-date rules and evidence storage stay as built and reviewed. Request delivery (an app invite that opens the W-4 after sign-up) is covered by the onboarding-forms spec, not by this text.
