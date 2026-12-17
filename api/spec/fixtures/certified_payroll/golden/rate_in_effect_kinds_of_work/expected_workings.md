# rate_in_effect_kinds_of_work (CALCULATION_DESIGN.md §11.7.6)

Synthetic data. One `federal_dbra` layer, WD GU20260010 Mod 1: Laborer 11.45 + 0.00, Carpenter 17.48 + 1.25. Project
settings are the defaults (`per_classification_wd_floor`, `include_full_cash_rate`). The employee has two wage rates,
Night 20.00 and Day 15.00, and an advance overtime agreement (agreed December 1, 2025, effective January 1, 2026) that
covers both weeks. No fringe plan (P = 0).

## Resolution (SPEC §5.1; 29 CFR 5.31)

- Laborer at Night: B = max(11.45, 20.00) = 20.00; C = max(0, 11.45 + 0.00 - 20.00) = 0.
- Laborer at Day: B = max(11.45, 15.00) = 15.00; C = max(0, 11.45 + 0.00 - 15.00) = 0.
- Carpenter at Night: B = max(17.48, 20.00) = 20.00; C = max(0, 17.48 + 1.25 - 20.00) = 0.

No line pays cash in lieu, so there are no cash fringe rows.

## Which method (29 U.S.C. § 207(g)(2); 29 CFR 778.115, 778.207(b))

The rate in effect is allowed only for "two or more kinds of work for which different hourly ... rates have been
established". A night rate for the same work is a shift differential, not a different kind of work, and it belongs in the
regular rate (778.207(b)). CP-1.3b uses the rate in effect only when the week's lines are of two or more kinds
(classifications; private work is one kind) and no kind has more than one basic rate in the week.

- Run A: one kind (Laborer) at two rates (20.00 and 15.00). Not allowed: weighted average, agreement unused.
- Run B: two kinds, Carpenter at 20.00 only and Laborer at 15.00 only. Allowed: rate in effect.

## Run A, week of June 7 (45 h)

| Date | Line | Hours | Running | Reg | OT | ST basic |
|---|---|---|---|---|---|---|
| Mon 06-08 | Laborer, Night | 9 | 9 | 9 | 0 | 180.00 |
| Tue 06-09 | Laborer, Night | 9 | 18 | 9 | 0 | 180.00 |
| Wed 06-10 | Laborer, Night | 9 | 27 | 9 | 0 | 180.00 |
| Thu 06-11 | Laborer, Night | 9 | 36 | 9 | 0 | 180.00 |
| Fri 06-12 | Laborer, Day | 9 | 45 | 4 | 5 | 135.00 |
| | **Total** | **45** | | **40** | **5** | **855.00** |

Overtime = 45 - 40 = 5, the last 5 hours (29 U.S.C. § 207(a)(1); 40 U.S.C. § 3702(a)).

Regular rate = (36 x 20.00 + 9 x 15.00) / 45 = (720.00 + 135.00) / 45 = 855.00 / 45 = **19.00** exactly.
Premium per OT hour (per-classification floor): 0.5 x max(19.00, 11.45) = 9.50. 5 x 9.50 = **47.50**.

Gross 855.00 + 47.50 = **902.50**. Paying the rate in effect would give 5 x 0.5 x 15.00 = 37.50 and 892.50, which is
10.00 short.

Rows: regular "@ 20.00" 36 h = 720.00 and "@ 15.00" 9 h = 135.00 (two rates under one label get the rate suffix);
overtime "... OT premium" 5 h @ 9.50 = 47.50.

## Run B, week of June 14 (45 h)

| Date | Line | Hours | Running | Reg | OT | ST basic |
|---|---|---|---|---|---|---|
| Mon 06-15 | Carpenter, Night | 9 | 9 | 9 | 0 | 180.00 |
| Tue 06-16 | Carpenter, Night | 9 | 18 | 9 | 0 | 180.00 |
| Wed 06-17 | Carpenter, Night | 9 | 27 | 9 | 0 | 180.00 |
| Thu 06-18 | Carpenter, Night | 9 | 36 | 9 | 0 | 180.00 |
| Fri 06-19 | Laborer, Day | 9 | 45 | 4 | 5 | 135.00 |
| | **Total** | **45** | | **40** | **5** | **855.00** |

Rate in effect: the 5 overtime hours are Laborer work at 15.00, so the premium is 0.5 x 15.00 + 0.5 x 0 (no additions)
= 7.50 per hour. 5 x 7.50 = **37.50**. Gross 855.00 + 37.50 = **892.50**. The line records the agreement's id and facts.
