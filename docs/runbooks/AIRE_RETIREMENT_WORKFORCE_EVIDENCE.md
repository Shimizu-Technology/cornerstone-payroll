# AIRE retirement: retained workforce evidence

This runbook covers Phase 5 slice p5.01 (#897): restoring, searching and holding the wage and time evidence Payroll keeps from the prior timekeeping service (AIRE, `aire-services`) once that service is retired. It covers one rake check, `timekeeping_retirement:verify_workforce_evidence`, and a small admin API for records owners.

Everything here is dark. Nothing changes for any real company until a separate, named change switches it on (see [Switching it on](#switching-it-on)).

Never paste a worker's name, email, pay amount or a record's payload into the retirement log, a ticket or chat. The check's output carries only IDs, closed codes, counts, ISO dates and checksums.

## What must stay true

| # | Promise | How it is checked |
| - | ------- | ----------------- |
| 1 | Retained wage and time evidence restores intact from what Payroll stores, with no call to AIRE. | `Timekeeping::Retirement::WorkforceEvidenceRestorer` re-reads every original snapshot record, recomputes its SHA-256 from the stored bytes and its canonical form, and recomputes the bundle checksum, counts and manifest checksum. Time entries and their source revisions (`time_entry_revision`) must link: each revision names a time entry in the same snapshot, or records that the entry was deleted at the source. Converted statements, receipts and obligations must point at their original record with that record's checksum, and only at this company's workers and pay periods. Payroll's own receipts (rollout receipts, entry acknowledgements and their imports) must resolve to this company's sources, payroll items and pay periods. Conversion items and links, worker mappings and the snapshot's audit log entries must all resolve. One mismatch anywhere makes the restore not intact, and `restore!` refuses. |
| 2 | A changed record is caught. | The rehearsal builds two unsaved copies of a stored record: one with a byte changed, one re-serialized under a checksum that matches its new bytes. The first must fail as `checksum_mismatch`, the second as `not_canonical`. A retained bundle on disk can also be compared record for record with the stored snapshot of the same key (`restore_bundle`); a bundle record whose bytes don't match its declared checksum refuses the whole bundle. |
| 3 | An authorized records owner finds and opens representative historical evidence. | `Timekeeping::Retirement::WorkforceEvidenceSearch` finds a time entry by type and source ID, and by its worker and work date. Opening it serves the exact stored bytes with a fresh checksum comparison, its source revisions, the worker mapping, the statements and receipts converted from it, its conversion items and links, Payroll's acknowledgements of the same time entry with their payroll items and pay periods, its audit trail and the holds that cover it. Every search and retrieval is written to the audit log as document access. A record whose bytes no longer match its checksum is refused, not served. |
| 4 | Everyone else is refused. | A staff login without records access (a manager or accountant), a turned-off owner login, an unknown record, and the same record asked for from another company's tenant scope are each refused. A hold from a staff login without records access is refused too. |
| 5 | An active hold blocks expiration, and a released hold lets past-retention evidence expire. | `Timekeeping::Retirement::WorkforceEvidenceRetention` is the only place expiration is decided. With a company hold placed, the snapshot reports `expirable: false` and `expire!` refuses with `evidence_on_hold`, however old the evidence is. A worker hold and a date hold over the snapshot's evidence each refuse on their own. The database refuses deleting a held record and deleting the hold itself. Once the hold is released with a reason, past-retention evidence may be cleared to expire, and the clearance is audited. |
| 6 | Nothing depends on AIRE, and nothing the rehearsal did is left behind. | Inside the rehearsal every legacy time source the company has is turned off. Any HTTP connection from any thread, and any attempt to build the legacy time tracking client, is refused before it opens and counted (`StatementSupportVerifier::NetworkFence`), including attempts at the legacy source's own host. Mail, jobs and portal sends are refused before dispatch (`Isolation`). After the rollback the time sources, snapshots, holds, audit log and the organization's users must be exactly as before. |

## Records owner

A records owner is a firm admin with external workforce history access (`super_admin`, `org_admin` or `admin`, the `manage_external_workforce_history` capability), with an active login, payroll access and access to the company. This is the same group that verifies and retrieves original snapshot records today. It is read fresh on every call, so a revoked role or assignment applies on the next request.

## Legal and retention holds

A hold is a row in `external_workforce_evidence_holds` with one of four scopes:

| Scope | Covers |
| ----- | ------ |
| `company` | Every retained snapshot of the company. |
| `snapshot` | One snapshot. |
| `employee` | Any snapshot holding evidence of that worker (a worker mapping, statement or obligation), optionally within dates. |
| `date_range` | Any snapshot holding a statement, obligation, time entry, revision or batch entry dated within the range. |

Coverage is decided conservatively: a worker hold covers a snapshot holding anything of that worker's, whatever the hold's dates.

Every hold needs a reason of 10 to 2,000 characters, and so does its release. Placing and releasing are written to the audit log (`external_workforce_history#evidence_hold_placed`, `#evidence_hold_released`). The database refuses deleting or truncating a hold and refuses any change after it is placed except its one release, and a released hold cannot change again.

### Retention period and expiration

Retention runs 4 years from the snapshot's completion, which is never earlier than the newest evidence in it. Four years is the longest of the federal floors: IRS employment tax records (4 years), FLSA payroll records (3 years) and time cards (2 years).

Expiration is a decision, not a deletion. `expire!` checks for any active hold over any of the snapshot's evidence first, then the retention period, and only then records `external_workforce_history#evidence_expiration_cleared`. The retained evidence tables already refuse every `DELETE` and `TRUNCATE`, so nothing is purged. Purging cleared evidence would be a separate, named change that must call `expire!` first.

## Admin API (dark)

All routes are under `/api/v1/admin/workforce_evidence`, return `Cache-Control: private, no-store`, refuse View As and Sign in as sessions, and return 404 unless the gate opens for the company.

| Method and path | What it does |
| --------------- | ------------ |
| `GET snapshots/:id/restore` | The restore report for one finished snapshot. |
| `GET search` | Filters: `employee_id`, `pay_period_id`, `work_from` and `work_through` (YYYY-MM-DD), `record_type`, `source_id`, `snapshot_id`, `page`. |
| `GET records/:id` | One original record with everything linked to it. |
| `GET holds` | Active holds; `include_released=true` for all. |
| `POST holds` | `scope_kind`, `reason`, and `snapshot_id`, `employee_id`, `covers_from`, `covers_through` as the scope needs. |
| `POST holds/:id/release` | `reason`. |
| `GET snapshots/:id/retention` | `retain_until`, `past_retention`, `covering_hold_ids`, `expirable`. |
| `POST snapshots/:id/expire` | Clears a snapshot to expire, or refuses with `evidence_on_hold` or `retention_not_elapsed`. |

## Switching it on

`Timekeeping::Retirement::WorkforceEvidenceGate` opens only when both are true:

- `WORKFORCE_EVIDENCE_ARCHIVE_ENABLED` is exactly `true`. Unset, `false`, `1` or `TRUE` keep it closed.
- The company is contained: a demo company, or any company in a non-production environment, or a production build with a validated `DEPLOYMENT_ENV=rehearsal`.

A practice copy never opens. On production, setting the flag opens the archive for demo companies only. Opening it for a real company in production needs a separate, named change to the gate.

## Run the check

```bash
cd api
bin/rails timekeeping_retirement:verify_workforce_evidence COMPANY_ID=<id> EXPECTED_COMPANY_NAME='<exact company name>'
```

- `COMPANY_ID` (a positive whole number) is required. `EXPECTED_COMPANY_NAME` is optional but worth setting: the task stops if the company's name differs.
- The first line on stderr is `DB target (<env>): <database> <host> <port>`, printed before anything is read. Stop if it is not the database you meant.
- stdout is one JSON report.
- The exit status is zero only when every mandatory check passed with evidence. stderr ends with `OK: ...` and the digest, `FAILED: ...` (a check failed) or `INCOMPLETE: ...` (nothing failed, but a mandatory check did not run or had nothing to check). Incomplete is not a pass.

The check doesn't need `WORKFORCE_EVIDENCE_ARCHIVE_ENABLED`: it calls the services directly, writes only inside its rolled-back savepoint, and reports the flag's state in its inventory.

### Where it may run

- **Starting inventory.** Reads in a transaction the database holds read-only, always rolled back. It can run anywhere, including production.
- **Rehearsal.** Checks 1 to 5 write inside a savepoint that is always rolled back. They run in a non-production Rails environment, or on a production build only with a validated `DEPLOYMENT_ENV=rehearsal`. A production build marked `staging` or `local` does not qualify. Follow [Recovery drill, section 4](RECOVERY_DRILL.md#4-isolation-and-safety-rules) for any database restored from production.

On any other production build the rehearsal checks are reported `not_run`, the report is incomplete, and the task exits non-zero.

### What the rehearsal copy needs

- At least one completed or verified AIRE snapshot with original records, ideally a time entry with source revisions and a worker mapped to a Payroll employee.
- A records owner (an active `org_admin`, `admin` or `super_admin` with access to the company).
- A staff login without records access (a manager or accountant) with access to the company.
- A second company in the database.
- At least one snapshot not already covered by a real hold.

## Reading the report

| Check | `not_applicable` reasons |
| ----- | ------------------------ |
| `evidence_restore_and_checksums` | `no_finished_snapshot`, `no_original_records` |
| `authorized_search_and_retrieval` | `no_records_owner`, `no_original_records` |
| `unauthorized_denial` | `no_records_owner`, `no_original_records`, `no_staff_without_records_access`, `no_second_company_for_wrong_company_probe` |
| `active_hold_blocks_expiration` | `no_records_owner`, `no_finished_snapshot`, `every_snapshot_already_held` |

`detached_legacy_isolation_and_rollback` fails on any HTTP attempt (`legacy_network_attempts`), any outbound send (`outbound`), any persisted change (`persisted_changes`), a legacy source still active inside the rehearsal, or any row group that differs after the rollback (`rows_unchanged`).

Save the JSON and its `digest_sha256` in the retirement log.

## Review later

These were decided so the work isn't blocked. Each can be changed without a migration.

- The 4-year retention period (`WorkforceEvidenceRetention::RETENTION_PERIOD`), measured from snapshot completion. Confirm against Guam requirements and any client contract.
- Who counts as a records owner (`manage_external_workforce_history`). A narrower records role may be wanted.
- Expiration only records a clearance. A purge, if one is ever wanted, needs its own change to the evidence tables' delete guards.
