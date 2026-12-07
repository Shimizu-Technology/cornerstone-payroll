# Tax staff time history import (p2.06)

Payroll keeps a reconciled copy of Cornerstone Tax's historical staff time so
profitability and the move to the Payroll clock can be checked against what
Tax actually recorded. Tax stays authoritative for its time, clients, returns
and operations tasks. Payroll never moves a practice record, and nothing
imported here becomes approved, billable or payable time.

Only the organization's practice company has this history, and it is behind
the Phone clock module switch (off for real clients). The page is **Tax time
history** under the company's settings, for staff with client administration.

## What comes from Tax

An authorized person in Tax produces a read-only **Staff Time History v1**
export: one manifest and one or more chunks, as a single JSON file
`{ "manifest": {...}, "chunks": [ {...}, ... ] }`.

### Manifest

| Field | Meaning |
| --- | --- |
| `schema_version` | `"1.x"` |
| `source` | `"cornerstone_tax"` |
| `export_id` | Stable id for this export, `[A-Za-z0-9._:-]{1,128}`. A new export gets a new id. |
| `generated_at` | ISO 8601 time |
| `range.start`, `range.end` | Work dates covered |
| `chunk_count` | Number of chunks (1–10,000) |
| `chunk_checksums` | SHA-256 of each chunk, in order (see Checksums) |
| `expected` | What the export holds: `entries`, `allocations`, `exports`, `practice_references`, `recorded_minutes`, and optionally `by_approval_status` (`{ "approved": n, "pending": n, "denied": n, "none": n }`) |
| `users` | Tax users in the export: `{ id, role, email }`, with the role as of the export |

### Chunk

`{ export_id, index, entries: [...], exports: [...], practice_references: [...] }`,
at most 2,000 entries, 500 exports and 2,000 references per chunk.

- **Entry**: Tax `time_entries` row with `id`, `work_version`, `user_id`,
  `work_date`, `clock_in_at`, `clock_out_at`, `hours`, `break_minutes`,
  `entry_method`, `status`, `approval_status`, `overtime_status`, `client_id`,
  `category_id`, `task_id`, `tax_return_id`, `period_type`, `period_start`,
  `locked_at`, `updated_at`, `allocations` (the splits: `id`, `position`,
  `hours`, `client_id`, `category_id`, `task_id`, `period_type`,
  `period_start`) and, for a correction to locked or exported time,
  `correction: { reason, authorized_by, authorized_at }`.
- **Export**: Tax `report_exports` row with `public_id`, `export_type`,
  `checksum`, `state`, `readiness_status`, `protects_entries`, `start_date`,
  `end_date`, `generated_at`, `stale_at`, `stale_reason`, `entry_ids`,
  `summary`.
- **Practice reference**: `{ kind: "tax_return", id, entry_id }` for an
  entry's `tax_return_id`, or `{ kind: "operation_task", id, entry_id,
  client_id }` for an `operation_tasks.linked_time_entry_id`. Optional
  `label` and `status`.

### Checksums

SHA-256 (lowercase hex) of the chunk as compact JSON with every object's keys
sorted, recursively. Payroll refuses a chunk whose checksum isn't the
manifest's, and an export id whose manifest changed.

## How Payroll applies it

1. **Start.** The manifest is stored with its checksum. Starting the same
   export again returns the same import. Only one import runs at a time. If
   an unfinished import can't be completed (for example Tax has to
   regenerate a damaged export), an authorized person can **stop** it with a
   reason. The chunks it applied stay, and a stopped import can't be
   reopened.
2. **Chunks, in order.** Each chunk commits whole or not at all. The import's
   cursor says which chunk comes next. A chunk sent again with the same
   checksum is acknowledged and changes nothing, so a lost response or a
   browser retry is safe. If a chunk fails, nothing from it is saved, the
   failure is recorded on the import, and **Resume** continues from the cursor.
3. **Evidence, append-only.** Every entry revision, saved-export snapshot and
   practice reference is kept. Database triggers refuse updates and deletes.
   - A higher `work_version` is a new revision beside the earlier one.
   - A change to time that was locked, or covered by an active export that
     protects its entries, needs a `correction` with a reason and who
     authorized it. Without one the revision is **held**: kept, but not used
     until someone accepts it.
   - The same `work_version` with different contents is not stored; it is
     flagged.
   - A saved export that later goes stale arrives as a new snapshot. The
     original stays with its checksum.
4. **Reconcile.** When the last chunk lands, Payroll compares:
   - what arrived with the manifest's counts (entries, splits, exports,
     references, minutes, review states);
   - each Tax user with the profitability staff links, and flags people Tax
     now lists as clients (Tax's current hours feed picks people by today's
     role);
   - each client, category and task id, on entries and splits, with the
     practice choices mirrored from Tax;
   - unassigned time, splits that don't add up to the recorded time,
     references to entries the export didn't include, and entries a saved
     export lists that never arrived.

## Reconciliation items

Everything that didn't line up is an item, and stays listed:

- **Open**: needs a decision.
- **Cleared**: a later import showed the problem is gone (for example, the
  staff link now exists).
- **Resolved**: someone recorded a decision and a reason. Held corrections
  take *Accept the correction* or *Keep the earlier revision*; everything
  else takes *Accept as recorded* or *Leave out of reconciliation*.

Each item links to the entry, which shows every revision (oldest first, which
one counts now), its splits and review states, the saved exports that cover
it, and its practice references. A reference opens the Tax return
(`/admin/returns/:id`) or the client whose operations task linked it
(`/admin/clients/:id`) in Tax, using the origin of `TAX_STAFF_ENTRANCE_URL`
(or the first `TAX_STAFF_ALLOWED_ORIGINS` entry).

## Locks

Every history write takes, in order: Organization (`FOR SHARE`, through
`OrganizationLock.acquire!`), Company (`FOR SHARE`), the Phone clock switch,
then the company's latest history import (`FOR UPDATE`). The last lock
serializes imports, chunks and dispositions for the company.
