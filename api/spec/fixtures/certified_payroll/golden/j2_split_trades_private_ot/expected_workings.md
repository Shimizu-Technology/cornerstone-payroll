# j2_split_trades_private_ot (CALCULATION_DESIGN.md §7.1, §11.7.1)

## Straight time and cash fringe (CP-1.3a, unchanged)

Employee base 15.00.
Laborer: B = max(11.45, 15.00) = 15.00; C = max(0, 11.45 + 0.00 - 15.00 - 0) = 0.
Carpenter: B = max(17.48, 15.00) = 17.48; C = max(0, 17.48 + 1.25 - 17.48 - 0) = 1.25.
Private: B = 15.00, C = 0.
Lines: 8x15=120.00; 8x15=120.00; 4x15=60.00; 4x17.48=69.92 (+4x1.25=5.00); 8x17.48=139.84 (+10.00); 4x17.48=69.92 (+5.00); 6x15=90.00; 4x15=60.00.
Every product is exact to the cent, so k = 0 in the workweek.
ST total 729.68; cash 20.00. Rows: Laborer 20 h = 300.00; Carpenter 16 h = 279.68; Private 10 h = 150.00; fringe 16 units = 20.00.

## Overtime (CP-1.3b)

Why the expected values changed: CP-1.3a paid this 46-hour week at straight time only and blocked approval (G5).
CP-1.3b pays the overtime the law requires: 29 U.S.C. § 207(a)(1) and 22 GCA § 3107(a) for every hour over 40,
and 40 U.S.C. § 3702(a) / 29 CFR 5.5(b)(1) on covered work.

Threshold: min(40, federal_dbra v1 weekly 40) = 40; no daily threshold; no company workweek row, so 40.

Hours in SPEC §4.2 order (work_date, started_at NULLS LAST, sequence_in_day): running total
8, 16, 20 (Wed 07:00 Laborer), 24 (Wed 11:00 Carpenter), 32, 36 (Fri seq 1 Carpenter), 42 (Fri seq 2 private), 46 (Sat private).
Fri private line crosses 40: 4 regular + 2 overtime. Sat private: 4 overtime. Overtime = 46 - 40 = 6.

Method: weighted average, the only method certified overtime uses (29 CFR 778.115).

OT-eligible basic rate (SPEC §5.2 step 3), default include_full_cash_rate: each line's applied basic.
(exclude_up_to_wd_fringe gives the same rates here: Laborer offset = min(15.00 - 11.45, max(0.00 - 0 - 0, 0)) = 0;
Carpenter offset = min(max(17.48 - 17.48, 0), ...) = 0.)

Regular rate = sum(rate x hours) / hours = 729.68 / 46 = 15.862608695652... (carried as the exact fraction 729.68/46).
Premium per OT hour (29 CFR 778.115; fringe excluded per 29 CFR 5.32): the OT hours are on private lines, so 0.5 x RR
= 364.84/46 = 7.931304347826... per hour (displayed 7.9313).

Premium, exact: Fri 2 x 7.9313043478... = 15.8626086956...; Sat 4 x 7.9313043478... = 31.7252173913...
Week total exact 47.5878260869... -> rounded once, half up: 47.59.
Cents (SPEC §5.2 step 7): floors 1586 + 3172 = 4758; k = 4759 - 4758 = 1; remainders 0.2609 (Fri), 0.5217 (Sat),
so Sat gets the cent: Fri 15.86, Sat 31.73.

Paycheck: hours_worked 40.00, overtime_hours 6.00.
Rows: regular rows as above (straight time on every hour); overtime "Private work OT premium" 6.00 h @ 7.9313 = 47.59.
Gross 729.68 + 20.00 + 47.59 = 797.27. Approval allowed.

## Every setting combination (expected_matrix.yml)

- Any floor mode, any excess-cash treatment: as above, premium 47.59, gross 797.27.
  The floor mode doesn't reach private lines (SPEC §5.2 step 6: private lines use 0.5 x RR).

## Weekly report (CP-1.5)

Project A, week Sunday 2026-06-07 to Saturday 2026-06-13, report #1 (the project's first number).

Rows are one per worker per classification per applied basic rate (SPEC §6 item 1):

- Laborer at 15.00 (the employee's base beats the 11.45 floor): Mon 8, Tue 8, Wed 4 = 20 ST hours, no OT
  (the week's 6 OT hours fall on the private Friday and Saturday lines). Project gross 20 × 15.00 = 300.00. No fringe.
- Carpenter at 17.48: Wed 4, Thu 8, Fri 4 = 16 ST hours. Cash in lieu (Column 6C, weekly total) 16 × 1.25 = 20.00.
  Project gross 16 × 17.48 + 20.00 = 279.68 + 20.00 = 299.68.

Totals: 36 ST hours, 0 OT hours, cash 20.00, project gross 300.00 + 299.68 = 599.68 (the 10 private hours and
47.59 OT premium stay off the project). All Work gross is the paycheck's 797.27; deductions and net are the
paycheck's own figures. Header WD: GU20260010 Mod 1 only.
