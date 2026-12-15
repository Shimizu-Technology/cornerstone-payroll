# AIRE to Native Timekeeping: Clock-Boundary Activation Preflight, Rehearsal, and Sealed Evidence Packet

This runbook covers Phase 4 slice **p4.03 (#894)** for switching a company's timekeeping authority from AIRE (`aire-services`) to native Cornerstone Payroll phone and kiosk clocking at a single Pacific/Guam boundary date (`native_effective_on`).

Everything in p4.03 is **dark and read-only by default**:
- `timekeeping_cutover:preflight_activation` performs read-only queries only.
- `timekeeping_cutover:rehearse_boundary` is refused in live production (allowed only in non-production or a validated isolated `RehearsalDeployment`), requires outbound email/Resend/connected payroll disabled and observable test mailer/queue adapters, runs inside a rolled-back database savepoint, and asserts row-level MD5 parity across all watched tables plus zero unauthorized outbound deliveries.
- Neither task modifies live company configuration, emits UI changes, or triggers notifications.
- All outputs are **zero-PII**: IDs, closed-vocabulary codes, commit SHAs, SHA-256 digests, Guam dates, counts, and exact decimal strings only. Never paste worker names, emails, SSNs, bank details, tokens, or check memos into logs or tickets.

---

## Prerequisites & Pinned Inputs

Before running preflight or rehearsal, gather and pin all six required inputs. Blank, missing, or malformed values fail closed immediately:

| Env var | Requirement |
| --- | --- |
| `COMPANY_ID` | Positive integer ID of an active, operating, non-practice company. |
| `NATIVE_EFFECTIVE_ON` | Exact ISO-8601 Guam date (`YYYY-MM-DD`) when Payroll native timekeeping becomes authoritative. Must sit cleanly on a period boundary (zero pay periods with `start_date < native_effective_on && end_date >= native_effective_on`). |
| `PAYROLL_SHA` | 40-character lowercase hex Git commit SHA deployed for `cornerstone-payroll`. |
| `EXTERNAL_SHA` | 40-character lowercase hex Git commit SHA deployed for `aire-services`. |
| `SHADOW_SHA256` | 64-character lowercase hex SHA-256 digest of the cleared **p3.18** shadow comparator report. |
| `SHADOW_REPORT_PATH` | Readable path to the **p3.18** `Timekeeping::AireShadowComparator::Report` JSON file. Preflight recomputes its canonical SHA-256, verifies it matches `SHADOW_SHA256`, verifies `company_id`, `version == 1`, `end_date < native_effective_on`, `counts.unexplained_diff == 0`, and zero unexplained comparison rows. |

Optional environment variables:
- `PAYMENT_OWNERS_JSON`: JSON object mapping standalone unlinked obligation IDs (for example `{"non_employee_check:42":"legacy_last_payroll"}`) to either `"legacy_last_payroll"` or `"native_payroll"`.
- `REHEARSAL_CLOCK_AT` (**`timekeeping_cutover:rehearse_boundary` ONLY** — explicitly refused on `timekeeping_cutover:preflight_activation`): Optional ISO-8601 timestamp with UTC (`Z`) or numeric offset (for example `2027-01-01T00:05:00+10:00`) whose Pacific/Guam business date is on or after `NATIVE_EFFECTIVE_ON`. Used exclusively for pre-cutover rehearsals in non-production or a validated isolated `DEPLOYMENT_ENV=rehearsal` environment so phone and kiosk boundary acceptance can be rehearsed before the real calendar reaches `NATIVE_EFFECTIVE_ON`. Never use `REHEARSAL_CLOCK_AT` for live activation or preflight.

Required environment isolation for `rehearse_boundary`:
- `CONNECTED_PAYROLL_MODE=paused`
- `PORTAL_EMAIL_NOTIFICATIONS_ENABLED` unset or `false`
- `RESEND_API_KEY` unset
- Non-production environment (or a validated isolated `DEPLOYMENT_ENV=rehearsal` deployment) with `ActionMailer::Base.delivery_method == :test` and an observable test `ActiveJob` queue adapter.

### p3.16 Fence Requirement (`TimekeepingPeriodOwnershipFence`)

Live activation requires the **p3.16** `TimekeepingPeriodOwnershipFence` model/table and `Timekeeping::PeriodOwnershipFence` service to be deployed, configured for `company_id` with `native_effective_on`, in `state == "native_active"`, with a recorded integer `activation_generation >= 1`.
- If `TimekeepingPeriodOwnershipFence` is not yet installed in the running build, `period_ownership_fence_ready` fails closed (`code: "period_ownership_fence_missing"`), fence-dependent rehearsal scenarios report `status: "blocked_pending_p3_16_fence"`, `live_activation_ready` is `false`, and both tasks exit non-zero.
- `legacy_only`, `activating_native`, `rolling_back_to_legacy`, unknown states, or missing `activation_generation` all fail closed and are never accepted as live-ready.

---

## Step 1: Read-Only Activation Preflight

Run the strictly read-only preflight from `api/`:

```bash
cd api && bin/rails timekeeping_cutover:preflight_activation \
  COMPANY_ID=123 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  PAYROLL_SHA=<40-hex-payroll-sha> \
  EXTERNAL_SHA=<40-hex-aire-sha> \
  SHADOW_SHA256=<64-hex-p318-shadow-sha256> \
  SHADOW_REPORT_PATH=/path/to/p318_shadow_report.json
```

Check `stderr` first to confirm `database_target` points to the expected database and host. `stdout` contains only the zero-PII JSON report.

### Readiness Gates Checked

Every named gate in `readiness_checks` must report `"passed": true` (exit code `0`) before proceeding to live activation:

1. **`release_and_date_pinning`**: Confirms the company is active, operating, and not a practice copy, pins `payroll_release_sha`, `external_release_sha`, `native_effective_on` (`Pacific/Guam`), and verifies the **p3.18** shadow report digest and `shadow_unexplained_diff_count == 0`.
2. **`no_boundary_spanning_pay_periods`**: Confirms zero non-voided, non-parallel pay periods span `native_effective_on` (`start_date < native_effective_on && end_date >= native_effective_on`). If non-zero, adjust or close the listed `spanning_pay_period_ids` or move `native_effective_on` to a clean period start.
3. **`no_open_native_shifts`**: Confirms zero active (`working` or `on_break`) native shifts exist for the company. Close or recover every listed ID in `open_shift_ids` before switching.
4. **`phone_clock_and_kiosk_readiness`**: Confirms:
   - `ModuleSwitch.key_allowed_for_company?(company, "timekeeping.phone_clock")` is `true` and `timekeeping.phone_clock` `CompanyModuleSwitch` is open,
   - Employee portal is enabled for the company,
   - At least one active eligible phone-clock worker link passes `Timekeeping::PhoneClock.can_clock?`,
   - At least one active `TimekeepingSite` exists,
   - At least one paired, unexpired `TimekeepingKioskDevice` bound to the open phone-clock switch exists on an active site,
   - At least one active kiosk worker credential assigned to an active site exists,
   - `native_effective_on` is not covered by a `TimekeepingPeriodLock`.
5. **`period_ownership_fence_ready`**: Confirms `TimekeepingPeriodOwnershipFence` (p3.16) is installed, active for the company, pinned to `native_effective_on`, in `state == "native_active"`, with integer `activation_generation >= 1`. Fails closed if absent, unconfigured, mismatched, or in `legacy_only` / `activating_native` / `rolling_back_to_legacy`.
6. **`unique_payment_owners`**: Inspects all pending obligations:
   - Open/draft/calculated/approved non-voided `PayPeriod`s (`pay_period:<id>`),
   - Unissued, prepared, **and printed-but-undelivered** paper-check `PayrollItem`s (`payroll_item_check:<id>`, every non-voided positive-net paper check where `check_status != "delivered"`),
   - Pending, unprinted, prepared, **and printed-but-unpaid** active `NonEmployeeCheck`s (`non_employee_check:<id>`, `paid_at: nil`),
   - Undelivered `PayrollLateCorrectionDisposition`s (`late_correction_disposition:<id>`),
   - Unresolved `TimeTrackingLateHoursRun`s (`late_hours_run:<id>`).
   Tracks explicit `paying_paths` without deduplicating distinct target pay periods under the same owner label and requires **`paying_path_count == 1`** on every obligation (`unowned_count == 0` and `doubly_owned_count == 0`).

---

## Step 2: Savepoint-Isolated Boundary Rehearsal

Run the boundary rehearsal in an isolated non-production or validated `DEPLOYMENT_ENV=rehearsal` environment with `CONNECTED_PAYROLL_MODE=paused`, capturing the sealed `ActivationEvidencePacket` JSON to a file:

```bash
cd api && CONNECTED_PAYROLL_MODE=paused bin/rails timekeeping_cutover:rehearse_boundary \
  COMPANY_ID=123 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  PAYROLL_SHA=<40-hex-payroll-sha> \
  EXTERNAL_SHA=<40-hex-aire-sha> \
  SHADOW_SHA256=<64-hex-p318-shadow-sha256> \
  SHADOW_REPORT_PATH=/path/to/p318_shadow_report.json \
  > activation_evidence_company_123.json
```

#### Pre-Cutover Simulated Boundary Clock (`REHEARSAL_CLOCK_AT`)

When rehearsing a future cutover date (for example running an integrated December rehearsal for `NATIVE_EFFECTIVE_ON=2027-01-01`), pass `REHEARSAL_CLOCK_AT` with an ISO-8601 timestamp on or after `NATIVE_EFFECTIVE_ON` in `Pacific/Guam`:

```bash
cd api && CONNECTED_PAYROLL_MODE=paused bin/rails timekeeping_cutover:rehearse_boundary \
  COMPANY_ID=123 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  REHEARSAL_CLOCK_AT=2027-01-01T00:05:00+10:00 \
  PAYROLL_SHA=<40-hex-payroll-sha> \
  EXTERNAL_SHA=<40-hex-aire-sha> \
  SHADOW_SHA256=<64-hex-p318-shadow-sha256> \
  SHADOW_REPORT_PATH=/path/to/p318_shadow_report.json \
  > activation_evidence_company_123.json
```

**Rehearsal-only clock guardrails:**
- `REHEARSAL_CLOCK_AT` is strictly permitted on `timekeeping_cutover:rehearse_boundary` after environment isolation passes (refused in non-isolated production and explicitly refused on `timekeeping_cutover:preflight_activation`).
- Input timestamps are normalized to exact whole-second UTC (requiring valid calendar dates, `00..23` hours, `00..59` minutes/seconds, and `00..23`/`00..59` timezone offsets) so the evaluated rehearsal instant matches `rehearsal_proof.simulated_clock_at_utc` with zero sub-second discrepancy.
- Read-only readiness checks (`evaluate`) always run at real wall-clock time before entering the savepoint, and `recorded_at_utc` on the sealed `ActivationEvidencePacket` always records the real wall-clock UTC timestamp.
- Simulated time is threaded explicitly via scoped `now:` arguments inside the rolled-back database savepoint — never by globally monkey-patching Ruby's `Time`, `Date`, or `DateTime` — so concurrent threads and process-wide clocks always observe real wall-clock time. Kiosk device expiry (`expires_at > rehearsal_time`) and worker credential lock state (`cred.locked?(rehearsal_time)`) are evaluated against the exact simulated boundary instant so devices expiring before `NATIVE_EFFECTIVE_ON` fail honestly (`no_usable_paired_kiosk_devices`).
- The sealed packet transparently records `rehearsal_proof.clock_mode` (`"simulated_boundary_clock"` vs `"live_wall_clock"`) and `rehearsal_proof.simulated_clock_at_utc`, and `ActivationEvidencePacket.verify!` reconciles `phone_and_kiosk_boundary_acceptance` work dates against `simulated_clock_at_utc` in `Pacific/Guam`.
- **A live wall-clock preflight (`timekeeping_cutover:preflight_activation` without `REHEARSAL_CLOCK_AT`) is still mandatory at actual activation time.**

The rehearsal executes inside `ActiveRecord::Base.transaction(requires_new: true)` and unconditionally rolls back via `ActiveRecord::Rollback`, exercising genuine Payroll services across six scenarios:

1. **`phone_and_kiosk_boundary_acceptance`**: Verifies `ModuleSwitch` eligibility and exercises the genuine `Timekeeping::PhoneClock#clock_in!` / `#clock_out!` and `Timekeeping::Kiosk#clock_in!` / `#clock_out!` services at `>= native_effective_on` (including duplicate-key replay and conflicting-payload `409`). Fails closed if phone clock is not enabled for the company or the boundary date has not been reached.
2. **`retired_external_path_refusal`**: Exercises genuine `Timekeeping::PeriodOwnershipFence.require_external_writable!` for a `>= native_effective_on` period (`409` / `period_owned_by_native_timekeeping`), a boundary-spanning period (`409`), and a `< native_effective_on` legacy period (allowed), with zero external writes. Reports `status: "blocked_pending_p3_16_fence"` when p3.16 is absent or not `native_active`.
3. **`delayed_external_event_recovery`**:
   - Delayed `>= native_effective_on` external finalizer event is rejected fail-closed by `Timekeeping::PeriodOwnershipFence.require_external_writable!` (`409` / `period_owned_by_native_timekeeping`) with zero payroll mutation (or reports `blocked_pending_p3_16_fence` when p3.16 is absent).
   - Delayed `< native_effective_on` last-legacy event exercises the genuine `AirePayrollEvents::Receiver#call` (first delivery `created: true`, duplicate delivery idempotent replay `created: false` with single row, mutated payload `409` `ConflictError`), or reports `blocked_no_active_aire_source` if no active AIRE source is configured.
4. **`duplicate_and_stale_request_fencing`**: Exercises genuine `Timekeeping::PeriodOwnershipFence::Transitions` for stale `expected_generation` (`409` / `stale_fence_generation`), duplicate `request_id` replay (`replayed: true`), and conflicting `request_id` reuse (`409`). Reports `status: "blocked_pending_p3_16_fence"` when p3.16 is absent or not `native_active`.
5. **`pending_obligations_invariant`**: Re-evaluates every pending obligation inside the savepoint after the rehearsal steps, confirming `paying_path_count == 1` across all obligations and verifying every pre-existing obligation retained its exact owner.
6. **`zero_persisted_side_effects`**: After savepoint rollback, compares `COUNT(*)`, `MAX(id)`, and full-row `MD5` digest across all 18 watched tables plus transaction depth, outbound mailer deliveries, and unauthorized enqueued jobs. Any mismatch raises `RehearsalPersistenceError` and fails closed.

---

## Step 3: Delayed-Event and Duplicate-Request Recovery Procedures

Use these procedures if delayed external callbacks or retried operator commands arrive during or after the cutover window:

### Delayed AIRE event for a `>= native_effective_on` period
- **Expected behavior:** Rejected fail-closed (`409` / `period_owned_by_native_timekeeping`) without creating an `AirePayrollEvent` or modifying `PayPeriod` / `PayrollItem` rows.
- **Operator action:** Do not bypass the ownership fence or manually import AIRE hours into a `>= native_effective_on` pay period. Confirm workers are clocking through Payroll phone/kiosk and re-run `preflight_activation` to confirm `unique_payment_owners` remains clean.

### Delayed AIRE event for the last `< native_effective_on` legacy period
- **Expected behavior:** Allowed under `legacy_last_payroll`. `AirePayrollEvents::Receiver` deduplicates strictly by `event_id` (`Idempotency-Key`) and canonical payload checksum (`TimeTracking::CanonicalPayload.checksum`).
- **Duplicate delivery (identical payload):** Safe no-op replay (`created: false`, zero duplicate queue dispatch, single `AirePayrollEvent` row).
- **Conflicting delivery (`409` / different contents or unknown/superseded calendar revision):** Do not overwrite or delete existing event evidence (`AirePayrollEvent` is append-only). Inspect the mismatch in AIRE vs the delivered `AirePayrollCalendarPublication`, resolve any late hours through the approved late-correction disposition path (`PayrollLateCorrectionDisposition` or `TimeTrackingLateHoursRun`), and verify `paying_path_count == 1` before issuing pay.

### Duplicate or stale activation requests
- **Duplicate request with identical `request_id` and `expected_generation`:** Replays the original transition safely (`replayed: true`) with no duplicate fence mutation.
- **Conflicting reuse of an existing `request_id` (`409`):** Stop. Confirm the exact pinned `PAYROLL_SHA`, `EXTERNAL_SHA`, `NATIVE_EFFECTIVE_ON`, and `SHADOW_SHA256` with the release owner before issuing a fresh `request_id`.
- **Stale generation (`409` / `stale_fence_generation`):** Refresh the current `TimekeepingPeriodOwnershipFence.activation_generation` before retrying; never force an older generation over a newer fence.

---

## Step 4: Sealed Evidence-Packet Verification and Acceptance

Before accepting the switch evidence and authorizing live boundary activation:

1. Verify the saved JSON packet is untampered, strict-schema-valid, and zero-PII:

```bash
cd api && PACKET_PATH=activation_evidence_company_123.json bin/rails runner '
  raw = File.read(ENV.fetch("PACKET_PATH"))
  packet = JSON.parse(raw)
  Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)
  abort("live_activation_ready is false") unless packet["live_activation_ready"] == true
  puts "VERIFIED packet_sha256=#{packet["packet_sha256"]} company_id=#{packet["company_id"]} native_effective_on=#{packet["native_effective_on"]}"
'
```

2. Confirm all acceptance criteria on the verified packet:
   - `contract` is `"cornerstone.timekeeping.boundary_activation_evidence"` and `contract_version` is `1`.
   - `live_activation_ready` is `true` (`verify!` refuses `live_activation_ready: true` if any readiness check failed, the p3.16 fence is missing or not `native_active`, `fence_mode` is not `"live_p3_16_fence"`, any rehearsal scenario failed or was blocked, or `savepoint_rolled_back` is not `true`).
   - `payroll_release_sha`, `external_release_sha`, `native_effective_on`, `business_timezone` (`"Pacific/Guam"`), and `shadow_report_sha256` match the live release ticket verbatim.
   - `recorded_at_utc` matches the real wall-clock execution time, and `rehearsal_proof.clock_mode` honestly reflects `"live_wall_clock"` or `"simulated_boundary_clock"` (with `rehearsal_proof.simulated_clock_at_utc` on or after `native_effective_on` in `Pacific/Guam` when simulated). When a pre-cutover rehearsal used `REHEARSAL_CLOCK_AT`, confirm a live wall-clock `timekeeping_cutover:preflight_activation` run also passes at actual activation time.
   - `payment_owners` lists every pending obligation with `paying_path_count == 1` (`legacy_last_payroll` or `native_payroll`).
   - `packet_sha256` matches `ActivationEvidencePacket.verify!(packet)` with zero PII or unknown-key violations.
3. Attach the verified zero-PII JSON packet and its `packet_sha256` to the cutover release record.

---

## Abort Rules

Do **not** activate live native clocking at `native_effective_on` if any of the following is true:
- Either rake task exits non-zero.
- `live_activation_ready` is `false`, `period_ownership_fence_ready.fence_state` is not `"native_active"`, or `rehearsal_proof.fence_mode` is not `"live_p3_16_fence"`.
- `ActivationEvidencePacket.verify!(packet)` raises `TamperError`, `PiiViolationError`, or `InvalidPacketError`.
- Any pending obligation has `paying_path_count != 1`, any pay period spans `native_effective_on`, or any native shift remains open.

Because p4.03 is strictly read-only for preflight and savepoint-isolated (and refused on live production) for rehearsal, aborting before activation leaves zero database mutations to roll back.
