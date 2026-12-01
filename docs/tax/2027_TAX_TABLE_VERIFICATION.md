# 2027 Guam withholding import and verification

The IRS final publication still showed 2026 on November 30, 2026. The 2027 early release uses 2026 illustrations. Keep the pay-date year blocked until the final publication, Guam applicability, and the exact release digest have been reviewed. If a payroll cutoff comes first, use Dafne’s approved alternate process. [IRS final Publication 15-T](https://www.irs.gov/publications/p15t) · [2027 early release](https://www.irs.gov/pub/irs-dft/p15t--dft.pdf)

## Prepare the manifest

1. Save the final IRS PDF and compute its SHA-256. Prefer the year-specific archive URL (`https://www.irs.gov/pub/irs-prior/p15t--2027.pdf`) when available. Include the tax year in the revision text and record the printed worksheet and schedule page numbers. Confirm Guam applicability with Dafne.
2. Transcribe Worksheet 1A line 1g and every column of both automated schedules for all three filing statuses. Benjo checks each published row against the PDF, verifies the arithmetic in an independent spreadsheet, and reconciles a complete rehearsal.
3. Include the reviewed Social Security wage base and rates, Medicare rate, and Additional Medicare rate and threshold. Review the annual 401(k) limits separately using the existing super-admin workflow. [SSA contribution and benefit base](https://www.ssa.gov/oact/cola/cbb.html) · [IRS Notice 2026-66](https://www.irs.gov/pub/irs-drop/n-26-66.pdf)

The version 1 JSON manifest uses these fields.

| Object | Required fields |
|---|---|
| Root | `schema_version` (integer 1), `tax_year` (integer), `source`, `fica`, `filings` |
| `source` | `status` (`final`), matching integer `tax_year`, official IRS PDF `url`, publication `revision`, `pages` (array of printed page numbers), `sha256` (lowercase hex PDF hash) |
| `fica` | `ss_wage_base`, `ss_rate`, `medicare_rate`, `additional_medicare_rate`, `additional_medicare_threshold` |
| Each entry of `filings` | `filing_status` (`single`, `married`, or `head_of_household`), `standard_deduction` (line 1g adjustment), and `schedules` with `standard` and `step2` row arrays |
| Each row | `order` (integer starting at 1 in each schedule), `min_income` (A), `max_income` (B, `null` for the top band), `base_tax` (C), `rate` (D), `excess_threshold` (E) |

Enter amounts as quoted decimals with up to two fractional digits, and rates as quoted decimal fractions with up to five fractional digits. Preserve the printed values, including the published base tax even if multiplying the preceding bands gives a different amount.

## Inspect and stage the draft

From `api/`, run the dry run in the intended environment. It reports row counts, hashes, differences against the current configuration, and warnings for rows whose excess threshold differs from the lower bound or whose base tax differs from the cumulative calculation by more than $1. Check warnings against the published columns before applying.

```sh
MANIFEST=path/to/final-manifest.json SOURCE_PDF=path/to/final-publication.pdf bin/rails tax:import_worksheet_1a
```

The importer blocks standard bands that match the official 2026 tables or the latest previously verified year. If the final publication confirms the bands are intentionally unchanged, set `ALLOW_UNCHANGED_STANDARD_SCHEDULES=1` for the dry run and apply.

Apply the exact reviewed files using the manifest hash reported by that dry run and an active staff user's ID or email in `IMPORTED_BY`.

```sh
MANIFEST=path/to/final-manifest.json SOURCE_PDF=path/to/final-publication.pdf \
  MANIFEST_SHA256=reviewed_manifest_sha256 IMPORTED_BY=staff_user_id APPLY=1 bin/rails tax:import_worksheet_1a
```

An identical rerun preserves the row and its verification. To change imported rules, re-import the reviewed manifest with `REPLACE_REVIEW_DIGEST` from the dry run, `REPLACEMENT_APPROVAL` with a reference to the revised approval, and `REPLACEMENT_APPROVED_BY` with a different active staff user's ID or email. A replacement resets verification and requires a fresh review.

## Authorize payroll

- In **Tax Configuration**, open the pay-date year and review both schedules, the adjustments, the FICA values, and the source and rule hashes. Record Dafne’s decision against the exact build and review digest.
- Release the supported-year switch only through the separately approved activation, then use **Verify 2027 tax tables** with the signed source reference. Recalculate payroll drafts before approval or commitment.
- Run one checked parallel period per client before its first live calculation. Reconcile first-run withholding, net pay, funding, YTD, and liabilities before the next run. Keep reviewed retirement limits and statutory reporting releases on their respective approval paths.
