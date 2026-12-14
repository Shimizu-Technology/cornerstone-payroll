# AIRE to Native Timekeeping: Clock-Boundary Activation Preflight, Rehearsal, and Sealed Evidence Packet

This runbook covers Phase 4 slice **p4.03 (#894)** for switching a company's timekeeping authority from AIRE (`aire-services`) to native Cornerstone Payroll phone and kiosk clocking at a single Pacific/Guam boundary date (`native_effective_on`).

Everything in p4.03 is **dark and read-only by default**:
- `timekeeping_cutover:preflight_activation` performs read-only queries only.
- `timekeeping_cutover:rehearse_boundary` runs inside a rolled-back database savepoint, asserts zero persisted row changes across all watched tables, and asserts zero outbound mail or job enqueues.
- Neither task modifies live company configuration, emits UI changes, or triggers notifications.
- All outputs are **zero-PII**: IDs, error/status codes, commit SHAs, SHA-256 digests, Guam dates, counts, and exact decimal strings only. Never paste worker names, emails, SSNs, bank details, or check memos into logs or tickets.

---

## Prerequisites & Pinned Inputs

Before running preflight or rehearsal, gather and pin all five required values. Blank or malformed values fail closed immediately:

| Env var | Requirement |
| --- | --- |
| `COMPANY_ID` | Positive integer ID of an active, operating, non-practice company. |
| `NATIVE_EFFECTIVE_ON` | Exact ISO-8601 Guam date (`YYYY-MM-DD`) when Payroll native timekeeping becomes authoritative. Must sit cleanly on a period boundary (zero pay periods with `start_date < native_effective_on && end_date >= native_effective_on`). |
| `PAYROLL_SHA` | 40-character lowercase hex Git commit SHA deployed for `cornerstone-payroll`. |
| `EXTERNAL_SHA` | 40-character lowercase hex Git commit SHA deployed for `aire-services`. |
| `SHADOW_SHA256` | 64-character lowercase hex SHA-256 digest of the cleared **p3.18** shadow comparison report with `unexplained_diff == 0`. |

Optional environment variables:
- `SHADOW_UNEXPLAINED_DIFF`: exact decimal string (defaults to `"0"`). Any non-zero value fails closed.
- `PAYMENT_OWNERS_JSON`: JSON object mapping standalone unlinked obligation IDs (for example `{"non_employee_check:42":"legacy_last_payroll"}`) to either `"legacy_last_payroll"` or `"native_payroll"`.

### p3.16 Fence Requirement (`TimekeepingPeriodOwnershipFence`)

Live activation requires the **p3.16** `TimekeepingPeriodOwnershipFence` model/table to be deployed and configured for `company_id` with `native_effective_on`.
- If `TimekeepingPeriodOwnershipFence` is not yet installed in the running build, `period_ownership_fence_ready` fails closed (`code: "period_ownership_fence_missing"`), `ready` / `live_activation_ready` is `false`, and both tasks exit non-zero.
- `rehearse_boundary` still runs all savepoint-isolated rehearsal checks under its fail-closed seam (`fence_mode: "simulated_fail_closed_seam"`) and outputs a tamper-sealed packet marked `"live_activation_ready": false` so operators can verify readiness before p3.16 is deployed.

---

## Step 1: Read-Only Activation Preflight

Run the strictly read-only preflight from `api/`:

```bash
cd api && bin/rails timekeeping_cutover:preflight_activation \
  COMPANY_ID=123 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  PAYROLL_SHA=<40-hex-payroll-sha> \
  EXTERNAL_SHA=<40-hex-aire-sha> \
  SHADOW_SHA256=<64-hex-p318-shadow-sha256>
```

Check `stderr` first to confirm `database_target` points to the expected database and host. `stdout` contains only the zero-PII JSON report.

### Readiness Gates Checked

Every named gate in `readiness_checks` must report `"passed": true` (exit code `0`) before proceeding to live activation:

1. **`release_and_date_pinning`**: Confirms the company is active, operating, and not a practice copy, and pins `payroll_release_sha`, `external_release_sha`, `native_effective_on` (`Pacific/Guam`), `shadow_report_sha256`, and `shadow_unexplained_diff == "0.0"`.
2. **`no_boundary_spanning_pay_periods`**: Confirms zero non-voided, non-parallel pay periods span `native_effective_on` (`start_date < native_effective_on && end_date >= native_effective_on`). If non-zero, adjust or close the listed `spanning_pay_period_ids` or move `native_effective_on` to a clean period start.
3. **`no_open_native_shifts`**: Confirms zero active (`working` or `on_break`) native shifts exist for the company. Close or recover every listed ID in `open_shift_ids` before switching.
4. **`phone_clock_and_kiosk_readiness`**: Confirms:
   - `timekeeping.phone_clock` `CompanyModuleSwitch` is open,
   - Employee portal is enabled for the company,
   - At least one active eligible phone-clock worker link exists,
   - At least one active `TimekeepingSite` exists,
   - At least one paired, unexpired `TimekeepingKioskDevice` bound to the open phone-clock switch exists on an active site,
   - At least one active `TimekeepingKioskWorkerCredential` assigned to an active site exists,
   - `native_effective_on` is not covered by a `TimekeepingPeriodLock`.
5. **`period_ownership_fence_ready`**: Confirms `TimekeepingPeriodOwnershipFence` (p3.16) is installed, active for the company, and pinned to `native_effective_on`. Fails closed if absent, unconfigured, or mismatched.
6. **`unique_payment_owners`**: Inspects all pending obligations:
   - Open/draft/calculated/approved non-voided `PayPeriod`s (`pay_period:<id>`),
   - Unissued paper-check `PayrollItem`s (`payroll_item_check:<id>`),
   - Unissued active `NonEmployeeCheck`s (`non_employee_check:<id>`),
   - Undelivered `PayrollLateCorrectionDisposition`s (`late_correction_disposition:<id>`),
   - Unresolved `TimeTrackingLateHoursRun`s (`late_hours_run:<id>`).
   Every obligation must resolve to **exactly one** payment owner (`legacy_last_payroll` or `native_payroll`), with `unowned_count == 0` and `doubly_owned_count == 0`. Resolve every ID listed in `unowned_obligation_ids` (for example, link a target pay period to a pending late-correction disposition or explicitly assign a standalone check) or `doubly_owned_obligation_ids` (remove conflicting native/external time evidence on the same period) before retrying.

---

## Step 2: Savepoint-Isolated Boundary Rehearsal

Run the boundary rehearsal and capture the sealed `ActivationEvidencePacket` JSON to a file:

```bash
cd api && bin/rails timekeeping_cutover:rehearse_boundary \
  COMPANY_ID=123 \
  NATIVE_EFFECTIVE_ON=2027-01-01 \
  PAYROLL_SHA=<40-hex-payroll-sha> \
  EXTERNAL_SHA=<40-hex-aire-sha> \
  SHADOW_SHA256=<64-hex-p318-shadow-sha256> \
  > activation_evidence_company_123.json
```

The rehearsal executes inside `ActiveRecord::Base.transaction(requires_new: true)` and unconditionally rolls back via `ActiveRecord::Rollback`, proving six deterministic scenarios:

1. **`phone_and_kiosk_boundary_acceptance`**: Verifies both a `"phone"` clock-in and a `"kiosk"` clock-in on `work_date == native_effective_on` (Pacific/Guam) satisfy all Payroll model, RLS, and PostgreSQL constraints (`201`), including phone duplicate-key replay and conflicting-payload refusal.
2. **`retired_external_path_refusal`**: Verifies external time punches on `native_effective_on`, new external period writes (`>= native_effective_on`), and boundary-spanning writes (`(native_effective_on - 1)..native_effective_on`) are declined with `409` and `period_owned_by_native_timekeeping`, with zero external rows created.
3. **`delayed_external_event_recovery`**:
   - Delayed `payroll_batch.finalized` event for a `>= native_effective_on` period is rejected fail-closed (`409` / `period_owned_by_native_timekeeping`) with zero `AirePayrollEvent` or `PayrollItem` mutation.
   - Delayed `payroll_batch.finalized` event for a `< native_effective_on` last-legacy period remains allowed (`legacy_last_payroll`), replays idempotently by `event_id` / `Idempotency-Key` with identical canonical checksum, and refuses a mutated payload with `409`.
4. **`duplicate_and_stale_request_fencing`**: Verifies duplicate activation/finalization requests with the same idempotency key and payload replay safely (`200`, `replayed: true`), conflicting payloads on the same key fail closed (`409` / `idempotency_key_conflict`), and stale fence generations fail closed (`409` / `stale_fence_generation`).
5. **`pending_obligations_invariant`**: Re-evaluates every pending obligation inside the savepoint after the boundary punches and delayed legacy event run, confirming zero unowned or doubly-owned items and verifying every pre-existing obligation retained its exact owner.
6. **`zero_persisted_side_effects`**: After savepoint rollback, compares row counts and `MAX(id)` across all 15 watched tables plus outbound mailer deliveries and enqueued jobs against the pre-rehearsal snapshot. Any diff raises `RehearsalPersistenceError` and fails closed.

---

## Step 3: Delayed-Event and Duplicate-Request Recovery Procedures

Use these procedures if delayed external callbacks or retried operator commands arrive during or after the cutover window:

### Delayed AIRE event for a `>= native_effective_on` period
- **Expected behavior:** Rejected fail-closed (`409` / `period_owned_by_native_timekeeping`) without creating an `AirePayrollEvent` or modifying `PayPeriod` / `PayrollItem` rows.
- **Operator action:** Do not bypass the ownership fence or manually import AIRE hours into a `>= native_effective_on` pay period. Confirm workers are clocking through Payroll phone/kiosk and re-run `preflight_activation` to confirm `unique_payment_owners` remains clean.

### Delayed AIRE event for the last `< native_effective_on` legacy period
- **Expected behavior:** Allowed under `legacy_last_payroll`. `AirePayrollEvents::Receiver` deduplicates strictly by `event_id` (`Idempotency-Key`) and canonical payload checksum (`TimeTracking::CanonicalPayload.checksum`).
- **Duplicate delivery (identical payload):** Safe no-op replay (`created: false`, zero duplicate queue dispatch, single `AirePayrollEvent` row).
- **Conflicting delivery (`409` / different contents or unknown/superseded calendar revision):** Do not overwrite or delete existing event evidence (`AirePayrollEvent` is append-only). Inspect the mismatch in AIRE vs the delivered `AirePayrollCalendarPublication`, resolve any late hours through the approved late-correction disposition path (`PayrollLateCorrectionDisposition` or `TimeTrackingLateHoursRun`), and verify a single payment owner before issuing pay.

### Duplicate or stale activation requests
- **Duplicate request with identical idempotency key and payload:** Replays the original receipt safely (`200`, `replayed: true`) with no duplicate fence creation.
- **Conflicting payload on an existing idempotency key (`409` / `idempotency_key_conflict`):** Stop. Confirm the exact pinned `PAYROLL_SHA`, `EXTERNAL_SHA`, `NATIVE_EFFECTIVE_ON`, and `SHADOW_SHA256` with the release owner before minting a new idempotency key.
- **Stale generation (`409` / `stale_fence_generation`):** Refresh the current `TimekeepingPeriodOwnershipFence` generation before retrying; never force an older generation over a newer fence.

---

## Step 4: Sealed Evidence-Packet Verification and Acceptance

Before accepting the switch evidence and authorizing live boundary activation:

1. Verify the saved JSON packet is untampered, contract-valid, and zero-PII:

```bash
cd api && bin/rails runner '
  raw = File.read(ENV.fetch("PACKET_PATH"))
  packet = JSON.parse(raw)
  Timekeeping::Cutover::ActivationEvidencePacket.verify!(packet)
  abort("live_activation_ready is false") unless packet["live_activation_ready"] == true
  puts "VERIFIED packet_sha256=#{packet["packet_sha256"]} company_id=#{packet["company_id"]} native_effective_on=#{packet["native_effective_on"]}"
' PACKET_PATH=activation_evidence_company_123.json
```

2. Confirm all acceptance criteria on the verified packet:
   - `contract` is `"cornerstone.timekeeping.boundary_activation_evidence"` and `contract_version` is `1`.
   - `live_activation_ready` is `true` (every gate in `readiness_checks` passed, including `period_ownership_fence_ready`, and `rehearsal_proof.passed` is `true`).
   - `payroll_release_sha`, `external_release_sha`, `native_effective_on`, `business_timezone` (`"Pacific/Guam"`), and `shadow_report_sha256` match the live release ticket verbatim.
   - `rehearsal_proof.fence_mode` is `"live_p3_16_fence"` and `rehearsal_proof.savepoint_rolled_back` is `true`.
   - `payment_owners` lists every pending obligation with a unique owner (`legacy_last_payroll` or `native_payroll`).
   - `packet_sha256` matches `ActivationEvidencePacket.verify!(packet)` with zero PII violations.
3. Attach the verified zero-PII JSON packet and its `packet_sha256` to the cutover release record.

---

## Abort Rules

Do **not** activate live native clocking at `native_effective_on` if any of the following is true:
- Either rake task exits non-zero.
- `live_activation_ready` is `false` or `rehearsal_proof.fence_mode` is not `"live_p3_16_fence"`.
- `ActivationEvidencePacket.verify!(packet)` raises `TamperError`, `PiiViolationError`, or `InvalidPacketError`.
- Any pending obligation is unowned or doubly owned, any pay period spans `native_effective_on`, or any native shift remains open.

Because p4.03 is strictly read-only and savepoint-isolated, aborting before activation leaves zero database mutations to roll back.
