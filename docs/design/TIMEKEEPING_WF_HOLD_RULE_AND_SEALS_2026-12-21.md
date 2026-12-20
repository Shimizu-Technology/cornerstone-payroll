# W-F: payment hold rule and time source confirmation

Status: design for review, Dec 21, 2026. No app code changes in this PR.
Base: `main` at `45533379d`. Line numbers refer to that commit. PR #1480 is cited at head `8b0c378c5`.
Scope: the W-F hold rule, the admin action that clears a hold, and check-printing copy. Cutoff enforcement ("lock" mode) is a separate W-F PR; this doc only fixes the contract between the two (section 2.6).

## Summary

- **Problem.** A committed pay run with no commit seal goes on a payment hold as soon as any worker in its scope gets a clock subject. Nothing in the app clears it.
- **Rule.** Keep sealing exactly as today. Change only what a *missing* seal means: hold the run only if native time exists on dates it pays. With no such time, there is nothing to compare and the run prints.
- **Way out.** When native time does exist on those dates, an Organization Admin sorts it into "already paid in this payroll" or "still owed". That writes one append-only confirmation. Owed time goes through the existing late-correction plan.
- **Rollout.** One environment setting with `off`, `shadow` and `on`. No backfill. #1480's guard then blocks only runs the new rule would hold.

### Decision needed first: AIRE's native start depends on this work

The freeze says no changes to these files until after the AIRE Jan 1–15 cutover. But AIRE's own cutover steps turn on Phone clock (`docs/runbooks/AIRE_CUTOVER_CONTINUITY.md`, "Order with an active external source", step 3). AIRE has committed runs and production has no seals, so:

- with #1480 merged, that step is refused;
- without #1480, the step succeeds, and the first clock subject holds AIRE's earlier unsealed runs, including any with checks still to print.

So "native clock for AIRE on Jan 1" and "W-F only after the cutover" cannot both hold. If the Jan 1–15 cutover keeps AIRE on its current clock, there is no conflict.

**Recommendation:** keep the freeze. AIRE's native effective date moves to the first pay period that starts after W-F is on in production. That is realistically Feb 1, because the Jan 16 period will already have started when W-F can merge. The alternative is for the product owner to lift the freeze for PR 1 below, merged with the setting `off`. That puts a change to the payment path in the same window the freeze protects. This is the lead's and the product owner's call, and it should be made before the Dec 29 go/no-go.

## 1. How it works today

All references in this section are to `api/app/services/payroll_source_freshness.rb` unless another file is named.

### 1.1 The decision

| Step | Lines | What it does |
|---|---|---|
| Scope | 129–137 | Clock subjects for workers with a paycheck on the run. A regular run also includes **every currently active, non-excluded employee** of the company. |
| `applies?` | 172–176 | True when that scope has any clock subject. It does not look at dates, shifts, or when the run was committed. |
| Seal | 332–353 | Does nothing unless `applies?`. Otherwise records the payable revision and the native time evidence. |
| Release check | 447–457 | No commit seal: raises `payroll_source_unsealed` (449–451). Seal present but the evidence changed without a plan: raises `payroll_source_changed`. |
| Commit and client approval check | 435–445, 846–859 | No approval seal: raises `payroll_source_unsealed`. The operator can clear this one by unapproving and approving again. |
| Recorded plans | 516–581 | Needs an existing seal (525–528), so a late-correction plan cannot clear an unsealed run. |

Two consequences:

1. **A missing commit seal means there was no clock subject in scope at commit.** `commit!` and corrective paychecks both seal under the Company lock whenever `applies?` is true, and subject creation also needs that lock. The exception is a run committed before the seals shipped (migration `20261213135340`).
2. **The hold spreads through new hires.** Because regular runs use *currently* active employees, one new hire's first clock subject holds every older unsealed regular run, including runs that never paid that person.

### 1.2 Callers

**Payment release** (these raise or display the hold):

| Caller | Location | Entry point |
|---|---|---|
| Every paycheck release check | `payroll_item.rb:484–496` | `require_release_ready!` |
| Package prepared, mark printed, mark all printed | `payroll_item.rb:211–220, 230–261, 287–297` | check, then fence |
| Batch PDF (logs the download) | `checks_controller.rb:185–241`, `payroll_item.rb:305–327` | `fence_release!` after rendering |
| Single check PDF | `checks_controller.rb:330–333` | fence |
| Record as issued, one or many | `payroll_item.rb:378–399, 449–455`, `check_delivery_batch.rb:49–73` | fence |
| Reissue a check | `checks_controller.rb:529–540` | fence |
| Direct deposit confirmation | `checks_controller.rb:435–457`, `direct_deposit_payment_confirmation.rb:34–42` | fence and validation |
| Check package generation | `check_print_run_generation_service.rb:138–149` | `check_release!`, then `fence_release!` |
| Saved package download | `check_print_runs_controller.rb:107–130` | fence |
| Check event validation (prepared, printed, delivered, reprinted, batch downloaded) | `check_event.rb:62–67` | `require_release_ready!` |
| Detached AIRE checks | `retirement/detached_proof_write.rb:35`, `retirement/detached_instrument_retirement_policy.rb:269` | fence |
| Print queue and checks list (display) | `check_print_queue_service.rb:114–118`, `checks_controller.rb:1030–1039` | `release_blocker` |

`fence_release!` (200–214) takes Organization, Company and PayPeriod locks, then calls `verify_for_release!(lock: true)`, which locks the clock subjects. Voiding a check is not held: `voided` is not in the event list above. Non-employee checks have no hold of their own, but today's dialog makes them unselectable while the run is held.

**Approval and commit:**

| Caller | Location |
|---|---|
| Approve: applied-time check, then staff seal | `pay_period_lifecycle_service.rb:61, 68` |
| Client approval: check, then seal | `payroll_review/revision_service.rb:239–247` |
| Commit: check, applied-time check, then commit seal | `pay_period_lifecycle_service.rb:151–152, 169` |
| Corrective paycheck commit seal | `issue_corrective_paycheck_service.rb:1053–1056` |

**Other readers:**

| Caller | Location | Effect of W-F |
|---|---|---|
| `NativePayApply` | `timekeeping/native_pay_apply.rb:362, 440` | Uses `evidence` and `shifts_touching_dates`, never the hold. Unchanged. |
| Last legacy close verifier | `timekeeping/cutover/last_legacy_close_verifier.rb:128–142` | Treats `applies?` or *any* seal as "must be sealed", so it must change (section 3.6). |
| First native close verifier | `timekeeping/cutover/first_native_close_verifier.rb:2013–2045` | Requires a real commit seal. Stays strict. |
| Pay run status and plans | `payroll_source_freshness_controller.rb:19–61` | Gains the confirm action. |
| Phone clock readiness, module switch, conversion, new subjects | #1480, `timekeeping/go_live_guard.rb` | Relaxes (section 5.4). |

## 2. The corrected rule

### 2.1 Rule

`applies?` keeps its meaning ("evidence must be recorded and compared"), so sealing is unchanged. New code decides what a missing seal means.

For a committed run with **no** commit seal, inside the release check:

| # | Condition, first match wins | Result |
|---|---|---|
| 1 | The run has a `release_confirmation` seal (section 3) | Compare against it, like a commit seal |
| 2 | The run was paid from native time: an item with `hours_source_key = "payroll_time"`, a `NativeTimePayApplication`, or a native `PayrollTimeAllocation` | Hold, `payroll_source_missing_seal`. Not confirmable (section 3.5). |
| 3 | The run pays no hours (section 2.3) | No hold |
| 4 | Native time exists in the run's evidence window (section 2.2) | Hold, `payroll_source_unconfirmed`. An admin can confirm. |
| 5 | Otherwise | No hold |

```ruby
# PayrollSourceFreshness, sketch
def verify_for_release!(lock: false)
  seal = commit_seal || release_confirmation_seal
  return verify_missing_seal!(lock: lock) unless seal
  return seal if pays_no_hours?                       # 2.3
  current = evidence(lock: lock).as_of(seal_version(seal))
  # ... unchanged comparison
end

def verify_missing_seal!(lock:)
  subjects_scope.order(:id).lock("FOR SHARE").load if lock
  raise missing_seal_error if paid_from_native_time?
  return if pays_no_hours?
  raise unconfirmed_error if native_time_in_window?
end
```

`fence_release!` keeps its cheap unlocked `applies?` check first, so companies without clock subjects still take no locks. Past that, the decision is made live, under the fence, every time. Nothing is stored for an exempt run, so there is no "exempt" flag to go stale. If someone later enters a shift on those dates, the hold appears and the admin can clear it.

**Why not "committed before go-live" or "the payee had a clock subject during the period"?**

- By 1.1, every unsealed run was committed before its scope had a subject. A date test would exempt all of them, including a run whose last days were then worked on the clock.
- A subject only means someone is set up to clock. It carries no time. Testing for time gives the same protection without holding a run because a worker was enrolled.

### 2.2 "Native time in the window"

- **Who:** `subjects_scope`, unchanged. A worker missing from the run who has time on its dates is exactly what an admin should see.
- **Dates:** the evidence window, from the first day of the workweek containing `start_date` through `end_date` (261, 265). Leading days count because they can change overtime.
- **Counts:** shifts from `shifts_touching_dates` whose status is not in `TimekeepingShift::UNCOUNTED_STATUSES` (`undone`, `withdrawn`). Open shifts and denied shifts count. Current native daily records with hours also count.
- **Does not count:** converted AIRE history (section 2.5), company workweek settings, schedules, leave.

### 2.3 Runs that pay no hours

A bonus, commission, tips or adjustment run can share dates with a live clock period. Today, even when properly sealed, its checks go on hold when a paid worker clocks in the next day, though the bonus did not depend on hours.

`pays_no_hours?` is true only when all of these hold:

- `run_purpose` is `bonus`, `commission`, `off_cycle_tips` or `adjustment`;
- every paycheck has zero regular, overtime, holiday and PTO hours;
- nothing on the run came from native time (rule 2).

Such a run skips the *time* comparison at client approval, commit and release. It is still sealed, and the payable revision check at client approval and commit still runs. An adjustment that carries late hours has hours, so it is checked normally. Regular, final and correction runs are never treated as "pays no hours".

### 2.4 Cases

| Case | Today | With W-F |
|---|---|---|
| Regular run committed before time tracking | Held | Prints |
| Old run, company later hires its first clocking worker | Held | Prints |
| Run committed Jan 13 for Jan 1–15, clock starts Jan 14 | Held, no way out | Held, admin confirms or plans the Jan 14–15 time |
| Payee never clocks | Held if anyone in scope clocks | Prints, unless someone in scope has time on its dates |
| Bonus run during a live clock period | Held on the next shift | Prints |
| Final paycheck run | Scope is workers on the run | Same scope, new rule |
| Corrective paycheck for an old run | Sealed at issue if the worker has a subject | Unchanged. The original run is judged separately. |
| Correction run replacing a voided run | Sealed at commit if in scope | Unchanged |
| Voided run | Held like any other | Same rule as any run. Voiding is never blocked. |
| Sealed run, time changes after commit | Held until a plan | Unchanged, unless it pays no hours |
| Approved run with no approval seal, no time on its dates | Commit refused | Commit allowed, and it is sealed at commit |
| Approved run with no approval seal, time on its dates | Commit refused | Commit refused: unapprove, recalculate, approve |
| Same person employed by two clients | Judged per company | Unchanged: subjects, employees and seals are company-scoped |

The second-to-last row keeps the existing spec "refuses an approval made before native time existed for the run" (`api/spec/services/payroll_source_freshness_spec.rb`).

### 2.5 Converted AIRE history

Conversion writes real `TimekeepingShift` rows with `entry_source: "manual_recovery"` (`conversion/converters/time_entries.rb:245–253`) on dates AIRE already paid. A shift test alone would hold every converted period. `entry_source` cannot separate them, because native recovery entries use the same value.

1. **Unsealed runs.** Ignore a shift that is the target of a `converted` `ExternalWorkforceConversionItem`. Ignore a native daily record only when all of its `contributing_shifts` are converted. Each converted shift also carries `external_origin` in its punch metadata, which a spec can use as a cross-check.
2. **A converted shift edited afterwards** (a correction or review decision recorded after the conversion run completed) counts again. Someone changed time that was already paid.
3. **Sealed legacy runs.** If subjects exist before the last AIRE-paid run commits, that run is sealed, and a later conversion would add rows and make it stale. For a run whose `start_date` is before the fence's `native_effective_on`, evidence leaves out unedited converted shifts. This changes the digest, so it is **evidence version 4**, with `as_of` support for versions 1–3 as versions 2 and 3 did (73–126).
4. **The first native run** keeps converted shifts on its leading workweek days, because they decide overtime. Convert history *before* approving that run. If conversion runs later, the existing "time changed" hold and plan are correct.

Item 3 ships before AIRE's conversion. Tax does not need it.

### 2.6 Late time and the cutoff

Decided Dec 20: time still unapproved at the lock goes to the next regular payroll, or an off-cycle run when it can't wait. Today this would misfire twice:

- The seal covers *all* shifts in the window, approved or not. Approving a held-out shift next week adds a review row and puts last period's checks on hold.
- The next run's evidence starts at its own workweek (261), so a late shift from before that is in nobody's evidence.

The cutoff enforcement PR must therefore keep this contract:

1. At the lock, each held-out shift gets an append-only carry record: source run, shift, worker, reason.
2. The source run's seal lists those shifts as `held_out` and leaves them out of the digest. Later approval or correction of a held-out shift does not hold the source run.
3. The paying run's evidence adds carried shifts by ID, whatever their dates.
4. A shift is carried to one open payer at a time, and stays visible as owed until a paying run commits. If that run is voided, it is owed again.
5. Overtime for a carried shift uses the workweek it was worked in, not the week it is paid in.
6. This uses evidence version 4 or later and ships together with enforcement, never after it.

Until enforcement ships, unapproved hours keep blocking the apply step, as now (`native_pay_apply.rb:423–433`).

## 3. Admin action: "Confirm time for this payroll"

### 3.1 Who

- New capability `confirm_payroll_time_source` in `staff_role_policy.rb`: `super_admin`, `org_admin`. Same level as `manage_time_tracking_lock` (38). Not `admin`, not delegable, never a client user.
- Active staff login with payroll access and access to the company, re-read `FOR SHARE` inside the transaction like `validate_disposition_actor!` (1189–1195).
- A fresh **second factor** through `require_direct_second_factor_verification!` (`recent_verification.rb:26–41`), which also refuses View As and "Sign in as".

### 3.2 What the admin does

The screen lists each worker with native time on the run's dates: dates, hours, review status, and what this payroll paid them. For each worker the admin picks:

- **Already paid in this payroll**: the hours were included when payroll was entered.
- **Still owed**: the time was not paid here.

A reason of 10–1,000 characters is required.

The confirmation's baseline contains the "already paid" workers' evidence rows and the company workweek rows. "Still owed" rows are left out, so the normal comparison shows them as added. The run then reads "Time changed", and the **existing** late-correction form (516–581) assigns a payer. Printing resumes when every owed row has a plan. This reuses the chain, the single-payer index and the delivery tracking without a second mechanism.

If every worker is "already paid", printing resumes at once.

### 3.3 What it records

One row in `payroll_source_seals` with a new stage, `release_confirmation`:

| Field | Value |
|---|---|
| Existing digest, window and `sealed_by`/`sealed_at` fields | As for a commit seal, from the baseline rows |
| `evidence` | Baseline entries, plus `worker_decisions` (employee ID, decision, entry keys) and the full digest the admin reviewed |
| `confirmation_reason` (new, nullable) | The reason |
| `idempotency_key`, `request_fingerprint` (new, nullable) | Section 3.4 |

Constraints: extend the stage check; require the three new columns exactly when the stage is `release_confirmation`; a partial unique index on `pay_period_id` for that stage, and on `(company_id, idempotency_key)`.

A separate stage matters. A confirmation is a person's statement after the fact, not proof of what commit saw. It must never satisfy a verifier that asks for a commit seal.

Also written: an `AuditLog` row `payroll_source.release_confirmed` in the same transaction, with IDs, digests, counts and the reason, and no names or amounts in metadata. Hours, pay and check numbers are never changed.

**RLS:** the table is already company-protected (`api/lib/rls_tables.rb:51`), append-only by trigger (`support/payroll_source_seal_guards.rb`) and tied to the period by a composite foreign key. New columns inherit all three. The RLS spec gains a confirmation case.

### 3.4 API, locking and idempotency

`POST /api/v1/admin/pay_periods/:pay_period_id/source_freshness/confirmation`
Body: `expected_source_digest`, `decisions: [{ employee_id, decision }]`, `reason`, `idempotency_key`.

Lock order is the one in the class header (29–38): Organization, Company, module switches, PayPeriod, acting User, clock subjects. Under those locks it recomputes everything, then inserts.

| Situation | Result |
|---|---|
| Same key, same request | 200 with the recorded confirmation |
| Same key, different request | 409 `idempotency_key_reused` |
| Already confirmed, including by someone else at the same moment | 409 `payroll_time_already_confirmed`, from the unique index |
| Time changed since the admin loaded the list | 409 `payroll_source_changed_again`, reload and review |
| A listed worker has no decision, or an unknown worker is sent | 422 |
| Commit seal exists, run not committed, or nothing to confirm | 422 |

There is no undo. If time changes after confirmation, the run is compared against the confirmation and uses late-correction plans, like a sealed run.

### 3.5 What cannot be confirmed

A run paid *from* native time (rule 2) with no commit seal should not be possible. If it happens, the record of what was paid is missing, and an admin's statement should not paper over it. The hold stays and names engineering as the owner. Shadow mode (section 5.2) reports any such run; the expected count is zero.

### 3.6 Verifiers

- `LastLegacyCloseVerifier`: look only at the three original stages, and require seals only when one of those exists or the new rule would hold the run. Otherwise it keeps requiring the client-approved revision, as it does today for companies without subjects. A confirmation alone never makes it pass.
- `FirstNativeCloseVerifier`: no change. It already filters by stage and timestamp.
- `lineage_start_seal` (982–988) and `STAGE_LABELS` (57–61): add the new stage, or plans on a confirmed run would show as replaced.

## 4. Copy

The print dialog matches the server's exact English sentence to choose its words (`UnifiedCheckPrintDialog.tsx:126–148`), then repeats that sentence as "Payroll's note" (1163). Send `hold_code` with the queue and checks list, choose copy by code, and remove the note. An unknown code shows the server message.

### Printing paused: time needs an admin's review (`payroll_source_unconfirmed`)

> **Printing is paused for this payroll**
> Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. Someone needs to check whether those hours were already paid. Nothing is wrong with the checks themselves, and no amounts have changed.

| Viewer | Next step |
|---|---|
| Organization Admin | "Review the hours and mark each worker as already paid or still owed. It takes your second sign-in step." Button: **Review time for this payroll** |
| Other staff | "Ask an Organization Admin to open this pay run and choose Review time for this payroll. Don't write replacement checks by hand: the hours could be paid twice." Button: **Open the pay run** |

### Time changed after commit (`payroll_source_changed`)

> **Printing is paused for this payroll**
> Someone changed time after this payroll was committed. The amounts on these checks stay the same. The change has to be assigned to a later payroll before these checks can be printed.

Next step: the existing late-correction plan, with the existing role wording.

### Missing record (`payroll_source_missing_seal`)

> **Printing is paused for this payroll**
> This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.

### Other text

- Disabled check row: "Waiting on this payroll's time review. See the note at the top."
- Confirm dialog title: "Were these hours already paid?" Choices: "Already paid in this payroll" and "Still owed".
- If any hours are owed: "Next, choose the payroll that will pay them. Printing starts again after that."
- Success: "Time confirmed. You can print these checks."
- Pay run page, later: "Time confirmed by {name} on {date}. Reason: {reason}". The print dialog shows no banner.
- Approved run, commit refused: "Time was recorded for this payroll after it was approved. Unapprove it, recalculate, and approve it again."

The dialog, checks list, pay run banner (`PayRunSourceFreshness.tsx:201–214`) and help text all change together.

**For the walkthrough video:** the demo runs were committed before the demo had any clock records, then clock records were added. W-E fixes the seed order. With W-F the same demo would print unless the clock records fall on the run's own dates.

## 5. Delivery

### 5.1 Migration and backfill

- One migration: three nullable columns, the stage check, the confirmation check and two partial unique indexes. `payroll_source_seals` had no rows in production on Dec 20, so locks are brief; set `lock_timeout` as the original did. Update `DatabaseIntegrity` and `schema.rb`.
- **No backfill of seals.** A backfilled commit seal would claim that commit saw evidence it never saw, and the rule does not need it.
- Rollback: leave the columns in place and turn the setting off. The migration's `down` refuses if any confirmation exists.

### 5.2 Setting

`PAYROLL_SOURCE_HOLD_RULE`, default `off`. An unknown value is treated as `off`.

| Value | Behavior |
|---|---|
| `off` | Today's rule. Existing confirmations are still honored. The confirm endpoint returns 404. |
| `shadow` | Today's rule is enforced. A read-only rake task reports both decisions per run: IDs, codes and counts only. |
| `on` | New rule, confirm action, and the relaxed guard. |

It is global, not per company, because the new rule can only remove a hold or make it clearable. Companies without clock subjects return early, as today.

**Rolling back after a real company is live is not safe by default.** `off` would hold every old unsealed run again. From that point, fix forward. Going back to `off` needs a list of affected runs first (the shadow report) and the lead's approval.

### 5.3 PRs

| PR | Content | Merge |
|---|---|---|
| 1 | Rule, predicates, hold codes, setting, shadow report, `LastLegacyCloseVerifier` | From Jan 16, setting `off` |
| 2 | Migration, capability, confirm endpoint, audit | After 1 |
| 3 | Print dialog, checks list, pay run banner, confirm dialog, help | After 2 |
| 4 | Relax #1480's guard, readiness and GA doc | After 2 and 3, active only when `on` |
| 5 | Converted history, evidence version 4 | Before AIRE conversion |
| 6 | Cutoff enforcement with the 2.6 contract | Separate W-F PR, before a real company uses lock mode |

Order in production: deploy 1–4 `off`; run `shadow` and review the report; rehearse on the local production mirror; turn `on`; walk through the demo; only then turn on a real company's clock.

For Cornerstone Tax on Feb 6–7, PRs 1–4 should be `on` by **Jan 29**, leaving a week for the rehearsal. PR 6 is needed only if Tax uses lock mode from day one. PRs 1 and 2 touch payment release and need a cross-family review.

### 5.4 How #1480's guard relaxes

`Timekeeping::GoLiveGuard.unsealed_runs` stays the single decision point. With the setting `on`, it returns only:

- committed runs the new rule would hold now and that are not confirmed;
- approved runs that could not commit under the new rule.

For a company with no native time this is empty, so Phone clock can turn on while old checks are still outstanding. `refuse_new_subject!` uses the same list. That means one held run would also block a new hire's first clock-in, so for a company whose clock is **already on**, `refuse_new_subject!` stops blocking. The hold itself is enough protection there.

The switch screen adds a warning, not a block, when a committed or approved run covers today or later: "Time clocked on dates already covered by a committed payroll will pause that payroll's checks until an admin reviews it. Start on the first day of a pay period to avoid this."

The blocker text drops "until the fix for earlier payroll ships" and links to the run to review. With the setting `off`, #1480 behaves exactly as merged.

## 6. Tests

**Rule** (`payroll_source_freshness_spec.rb`)
- Every row of 2.4, with the setting `off` and `on`.
- New hire's subject does not hold an old run. Subject with no shifts does not hold.
- Undone and withdrawn shifts do not hold. Open, denied, overnight and corrected-into-window shifts do.
- Shift on a leading workweek day holds. A shift the day after `end_date` does not.
- Bonus run: sealed, next shift does not hold. The same run with one hour on it does.
- Same person in two companies: time in one never affects the other.
- Converted shift does not hold. Edited converted shift does. Version 1–3 seals still compare equal after version 4.

**Confirmation**
- Role matrix: org admin and super admin allowed; admin, manager, accountant, client manager, unassigned org admin refused. View As, "Sign in as" and a stale second factor refused.
- All paid; all owed, then plan, then print; mixed workers; time changed after confirmation.
- Idempotent replay, reused key, missing and unknown workers, run with a commit seal, run paid from native time.
- RLS isolation, append-only trigger, cross-company foreign key, audit row content.

**Every release caller in 1.2** gets one exempt, one held and one confirmed case. The single and batch PDF, package generation and download, mark printed, record issued, reissue and direct deposit paths must agree with the print queue.

**Concurrency** (`payroll_source_freshness_concurrency_spec.rb`, real connections)

| Race | Expected |
|---|---|
| First shift vs. printing an exempt run | One waits. Either the print finishes first and the next one is held, or the print is held. |
| First clock subject vs. `commit!` | Commit either seals, or finishes before the subject exists |
| First shift vs. `approve!`, then `commit!` | Commit is refused or the shift is in the seal. Never committed with unseen time. |
| Confirm vs. a shift edit | Confirm records the edit or returns 409 |
| Confirm vs. confirm | One row, one 409 |
| Confirm vs. printing | Print is held or passes, no deadlock |
| Confirm vs. `commit!` of the run paying the owed time | No deadlock, one payer |
| Guard passes vs. a run committing at the same moment | Switch-on sees the run |

**Browser:** print dialog at 390 and 1280 px for both roles and all three codes; confirm then print; keyboard and screen reader labels.

## 7. Risks

| Risk | Guard |
|---|---|
| A run prints while its worker is owed time | Any native time on its dates still holds it. Regular runs also cover active workers who are not on the run. |
| "Already paid" chosen carelessly | Second factor, per-worker choice beside paid hours, reason, audit, permanent record |
| "Still owed" time is paid twice or forgotten | Existing single-payer index, delivery tracking and overdue state |
| New predicate misses a kind of native time | It uses the same shift query as the evidence. A spec asserts that any non-workweek evidence row from counted, unconverted time also trips it. |
| Extra queries on each print | Only for unsealed runs of companies with subjects, once per fence. Confirm with `EXPLAIN` on the mirror. |
| Shadow report finds a surprise | Do not turn `on` until each difference is explained |
| Old package PDFs | A saved package is rechecked at download, so it follows the new rule too |

### Frozen until the AIRE cutover is done (no merges before Jan 16)

- `payroll_source_freshness.rb`, `payroll_source_seal.rb` and its migrations
- `pay_period_lifecycle_service.rb`, `payroll_review/revision_service.rb`, `issue_corrective_paycheck_service.rb`
- `payroll_item.rb`, `check_event.rb`, `direct_deposit_payment_confirmation.rb`
- `checks_controller.rb`, `check_print_runs_controller.rb`, the `check_print_*` services, `check_delivery_batch.rb`
- `native_pay_apply.rb`, `native_hours_worksheet_preview.rb`, `timekeeping/cutover/*`, AIRE calendar and import
- `UnifiedCheckPrintDialog.tsx`, `PayRunSourceFreshness.tsx`

The merge freeze of Dec 26–Jan 1 applies on top. Allowed now: this doc, #1480 (after the decision at the top), and W-E's demo seed fix. If the cutover slips, this freeze slips with it.

## 8. Open questions

| Question | Default if nobody objects |
|---|---|
| Does AIRE start its native clock on Jan 1, given the conflict above? | No. Keep the freeze and start on the first period after W-F is `on`. |
| Should a plain `admin` be able to confirm? | No. Organization Admin and above. |
| Is there a production run paid from native time without a seal? | Expected zero. The shadow report checks before `on`. |

Not verified while writing this: the indexes on the conversion item table (needed for the converted-shift lookup in 2.5), and production data, which this doc takes from the Dec 20 read-only checks in the timekeeping plan.
