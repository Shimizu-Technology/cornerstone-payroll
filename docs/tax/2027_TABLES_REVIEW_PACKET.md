# 2027 Payroll Tax Tables — CPA Review Packet (Draft Prep)

**To:** Dafne Shimizu, CPA  
**From:** Shimizu Technology (Cornerstone Payroll)  
**Date:** December 9, 2026 (ChST)  
**Status:** **PRELIMINARY REVIEW ONLY — DRAFT IRS TABLES. NOT VERIFIED. NOT LIVE.**

---

## Summary

The IRS posted a revised early-release draft of **2027 Publication 15-T** (`p15t--dft.pdf`, dated December 2, 2026; updated December 9, 2026 ChST). Unlike the earlier November 12 draft, which still used 2026 example figures, this release prints the actual 2027 Annual Percentage Method withholding tables (printed page 12) and Worksheet 1A (printed page 10).

The document is still stamped **"DRAFT — NOT FOR FILING."** The IRS's official final link (`irs-pdf/p15t.pdf`) still serves the 2026 edition.

**Nothing has been marked verified or enabled in production.** Cornerstone Payroll blocks 2027 live payroll and refuses to verify from a draft IRS link. We prepared the draft tables, audit worksheets, and sample paycheck comparisons now so that once the IRS posts the final edition, all that remains is confirming no numbers changed, staging the final tables as a draft, and recording your sign-off.

## What changed from 2026 to 2027

- **Worksheet 1A mechanics and Line 1g:** Unchanged. Line 1g remains **$12,900** for Married Filing Jointly and **$8,600** for Single, Married Filing Separately, and Head of Household (and **$0** when the Form W-4 Step 2 checkbox is checked). Annualization factors (`52 / 26 / 24 / 12`) and Steps 1–4 are unchanged.
- **Income tax withholding brackets (48 rows):** Indexed upward for inflation under **IRS Rev. Proc. 2026-35** (2027 standard deductions: $16,600 Single/MFS, $33,200 Married Filing Jointly, $24,925 Head of Household). Tax rates (0% and 10% through 37%) are unchanged. All 48 printed rows match the Rev. Proc. 2026-35 projection with zero discrepancies. Because the brackets widened, employees with the same pay and W-4 elections will have slightly **less** income tax withheld per paycheck in 2027 (about $1 to $12 less per check at typical Guam wages, and up to about $23 less for a $204,000/yr earner; see Attachment B).
- **FICA (Social Security & Medicare):** The Social Security wage base increases from $184,500 to **$192,300** (final per SSA; confirmed in IRS draft 2027 Pub. 15, Oct. 14, 2026). Rates are unchanged: Social Security **6.2%** each for employee and employer (annual maximum **$11,922.60** each, up $483.60 from 2026); Medicare **1.45%** each with no wage cap; Additional Medicare Tax **0.9%** employee-only on wages above **$200,000**.
- **2027 401(k) limits (final — IRS Notice 2026-66, Nov. 12, 2026):** Elective deferral **$25,500** (+$1,000); age 50+ catch-up **$8,500** (+$500); age 60–63 enhanced catch-up **$11,750** (+$500); prior-year (2026) FICA wage threshold for mandatory Roth catch-up strictly over **$155,000** (+$5,000); §415(c) annual additions **$75,000** (+$3,000); §401(a)(17) compensation cap **$375,000** (+$15,000).

## What we are asking you to confirm

**For advance review now (nothing goes live from this step):**

1. **Guam / DRT applicability:** Confirm the mirror-code items in Attachment D (application of 2027 Pub. 15-T and Form W-4, exempt W-4 renewal dates, $2,100 Form 1099-NEC threshold, and keeping 2027 Box 12 TP/TT native proposals off pending DRT rules).
2. **Already-final limits:** Confirm approval to load the final 2027 Notice 2026-66 401(k) limits into Tax Configuration ahead of final Pub. 15-T, and confirm the $192,300 SSA Social Security wage base.
3. **Reasonableness check:** Review the 2026 vs. 2027 sample paycheck comparisons in Attachment B and flag anything unexpected.
4. **Dec 24 fallback trigger:** Confirm that if final 2027 Pub. 15-T is not posted by **December 24, 2026**, we hold Cornerstone's 2027 payroll blocked and follow your approved alternate procedure (with written DRT escalation if needed) for clients with a Jan 1–2, 2027 payday (processed around Dec 28, 2026).

**After the final 2027 Pub. 15-T posts (before any 2027 payroll runs):**

- We will run our day-of diff check against the final IRS PDF, have Benjo verify the final PDF rows and 30-case formula spreadsheet, stage the final tables as a **draft** in Tax Configuration, and send you the exact final PDF hash and review digest for written sign-off.
- **No 2027 table will be marked verified or used for live payroll until the final edition posts and you sign.**

---

## Attachment A — All 48 Printed Rows (2027 Draft Pub. 15-T, Printed Page 12)

Source: Early-release draft 2027 IRS Publication 15-T (`https://www.irs.gov/pub/irs-dft/p15t--dft.pdf`, Dec. 2, 2026, printed pages 10 and 12).  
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

## Attachment B — Example Paycheck Comparisons (2026 Final vs. 2027 Draft)

All examples below use **synthetic employees** with standard 2020+ Form W-4 elections (Steps 3, 4(a), 4(b), and 4(c) all `$0`) so the table isolates the pure effect of the 2027 tax-table inflation update. Figures were calculated directly by Cornerstone's Worksheet 1A engine (`GuamTaxCalculatorV2`) and cross-checked against the independent auditor.

| Synthetic Example | Filing Status | Pay Frequency | Step 2 Box | Gross / Check | Annualized Gross | 2026 Withholding | 2027 Draft Withholding | Change / Check | Change / Year |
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
In addition to the 11 examples above, we ran Cornerstone's Worksheet 1A engine across all 30 golden test cases covering all 6 schedules, all 4 pay frequencies (weekly, biweekly, semimonthly, monthly), W-4 Steps 2/3/4(a)/4(b)/4(c), and zero-floor boundaries. All **30 of 30 cases** matched the independent formula auditor to the exact penny (`$0.00` difference).

---

## Attachment C — 2027 FICA, 401(k), and Related Tax Parameters

### FICA (SSA Final / IRS Draft 2027 Pub. 15, Oct. 14, 2026)

| Parameter | 2026 | 2027 | Status |
| --- | ---: | ---: | --- |
| Social Security wage base | $184,500 | **$192,300** | Final (SSA); confirmed in draft 2027 Pub. 15 |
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
- **Child tax credit (Form W-4 Step 3(a)):** **$2,300** per qualifying child (§3.05; awaiting final 2027 Form W-4 before electronic W-4 registration).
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

## Attachment E — Draft Prep Audit Trail & Final-Day Process

> **DO NOT USE THESE HASHES FOR PRODUCTION VERIFICATION.**  
> These hashes identify the **December 2, 2026 early-release draft** prepared for advance review. Final verification must use the hashes generated from the official final IRS PDF.

| Artifact (held in local/restricted prep folder) | Value / Status |
| --- | --- |
| Draft source PDF (`p15t--dft.pdf`, 73 pages) | `https://www.irs.gov/pub/irs-dft/p15t--dft.pdf` (cover Dec 2, 2026; modified Dec 9, 2026 ChST) |
| Draft PDF SHA-256 | `2a75936d3a14a520b75ca699cc8d95ab07071b7270d54d7972a7211a9d78d6b3` |
| Draft manifest (`manifest_2027_draft.json`) SHA-256 | `6673cf6dd1bb524eec20c852a48fa54e517bf878051aafcc2bc5e288f4871dc2` |
| Rule dataset SHA-256 (all 48 rows + FICA + line 1g) | `e8e77ed282025373326f718ecfeda527c4d3c195d75415806cb36795fe8035a9` |
| Independent auditor check (`audit_worksheet_1a_manifest.rb`) | Passed with `--allow-draft`; `source_pdf_matched: true`; 48 rows (`8/8` × 3); `matches_2026_standard: false`; 0 math warnings |
| Benjo's prep CSVs (generated for advance review) | `benjo_2027_rows_48.csv` (48 rows) and `benjo_2027_golden_30.csv` (30 cases with live Excel formulas) |
| Cornerstone engine verification (`GuamTaxCalculatorV2`) | **30 / 30** golden cases matched (`$0.00` diff); **11 / 11** synthetic Guam paycheck comparisons computed |

### What happens on final release day

Once the IRS posts the final 2027 Publication 15-T:

1. **One-command final diff:** Run `ruby scripts/tax/diff_final_pub15t.rb --draft-manifest tmp/tax-2027/manifest_2027_draft.json --write-final-manifest tmp/tax-2027/manifest_2027_final.json`. The script downloads the final PDF, verifies there are no draft marks and the cover/tables say 2027, compares Line 1g and all 48 rows against this draft, and writes the final manifest JSON only if all checks pass.
2. **Benjo's final sign-off (Step 3–4):** Re-run `scripts/tax/audit_worksheet_1a_manifest.rb` (without `--allow-draft`) against the final PDF and final manifest; Benjo signs off on the final PDF hash, 48 rows, and 30-case formula sheet.
3. **Stage as draft in Tax Configuration (Step 5):** Import the final manifest into production as a **draft** (live 2027 payroll stays blocked) and capture the live `review_digest`.
4. **Dafne's final sign-off & go-live (Step 6–9):** You inspect the staged 2027 rows and `review_digest` in Tax Configuration, sign off in writing, we deploy the supported-year switch PR (`year.to_i <= 2027`), mark 2027 verified with your signed source note, and run a Test Workspace rehearsal per client before live 2027 payroll.
