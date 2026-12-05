# PR 905: reset two-step sign-in QA

Tested on Dec 5, 2026 at commit `288e4c840`, locally in Chromium (T3 preview, incognito profile), at 1280×800 and 375×667 (iPhone SE).

## Setup

- Local API (`RAILS_ENV=development`, `AUTH_ENABLED=true`) and Vite, both pointed at the **Clerk development instance** (`environment_type: development`, `sk_test_`/`pk_test_` keys). No production Clerk call was made.
- Two throwaway Clerk users, `reset-qa-admin+clerk_test@example.com` (Payroll `org_admin`) and `reset-qa-target+clerk_test@example.com` (Payroll `accountant`), signed in with single-use Clerk sign-in tickets. Each enrolled an authenticator app through Payroll's **Account & security** page. Codes were generated inside the page, so the seeds never left the browser.
- The development instance only allows authenticator-app second factors: text codes, backup codes and passkeys are off there. Text-code, backup-code and passkey removal are covered by the stubbed request specs and the HTTP-level `ClerkInvitationService` specs, not by this browser run.
- Two extra active sessions were created for the target through the Backend API (`POST /v1/sessions`) to stand in for a lost phone.

### Development-instance finding: no `two_factor_enabled` claim

The first submit returned "Set up two-step sign-in on your own account before resetting someone else's" although the admin had an authenticator enrolled ([desktop-2](desktop-2-admin-claim-missing.webp)). The development instance's session token has no `two_factor_enabled` claim (`fva` was `[1,1]`; the claim keys were `azp exp fva iat iss nbf sid sts sub v`). Production has had the claim since Dec 4, 2026 (runbook §0.1 and Step 2). Every second-factor step-up in Payroll (module switches, early access, W-4) depends on it, so this is environment configuration, not a defect in this PR. Clerk only lets you change session claims in the Dashboard, so the shared development instance was left alone. For the rest of the run, the local API loaded an **uncommitted** initializer that added the claim from the Clerk user's own `two_factor_enabled`, the value production's `{{user.two_factor_enabled}}` template carries. It was deleted after QA.

Follow-up for the owner: add the same session claim to the Clerk development instance so local step-up testing matches production.

## Scenarios

| # | Scenario | Result | Evidence |
|---|---|---|---|
| 1 | The org admin's Users list shows **Reset two-step sign-in** on staff rows in their firm, not on their own row. The super admin isn't listed at all. | Passed | List checked in the page; no screenshot (the list shows real development-database names) |
| 2 | Dialog: plain-language warning, identity method, the "not only by email or text" tick, **Sign them out everywhere** ticked by default; Reset is disabled until a method and the tick are chosen | Passed | [desktop-1](desktop-1-dialog.webp) |
| 3 | Reset with a fresh admin second factor: target's authenticator removed, both stand-in sessions ended; the success view shows what changed and what to tell them | Passed. Clerk afterwards: `two_factor_enabled: false`, `totp_enabled: false`, 0 active sessions | [desktop-3](desktop-3-reset-done.webp) |
| 4 | Security audit row | Passed. `users#two_step_reset`, `event_category: security`, actor "Reset QA Admin", record `users/12`, `identity_check_method: phone_call_on_file`, `sessions_revoked: true`, `sessions_revoked_count: 2`, steps `second_factors: removed, passkeys: not_set_up, sessions: signed_out`; no codes or secrets | Read back from the development database |
| 5 | Reset again with nothing enrolled | Passed. "Reset QA Target hasn't set up two-step sign-in or a passkey yet. Nothing was changed." | [desktop-4](desktop-4-nothing-enrolled.webp) |
| 6 | Phone width (375 px): dialog fits, no horizontal scroll, every dialog control at least 44 px tall | Passed. Labels and buttons measured 44–52 px | [phone-375](phone-375-nothing-enrolled.webp) |
| 7 | The target signs in after the reset without being asked for the removed authenticator; **Account & security** shows "Not set up yet" and lets them enroll again | Passed | Checked in the page |
| 8 | Step-up prompt when the admin's second factor is older than 10 minutes (`fva` `[11,11]`), with **Sign them out everywhere** unticked | Passed. The API answered 403 with Clerk's `second_factor` reverification, Clerk asked for the authenticator code, and the retry returned 200. The audit row recorded `sign_out_requested: false`, `sessions_revoked: false`, `sessions: kept` | [desktop-5](desktop-5-step-up-prompt.webp), [desktop-6](desktop-6-reset-done-kept-signed-in.webp) |
| 9 | The Clerk secret key never appears in the API log | Passed (0 matches for `sk_test` in the run's log) | Checked locally |

Not run in the browser: self, cross-firm, super admin target, role below org admin, Clerk impersonation, Clerk partial failure, Clerk unreachable, and a pending invitation. The request specs cover each one (`api/spec/requests/api/v1/admin/two_step_reset_spec.rb`). Correction: this first run said the specs covered Payroll's **Sign in as** and the staging refusal; they didn't until the review fixes below, which add both, each asserting Clerk gets no call.

## Observations outside this PR

- The desktop Users table was already wider than its card (1046 px in a 926 px scroll area) before this change. Hiding the new buttons left the width the same.
- Mobile user cards use the existing 36 px small buttons for every row action, including the new one. The dialog's own controls are 44 px.

## Cleanup

- Both Clerk development users were deleted.
- The Payroll target fixture was deleted. The Payroll admin fixture (`reset-qa-admin+clerk_test@example.com`) was deactivated and unbound (`clerk_id` cleared to a placeholder) instead, because its audit rows have to be kept.
- The temporary claim initializer was deleted before any commit.
- The local API, Vite and the preview tab were stopped and released (`dev-lifecycle status`: no owned resources).
- Before QA, the shared development database `cornerstone_payroll_development` was 151 migrations behind `main`. It was brought current with the repo's `payroll_child_companies:backfill` task and `db:migrate`; `db/schema.rb` was left unchanged.

## Review fixes QA (second run)

> Superseded in part by round 2 below: the automatic resume tested in R2, R3 and R6 (**Finish the reset** and **Check again** resending the same operation id) has been removed.

Tested on Dec 5, 2026 at commit `ddeacb7cc` plus the session-status fix in the next commit, locally in Chromium (T3 preview, **incognito** profile), at 1280×800 and 375×667, against the same Clerk **development** instance (`environment_type: development`, `sk_test_`/`pk_test_` keys). No production Clerk call was made.

### Setup

- Two new throwaway Clerk users, `reset-review-admin+clerk_test@example.com` (Payroll `org_admin`, user 13) and `reset-review-target+clerk_test@example.com` (Payroll `accountant`, user 14), signed in with single-use sign-in tickets. The tickets went through a temporary file in `web/public/` that was deleted right after, so they never appeared in a log or chat.
- Each enrolled an authenticator app with codes generated inside the page; the seeds stayed in the tab's sessionStorage and were never printed.
- The same **uncommitted** `two_factor_enabled` claim initializer as the first run, deleted after QA.
- The target got two extra sessions through the Backend API (`POST /v1/sessions`).

### Finding fixed during this run: Clerk ignores `status=pending`

The first real reset removed the authenticator but reported "They couldn't be signed out everywhere". Clerk had revoked every session, but the confirming listing (`GET /v1/sessions?user_id=…&status=pending`) still returned all three, each with `status: "revoked"`. Clerk accepts `pending` as a valid value (an invalid value gets `form_param_value_invalid`) but returned the same list as no filter at all. `ClerkInvitationService` now drops a listed session whose own `status` is a different one. A session with no `status` field is kept as a candidate and tried. A spec covers exactly this answer. This is also why the earlier "3 pending" count for the target was really all of its sessions.

### Scenarios

| # | Scenario | Result | Evidence |
|---|---|---|---|
| R1 | Users as the org admin: **Reset two-step sign-in** on the target's row, not their own. **Invite User** offers Manager, Accountant and Client Portal User only (no Organization Admin) | Passed | Checked in the page |
| R2 | Reset with sign-out on, through Clerk's second-factor prompt (authenticator code). First attempt, before the fix above: authenticator **removed**, sign-out **not confirmed**, **Finish the reset** offered | Passed (shows the partial-result path for real) | Audit rows 685–686 |
| R3 | **Finish the reset** (same operation id) after the fix: only the sign-out step ran again; result "Authenticator app removed / Signed out on every device" | Passed. Clerk afterwards: `totp_enabled: false`, every session `revoked`; `disable_mfa` not repeated | [review-1](review-1-retry-finished-sign-out.webp) |
| R4 | Audit trail for that operation | Passed. `users#two_step_reset_requested` (attempt 1, `found: {authenticator_app: true}`, `identity_check_method: in_person`, `sign_out_requested: true`, `actor_session_check: clerk_backend_api`) → `users#two_step_reset` (incomplete, sessions failed) → requested (attempt 2, resumed) → outcome (completed, signed_out). All four `security`, organization 1, one operation id | Read back from the development database |
| R5 | Nothing left to remove, sign-out on: a new reset still ended the target's one live session (`sessions_revoked: 1`) | Passed | API response read in the page |
| R6 | Lost answer: the page dropped the server's 200 after it was sent. The dialog said the reset "may have partly run", locked the form and offered **Check again**; checking again sent the **same** operation id, got `resumed: true`, ended nothing twice (`sessions_revoked: 0`) and showed the finished result | Passed | [review-2](review-2-lost-answer-check-again.webp) |
| R7 | Phone width (375 px): the result dialog fits, no horizontal scroll, **Done** is 44 px | Passed | Measured in the page |
| R8 | A revoked admin session: the admin's still-valid token (signature and expiry fine) was sent after its Clerk session was revoked | Passed. 403 `admin_session_ended`, "Your sign-in has ended…", no audit event written. Clerk got one call, the read of the admin's own session (`GET /sessions/{sid}`), and no change was made to the person | API response read in the page |
| R9 | The Clerk secret key never appears in the API log | Passed (0 matches for `sk_test`) | Checked locally |

Not run in the browser: text codes, backup codes and passkeys (still off in the development instance), a real pending session (Clerk gave no way to make one here), the role-change and Clerk-rebind rechecks, the advisory-lock refusal and the outcome-not-recorded path. Request and service specs cover each one.

### Cleanup

- Both Clerk development users were deleted.
- Payroll users 13 and 14 were deactivated and unbound (`clerk_id` set to a `pending_` placeholder) instead of deleted, because their audit rows have to be kept.
- The temporary claim initializer and the ticket files were deleted before any commit.
- The local API, Vite and the preview tab were stopped and released (`dev-lifecycle status`: no owned resources).

## Round 2 QA (one-shot reset, separate sign-out, privileged invitations)

Tested on Dec 5, 2026 on the code committed as `00c4283d4`. Q1–Q3 ran just before the stale-setup fix described below, which only changes the view after an action; Q4–Q6 ran with it. Locally in Chromium (T3 preview, **incognito** profile) at 1280×800, against the same Clerk **development** instance (`environment_type: development`, `sk_test_`/`pk_test_` keys). No production or production Clerk call was made.

### Setup

- Three new throwaway Clerk users, `r2-admin-…+clerk_test@example.com` (Payroll `org_admin`), `r2-target-…+clerk_test@example.com` (Payroll `accountant`) and `r2-plain-…+clerk_test@example.com` (Payroll plain `admin`), plus a pending **Organization Admin** invitation with no Clerk invitation id, all in a new throwaway organization in `cornerstone_payroll_development`.
- Sign-in tickets went through a temporary file in `web/public/`, deleted after each use. Authenticator seeds were made and used inside the page (sessionStorage) and never printed.
- The dev instance has phone numbers and backup codes switched off (`phone_number is not a valid parameter`, `This feature is not enabled on this instance`), so the target had an authenticator only. Text codes, backup codes and passkeys are covered by the request and service specs.
- The same **uncommitted** `two_factor_enabled` claim initializer as before, deleted after QA.
- Stand-in sessions for the target were made with the Backend API (`POST /v1/sessions`).

### Scenarios

| # | Scenario | Result | Evidence |
|---|---|---|---|
| Q1 | Opening the dialog reads the target's live setup from Clerk: text codes, authenticator, backup codes, passkeys and open sign-ins, with **Check again** | Passed. Authenticator "Set up", the rest "Not set up", 2 open sign-ins | [r2-1](r2-1-live-setup.webp) |
| Q2 | Full reset (in person, sign-out on), sent with the shown `setup_token` | Passed. "Authenticator app removed / Signed out on every device". Clerk afterwards: `two_factor_enabled: false`, `totp_enabled: false`, both sessions `revoked`. `users#two_step_reset_requested` (with `confirmed_setup`) then `users#two_step_reset` (`completed`, per-session `ended`), both organization 7, one operation id | [r2-2](r2-2-reset-done.webp) |
| Q3 | **Sign them out everywhere** on its own (2 new sessions), no identity check | Passed. "R2 Target is signed out everywhere"; both sessions `revoked`; `users#sign_out_everywhere_requested` then `users#signed_out_everywhere` (`completed`), organization 7 | [r2-3](r2-3-sign-out-alone.webp) |
| Q4 | Unknown result: the page dropped the server's 200 for a reset after it was sent | Passed. "Not everything finished…", the "may have partly run" notice, no blind retry; the old setup reading was cleared ("Choose Check again to read their setup now"). **Check again** showed 0 open sign-ins, so the reset had run | [r2-4](r2-4-unknown-check-again.webp) |
| Q5 | **Reset again** after Q4, with a new sign-in added in between | Passed. The form reread the setup (1 open sign-in), unticked the identity confirmation, and stayed disabled until it was ticked again. The reset went out with a **new** operation id and the fresh token: completed, 1 session ended | Audit rows 704–705 |
| Q6 | Plain admin on Users: the pending Organization Admin invitation | Passed. No **Resend** button; role select locked. From the page with the plain admin's token: `PATCH` email → 403 `privileged_role`; `POST resend_invitation` → 403 `privileged_role`; promoting the accountant to `org_admin` → 403. The invitation's email, role and status were unchanged | [r2-5](r2-5-plain-admin-invite-locked.webp) |
| Q7 | The Clerk secret key never appears in the API log | Passed (0 matches for `sk_test`) | Checked locally |

### Found and fixed during this run

After a reset or sign-out, the result view still showed the setup read before the action as "Their setup right now". It now clears that reading and asks for **Check again**. **Reset again** also clears it while it rereads. A dialog spec covers the unknown case.

Not run in the browser: text codes, backup codes and passkeys (off in the dev instance), a real partial session revocation (Clerk gave no way to make one fail), the setup-changed refusal (it needs the person to enroll mid-dialog), the lock and recheck races, and phone width (the dialog keeps the earlier 44 px controls). Request, service and dialog specs cover each one.

### Cleanup

- All three Clerk development users were deleted.
- Payroll users 15–17 were deactivated and unbound (`clerk_id` set to a `pending_` placeholder) because their audit rows have to be kept. The pending invitation fixture (user 18) was deleted, and the QA organization was set inactive.
- The temporary claim initializer and the ticket files were deleted before any commit.
- The local API, Vite and the preview tab were stopped and released (`dev-lifecycle status`: no owned resources).

## Round 3 QA (signed setup token, sign-out confirmation, race fixes)

Tested on Dec 5, 2026 on the round 3 working tree (committed right after as the round 3 commit), locally in Chromium (T3 preview, **incognito** profile) at 1280×800, against the same Clerk **development** instance (`sk_test_`/`pk_test_` keys). No production or production Clerk call was made.

### Setup

- Two new throwaway Clerk users, `r3-admin-…+clerk_test@example.com` (Payroll `org_admin`, user 19) and `r3-target-…+clerk_test@example.com` (Payroll `accountant`, user 20), in a new throwaway organization (8) in `cornerstone_payroll_development`.
- Sign-in tickets went through a temporary file in `web/public/`, deleted after use. Each user enrolled an authenticator app from inside the page; the seeds stayed in the tab's sessionStorage and were never printed. The admin's step-up (fresh second factor) was done the same way.
- Stand-in sessions for the target were made with the Backend API (`POST /v1/sessions`).
- The same **uncommitted** `two_factor_enabled` claim initializer as earlier rounds, deleted after QA.

### Scenarios

| # | Scenario | Result | Evidence |
|---|---|---|---|
| R3-1 | Stale confirmation: the dialog showed the target's setup (authenticator, 2 sign-ins), then the target's Clerk user changed without any factor flag changing (`updated_at` moved via a metadata update, the same marker a replaced authenticator moves). Reset submitted with the token from the dialog | Passed. 409 "R3 Target's setup changed since you checked. Nothing was changed. Here's what's there now."; the panel showed the fresh setup. No audit event (refused before the intent), no Clerk change | [r3-1](r3-1-stale-token-refused.webp) |
| R3-2 | Full reset (in person, sign-out on) against the fresh setup | Passed. "Authenticator app removed / Signed out on every device". Clerk afterwards: `totp_enabled: false`, `two_factor_enabled: false`, both sessions `revoked`. `users#two_step_reset_requested` (with `confirmed_factor_revision`) then `users#two_step_reset` (`completed`, `ended/ended`), organization 8, one operation id. The new "If two-step sign-in is required" wording shows | [r3-2](r3-2-reset-done.webp) |
| R3-3 | **Sign them out everywhere** on its own, with 2 new sessions | Passed. "R3 Target is signed out everywhere"; both sessions `revoked`; `users#sign_out_everywhere_requested` then `users#signed_out_everywhere` (`completed`, `ended/ended`), organization 8 | [r3-3](r3-3-sign-out-everywhere.webp) |
| R3-4 | The Clerk secret key never appears in the API log | Passed (0 matches for `sk_test`) | Checked locally |

Not run in the browser: an expired, tampered or other-admin token, a failed revoke confirmed by reading the session, the actor's session ending under the lock, and the lock-order and invitation races. Request, service and concurrency specs cover each one.

### Cleanup

- Both Clerk development users were deleted.
- Payroll users 19 and 20 were deactivated and unbound (`clerk_id` set to a `pending_` placeholder) because their audit rows have to be kept, and organization 8 was set inactive.
- The temporary claim initializer and the ticket file were deleted before any commit.
- The local API, Vite and the preview tab were stopped and released.
