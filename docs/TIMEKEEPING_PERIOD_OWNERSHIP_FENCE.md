# Dated period ownership fence (v1)

Phase 3 slice `p3.16`, issue #889 (Payroll side). This is how a company hands its pay periods from the legacy external time source (AIRE) to native Payroll timekeeping on a date, with **neither** writer able to claim a period the other owns, even if the handoff stops halfway. The companion `aire-services` change implements the external half of this contract and must match the JSON below exactly.

The feature is dark. Every endpoint returns 404 unless the company is open to it and has `timekeeping.phone_clock` and `timekeeping.cutoff_controls` switched on. Open means a live demo company, or an active real company running live payroll while the environment variable `PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED` is `true` (the same name and meaning `aire-services` uses). Unset or anything else keeps every real company dark; only an approved cutover or an isolated rehearsal sets it. Practice copies and inactive organizations are never open. A company with no fence row is unchanged: every guard returns before it looks at anything else.

The one exception is the single-clock case below: `GET` (show and inventory) and `begin_activation` also open for an open company whose active external time source keeps Phone clock off.

## Single clock (Phone clock switch)

`ModuleSwitch.single_clock_conflict?` keeps Phone clock off while a company has an active external time source, so workers can't clock in two systems. A fence bound to that source is the one way past it:

| Company | Phone clock may turn on |
|---|---|
| No active external source | yes |
| Active source, no fence row | no (unfenced overlap) |
| Active source, fence row not bound to it, or a second active source the fence doesn't bind | no |
| Every active source bound by the fence, in any state | yes: each work date has exactly one writer (table above) |

The AIRE to native handoff therefore runs in this order: `begin_activation` with Phone clock off (it runs under the Organization, Company `FOR NO KEY UPDATE` and Phone clock family advisory locks, so a concurrent turn-on waits and then sees the bound fence), then turn on Phone clock and cutoff controls (native dates stay closed while `activating_native`), then `complete_activation`. Every other step needs both switches on. Fence rows are never deleted, and a source can't be connected or reactivated while Phone clock is on, so the bound set can't grow behind the check.

## Ownership by date

A company's fence has one `native_effective_on` (a Guam date). Ownership follows pay-period **work dates**, never the pay date:

| Period | Owner |
|---|---|
| `end_date < native_effective_on` | legacy (external source) |
| `start_date >= native_effective_on` | native Payroll timekeeping |
| `start_date < native_effective_on <= end_date` | `boundary_overlap`: refused by every writer (fail closed) |

`Timekeeping::PeriodOwnershipFence.ownership_for(company:, period:)` / `(company:, work_date:)` returns `:unconfigured`, `:legacy`, `:native` or `:boundary_overlap`. Beginning an activation is refused while any non-voided pay period spans the date (`boundary_overlaps_pay_period`), and the date must be today or later. For an `aire_services` source it must be the 1st or 16th.

## State machine

```
legacy_only ──begin_activation──▶ activating_native ──complete_activation──▶ native_active
                                       │                                          │
                                       └──────────── begin_rollback ◀─────────────┘
                                                          ▼
                              rolling_back_to_legacy ──complete_rollback──▶ legacy_only
```

`activation_generation` rises by exactly one on every `begin_*` step and never otherwise. The database enforces the transitions, the generation rule, a fixed effective date outside `legacy_only`, and the proof columns `native_active` needs (a trigger plus check constraints), not only application code.

| State | Native writes (phone, kiosk incl. backdated deliveries and undo, staff-assisted entries, time-only entries, work lines incl. reviewer corrections and approvals, cutoff, hours preview and projection, Payroll time apply) | External writes (calendar, import, finalizer, batch) |
|---|---|---|
| no fence row | untouched | untouched |
| `legacy_only` | closed for every date and period | open |
| `activating_native` | closed for every date and period | closed for periods `>= native_effective_on` and boundary periods; open for legacy periods |
| `native_active` | open only for dates `>= native_effective_on` and native periods; closed for legacy dates/periods and boundary periods | closed for periods `>= native_effective_on` and boundary periods; **open for legacy periods** |
| `rolling_back_to_legacy` | closed for every date and period **except** clock-outs/break ends (`kind: :close`) on dates `>= native_effective_on` and native periods, so open native shifts can drain | closed for periods `>= native_effective_on` and boundary periods; open for legacy periods |

Once a fence row exists, legacy dates and periods (`< native_effective_on`) belong exclusively to the external writer in every state: the native writer is refused them even in `legacy_only` and `activating_native`, so the two writers never share a date. Close every open native shift before beginning an activation; once it begins, native closes on dates before the boundary are no longer accepted.

An interrupted activation, even one that saw no native punches, is durably recorded as `activating_native`: both writers stay closed until `complete_activation` verifies the external fence or a verified rollback runs.

Named legacy-period actions stay available for periods before the boundary in every state: closing the last legacy period, legacy cutoff and finalizer completion, delayed legacy deliveries and receipts, import preview/apply/reconcile, exact-line and financial corrections, late-hours claims and payment attestation resolution. Financial correction and payment attestation resolution act on issued payroll and never claim a period for an external writer, so they are not fenced.

## Admin API

Firm admins only (`super_admin`, `org_admin`, `admin`). A time supervisor, manager, accountant, employee, View As grant or Sign in as (`act`) session gets `403`; a company that is not dark-open gets `404`. Every response, including errors, carries `Cache-Control: private, no-store`. Every transition writes an append-only `timekeeping_period_ownership_fence_events` row and an `AuditLog` row, including refusals and stale retries.

| Method and path (under `/api/v1/admin`) | Purpose |
|---|---|
| `GET timekeeping_period_ownership_fence` | State, proof timestamps, last 20 events, and the `external_fence_request` while `activating_native` |
| `GET timekeeping_period_ownership_fence/inventory` | Native in-flight counts, precreated native drafts, boundary-spanning periods |
| `POST .../begin_activation` | `legacy_only` → `activating_native` |
| `POST .../complete_activation` | `activating_native` → `native_active` |
| `POST .../begin_rollback` | `activating_native` or `native_active` → `rolling_back_to_legacy` |
| `POST .../complete_rollback` | `rolling_back_to_legacy` → `legacy_only` |

Every POST sends `request_id` (UUID), `expected_generation` (the generation the caller last saw; `0` when there is no fence) and `reason` (1-500 characters). A repeated `request_id` replays the recorded result (`X-Idempotent-Replay: true`); reusing it for another step is `409 request_reused`. A caller on a stale generation gets `409 stale_fence_generation` and the refusal is recorded, so a delayed retry can never reopen a fenced writer. A replayed refusal carries `X-Idempotent-Replay: true` too, and a stale refusal is bound to the step that submitted it, so its id reused for another step is `request_reused`. Every refusal once a fence exists is recorded as an event and an `AuditLog` row, including ones decided before the proof is read: a completion on the wrong state, a changed active source, or a pay period that now spans the date. Each transition answers with the fence snapshot it produced, so `fence` and `external_release` always describe the same generation.

`complete_activation` refuses with `409 boundary_overlaps_pay_period` while any non-voided pay period spans `native_effective_on`, even one created while activating, so no period ends up owned by neither writer.

**Aborting an interrupted activation.** `show`, `inventory`, `begin_rollback` and `complete_rollback` stay open with Phone clock or cutoff controls off while the fence is `activating_native`, or `rolling_back_to_legacy` from an activation that never completed. That way an operator is never stranded, for example while the client's kiosk wording waits for approval. The drain checks still apply. A handoff that reached `native_active` still needs both switches to roll back.

`begin_activation` also sends `native_effective_on` (`YYYY-MM-DD`) and may send `time_tracking_source_id`. It binds the company's active time tracking source (if any), mints a `fence_nonce`, raises the generation, and answers `201` with:

```json
"external_fence_request": {
  "contract_version": 1,
  "direction": "activate_native",
  "source_key": "aire_services",
  "source_connection_uuid": "<time_tracking_sources.connection_uuid>",
  "native_effective_on": "2026-12-16",
  "activation_generation": 1,
  "fence_nonce": "<32 hex>",
  "required_in_flight_categories": ["open_shifts", "pending_finalizers", "in_flight_batches", "in_flight_imports", "undelivered_calendar_publications", "precreated_drafts"],
  "external_proof_required": true
}
```

## Handshake: activation (external side proves, Payroll verifies)

1. Payroll `begin_activation` → `activating_native`. Native clock writes are already closed for every date (see the state table).
2. The external service fences every new write for `work_date >= native_effective_on` for this `activation_generation` and `fence_nonce`, then drains or accounts for every in-flight write.
3. The operator (or the external service through the operator) sends `complete_activation` with `external_fence_verification` (below). A company with **no** active time tracking source has nothing to fence on that side and sends none.

```json
{
  "contract_version": 1,
  "direction": "activate_native",
  "source_key": "aire_services",
  "source_connection_uuid": "<same uuid Payroll sent>",
  "native_effective_on": "2026-12-16",
  "activation_generation": 1,
  "fence_nonce": "<same nonce Payroll sent>",
  "external_writes_fenced": true,
  "fenced_from_work_date": "2026-12-16",
  "fenced_at": "2026-12-10T09:01:00Z",
  "accounted_at": "2026-12-10T09:01:30Z",
  "in_flight": {
    "open_shifts":                       { "observed": 0, "accounted": 0 },
    "pending_finalizers":                { "observed": 1, "accounted": 1 },
    "in_flight_batches":                 { "observed": 0, "accounted": 0 },
    "in_flight_imports":                 { "observed": 0, "accounted": 0 },
    "undelivered_calendar_publications": { "observed": 0, "accounted": 0 },
    "precreated_drafts":                 { "observed": 2, "accounted": 2 }
  },
  "checksum": "<sha256 hex of the canonical JSON of this object without checksum and signature>",
  "signature": "<HMAC-SHA256 hex of the checksum, key = the source shared secret>"
}
```

- `checksum` is `SHA256(JSON.generate(canonicalize(payload)))` as lowercase hex, computed over the payload without `checksum` and `signature`. `JSON.generate` is compact (no whitespace between tokens), and `canonicalize` sorts object keys lexicographically at every depth (the same `TimeTracking::CanonicalPayload.checksum` Payroll already uses for calendar publications). `observed` and `accounted` must be JSON integers (not strings or floats).
- `signature` is `HMAC-SHA256(key = the source shared secret, message = the UTF-8 bytes of the 64-character lowercase hex checksum string)`, encoded as lowercase hex. The message is the hex text, not the 32 raw digest bytes, and not the JSON body.
- `accounted` must equal `observed` for **every** category; each category must be present. An item is accounted for when it was drained, cancelled, or (for `precreated_drafts`) pinned so nothing external can claim it. All zeros is a valid proof, including after an interrupted activation with no observed punches.
- `fenced_at` and `accounted_at` are ISO 8601 and not in the future (5 minutes of skew allowed).
- `signature` is required; a source without a shared secret cannot be verified and is refused (`external_proof_unverifiable`).

Payroll also requires zero open native shifts. `begin_activation` itself rejects `409 native_in_flight_unaccounted` (details `native_in_flight.open_shifts`) if any native shift is open, before it creates or changes the fence row, so the worker can clock out and the operator can retry cleanly; `complete_activation` re-checks as defense in depth. Every handoff step takes the Company row `FOR NO KEY UPDATE`, which waits for a concurrent phone clock or kiosk `clock_in!` (they hold `FOR SHARE`), so a first fence row cannot be created while a clock-in is deciding there is no fence. On success the fence becomes `native_active` and records `external_fenced_at`, `external_fence_checksum`, `external_in_flight_accounted_at`, `native_in_flight_accounted_at` and `activated_at`.

| Refusal (state stays `activating_native`, recorded as `activation_refused`) | Code | Status |
|---|---|---|
| No proof sent for a company with a source | `external_proof_missing` | 422 |
| Wrong version/direction, missing checksum, bad times | `external_proof_invalid` | 422 |
| Proof for an **earlier** generation | `stale_fence_generation` | 409 |
| Different date, nonce, source key/uuid, or a **later** generation | `external_proof_mismatch` | 422 |
| `external_writes_fenced` false or `fenced_from_work_date` differs | `external_writes_not_fenced` | 422 |
| Missing category, or `accounted != observed` | `external_in_flight_unaccounted` | 422 |
| Checksum does not match the contents | `external_proof_checksum_invalid` | 422 |
| Source has no shared secret | `external_proof_unverifiable` | 422 |
| Missing or wrong signature | `external_proof_signature_invalid` | 422 |
| Open native shift | `native_in_flight_unaccounted` | 409 |
| Active source added or removed since `begin_activation` | `external_source_changed` | 409 |

## Handshake: rollback (Payroll verifies the native writer, then releases the external one)

1. `begin_rollback` → `rolling_back_to_legacy` (generation + 1, new `fence_nonce`). New native opens are closed; open shifts on dates `>= native_effective_on` may still be closed.
2. `complete_rollback` requires `0` unhandled native writes: no open native shift, no uncommitted (non-voided, including uncommitted correction runs) pay period on or after the date that holds a native shift, and no completed native shift (clocked in or out on or after the date) that no non-voided pay period covers at all (so a shift with no `PayPeriod` row yet still blocks; shifts inside an uncommitted period are counted by that period) (`native_in_flight_unaccounted`, 409, otherwise; recorded as `rollback_refused`). The counts are reported as `open_shifts`, `unclosed_native_periods` and `uncovered_native_shifts`.
3. On success the fence returns to `legacy_only`, and the response carries `external_release`. The external service reopens its writer for dates `>= native_effective_on` only after verifying it:

```json
{
  "contract_version": 1,
  "direction": "release_external",
  "source_key": "aire_services",
  "source_connection_uuid": "<uuid>",
  "native_effective_on": "2026-12-16",
  "activation_generation": 2,
  "fence_nonce": "<32 hex>",
  "native_writer_fenced": true,
  "native_fenced_at": "2026-12-12T09:00:00Z",
  "native_in_flight": { "open_shifts": 0, "unclosed_native_periods": 0, "uncovered_native_shifts": 0 },
  "released_at": "2026-12-12T09:05:00Z",
  "checksum": "<sha256 hex, same canonicalisation>",
  "signature": "<HMAC-SHA256 hex of the checksum with the source shared secret; omitted when the source has none>"
}
```

- `checksum` and `signature` use exactly the same rules as the activation proof above (compact `JSON.generate`, recursively sorted keys, lowercase hex SHA-256; HMAC-SHA256 over the UTF-8 bytes of the lowercase hex checksum string, lowercase hex output). `signature` is omitted when the source has no shared secret.
- `source_key` and `source_connection_uuid` are JSON `null` (present, not omitted) when no external source is bound to the handshake.
- A replayed `complete_rollback` request returns the release only while the fence is still `legacy_only` at the generation that request completed. Once a later activation has started (any later generation or state), the replay returns the recorded event with no release, so a release is never signed for a newer generation.

The external service must ignore a release whose `activation_generation` is not newer than the last one it applied.

## What each writer does

| Writer | Refusal |
|---|---|
| `AirePayrollCalendar::Publisher`, `CutoffChange`, `Delivery` (a queued delivery is stopped for good, status `fenced`), `retry_delivery` (the calendar controller refuses to re-queue a fenced publication) | `period_owned_by_native_timekeeping`, 409 |
| `TimeTracking::ImportPreviewService`, `BatchImportPreviewService`, `ApplyImportService`, `ReconcileCommittedImportService`, `ExactLineCorrectionService`, `LateHoursRunService` (new claims, and retries/resumes before a claim is sent), `AirePayrollEvents::Receiver` (delayed finalizer; the fence check shares the transaction that stores the event), `AirePayrollEvents::Verifier` (a fenced event is rejected for good, status `fenced`, before and after the batch fetch), the cockpit `finalize` and settlement routing (a native-owned period is neither offered nor accepted as a destination) | `period_owned_by_native_timekeeping`, 409 |
| Phone clock (clock in/out, breaks, exceptions, manual recovery) and site kiosk; a write to an existing shift also checks the shift's Guam clock-in date, so an overnight shift that started on a date native does not own is refused | `period_ownership_fence_blocked`, 409 |
| `Timekeeping::ShiftReview#correct_shift!` (the shift's current and corrected Guam dates must all be native-owned) | `period_ownership_fence_blocked`, 409 |
| `Timekeeping::CutoffControl`, native hours projection (`POST native_hours_preview`) | `period_ownership_fence_blocked`, 409 |

A precreated Payroll draft for a native-owned period cannot be claimed by an external calendar, import, finalizer or batch: the fence decides by dates, so the draft's existence changes nothing.

Import preview, batch preview and exact-line correction confirm re-check inside their own write transaction (the exact-line check after the User lock), because the first check holds no lock across the external fetch. Authorization always comes before the fence check, so a caller who may not act sees `403`, never fence state.

Writers take the fence row `FOR SHARE` inside their own transaction; transitions take it `FOR UPDATE` under the Organization → Company → switch lock chain. The AIRE finalizer receiver also takes Organization and Company `FOR SHARE` first, so it serializes with the Company `FOR NO KEY UPDATE` a first `begin_activation` holds while no fence row exists yet. Payroll time apply and the hours preview also follow dated ownership: under `native_active` only periods starting on or after `native_effective_on` pay. Rollback inventory counts every effective worked date of a shift (raw clock-in and clock-out dates and its latest correction), so an overnight shift can't slip between periods. Only a committed period, or a native-owned one (counted as unclosed while uncommitted), covers native time; an uncommitted period starting before the date never does. The rollback release instant is stored on the completion event, so a replay returns a byte-identical release. Hours projection reads the whole workweek for overtime but writes or supersedes native day records only for dates on or after `native_effective_on`. A shift correction checks the shift's raw and latest corrected dates as well as the new ones. The AIRE event verifier (both transactions) and committed-import reconciliation also take Organization and Company `FOR SHARE` first, like the receiver. A transition therefore waits for in-flight writes, and a write that starts afterwards sees the new state. The row keeps fencing if a switch is later turned off.

## Storage

| Table | Rows | Changes |
|---|---|---|
| `timekeeping_period_ownership_fences` | One per company | State machine above; never deleted or truncated |
| `timekeeping_period_ownership_fence_events` | One per transition, refusal and stale retry (`request_id` unique per company) | Append-only |

Both carry `company_id NOT NULL`, forced company RLS, composite tenant keys, and are registered in `api/lib/rls_tables.rb` and `api/lib/database_integrity.rb`. Migration `20261215090000` runs without a DDL transaction: the tables, guards and policies in one brief step under a 5s `lock_timeout`, and each foreign key to an existing table added `NOT VALID` and validated in its own step. It reverses cleanly while empty and refuses to roll back once any fence or event exists, even with RLS forced and no company scope. Roll back application code instead.

## Rollout notes

- The operator procedure (order of steps, retries, release handling, logging) and the late legacy work that runs through `LegacyContinuityGuard` while a fence is `native_active` are in [runbooks/AIRE_CUTOVER_CONTINUITY.md](runbooks/AIRE_CUTOVER_CONTINUITY.md).

- Demo companies cannot hold a time tracking source (a database guard), so on the dark-gated companies the external half is a company-has-no-source handshake today. The source-bound proof path above is implemented and tested for companies that graduate.
- Harbor Finch Demo (#14) is the intended first company to run this handshake.
