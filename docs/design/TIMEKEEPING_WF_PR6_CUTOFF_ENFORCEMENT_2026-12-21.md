# W-F PR 6: cutoff enforcement ("lock" mode)

Status: design addendum for review, Dec 21, 2026. Documentation only; no app code changes.
Base: W-F PR 5 (#1500) at `e515fbe77`. Parent design: `TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` (the "W-F doc"), section 2.6 and the PR 6 row of 5.3.

## Why this addendum comes first

The W-F doc sets six rules that cutoff enforcement must keep (2.6). It does not say how a carried shift is paid, and that is payroll math: which run pays it, how its overtime is worked out after the rest of its workweek has been paid, and what the worksheet shows. Building that without a reviewed design risks paying a worker wrong. The W-F doc itself went through four cross-family reviews before any code. This addendum proposes answers, lists the decisions that need an owner, and splits the work into PRs.

## 1. What exists today

- **The mode.** `Timekeeping::CutoffMode` stores `off`, `remind` or `lock` per company (`TimekeepingPolicySetting.time_cutoff_mode`). In practice `lock` behaves like `remind`: `LOCK_ENFORCED = false`, and the settings screen says the lock isn't enforced yet (`web/src/components/timekeeping/TimeLockSettings.tsx`).
- **The cutoff time.** `Timekeeping::Cutoff.resolve(pay_period)` returns the period's cutoff: the pay schedule's policy time, or an operator override from `CutoffControl` (lock now, move, reset). Nothing writes anything when a cutoff passes.
- **Unapproved time.** `NativeDayProjection` holds a worker's *whole day* when any shift that day is not approved (`held_days`, keyed by work date). `NativePayApply#verify_complete_manifest!` then refuses the apply with `unreviewed_time` for any held day of a worker paid on the run. In short, one unapproved shift stops the whole run.
- **Evidence.** A run's evidence covers every shift in its window, approved or not, and a shift belongs to the run whose dates it falls on (W-F doc 2.6, first two bullets).

## 2. Proposal

### 2.1 Setting

A new environment setting `TIMEKEEPING_CUTOFF_ENFORCEMENT` (`off` by default; any unknown value reads as `off`). Enforcement applies only when the setting is `on` **and** the company's mode is `lock`. With the setting `off`, every code path is today's, byte for byte: `lock` still behaves like `remind`, `lock_enforced` stays `false`, no carry rows are written or read, and evidence keeps PR 5's version 4. A spec runs the apply, preview, freshness and seal suites with the setting `off` and compares the outputs with PR 5's.

`CutoffMode.payload` reports `lock_enforced: true` only when enforcement applies to that company.

### 2.2 When a shift is held out (rule 1)

A shift is held out of run A when all of these are true:

- enforcement applies to A's company, and A is a regular run;
- A's cutoff (`Cutoff.resolve`) has passed;
- the shift pays time on A's dates, by the same test the evidence uses (`shifts_touching_dates`, `with_work_only`);
- **as of the cutoff time**, the shift had no current approved decision: pending, still open, or returned for correction. A shift denied by the cutoff is settled as unpaid and is not carried.

**Decision D1: "as of the cutoff", or "at apply".** Recommended: as of the cutoff. That makes the held-out set deterministic: it does not change with when someone presses Apply, and an approval five minutes after the lock goes to the next payroll, as the Dec 20 decision says. The alternative ("whatever is still unapproved when the run is applied") is simpler to build, but the run's content would then depend on timing. Review decisions carry `decided_at`, so the as-of reading is possible without new data.

**Decision D2: shift or day.** Today a day is held as a whole. The contract says shift. Recommended: carry the **day** for each worker: every shift on that worker's held day, the approved ones included. That keeps `NativeDayProjection`'s day model and its daily-rule traces (lunch, long break, split shift) unchanged, and avoids rounding a day across two runs. The cost: an approved shift on a day that also has an unapproved one is paid a period later. Carrying single shifts would mean splitting daily rules across runs. That doesn't fit this PR.

**Where carry rows are written.** No background job. The first payroll write on run A after its cutoff writes them, inside its own transaction, with the existing locks: the worksheet projection (`persist: true`) or the apply. Both take the subject locks already, so two writers can't disagree. A row is append-only: source run, worker, work date, the shift IDs, and the reason (`unapproved_at_cutoff`, `open_at_cutoff`, `returned_at_cutoff`).

### 2.3 The source run's seal (rule 2)

The seal lists the carried days as `held_out` (worker, date, shift IDs), and the digest leaves their shifts out. Approving or correcting one of those shifts later changes nothing in A's digest, so A is not held.

That changes the digest's input, so it needs **evidence version 5**. A version 4 seal keeps verifying at version 4 through `as_of`, the same way PR 5 kept version 3. Version 5 always includes the PR 5 exclusion flag, so `excludes_converted_history?` and the AIRE go-live block are unaffected (W-F doc 5.4: the evidence version must never lift that block).

The hold rule (`native_time_in_window?`) skips carried days for A, because A no longer owes them.

### 2.4 The paying run (rules 3 and 4)

**Payer.** A carried day goes to the next open regular run of the same company and pay schedule whose period starts after A's ends. It's assigned when that run's worksheet is first projected after A's carry rows exist. One assignment is open at a time, enforced by a partial unique index on (carried day, open assignment).

**Owed state, derived, not written.** A carried day is owed until its paying run commits. If the paying run is voided (`correction_status = 'voided'`), the day is owed again and the next projection assigns it to a new payer. This is read from the run's status, so `pay_period_lifecycle_service.rb` needs no change.

**Evidence.** The paying run's evidence adds its carried shifts by ID, whatever their dates, as a separate `carried` section of the version 5 digest.

**Decision D3: off-cycle.** The Dec 20 decision allows an off-cycle run "when it can't wait". Recommended for PR 6: next regular run only. An off-cycle payer needs a reassignment action with its own permission and audit. That's a follow-up PR, using the same assignment table.

### 2.5 Overtime for carried time (rule 5)

The carried hours belong to the workweek they were worked in (W). Run A has already paid W's other hours. Run B pays the carried hours as a **separate line per carried workweek** on the worksheet, not mixed into B's own days:

- `already_paid` = W's hours paid by committed runs (from their `NativeTimePayApplication` lines and native daily records);
- `regular` = min(carried, max(0, 40 - already_paid));
- `overtime` = carried - regular.

Single-rate worker: regular hours at the rate on the worked date, and overtime at 1.5 times that rate.

**Decision D4: multi-rate workers.** For a worker paid at more than one rate in W, the regular rate depends on the whole week. Adding carried hours changes the overtime premium on hours A already paid. That is a retroactive adjustment to A's pay. Recommended for PR 6: if a carried workweek has overtime and the worker had more than one rate in it, the apply refuses with a specific code (`carried_multi_rate_overtime`) and directs staff to a corrective paycheck through the existing late-correction plan. Carried weeks with no overtime, or a single rate, are paid normally. The shadow numbers from the rehearsal show how often this happens before anyone builds the retro path.

**Decision D5: daily overtime.** Guam's rule is weekly. If any company policy has daily overtime, the same refusal applies until it is designed.

### 2.6 What people see

- **Run A, Payroll time:** "N days held out at the cutoff: paid with the next payroll", with the list. Apply is no longer refused for those days.
- **Run B:** carried lines with their worked dates and source run.
- **Owed list:** an API for carried days that are still owed: worker, dates, source run, payer, state. The screens are a follow-up.

## 3. Proposed PR split

| PR | Content | Notes |
|---|---|---|
| 6a | Setting, migration (carry rows and assignments, RLS, append-only, `DatabaseIntegrity`), held-out detection (2.2), source run seal and evidence version 5 (2.3), hold rule skip | No pay change yet. With enforcement on, A still refuses to apply until 6b lands, so 6a is safe alone |
| 6b | Payer assignment, owed state, paying run evidence (2.4), carried lines and overtime (2.5), apply no longer refusing carried days | The payment change. Needs a cross-family review |
| 6c | Screens: Payroll time banners, carried lines, owed list, settings hint | |

All three are titled "DO NOT MERGE before the AIRE freeze lifts", and none touches `pay_period_lifecycle_service.rb`. The migration stamp will be 20261221210000 or later, after checking `main` and the open PRs for that stamp.

## 4. Tests (outline)

- Setting `off`: apply, preview, freshness, seal and status outputs identical to PR 5 for `off`, `remind` and `lock` companies.
- Held-out: pending, open, returned and denied shifts at the cutoff, plus approval one minute before and one minute after the cutoff; moved and reset cutoffs; projection and apply racing to write carry rows.
- Seal: a version 5 seal skips held-out shifts, and a later approval doesn't hold A. A version 4 seal still verifies, and `excludes_converted_history?` is unchanged.
- Payer: next regular run; voided payer means owed again and a new payer; one open assignment; carried day never paid twice (index and apply check).
- Overtime: 38 paid + 5 carried = 2 regular + 3 overtime; carried across two workweeks; multi-rate refusal; workweek spanning the A/B boundary.
- Freshness: an approval after the cutoff never holds A; a change to a carried shift holds B once B has a seal.

## 5. Decisions needed

| # | Question | Recommendation |
|---|---|---|
| D1 | Held-out set taken as of the cutoff, or at apply? | As of the cutoff |
| D2 | Carry shifts or whole worker-days? | Whole worker-days |
| D3 | Off-cycle payer in PR 6? | No, next regular run only; reassignment follows |
| D4 | Multi-rate overtime on carried time? | Refuse, route to corrective paycheck |
| D5 | Daily overtime policies? | Refuse until designed |
| — | Build order | 6a, then 6b after this addendum is reviewed |
