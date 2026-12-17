# two_covered_projects_same_week (BUILD_PLAN.md §6.3; CALCULATION_DESIGN.md §11.7.4)

Synthetic WDs and rates. One `federal_dbra` layer on each project (rule set v1: offset allowed, weekly threshold 40,
no daily threshold, multiplier 1.5). Employee base 18.00, no fringe plans (P = 0).

- PROJ-A, Operator 30.00 + 5.00, settings `per_classification_wd_floor` + `include_full_cash_rate`.
- PROJ-B, Carpenter 17.48 + 1.25, settings `weekly_weighted_only` + `exclude_up_to_wd_fringe`.

## Resolution (SPEC §5.1; 29 CFR 5.31)

- Operator: B = max(30.00, 18.00) = 30.00; C = max(0, 30.00 + 5.00 - 30.00 - 0) = 5.00.
- Carpenter: B = max(17.48, 18.00) = 18.00; C = max(0, 17.48 + 1.25 - 18.00 - 0) = 0.73.

## Run A, week of June 7 (48 h)

| # | Date | Seq | Line | Hours | Running | Reg | OT | ST basic | Cash fringe |
|---|---|---|---|---|---|---|---|---|---|
| 0 | Mon 06-08 | 1 | A Operator | 8 | 8 | 8 | 0 | 240.00 | 40.00 |
| 1 | Tue 06-09 | 1 | B Carpenter | 8 | 16 | 8 | 0 | 144.00 | 5.84 |
| 2 | Wed 06-10 | 1 | A Operator | 8 | 24 | 8 | 0 | 240.00 | 40.00 |
| 3 | Thu 06-11 | 1 | B Carpenter | 8 | 32 | 8 | 0 | 144.00 | 5.84 |
| 4 | Fri 06-12 | 1 | B Carpenter | 2 | 34 | 2 | 0 | 36.00 | 1.46 |
| 5 | Fri 06-12 | 2 | A Operator | 2 | 36 | 2 | 0 | 60.00 | 10.00 |
| 6 | Sat 06-13 | 1 | B Carpenter | 6 | 42 | 4 | 2 | 108.00 | 4.38 |
| 7 | Sat 06-13 | 2 | A Operator | 6 | 48 | 0 | 6 | 180.00 | 30.00 |
| | | | **Total** | **48** | | **40** | **8** | **1152.00** | **137.52** |

No start times, so Saturday's order is the sequence (SPEC §4.2). Overtime = 48 - 40 = 8, the last 8 hours in that order
(29 U.S.C. § 207(a)(1); 40 U.S.C. § 3702(a)). Every ST and cash product is exact to the cent (k = 0).

Method: no agreement, so weighted average (29 CFR 778.115).

OT-eligible basic rate (SPEC §5.2 step 3; fringe and cash in lieu never enter it, 29 CFR 5.32):
- Operator, `include_full_cash_rate`: 30.00. (Under `exclude_up_to_wd_fringe` the same: offset = min(max(30.00 - 30.00, 0), ...) = 0.)
- Carpenter, `exclude_up_to_wd_fringe` (40 U.S.C. § 3142(e); 29 CFR 5.32(c)): offset_used =
  min(max(18.00 - 17.48, 0), max(1.25 - 0 - 0.73, 0)) = min(0.52, 0.52) = 0.52;
  ot_basic = max(18.00 - 0.52, 17.48) = 17.48. (Under `include_full_cash_rate`: 18.00.)

Regular rate = (24 x 30.00 + 24 x 17.48) / 48 = (720.00 + 419.52) / 48 = 1139.52 / 48 = **23.74** exactly.

Premium per OT hour (SPEC §5.2 step 6):
- Line 6, Carpenter on PROJ-B (`weekly_weighted_only`): 0.5 x 23.74 = 11.87. 2 x 11.87 = **23.74**.
- Line 7, Operator on PROJ-A (`per_classification_wd_floor`): 0.5 x max(23.74, 30.00) = 15.00. 6 x 15.00 = **90.00**.
Premium total 113.74 (exact, k = 0).

Rows: regular Operator 24 h @ 30.00 = 720.00; regular Carpenter 24 h @ 18.00 = 432.00; overtime "PROJ-B Carpenter (Form Work Only)
OT premium" 2 h @ 11.87 = 23.74; overtime "PROJ-A Operator ... OT premium" 6 h @ 15.00 = 90.00; cash fringe Operator 24 @ 5.00 =
120.00; cash fringe Carpenter 24 @ 0.73 = 17.52.

Gross 1152.00 + 137.52 + 113.74 = **1403.26**. hours_worked 40.00, overtime_hours 8.00. Approval allowed.

## Run B, week of June 14: Saturday's lines swapped

Same hours, rates and settings; Saturday is now Operator 6 h (seq 1) then Carpenter 6 h (seq 2).
Running total before Saturday 36. Operator 36 -> 42: 4 regular + 2 OT. Carpenter 42 -> 48: 6 OT.
Regular rate unchanged, 23.74 (it doesn't depend on order).
- Operator (PROJ-A, per-classification floor): 2 x 15.00 = 30.00.
- Carpenter (PROJ-B, weekly weighted only): 6 x 11.87 = 71.22.
Premium 101.22. Gross 1152.00 + 137.52 + 101.22 = **1390.74**. The sequence decides which line carries overtime, and the
same entries always give the same split (SPEC §4.2; invariant 6.2 #6).

## Every setting combination for run A (expected_matrix.yml)

Base: ST 1152.00 + cash 137.52 = 1289.52.

| Method | A floor | B excess | RR | Carpenter 2 h | Operator 6 h | Premium | Gross |
|---|---|---|---|---|---|---|---|
| weighted | per-classification | exclude | 1139.52/48 = 23.74 | 2 x 11.87 = 23.74 | 6 x max(11.87, 15.00) = 90.00 | 113.74 | 1403.26 |
| weighted | weekly only | exclude | 23.74 | 23.74 | 6 x 11.87 = 71.22 | 94.96 | 1384.48 |
| weighted | per-classification | include | 1152.00/48 = 24.00 | 2 x 12.00 = 24.00 | 6 x max(12.00, 15.00) = 90.00 | 114.00 | 1403.52 |
| weighted | weekly only | include | 24.00 | 24.00 | 6 x 12.00 = 72.00 | 96.00 | 1385.52 |
| rate in effect | any | exclude | n/a | 2 x 0.5 x 17.48 = 17.48 | 6 x 0.5 x 30.00 = 90.00 | 107.48 | 1397.00 |
| rate in effect | any | include | n/a | 2 x 0.5 x 18.00 = 18.00 | 90.00 | 108.00 | 1397.52 |

Settings that can't change run A: PROJ-A's excess-cash treatment (Operator B = WD base, no excess cash) and PROJ-B's floor
mode (0.5 x max(RR, 17.48) = 0.5 x RR, since RR >= 23.74 > 17.48). Rate in effect (29 U.S.C. § 207(g)(2)) pays 0.5 x the
line's OT-eligible basic rate and ignores the floor mode, which only applies to the weighted average.
