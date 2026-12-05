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

Not run in the browser: self, cross-firm, super admin target, role below org admin, Sign in as, staging, Clerk partial failure, Clerk unreachable, and a pending invitation. The request specs cover each one (`api/spec/requests/api/v1/admin/two_step_reset_spec.rb`).

## Observations outside this PR

- The desktop Users table was already wider than its card (1046 px in a 926 px scroll area) before this change. Hiding the new buttons left the width the same.
- Mobile user cards use the existing 36 px small buttons for every row action, including the new one. The dialog's own controls are 44 px.

## Cleanup

- Both Clerk development users were deleted.
- The Payroll target fixture was deleted. The Payroll admin fixture (`reset-qa-admin+clerk_test@example.com`) was deactivated and unbound (`clerk_id` cleared to a placeholder) instead, because its audit rows have to be kept.
- The temporary claim initializer was deleted before any commit.
- The local API, Vite and the preview tab were stopped and released (`dev-lifecycle status`: no owned resources).
- Before QA, the shared development database `cornerstone_payroll_development` was 151 migrations behind `main`. It was brought current with the repo's `payroll_child_companies:backfill` task and `db:migrate`; `db/schema.rb` was left unchanged.
