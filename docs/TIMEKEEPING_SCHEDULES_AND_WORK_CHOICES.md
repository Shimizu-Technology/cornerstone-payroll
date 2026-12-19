# Timekeeping schedules and work choices (Phase 1)

**Status:** Implemented (PR #909, merge SHA pending).
**Module switch:** `timekeeping.phone_clock` (demo-only during Phase 1; switched off for real client companies).

## Scope and contract

- **Operator administration (`api/v1/admin/timekeeping_assignments`):** Requires `manage_client_administration` (super admin, org/legacy admin, manager, or company-scoped delegated accountant) and an active `timekeeping.phone_clock` switch. Operators create and archive company-scoped sites, review groups, work categories, and schedules, and assign active options to workers as versioned immutable revisions (`timekeeping_worker_assignments`).
- **Worker schedule and history (`GET /api/v1/employee/schedule`):** Returns the worker's active schedule, review group, allowed active sites and work categories, and bounded paginated historical work-choice evidence (`page`, `per_page`, max 50 per page).
- **Clock-in choice binding (`POST /api/v1/employee/clock/in`):** Accepts optional `site_id`, `work_category_id`, and `assignment_version` alongside `action_key`.
  - When omitted, existing no-choice clock-in behavior and v1 action fingerprints are preserved so compensable work remains recordable as unclassified.
  - When supplied, choices are normalized, bound to the action fingerprint, validated against the worker's active assignment and active catalog rows inside `Timekeeping::PhoneClock`'s canonical locked transaction, and persisted atomically to `timekeeping_work_choice_records` linked to the exact `shift_id`, `punch_id`, `client_action_key`, and `assignment_version` using the clock's `Pacific/Guam` work date and instant.
  - Unassigned, archived, incomplete, or stale-revision choices are rejected without saving or silently remapping.
  - Previously accepted action retries with matching payload and `action_key` return the original outcome after reassignment or archival as long as current worker authorization holds.
  - Open shifts remain closable via `POST /api/v1/employee/clock/out` regardless of subsequent assignment changes.
- **Lock ordering and retention:**
  - Worker clock writes follow `Organization (FOR SHARE)` -> `Company (FOR SHARE)` -> `CompanyModuleSwitch (FOR SHARE)` -> `Employee (FOR SHARE)` -> `User (FOR SHARE)` -> `EmployeeAccountLink (FOR SHARE)` -> `TimekeepingClockSubject (FOR UPDATE)` -> `TimekeepingWorkerAssignment (FOR SHARE)` -> catalog rows (`FOR SHARE`) -> `TimekeepingShift`.
  - Operator writes follow `Organization (FOR SHARE)` -> `Company (FOR UPDATE)` -> `CompanyModuleSwitch (FOR SHARE)` -> `User` + `CompanyAssignment` revalidation -> target subject/assignment/catalog rows (`FOR UPDATE`). `Company (FOR UPDATE)` serializes operator archival and reassignment against concurrent worker clock-ins.
  - Catalog tables prevent deletion/truncation. Worker assignment revisions are immutable once superseded, and their site and category links reject inserts against superseded revisions. Append-only work choice evidence must match the assignment's site and category and the original punch's activation, instant, Guam date, and timezone. All eight tables use tenant RLS and are registered in `api/lib/rls_tables.rb` and `api/lib/database_integrity.rb`.

## Rollout record (PR #909)

- **PR and merge commit:** PR #909 (`feat/p1-03-schedule-work-choices`), merge SHA pending.
- **Code-complete:** Schema migration (`20261205211000`), append-only/lifecycle DB triggers, RLS policies, operator and worker APIs, PhoneClock clock-in choice integration and fingerprint binding, bounded evidence pagination in operator and worker screens, staff form draft/request isolation, and focused backend/frontend tests.
- **Requires deployment or operator evidence:** Merge integration with concurrent PR #910 (`p1.02` breaks and recovery), required GitHub CI gates (`backend`, `frontend`, `browser`), combined schema load verification, staging/demo deployment, and Phase 1 operator walkthrough evidence.
- **Risks and assumptions:** PR #909 and PR #910 both touch `Timekeeping::PhoneClock`, `ClockController`, and `web/src/employee/{api.ts,contracts.ts,clock.tsx}`. Changes in PR #909 are scoped to clock-in choice binding and shift/status work-choice fields so the lead can integrate both PRs in merge order and verify combined regressions.
- **Next release gate:** Combined PR #909 + PR #910 integration and full Phase 1 J1–J4 synthetic demo rehearsal before any real-client enablement.
