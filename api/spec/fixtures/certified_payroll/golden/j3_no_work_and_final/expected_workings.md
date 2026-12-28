# j3_no_work_and_final (BUILD_PLAN.md §6.3, SPEC §8 J3 numbering)

Employee base 15.00. GU20260010 Mod 1: Laborer 11.45 + 0.00, Carpenter 17.48 + 1.25. Workweek Sunday to Saturday.
PROJ-A starts 2026-06-07 and files No Work reports (`requires_no_work_reports`). Its next report number is 1.

## Paychecks

- Run A (week 1, 2026-06-07 to 06-13): Carpenter Mon to Thu, 8 h each = 32 h, all straight time (under 40).
  B = max(17.48, 15.00) = 17.48; cash in lieu C = max(0, 17.48 + 1.25 - 17.48) = 1.25.
  Basic 32 × 17.48 = 559.36; cash 32 × 1.25 = 40.00; gross 599.36.
- Run B (week 2, 06-14 to 06-20): private shop work Mon to Fri, 8 h each = 40 h at 15.00 = 600.00. No covered hours.
- Run C (week 3, 06-21 to 06-27): Laborer Mon to Fri, 8 h each = 40 h. B = max(11.45, 15.00) = 15.00, no fringe.
  40 × 15.00 = 600.00; exactly 40 h, so no overtime.

## Reports

Each run is committed before its week is reported, and reports are built in week order.

- #1, week of 2026-06-07: one Carpenter row at 17.48, Mon to Thu 8 h ST each, 32 ST hours, Column 6C 40.00,
  project gross 559.36 + 40.00 = 599.36. All Work gross = run A's 599.36.
- #2, week of 2026-06-14: no covered lines on PROJ-A (run B's hours are private), so it is a No Work report
  with no rows and zero totals. Its header lists the determination in effect that week, GU20260010 Mod 1.
- #3, week of 2026-06-21, built with the Final box: one Laborer row at 15.00, Mon to Fri 8 h ST each, 40 ST hours,
  project gross 600.00 = All Work gross. Once #3 is live and Final, no later week can be reported.
