# External workforce history snapshot (v1)

Phase 3 slice `p3.12`, issue #885. This is how Payroll keeps AIRE's workforce history as original, checksummed evidence and how operators map AIRE workers to Payroll employees. Converting that history into Payroll time, schedules and leave is `p3.13`; this slice only stores and maps.

The feature is dark. Every endpoint and the admin page return 404 unless the company is a demo company with the phone clock (`timekeeping.phone_clock`) switched on, or an active real company running live payroll that is in its AIRE cutover: either its AIRE source (`aire_services`) is still active (import and verify before cutover), or the phone clock and cutoff notices (`timekeeping.cutoff_controls`) are both on (mapping after cutover). A real company with only the phone clock on, and practice copies, stay at 404.

## What is stored

| Table | One row per | Changes allowed |
|---|---|---|
| `external_workforce_snapshots` | Import run, keyed by `(company_id, source_system, snapshot_key)` | Status only: `in_progress` → `completed` → `verified`, or `in_progress` → `failed` → `in_progress` (retry). Identity and manifest never change. Never deleted. |
| `external_workforce_snapshot_records` | Source record: `source_system`, `record_type`, `source_id`, exact canonical JSON bytes, `payload_sha256`, byte size and chunk | None. Append-only. A row can be added only while its snapshot is `in_progress`. |
| `external_workforce_identity_mappings` | AIRE worker (current or former), keyed by `(company_id, source_system, source_worker_id)` | Operator decisions and login-link checks. Never deleted. An operator decision can never become a system proposal again. |

All three tables carry `company_id`, have company row-level security, are registered in `api/lib/rls_tables.rb`, and have their triggers in the integrity snapshot (`api/lib/database_integrity.rb`). The database itself checks that `payload_sha256 = sha256(canonical_payload)` and `payload_bytesize = octet_length(canonical_payload)` for every record, and that `manifest_sha256` matches the stored manifest.

Rolling back either migration is refused once any snapshot, record or mapping exists. Roll back application code instead.

## Bundle format

A bundle is a directory that holds `manifest.json` and the chunk files it lists. AIRE (or an export script run against AIRE) produces it; Payroll never connects to AIRE's database.

### manifest.json

```json
{
  "contract": "cornerstone.external_workforce_snapshot",
  "contract_version": 1,
  "source_system": "aire",
  "snapshot_key": "aire-full-2026-12-07",
  "exported_at": "2026-12-07T09:00:00Z",
  "source_instance": "aire-production",
  "source_revision": "0123abcd",
  "record_counts": { "worker": 42, "time_entry": 18210 },
  "record_total": 18252,
  "bundle_sha256": "<64 lowercase hex>",
  "chunks": [
    { "index": 0, "path": "chunk-0000.json", "record_count": 5000 }
  ]
}
```

- `snapshot_key`: 3–120 characters of letters, numbers, `.`, `_`, `:` or `-`. It names one export. A retry must send the same manifest; a new export needs a new key.
- `source_instance` and `source_revision` are optional, up to 200 characters each.
- `record_counts` maps record types (below) to counts, and `record_total` is their sum. The chunk `record_count` values add up to the same total.
- Chunk `index` values run 0, 1, 2, … in order. `path` is a plain `.json` file name in the bundle directory.
- No other fields are allowed.

### Chunk file

```json
{
  "chunk_index": 0,
  "records": [
    {
      "record_type": "worker",
      "source_id": "17",
      "payload_sha256": "<sha256 of the canonical payload>",
      "payload": { "id": 17, "first_name": "Ana", "last_name": "Cruz", "email": "ana@example.test", "is_active": true, "terminated_at": null, "payroll_integration_uuid": "…", "clerk_id": "user_…" }
    }
  ]
}
```

- `source_id` is the AIRE row's `id` as a string, and `payload.id` must equal it.
- `payload` is the AIRE row as a JSON object: every column, with timestamps as ISO 8601 strings. Each `(record_type, source_id)` appears once in the whole bundle.
- Decimal columns (`hours`, `numeric(…)` amounts) must be strings with their exact digits, for example `"7.75"`. A JSON number with a fraction is refused so nothing is rounded.
- Each record's `payload_sha256` must match the checksum Payroll computes. A mismatch stops the import.

### Canonical JSON and checksums

The canonical form of a payload is what Ruby's `JSON.generate` (json 2.x defaults) writes after sorting every object's keys by their UTF-8 bytes, recursively:

- no whitespace between tokens;
- strings are UTF-8; only `"`, `\` and control characters are escaped (`\b \f \n \r \t`, others as `\u00XX` in lowercase hex); `/` and non-ASCII characters are written as-is;
- integers, `true`, `false` and `null` as JSON literals; arrays keep their order.

`payload_sha256` is the SHA-256 of those exact bytes, in lowercase hex. Payroll stores the canonical bytes, so retrieving a record returns exactly what was hashed.

`bundle_sha256` covers the whole inventory regardless of how it was split into chunks. Sort all records by `record_type`, then `source_id` (byte order), write one line per record as `record_type<TAB>source_id<TAB>payload_sha256<LF>`, and take the SHA-256 of the result.

### Record types

Each type is one AIRE table (`aire-services/backend/db/structure.sql`):

| Type | AIRE table | Type | AIRE table |
|---|---|---|---|
| `worker` | `users` | `payroll_batch` | `payroll_batches` |
| `worker_approval_group` | `user_approval_groups` | `payroll_batch_entry` | `payroll_batch_entries` |
| `worker_time_category` | `user_time_categories` | `payroll_batch_exclusion` | `payroll_batch_exclusions` |
| `worker_pay_rate` | `employee_pay_rates` | `payroll_batch_processing_event` | `payroll_batch_processing_events` |
| `payroll_account_link` | `payroll_account_links` | `payroll_entry_processing_event` | `payroll_entry_processing_events` |
| `kiosk_device_session` | `kiosk_device_sessions` | `payroll_late_hours_retirement` | `payroll_late_hours_retirements` |
| `time_category` | `time_categories` | `payroll_manual_allocation` | `payroll_manual_allocations` |
| `schedule` | `schedules` | `payroll_manual_allocation_revision` | `payroll_manual_allocation_revisions` |
| `schedule_time_preset` | `schedule_time_presets` | `payroll_manual_allocation_event` | `payroll_manual_allocation_events` |
| `time_entry` | `time_entries` | `payroll_obligation_correction` | `payroll_obligation_corrections` |
| `time_entry_break` | `time_entry_breaks` | `payroll_payment_attestation` | `payroll_payment_attestations` |
| `time_entry_revision` | `payroll_time_entry_revisions` | `payroll_payment_attestation_event` | `payroll_payment_attestation_events` |
| `review_batch` | `review_batches` | `payroll_settlement_case` | `payroll_settlement_cases` |
| `review_batch_item` | `review_batch_items` | `payroll_settlement_case_event` | `payroll_settlement_case_events` |
| `leave_request` | `leave_requests` | `payroll_settlement_reconciliation` | `payroll_settlement_reconciliations` |
| `payroll_calendar_period` | `payroll_calendar_periods` | `pay_document_request` | `pay_document_requests` |
| `payroll_calendar_period_revision` | `payroll_calendar_period_revisions` | `pay_document_delivery` | `pay_document_deliveries` |
| `payroll_cutoff_acknowledgement` | `payroll_cutoff_acknowledgements` | `pay_document_item` | `pay_document_items` |
| `pay_document_download` | `pay_document_downloads` | `report_export` | `report_exports` |
| `payroll_lock_rollout` | `payroll_lock_rollouts` | `payroll_integration_command` | `payroll_integration_commands` |
| `setting` | `settings` | `audit_log` | `audit_logs` |

Approvals and corrections live in `time_entries` (approval and overtime columns), `review_batches`/`review_batch_items` and `payroll_time_entry_revisions`. Leave decision history is the `leave_requests` row (`reviewed_*`, `cancelled_*`) plus its `audit_logs` rows. AIRE has no sites table; its kiosk is one shared location, so v1 has no site type. Site media, Active Storage blobs, Solid Queue and the integration outbox are out of scope; public site content is Phase 5.

Two AIRE tables are deliberately **not** record types because they hold only sign-in or access tokens, not history: `payroll_account_link_sessions` (one-time account-linking sessions) and `payroll_integration_grants` (integration access tokens). Neither is exported.

Secrets do not belong in a bundle. Leave out `users.kiosk_pin_digest` and `users.kiosk_pin_lookup_hash`, and `pay_document_deliveries.token_digest`; the rest of the row is kept. Payroll refuses a record that carries a credential-looking key at any depth, in any record type: `password`, `secret`, `credential(s)`, `api_key`, `private_key`, `*_token_digest`, `*_pin_digest`, `*_pin_lookup_hash`, `access_token`, `refresh_token`, `auth_token`, `session_token`, `bearer_token`, or a name starting `encrypted_`. Only key names are checked, so ordinary fields such as `request_digest` and `payroll_integration_uuid` are fine.

Payroll PII does not belong in a bundle either. Payroll refuses a record, at any depth and in any record type, that carries a Social Security number or bank-detail key: `ssn` (including `ssn_encrypted`, `ssn_last4`), `social_security`, `social_security_number`, `bank_account`, `bank_account_number`, `bank_routing`, `bank_routing_number`, `routing_number`, `account_number`, `account_no`, `iban` or `aba`. Names are matched case-insensitively and camelCase is read as snake_case (`socialSecurityNumber`). The refusal happens in the whole-bundle check, so nothing is stored and the record endpoint can never return these values. Leave such fields out of the export.

## Import, retry and verification

Imports run from the server with rake. The default is a dry run that reads and checks the whole bundle and writes nothing.

```bash
cd api
# Preview: validates every chunk, recomputes checksums and the bundle checksum.
bin/rails workforce_history:import_snapshot COMPANY_ID=14 EXPECTED_COMPANY_NAME="Harbor Finch Kitchen" BUNDLE_DIR=/path/to/bundle

# Apply: needs a firm admin (super_admin, org_admin or admin) with access to the company.
bin/rails workforce_history:import_snapshot COMPANY_ID=14 EXPECTED_COMPANY_NAME="Harbor Finch Kitchen" BUNDLE_DIR=/path/to/bundle ACTOR_USER_ID=<id> APPLY=true

# Retrieve one original record and verify its stored bytes.
bin/rails workforce_history:verify_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07 RECORD_TYPE=time_entry SOURCE_ID=501

# Check every record and the bundle checksum; APPLY=true also marks the snapshot verified.
bin/rails workforce_history:verify_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07
bin/rails workforce_history:verify_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07 ACTOR_USER_ID=<id> APPLY=true
```

Each chunk is committed in its own transaction, under the canonical lock order (organization, company, phone clock switch, then the actor's access is checked again).

- **Checked before anything is written.** The import first reads the whole bundle: every checksum, duplicate, secret key, count and the bundle checksum. A bundle that fails any check stops with nothing stored, and no snapshot is created.
- **Each chunk is rechecked right before it is stored.** The bundle check also records one digest per chunk (its record types, source IDs and payload checksums, in file order), all derived from checksums that add up to the manifest's `bundle_sha256`. Before a chunk's records are stored, the chunk is read again and compared with that digest. If the file changed on disk in between, the import stops with `chunk_changed` (409) before storing any record from that chunk, and the snapshot is marked `failed`. Restore the original bundle and run the same import again to resume.
- **Interrupted import.** Chunks already committed stay (this includes Ctrl-C). The snapshot is marked `failed` with the reason (`interrupted` for a crash or lost connection). Run the same command again: the snapshot resumes (`attempt_count` goes up), records already stored with the same checksum are skipped, and the rest are added. The final counts, bytes and checksums equal an uninterrupted import.
- **Edited bytes on a re-run.** The whole bundle is checked before anything is written, and nothing is stored when a check fails. What you see depends on the edit:
  - A payload byte changed without recomputing that record's `payload_sha256`: `payload_checksum_mismatch` (422), naming the record.
  - Payloads and record checksums changed together, but the manifest's `bundle_sha256` or counts were not: `bundle_mismatch` (422).
  - The manifest was changed to match the edit while reusing the snapshot key: `manifest_conflict` (409) (see below).
- **`payload_conflict` (409).** The same `(record_type, source_id)` arrives with different bytes. This happens in two places: inside one bundle that lists a record twice with different bytes (caught in the whole-bundle check, nothing stored), and at chunk ingestion when the snapshot already stores that record with a different checksum under a matching manifest (for example, records offered straight to the snapshot by a second operator or a bug). Either way the error's `conflicts` list gives the record type, source ID and both checksums (`stored_payload_sha256`, `offered_payload_sha256`; for a duplicate inside one bundle, "stored" is the first copy read). The stored original is kept and nothing is overwritten. Against a stored snapshot, that snapshot is marked `failed` with `payload_conflict`.
- **Different manifest.** Re-using a snapshot key with a different manifest stops with `manifest_conflict`.
- **Completion.** The snapshot completes only when stored counts by type, the total and the recomputed bundle checksum all match the manifest. Otherwise it is marked `failed` with `inventory_mismatch` and the import can be retried.
- **Already complete.** Running a completed bundle again changes nothing.

## Worker identity mapping

When a snapshot completes, every `worker` record that has no mapping yet gets one. Workers already mapped are never given a new proposal by an import, so operator decisions survive every retry and every later snapshot. A later snapshot does refresh what AIRE reports about an already mapped worker (name, email and current or former), so a worker who separates after the first import can be archived or marked not applicable. A refresh never changes a decision, and it is skipped if it would contradict one (a worker decided "archive only" stays former).

- **Former or current.** A worker is former when AIRE has `terminated_at` or `termination_effective_on` set, or `is_active` is false.
- **Suggested (`proposed`).** Only when exactly one Payroll employee is supported by either an existing AIRE time-tracking mapping (same AIRE user ID or `payroll_integration_uuid`) or by both the same email and the same first and last name. If the saved time-tracking mapping for that AIRE user ID names a different permanent `payroll_integration_uuid`, it is `ambiguous` instead.
- **`ambiguous`.** More than one possible employee, or a name match without the email. The candidates are listed; nothing is merged.
- **`unmatched`.** No possible employee.

An operator then records `matched` (with an employee in the same company), `unmatched`, `former_worker_archive_only` (former workers only) or `deferred_for_resolution`. Every decision needs a reason of at least 3 characters and records who decided and when, plus an audit log entry with the before and after values. One Payroll employee can be matched to only one AIRE worker, enforced by the database; a second worker for the same employee is deferred for resolution. Stale edits are refused (`lock_version`).

### Login links are separate

Matching a worker to an employee never creates, binds or changes a sign-in. Login-link status is recorded on its own:

- `unverified`: the default.
- `verified`: only for a matched current worker whose Payroll employee already has an active employee-app sign-in held by an active user and not locked out of activation. The operator confirms it belongs to the same person.
- `not_applicable_former`: former workers only.
- `mismatch_flagged`: needs a note explaining the problem.

Changing the match of a verified worker returns the status to `unverified`.

## Admin page and API

The page is **Workforce history** under client settings (`/companies/:companyId/workforce-history`). The sidebar shows it only for a demo company and only to firm admins; the API also needs the phone clock switched on for the company (the same gate as the other timekeeping pages), and without it answers 404 and the page says it is switched off. It is for firm admins (`manage_external_workforce_history`: super_admin, org_admin, admin). Managers, accountants and time supervisors get 403. Support view sessions get 403.

| Method | Path (`/api/v1/admin/external_workforce_history…`) | Purpose |
|---|---|---|
| GET | `` | Snapshots, mapping counts, employees to choose from |
| GET | `/snapshots/:id` | Manifest summary, expected and stored counts |
| POST | `/snapshots/:id/verify` | Recheck every record and the bundle checksum; mark verified when clean |
| GET | `/snapshots/:id/records?record_type=&source_id=&page=` | Record list without payloads |
| GET | `/records/:id` | Original canonical bytes with recorded and recomputed SHA-256 (audited as document access) |
| GET | `/identity_mappings?filter=&q=&page=` | Filter: `all`, `current`, `former`, a disposition, `login_unverified`, `login_mismatch_flagged` |
| POST | `/identity_mappings/:id/disposition` | `disposition`, `employee_id`, `reason`, `lock_version` |
| POST | `/identity_mappings/:id/login_link` | `status`, `note`, `lock_version` |

Every response, including 401, 403 and 404, is `Cache-Control: private, no-store`.
