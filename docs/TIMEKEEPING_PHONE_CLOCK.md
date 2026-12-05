# Timekeeping: Phone Clock, Breaks, Exceptions, and Manual Recovery (Phase 1)

**Status:** Implemented (PR `#910`, merge commit pending; `#906` merged on `main`)  
**Scope:** M6 Phase 1 (`p1.01` phone clock + `p1.02` breaks, Guam meal/split-shift policy evidence, and auditable manual recovery), shipped behind per-company `CompanyModuleSwitch` (`timekeeping.phone_clock`), off for real clients.

## What became code-complete

- **Phone clock (`p1.01`, PR `#906`):** Append-only punch and clock-action evidence, one `TimekeepingClockSubject` per tenant worker, canonical lock order (`Organization -> Company -> CompanyModuleSwitch -> Employee -> User -> EmployeeAccountLink -> TimekeepingClockSubject -> TimekeepingShift`), Guam (`Pacific/Guam`) dates and workweek attribution, overnight shifts, idempotent retry keys, RLS policies, and single-snapshot `GET /api/v1/employee/clock`.
- **Breaks, exceptions, and manual recovery (`p1.02`, PR `#910`, merge commit pending):**
  - Append-only `timekeeping_breaks`, `timekeeping_shift_exceptions`, and `timekeeping_recovery_events` tables with RLS policies, composite tenant/subject foreign keys, non-overlapping break exclusion constraints, and DB triggers enforcing immutability of break start facts/notes/metadata and break containment within shift intervals.
  - Paid rest, qualifying unpaid meal, and on-duty meal recording on live shifts (`POST /api/v1/employee/clock/breaks/start`, `POST /api/v1/employee/clock/breaks/end`) and in manual recovery (`POST /api/v1/employee/clock/recoveries`).
  - Qualifying unpaid meal rule aligned across model, service, and DB constraints: requires an unrounded actual interval of at least 30 minutes (`ended_at - started_at >= INTERVAL '30 minutes'`) AND recorded full relief from duty (`fully_relieved = true`). Unknown (`nil`), interrupted (`false`), under-30-minute (including `29:59.5`), and on-duty meals remain compensable (`paid = true`).
  - Missed clock-out manual recovery while on an active break requires an explicit historical `active_break_ended_at` (and relief fact when applicable), never invents endpoints, and atomically closes the active break and shift with retained original evidence and full before/after recovery audit.
  - Mutual meal waiver evaluation splits overnight shifts and qualifying unpaid meal intervals across actual `Pacific/Guam` midnight boundaries (`[00:00, 24:00)` ChST), re-evaluates prior waivers when authoritative worked time changes, and separates worker-reported consent (`authority_kind = 'worker_report'`, `employer_consented = false`) from authoritative employer attestation (`authority_kind = 'employer_attestation'`, `capture_channel = 'employer_review'`) via `Timekeeping::PhoneClock.attest_exception!`. Work remains recorded and payable while attestation is pending.
  - Extraordinary-emergency 14-hour split-shift exceptions apply only to qualifying split-work spans exceeding 14 hours within a 24-hour window, are bound to immutable originating and paired shift evidence (`related_shift_id` + start timestamps), and are never inherited by newly recovered unrelated shifts.
  - Consistent `REPEATABLE READ READ ONLY` snapshot reads for `GET /api/v1/employee/clock` across shifts and linked evidence; disjoint internal namespace (`internal/mr/...`) for derived manual-recovery child action keys; UI stale-response and Guam `localDate` regression guards.

## What still requires deployment or operator evidence

- Merge of PR `#910` into `main` (merge commit pending).
- Production deployment with `deploy_and_record.sh` against the merged `main` SHA, confirming migration `20261205210000`, `DatabaseIntegrity.verify!`, and enforced RLS table count.
- Phase 1 operational verification journeys (`J1`–`J4` in the approved timekeeping spec) on a test/demo cohort while `timekeeping.phone_clock` remains off for all real clients.
- Employer-facing review/approval UI and payroll preview ledger integration (delivered in subsequent Phase 1 PRs; out of scope for `p1.02`).

## New risks or changed assumptions

- **Worker-reported vs. effective exceptions:** Worker-submitted meal waivers and split-shift emergency reports are persisted as `worker_report` evidence (`effective_eligible = false`) and do not become effective until an authorized employer reviewer/operator records a separate `employer_attestation` row. Clients expecting a worker-supplied `employer_consented` flag to activate a waiver will now see `authorization_status: "pending_employer_attestation"`.
- **Unconfirmed meal relief defaults to compensable:** Ending an `unpaid_meal` without `fully_relieved: true` (including older clients that omit the field) treats the meal as compensable (`paid: true`, `qualifying_unpaid_meal: false`) so workers are never silently docked.
- **No general time-edit or automatic docking:** Manual recovery covers missed clock-outs (including shifts left on break) and outage shifts only; general manager time editing and payroll approval workflows remain for later Phase 1 work.

## Next release gate

- CI required checks (`backend`, `frontend`, `browser`) green on PR `#910` head, review sign-off, merge queue integration into `main`, and subsequent Phase 1 PRs (`p1.03`+ kiosks, manager review, and payroll hours preview) before any Phase 1 release clearance.
