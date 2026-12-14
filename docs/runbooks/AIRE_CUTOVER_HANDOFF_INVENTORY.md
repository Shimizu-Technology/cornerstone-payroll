# AIRE to native time: handoff inventory and recovery rehearsal (p4.01, #892)

Two read-only tools that answer, before anyone flips a company from AIRE time to Payroll's own time:

- **What is in flight?** `timekeeping_cutover:inventory` lists the pay periods, precreated drafts, published calendars, both services' recorded ownership and every open payable item, with one owner for each.
- **Can we get back?** `timekeeping_cutover:rehearse_recovery` rehearses recovery in both directions and proves an earlier activation retry can never reopen both clocks.

Both are dark. They change no company, send no mail, text or webhook, and print no personal data: only ids, codes, dates, counts and decimal totals. No migration.

## Words used here

- **Native effective date**: the first day Payroll's own time is the time source. A pay period that ends before it is a **legacy period**. One that starts on or after it is a **native period**. One that crosses it is **boundary-spanning**, and that is always a blocker.
- **Last legacy period**: the newest legacy period. It is still paid from AIRE time, and everything an operator may do to it today stays allowed.
- **Owner**: the time regime that governs an item. `legacy_last_payroll` or `native_payroll`.
- **Paying path**: an executable route that can pay an item, named by record id (for example `payroll_run:42`, `external_import:7`, `native_application:3`). An open item must have exactly one. Zero or two or more is a blocker; the count is of records, never of regime labels.
- **Fence**: the two-sided period ownership fence (p3.16, #889) with states `legacy_only`, `activating_native`, `native_active` and `rolling_back_to_legacy`. While it is deployed, Payroll records it and AIRE records its side.

## Before you start

1. Work from this repo's own database, on this machine, unless you are deliberately reading production. Print the target first (from `api/`):
   ```bash
   RAILS_ENV=<env> bin/rails runner 'c = ActiveRecord::Base.connection_db_config.configuration_hash; puts [c[:database], c[:host].presence || ENV["PGHOST"].presence || "local socket", c[:port] || ENV["PGPORT"]].compact.join(" ")'
   ```
   Stop if any variable ending in `DATABASE_URL`, `PGSERVICE`, `PGHOSTADDR` or a non-local `PGHOST` is set and you did not mean it. Both tasks also print `Database target: ...` to stderr before they read anything.
2. Get the external service's recorded ownership as a JSON file (see "External snapshot"). Without it the inventory reports a blocker.
3. Never paste names, emails, SSNs, bank details or check numbers into the file, a ticket or chat. The tools never emit them; keep it that way.

## Step 1: take the inventory

```bash
cd api
COMPANY_ID=<id> NATIVE_EFFECTIVE_ON=2027-01-01 \
  EXTERNAL_SNAPSHOT_FILE=/path/to/aire-ownership.json \
  bin/rails timekeeping_cutover:inventory > inventory-<company>-<date>.json
```

stdout is the JSON packet, stderr the database target. Add `FAIL_ON_BLOCKERS=true` to exit non-zero while any blocker remains. The whole read runs in a read-only transaction that is always rolled back, so the database itself refuses a write.

The packet has these parts:

| Part | Meaning |
| --- | --- |
| `periods` | Counts of legacy, native and boundary-spanning periods, with detail for every native period, every open legacy period and the last legacy period. |
| `precreated_drafts` | Unfinished native periods that already exist, with their external import count and whether a calendar is published for them. A plain one is expected and only listed; one carrying an external import or a published calendar is a blocker. |
| `published_calendars` | Every calendar publication with its `publication_state`: `delivered`, `pending` (still being delivered or retried), or `rejected`, `expired` or `superseded` (AIRE never applied it, so it is `not_applied` and blocks nothing). Delivered and pending ones are `allowed_last_legacy` before the effective date and `blocked` on or after it. |
| `recorded_ownership` | Payroll's recorded sources and fence, and what the external service reported. |
| `open_payable_items` | Every open item with its `owner_system`, `paying_path_count`, permitted actions and the actions the handoff closes (none for a legacy item). |
| `native_activity` | Native punches on or after the effective date, open native shifts and the in-flight native writes the fence counts before it lets a rollback complete. Information only. |
| `blockers`, `warnings`, `ready_for_cutover` | `ready_for_cutover` is true only with no blockers. |
| `digest` | SHA-256 of the packet. Same data in, same digest out. Keep it with the sign-off. |

### Open payable items

| `kind` | What it is | Permitted actions kept on a legacy item |
| --- | --- | --- |
| `uncommitted_payroll_run` | A draft, calculated or approved run that has paychecks | calculate, approve, commit, void |
| `prepared_payroll_check` | A check number assigned or prepared, not printed | print, deliver, void, replace |
| `printed_payroll_check` | A check printed but with no delivery recorded for its current number. Printing and delivery are separate events | deliver, void, reprint, replace |
| `replacement_payroll_check` | A reissue not yet delivered: a replaced check (`reissue: replaced`) or a reprint under a new number (`reissue: reprinted`), whether unprinted, prepared or printed | print, deliver, void |
| `voided_check_awaiting_replacement` | A voided check whose void kept the payroll obligation (or recorded no void event, which fails closed). A void recorded with `payroll_obligation_retained: false` needs no replacement and is only counted in `voids_without_open_obligation` | replace |
| `prepared_standalone_check` / `printed_standalone_check` | A standalone check with a number, prepared or printed stamp, not paid, voided or superseded | print, mark paid, void |
| `late_correction_disposition` | An approved late correction whose paying payroll has not committed | link delivery, pay |
| `external_batch_obligation` | An applied AIRE batch that is unpaid or held (`held` = payment failed), or still awaiting its first delivered acknowledgement | sync source status |
| `external_batch_held_exclusion` | An applied batch with held exclusions (count and hours only, never reasons) | review held time |

Owner and paying-path rules:

- An item follows its pay period. A standalone check with no period follows its payment date.
- A late correction follows its **linked, executable** paying payroll (not voided, not a parallel run). With no such payroll it has no paying path (`missing_executable_paying_path`); its deadline never assigns an owner. The rehearsal checks last-legacy actions against that paying payroll's period, not the period the correction came from.
- An external batch item is always on the legacy path through its own import, so one on a native or boundary-spanning period has two paths.
- Any record that puts the same period on the other time path adds a path: a native time application on a legacy period, or an applied external import on a native period. The item is then in conflict and has no single owner.

### Blockers

| Code | What to do |
| --- | --- |
| `boundary_spanning_period` | A period crosses the effective date. Move the date to a period start (1st or 16th) or split the period. |
| `precreated_draft_has_external_import` / `precreated_draft_has_published_calendar` | A native-period draft already holds an external import, or a calendar publication that is delivered or still pending. A calendar AIRE never applied (rejected, expired or superseded) does not count. Resolve it before activation; do not delete it from this tool. |
| `blocked_external_calendar`, `pending_delivery_for_native_period`, `blocked_external_calendar_reported` | A calendar covers a date on or after the effective date, on Payroll's side or the external service's. |
| `open_item_without_owner`, `missing_executable_paying_path`, `paying_path_conflict` | An open item has no paying path (a boundary period, or a late correction with no linked executable payroll) or more than one. Fix the period, link the correction, or resolve the stray import or native application, then rerun. |
| `legacy_actions_removed` | A last-legacy item lost an action. Should never fire; stop and escalate. |
| `external_ownership_snapshot_missing` / `_invalid` | Supply or repair the external snapshot. An empty one counts as missing. Invalid never repeats what it received. |
| `external_calendar_entry_invalid` | An entry in the snapshot's `calendars` has no valid UUID id, start date or integer version. It is reported as `entry_<position>` and dropped. |
| `fence_not_deployed` | The period ownership fence is not on this release, so ownership cannot be recorded or compared. The inventory is never ready until it is deployed. |
| `fence_generation_missing`, `source_not_pinned`, `fence_source_unbound`, `fence_source_mismatch` | The recorded fence has no generation, there is no active source with a pinned identity, the fence is bound to no source while one is active, or it names another source. |
| `external_generation_missing`, `external_native_effective_on_missing`, `external_source_instance_missing` | With the fence deployed, the external side must report its generation, effective date and source identity. |
| `external_native_effective_on_mismatch`, `fence_native_effective_on_mismatch` | The two services recorded different effective dates. |
| `ownership_state_mismatch`, `ownership_generation_mismatch`, `external_fence_state_missing`, `source_instance_mismatch` | The two services disagree on fence state, generation or which source is paired. |
| `external_fence_ahead_of_payroll` | The external service fenced its clock and Payroll has no fence to record it. |
| `fence_missing`, `fence_state_unknown` | The fence is deployed but Payroll has no row, or an unrecognized state. |
| `external_calendar_unknown_to_payroll`, `payroll_calendar_missing_externally`, `calendar_publication_mismatch` | Delivered calendars disagree between the two services. |

Warnings do not block: `pending_last_legacy_delivery` is a permitted last-legacy calendar still being delivered. It must finish before cutover. A `rejected`, `expired` or `superseded` publication is neither pending nor blocked: AIRE never applied it.

`fence_missing` is expected until a handoff has begun, because the fence row is created when activation begins. Take the inventory again after activation begins and before you complete it.

### The fence must be deployed

If the fence model and table are not on the running release, the inventory says `"seam": "fence_not_yet_deployed"` and blocks with `fence_not_deployed`. It never reports ready in that state, whatever else is clean: with no fence there is nothing recording which writer owns the new periods, so the two services' ownership cannot be compared. Running it early still lists everything in flight, which is useful for planning. A missing fence row (`fence_missing`) blocks the same way.

### External snapshot

A JSON object the external service produces from its own records. Keys:

```json
{
  "source_instance_id": "<uuid pinned for this source>",
  "fence_state": "legacy_only",
  "activation_generation": 0,
  "native_effective_on": "2027-01-01",
  "calendars": [
    { "external_pay_period_id": "<uuid>", "start_date": "2026-12-16", "schedule_version": 1 }
  ]
}
```

With the fence deployed, `fence_state`, `activation_generation`, `native_effective_on` and `source_instance_id` are all required and must match Payroll's recorded fence, the date you are inventorying, and the identity pinned on Payroll's one active source. `source_instance_id` and every `external_pay_period_id` must be UUIDs. Unknown fence states, a negative generation, bad dates or a non-list `calendars` make it invalid (a blocker). An empty object counts as no snapshot.

## Step 2: rehearse recovery

```bash
cd api
COMPANY_ID=<id> NATIVE_EFFECTIVE_ON=2027-01-01 bin/rails timekeeping_cutover:rehearse_recovery > rehearsal-<company>-<date>.json
```

The task exits non-zero if any check fails. The report names its `rehearsal_mode`: `in_memory_contract` (the state machine is simulated on a mirror of the fence's rules) or `live_fence_driver` (a driver backed by the real fence was supplied). The simulated checks (`contract_passed`) are kept apart from live evidence about the real fence (`live_fence`, with `verified` true only when the deployed fence is checked and recoverable). In production it also needs `CONFIRM_ROLLED_BACK_REHEARSAL=true`. It cannot write anything either way: it runs in a read-only, rolled-back transaction and then compares row counts, newest ids and newest update times of every table the handoff touches (`persisted_changes` must be `[]`).

What is rehearsed, always from `legacy_only` at generation 0 so the result does not depend on live state:

1. **Interrupted activation, zero native punches.** Activation begins, its completion is refused because the external fence is unverified, and no native punch is observed. Both clocks stay closed for new periods (`activating_native`), then rollback begins and completes to `legacy_only` with the external clock open and legacy ownership.
2. **Stale activation retry.** After a rollback, a retried earlier `complete_activation` and `begin_activation` (and one retried mid-rollback) are refused with `stale_fence_generation`, change nothing, and never leave two clocks open. A request at the current generation is still accepted.
3. **Rollback from native-active.** With native punches recorded, `complete_rollback` is refused with `native_in_flight_unaccounted` and stays fenced (`rolling_back_to_legacy`, both clocks closed). Once the native writes are accounted for, it completes and restores legacy ownership.
4. **Ownership of open items.** Every open item from the inventory, ownerless and conflicting ones included, plus one synthetic item of each kind per owner (so an empty company is still exercised), is checked at every step through the driver that was exercised. An item with no owner or more than one paying path fails the rehearsal. Ownership changes only when a handoff completes, and last-legacy actions must stay permitted at every step.

### The checks

Simulated (`in_memory_contract`): `never_two_clocks_open`, `handoff_steps_close_both_clocks`, `interrupted_activation_zero_punches_stays_fenced`, `interrupted_activation_rolls_back_cleanly`, `stale_activation_retry_rejected_fail_closed`, `current_generation_activation_still_allowed`, `rollback_refused_while_native_writes_unhandled`, `clean_rollback_restores_legacy_ownership`, `ownership_changes_only_when_a_handoff_completes`, `last_legacy_actions_remain_permitted`, `open_items_keep_single_owner` and `prepared_and_replacement_instruments_keep_owner`.

Persistence: `zero_persisted_changes`.

Live fence (`live_fence`, only when the fence is deployed): `fence_state_machine_parity`, `live_fence_effective_date_matches` and `live_fence_recoverable`.

### Before and after the fence ships

Before the fence is deployed the report says `"fence_seam": "fence_not_yet_deployed"` and `live_fence.verified` is `false`; there are no live checks. The simulated checks can pass, but they are a contract rehearsal, not evidence about the real fence. When the fence is deployed:

- `fence_state_machine_parity` fails if the deployed fence's states differ from the mirror. A failure means the mirror needs updating before you trust the rehearsal.
- `live_fence_effective_date_matches` fails when the recorded fence is for a different native effective date than the one being rehearsed.
- `live_fence_recoverable` replays the company's recorded state and generation into the mirror and walks it back to `legacy_only`. It is **never** true when the company has no recorded fence, or while any native write is in flight (open shifts, uncommitted native periods holding punches, or completed native shifts no pay period has picked up), because the real rollback would be refused. In-flight writes are counted from the earlier of the recorded and requested dates, so a recorded date earlier than the one you are rehearsing cannot hide any. It reads and never writes.

The rehearsal does not drive the real transitions (those need an operator, an external proof and row locks). A driver backed by them can be supplied as `driver_factory:`; the mode then reads `live_fence_driver` and the same checks apply. Only supply a driver that really is backed by the fence.

## Proof criteria for sign-off

Do not call the handoff ready until all of these hold for the same company and effective date, with the two digests kept together:

- The fence is **deployed** (`seam` is `deployed`, never `fence_not_yet_deployed`) and Payroll has a recorded fence for this company with a valid generation, the same native effective date, and bound to the one active source, whose identity is pinned.
- The external snapshot is supplied and complete, and its state, generation, effective date and source identity all match Payroll's. Both services' delivered calendars agree.
- `ready_for_cutover` is `true`: no blockers at all.
- Every open payable item has exactly one paying path (`all_single_owner` is `true`) and last-legacy actions are intact (`legacy_actions_intact` is `true`).
- No `boundary_spanning` period. No published calendar (delivered or pending) on or after the effective date. Every precreated draft is plain: none carries an external import or a delivered or pending calendar. A plain precreated draft is expected and does not block.
- The rehearsal's `passed` is `true` with `persisted_changes` `[]` and `never_two_clocks_open` at most one clock.
- `live_fence.verified` is `true`: the deployed fence matches the rehearsed state machine, a fence is recorded for the company for this same effective date, and no native write is in flight. A rehearsal run with `rehearsal_mode: in_memory_contract` and no live fence is not sign-off evidence.

## Zero personal data

The packet and report hold only company, pay period, payroll item, check, import and calendar ids, dates, status words, counts and decimal totals. No names, emails, SSNs, bank details, check numbers or free-text reasons. If a change ever adds any of those to the output, that is a bug: fix it before sharing a packet.
