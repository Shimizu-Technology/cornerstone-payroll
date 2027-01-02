# W-F: payment hold rule and time source confirmation

Status: design for review, Dec 21, 2026, revision 5 after four cross-family reviews. No app code changes in this PR.
Base: `main` at `45533379d`. Line numbers refer to that commit, and were rechecked against `cd79ef93c`, where none of the cited files changed. PR #1480 is cited at head `3a4ba71a0`, still open.
Scope: the W-F hold rule, the admin action that clears a hold, and check-printing copy. Cutoff enforcement ("lock" mode) is a separate W-F PR; this doc only fixes the contract between the two (section 2.6).

## Summary

- **Problem.** A committed pay run with no commit seal goes on a payment hold as soon as any worker in its scope gets a clock subject. Nothing in the app clears it.
- **Rule.** Keep sealing exactly as today. Change only what a *missing* seal means: hold the run only if native time exists in its evidence window (its pay dates plus the leading days of that workweek). With no such time, there is nothing to compare and the run prints.
- **Way out.** When native time does exist there, an Organization Admin sorts it into "already paid in this payroll" or "still owed". That writes one append-only confirmation. Owed time goes through the existing late-correction plan.
- **Rollout.** One environment setting with `off`, `shadow` and `on`. With it `off`, nothing about today's holds, deadlines, locks or status changes. No backfill. #1480's guard then blocks only runs the new rule would hold.

### AIRE's native clock waits for W-F

**Working assumption, pending the product owner's decision: AIRE's native clock starts on the first pay period after W-F is fully on, about Feb 1.** Until then AIRE keeps its current clock.

AIRE's cutover steps turn on Phone clock (`docs/runbooks/AIRE_CUTOVER_CONTINUITY.md`, "Order with an active external source", step 3). AIRE has committed runs, and production has no seals. With #1480 merged, that step is refused. Without #1480, the first clock subject holds AIRE's earlier unsealed runs, including any with checks still to print.

Merging part of W-F early with the setting `off` would not help. AIRE needs all of these first:

- the new rule and confirm action deployed and the setting `on` (PRs 1–3);
- #1480's guard aligned with the rule (PR 4);
- converted AIRE history excluded, before any conversion runs (PR 5).

That is the whole payment-path change, in the window the freeze protects. The Jan 16 period will already have started when W-F can merge, so Feb 1 is the first realistic start. Confirm this before the Dec 29 go/no-go.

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
| Record as issued, one or many | `payroll_item.rb:378–399, 449–455`, `api/app/services/check_delivery_batch.rb:49–73` | fence |
| Reissue a check | `checks_controller.rb:529–540` | fence |
| Direct deposit confirmation | `checks_controller.rb:435–457`, `direct_deposit_payment_confirmation.rb:34–42` | fence and validation |
| Check package generation, run by `api/app/jobs/check_print_generation_job.rb:14` | `check_print_run_generation_service.rb:39, 138–149` | `check_release!`, then `fence_release!` |
| Saved package download | `check_print_runs_controller.rb:107–130` | fence |
| Check event validation (prepared, printed, delivered, reprinted, batch downloaded) | `check_event.rb:62–67` | `require_release_ready!` |
| Detached AIRE checks | `timekeeping/retirement/detached_proof_write.rb:35`, `timekeeping/retirement/detached_instrument_retirement_policy.rb:269` | fence |
| Print queue and checks list (display) | `check_print_queue_service.rb:114–118`, `checks_controller.rb:1030–1039` | `release_blocker` |

`fence_release!` (200–214) takes Organization, Company and PayPeriod locks, then calls `verify_for_release!(lock: true)`, which locks the clock subjects. Voiding a check is not held: `voided` is not in the event list above.

**Non-employee checks are held too when printed through a package.** Package generation verifies the pay run whatever was selected (`check_print_run_generation_service.rb:39`), and package download opens the run's fence whatever the package contains (`check_print_runs_controller.rb:123`). So a package holding only non-employee checks is refused by the server, not just by the dialog. W-F keeps that behavior and the dialog says so. Changing it would be a separate decision.

**Approval and commit:**

| Caller | Location |
|---|---|
| Approve: applied-time check, then staff seal | `pay_period_lifecycle_service.rb:61, 68` |
| Client approval: check, then seal | `payroll_review/revision_service.rb:239–247` |
| Commit: check, applied-time check, then commit seal | `pay_period_lifecycle_service.rb:151–152, 169` |
| Corrective paycheck commit seal | `issue_corrective_paycheck_service.rb:1053–1056` |

**Action lists and web code that must learn the new action and codes:**

| Place | Change |
|---|---|
| `api/app/policies/test_workspace_safety_policy.rb:17, 55` | Add `create_confirmation` to `BLOCKED_ACTIONS` and to `DEMO_ALLOWED_ACTIONS`. Without the first, a test workspace could confirm. Without the second, the demo can't. |
| `web/src/services/api.ts:127–132` (`SOURCE_TIME_CODES`) | Add `payroll_source_unconfirmed`, `payroll_source_missing_seal` and the confirm codes in 3.4 |
| `web/src/components/payroll/PayrollCommitDialog.tsx:115–116` | Handles three time codes today. Add `payroll_source_unsealed`, which commit can already return today. |
| `web/src/lib/payrollTimeHold.ts`, `web/src/types/index.ts:3583–3590` | Add the new state, codes and deadline fields (section 2.7) |
| `web/src/pages/pay-periods/pay-run/PayRunSourceFreshness.tsx:182` | Only `fresh` and `covered` get the green line. Any other state it doesn't know falls through to `return null`, so add `confirmed` or the page shows nothing. |

**Other readers:**

| Caller | Location | Effect of W-F |
|---|---|---|
| `NativePayApply` | `timekeeping/native_pay_apply.rb:362, 440` | Uses `evidence` and `shifts_touching_dates`, never the hold. Unchanged. |
| Last legacy close verifier | `timekeeping/cutover/last_legacy_close_verifier.rb:128–142` | Treats `applies?` or *any* seal as "must be sealed", so it must change (section 3.6). |
| First native close verifier | `timekeeping/cutover/first_native_close_verifier.rb:2013–2045` | Requires a real commit seal. Still does, but its copy of the plan deadline must follow the new one (section 3.6). |
| Pay run status and plans | `payroll_source_freshness_controller.rb:19–61` | Gains the confirm action. |
| Phone clock readiness, module switch, conversion, new subjects | #1480, `timekeeping/go_live_guard.rb` | Relaxes (section 5.4). |

## 2. The corrected rule

### 2.1 Rule

`applies?` keeps its meaning ("evidence must be recorded and compared") for approval, commit and sealing. Payment release stops using it directly: a new `release_gate?` decides whether a committed run needs a release check at all, and every release entry point uses it (below).

This section describes the setting `on`. With `off`, every entry point keeps today's behavior, except for a run that was already confirmed (section 5.2).

For a committed run with **no** commit seal, inside the release check:

| # | Condition, first match wins | Result |
|---|---|---|
| 1 | The run has a `release_confirmation` seal (section 3) | Compare against it, like a commit seal, over the scope in 2.2 |
| 2 | The run was paid from native time: an item with `hours_source_key = "payroll_time"` **or** `timekeeping_source = "native_time"` (`NativePayApply::SOURCE_KEY`, `TIMEKEEPING_SOURCE`), a `NativeTimePayApplication`, or a native `PayrollTimeAllocation`. This is the same test as `last_legacy_close_verifier.rb:102–104`. | Hold, `payroll_source_missing_seal`. Not confirmable (section 3.5). |
| 3 | The run pays no hours (section 2.3) | No hold |
| 4 | Native time exists in the run's evidence window (section 2.2) | Hold, `payroll_source_unconfirmed`. An admin can confirm. |
| 5 | Otherwise | No hold |

```ruby
# PayrollSourceFreshness, sketch
def release_seal = commit_seal || release_confirmation_seal

# The wide scope (2.2) only for a confirmation, or for an unsealed committed
# run under the new rule. Approval and commit seals keep the scope they were made with.
def scope_for(seal)
  return release_scope if seal&.stage == "release_confirmation"
  return release_scope if seal.nil? && pay_period.committed? && rule_on?
  subjects_scope
end

# Committed runs only. Approval, commit and seal! keep using applies?.
def release_gate?
  return applies? if commit_seal
  return true if release_confirmation_seal                       # on or off
  rule_on? ? release_scope.exists? : applies?
end

# status_payload and record_disposition!, which also serve approved runs
def source_gate? = pay_period.committed? ? release_gate? : applies?

def verify_for_release!(lock: false)
  seal = release_seal
  unless seal
    raise unsealed_error unless rule_on?                         # today's hold
    return verify_missing_release_seal!(lock: lock)
  end
  return seal if rule_on? && pays_no_hours?                      # 2.3
  current = evidence(lock: lock, subjects: scope_for(seal)).as_of(seal_version(seal))
  # ... unchanged comparison
end

def verify_missing_release_seal!(lock:)
  release_scope.order(:id).lock("FOR SHARE").load if lock        # 2.2
  raise missing_seal_error if paid_from_native_time?
  return if pays_no_hours?
  raise unconfirmed_error if native_time_in_window?(release_scope)
end
```

The decision is made live, under the fence, every time. Nothing is stored for an exempt run, so there is no "exempt" flag to go stale. If someone later enters a shift on those dates, the hold appears and the admin can clear it.

**One gate for every entry point.** If the fence used the wide scope and the rest kept `applies?`, the print queue would show no hold while printing failed. A run whose only clock subject is a former worker left off the run would also stay held for good, because the plan that pays their time is refused. All of these change together in PR 1:

| Entry point | Today | With W-F, for a committed run |
|---|---|---|
| `require_release_ready!` (184), and through it `release_blocker` (190–195), check events and paycheck checks | `applies?` | `release_gate?` |
| `check_release!` (221) | `applies?` | `release_gate?` |
| `fence_release!` (206) | `applies?`, before locking | `on`: locks first, then `release_gate?`. `off`: `release_gate?` before locking, as today, so a run with a confirmation is still fenced even when `applies?` is false. |
| `verify_for_release!` (453) | `evidence` over `subjects_scope` | `evidence(subjects: scope_for(seal))` |
| `record_disposition!` gate (522) | Refuses unless `applies?` | `source_gate?` |
| `record_disposition!` evidence (530) | `subjects_scope` | `scope_for(seal)`. The digest must equal the one the page showed. |
| `status_payload` gate (473) and evidence (476) | `applies?`, `subjects_scope` | `source_gate?`, `scope_for(seal)` |
| `eligible_target_pay_periods` default argument (996) | `evidence` | `evidence(subjects: scope_for(reference_seal))` |
| `employee_names` (1035–1040) | Paychecks plus `subjects_scope` | Paychecks plus `scope_for(reference_seal)`. Otherwise a former worker's change has no name on the page or in the plan. |
| Confirm endpoint (3.4) | New | `release_scope` |

**Approved runs are unchanged here.** Status and plans also serve approved runs, whose reference seal is a staff or client approval. `source_gate?` uses `applies?` for them and `scope_for` returns `subjects_scope`, the scope those seals were made with. The wide scope would add former workers to the comparison and make a good approval read as "Time changed".

`link_delivery!` (585–625) has no gate and reads the worker IDs saved on the plan, so it only needs the `lineage_start_seal` fallback in 2.7. `evidence` with no argument keeps `subjects_scope`, so approval, sealing, `NativePayApply` and the cutover verifiers see what they see today. The memoized values these use are added to `reset_memos!` (629), which the plan and confirm actions call after locking.

**Lock before deciding.** Today `fence_release!` asks `applies?` *before* it takes any lock (206), and skips the fence when the answer is no. A first clock subject and first shift can commit between that question and the print. With the setting `on`, the fence takes the locks first, and then decides, reading uncached. Phone clock, kiosk and assignment writers take the Company row `FOR SHARE` or stronger before they insert a subject or shift, so the two are ordered: the print sees the shift, or the shift waits until the print has committed.

**Companies that skip the locks.** A company with no Phone clock activation row, open or closed, **and** no clock subject keeps today's early return. That is every client without time tracking. Both lookups are needed and both are cheap: activation rows stay after a switch-off (`turned_off_at`), and a subject alone also counts.

This leaves one unlocked gap: the clock is switched on for the first time, a worker is set up and a shift is recorded, all between the fence's lookup and the end of the same print request. The result is the same as printing just before switching on, and the switch-on guard (5.4) has already looked at the run by then. Once the clock has ever been on, the fence always locks, including when no subject exists yet, which is where the race is realistic.

**How it locks.** Call `CheckWriteLock.lock!(company_id:, pay_period_ids:)` (`api/app/services/check_write_lock.rb:34–58`) instead of the fence's own three lock calls (207–210). It takes the same rows in the same order, skips any the transaction already holds, and adds a check the fence lacks: after locking the Company row it compares `organization_id` with the organization it locked, and raises `OrganizationChanged` if the client was transferred in between. `ApplicationController` already turns that into a conflict. `check_print_runs_controller.rb#pdf` ends in `rescue StandardError` (503), so it must re-raise or handle `OrganizationChanged` itself.

**Who newly takes locks.** Only two requests, and only for companies that have ever had Phone clock on:

- the single check PDF (`checks_controller.rb:332`);
- the first check of a package download (`check_print_runs_controller.rb:65`). Its second check, when there is one, already locks (118).

Both end the transaction before rendering or reading storage. Package generation is not new: `finalize_run!` takes `CheckWriteLock` at 245, before the fence at 247. Update the class header (40–42), which promises no locks without subjects.

**What a print can wait behind.** The fence needs the Company row `FOR UPDATE`, so it waits for every transaction holding that row `FOR SHARE`. Two can be long:

- an AIRE history conversion batch, up to 100 records in one transaction (`external_workforce_history/gate.rb:39–66`, `conversion/runner.rb`);
- `NativeHoursWorksheetPreview`, which holds it while it builds the worksheet, longest when it saves.

Printing, mark printed and commit already wait behind these today when they use `CheckWriteLock`. W-F adds the two PDF requests above. Run conversion outside check-printing hours, and measure both waits on the mirror before `on`. While a fence waits, later punches for that company can queue behind it, so also measure punch delay. Conversion batches should be made smaller if either wait is noticeable.

The unlocked display checks (`release_blocker`, `check_release!`) stay unlocked. They are advisory, and every release re-checks under the fence.

**Why not "committed before go-live" or "the payee had a clock subject during the period"?**

- By 1.1, every unsealed run was committed before its scope had a subject. A date test would exempt all of them, including a run whose last days were then worked on the clock.
- A subject only means someone is set up to clock. It carries no time. Testing for time gives the same protection without holding a run because a worker was enrolled.

### 2.2 "Native time in the window"

- **Who:** a new `release_scope`, wider than `subjects_scope`. For a regular run: **every** clock subject in the company, whatever the employee's status today, except workers explicitly excluded from the run who have no paycheck on it. For other runs: workers with a paycheck on the run, as today.
- **Why wider:** `subjects_scope` uses *currently* active employees (134–136). If a worker clocked time on these dates, was left off the run and has since been terminated, their time would drop out and the run would print with nobody told. Hire and termination dates are not used either, because they can be wrong or blank, while a shift is evidence on its own.
- **Where it applies:** every entry point in the 2.1 table, for a confirmed run, or a committed run with no seal when the setting is `on`.
- **Commit-sealed runs keep `subjects_scope`**, so existing seals compare as before. This leaves a boundary. If a former worker was left off a commit-sealed run, the seal does not contain their time, and a later change to it does not hold the run. Putting them in new seals would not solve the first half: a seal proves that time has not *changed*, not that everyone was paid, so a left-off worker's hours would simply be sealed as seen.
  - The check for left-off workers is at the apply step. For a run paid from native time, `verify_complete_manifest!` (`native_pay_apply.rb:415–455`) looks at **every** employee subject in the company, former workers included, and refuses to apply when someone not excluded has time in the period that isn't in the preview.
  - Two cases stay uncovered, as today: a sealed run paid from typed or imported hours, and time added for a left-off former worker after the apply step. Section 7 says so, and section 8 asks whether to add a separate check.
- **Dates:** the evidence window, from the first day of the workweek containing `start_date` through `end_date` (261, 265). Leading days count because they can change overtime.
- **Later days:** days after `end_date` do not start a hold by themselves. See 2.8.
- **Counts:** shifts from `shifts_touching_dates` whose status is not in `TimekeepingShift::UNCOUNTED_STATUSES` (`undone`, `withdrawn`). Open shifts and denied shifts count. A current native daily record counts when `actual_worked_hours > 0`.
- **Does not count:** converted AIRE history (section 2.5), company workweek settings, schedules, leave.

### 2.3 Runs that pay no hours

A bonus, commission, tips or adjustment run can share dates with a live clock period. Today, even when properly sealed, its checks go on hold when a paid worker clocks in the next day, though the bonus did not depend on hours.

`pays_no_hours?` is true only when all of these hold:

- `run_purpose` is `bonus`, `commission`, `off_cycle_tips` or `adjustment`;
- every paycheck has zero `hours_worked`, `overtime_hours`, `holiday_hours` and `pto_hours`;
- every paycheck's `wage_rate_hours` buckets (`payroll_item.rb:1186–1203`) have zero regular, overtime, holiday and PTO hours. Hours can sit there while the totals are zero;
- the run has no `certified_payroll_time_entries` and no `PayrollTimeAllocation` of any source;
- nothing on the run came from native time (rule 2).

Unreadable or malformed hours count as hours. Such a run skips the *time* comparison at client approval, commit and release. It is still sealed, and the payable revision check at client approval and commit still runs. An adjustment that carries late hours has hours, so it is checked normally. Regular, final and correction runs are never treated as "pays no hours".

### 2.4 Cases

| Case | Today | With W-F |
|---|---|---|
| Regular run committed before time tracking | Held | Prints |
| Old run, company later hires its first clocking worker | Held | Prints |
| Run committed Jan 13 for Jan 1–15, clock starts Jan 14 | Held, no way out | Held, admin confirms or plans the Jan 14–15 time |
| Unsealed run: a worker clocked on these dates, was left off, then was terminated | Not held if they are the only subject | Held, admin confirms or plans |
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

Conversion writes real `TimekeepingShift` rows with `entry_source: "manual_recovery"` (`api/app/services/external_workforce_history/conversion/converters/time_entries.rb:245–253`) on dates AIRE already paid. A shift test alone would hold every converted period. `entry_source` cannot separate them, because native recovery entries use the same value.

1. **Unsealed runs.** Ignore a shift only when it is an *unedited converted shift*:
   - an `ExternalWorkforceConversionItem` has `disposition: "converted"`, `target_type: "TimekeepingShift"` and this `target_id`, with `converted_at` set. Use the item, not the run: the run's `completed_at` is empty while it is `in_progress` or `failed`, though its earlier batches are committed. The lookup uses `idx_ext_conversion_items_target` on `(company_id, target_type, target_id)`, which already exists (migration `20261215100000`);
   - and the shift's evidence still matches the versioned fingerprint saved when it was converted.
2. **The fingerprint.** PR 5 makes the conversion store two values in the item's `facts`: `native_fingerprint`, a digest of the shift's own evidence rows (`shift_entries`, 708–772), and `native_fingerprint_version`. That covers the shift, breaks, corrections, review decisions, work choice, category switches and exceptions. Any later change to any of them makes the shift count as time again.
   - The version names the exact row kinds and fields hashed. If a later release adds a kind to `shift_entries`, the code keeps the old recipe for old versions, so every converted shift doesn't suddenly read as edited. A missing or unknown version counts as time.
   - Comparing each row's `created_at` with `converted_at` would be wrong. `converted_at` is the batch's start time (`conversion/context.rb:31`, `item_writer.rb:201`), so the conversion's own rows are created *after* it.
   - Shifts converted before PR 5 have no fingerprint and count as time. Only demo companies could have any.
   - **Later passes.** `retry_children` (`time_entries.rb:90–108`) can add review decisions to a converted shift. Today it reads the shift's corrections and decisions with no subject lock, so a manager's correction could land between checking the old fingerprint and saving the new one, and be saved as "unedited". Under one lock on `worker.subject` (`FOR UPDATE`), inside the existing transaction (`item_writer.rb:122`), it must: reload the shift and its rows, compare them with the old fingerprint, write the decisions, and save the new fingerprint on the parent item. If the old one didn't match, it leaves the stored value alone and the shift stays "edited". First conversion saves its fingerprint under the same lock.
   - **Lock order.** Conversion already holds Organization, Company, then the AIRE source or Phone clock switch, all `FOR SHARE` (`gate.rb:45–57`), then the snapshots and the conversion run. Subjects come after all of those, which matches the native writers (Company before subject). One batch can touch many workers, and the worksheet preview locks subjects in ascending ID. So before its first write, `run_batch` must, in this order:
     1. Collect the employees matched to the workers in this batch's records.
     2. Create any missing clock subject for them with one insert, in ascending employee ID, that names the partial unique index `idx_timekeeping_clock_subjects_company_employee`: `ON CONFLICT (company_id, employee_id) WHERE employee_id IS NOT NULL DO NOTHING`, as `phone_clock.rb:1592–1596` already does, or `insert_all(..., unique_by: :idx_timekeeping_clock_subjects_company_employee)`. A bare `ON CONFLICT DO NOTHING` would also swallow conflicts on other indexes and hide a real error. Another writer can hold the Company row `FOR SHARE` at the same time, so it can be creating the same subject. A bulk insert skips model validations, so the employees must be read through this company first.
     3. Lock all of those subjects in one `ORDER BY id FOR UPDATE` query. A separate read afterwards is needed because `ON CONFLICT DO NOTHING` returns no row for a subject someone else created.
   - Without step 2, a subject created halfway through the batch would be locked out of order. `Context#clock_subject!` (`context.rb:155–158`) does a plain find, then `create!`, which can fail on the unique index. Make it conflict-safe the same way: find, insert with the same targeted `ON CONFLICT`, find again uncached. The lock in `retry_children` then takes nothing new, and protects any other caller.
   - **Undoing a converted review batch.** `ShiftReview#undo_batch!` locks the review batch `FOR UPDATE` (`shift_review.rb:1105–1108`) and then the subjects (1193–1197). Conversion goes the other way: it holds the subject, then inserts a decision whose foreign key needs the batch row. The two can deadlock. PR 5 makes `undo_batch!` refuse a batch whose `actor_role` is `converted_external_history` (`converters/review_batches.rb:27`), before it locks the batch or any subject:
     - **Where:** after the checks that decide whether this person may see batches at all: `ReviewBatchesOff` (1057), `ensure_company_reviewer_access!` (1078–1083) and the assigned review groups (1085–1096), and just before the batch lock (1105). Refusing earlier would tell someone with no access that the batch exists.
     - **How:** an unlocked read of that one column, scoped to the company. `actor_role` is set at creation and never changes. The answer is the existing `batch_not_reversible`, and a batch ID that doesn't exist still gets `batch_not_found`.
     - **Model:** `TimekeepingReviewBatch#reversible?` (`timekeeping_review_batch.rb:37–39`) returns false for these batches, so the batch list's `reversible` field (`shift_review.rb:3598`) never offers Undo.
   - These batches are AIRE's record of its own approvals, so undoing one in Payroll would be wrong anyway. It is possible today: their `finalized_at` is AIRE's time, so a recent one can still be inside the undo window. Batches made in Payroll are never used by conversion and keep their undo. The batch list must not offer Undo for a converted batch.
   - This changes the rule in `item_writer.rb:104–105` that a retry never touches the parent item. PR 5 updates that comment: only the two fingerprint facts may change.
3. **Daily records.** A record with hours is ignored only when its `contributing_shifts` list is **non-empty** and *every* shift in it is an unedited converted shift. An empty list is normal: clearing a day writes a record with no contributing shifts and only `cleared_shift_ids` (`native_day_projection.rb:443–454, 563`). "All of none" must never read as "all converted". Such a cleared record has zero hours, so it does not count as time anyway.
4. **Sealed legacy runs.** If subjects exist before the last AIRE-paid run commits, that run is sealed, and a later conversion would add rows and make it stale. A version 4 seal therefore records whether its evidence leaves out converted history, in `evidence["exclude_converted_history"]`, and the digest includes that value. When it is true, evidence leaves out **all** converted time:
   - the rows of unedited converted shifts;
   - daily records that meet the test in item 3, because the worksheet's days are evidence rows too (290–301);
   - those same daily records where `trailing_material_employee_ids` reads them (663–666). Otherwise converted overtime would decide that days *after* the period end matter, pull later native shifts into the evidence, move `material_ended_on`, and make the seal stale without any converted row in it.
   - **Decided once, when the seal is made.** It is true unless the run is paid from native time (rule 2), or it is a *native-owned* period: the company's `TimekeepingPeriodOwnershipFence` is in an enforcing state (`ENFORCING_STATES`, `timekeeping_period_ownership_fence.rb:9`) and the run's `start_date` is on or after its `native_effective_on`. A company with no fence row has no native-owned periods.
   - **Inherited within an approval.** A commit or client seal keeps the evidence version of an existing v1–3 approval. For a v4 approval, it takes the stored exclusion value. The close verifiers compare approvals and commit, so the seals for a single approval must use the same reading. Unapprove and approve again to begin a v4 approval before commit. A confirmation chooses its own value when it is recorded.
   - **Every comparison uses the stored value**, never the fence as it is now: release, status, plans, `as_of` and both close verifiers. A version 4 seal without the field fails closed as changed. Versions 1–3 had no such field and always counted converted rows.
   - **Verifiers check it.** `LastLegacyCloseVerifier#verify_seal` (`last_legacy_close_verifier.rb:153–167`) adds a `converted_history_not_excluded` blocker for a version 4 seal with the value false. `FirstNativeCloseVerifier` adds `converted_history_excluded` for a first native seal with the value true, because that run's overtime depends on the converted leading days (item 5).
   - This changes the digest, so it is **evidence version 4**. `as_of` must rebuild versions 1–3 with the converted rows included, as versions 2 and 3 did for theirs (73–126), and a version 4 seal records its earlier digests for `source_digest_as_of` (161–170).

   **Rollback, then activating again.** Take legacy run L (before the boundary) and first native run N:

   | Step | L | N |
   |---|---|---|
   | L committed while the fence is still `legacy_only` | Sealed with exclusion on: not native-owned, not native-paid | Not yet |
   | `begin_activation`, history converted | Still fresh: its seal ignores the converted rows | Approved and committed with exclusion off |
   | Rolled back to `legacy_only` | No change. The stored value still applies, so L stays fresh, no plan is needed and nothing is paid twice. | No change. N keeps comparing over converted rows, as it was sealed. |
   | Activated again, readiness runs | L is not stale, so `undelivered_payment` (`readiness_evaluator.rb:68`, `transitions.rb:65–72`) has nothing new to report | Unchanged |
   | Last legacy close | Passes `verify_seal`, and the new check sees exclusion on | |

   So rollback and activating again change nothing for a sealed run, and last-legacy actions stay allowed at every step, as `RecoveryVerifier` requires (`recovery_verifier.rb:29–30`). Deciding from the fence at comparison time would do the opposite: L would go stale on rollback, a confirmation can't clear a run with a commit seal, a plan would pay converted hours AIRE already paid, and activating again would be blocked by that same stale run. If the boundary date itself changes, a run sealed earlier keeps its value. A run sealed as legacy that becomes native-owned fails `FirstNativeCloseVerifier`, so a person reviews it.
   - **Version 4 protects only approvals started after PR 5.** An older seal is compared by its own version, which still counts converted rows. **Never convert dates covered by a version 1–3 commit seal, even after the checks are printed.** Conversion checks every time entry and its revisions against the seal's spanning workweek before writing. Keep the original snapshot for evidence and import a new snapshot without time on those dates. `LastLegacyCloseVerifier#verify_seal` compares the seal with current evidence at the seal's own version and accepts no late-correction plan.
   - **Rolling back the application release.** The previous application cannot verify v4 seals, including v4 release confirmations. Once any v4 seal exists, keep the v4 readers deployed and fix forward. Turning the hold setting off does not change how a v4 seal is read.
5. **The first native run** keeps converted shifts on its leading workweek days, because they decide overtime. Convert history *before* approving that run. If conversion runs later, the existing "time changed" hold and plan are correct.

All of this ships before AIRE's conversion. Until PR 5 is deployed, conversion stays refused for real companies (section 5.4). Tax does not need it.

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

### 2.7 Every place a seal is read

**`reference_seal` (462–468).** For a committed run it returns `commit_seal || release_confirmation_seal`. Status, recorded plans (525) and the guard all use it, so without this an owed-time plan could not be recorded on a confirmed run. `lineage_start_seal` (982–988) gets the same fallback, or plans on a confirmed run would show as replaced and could not be linked.

**`verify_against!` with no approval seal** (client approval and commit; scope is `subjects_scope`, as today):

| Condition, first match wins | Client approval and commit |
|---|---|
| Paid from native time | Refuse, `payroll_source_unsealed` |
| Pays no hours | Continue |
| Native time in the window | Refuse, `payroll_source_unsealed`: unapprove, recalculate, approve again |
| Otherwise | Continue |

"Continue" means the normal seal for that step is still written whenever `applies?`. There is no approval-time revision to compare with, which is already true today for every company without clock subjects. The other approval and commit gates still run.

The narrow scope is deliberate here. With the wide one, a run whose only native time belongs to a terminated worker would be refused at commit, and approving again could not help, because `seal!` skips when `applies?` is false. Instead that run commits and is held at release, where an admin can decide.

With an approval seal present and a run that pays no hours, compare the payable revision and skip the time digest.

**`status_payload` and `status_for`.** Both use `source_gate?` and `scope_for(seal)`, so a committed run's page agrees with printing and an approved run's page agrees with commit. `release_allowed` (493) must accept `confirmed` as well as `fresh` and `covered`.

| Run | `applies` | `state` | `code` | `release_allowed` |
|---|---|---|---|---|
| Committed, no seal, no time in the window | false | `not_applicable` | none | not sent, as today |
| Committed, pays no hours, no seal | false | `not_applicable` | none | not sent |
| Pays no hours, sealed and committed | true | `fresh`, "This payroll pays no hours, so time changes don't affect it." | none | true |
| Committed, time in the window, not confirmed | true | `unsealed` | `payroll_source_unconfirmed` | false |
| Committed, paid from native time, no seal | true | `unsealed` | `payroll_source_missing_seal` | false |
| Confirmed, nothing changed since | true | `confirmed` (new) | none | true |
| Confirmed, owed or changed time without a plan | true | `stale` | `payroll_source_changed` | false, plan allowed |
| Confirmed, every change planned | true | `covered` | none | true |
| Approved, pays no hours, sealed, payable revision matches | true | `fresh`, same message as the committed row | none | commit allowed |
| Approved, pays no hours, sealed, payable revision changed | true | `stale` | `payroll_revision_changed` | commit not allowed, approve again |
| Approved, no seal, time in the window | true | `unsealed` | `payroll_source_unsealed` | commit not allowed |
| Approved, no seal, no time in the window | true | `fresh`, "No time was recorded for this payroll." | none | commit allowed |

An approved run still waiting for a required client approval keeps `awaiting_client_approval` and cannot commit. `commit_allowed` and `disposition_allowed` are derived as today, so a plan still needs a seal. Accepted corrections awaiting delivery are returned in every state. Two fields support the deadline in 3.2: `latest_deliver_by` (existing) and `original_payday_passed` (new, boolean), which the page uses to say the time is already late. `confirm_allowed` is true only for `payroll_source_unconfirmed`; the endpoint checks the person's authority.

### 2.8 Days after the period end

Time after `end_date` in the last workweek usually cannot change this run's pay, but sometimes it does. For a worker who already has overtime by the period end and may be paid at more than one rate, the whole workweek sets the regular rate (`LaterWorkweekDays`, evidence lines 259–274, 654–688).

- **Commit-sealed and confirmed runs:** unchanged from `main`. That worker's trailing days stay in the evidence, and time added there puts the run on hold.
- **Unsealed runs:** a trailing shift alone does not start a hold. The trailing-day rule needs native overtime *inside* the period (663–666), and any native hours there already hold the run. This is not a regression: such a run was paid from hours entered another way.
- **Confirming:** the confirm screen and evidence use the evidence's own material end, so trailing days that matter are shown and covered.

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

The confirmation's baseline contains the "already paid" workers' evidence rows and the company workweek rows, taken from `release_scope`. "Still owed" rows are left out, so the normal comparison shows them as added. The run then reads "Time changed", and the **existing** late-correction form (516–581) assigns a payer. Printing resumes when every owed row has a plan. This reuses the chain, the single-payer index and the delivery tracking without a second mechanism.

If every worker is "already paid", printing resumes at once.

**The plan's deadline must be one that can still be met.** Today a plan needs `today <= deliver_by <= next_regular_payday` (543–548), and `next_regular_payday` (1127–1136) returns the first regular payday *after this run*. For a run two or more periods old that date has passed, so no plan can be recorded. Since a confirmation has no undo, "Still owed" would leave the run held for good. A sealed run has the same problem today when a change is found late.

Keep today's deadline wherever it still works, and relax it only where it can't be met. Call today's date the *original payday*. The first matching row wins:

| # | Run | Latest allowed date |
|---|---|---|
| 1 | Setting `off`, and the run has no confirmation | The original payday, even if it has passed, as today |
| 2 | The run has a confirmation, and the payroll that set the original payday is already committed | The late deadline below. That payroll can no longer pay the time. |
| 3 | The original payday is today or later | The original payday, unchanged |
| 4 | The original payday has passed | The late deadline |

Row 2 must be checked before row 3. A payroll is usually committed before its payday, so a confirmed run can match both, and row 3 would give a date no regular payroll can meet.

The late deadline is:

1. the `pay_date` of the earliest later regular run, under the existing filters, that is not committed and pays **after** today;
2. if there is none, the original payday stepped forward by the period length, until it is at least 7 days after today. The minimum matters for short periods: stepping a one-day period to "today or later" would give a deadline of today and no time to act. The plan is recorded now and linked when that payroll is created, as today.

Step 2 always gives a date, so an "owed" decision never fails for lack of one. The same date feeds `latest_deliver_by`, so the form agrees with the server. When the original payday has passed, the form says "This time is already late. Choose the earliest payroll you can." A corrective paycheck remains available for time that can't wait, or for a worker who has left.

### 3.3 What it records

One row in `payroll_source_seals` with a new stage, `release_confirmation`:

| Field | Value |
|---|---|
| Existing digest, window and `sealed_by`/`sealed_at` fields | As for a commit seal, from the baseline rows |
| `evidence` | Baseline entries, plus `worker_decisions` (employee ID, decision, entry keys), the full digest the admin reviewed, and `scope: "release"` so later checks use the same wide scope |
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
| Time, a paycheck or the worker list changed since the admin loaded the list | 409 `payroll_source_changed_again`. Nothing is saved, and the window's one button loads the new hours |
| The payroll was voided since the admin loaded the list | 409 `payroll_voided`, even when nobody listed was paid on it |
| A listed worker has no decision, or an unknown worker is sent | 422 |
| Commit seal exists, run not committed, or nothing to confirm | 422 |

There is no undo. If time changes after confirmation, the run is compared against the confirmation and uses late-correction plans, like a sealed run.

### 3.5 What cannot be confirmed

A run paid *from* native time (rule 2) with no commit seal should not be possible. If it happens, the record of what was paid is missing, and an admin's statement should not paper over it. The hold stays and names engineering as the owner. Shadow mode (section 5.2) reports any such run; the expected count is zero.

### 3.6 Verifiers

- `LastLegacyCloseVerifier`: look only at the three original stages, and require seals only when one of those exists or the new rule would hold the run. Otherwise it keeps requiring the client-approved revision, as it does today for companies without subjects. A confirmation alone never makes it pass.
- `FirstNativeCloseVerifier`: **must change in PR 1.** It ignores confirmations already, because it filters by stage, and it must keep doing so. But `compute_next_regular_payday` (2390–2406) is its own copy of the old deadline, and 2312 fails any plan dated later with `deliver_by_not_timely`. A plan recorded under the late deadline would then fail the close for good, because plans can't be edited.
  - Move the date calculation into one shared helper that takes the run, its seal and an `as_of` time. The service passes the current time. The verifier passes the plan's own `approved_at`.
  - Inside the helper, calendar dates and timestamps are compared separately. "Today" is `PayrollBusinessClock.date_for(as_of)` (Guam), and every payday comparison uses it, including the 7-day minimum. Which later runs count uses the raw `as_of` time: `created_at <= as_of`, and not committed yet (`committed_at` empty or after `as_of`). `as_of.to_date` would use the wrong day for part of every Guam day, and comparing by date would miscount a run committed the same day.
  - The verifier passes a date when it is on or before the original payday, as today, **or** when the original payday was already past on the day the plan was approved and the date is within the late deadline as of that day. A plan made in time can't use the late deadline.
  - If the calendar was edited since, so the late deadline can't be reproduced, the check fails and a person reviews it. The overdue and target checks (2326–2384) stay as they are.
  - The report marks such a plan `found_after_payday`. This needs no setting check: while the setting is `off`, the service can't record a plan like that.
- `STAGE_LABELS` (57–61): add the new stage. `reference_seal` and `lineage_start_seal` are in 2.7.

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

Button: **Open the pay run**.

### Other screens, with the rule `on`

Each one says what is on hold, why and the next step, and links to the pay run's time check (`/companies/:id/pay-runs/:id/work#payroll-source-freshness`).

| Screen | What it shows |
|---|---|
| Replace check | Before anything is typed: "This payroll is on hold. You can fix the amount now. The new check can't be printed until the hold is cleared." Link: **Clear the hold**, or **See what has to be cleared** for someone who can't clear it. Replacing stays allowed. |
| Lost check, Reissue | The hold's words above and the link. No new check can be made until the hold is cleared. A voided check has no hold of its own, so Reissue reads the payroll's. Its voided copy still opens. |
| Check register | On a check that hasn't been handed out: "On hold.", the reason and **Open the pay run**, in place of **Print check**. One that is already printed reads "Keep this paper check and don't hand it out until the hold is cleared." A passed payday reads "· on hold". |
| Paychecks, tax and other checks on a pay run, and Payments | A refused preview or print shows the hold's words and the link, and the list and the note at the top load again. |
| Mark Paid, and Record payment in Taxes owed | Nothing is recorded. The hold's words, "If you already sent this payment, record it once the hold is cleared.", and the link. Voiding stays allowed. |
| Catch up past payments | The check is listed under Excluded: "Its payroll is on hold. Clear the hold, then build a new preview.", with the link. |
| An open check preview or saved checks | It closes when a print or download is refused, or when the list loads again and the payroll is on hold. |

An Organization Admin who can't change the company reads who can clear the hold, like everyone else who can't.

A payment with no payroll of its own is never held, including one receipt that covers several payrolls.

The server marks these only while the rule is `on`: `hold_rule` in the meta of the checks list and the print queue, `payment_hold_code` in the checks list's meta and on a register row, and `code` with `pay_period_id` when a check's PDF, or recording a tax or other payment, is refused. Time changed after commit holds payment with the rule `off` too, so a screen must not choose the new words from that code alone.

### Confirm window refusals

One sentence and one button. The page does the reloading, so no sentence asks for it.

| Refusal | Sentence | Button |
|---|---|---|
| `payroll_source_changed_again`, `idempotency_key_reused` | "Time or a paycheck changed while you were reviewing, so nothing was saved." | **Show the new hours** |
| `decisions_mismatch` | "The list of workers changed while you were reviewing, so nothing was saved." | **Show the new hours** |
| `payroll_time_already_confirmed` | "Someone already confirmed the time for this payroll, so your answers weren't saved." | **Show this payroll** |
| `payroll_voided` | "This payroll was voided, so there is no time to confirm. Nothing was saved." | **Show this payroll** |
| `confirmation_not_allowed`, `nothing_to_confirm`, `payroll_source_missing_seal` | "This payroll's time can't be confirmed any more, so nothing was saved." | **Show this payroll** |

**Show the new hours** clears the answers and keeps the reason.

### Other text

- When non-employee checks are waiting too: "Other checks on this pay run wait as well, because the print file covers the whole pay run."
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
| `off` | Today's code path, see below. The confirm endpoint returns 404. |
| `shadow` | Same as `off`. A read-only rake task reports both decisions per run: IDs, codes and counts only. |
| `on` | New rule, confirm action, and the relaxed guard. |

**With `off`, merging PR 1 changes nothing for any run.** For a run without a confirmation, the gate is `applies?`, the scope is `subjects_scope`, an unsealed run gets today's `payroll_source_unsealed` hold, the no-hours exception is not used, the fence takes the same locks for the same runs, `status_payload` returns the same states, and the plan deadline is the original payday. PR 1's specs run the existing freshness, lock and first-close suites unchanged with `off`.

The one exception is a run confirmed while the setting was `on`, if it is later switched back. That run keeps its confirmation, the wide scope and the late deadline, and `fence_release!` still checks it. Otherwise it would be held with no way out.

The setting is global, not per company. The new rule mostly removes holds or makes them clearable. It adds one: an unsealed run with time from a former worker who was left off (2.4). The shadow report lists those runs separately. Companies that never had Phone clock return early, as today (2.1).

**Rolling back after a real company is live is not safe by default.** `off` would hold every old unsealed run again. From that point, fix forward. Going back to `off` needs a list of affected runs first (the shadow report) and the lead's approval.

### 5.3 PRs

| PR | Content | Merge |
|---|---|---|
| 1 | Rule, `release_gate?` at every entry point in 2.1, `release_scope`, lock order, status states and fields, shared plan deadline, hold codes, setting, shadow report, `LastLegacyCloseVerifier`, `FirstNativeCloseVerifier` | From Jan 16, setting `off` |
| 2 | Migration, capability, confirm endpoint, test workspace policy, audit | After 1 |
| 3 | Print dialog, checks list, commit dialog, API codes, pay run banner, confirm dialog, help | After 2 |
| 4 | Relax #1480's guard, readiness and GA doc. Keep Phone clock off for AIRE companies until PR 5 (5.4) | After 2 and 3. Relaxed only when `on`; the AIRE block applies always |
| 5 | Converted history, versioned fingerprints, subject creation and locks in conversion, no undo for converted review batches, evidence version 4 | Before AIRE conversion and before AIRE's Phone clock turns on. PR 4 enforces this. |
| 6 | Cutoff enforcement with the 2.6 contract. It never lifts the AIRE block. | Separate W-F PR, before a real company uses lock mode |

Order in production: deploy 1–4 `off`; run `shadow` and review the report; rehearse on the local production mirror; turn `on`; walk through the demo; only then turn on a real company's clock. AIRE also needs PR 5 first.

For Cornerstone Tax on Feb 6–7, PRs 1–4 should be `on` by **Jan 29**, leaving a week for the rehearsal. PR 6 is needed only if Tax uses lock mode from day one. PRs 1 and 2 touch payment release and need a cross-family review.

### 5.4 How #1480's guard relaxes

`Timekeeping::GoLiveGuard.unsealed_runs` stays the single decision point. With the setting `on`, it returns only:

- committed runs the new rule would hold now and that are not confirmed;
- approved runs that could not commit under the new rule.

It **leaves out voided runs** (`voided?`, `correction_status = 'voided'`). #1480 counts them, as committed runs. A voided payroll pays nobody, so it should not stop a client from starting. The query must be null-safe, because a normal run's `correction_status` is null, and #1480's spec that counts a voided run changes with it. Such a run's release checks stay as in 2.4.

For a company with no native time this is empty, so Phone clock can turn on while old checks are still outstanding. `refuse_new_subject!` uses the same list. That means one held run would also block a new hire's first clock-in, so for a company whose clock is **already on**, `refuse_new_subject!` skips the held-runs check. The hold itself is enough protection there. It still enforces the AIRE block below, so a new subject can't be created for an AIRE company before PR 5, even if its clock is on.

The switch screen adds a warning, not a block, when a committed or approved run covers today or later: "Time clocked on dates already covered by a committed payroll will pause that payroll's checks until an admin reviews it. Start on the first day of a pay period to avoid this."

**PR 4 holds AIRE companies back until PR 5.** The relaxed list could be empty for AIRE, so Phone clock could turn on, subjects would be created, and the next AIRE-paid run would get a version 3 seal that can never survive conversion (2.5). PR 4 therefore adds a second blocker to `GoLiveGuard`, used by the module switch and by readiness:

- it applies to a real company that has any `TimeTrackingSource` with `source_type: "aire_services"`, active or deactivated, or any `ExternalWorkforceSnapshot`. Deactivating the source is part of the cutover, so checking only active ones would lift the block at the wrong moment;
- it applies with the setting `off` too, because the seal problem doesn't depend on the hold rule;
- it lifts when `PayrollSourceFreshness.excludes_converted_history?` returns true. Only PR 5 adds that method, and it returns true only when the exclusion in 2.5 is in the code. The evidence version can't be used: PR 6 (cutoff enforcement) also needs version 4 and may ship before PR 5 for Tax. Nobody has to remember to flip it;
- text: "Time tracking can't start for this company yet. Its earlier time records come from AIRE, and the update that keeps them apart from new clock time hasn't shipped."

Cornerstone Tax has neither, so it is not affected. History conversion uses the same two blockers and stays refused for real companies until PR 5 is deployed.

The blocker text drops "until the fix for earlier payroll ships" and links to the run to review. With the setting `off`, #1480's own list behaves exactly as merged. Only the AIRE blocker above is added.

## 6. Tests

**Rule** (`payroll_source_freshness_spec.rb`)
- Every row of 2.4, with the setting `off` and `on`.
- Approved run with a staff or client seal, and a former worker with time on its dates who is not on the run: status stays `fresh` and commit is allowed, `on` and `off`.
- Confirmed run, then setting `off`, with no subject in `subjects_scope`: the fence still checks it, and a later time change holds it.
- Setting `off`: the gate, scope, locks taken, status payload and plan deadline are identical to `main` for sealed, unsealed and unsubjected runs.
- **Only clock subject is a former worker left off the run:** print queue, checks list, pay run page, `check_release!` and the fence all report the same hold. Confirm as owed, record the plan, print. The worker's name appears on the confirm screen, in the changes and in the plan.
- Commit-sealed run with a left-off former worker's time: not held (the 2.2 boundary), and `verify_complete_manifest!` refuses the same time at apply.
- New hire's subject does not hold an old run. Subject with no shifts does not hold.
- Undone and withdrawn shifts do not hold. Open, denied, overnight and corrected-into-window shifts do.
- Shift on a leading workweek day holds.
- Trailing days (2.8): a shift after `end_date` alone does not hold an unsealed run. For a multi-rate worker with overtime by the period end, it does hold a commit-sealed and a confirmed run. For a single-rate worker it holds neither.
- Terminated worker, left off the run, with time on its dates: held, listed on the confirm screen, and still compared after confirmation. An explicitly excluded worker does not hold.
- Rule 2 with only `timekeeping_source = "native_time"` set.
- Bonus run: sealed, next shift does not hold. The same run does when one hour is in the totals, only in a `wage_rate_hours` bucket, or only in a certified time entry.
- Every state in 2.7, including client approval with no staff seal.
- Same person in two companies: time in one never affects the other.
- Converted shift does not hold. It holds again after a correction, decision, break, category switch or exception is added. Conversion runs that are `in_progress` or `failed` behave the same. A cleared daily record with an empty `contributing_shifts` is never read as converted.
- Version 4: a sealed legacy run stays fresh after its history is converted *and* its worksheet days are projected. The same with converted overtime in the last workweek and native shifts after the period end. The walkthrough in 2.5 item 4 step by step: seal in `legacy_only`, convert, roll back, activate again; the legacy run stays fresh and passes the last legacy close, and readiness reports nothing for it. A version 4 seal without the field fails closed. A commit seal inherits its approval seal's value. The close verifiers' new blockers fire on the wrong value. A version 1–3 seal compares equal after the deploy, and fails `LastLegacyCloseVerifier` after a conversion, as documented. A fingerprint with a missing or unknown version counts as time.

**Confirmation**
- Role matrix: org admin and super admin allowed; admin, manager, accountant, client manager, unassigned org admin refused. View As, "Sign in as" and a stale second factor refused.
- A run several periods old: owed, then plan, then print. Also with no later run created, and with every later run committed.
- Batch undo: a person without access to batches gets the same answer for a converted batch as for a missing one. A person with access gets `batch_not_reversible`, and the list shows no Undo.
- Go-live guard: a real company with an active AIRE source, only a deactivated one, or only a snapshot can't turn on Phone clock until `excludes_converted_history?` is true. Raising the evidence version alone, as PR 6 does, does not lift the block. The block holds with the setting `off` and with the clock already on.
- Deadline: every row of the 3.2 table, including a confirmed run whose next payroll is committed but not yet paid (row 2, not 3). Plans approved just before and just after midnight in Guam, and a later run committed the same day, give the same answer in the service and the verifier. A one-day period leaves at least 7 days. A sealed run whose original payday is today or later can't use the late deadline.
- `FirstNativeCloseVerifier`: passes a plan found after the payday, fails one made in time but dated late, fails a run that has only a confirmation, and gives the same result as `main` for every plan recorded under the old rule.
- All paid; all owed, then plan, then print; mixed workers; time changed after confirmation.
- Test workspace refused, demo allowed.
- Idempotent replay, reused key, missing and unknown workers, run with a commit seal, run paid from native time.
- RLS isolation, append-only trigger, cross-company foreign key, audit row content.

**Every release caller in 1.2** gets one exempt, one held and one confirmed case. The single and batch PDF, package generation and download, mark printed, record issued, reissue and direct deposit paths must agree with the print queue.

**Concurrency** (`payroll_source_freshness_concurrency_spec.rb`, real connections)

| Race | Expected |
|---|---|
| First shift vs. printing an exempt run | One waits on the Company lock. Either the print finishes first and the next one is held, or the print is held. |
| **First subject and first shift**, company with no subjects, vs. each release path, including the PDFs that skip `CheckWriteLock` | With Phone clock ever on: same, and the print must be shown waiting in the database, not just passing. With it never on: the print takes no locks and finishes as if it came first. |
| Company moved to another organization vs. the fence | The print fails with the organization-changed conflict, nothing released |
| `retry_children` vs. a manager's correction of the same shift | The correction commits first and the shift stays "edited", or it waits and then makes the new fingerprint mismatch. Never saved as unedited. |
| Conversion batch with several workers, some without a subject yet, vs. worksheet preview | One waits, no deadlock |
| Conversion batch vs. another writer creating the same worker's first subject | One subject, no unique index error |
| Conversion of batch items vs. undo of that converted batch | Undo is refused before it locks anything, no deadlock |
| Conversion batch or worksheet save vs. printing | The print waits, then decides on the committed rows |
| First clock subject vs. `commit!` | Commit either seals, or finishes before the subject exists |
| First shift vs. `approve!`, then `commit!` | Commit is refused or the shift is in the seal. Never committed with unseen time. |
| Confirm vs. a shift edit | Confirm records the edit or returns 409 |
| Confirm vs. confirm | One row, one 409 |
| Confirm vs. printing | Print is held or passes, no deadlock |
| Confirm vs. `commit!` of the run paying the owed time | No deadlock, one payer |
| Guard passes vs. a run committing at the same moment | Switch-on sees the run |

The existing lock-order spec, `check_write_lock_writers_spec.rb`, must still pass with the fence taking its locks first.

**Browser:** print dialog at 390 and 1280 px for both roles and all three codes; confirm then print; keyboard and screen reader labels.

## 7. Risks

| Risk | Guard |
|---|---|
| A run prints while its worker is owed time | **Unsealed run:** any native time on its dates holds it. For a regular run that covers every worker in the company, including former ones, unless explicitly excluded. **Commit-sealed run:** only changes to time in its own scope hold it. A left-off former worker is caught at the apply step for runs paid from native time, and not at all for typed or imported hours (2.2). |
| "Already paid" chosen carelessly | Second factor, per-worker choice beside paid hours, reason, audit, permanent record |
| "Still owed" time is paid twice or forgotten | Existing single-payer index, delivery tracking and overdue state |
| New predicate misses a kind of native time | It uses the same shift query as the evidence. A spec asserts that any non-workweek evidence row from counted, unconverted time also trips it. |
| "Still owed" on an old run can't be planned | The late deadline always exists and leaves time to act (3.2) |
| An AIRE-paid run is sealed before evidence version 4 and can never pass the last legacy close | Phone clock can't turn on for an AIRE company until PR 5's exclusion is deployed (5.4) |
| The late deadline lets staff postpone ordinary corrections | It opens only once the original payday has passed, and the close verifier checks that separately (3.6) |
| A new Company lock on the single check PDF and the first package download check | Only for companies that have ever had Phone clock on. Held for the check, not for rendering or storage. |
| Printing waits behind a conversion batch or worksheet save | Convert outside check-printing hours. Measure the waits on the mirror before `on` (2.1). |
| Extra queries on each print | A company that never had Phone clock pays two small lookups and nothing else. Others run the time query only for unsealed runs, once per fence. Confirm with `EXPLAIN` on the mirror. |
| Shadow report finds a surprise | Do not turn `on` until each difference is explained |
| Old package PDFs | A saved package is rechecked at download, so it follows the new rule too |

### Frozen until the AIRE cutover is done (no merges before Jan 16)

- `payroll_source_freshness.rb`, `payroll_source_seal.rb` and its migrations
- `pay_period_lifecycle_service.rb`, `payroll_review/revision_service.rb`, `issue_corrective_paycheck_service.rb`
- `payroll_item.rb`, `check_event.rb`, `direct_deposit_payment_confirmation.rb`
- `checks_controller.rb`, `check_print_runs_controller.rb`, the `check_print_*` services and job, `check_delivery_batch.rb`, `check_write_lock.rb`
- `native_pay_apply.rb`, `native_hours_worksheet_preview.rb`, `timekeeping/cutover/*`, AIRE calendar, import and history conversion
- `timekeeping/shift_review.rb` (batch undo)
- `UnifiedCheckPrintDialog.tsx`, `PayRunSourceFreshness.tsx`, `PayrollCommitDialog.tsx`

The merge freeze of Dec 26–Jan 1 applies on top. Allowed now: this doc, #1480, and W-E's demo seed fix. If the cutover slips, this freeze slips with it.

## 8. Open questions

| Question | Default if nobody objects |
|---|---|
| When does AIRE's native clock start? | The first period after W-F is `on` with PR 5, about Feb 1 |
| Should a plain `admin` be able to confirm? | No. Organization Admin and above. |
| Should a commit-sealed run paid from typed or imported hours also check for left-off former workers? | No. Document the boundary (2.2). If wanted, build it as its own check at approval, where it can still be fixed, not in the seal. |
| Is there a production run paid from native time without a seal? | Expected zero. The shadow report checks before `on`. |

Not verified while writing this: production data, which this doc takes from the Dec 20 read-only checks in the timekeeping plan.
