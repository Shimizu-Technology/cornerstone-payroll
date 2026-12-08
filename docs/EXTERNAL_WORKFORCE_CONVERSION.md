# External workforce history conversion (v1)

Phase 3 slice `p3.13`, issue #886. This converts the AIRE workforce history that `p3.12` stored as checksummed evidence into native Payroll sites, categories, groups, schedules, leave, time, approvals, corrections and review batches, and proves the result with a source-vs-target reconciliation. It reads only the stored snapshot (`docs/EXTERNAL_WORKFORCE_HISTORY_SNAPSHOT.md`) and never connects to AIRE.

The feature is dark. Every endpoint returns 404 unless the company is a demo company with the phone clock (`timekeeping.phone_clock`) switched on, exactly like `p3.12`. Live companies cannot turn that switch on, so merging this changes nothing for them.

## Rules the conversion follows

- **Original evidence is never touched.** Snapshot rows stay append-only. Each record's stored checksum is rechecked before it converts; a record that no longer matches is `failed` for engineering, not converted.
- **Nothing is guessed.** A record that can only become a native record by inventing a value is `unmatched` with a reason code, a plain-language reason and who resolves it. It is never dropped and never silently defaulted.
- **Idempotent and resumable.** One run per snapshot. A retry resumes the same run, attempts only records that have not converted, and never creates a second native row for a source record. The database enforces this: one `converted` item per `(company, source system, record type, source id)`.
- **Stale snapshots cannot win.** A snapshot is ordered by its manifest `exported_at` (then import order). Once a newer snapshot has a conversion run, an older one is refused (`stale_snapshot`, 409) and any unfinished older run is marked `superseded`. A newer snapshot sees records an earlier snapshot converted as `skipped_existing`; if the source row changed since, the record is `unmatched` (`source_changed_since_conversion`) and the native record is left as it is.
- **No new access.** Conversion never creates, binds or changes a sign-in, a reviewer assignment or a staff privilege.
- **No pay data.** Pay rates (`hourly_rate_cents`, `effective_rate_cents_snapshot`) stay in the original evidence only. Conversion payloads, facts and API responses omit them.

## Running it

```bash
cd api
# Preview: source counts, hours and what is not yet converted. Writes nothing.
bin/rails workforce_history:convert_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07

# Convert (firm admin with access to the company). Safe to repeat; LIMIT stops after N records so you can resume.
bin/rails workforce_history:convert_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07 ACTOR_USER_ID=<id> APPLY=true [LIMIT=500]

# Exit status 1 unless source and target reconcile with zero unexplained differences.
bin/rails workforce_history:reconcile_snapshot COMPANY_ID=14 SNAPSHOT_KEY=aire-full-2026-12-07
```

The snapshot must be `completed` or `verified`. Each batch of up to 100 units commits in its own transaction under the canonical lock order (organization, company, phone clock switch, then the actor's access is checked again, then the company's snapshots are locked by id for the stale check). A crash keeps committed batches, marks the run `failed` (`interrupted`) and the next attempt resumes.

## API (`/api/v1/admin/external_workforce_conversions…`)

Firm admins only (`manage_external_workforce_history`: super_admin, org_admin, admin). Managers, accountants and time supervisors get 403 with no data; employee logins cannot reach the admin API; View As and Clerk "Sign in as" sessions get 403 (`view_as_forbidden` / `impersonation_forbidden`), reads included. Other companies' runs and snapshots are 404. Every response, including refusals, is `Cache-Control: private, no-store`.

| Method | Path | Purpose |
|---|---|---|
| GET | `` | Snapshots with their run summary and whether each can convert |
| POST | `/snapshots/:snapshot_id/convert` | Start or resume (`limit` optional). Returns the run, `processed` and per-type counts |
| GET | `/snapshots/:snapshot_id/reconciliation` | Source vs target report (below) |
| GET | `/runs/:id` | Run status, attempts, counts by record type and disposition |
| GET | `/runs/:id/items?disposition=&record_type=&q=&page=` | Each source record's outcome. `disposition`: `all`, `open` (unmatched + failed), `converted`, `skipped_existing`, `unmatched`, `failed` |
| GET | `/runs/:id/role_mappings` | Each AIRE worker's role, the suggested Payroll role, and that nothing was granted |
| GET | `/runs/:id/leave_requests?status=&leave_type=` | Migrated leave requests, for finding an open Other request |
| GET | `/runs/:id/leave_requests/:source_id/trace` | One leave request's native record, evidence checksum, decision history and schedule links |

## What converts to what

| AIRE record type (table) | Native record | Notes |
|---|---|---|
| `time_category` (`time_categories`) | Work category | `name`, `key` → code, `is_active` → active/archived. An active category with the same name or code already in Payroll is `native_name_conflict`. |
| `setting` (`settings`) | Site and company location rule | AIRE has no sites table. Only these keys are read: `site_name`, `site_code`, `site_timezone`, `location_label`, `location_latitude`, `location_longitude`, `location_radius_meters` (a pin needs all three), `location_enforcement` (`off`/`flag`/`require`), `location_unavailable_action`. Another `site_` or `location_` key is `unrecognized_location_setting`; every other setting is out of scope and counted as such. |
| `worker` + `worker_time_category` + `worker_approval_group` (`users`, `user_time_categories`, `user_approval_groups`) | Clock subject; one new assignment (review group from `approval_group`, the converted site, categories); reviewer candidates | Needs the worker's matched identity mapping (`p3.12`). An existing active assignment is never overwritten (`native_assignment_exists`). `role` (`owner`/`admin`/`manager`/`employee`) is kept as a fact with a suggested Payroll role; `user_approval_groups` become reviewer *candidates* (`granted: false`). No reviewer row, privilege or sign-in is created. |
| `schedule_time_preset` | Schedule preset | `label`, `start_time`, `end_time` (overnight sets `crosses_midnight`), `active`; `position` kept as a fact. |
| `schedule` | Scheduled shift | `user_id`, `work_date`, `start_time`, `end_time`; `notes` and `created_by_id` kept as facts. Overlap with another shift or with approved leave is `unmatched`. |
| `leave_request` + `audit_log` (`auditable_type = LeaveRequest`) | Leave request with one event per status change | Open "Other" requests convert with AIRE's `reason` as the description (`other_description_missing` if there is none). History comes from the audit trail when it forms a valid chain ending at the request's status; otherwise it is the two facts the row proves. A decided request needs the worker's Payroll sign-in so someone else decided it (`worker_login_required_for_decision`); a request that collides with a native scheduled shift or pending/approved leave is `unmatched` and names the conflicting records. |
| `review_batch` | Review batch | `public_id`, counts, undone state; actor is the operator, AIRE actor ids are facts. |
| `time_entry` + `time_entry_break` + `time_entry_revision` + `review_batch_item` | Completed shift with manual-recovery punches, breaks, corrections and review decisions | Exact `clock_in_at`/`clock_out_at` (or `work_date` with start/end time). The earliest recorded state is the shift; each later, different revision and the current entry become corrections. Prior approval and overtime status become decisions authored by the operator that name the original approver, time and note. `original_employee_change`, `rejected_employee_change` and `employee_corrected_clock_out` ride on the clock-out punch. Entry method, clock source and attendance status are facts. |

Every native punch, decision, correction and batch carries `external_origin` (source system, record type, source id, payload checksum, snapshot id) in its metadata where the table has metadata, and every outcome is an item that keeps the same identity and checksum.

## Outcomes and who resolves them

| Disposition | Meaning |
|---|---|
| `converted` | A native record now exists (`target_type`, `target_id`). |
| `skipped_existing` | An earlier snapshot already converted this record and its source is unchanged. |
| `unmatched` | Needs a decision or a fix first. `reason_code`, `reason` and `owner` say what and who. |
| `failed` | The database or the stored evidence refused it (`database_refused`, `record_invalid`, `evidence_checksum_mismatch`, `conversion_error`). |

`owner` is `worker_mapping` (match the worker in Workforce history), `operator` (fix the native record the reason names), `source_data` (correct AIRE and import a new snapshot) or `engineering`. Running the conversion again retries every `unmatched` and `failed` record and leaves converted ones alone. Common codes: `worker_not_matched`, `worker_unmapped`, `worker_archive_only`, `native_name_conflict`, `category_unmatched`, `no_review_group`, `no_worked_interval`, `open_time_entry`, `period_locked`, `overlapping_scheduled_shift`, `overlaps_approved_leave`, `leave_conflicts_with_scheduled_shift`, `overlapping_leave_request`, `source_changed_since_conversion`, plus `parent_unmatched` / `parent_failed` for a child record whose time entry, worker or leave request did not convert.

## Reconciliation

`GET …/snapshots/:id/reconciliation` (and `workforce_history:reconcile_snapshot`) compares the stored snapshot with the native tables, not with the conversion's own bookkeeping:

- **Entities**: for categories, sites and location rules, workers, worker categories, approval groups, presets, schedules, leave requests and decision history, time entries, breaks, revisions and corrections, review batches and batch items: `source_count`, `converted`, `skipped_existing`, `unmatched`, `failed`, `not_attempted`, how many converted targets still exist, and `unexplained_difference` (a converted record whose native target is gone or whose checksum no longer matches).
- **Hours**: source total, hours of records that did not convert, converted native hours (latest correction when there is one), and AIRE entries whose `hours` disagree with their own clock times and breaks (listed one by one). `unexplained_hours_difference_seconds` must be zero.
- **Approvals**: source approval status counts vs native decision status counts for converted entries, unmatched source counts, and overtime decisions.
- **Leave**: counts by status, and open "Other" requests in the source vs converted vs unmatched.
- **Differences**: every unmatched, failed and hours-disagreeing record, with its reason code and owner.
- **Out of scope**: source record types this slice does not convert (statements, obligations, pay rates, account links, kiosk sessions, cutoff history, non-location settings, non-leave audit logs), counted so nothing is unexplained.

`reconciled` is true only when the run finished and the unexplained total is zero. Unmatched records are explained differences, so a run with open exceptions can be `completed_with_exceptions` and still reconcile.

## Finding a migrated open Other leave request (J2)

1. `GET /runs/:id/leave_requests?status=pending&leave_type=other` lists the converted open Other requests with their descriptions.
2. `GET /runs/:id/leave_requests/:source_id/trace` returns the native request, the evidence checksum, the decision history (native events with reasons) and every schedule covering its dates, each with its disposition and native scheduled shift. `source_audit_entries` lists the AIRE audit entries behind the history, so the trace stays complete even when the worker has no Payroll sign-in to author native reviewer events (`history_source: synthesized_no_distinct_reviewer`).

## Known limits

- Breaks under 30 minutes are recorded fully relieved but Payroll's meal rule treats them as paid; the shift keeps AIRE's recorded deduction so converted hours equal AIRE's. Differences surface in the reconciliation, not as silent changes.
- Time entries with only hours (no clock or start/end times), open entries and deleted entries are `unmatched` for source data; Payroll has no exact interval to build.
- Converted decisions, corrections and batches are authored by the operator who ran the conversion; the AIRE actor is kept in each row's metadata or the item facts. Leave events likewise.
- Migration `20261208130000` creates `external_workforce_conversion_runs`, `_items` and `_links`. It refuses to roll back once any row exists; roll back application code instead. Statements, obligations and cutoff history (`p3.14`, `p3.15`) are separate slices.
