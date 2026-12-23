# W-F PR 6: cutoff enforcement ("lock" mode)

Status: **Parked (Dec 21 2026).** Documentation only; no app code changes. Not on the path for AIRE or Cornerstone Tax.

## Parked

The payroll lead parked PR 6 after two cross-family reviews. Both returned NEEDS_CHANGES: revision 1 at `926012f06`, revision 2 at `ea29320`. The decisive finding: the corrective paycheck that revision 2 relies on doesn't exist for the first client's typical worker (finding R2-P0-1 below).

**What happens meanwhile.** Lock mode stays unenforced: `lock` behaves like `remind`, and `lock_enforced` stays `false`. Unapproved time keeps blocking a payroll's apply step until an admin approves, denies or edits it. That is safe: nothing is paid twice or lost. It only waits.

**When to revisit.** After AIRE is live, with real data on how often time is still unapproved at the cutoff, and after corrective paychecks support multi-rate workers and workers with no original item. That gap is tracked separately (see #1500's follow-ups).

Revisions 1 and 2 below are kept as the record of what was tried. Neither is approved.

## Requirements for any future design

Each finding from both reviews is a requirement the next design must meet, with the code reference that shows it.

**From revision 1** (automated carry into the next payroll):

- **R1-P0-1** Owed state can't be "the paying run committed". A void followed by a correction run copies the paid items, so treating the time as owed again pays twice. A committed run that excluded the worker, kept typed hours, or reversed the paycheck pays $0. Proof of payment must be a non-reversed item with positive pay, or an explicit settlement.
- **R1-P0-2** No overtime may be computed in a later run while the source run is still open (`already_paid` would be 0).
- **R1-P0-3** Carried hours need a way to be priced at a past rate or pay basis. `NativePayApply` refuses a rate that doesn't match the period end (`rate_mismatch`), and `NativeExactPay` refuses duplicate rate buckets.
- **R1-P0-4** A terminated worker or a refused carry must not block the paying run for everyone (`NativePayApply#apply_locked!` aborts on any blocker).
- **R1-P0-5** Overtime math must:
  - use all paid hours: legacy, correction-run and typed hours, not only `NativeTimePayApplication` lines;
  - respect contractors, exempt profiles and the company's thresholds;
  - work from exact seconds;
  - price multi-rate weeks under 29 CFR 778.115;
  - group by workweek, not by source run.
- **R1-P1-1** The source run's seal must also leave out `DailyTimeRecord`s built only from held-out shifts, including in `trailing_material_employee_ids`. The paying run's seal must include carried days and their workweek row.
- **R1-P1-2** v4/v5 compatibility:
  - split `as_of` on each version;
  - store `version_4_source_digest` on v5 seals;
  - stop reading the `EVIDENCE_VERSION` constant in `NativePayApply`;
  - keep stored scopes verifying after the setting goes back to off.
- **R1-P1-3** The preview must:
  - stop marking the whole workweek `incomplete_workweek_context` for held-out days;
  - keep workers who have only carried days.
- **R1-P1-4** Never match the payer by pay schedule ID; schedules are effective-dated.
- **R1-P1-5** No phase may write permanent rows or drop holds before the phase that pays them ships.
- **R1-P1-6** Specify these cases:
  - two open runs;
  - a carried day still unapproved at the next cutoff;
  - the source run deleted while a draft, or voided.
- **Also from revision 1:**
  - refuse daily-overtime companies up front (D5);
  - make the lock order explicit (P2-1);
  - handle overnight shifts (P2-2);
  - apply the year-end rule (P2-3);
  - keep the setting off until the screens ship (P2-4).

**From revision 2** (explicit hold-out, owed tracker, corrective paycheck):

- **R2-P0-1** `IssueCorrectivePaycheckService` refuses the workers this design needed:
  - multi-rate workers (`wage_rate_hours` on non-certified items, and `verified_single_rate_row`, at `issue_corrective_paycheck_service.rb:341-346, 526-562`);
  - workers with no original item (`OriginalNotFoundError`, line 321).
  It also takes flat period totals, so it doesn't compute workweek overtime. Any design that pays through it must first extend it, or route those workers elsewhere with server-computed workweek pricing.
- **R2-P0-2** Approving a held-out shift before apply must not pay it on the source run while it's still owed. Exclude held-out **shift IDs** from projected days too, not only held days. A worker whose days are all held out must not trip `outside_review_scope`. A new shift on a held-out worker-day must refuse apply.
- **R2-P0-3** A voided and corrected source run must keep a payment path. Corrective paychecks can't target a voided run or a correction run (`PayPeriod#can_issue_corrective_paycheck?`), and the tracker can't change path.
- **R2-P0-4** `delivered?` clears at $0. Delivery for owed time must prove positive pay to that worker. The tracker must accept:
  - a correction run of a voided payer, which `resolve_target!` refuses today, so the copied pay counts;
  - a final run for a terminated worker.
- **R2-P0-5** An append-only owed row needs a re-route or settlement record. Without one, a missed Dec 31 corrective deadline (corrective paychecks can't cross tax years) or a later-denied shift leaves it overdue forever. Corrective deadlines must be capped at Dec 31 of the run's pay year.
- **R2-P1-1** `PayrollSourceFreshness` internals must handle owed rows with no seal: `lineage?`, `link_delivery!`, `corrective_consumed?`, `awaiting_delivery`, `eligible_watermark_floor`, `present_changes` and `employee_names`.
- **R2-P1-2** Sort every disposition reader into one of three groups, with behavioral specs for each:
  - seal-chain readers use time changes only;
  - the whole-table integrity snapshot (`RecoveryVerifier`) reads everything;
  - owed-obligation trackers (`HandoffInventory`, `BoundaryActivationPreflight`, `LegacyContinuityGuard`, `ReadinessEvaluator`, and an overdue check in `FirstNativeCloseVerifier`) handle both kinds.
- **R2-P1-3** A manual earning line on the next payroll skips workweek overtime, the weighted regular rate and `qualified_overtime_compensation` on the W-2GU. Same-year non-exempt workers should go through a corrective paycheck. Any manual path needs a server-computed workweek breakdown.
- **R2-P1-4** Database integrity:
  - a unique (run, worker, date) for held-out days;
  - a unique (company, idempotency key) for hold-outs;
  - composite tenant foreign keys, including a direct (run, company) key on dispositions;
  - the single-payer index made partial;
  - one owed row per worker per run, or a corrective paycheck that can settle several.
- **R2-P1-5** Version 5 must be per run: a default of 4, and 5 only with hold-outs. Build v4 and v5 variants for each converted-history flag. Filter `native_time_in_window?` and `trailing_material_employee_ids` by held-out shift IDs, not by worker-date.
- **R2-P1-6** A backend-only phase is safe only with the setting off. Keep it off everywhere until the screens and the corrective-paycheck gap are done.
- **Also from revision 2:**
  - put the delete-draft check in `PayPeriod#deletion_blocker` (P2-1);
  - make the Dec 31 limit unmissable on screen (P2-2);
  - an overnight shift crossing the run's end holds only that date's slice; the hours after midnight belong to the next run (P2-3);
  - the lock order must include `TimekeepingPolicySetting` and employees, as `NativePayApply` takes them (P3-1).

## A simpler shape to start from

Gemini's revision 2 review suggests this, and the next design should start from it.

- **Drafts stay editable.** A hold-out stays an editable draft while the run is `draft` or `calculated`: it can be changed, removed, or cleared by approving the time.
- **Owed rows only at commit.** The append-only owed rows are written, and the held-out days locked, only at commit, inside the commit transaction.
- **What that removes:**
  - the "approved between hold-out and apply" double pay (R2-P0-2);
  - the draft-delete refusal and debt left behind by abandoned drafts;
  - regret over "no undo" while the run is still open;
  - owed rows with no seal while the run is a draft (R2-P1-1).
- **The cost.** It touches commit in `pay_period_lifecycle_service.rb`. That was off limits for the W-F PRs during the freeze, but it is acceptable after the AIRE freeze lifts.

---

The sections below are revision 2 as reviewed at `ea29320`, kept unchanged for the record.
Base: W-F PR 5 (#1500) at `e515fbe77`. Parent design: `TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` (the "W-F doc"), section 2.6 and the PR 6 row of 5.3.

## Revision 2

Revision 1 (`926012f06`) proposed carrying unapproved time into the next regular payroll and computing its overtime there. A cross-family review returned NEEDS_CHANGES. It found five P0 gaps in that carry-pay design:

- a void followed by a correction run paid the carried time twice;
- a committed run that never paid the worker cleared the debt with $0 paid;
- overtime was underpaid when the next run applied before the source run committed;
- there was no way to price carried hours at a past rate;
- one refused worker blocked the next run for everyone.

The payroll lead chose the reviewer's simpler alternative. This revision drops automated carry-pay:

- An admin explicitly holds unapproved days out of a run after its cutoff.
- The held-out days go into the existing late-correction tracker as owed.
- They are paid through the existing corrective paycheck, or by a deliberate manual entry.
- No overtime is calculated across runs.

D2 (worker-day, not shift) stands, and the W-F doc's §2.6 is updated to match. Section 9 maps each review finding to where it is handled.

## 1. What exists today

- **The mode.** `Timekeeping::CutoffMode` stores `off`, `remind` or `lock` per company. `lock` behaves like `remind` (`LOCK_ENFORCED = false`).
- **The cutoff time.** `Timekeeping::Cutoff.resolve(pay_period)` returns the period's cutoff: the pay schedule's policy time, or an operator override from `CutoffControl`.
- **Unapproved time blocks the run.**
  - `NativeDayProjection` holds a worker's whole day when any shift that day is not approved (`held_days`).
  - `NativeHoursWorksheetPreview` then marks that worker's whole workweek `incomplete_workweek_context` (`native_hours_worksheet_preview.rb:326`).
  - `NativePayApply#verify_complete_manifest!` refuses the apply with `unreviewed_time` (`native_pay_apply.rb:415`).
- **The late-correction tracker.**
  - `PayrollLateCorrectionDisposition` and `PayrollLateCorrectionDelivery` hold owed time with one paying payroll at a time. `resolve_target!` checks the next regular payroll or a corrective paycheck issued for this run.
  - Each entry has a deadline (`PayrollLatePlanDeadline`) and an overdue flag (status payload, handoff readiness).
  - A voided payer means owed again (`delivered?`).
  - Today the only entry path is `record_disposition!`, which needs a seal and uncovered evidence changes.
- **Corrective paychecks.** `IssueCorrectivePaycheckService` recomputes one worker's item on the original run with corrected inputs, including `wage_rate_hours`, at that run's rates, overtime and tax year. It pays the difference as a supplemental run (`corrects_pay_period_id`). Two limits: it refuses contractors, and it refuses a pay date in a different calendar year from the original run (`validate_same_tax_year!`).

## 2. Settings and when the action is available

A new environment setting `TIMEKEEPING_CUTOFF_ENFORCEMENT` (`off` by default; any unknown value reads as `off`). The hold-out action (section 3) is offered and accepted only when all of these hold:

1. `TIMEKEEPING_CUTOFF_ENFORCEMENT=on` and `PAYROLL_SOURCE_HOLD_RULE=on`. The second is required because the owed entries use the W-F deadline rules (`rule_on`), and because a held-out run must clear the W-F hold the same way a confirmed run does.
2. The company's cutoff mode is `lock`.
3. The run is a regular run, not a correction run, in `draft` or `calculated`. An approved run must be unapproved first. Final, supplemental, correction and off-cycle runs can't hold out days.
4. The run's cutoff (`Cutoff.resolve`) has passed.
5. No workweek touching the run's dates, leading days included, has a `daily_overtime_threshold_hours`. A daily-overtime company is refused up front, here, never at a later step (review D5). Daily overtime is out of scope until designed.

`CutoffMode.payload` reports `lock_enforced: true` only when items 1 and 2 hold.

**With the setting `off`, behavior is byte-identical to PR 5** for every run that has no hold-out rows. Every run has none until someone uses the action, so the whole app is unchanged. Section 6 covers runs that got hold-out rows while the setting was `on`.

## 3. The hold-out action

**Who.** An Organization Admin or Payroll Admin: the `approve_late_time_correction` policy, the same one that approves a late-correction plan. Refused under "Sign in as" and View As.

**What the admin sees.** The blocked apply message already names the workers and days with unapproved time. When section 2 allows it, the Payroll time screen adds "Hold out these days and pay them later". It lists the **live** held days from the current preview (`held_days`), per worker and date, with the shifts and clocked hours. There is no reconstruction of what was approved at the cutoff (review D1). The admin:

- picks which listed worker-days to hold out (all by default);
- chooses, per worker, how the owed time will be paid: the next regular payroll or a corrective paycheck. The options are filtered as in section 5;
- picks the deadline, defaulting to and capped at `PayrollLatePlanDeadline#latest` for this run;
- enters a reason (10 to 1,000 characters).

**What it records,** in one transaction:

- one append-only `PayrollSourceHoldOut` row: the run, actor, reason, idempotency key and request fingerprint, the resolved cutoff time, and the preview manifest digest the admin saw;
- one append-only `PayrollSourceHeldOutDay` row per worker-day: worker, work date, the sorted IDs of every shift on that worker-day, and clocked seconds for display;
- one owed entry per worker in the late-correction tracker (section 4);
- an audit log row: IDs, dates, counts and paths only, no hours or pay.

**The unit is the worker-day** (D2, kept). Every shift that pays time on that worker's date is held out, the approved ones included. That keeps daily rules (lunch, long breaks, split shifts, meal waivers), `PayrollTimeAllocation` and `verify_not_on_another_run!` whole.

**Overnight shifts.** A shift that starts on the run's last day and ends on the next run's first day belongs to the held-out worker-day of its start date (the projection's work date). For the next run, it is a leading-day shift outside its period. Its later approval changes the next run's evidence only where that run's evidence already covers it today (the W-F doc 2.6, first bullet). Nothing new is added there.

**Lock order and replay.** The same order as `record_disposition!`:

1. `ModuleSwitch.with_open_locks(company, PAYROLL_LIFECYCLE_LOCK_KEYS)` (Organization, Company, switches);
2. `pay_period.lock!`;
3. the acting User (`FOR SHARE`);
4. the run's clock subjects (`FOR SHARE`, id order).

Under those locks the action recomputes the preview (`persist: false`). It refuses with `stale_manifest` if the digest differs from the one the admin saw, or if any chosen worker-day is no longer held. `NativePayApply#apply_with_locks!` also takes `pay_period.lock!` before its preview, so a hold-out and an apply serialize. A worksheet projection (`persist: true`) doesn't lock the pay period. If it races a hold-out, the apply's existing `stale_manifest` check catches it. A replayed idempotency key with the same fingerprint returns the first result. A different fingerprint gets `idempotency_key_reused`.

**No undo.** A hold-out is permanent, like a confirmation. To pay held-out time on the run after all, void and correct through the normal paths (section 6).

**Deleting a draft run** that has hold-out rows is refused with a clear message. The foreign keys are `ON DELETE RESTRICT`, and `PayPeriodsController#destroy` checks first, so the admin sees a message, not a 500. `pay_period_lifecycle_service.rb` is not involved.

## 4. Owed entries in the late-correction tracker

**Data.** `PayrollLateCorrectionDisposition` gains a second origin. Today's rows are `time_change`. New rows are `held_out`. The migration adds:

- `origin`, not null, default `time_change`, with a check;
- `payroll_source_hold_out_id`, nullable, a foreign key with tenant match;
- `employee_id`, nullable, a foreign key;
- relaxed nullability for `payroll_source_seal_id`, `base_source_digest` and `observed_source_digest`, with the rules moved into a check: a `time_change` row needs all three as today, and a `held_out` row needs the hold-out, the employee, and no seal or digests;
- a unique index on (`payroll_source_hold_out_id`, `employee_id`) for `held_out` rows.

`changes_summary` lists the worker's held-out dates and hours. `PayrollLateCorrectionDelivery` is unchanged.

**What it reuses unchanged:**

- `delivered?`: committed, not voided, not parallel. A voided payer means owed again, with no automatic reassignment, so a void followed by a correction run never pays twice by itself (review P0-1). Staff link the correction run, or another payer, through `link_delivery!`, which refuses a target that already pays another plan.
- `overdue?` and the deadline.
- `resolve_target!` and `link_delivery!`.
- `corrective_consumed?`: one corrective paycheck pays one plan.
- the status payload's plan list with overdue flags;
- the handoff readiness check for undelivered and overdue plans.

**What every existing reader must change.** A `held_out` row is not part of a seal chain. These places read dispositions as seal-chain links and must use a new `time_changes` scope:

- in `payroll_source_freshness.rb`: `dispositions`, `chain_end`, `lineage?`, `uncovered_changes`, and the plan list;
- `FirstNativeCloseVerifier`, `LastLegacyCloseVerifier` and `RecoveryVerifier`;
- `HandoffInventory`, `BoundaryActivationPreflight`, `LegacyContinuityGuard` and `ActivationEvidencePacket`;
- `ReadinessEvaluator`;
- the `PayrollSourceSeal` association.

Where owed time is listed (status payload, readiness), `held_out` rows show alongside, marked as held out. A spec checks that every reference to the model outside the model goes through `time_changes` or names `held_out` explicitly, so a reader missed later fails CI.

**Alternative considered.** A separate table would leave today's readers untouched, but it would copy the delivery, deadline, overdue and single-payer rules. The lead asked for the existing tracker. The reader list above is the cost.

## 5. How held-out time is paid

There is no automatic payment and no cross-run overtime math. The owed entry's path decides:

- **Corrective paycheck** (`corrective_paycheck`): `IssueCorrectivePaycheckService` against the held-out run. The operator adds the worker's held-out hours to that run's item. The recompute uses the run's own workweeks, rates, overtime and multi-rate buckets. That covers pay-rate and pay-basis changes since, terminated workers, and workweeks that span two runs (review P0-3, P0-4, P0-5). Not offered for a contractor (the service refuses them), or when the corrective pay date would fall in a later calendar year than the run's pay date (`validate_same_tax_year!`).
- **Next regular payroll** (`next_regular_payroll`): a deliberate manual entry on that payroll. It's a custom earning line, which `NativePayApply` doesn't overwrite, and its pay is priced by the operator. It's the path for contractors and for time paid in the next calendar year. The owed entry is delivered when that payroll commits.

Because the debt is per worker, one worker who needs a corrective paycheck never blocks anyone else's payroll (review D3, D4, P0-4).

**Year end.**

- **The rule.** Wages belong to the year of the pay date. December time paid in January is January pay: it goes on the new year's W-2GU, at the new year's tax tables. `YearEnd::W2PayrollItems` already groups by `pay_periods.pay_date`.
- **Which path.** The corrective path can't cross years, so held-out days from a run paid in December go to:
  - a corrective paycheck dated by Dec 31; or
  - the next regular payroll in January.
- **What people see.** The owed entry and the hold-out screen say which applies. The paystub line for either path shows the worked dates ("Time worked Dec 28–30"): for the corrective paycheck, through its reason and notes; for the manual line, through the earning's description.

## 6. Seals and evidence

**When a run uses version 5.** A run with any hold-out rows, or a correction run whose source run has them, uses evidence version 5. Every other run stays at version 4, whatever the setting. So:

- runs without hold-outs are byte-identical;
- a hold-out happens only before approval (section 2, item 3), so a run can't be approved at version 4 and committed at version 5;
- a v5 seal verifies from its stored hold-out scope even after the setting goes back to `off`, because version 5 is chosen by the rows, not the setting.

**What version 5 leaves out of the held-out run's digest:**

- the held-out shifts' rows (shift, breaks, corrections, reviews, work choices, category switches, exceptions);
- every `DailyTimeRecord` whose contributing shifts are all held out, also left out of `trailing_material_employee_ids` (review P1-1). This mirrors PR 5's converted-history skip. A record with any other contributing shift stays in, so a new manual shift added later on that date still holds the run;
- a `held_out` section of the digest input listing the hold-out IDs and worker-days, so a hold-out added after a seal is a change (it can't be, but the digest says so).

The hold rule's `native_time_in_window?` ignores held-out worker-days, and confirmation lists don't show them, because they are already owed.

**Compatibility traps** (review P1-2):

- `Evidence#as_of` splits explicitly on 4 and 5. It no longer tests `>= 4`.
- v5 seals also store `version_4_source_digest`, so `source_digest_as_of` never falls back to `native_time_v1`.
- `NativePayApply` takes the version from the evidence it computed, not the `EVIDENCE_VERSION` constant.
- The close verifiers accept version 5. A v5 seal still carries the PR 5 exclusion flag, and `excludes_converted_history?` is unchanged, so the AIRE go-live block can't lift through this version (W-F doc 5.4).

**The preview and apply on the held-out run** (review P1-3):

- `NativeDayProjection`'s held days drop held-out worker-days.
- `NativeHoursWorksheetPreview` leaves them out of `held_dates_by_ww`, so the workweek isn't `incomplete_workweek_context`. Its overtime is allocated over the days the run pays.
- `verify_complete_manifest!` doesn't count them.
- The run pays its remaining days. The corrective recompute later puts the whole workweek right.

**Later runs.** A held-out worker-day on a leading workweek day of the next run is context for that run's overtime, as it is today:

- while unapproved, the next run's workweek is `incomplete_workweek_context`, as today. Approve the time, then run payroll;
- once approved, the worker-day counts toward the workweek's threshold. That is correct: the hours exist, and the corrective paycheck on the held-out run pays them at regular or overtime according to that run's own share of the week;
- a later approval after the next run is sealed holds that run through the existing rules.

Nothing is "carried", so there are no payer assignments. Runs where only carried days would appear, and payer schedule matching, don't arise (review P1-3, P1-4, P1-6).

**Correction run of a held-out run.** If the held-out run is voided and corrected, the correction run (`source_pay_period_id`) inherits the hold-out scope for its evidence. The owed entries stay on the original run. A corrective paycheck for them may target the original run or its live correction run. `resolve_target!` accepts both for `held_out` rows only.

## 7. Screens (PR 6b)

- **Payroll time:** the hold-out dialog (section 3) and, after it, "N worker-days held out at the cutoff: owed, pay by <date>".
- **Pay run source panel (`PayRunSourceFreshness`):** owed held-out entries with path, deadline, overdue and the paying payroll. The link-payroll action is reused.
- **Time lock settings:** the hint reads from `lock_enforced`.
- **Help copy:** what holding out does, and the year-end rule.

Don't turn the setting `on` for a real company before 6b is deployed. Held-out time must be visible to the people who owe it (review P2-4).

## 8. PR split

No migration is written until this doc is approved. The stamp will be 20261221210000 or later, after checking `main` and the open PRs.

| PR | Content | Safe alone? |
|---|---|---|
| 6a | Setting; migration (hold-out tables with RLS, append-only triggers, tenant keys, `DatabaseIntegrity`; disposition `origin` columns and checks; `lock_timeout`); hold-out service and endpoint; projection, preview and apply honoring hold-outs; evidence version 5 and the compatibility fixes; `time_changes` scope in every reader; hold rule skip; delete-draft refusal; `lock_enforced` | Yes. With the setting `off` nothing changes. With it `on`, a hold-out records owed entries the existing tracker already lists and enforces |
| 6b | Screens in section 7, and the paystub worked-dates line | |
| 6c (optional) | Pre-fill a corrective paycheck from an owed entry: worker, the run, and the held-out hours as a starting point | Only if staff ask for it after the rehearsal |

All are titled "DO NOT MERGE before the AIRE freeze lifts", and none touches `pay_period_lifecycle_service.rb`. 6a touches frozen files (`payroll_source_freshness.rb`, `native_pay_apply.rb`, `native_hours_worksheet_preview.rb`, `native_day_projection.rb`, and the dispositions table), which is expected for W-F. It needs a cross-family code review.

## 9. Review findings and where they're handled

| Finding | Where |
|---|---|
| D1 decided_at time travel | Live held days, section 3 |
| D3 / D4 / P0-4 deadlocks, no settlement path | Per-worker owed entries, corrective or manual path, section 5 |
| D5 refuse at Run A | Section 2, item 5 |
| P0-1 void, correction run, $0 delivery, partial unique index | No automatic assignment. Existing `delivered?` with manual linking; `corrective_consumed?`. Section 4 |
| P0-2 already_paid while Run A open | No cross-run math. Section 5 |
| P0-3 past rates, pay-basis changes | Corrective recompute on the source run. Section 5 |
| P0-5 overtime math | Same. Contractors take the manual path |
| P1-1 DailyTimeRecord and trailing material | Section 6 |
| P1-2 v4/v5 traps, rollback | Section 6 |
| P1-3 preview workweek block, carried-only workers | Section 6 |
| P1-4 pay schedule matching | Doesn't arise (no payer matching) |
| P1-5 6a safe alone | Section 8 |
| P1-6 two open runs, cascades, Run A void/delete | No assignment. Correction run inherits, draft delete refused. Sections 3 and 6 |
| P2-1 lock order | Section 3 |
| P2-2 overnight shifts | Section 3 |
| P2-3 year end | Section 5 |
| P2-4 rollout | Section 7 |
| P3-1 §2.6 wording | W-F doc §2.6 updated |
| P3-2 hold rule setting | Section 2, item 1 |

## 10. Tests (outline)

- **Setting `off`:** apply, preview, freshness, seal, status and verifier outputs identical to PR 5 for `off`, `remind` and `lock` companies.
- **Availability:** each condition in section 2, including daily overtime in a leading workweek and an approved run.
- **Hold-out:**
  - role matrix, View As and Sign in as refused;
  - stale manifest;
  - a worker-day no longer held;
  - replay and a reused key;
  - concurrent hold-out and apply.
- **Seal:**
  - a v5 seal leaves out held-out shifts and all-held-out records;
  - later approval doesn't hold the run;
  - a new manual shift on that date does;
  - a v4 seal still verifies;
  - on, then off: the v5 seal still verifies;
  - `source_digest_as_of` on v5;
  - `excludes_converted_history?` unchanged.
- **Preview and apply on the held-out run:** no `incomplete_workweek_context` from held-out days, and overtime over the remaining days.
- **Owed entries:**
  - one per worker;
  - deadline cap;
  - overdue;
  - delivered by a committed payer;
  - voided payer means owed again;
  - correction run linked by hand, never paid twice;
  - a corrective paycheck consumed by one plan only;
  - contractor and cross-year paths refused for corrective.
- **Readers:** the `time_changes` coverage spec. The verifiers and readiness ignore or list `held_out` rows as designed.
- **Spanning workweek:** a held-out day approved before the next run is projected counts as that run's leading-day context.
- **Overnight shift** across the boundary.
- **Year end:** December run with a January corrective refused; January manual line lands in the new year's W-2GU totals.
- **Draft delete refused,** and the correction run inherits the hold-out scope.
