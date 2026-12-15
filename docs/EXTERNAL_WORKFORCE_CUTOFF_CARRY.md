# Carrying AIRE cutoff history and acknowledgments

Phase 3 slice `p3.15`, issue #888. It reads a verified external workforce snapshot (`p3.12`) and carries AIRE's cutoff history, the cutoff in effect and the cutoff acknowledgments into the native timekeeping cutoff tables (`p3.06`). It writes only Payroll tables. It never connects to AIRE, never sends a notice, reminder or email, and never changes a pay period.

The feature is dark. Every endpoint returns 404 unless `Timekeeping::Cutoff.enabled?` is true for the company: an active, non-practice company in an active organization with both `timekeeping.phone_clock` and `timekeeping.cutoff_controls` switched on. That is a demo company (Harbor Finch, company 14, is the one this is built for) or a real company running live payroll that has opted in. Turning `timekeeping.cutoff_controls` on is the opt-in (`Timekeeping::RealCompanyRollout`), so a real company with only the phone clock on, or with neither switch on, sees no change. The carry also needs a verified snapshot, and the snapshot workspace has its own, wider gate (`ExternalWorkforceHistory::Gate`): it also permits an active real company that is still before cutover with an active AIRE time-tracking source, so that company can import and verify a snapshot. Such a company still cannot carry until it passes the carry gate above (both switches on, which for a real company means it opted in).

## What the carry does

For each AIRE pay period that matches a Payroll pay period, the carry walks AIRE's publications of that period in `schedule_version` order and tracks the override in effect (its `override_id` and cutoff). An older revision never overtakes a newer one: a revision is carried only when its `schedule_version` is above every revision of that pay period the ledger already settled, from this snapshot or any earlier one. A late snapshot that supplies a revision nobody has seen (say version 3 after version 5 was carried) skips it as `superseded_revision`, so the effective cutoff and notice never go backwards.

| AIRE publication | Becomes | Notes |
|---|---|---|
| A new override (`cutoff_override.override_id` not seen before) | One append-only `timekeeping_cutoff_events` row | Keeps the action (`lock_now` or `change`), the previous and new cutoff, the policy cutoff, the reason, the original time (`created_at` is the override's `set_at`) and who set it. |
| A policy publication (`cutoff_source` `policy`, no override) while a carried override is active | One `reset` event | AIRE has no reset action: it publishes the policy cutoff with no override. The event records the cutoff the override held, the policy cutoff, the publication's `published_at`, and the label `AIRE calendar (no actor recorded)`. The pay period's cutoff row returns to `cutoff_source: policy` with no override, so the effective cutoff is the pay schedule's again. |
| A publication that repeats the active `override_id`, or a policy publication with nothing to reset | Nothing (`skipped`, `not_a_cutoff_change`) | A calendar republish is not a cutoff change. It is still mapped to the notice in effect, and its ledger row records that notice version, so an acknowledgment of it is carried accurately. |
| The last carried event | The pay period's `timekeeping_cutoffs` row | `cutoff_source`, `override_cutoff_at` and `notice_version` (the count of carried events) are what the manager view and the kiosk resolve. |
| `payroll_cutoff_acknowledgements` row | One `timekeeping_cutoff_acknowledgements` row per audience (below) | A manager is keyed by Payroll user, a worker by employee. |

A native acknowledgment is the tuple pay period, notice version, cutoff time, stage and person. An AIRE acknowledgment names the publication it acknowledged (`publication_id`), the publication maps to one native notice, and the carry puts the acknowledgment on exactly that tuple, so:

- a manager or kiosk worker who acknowledged the notice and stage in effect still has acknowledged it after migration, on the manager view and the kiosk;
- a changed notice (a moved cutoff) or a later stage (24h, 4h, locked) is a different tuple, so everyone is asked again. Clocking never waits on it.

An acknowledgment AIRE recorded against an earlier publication is kept against that notice, not the current one. An acknowledgment of the period's *current* publication also has to carry the period's current `publication_version` (see the source contract), because AIRE counts the version as part of the acknowledgment's identity. Before it is carried, the publication's cutoff must equal the native notice's cutoff (notice 0 and a reset are the pay schedule's own cutoff); if not, it stays `unresolved` as `notice_mismatch`.

## Source contract

The carry reads these record types from the `p3.12` snapshot. Their payloads are AIRE table rows (every column, timestamps as ISO 8601). The columns come from `aire-services/backend/db/structure.sql`:

- `worker` (AIRE `users`): `id`, `role` (`owner`, `admin`, `manager`, `employee`), `kiosk_enabled`, `time_tracking_enabled`.
- `payroll_calendar_period`: `id`, `start_date`, `end_date`, `pay_date`, and for the fallback below `publication_id`, `schedule_version`, `cutoff_at`, `cutoff_override`. A demo company holds no AIRE time-tracking source, so the pay period is the one regular run with the same three dates. No match is `unmapped_period`; more than one is `ambiguous_period`.
- `payroll_calendar_period_revisions`: the row's own columns `id`, `payroll_calendar_period_id`, `schedule_version`, `publication_id` (UUID), `published_at` (and `created_at`), plus the jsonb column `payload`, which holds the publication body. The cutoff fields are **inside `payload`**: `cutoff_source` (`policy` or `override`), `cutoff_at`, `policy_cutoff_at` (override only) and `cutoff_override` (override only: `override_id`, `action` `lock_now` or `change`, `reason`, `set_at`, `previous_cutoff_at`, `set_by` with `name`, `system` and `role`). A revision whose `payload` is not an object, or lacks `cutoff_at`, an override's required fields, or has an override on a policy publication, is skipped as `source_incomplete`. `spec/fixtures/files/aire_cutoff_override_publication.json` is the shape of the body.
- `payroll_cutoff_acknowledgements`: `id`, `user_id`, `payroll_calendar_period_id`, `publication_id` (UUID), `publication_version`, `stage` (`24h` or `4h`), `created_at`. There is no surface, cutoff time or `acknowledged_at` column: `created_at` is when it was acknowledged, and the publication it names gives the cutoff. `publication_version` is AIRE's own counter for the period (`lock_version`), not the schedule version, so it is never matched against `schedule_version`; the acknowledged publication is found by `publication_id`, which AIRE keeps unique, within the period. AIRE's acknowledgment identity is user, period, `publication_id`, `publication_version` and stage, and AIRE only counts an acknowledgment while the publication and version are the period's current ones. So when the acknowledged `publication_id` is the one the `payroll_calendar_period` row names, its `publication_version` must equal that row's `lock_version`; otherwise it is `unresolved` as `publication_version_mismatch` (also when the row carries no `lock_version`), never promoted to current. Acknowledgments of earlier publications cannot be checked this way (the revision rows keep no `lock_version`) and are placed on their own notice as above.

A payload that lacks a field is skipped by name (`source_incomplete`), never guessed. An acknowledgment whose `publication_id` is not among the period's revisions (or, as a fallback, the period row's own current publication when its override is the one the walk ended on) stays `unresolved` as `publication_not_found`; one whose publication did not become a native notice (for example a change skipped because Payroll already had its own) stays `unresolved` as `notice_not_carried`.

## Who an acknowledgment or change belongs to

Nothing is attached to a person by guess. AIRE records one acknowledgment row whichever screen it came from, so the audience follows the AIRE user's `worker` record:

| AIRE role | Carried as |
|---|---|
| `employee` | A kiosk acknowledgment for the matched employee (`employee_id`, surface `kiosk`) |
| `owner`, `admin`, `manager` | A manager acknowledgment for the Payroll user (`user_id`, surface `supervisor` for a time supervisor, otherwise `staff`) |
| `owner`, `admin`, `manager` with `kiosk_enabled` or `time_tracking_enabled` (a working manager who also clocks in) | Both: the manager acknowledgment and the kiosk acknowledgment, from the one AIRE row |

- **Kiosk acknowledgment:** the AIRE user must be matched (operator disposition `matched`) to an employee in this company.
- **Manager acknowledgment:** the AIRE user must be matched to an employee, the operator must have recorded the login link as `verified`, and exactly one active Payroll staff sign-in linked to that employee may review this company's cutoff (`Timekeeping::ShiftReview.can_review_company?`). Otherwise `login_link_unverified`, `no_staff_login` or `ambiguous_staff_login`.
- **A working manager with one audience unresolved:** the audience that can carry does, the ledger row stays `unresolved` (its detail says what carried so far), and a later run carries only the missing audience. Nothing that already exists is repeated: an identical native acknowledgment is left as it is and counted as `acknowledgements_already_native`. Once both audiences are carried the ledger row is `carried`.
- **Change actor:** AIRE records only a name, a role and the system (`cornerstone_payroll` or `aire_services`) for who set an override, never a user, so a carried change keeps AIRE's own label, for example `Ben Santos (owner, AIRE)`, in `external_actor_label`, and `actor_user_id` is empty. The database refuses a native change without a user.

## Dispositions

Every source record gets one row in the ledger (`external_workforce_cutoff_carry_records`).

| Disposition | Reason codes | What happens next |
|---|---|---|
| `carried` | `carried`, `native_exists` | Final. `native_exists` means the same acknowledgment was already made in Payroll. |
| `skipped` | `not_a_cutoff_change`, `superseded_revision`, `native_change_exists`, `source_incomplete` | Final, by rule. |
| `unresolved` | `unmapped_actor`, `login_link_unverified`, `no_staff_login`, `ambiguous_staff_login`, `unmapped_period`, `ambiguous_period`, `period_not_in_snapshot`, `publication_not_found`, `publication_version_mismatch`, `notice_not_carried`, `notice_mismatch` | Listed in the run receipt and retried by the next run once an operator fixes the cause. |

`superseded_revision` means a newer revision of the pay period was already settled. `publication_version_mismatch` means AIRE does not count that acknowledgment as current (its version is not the period's `lock_version`, or the snapshot's period row has none); it can only resolve from a refreshed snapshot whose period row has the matching version. `notice_mismatch` means the cutoff of the publication AIRE acknowledged does not match the native notice it maps to. `native_change_exists` means Payroll already has its own cutoff change for the pay period, so a later AIRE change is not merged in.

## Reruns

A source record is carried once. The ledger is keyed by `(company, record type, source ID)`, whatever snapshot or run saw it, so:

- rerunning the same snapshot changes nothing and reports every settled record as `unchanged`;
- a refreshed snapshot carries only its new records;
- a native change or acknowledgment made after migration is never overwritten: AIRE changes are carried only while every cutoff change for the pay period was itself carried (checked under the pay period's cutoff row lock, created first when it does not exist yet, so a change an operator makes at the same moment is seen), and an acknowledgment is a unique row that already exists or does not;
- a record whose bytes changed after it was carried is reported as a `conflict` (`source_changed`); the first result stands.

The database enforces this: a carried or skipped ledger row, and every run receipt, cannot be updated or deleted. Any update of a settled ledger row is refused, not only a change to its outcome.

## Admin API

Firm admins only (`manage_external_workforce_history`). Time supervisors, managers, employees, View as and Sign in as sessions are refused. Every response is `Cache-Control: private, no-store`.

| Method | Path (`/api/v1/admin/external_workforce_history…`) | Purpose |
|---|---|---|
| POST | `/snapshots/:id/cutoff_carry/preview` | Dry run: exactly what a run would do, written to nothing |
| POST | `/snapshots/:id/cutoff_carry` | Carry. Needs a `verified` snapshot. Writes one run receipt and one audit log entry |
| GET | `/cutoff_carry` | Recent runs, ledger totals and what is still unresolved |

A preview reports `run_id: null` (it writes no receipt). A run reports `counts` (`carried_events`, `carried_acknowledgements`, `acknowledgements_already_native`, `unchanged`, `skipped`, `unresolved`, `conflicts`, `unmapped_actors`), the `input_sha256` of the source records it read, and a `manifest` listing each unresolved, skipped and conflicting record (first 200 of each).

The audit log action is `external_workforce_history#cutoff_carry_executed`, with the snapshot ID and key, the bundle checksum, the input checksum and the counts.

## Tables

`external_workforce_cutoff_carry_runs` (append-only receipt) and `external_workforce_cutoff_carry_records` (ledger) both carry `company_id`, composite tenant foreign keys (including the ledger's `(pay_period_id, company_id)` to `pay_periods`) and company RLS. `timekeeping_cutoff_events` gains `external_carry_record_id` and `external_actor_label`, and `actor_user_id` becomes nullable under a check that a native change still needs a user.

Rolling the migration back is refused once any run or ledger row exists. Roll back application code instead.
