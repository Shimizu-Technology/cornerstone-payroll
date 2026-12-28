# Timekeeping: Phone Clock, Breaks, Exceptions, and Manual Recovery (Phase 1)

**Status:** Implemented (PR `#910`, merge commit pending; `#906` merged on `main`)
**Scope:** M6 Phase 1 (`p1.01` phone clock + `p1.02` breaks, Guam meal/split-shift policy evidence, and auditable manual recovery), shipped behind per-company `CompanyModuleSwitch` (`timekeeping.phone_clock`), off for real clients. General availability and its go-live gates are in `docs/TIMEKEEPING_PHONE_CLOCK_GA.md`.

## What became code-complete

- **Phone clock (`p1.01`, PR `#906`):** Append-only punch and clock-action evidence, one `TimekeepingClockSubject` per tenant worker, canonical lock order (`Organization -> Company -> CompanyModuleSwitch -> Employee -> User -> EmployeeAccountLink -> TimekeepingClockSubject -> TimekeepingShift`), Guam (`Pacific/Guam`) dates and workweek attribution, overnight shifts, idempotent retry keys, RLS policies, and single-snapshot `GET /api/v1/employee/clock`.
- **Breaks, exceptions, and manual recovery (`p1.02`, PR `#910`, merge commit pending):**
  - Append-only `timekeeping_breaks`, `timekeeping_shift_exceptions`, and `timekeeping_recovery_events` tables with RLS policies, composite tenant/subject foreign keys, non-overlapping break exclusion constraints, and DB triggers enforcing immutability of break start facts/notes/metadata and break containment within shift intervals (using a `FOR SHARE` parent shift lock inside `protect_timekeeping_break_lifecycle()` so concurrent shift closure and break writes serialize cleanly).
  - Paid rest, qualifying unpaid meal, and on-duty meal recording on live shifts (`POST /api/v1/employee/clock/breaks/start`, `POST /api/v1/employee/clock/breaks/end`) and in manual recovery (`POST /api/v1/employee/clock/recoveries`).
  - Unpaid lunch rule, the same in the model, services and DB constraints: a completed lunch is unpaid at any length when the worker was off duty (`fully_relieved = true`) and it isn't over the company's long-lunch limit (that one is paid until a supervisor reviews it). Each lunch records its own minimum when it starts (`minimum_unpaid_meal_seconds`): 0 for lunches started since this rule shipped (decided Dec 26, 2026), 1800 for earlier ones, which keep the old rule (under 30 minutes, including `29:59.5`, is paid). Relief input accepts only `true`, `false` or `null`/absent; anything else (such as `"unknown"`) is rejected (`422 invalid_break_relief`) with nothing recorded. Unknown (`nil`), interrupted (`false`) and on-duty meals stay paid.
  - An unpaid lunch under 30 minutes is not the 30-minute meal the 5-hour rule asks for: it doesn't reset the 5-hour clock, and the missed-meal flag still shows.
  - Missed clock-out manual recovery while on an active break requires an explicit historical `active_break_ended_at` (and relief fact when applicable), binds the expected `active_break_id` in the form and idempotency fingerprint (rejecting stale submissions for an already-replaced break with `409 break_mismatch`), never sends active-break fields during `outage_shift` recovery, never invents endpoints, and atomically closes the active break and shift with retained original evidence and full before/after recovery audit.
  - Per-workday mutual meal waiver evaluation splits overnight shifts and qualifying unpaid meal intervals across actual `Pacific/Guam` midnight boundaries (`[00:00, 24:00)` ChST), targets specific Guam `work_date` values (safe single-day default; explicit `work_date` required when crossing midnight), keeps an eligible `<= 6h` side of an overnight shift distinct from an ineligible `> 6h` other side, reflects applicable same-date attested evidence across related shifts on that date only, and re-evaluates prior waivers when authoritative worked time changes. Work remains recorded and payable while attestation is pending.
  - Extraordinary-emergency 14-hour split-shift exceptions apply only to qualifying split-work spans exceeding 14 hours within a 24-hour window, bind immutable originating and paired shift evidence (both start and end timestamps on completed pairs), reject employer attestation for provisional open-shift spans (`409 split_shift_not_completed`) or ambiguous multi-pair requests (`409 ambiguous_split_shift_pair`), show pair evidence on both sides of the pair, deduplicate recovery exceptions after related-shift resolution, and are never inherited by newly recovered unrelated shifts.
  - The Phase 1 operator path is `POST /api/v1/admin/timekeeping/shifts/:shift_id/exceptions/attest`. It requires staff authentication, `X-Company-Id` scoping, and the `:manage_client_configuration` capability. The write locks the organization, company, activation, employee, user, assignment, clock subject, and shifts in that order, with shifts ordered by ID. A matching retry returns the saved outcome after a fresh access check. The audit log retains the actor, role, and request fingerprint.
  - Consistent `REPEATABLE READ READ ONLY` snapshot reads for `GET /api/v1/employee/clock` across shifts and linked evidence; disjoint internal namespace (`internal/mr/...`) for derived manual-recovery child action keys; unified UI stale-response guard reconciling all affected worker history from authoritative status on every policy-affecting mutation while preserving Guam `localDate` and `#906` durable retry behavior.

## Operator attestation role matrix

`POST /api/v1/admin/timekeeping/shifts/:shift_id/exceptions/attest` enforces normal staff authorization (`StaffRolePolicy` `:staff_workspace` + `:manage_client_configuration`), fresh `User#can_access_company?` under held locks, and `TestWorkspaceAccessPolicy`:

| Role / Actor | Allowed? | Conditions / Enforcement |
| --- | --- | --- |
| `super_admin` | Yes | Active, `payroll_access_allowed?`, target company active/operating/not practice copy, switch on, not self-attesting. |
| `org_admin` / `admin` (same org) | Yes | Active, `payroll_access_allowed?`, same organization as target company, not self-attesting. |
| `manager` (same org) | Scoped | Requires active unexpired company access (`User#can_access_company?`). Denied if unassigned or assignment revoked/expired. |
| `accountant` (same org) | Delegated only | Requires active `CompanyAssignment` with `client_management: true` for the target company. Non-delegated accountants are denied (`403`). |
| Cross-org staff (`org_admin`, `admin`, `manager`, `accountant`) | No | Denied (`403`). |
| `client` (including client `manager`) | No | Denied (`403`); client portal logins do not hold `:staff_workspace`. |
| `employee` / `portal_employee` | No | Denied (`403`); workers submit `worker_report` evidence only. |
| Support `ViewAsGrant` / impersonation | No | Denied (`403`). |
| Dual-role worker or same actor who submitted worker evidence | No | Denied (`403 self_attestation_forbidden`); an actor linked to the shift's worker or who recorded the worker report cannot attest the employer side. |

## What still requires deployment or operator evidence

- Merge of PR `#910` into `main` (merge commit pending).
- Production deployment with `deploy_and_record.sh` against the merged `main` SHA, confirming migration `20261205210000`, `DatabaseIntegrity.verify!`, and enforced RLS table count.
- Phase 1 operational verification journeys (`J1`–`J4` in the approved timekeeping spec) on a test/demo cohort while `timekeeping.phone_clock` remains off for all real clients.
- Employer-facing review/approval UI and payroll preview ledger integration (delivered in subsequent Phase 1 PRs; out of scope for `p1.02`).

## New risks or changed assumptions

- **Worker-reported vs. effective exceptions:** Worker-submitted meal waivers and split-shift emergency reports are persisted as `worker_report` evidence (`effective_eligible = false`) and do not become effective until an authorized employer reviewer/operator records a separate `employer_attestation` row. Clients expecting a worker-supplied `employer_consented` flag to activate a waiver will now see `authorization_status: "pending_employer_attestation"`.
- **When nobody answered whether the worker was off duty:** with the after-lunch question off (the default), a completed lunch that isn't over the long-lunch limit counts as off duty by company policy, so it is unpaid; the worker can report working through it and a supervisor can mark it paid. With the question on, a lunch ended without an answer stays paid (`paid: true`, `qualifying_unpaid_meal: false`).
- **No general time-edit or automatic docking:** Manual recovery covers missed clock-outs (including shifts left on break) and outage shifts only; general manager time editing and payroll approval workflows remain for later Phase 1 work.

## Next release gate

- CI required checks (`backend`, `frontend`, `browser`) green on PR `#910` head, review sign-off, merge queue integration into `main`, and subsequent Phase 1 PRs (`p1.03`+ kiosks, manager review, and payroll hours preview) before any Phase 1 release clearance.
