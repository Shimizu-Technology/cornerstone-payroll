# Rollout Execution Pack — Cornerstone Payroll (CPR-72)
**QuickBooks → Cornerstone Payroll Parallel-Run Cutover**

> **What this is:** Operational docs for running real payroll in parallel with QuickBooks,
> validating accuracy cycle-by-cycle, and safely cutting over each client.

---

## Documents

| # | File | Purpose |
|---|------|---------|
| 01 | [01-PARALLEL-RUN-VALIDATION-TEMPLATE.md](01-PARALLEL-RUN-VALIDATION-TEMPLATE.md) | PASS/FAIL form — complete one per client per cycle |
| 02 | [02-MOSA-CYCLE-RUNBOOK.md](02-MOSA-CYCLE-RUNBOOK.md) | Step-by-step runbook for one MoSa pay cycle (import mode) |
| 03 | [03-CUTOVER-GATE-CRITERIA.md](03-CUTOVER-GATE-CRITERIA.md) | Strict go/no-go rules for each client's QB → CP cutover |
| 04 | [04-MULTI-CLIENT-SEQUENCING-PLAN.md](04-MULTI-CLIENT-SEQUENCING-PLAN.md) | Rollout order + gate tracker for all 5 clients |
| 05 | [05-ISSUE-REMEDIATION-LOG.md](05-ISSUE-REMEDIATION-LOG.md) | Issue log template + escalation rules |
| 06 | [06-MANUAL-ENTRY-CYCLE-RUNBOOK.md](06-MANUAL-ENTRY-CYCLE-RUNBOOK.md) | Step-by-step runbook for ST / Cornerstone Internal / DDG / SPR manual-entry cycles |
| M4 | [M4_EMPLOYEE_PLATFORM_RUNBOOK.md](M4_EMPLOYEE_PLATFORM_RUNBOOK.md) | Set up the employee Render service, Netlify site and client addresses (M4-10) |
| M4 | [M4_GO_LIVE_RUNBOOK.md](M4_GO_LIVE_RUNBOOK.md) | Employee app go-live (M4-12): gates G1–G9, demo rehearsal to wave 1, rollback, support |
| M4 | [M4_ACCEPTANCE_SCRIPT.md](M4_ACCEPTANCE_SCRIPT.md) | Master acceptance test reference on the demo companies (including lifecycle §F and Dec 2026 modules §G) |
| M4 | [M4_G6A_INTERNAL_CHECKLIST.md](M4_G6A_INTERNAL_CHECKLIST.md) | Gate G6a internal checklist: every role, notice, and access outcome on Harbor Finch (IDs 14 & 15) |
| M4 | [M4_G8_DESKTOP_SCRIPT.md](M4_G8_DESKTOP_SCRIPT.md) | Gate G8 standalone desktop acceptance script for Cornerstone staff reviewers |
| M4 | [M4_G8_PHONE_SCRIPT.md](M4_G8_PHONE_SCRIPT.md) | Gate G8 standalone phone acceptance script for Cornerstone staff reviewers (iPhone + Android) |
| M4 | [M4_BEFORE_FIRST_PILOT_ADMIN_CHECKLIST.md](M4_BEFORE_FIRST_PILOT_ADMIN_CHECKLIST.md) | One-page gate-by-gate checklist of what remains before inviting the pilot client's day-to-day admin (MoSa's) |
| M4 | [EMPLOYEE_APP_HOW_TO_SIGN_UP.md](EMPLOYEE_APP_HOW_TO_SIGN_UP.md) | One-page sign-up sheet for clients to hand out to employees |
| MFA | [MFA_ROLLOUT_RUNBOOK.md](MFA_ROLLOUT_RUNBOOK.md) | MFA-ready mode while it is off, then turning on two-step sign-in for everyone (gate G3): Clerk Pro, settings, enrollment window, `REQUIRE_MFA` flip, recovery, rollback |
| MFA | [MFA_ROLLOUT_NOTICE_TEMPLATE.md](MFA_ROLLOUT_NOTICE_TEMPLATE.md) | Plain-language notices: one for staff and client users, one for employees |

Operator identity, recovery exercises, and the final acceptance record are maintained in [Payroll operator and recovery acceptance](../OPERATOR_AND_RECOVERY_ACCEPTANCE.md).

The MoSa runbook uses the Cornerstone interface. Retired Gmail-download, skeleton-employee, and direct database-apply scripts are not approved operator paths.

---

## Evidence Folder Structure

Completed validation templates and report artifacts go here:

```
evidence/
├── ISSUE-LOG.md              ← live issue log (copy from template #05)
├── mosa/
│   └── YYYYMMDD-mosa-cycle-N.md
├── shimizu-technology/
│   └── YYYYMMDD-st-cycle-N.md
├── cornerstone-internal/
│   └── YYYYMMDD-ci-cycle-N.md
├── ddg/
│   └── YYYYMMDD-ddg-cycle-N.md
└── spr/
    └── YYYYMMDD-spr-cycle-N.md
```

---

## Quick Reference: Tolerance Table

| Field | Import Mode | Manual Mode |
|-------|------------|-------------|
| Employee count | Exact (0 tolerance) | Exact (0 tolerance) |
| Gross pay total | $0.00 | ≤$2.00/period |
| Net pay per employee | ≤$0.01 | ≤$0.01 |
| Net pay total | ≤$0.50/period | ≤$0.50/period |
| FIT/DRT withholding (per emp) | ≤$0.01 | ≤$0.01 |
| SS withholding (per emp) | ≤$0.01 | ≤$0.01 |
| Medicare withholding (per emp) | ≤$0.01 | ≤$0.01 |
| Tax totals (aggregate) | ≤$0.50/period | ≤$0.50/period |
| Employer SS total | ≤$0.50/period | ≤$0.50/period |
| Employer Medicare total | ≤$0.50/period | ≤$0.50/period |
| Check totals | Exact ($0.00) | Exact ($0.00) |

---

## Cutover Eligibility Summary

| Client | Min Cycles | Override Allowed? | Tips? | Priority |
|--------|-----------|-------------------|-------|----------|
| MoSa's Joint | 2 consecutive PASS | No | Yes (import) | 1st |
| Shimizu Technology | 2 consecutive PASS | Yes (Shimizu Technology owner, 1-cycle) | No | 2nd |
| Cornerstone Internal | 2 consecutive PASS | Yes (Shimizu Technology owner, 1-cycle) | No | 3rd |
| DDG | 2 consecutive PASS | Yes (Shimizu Technology owner, 1-cycle) | No | 4th |
| SPR | 2 consecutive PASS | **No** | Yes (manual) | 5th |

---

_Pack version: CPR-72 · Created: 2026-03-12 · Owner: Shimizu Technology_
