# Login-free W-4 link (Dec 22, 2026)

**Decision (owner, Dec 22).** Every W-2 employee can complete a digital Form W-4 without an employee app login, the way contractors complete the digital W-9. The worker gets a one-time link, verifies with an emailed code, then fills in and signs the form. A worker who already uses the employee app still gets the W-4 in the app. AIRE's managers will add emails and bulk-send W-4s before year end.

This note covers the design. The model is the login-free W-9 (`W9InviteService`, `EmployeeW9Invite`, `Public::W9InvitesController`, `W9Routes`).

## 1. Identity

Two checks, both already part of a W-4 the worker signs themselves:

1. **The emailed code (mailbox control).** The link is exchanged for a 30-minute link session, which sends a 6-digit code to the email on file. The code expires after 10 minutes, locks the link after 5 wrong tries, and can be resent once a minute and 5 times in 15 minutes. These are the W-9 numbers and the W-9 code. A correct code opens a 30-minute signing session.
2. **The full SSN on the identity step (knowledge).** Step 1 of the W-4 already asks for all nine digits and matches them against the SSN on file (`W4SsnFingerprint`). Five misses in 24 hours stop online signing for that link, as they do in the app. The signature row records `ssn_matched_record = true`, the same as every e-signed W-4.

**No separate last-4 or date-of-birth gate.** A full nine-digit match is stronger than a last-4 check, so adding last-4 would add friction and no protection. Date of birth is often missing from imported records, and it is easy for a family member or co-worker to know. The gap a pre-check would close is data shown before Step 1, so the link withholds it: after the code alone the page shows the name on record and nothing else. The address on file and the current election are only used once the SSN matches. A worker with no SSN on file is told to use a paper W-4. The tracker already shows that row as missing.

Counsel item 12a approved the self-service signing text for signing in the app. The link uses the same text with a different sign-in method, so the counsel tracker gets a line for it, like item 12c for the W-9: emailed link, emailed code and SSN match instead of the app login and second factor. Until counsel answers, nothing about the evidence changes, and the gate below shows what is in use.

## 2. Single use and what closes a link

- **Lifetime.** The link lasts 14 days, like the W-9 link. The token is 32 random bytes, stored only as a SHA-256 digest, sent once in a POST body and never in a URL query or a log.
- **Single use.** Signing completes the link (`status = completed`) and clears every session digest. A completed, expired or revoked link gets the same 404 as a link that never existed.
- **Closes on** (reason recorded, `W4Routes`): a new link for the same worker (`reissued`), the email on file changing (`email_changed`), termination (`terminated`), deactivation (`deactivated`), no longer a W-2 employee (`reclassified`), a W-4 signed by another route, whether in the app, assisted in person or on another link (`signed_elsewhere`), a paper W-4 entered (`paper_received`), the worker reporting the email reached the wrong person (`recipient_reported`), a cancelled batch (`cancelled`), or the worker becoming an app user who gets the W-4 in the app (`app_route`).
- **Checked twice.** Each public action locks company, then employee, then link, and checks the worker again: a W-2 employee, active, not terminated, and the email on file unchanged. A link that no longer fits closes there with the matching reason, even if the eager close above was missed. The eager closes keep the tracker accurate. The check under lock is what makes the link safe.

## 3. Routing

`OnboardingForms::W4Delivery.route_for(company, employee)` decides, and the tracker, `W4Invite` and the batch all use it:

| Company and worker | Route |
|---|---|
| The worker has an **active** employee app login and online W-4 signing is open in the app (`W4Request.online_open?`) | **App**, as today (`W4RequestEmail`) |
| The company's link setting is on, link gates pass, and the worker isn't routed to the app (no active login, or the app doesn't take W-4s yet) | **Emailed W-4 link** |
| Otherwise, the employee app is on for the company | App invite or resend, as today |
| Otherwise | Blocked: "The employee app isn't turned on for this company" (today's wording) |

A worker never has two live routes. Sending a link closes any older link first, and an app-route send closes any open link (`app_route`). Signing anywhere closes the rest (`signed_elsewhere`). An app invite that hasn't been accepted can sit beside a link, but it can't sign a W-4 until the worker signs up. When the login activates (`EmployeeLinks::Bind`) or is claimed (`EmployeeLinks::Claim`) while the app takes W-4s, the open links close right away (`app_route`), under the same company and employee locks; a link opened later rechecks this too. While the app doesn't take W-4s, an app user can still be sent a link, and the link stays open after sign-up.

The tracker counts the link as a way to send: `online_w4_open` is true when the app or the link can take a W-4, and `w4_link_enabled` tells the page that a company without the app sends links.

## 4. Signed W-4 handling

A link-signed W-4 goes through the same path as an app-signed one, `W4ReviewSubmission.signed!`, with:

- **The same records.** An `employee_w4_signatures` row, `signing_mode = self_service`, with the same ceremony text, payload, PDF, digests and SSN match. Two fields differ: `auth_level = email_code`, and `employee_w4_invite_id` names the link where the app's link and user would be. `second_factor_verified_at` holds the time the emailed code was verified and must be within the 30-minute session. A pending `employee_change_requests` W-4 row is created with `requested_by` = the person who sent the link. Sending the link isn't submitting the form, so the same-person review rule doesn't stop that manager reviewing it; the identity checks still stop anyone reviewing their own W-4. The `employee_w4#signed` audit names the employee (`AuditActor.employee`), since nobody is signed in. The previous pending W-4, if any, is superseded.
- **The same staff review.** Approval stays staff-only. The effective date and payroll timing (`W4Timing`, `W4ReviewTiming`), the lock-in guard, notifications and the audit trail (`employee_w4#signed`, `employee_w4#submitted`) are unchanged. The link adds its own access events (sent, opened, code sent, code verified, signed) on the link row, as the W-9 does.
- **The same signing code.** `W4LinkSigning` subclasses `W4EmployeeSigning` and changes only who the signer is (the link session instead of the app login), where the draft lives (`employee_w4_drafts.employee_w4_invite_id`) and which gates apply. The steps, validation, SSN check, lock-in guard, review digest and PDF are the same.

No payroll calculation changes. The election is written only when staff approve, as today.

## 5. The setting

- **`hr.w4_digital`** must be on, the existing Digital W-4 switch.
- **The link gates** (`W4GoLiveGates::EMAIL_LINK`): Digital W-4 on, the Guam DRT answer or in-house position recorded, and usable self-service signing text. These are the self-service gates without the app's two-step sign-in, which a link doesn't use.
- **A per-company choice, `onboarding_form_settings.w4_link_delivery`**, on by default. Turning it off keeps inviting non-app workers to the app instead. This change adds the column only: a switch for it on the forms tracker belongs to the tracker's owner and is a follow-up, so until then staff change it by hand if a company asks. It defaults on because the decision is that every W-2 employee can sign now. A company without the app was blocked before this change and gains a route. A company with the app keeps the app for everyone who uses it.

## 6. Rate limits

- **Per link:** the code limits in §1 are stored on the link row, so opening the link again doesn't reset them.
- **Per IP and per session (Rack::Attack, `w4link/*`):** the W-9 numbers. Exchange 60, send code 25, verify 40 and "not meant for me" 40 per IP per 15 minutes. Send code 5 and verify 10 per link session per 15 minutes. Form steps, confirm and sign 60 per IP and 30 per signing session a minute.
- **Sending:** unchanged. The 200-a-day company cap, the 10-minute single-send cooldown, at most 50 people a batch and one running batch per company all count link sends the same as app sends.

## 7. What staff and client managers see

- **Forms tracker.** A row on the link route reads "W-4 link sent Dec 22", "W-4 link email failed", "W-4 link not emailed" or "Bounced". Once signed, it reads "Signed, ready to review" until staff approve, then "Signed electronically". The status label "Signed in the app" becomes "Signed electronically" for both routes. The app-off block no longer stops a worker the link can reach, so AIRE's rows are selectable for a bulk send.
- **Batch results.** The same counts. A cancelled batch closes the links it sent right away (no Clerk step to retry), and they count as revoked.
- **Review screen.** Unchanged, except the signing method reads "Emailed link" (in the queue and on the review) for a W-4 signed on a link (`emailed_link` in the review payload).

## 8. Not in this change

- Provider bounce events aren't matched to W-4 link emails yet. The send records the result the provider gave when it accepted the email.
- Rehearsal-to-live migration promotion refuses a link-signed W-4 (it has no app link to map), the same way it refuses other unmatched self-service rows.
