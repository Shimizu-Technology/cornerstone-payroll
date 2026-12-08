# Carrying AIRE cutoff history and acknowledgments

Phase 3 slice `p3.15`, issue #888. It reads a verified external workforce snapshot (`p3.12`) and carries AIRE's cutoff history, the cutoff in effect and the cutoff acknowledgments into the native timekeeping cutoff tables (`p3.06`). It writes only Payroll tables. It never connects to AIRE, never sends a notice, reminder or email, and never changes a pay period.

The feature is dark. Every endpoint returns 404 unless the company is a demo company with both `timekeeping.phone_clock` and `timekeeping.cutoff_controls` switched on. Real companies cannot turn those switches on, so merging this changes nothing for them. Harbor Finch (company 14) is the demo company this is built for.

## What the carry does

For each AIRE pay period that matches a Payroll pay period:

| AIRE record | Becomes | Notes |
|---|---|---|
| `payroll_calendar_period_revision` with a `cutoff_override` | One append-only `timekeeping_cutoff_events` row | Keeps the action (`lock_now`, `change`, `reset`), the previous and new cutoff, the policy cutoff, the reason, the original time (`created_at` is AIRE's `set_at`) and who made it. |
| The last carried change | The pay period's `timekeeping_cutoffs` row | `cutoff_source`, `override_cutoff_at` and `notice_version` (the count of carried changes) are what the manager view and the kiosk resolve. |
| `payroll_cutoff_acknowledgement` | One `timekeeping_cutoff_acknowledgements` row | A manager is keyed by Payroll user, a worker by employee. |

A native acknowledgment is the tuple pay period, notice version, cutoff time, stage and person. The carry puts each AIRE acknowledgment on exactly that tuple, so:

- a manager or kiosk worker who acknowledged the notice and stage in effect still has acknowledged it after migration, on the manager view, the kiosk and the phone;
- a changed notice (a moved cutoff) or a later stage (24h, 4h, locked) is a different tuple, so everyone is asked again. Clocking never waits on it.

An acknowledgment AIRE recorded against an earlier notice is kept against that notice, not the current one.

## Source contract

The carry reads three record types from the `p3.12` snapshot. Their payloads are AIRE rows (every column, timestamps as ISO 8601). The fields the carry uses:

- `payroll_calendar_period`: `id`, `start_date`, `end_date`, `pay_date`. A demo company holds no AIRE time-tracking source, so the pay period is the one regular run with the same three dates. No match is `unmapped_period`; more than one is `ambiguous_period`.
- `payroll_calendar_period_revision`: `id`, `payroll_calendar_period_id`, `schedule_version`, `cutoff_at`, `cutoff_source`, `policy_cutoff_at`, `cutoff_override` (`action`, `reason`, `set_at`, `previous_cutoff_at`, `set_by` with `name`, `role` and `system`), and optionally `actor_user_id` (the AIRE user). A revision without `cutoff_override` is a calendar change, not a cutoff change.
- `payroll_cutoff_acknowledgement`: `id`, `payroll_calendar_period_id`, `user_id`, `surface` (`manager`, `kiosk` or `phone`), `stage`, `cutoff_at`, `acknowledged_at`.

These field names come from the AIRE publication payload Payroll already exchanges (`docs/AIRE_PAYROLL_CALENDAR_SYNC.md`) and the `p3.12` contract. Confirm them against `aire-services/backend/db/structure.sql` before the first real export; a payload that lacks a field is skipped by name (`source_incomplete`), never guessed.

## Who an acknowledgment or change belongs to

Nothing is attached to a person by guess.

- **Worker acknowledgment:** the AIRE user must be matched (operator disposition `matched`) to an employee in this company.
- **Manager acknowledgment:** the AIRE user must be matched to an employee, the operator must have recorded the login link as `verified`, and exactly one active Payroll staff sign-in linked to that employee may review this company's cutoff (`Timekeeping::ShiftReview.can_review_company?`).
- **Change actor:** a change made by a mapped manager is attributed to that Payroll user. Otherwise the change keeps AIRE's own label, for example `Ben Santos (owner, AIRE)`, in `external_actor_label`. `actor_user_id` is empty only for these carried changes; the database refuses a native change without a user.

## Dispositions

Every source record gets one row in the ledger (`external_workforce_cutoff_carry_records`).

| Disposition | Reason codes | What happens next |
|---|---|---|
| `carried` | `carried`, `native_exists` | Final. `native_exists` means the same acknowledgment was already made in Payroll. |
| `skipped` | `not_a_cutoff_change`, `native_change_exists`, `source_incomplete` | Final, by rule. |
| `unresolved` | `unmapped_actor`, `login_link_unverified`, `no_staff_login`, `ambiguous_staff_login`, `unmapped_period`, `ambiguous_period`, `period_not_in_snapshot`, `notice_mismatch` | Listed in the run receipt and retried by the next run once an operator fixes the cause. |

`notice_mismatch` means the cutoff AIRE acknowledged matches no native notice for that pay period. `native_change_exists` means Payroll already has its own cutoff change for the pay period, so a later AIRE change is not merged in.

## Reruns

A source record is carried once. The ledger is keyed by `(company, record type, source ID)`, whatever snapshot or run saw it, so:

- rerunning the same snapshot changes nothing and reports every settled record as `unchanged`;
- a refreshed snapshot carries only its new records;
- a native change or acknowledgment made after migration is never overwritten: AIRE changes are carried only while every cutoff change for the pay period was itself carried, and an acknowledgment is a unique row that already exists or does not;
- a record whose bytes changed after it was carried is reported as a `conflict` (`source_changed`); the first result stands.

The database enforces this: a carried or skipped ledger row, and every run receipt, cannot be updated or deleted.

## Admin API

Firm admins only (`manage_external_workforce_history`). Time supervisors, managers, employees, View as and Sign in as sessions are refused. Every response is `Cache-Control: private, no-store`.

| Method | Path (`/api/v1/admin/external_workforce_history…`) | Purpose |
|---|---|---|
| POST | `/snapshots/:id/cutoff_carry/preview` | Dry run: exactly what a run would do, written to nothing |
| POST | `/snapshots/:id/cutoff_carry` | Carry. Needs a `verified` snapshot. Writes one run receipt and one audit log entry |
| GET | `/cutoff_carry` | Recent runs, ledger totals and what is still unresolved |

A run reports `counts` (`carried_events`, `carried_acknowledgements`, `acknowledgements_already_native`, `unchanged`, `skipped`, `unresolved`, `conflicts`, `unmapped_actors`), the `input_sha256` of the source records it read, and a `manifest` listing each unresolved, skipped and conflicting record (first 200 of each).

The audit log action is `external_workforce_history#cutoff_carry_executed`, with the snapshot ID and key, the bundle checksum, the input checksum and the counts.

## Tables

`external_workforce_cutoff_carry_runs` (append-only receipt) and `external_workforce_cutoff_carry_records` (ledger) both carry `company_id`, composite tenant foreign keys and company RLS. `timekeeping_cutoff_events` gains `external_carry_record_id` and `external_actor_label`, and `actor_user_id` becomes nullable under a check that a native change still needs a user.

Rolling the migration back is refused once any run or ledger row exists. Roll back application code instead.
