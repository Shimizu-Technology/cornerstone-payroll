# 2027 Payroll Tax Tables — CPA Review Packet

**To:** Dafne Shimizu, CPA  
**From:** Shimizu Technology (Cornerstone Payroll)  
**Date:** December 16, 2026 (ChST)  
**Status:** **FINAL IRS TABLES. AWAITING YOUR CONFIRMATION (BEFORE THE FIRST 2027 PAYDAY). NOT VERIFIED. NOT LIVE.**

---

## Summary

The IRS posted the **final 2027 Publication 15-T** on **December 9, 2026** (IRS forms list: revision 2027, posted 12/09/2026). The cover reads "For use in 2027" and carries no draft marks. The same file is served at `https://www.irs.gov/pub/irs-pdf/p15t.pdf` and at the year archive `https://www.irs.gov/pub/irs-prior/p15t--2027.pdf` (SHA-256 `5479773e0a48a8c68ccd435dd2bfb341bdbb94024fca07b3af07f273d22aed58`, 72 pages).

**The final tables are identical to the December 2 draft we prepared from.** We checked this three ways:

1. The day-of diff script (`scripts/tax/diff_final_pub15t.rb`) parsed Worksheet 1A line 1g and all 48 printed rows of the final PDF: **0 differences** from the draft.
2. A separate check read printed page 12 of the final PDF straight from its text and compared every cell of Attachment A (48 rows × 5 columns = 240 values): **0 differences**.
3. The full text of the final PDF matches the draft word for word. The only change is the removal of the "TREASURY/IRS AND OMB USE ONLY DRAFT" watermark.

The independent auditor (`audit_worksheet_1a_manifest.rb`, run in final mode, without `--allow-draft`) passed the final manifest against the final PDF. Its rule dataset SHA-256 is the same as the draft's (`e8e77ed2…`), which confirms that the rates, brackets, line 1g amounts and FICA figures are unchanged.

The final **2027 Form W-4** is also out: the IRS has served it at `https://www.irs.gov/pub/irs-pdf/fw4.pdf` since December 19, 2026 (Guam), "Created 12/17/26", Cat. No. 10220Q. Cornerstone already registers it (`api/app/services/w4_form_edition.rb`): paper entry from December 19, 2026, electronic signing from January 1, 2027. The W-4 affects employee forms, not the withholding tables.

**Nothing has been marked verified or enabled.** 2027 payroll stays blocked until you sign off and we follow the activation runbook (PR #941).

## What changed from 2026 to 2027

- **Worksheet 1A mechanics and Line 1g:** Unchanged. Line 1g remains **$12,900** for Married Filing Jointly and **$8,600** for Single, Married Filing Separately, and Head of Household (and **$0** when the Form W-4 Step 2 checkbox is checked). Annualization factors (`52 / 26 / 24 / 12`) and Steps 1–4 are unchanged.
- **Income tax withholding brackets (48 rows):** Indexed upward for inflation under **IRS Rev. Proc. 2026-35** (2027 standard deductions: $16,600 Single/MFS, $33,200 Married Filing Jointly, $24,925 Head of Household). Tax rates (0% and 10% through 37%) are unchanged. Because the brackets widened, employees with the same pay and W-4 elections will have slightly **less** income tax withheld per paycheck in 2027 (about $1 to $12 less per check at typical Guam wages, and up to about $23 less for a $204,000/yr earner; see Attachment B).
- **FICA (Social Security & Medicare):** The Social Security wage base increases from $184,500 to **$192,300** (final per SSA). Rates are unchanged: Social Security **6.2%** each for employee and employer (annual maximum **$11,922.60** each, up $483.60 from 2026); Medicare **1.45%** each with no wage cap; Additional Medicare Tax **0.9%** employee-only on wages above **$200,000**.
- **2027 401(k) limits (final — IRS Notice 2026-66, Nov. 12, 2026):** Elective deferral **$25,500** (+$1,000); age 50+ catch-up **$8,500** (+$500); age 60–63 enhanced catch-up **$11,750** (+$500); prior-year (2026) FICA wage threshold for mandatory Roth catch-up strictly over **$155,000** (+$5,000); §415(c) annual additions **$75,000** (+$3,000); §401(a)(17) compensation cap **$375,000** (+$15,000).

## What we are asking you to confirm

Please confirm each item in writing. Your sign-off is what allows 2027 to be marked verified.

1. **Withholding tables:** The 48 rows and line 1g amounts in Attachment A, taken from final 2027 Pub. 15-T (printed pages 10 and 12, PDF SHA-256 above).
2. **FICA and 401(k):** The Social Security wage base of $192,300 and the rates in Attachment C, and the Notice 2026-66 401(k) limits.
3. **Reasonableness check:** The 2026 vs. 2027 sample paycheck comparisons in Attachment B look as expected.
4. **Guam / DRT applicability:** The items in Attachment D.
5. **Staged digest:** After we stage the final tables as a draft in Tax Configuration, the **review digest** shown there matches the one we send you. We will send the digest and the release commit as soon as they are staged. They do not exist yet.

---

## Attachment A — All 48 Printed Rows (Final 2027 Pub. 15-T, Printed Page 12)

Source: Final 2027 IRS Publication 15-T (`https://www.irs.gov/pub/irs-prior/p15t--2027.pdf`, cover dated Dec. 2, 2026, posted Dec. 9, 2026, printed pages 10 and 12, SHA-256 `5479773e0a48a8c68ccd435dd2bfb341bdbb94024fca07b3af07f273d22aed58`). Every cell below was compared with the final PDF: 0 differences.  
**Important:** For the Step 2 checkbox schedules, Cornerstone preserves the exact rounded thresholds and base-tax amounts printed by the IRS, which are what employers are required to use.

### Married Filing Jointly

**Line 1g adjustment:** **$12,900** (Standard schedule) / **$0** (Step 2 checkbox schedule)

#### Standard Withholding Rate Schedule (Step 2 unchecked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $20,300 | $0.00 | 0% | $0 |
| 2 | $20,300 | $45,900 | $0.00 | 10% | $20,300 |
| 3 | $45,900 | $124,350 | $2,560.00 | 12% | $45,900 |
| 4 | $124,350 | $238,550 | $11,974.00 | 22% | $124,350 |
| 5 | $238,550 | $436,950 | $37,098.00 | 24% | $238,550 |
| 6 | $436,950 | $549,400 | $84,714.00 | 32% | $436,950 |
| 7 | $549,400 | $813,950 | $120,698.00 | 35% | $549,400 |
| 8 | $813,950 | — | $213,290.50 | 37% | $813,950 |

#### Form W-4, Step 2, Checkbox Schedule (Step 2 checked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $16,600 | $0.00 | 0% | $0 |
| 2 | $16,600 | $29,400 | $0.00 | 10% | $16,600 |
| 3 | $29,400 | $68,625 | $1,280.00 | 12% | $29,400 |
| 4 | $68,625 | $125,725 | $5,987.00 | 22% | $68,625 |
| 5 | $125,725 | $224,925 | $18,549.00 | 24% | $125,725 |
| 6 | $224,925 | $281,150 | $42,357.00 | 32% | $224,925 |
| 7 | $281,150 | $413,425 | $60,349.00 | 35% | $281,150 |
| 8 | $413,425 | — | $106,645.25 | 37% | $413,425 |

---

### Single or Married Filing Separately

**Line 1g adjustment:** **$8,600** (Standard schedule) / **$0** (Step 2 checkbox schedule)

#### Standard Withholding Rate Schedule (Step 2 unchecked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $8,000 | $0.00 | 0% | $0 |
| 2 | $8,000 | $20,800 | $0.00 | 10% | $8,000 |
| 3 | $20,800 | $60,025 | $1,280.00 | 12% | $20,800 |
| 4 | $60,025 | $117,125 | $5,987.00 | 22% | $60,025 |
| 5 | $117,125 | $216,325 | $18,549.00 | 24% | $117,125 |
| 6 | $216,325 | $272,550 | $42,357.00 | 32% | $216,325 |
| 7 | $272,550 | $669,375 | $60,349.00 | 35% | $272,550 |
| 8 | $669,375 | — | $199,237.75 | 37% | $669,375 |

#### Form W-4, Step 2, Checkbox Schedule (Step 2 checked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $8,300 | $0.00 | 0% | $0 |
| 2 | $8,300 | $14,700 | $0.00 | 10% | $8,300 |
| 3 | $14,700 | $34,313 | $640.00 | 12% | $14,700 |
| 4 | $34,313 | $62,863 | $2,993.50 | 22% | $34,313 |
| 5 | $62,863 | $112,463 | $9,274.50 | 24% | $62,863 |
| 6 | $112,463 | $140,575 | $21,178.50 | 32% | $112,463 |
| 7 | $140,575 | $338,988 | $30,174.50 | 35% | $140,575 |
| 8 | $338,988 | — | $99,618.88 | 37% | $338,988 |

*Rounding note for Benjo and CPA review:* On Single Step 2 rows 4–8, the IRS rounds half-dollar bracket boundaries up to whole dollars (`$34,312.50 → $34,313`, `$62,862.50 → $62,863`, `$112,462.50 → $112,463`, `$338,987.50 → $338,988`) while printing Column C as half of the unrounded Standard base tax. That creates small printed cumulative differences of `-$0.06` (rows 4–6), `+$0.10` (row 7), and `-$0.07` (row 8) — the same pattern the IRS used in 2026. Cornerstone uses the exact printed Column C amounts verbatim.

---

### Head of Household

**Line 1g adjustment:** **$8,600** (Standard schedule) / **$0** (Step 2 checkbox schedule)

#### Standard Withholding Rate Schedule (Step 2 unchecked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $16,325 | $0.00 | 0% | $0 |
| 2 | $16,325 | $34,575 | $0.00 | 10% | $16,325 |
| 3 | $34,575 | $85,975 | $1,825.00 | 12% | $34,575 |
| 4 | $85,975 | $125,425 | $7,993.00 | 22% | $85,975 |
| 5 | $125,425 | $224,625 | $16,672.00 | 24% | $125,425 |
| 6 | $224,625 | $280,875 | $40,480.00 | 32% | $224,625 |
| 7 | $280,875 | $677,675 | $58,480.00 | 35% | $280,875 |
| 8 | $677,675 | — | $197,360.00 | 37% | $677,675 |

#### Form W-4, Step 2, Checkbox Schedule (Step 2 checked)

| Row | Col A: At least | Col B: But less than | Col C: Base tax | Col D: Plus % | Col E: Of excess over |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | $0 | $12,463 | $0.00 | 0% | $0 |
| 2 | $12,463 | $21,588 | $0.00 | 10% | $12,463 |
| 3 | $21,588 | $47,288 | $912.50 | 12% | $21,588 |
| 4 | $47,288 | $67,013 | $3,996.50 | 22% | $47,288 |
| 5 | $67,013 | $116,613 | $8,336.00 | 24% | $67,013 |
| 6 | $116,613 | $144,738 | $20,240.00 | 32% | $116,613 |
| 7 | $144,738 | $343,138 | $29,240.00 | 35% | $144,738 |
| 8 | $343,138 | — | $98,680.00 | 37% | $343,138 |

---

## Attachment B — Example Paycheck Comparisons (2026 vs. 2027)

All examples below use **synthetic employees** with standard 2020+ Form W-4 elections (Steps 3, 4(a), 4(b), and 4(c) all `$0`) so the table isolates the pure effect of the 2027 tax-table inflation update. Figures were calculated directly by Cornerstone's Worksheet 1A engine (`GuamTaxCalculatorV2`) and cross-checked against the independent auditor. On Dec 16, 2026 every 2027 figure was recomputed from the final manifest with a separate formula: all 11 match to the cent.

| Synthetic Example | Filing Status | Pay Frequency | Step 2 Box | Gross / Check | Annualized Gross | 2026 Withholding | 2027 Withholding | Change / Check | Change / Year |
| --- | --- | --- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Hourly retail / hospitality | Single | Biweekly (26) | No | $1,000.00 | $26,000.00 | $38.08 | $36.15 | -$1.93 | -$50.18 |
| Hourly office / admin | Single | Biweekly (26) | No | $1,600.00 | $41,600.00 | $108.15 | $105.54 | -$2.61 | -$67.86 |
| Two-job hourly worker | Single | Biweekly (26) | Yes | $1,200.00 | $31,200.00 | $102.08 | $100.77 | -$1.31 | -$34.06 |
| Salaried staff | Single | Semimonthly (24) | No | $2,500.00 | $60,000.00 | $209.17 | $206.33 | -$2.84 | -$68.16 |
| Salaried staff, two jobs | Single | Semimonthly (24) | Yes | $2,500.00 | $60,000.00 | $366.04 | $360.19 | -$5.85 | -$140.40 |
| Married single-earner | MFJ | Biweekly (26) | No | $2,500.00 | $65,000.00 | $132.31 | $127.08 | -$5.23 | -$135.98 |
| Married dual-earner | MFJ | Biweekly (26) | Yes | $2,500.00 | $65,000.00 | $216.15 | $213.54 | -$2.61 | -$67.86 |
| Married salaried manager | MFJ | Semimonthly (24) | No | $4,000.00 | $96,000.00 | $298.33 | $292.67 | -$5.66 | -$135.84 |
| Married dual-earner pro | MFJ | Semimonthly (24) | Yes | $4,000.00 | $96,000.00 | $512.08 | $500.40 | -$11.68 | -$280.32 |
| Head of Household staff | HoH | Biweekly (26) | No | $2,000.00 | $52,000.00 | $114.92 | $110.92 | -$4.00 | -$104.00 |
| Senior executive (above SS cap) | MFJ | Semimonthly (24) | No | $8,500.00 | $204,000.00 | $1,134.17 | $1,110.79 | -$23.38 | -$561.12 |

**High-earner FICA note (for the $204,000/yr example):**  
On every paycheck up to the wage cap, Social Security tax is still 6.2% (`$527.00` on an `$8,500` check). Because the Social Security wage base rises from `$184,500` to `$192,300`, an employee earning `$204,000/yr` reaches the cap one check later in the year and pays **$483.60 more** in annual Social Security tax in 2027 (`$11,922.60` vs. `$11,439.00`), matched by `$483.60` from the employer. Medicare (1.45%) and Additional Medicare Tax (0.9% above `$200,000`, or `$36.00/yr` on `$204,000`) are unchanged.

**Engine cross-check (30 golden test cases):**  
In addition to the 11 examples above, we ran Cornerstone's Worksheet 1A engine across all 30 golden test cases covering all 6 schedules, all 4 pay frequencies (weekly, biweekly, semimonthly, monthly), W-4 Steps 2/3/4(a)/4(b)/4(c), and zero-floor boundaries. All **30 of 30 cases** matched the independent formula auditor to the exact penny (`$0.00` difference). On Dec 16, 2026 the auditor recomputed all 30 from the final manifest (same cents), and the engine passed them again (`worksheet_1a_final_2027_spec.rb`, 4/4, PR #941).

---

## Attachment C — 2027 FICA, 401(k), and Related Tax Parameters

### FICA (SSA Final)

| Parameter | 2026 | 2027 | Status |
| --- | ---: | ---: | --- |
| Social Security wage base | $184,500 | **$192,300** | Final (SSA) |
| Social Security rate (employee / employer) | 6.20% / 6.20% | **6.20% / 6.20%** | Unchanged |
| Social Security annual max (each) | $11,439.00 | **$11,922.60** | Final (+$483.60 each) |
| Medicare rate (employee / employer) | 1.45% / 1.45% | **1.45% / 1.45%** | Unchanged (no wage cap) |
| Additional Medicare Tax (employee only) | 0.90% over $200,000 | **0.90% over $200,000** | Unchanged |

### 401(k) Retirement Plan Limits (IRS Notice 2026-66, Nov. 12, 2026)

| Limit | 2026 (Notice 2025-67) | 2027 (Notice 2026-66) | Status |
| --- | ---: | ---: | --- |
| Regular employee elective deferral | $24,500 | **$25,500** | **Final** |
| Age 50+ catch-up allowance | $8,000 | **$8,500** | **Final** |
| Age 60–63 enhanced catch-up allowance | $11,250 | **$11,750** | **Final** |
| Prior-year FICA wage threshold for mandatory Roth catch-up | > $150,000 | **> $155,000** | **Final** (looks at 2026 FICA wages) |
| Combined annual additions limit (§415(c)) | $72,000 | **$75,000** | **Final** |
| Employer contribution compensation cap (§401(a)(17)) | $360,000 | **$375,000** | **Final** |

### Related 2027 Inflation Parameters (IRS Rev. Proc. 2026-35 — Reference Only)

- **Standard deductions:** $16,600 (Single / MFS), $33,200 (MFJ / QSS), $24,925 (Head of Household).
- **Child tax credit (Form W-4 Step 3(a)):** **$2,300** per qualifying child (§3.05; matches the final 2027 Form W-4, which Cornerstone registers with $2,300 per child).
- **Form 1099-NEC reporting threshold:** **$2,100** (§3.52; held pending Guam DRT applicability confirmation).

---

## Attachment D — Guam / DRT Applicability Questions for Written Confirmation

Per the day-of runbook (`docs/tax/2027_FINAL_TABLES_DAY_OF.md`), please confirm each item below in writing (with any DRT correspondence attached to Cornerstone's restricted sign-off folder):

1. **Mirror-code withholding tables (48 U.S.C. §1421i):** Confirm Guam applies final federal 2027 Publication 15-T (Worksheet 1A and the 48 Automated Percentage Method rows) as mirrored Guam territorial income tax withholding, and note whether any separate Guam DRT notice is expected.
2. **2027 Form W-4 and exempt renewal dates:** Confirm Guam applies final 2027 federal Form W-4 (including the $2,300 Step 3(a) child amount) and the exempt-status renewal deadlines (**February 16, 2027** for 2026 exempt claims; **February 15, 2028** for 2027 exempt claims).
3. **Form 1099-NEC $2,100 threshold:** Confirm whether Guam DRT adopts the $2,100 1099-NEC reporting threshold for 2027 (Rev. Proc. 2026-35 §3.52) before we seed it into Cornerstone.
4. **Qualified tips / overtime reporting (P.L. 119-21 — W-2 Box 12 TP/TT):** Confirm that Cornerstone should keep the 2027 native Box 12 TP/TT proposals switch **off** until Guam DRT confirms local reporting rules.
5. **Initial 2027 live payroll scope:** Confirm that initial 2027 Cornerstone go-live covers ordinary pooled wages and 2020+ Forms W-4, and that any standalone supplemental runs, pre-2020 W-4s, or special elections remain routed through your alternate procedure if needed.
6. **Dec 24 fallback & DRT escalation:** Confirm the **December 24, 2026** fallback trigger date, the named alternate payroll route for any early-January payday whose cutoff cannot wait, and written escalation to Guam DRT (`pinadmin@revtax.guam.gov` / Income Tax Branch) if neither final federal 2027 Pub. 15-T nor a DRT notice has posted by Dec 24.

---

## Attachment E — Audit Trail (Final Edition) & Remaining Steps

Regenerated on December 16, 2026 from the final IRS PDF. The draft-edition values are kept below for comparison only. **Do not use them for verification.**

| Artifact | Final edition (use these) | Dec 2 draft (reference only) |
| --- | --- | --- |
| Source PDF | `https://www.irs.gov/pub/irs-prior/p15t--2027.pdf` (same bytes as `irs-pdf/p15t.pdf`), 72 pages, posted Dec 9, 2026 | `https://www.irs.gov/pub/irs-dft/p15t--dft.pdf`, 73 pages |
| PDF SHA-256 | `5479773e0a48a8c68ccd435dd2bfb341bdbb94024fca07b3af07f273d22aed58` | `2a75936d3a14a520b75ca699cc8d95ab07071b7270d54d7972a7211a9d78d6b3` |
| Manifest SHA-256 | `49e07f5acbf39b9d10f070fa3bed033d9fcf607d64d16b01e0fc5c3bbbbde100` (`manifest_2027_final.json`, also committed as `api/spec/fixtures/worksheet_1a/final_2027.json` in PR #941) | `6673cf6dd1bb524eec20c852a48fa54e517bf878051aafcc2bc5e288f4871dc2` |
| Rule dataset SHA-256 (48 rows + FICA + line 1g) | `e8e77ed282025373326f718ecfeda527c4d3c195d75415806cb36795fe8035a9` | same |
| Day-of diff (`diff_final_pub15t.rb`) | `FINAL (no draft markers)`, cover and tables say 2027, 48 rows (`8/8` × 3), **0 diffs** | — |
| Independent auditor (`audit_worksheet_1a_manifest.rb`, final mode) | `source_pdf_matched: true`, 48 rows, `matches_2026_standard: false`, 0 warnings | passed with `--allow-draft` |
| Benjo's CSVs | `benjo_2027_rows_48.csv` and `benjo_2027_golden_30.csv` regenerated from the final PDF; **Benjo's row and formula check still to come** | prep copies |
| Engine (`GuamTaxCalculatorV2`) | 30/30 golden cases and every band boundary to the cent (`worksheet_1a_final_2027_spec.rb`, 4/4); a $10 typo in one base tax makes it fail | 30/30, 11/11 |
| Review digest (Tax Configuration) | **Not yet.** Produced when the final manifest is staged as a draft (runbook Step 5) | — |

The manifest's revision text is `IRS Publication 15-T (For use in 2027), Dec 2, 2026`, the printed cover date of the final edition.

### What happens next

The order changed on December 20, 2026. An independent model review of the tables replaces Benjo's check and your sign-off as the gate before PR #941 merges. Merging still does not turn on 2027 payroll: 2027 stays blocked until an administrator marks the 2027 tables verified with your signed note.

1. **Independent review (before merge):** A second model family audits the 48 rows and the 30-case formula sheet against the final PDF. PR #941 merges only after it passes and the required checks are green.
2. **Merge and deploy PR #941 (runbook Step 7):** The supported-year switch ships. 2027 payroll stays blocked.
3. **Stage as a draft (Step 5):** We import the final manifest into production as a **draft**. We record the `review_digest` and send it to you.
4. **Your confirmation (Step 6), before the first 2027 payday:** You confirm the items under "What we are asking you to confirm" and the digest, in writing. Benjo's row and formula check is still welcome and goes with it, but no longer blocks the merge.
5. **Activation (Steps 8–9):** An administrator compares the on-screen digest with the one you signed, pastes your signed note, and marks 2027 verified. Each client is then rehearsed in a Test Workspace before its first live 2027 payroll.
