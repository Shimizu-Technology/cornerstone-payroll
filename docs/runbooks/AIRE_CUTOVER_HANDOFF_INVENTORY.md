# AIRE to native time: handoff inventory and recovery rehearsal (p4.01, #892)

Two read-only tools that answer, before anyone flips a company from AIRE time to Payroll's own time:

- **What is in flight?** `timekeeping_cutover:inventory` lists the pay periods, precreated drafts, published calendars, both services' recorded ownership and every open payable item, with one owner for each.
- **Can we get back?** `timekeeping_cutover:rehearse_recovery` rehearses recovery in both directions and proves an earlier activation retry can never reopen both clocks.

Both are dark. They change no company, send no mail, text or webhook, and print no personal data: only ids, codes, dates, counts and decimal totals. No migration.

## Words used here

- **Native effective date**: the first day Payroll's own time is the time source. A pay period that ends before it is a **legacy period**. One that starts on or after it is a **native period**. One that crosses it is **boundary-spanning**, and that is always a blocker.
- **Last legacy period**: the newest legacy period. It is still paid from AIRE time, and everything an operator may do to it today stays allowed.
- **Owner**: the time regime that governs an item. `legacy_last_payroll` or `native_payroll`. Every open payable item is still paid by exactly one Payroll run; the inventory proves each item has exactly one owner.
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
| `precreated_drafts` | Unfinished native periods that already exist, with their external import count and whether a calendar is published for them. |
| `published_calendars` | Every published external calendar publication, `allowed_last_legacy` (before the effective date) or `blocked`, and whether its delivery is still pending. |
| `recorded_ownership` | Payroll's recorded sources and fence, and what the external service reported. |
| `open_payable_items` | Every open item with its `owner_system`, `paying_path_count`, permitted actions and the actions the handoff closes (none for a legacy item). |
| `native_activity` | Native punches on or after the effective date and open native shifts. Information only. |
| `blockers`, `warnings`, `ready_for_cutover` | `ready_for_cutover` is true only with no blockers. |
| `digest` | SHA-256 of the packet. Same data in, same digest out. Keep it with the sign-off. |

### Open payable items

| `kind` | What it is | Permitted actions kept on a legacy item |
| --- | --- | --- |
| `uncommitted_payroll_run` | A draft, calculated or approved run that has paychecks | calculate, approve, commit, void |
| `prepared_payroll_check` | A check number assigned or prepared but not printed | print, deliver, void, replace |
| `replacement_payroll_check` | A replacement instrument (the item carries a replaced check number) not yet printed | print, deliver, void |
| `voided_check_awaiting_replacement` | A voided check with no replacement yet | replace |
| `prepared_standalone_check` | A standalone check with a number or prepared stamp, not printed, paid, voided or superseded | print, mark paid, void |
| `late_correction_disposition` | An approved late correction whose paying payroll has not committed | link delivery, pay |
| `external_batch_obligation` | An applied AIRE batch whose source status is imported, committed or payment failed (shown as `held`) | sync source status |

Owner rules: an item follows its pay period. A late correction follows its paying payroll, or its deliver-by date while no payroll is linked. A standalone check with no period follows its payment date. `paying_path_count` is the number of regimes laying claim to the item: its period, an applied external import (legacy) and a native time application (native). Anything other than exactly 1 is a blocker.

### Blockers

| Code | What to do |
| --- | --- |
| `boundary_spanning_period` | A period crosses the effective date. Move the date to a period start (1st or 16th) or split the period. |
| `precreated_draft_has_external_import` / `precreated_draft_has_published_calendar` | A native-period draft already holds external time or calendar state. Resolve it before activation; do not delete it from this tool. |
| `blocked_external_calendar`, `pending_delivery_for_native_period`, `blocked_external_calendar_reported` | A calendar covers a date on or after the effective date, on Payroll's side or the external service's. |
| `open_item_without_owner`, `paying_path_conflict` | An open item has no owner or two. Fix the period or the stray import or native application, then rerun. |
| `legacy_actions_removed` | A last-legacy item lost an action. Should never fire; stop and escalate. |
| `external_ownership_snapshot_missing` / `_invalid` | Supply or repair the external snapshot. |
| `external_native_effective_on_mismatch`, `fence_native_effective_on_mismatch` | The two services recorded different effective dates. |
| `ownership_state_mismatch`, `ownership_generation_mismatch`, `external_fence_state_missing`, `source_instance_mismatch` | The two services disagree on fence state, generation or which source is paired. |
| `external_fence_ahead_of_payroll` | The external service fenced its clock and Payroll has no fence to record it (fence not deployed). |
| `fence_missing`, `fence_state_unknown` | The fence is deployed but Payroll has no row, or an unrecognized state. |
| `external_calendar_unknown_to_payroll`, `payroll_calendar_missing_externally`, `calendar_publication_mismatch` | Delivered calendars disagree between the two services. |

Warnings do not block: `pending_last_legacy_delivery` is a permitted last-legacy calendar still being delivered. It must finish before cutover.

`fence_missing` is expected until a handoff has begun, because the fence row is created when activation begins. Take the inventory again after activation begins and before you complete it.

### Fence not yet deployed

If the fence model and table are not on the running release, the inventory says `"seam": "fence_not_yet_deployed"` under `recorded_ownership.payroll.fence` and does not guess. An external service that already reports an enforcing state then blocks with `external_fence_ahead_of_payroll`. The same inventory works before and after p3.16 ships with no change.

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

Unknown fence states, a negative generation, bad dates or a non-list `calendars` make it invalid (a blocker).

## Step 2: rehearse recovery

```bash
cd api
COMPANY_ID=<id> NATIVE_EFFECTIVE_ON=2027-01-01 bin/rails timekeeping_cutover:rehearse_recovery > rehearsal-<company>-<date>.json
```

The task exits non-zero if any check fails. In production it also needs `CONFIRM_ROLLED_BACK_REHEARSAL=true`. It cannot write anything either way: it runs in a read-only, rolled-back transaction and then compares row counts, newest ids and newest update times of every table the handoff touches (`persisted_changes` must be `[]`).

What is rehearsed, always from `legacy_only` at generation 0 so the result does not depend on live state:

1. **Interrupted activation, zero native punches.** Activation begins, its completion is refused because the external fence is unverified, and no native punch is observed. Both clocks stay closed for new periods (`activating_native`), then rollback begins and completes to `legacy_only` with the external clock open and legacy ownership.
2. **Stale activation retry.** After a rollback, a retried earlier `complete_activation` and `begin_activation` (and one retried mid-rollback) are refused with `stale_fence_generation`, change nothing, and never leave two clocks open. A request at the current generation is still accepted.
3. **Rollback from native-active.** With native punches recorded, `complete_rollback` is refused with `native_in_flight_unaccounted` and stays fenced (`rolling_back_to_legacy`, both clocks closed). Once the native writes are accounted for, it completes and restores legacy ownership.
4. **Ownership of open items.** Every open item from the inventory, plus one synthetic item of each kind per owner (so an empty company is still exercised), keeps exactly one owner in every state. Ownership changes only when a handoff completes, and last-legacy actions stay permitted in every state.

### The checks

`never_two_clocks_open`, `handoff_steps_close_both_clocks`, `interrupted_activation_zero_punches_stays_fenced`, `interrupted_activation_rolls_back_cleanly`, `stale_activation_retry_rejected_fail_closed`, `current_generation_activation_still_allowed`, `rollback_refused_while_native_writes_unhandled`, `clean_rollback_restores_legacy_ownership`, `ownership_changes_only_when_a_handoff_completes`, `last_legacy_actions_remain_permitted`, `open_items_keep_single_owner`, `prepared_and_replacement_instruments_keep_owner`, `fence_state_machine_parity`, `live_fence_recoverable` and `zero_persisted_changes`.

### Before and after the fence ships

The state machine is rehearsed on an in-memory mirror of the fence's rules, so the rehearsal works on any release. When the fence is deployed the report also says `"fence_seam": "deployed"` and adds two checks against the real thing:

- `fence_state_machine_parity` fails if the deployed fence's states differ from the mirror. A failure means the mirror needs updating before you trust the rehearsal.
- `live_fence_recoverable` replays the company's recorded state and generation into the mirror and walks it back to `legacy_only`. It reads the row and never writes it.

The rehearsal does not drive the real transitions (those need an operator, an external proof and row locks). A driver backed by them can be supplied as `driver_factory:` and is held to the same checks.

## Proof criteria for sign-off

Do not call the handoff ready until all of these hold for the same company and effective date, with the two digests kept together:

- `ready_for_cutover` is `true`, with no blockers and the external snapshot supplied.
- `open_payable_items.all_single_owner` and `legacy_actions_intact` are both `true`.
- No `boundary_spanning` period, and no precreated draft or published calendar on or after the effective date.
- The rehearsal's `passed` is `true`, `persisted_changes` is `[]`, and `never_two_clocks_open` reports at most one clock.
- Payroll's and the external service's recorded ownership agree (state, generation, date, source, calendars), or the fence is explicitly `fence_not_yet_deployed` on both sides.

## Zero personal data

The packet and report hold only company, pay period, payroll item, check, import and calendar ids, dates, status words, counts and decimal totals. No names, emails, SSNs, bank details, check numbers or free-text reasons. If a change ever adds any of those to the output, that is a bug: fix it before sharing a packet.
