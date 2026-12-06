# 2027 Final Tax Tables & Form W-4 — Day-Of Runbook

**Goal:** Move Cornerstone Payroll from "IRS posts final 2027 Publication 15-T and Form W-4" to "first 2027 live payroll can run and electronic W-4 signing stays open on Jan 1, 2027 (ChST)" without a scramble.

**Deadlines (Guam time / ChST):**
- **Dec 24, 2026:** Target CPA sign-off and fallback trigger date. Spike's first 2027 payday (Jan 1–2, 2027) processes around **Dec 28, 2026**.
- **Dec 31, 2026 23:59 ChST (2026-12-31T13:59Z):** Hard deadline to merge and deploy PR #811 (final 2027 Form W-4 edition). Without a registered 2027 edition, electronic W-4 signing blocks automatically at **Jan 1, 2027 00:00 ChST** (`W4GoLiveGates#ceremony_check` returns `:no_edition`).

**What is already merged on `main`:**
- PR #703: 2027 verification guard (`AnnualTaxConfig.supported_withholding_year?(year)` returns `false` for `year > 2026`), blocking live calculation, approval, commit, and verification.
- PR #713: Year-independent Worksheet 1A engine (`Worksheet1a`, `Worksheet1aImport`, `tax:import_worksheet_1a`, dual standard + Step 2(c) schedules with published A/B/C/D/E columns, review digest, and Tax Configuration review UI). **No schema migration is needed on day-of.**
- PR #813 (ref #790): Draft 2027 Box 12 TP/TT native proposals (shipped **off** by default; keep off until CPA confirms Guam reporting rules).

---

## Timeline, owners, and time estimates

| Step | Action | Owner | Est. time | Can start before final Pub 15-T? |
| --- | --- | --- | --- | --- |
| 0 | Load final 2027 401(k) limits (Notice 2026-66) & confirm #865 SS wage base | Leon (Super Admin) + Dafne | 15 min | **Yes — already final** |
| 1 | Download final IRS Pub 15-T PDF, verify no draft marks, hash PDF | Leon | 15 min | No (waits on IRS) |
| 2 | Extract Worksheet 1A line 1g + 48 schedule rows into version-1 JSON manifest | Leon | 30–45 min | No |
| 3 | Run independent manifest auditor & generate Benjo's 48-row + 30-case CSVs | Leon | 10 min | No |
| 4 | Independent PDF row check & spreadsheet formula audit (48 rows + 30 cases) | Benjo | 1.5–2 hr | No |
| 5 | Stage manifest in production (`tax:import_worksheet_1a`, draft only) & capture `review_digest` | Leon | 15 min | No |
| 6 | CPA review & signed approval of build, `review_digest`, FICA, retirement, Guam applicability | Dafne | 30–60 min | Prep memo now; sign after Step 5 |
| 7 | Open, test, merge, and deploy the supported-year switch PR (`year.to_i <= 2027`) | Leon (Lead) | 1.5–2 hr (incl. CI + quiet deploy) | Prep PR now; merge after Step 6 |
| 8 | Verify 2027 tax tables in UI & confirm `production:readiness` + `tax:readiness_report` green | Dafne (or Leon on signed authority) | 15 min | After Step 7 |
| 9 | Per-client noncommittable rehearsal (Test Workspace) & reconciliation | Mark + Benjo | 30–45 min/client | After Step 8 (or local/staging before Step 7) |
| 10 | Register final 2027 Form W-4 edition via PR #811 & deploy before Jan 1 ChST | Leon (Lead) | 2–3 hr (incl. CI + `time-shift.yml` + deploy) | Independent of Pub 15-T; waits on final Form W-4 |

**Total critical path (Pub 15-T final drop → first client cleared to run live):** ~5–6 hours elapsed (if Benjo and Dafne are on standby and production meets the 2-hour quiet deploy gate).

---

## Authoritative sources

| Source | Official URL(s) | Status (as of Dec 6, 2026) | What to pull |
| --- | --- | --- | --- |
| **IRS Publication 15-T (2027)** | Landing: `https://www.irs.gov/publications/p15t`<br>Current final PDF: `https://www.irs.gov/pub/irs-pdf/p15t.pdf`<br>Preferred year archive: `https://www.irs.gov/pub/irs-prior/p15t--2027.pdf`<br>*(Draft ref only — never verify: `https://www.irs.gov/pub/irs-dft/p15t--dft.pdf`)* | Early release (Nov 12, 2026) illustrates p. 12 with **2026** figures. Wait for final. | Worksheet 1A line 1g adjustments (MFJ / Single & HoH) and all 6 automated percentage-method tables (48 rows: A, B, C, D, E), exact printed page numbers, revision date, SHA-256. |
| **SSA 2027 Wage Base** | `https://www.ssa.gov/oact/cola/cbb.html`<br>`https://www.ssa.gov/news/en/cola/factsheets/2027.html` | **Final** | SS wage base **$192,300** (6.2% employee, 6.2% employer, max $11,922.60 each). Medicare **1.45%** each; Additional Medicare **0.9%** employee-only > **$200,000**. |
| **IRS Rev. Proc. 2026-35** | `https://www.irs.gov/pub/irs-drop/rp-26-35.pdf`<br>`https://www.irs.gov/irb/2026-48_irb` | **Final** | Cross-check 2027 tax-return parameters: standard deductions $16,600 (Single/MFS), $33,200 (MFJ/QSS), $24,925 (HoH); child credit **$2,300** (§3.05); 1099-NEC threshold **$2,100** (§3.52). |
| **IRS Notice 2026-66** | `https://www.irs.gov/pub/irs-drop/n-26-66.pdf` | **Final** (Nov 12, 2026) | 2027 401(k) limits: elective deferral **$25,500**, age 50+ catch-up **$8,500**, age 60–63 enhanced catch-up **$11,750**, prior-year (2026) FICA wage threshold for mandatory Roth catch-up strictly > **$155,000**, §415(c) annual additions **$75,000**, §401(a)(17) compensation **$375,000**. |
| **IRS Form W-4 (2027)** | Current final PDF: `https://www.irs.gov/pub/irs-pdf/fw4.pdf`<br>Landing: `https://www.irs.gov/forms-pubs/about-form-w-4`<br>*(Draft ref only: `https://www.irs.gov/pub/irs-dft/fw4--dft.pdf`)* | Draft only (July 7, 2026) with `$X,XXX` and null Multiple Jobs cells. Wait for final. | Final 5-page PDF, SHA-256, publication date (`paper_available_on`), Step 3(a) `$2,300`, Step 5 jurat, Feb 15, 2028 exempt renewal date, Deductions Worksheet lines, Multiple Jobs tables, widget rects. |
| **Guam DRT** | `https://www.guamtax.com/` (48 U.S.C. §1421i mirror code) | Confirm in writing | Confirm Guam applies final 2027 federal Pub 15-T and Form W-4, exempt renewal dates (Feb 16, 2027 / Feb 15, 2028), and $2,100 1099-NEC threshold. |

---

## Step 0 — Do now (before final Pub 15-T drops)

**Owner:** Leon (Super Admin) + Dafne · **Time:** 15 min

1. **Enter 2027 401(k) limits (Notice 2026-66 is already final).**
   - `production:readiness` does not check `AnnualRetirementLimit`, but any 2027 paycheck for a retirement client (e.g., MoSa's) raises `"Retirement limits are not configured for 2027"` (`api/app/services/payroll_retirement_calculation.rb:100`).
   - Sign in as a **Super Administrator** outside any test workspace, open **Tax Configuration** (`/settings/tax-config`) → **Annual 401(k) limits** → **Add IRS retirement limits**:
     - Tax year: `2027`
     - Regular employee deferral limit: `25500`
     - Age 50+ catch-up allowance: `8500`
     - Age 60–63 catch-up allowance: `11750`
     - Prior-year wage threshold for Roth catch-up: `155000`
     - Combined annual additions limit: `75000`
     - Employer contribution compensation limit: `375000`
     - Source name: `IRS Notice 2026-66`
     - Source URL: `https://www.irs.gov/pub/irs-drop/n-26-66.pdf`
     - Reason: Dafne's sign-off reference for Notice 2026-66.
2. **Confirm #865 (2027 Social Security wage base `$192,300` in historical/aggregator lookups).**
   - `AnnualTaxConfig::HISTORICAL_SS_WAGE_BASES`, `W2GuAggregator::SS_WAGE_BASE_BY_YEAR`, and `Form941GuAggregator::SS_WAGE_BASE_BY_YEAR` currently end at `2026`. Once a 2027 `AnnualTaxConfig` row exists, `for_year(2027)&.ss_wage_base` takes precedence, but landing #865 removes fallback drift for prior-provider history and reporting.
3. **Check baseline readiness (read-only) via Render SSH:**
   ```bash
   cd /opt/render/project/src/api && TAX_YEAR=2027 bin/rails tax:readiness_report
   ```
   Confirm `ready_for_live_payroll` is `false` and note the exact open blockers.

---

## Step 1 — Download and verify final 2027 IRS Pub 15-T PDF

**Owner:** Leon · **Time:** 15 min

1. Download the final PDF locally (prefer the year-specific archive URL if live; otherwise `p15t.pdf`):
   ```bash
   mkdir -p tmp/tax-2027
   curl -fsSL -o tmp/tax-2027/p15t--2027.pdf https://www.irs.gov/pub/irs-prior/p15t--2027.pdf \
     || curl -fsSL -o tmp/tax-2027/p15t--2027.pdf https://www.irs.gov/pub/irs-pdf/p15t.pdf
   shasum -a 256 tmp/tax-2027/p15t--2027.pdf
   pdfinfo tmp/tax-2027/p15t--2027.pdf | head -20
   ```
2. **Hard checks before continuing (stop if any fail):**
   - Cover page says **For use in 2027** and carries **no** `"DRAFT"`, `"EARLY RELEASE"`, or `"DO NOT USE"` banner.
   - Check the automated percentage method table pages (typically pages 10–12) with `pdftotext`:
     ```bash
     pdftotext -layout -f 9 -l 14 tmp/tax-2027/p15t--2027.pdf tmp/tax-2027/p15t_pages_9_14.txt
     grep -n -i -E "draft|2026|worksheet 1a|standard withholding|form w-4, step 2|12,900|8,600" tmp/tax-2027/p15t_pages_9_14.txt | head -50
     ```
   - Confirm the table header says **2027** (not the Nov 12 early-release note illustrating 2026 parameters).
   - Confirm Worksheet 1A mechanics are unchanged: annualization factors `52 / 26 / 24 / 12`, Step 4(a) added, Step 4(b) subtracted, line 1g adjustment subtracted only when Step 2(c) is unchecked (`0` when checked), Step 3 divided by pay periods, Step 4(c) added per check. **If the IRS changed the Worksheet 1A formula itself, stop and open a program change for `GuamTaxCalculatorV2`.**
   - Record the exact printed publication revision string (must include `2027`) and exact printed page numbers for Worksheet 1A and the Automated Percentage Method tables.

---

## Step 2 — Extract Worksheet 1A tables into the version-1 manifest JSON

**Owner:** Leon · **Time:** 30–45 min

1. Start from `api/spec/fixtures/worksheet_1a/projected_2027.json` (which matches the exact version-1 schema and already holds the Rev. Proc. 2026-35 projected 2027 bands as a cross-check):
   ```bash
   cp api/spec/fixtures/worksheet_1a/projected_2027.json tmp/tax-2027/manifest_2027_final.json
   ```
2. Update `tmp/tax-2027/manifest_2027_final.json` directly from `tmp/tax-2027/p15t_pages_9_14.txt` (and visually cross-check the PDF):
   - **`source`:**
     - `status`: `"final"`
     - `tax_year`: `2027` (integer)
     - `url`: `"https://www.irs.gov/pub/irs-prior/p15t--2027.pdf"` (or `"https://www.irs.gov/pub/irs-pdf/p15t.pdf"` if the archive URL is not yet live; `Worksheet1a.final_source?` accepts only those two exact URLs)
     - `revision`: exact IRS cover revision text containing `"2027"` (e.g., `"IRS Publication 15-T (For use in 2027), Rev. December 2026"`)
     - `pages`: integer array of exact printed page numbers (e.g., `[10, 11, 12]`)
     - `sha256`: 64-char lowercase hex SHA-256 of `tmp/tax-2027/p15t--2027.pdf`
   - **`fica`:** `"ss_wage_base": "192300"`, `"ss_rate": "0.062"`, `"medicare_rate": "0.0145"`, `"additional_medicare_rate": "0.009"`, `"additional_medicare_threshold": "200000"` (confirm against final 2027 Pub 15).
   - **`filings`:** all three statuses (`single`, `married`, `head_of_household`):
     - `standard_deduction`: Worksheet 1A line 1g adjustment (quoted decimal string; verify `$12,900` MFJ / `$8,600` Single & HoH on the final worksheet).
     - `schedules.standard` and `schedules.step2`: every printed row `order: 1..N`, with quoted decimal strings for `min_income` (Col A), `max_income` (Col B, `null` for top row), `base_tax` (Col C), `rate` (Col D, up to 5 fractional digits, e.g. `"0.10"`), and `excess_threshold` (Col E).
     - **Preserve exact printed IRS values** — including Column C (`base_tax`) even when summing prior intervals differs by cents (as occurred in 2026 Single Step 2).
3. **Never commit temporary manifests containing unreviewed data, and keep `tmp/tax-2027/` untracked.** Archive the final reviewed PDF + manifest JSON in Cornerstone's restricted evidence folder.

---

## Step 3 — Run the independent manifest auditor & build Benjo's spreadsheets

**Owner:** Leon · **Time:** 10 min

Run the standalone stdlib auditor (no Rails or `GuamTaxCalculatorV2` dependency):

```bash
ruby scripts/tax/audit_worksheet_1a_manifest.rb \
  --manifest tmp/tax-2027/manifest_2027_final.json \
  --source-pdf tmp/tax-2027/p15t--2027.pdf \
  --rows-csv tmp/tax-2027/benjo_2027_rows_48.csv \
  --golden-csv tmp/tax-2027/benjo_2027_golden_30.csv
```

Verify the JSON summary printed to stdout:
- `source_pdf_matched: true`
- `row_counts`: `8` standard and `8` step2 for all 3 filing statuses (48 total rows, unless the IRS changed the bracket count)
- `matches_2026_standard: false` (if `true`, stop — you likely downloaded 2026 or the Nov 12 draft!)
- Inspect every entry in `warnings` (any row where `excess_threshold != min_income` or `|base_tax - cumulative_sum| > $1` must be confirmed directly against the printed PDF).
- Record `manifest_sha256` and `dataset_sha256` for Benjo and Dafne's packet.

---

## Step 4 — Benjo's independent row audit & spreadsheet verification

**Owner:** Benjo · **Time:** 1.5–2 hr

Send Benjo: (1) `p15t--2027.pdf`, (2) `benjo_2027_rows_48.csv`, (3) `benjo_2027_golden_30.csv`, and (4) the auditor JSON summary (`source.sha256`, `manifest_sha256`, `dataset_sha256`).

Benjo independently verifies:
1. **PDF authenticity:** Matches `shasum -a 256` of his own copy of final 2027 Pub 15-T against `source.sha256`, confirms "For use in 2027", and confirms no draft watermark.
2. **All 48 published rows (`benjo_2027_rows_48.csv`):** Checks line 1g adjustments and every cell of Columns A, B, C, D, and E across all 6 schedules (Single/MFS, MFJ/QSS, HoH × Standard and Step 2(c)) directly against the printed PDF pages. Fills in `benjo_pdf_verified` and `benjo_notes` (noting any printed IRS cumulative rounding deltas).
3. **Independent formula spreadsheet (`benjo_2027_golden_30.csv`):** Opens the CSV in Excel or Google Sheets and inspects the visible formulas in every row:
   - Column O (`formula_adjusted_X`): `=MAX(0, E*C + G - H - J)`
   - Column P (`formula_tentative_T`): `=L + M*(O - N)`
   - Column Q (`formula_total_withholding`): `=ROUND(MAX(0, (P - F)/C), 2) + I`
   Confirms all 30 cases cover all 6 schedules and all 4 frequencies (52 weekly, 26 biweekly, 24 semimonthly, 12 monthly), plus Step 2(c), Steps 3/4(a)/4(b)/4(c), and zero-flooring, and confirms Excel's formula output matches `independent_total_withholding`.
4. **FICA & retirement figures:** Confirms SS wage base `$192,300` (6.2%), Medicare `1.45%`, Additional Medicare `0.9% > $200,000`, and Notice 2026-66 401(k) limits (`$25,500 / $8,500 / $11,750 / $155,000 / $75,000 / $375,000`).
5. **Sign-off:** Initials and dates both sheets and returns them to Dafne and Leon. Any mismatch stops the process and requires fixing the manifest and rerunning Step 3.

---

## Step 5 — Stage the reviewed manifest in production (draft only)

**Owner:** Leon · **Time:** 15 min

Because `AnnualTaxConfig.supported_withholding_year?(2027)` is still `false`, importing the manifest now is safe: it writes a **draft** `AnnualTaxConfig` (with `withholding_source`, 3 `FilingStatusConfig` rows, and 48 `TaxBracket` rows) while live 2027 payroll stays hard-blocked. Staging before Step 6 lets Dafne inspect the exact live rows and `review_digest` in Tax Configuration before signing.

1. Copy `manifest_2027_final.json` and `p15t--2027.pdf` to the Render shell (or `/tmp/tax-2027/` on the Render service — delete after apply).
2. **Dry run first (read-only):**
   ```bash
   cd /opt/render/project/src/api
   MANIFEST=/tmp/tax-2027/manifest_2027_final.json \
   SOURCE_PDF=/tmp/tax-2027/p15t--2027.pdf \
   bin/rails tax:import_worksheet_1a
   ```
   Confirm:
   - `action` is `"create"` or `"populate"` (if `"replace"`, see *Replacing imported rules* below)
   - `source_pdf_matched` is `true`
   - `row_counts` is `8/8` for all 3 statuses
   - `manifest_sha256` and `dataset_sha256` match Benjo's audited summary byte for byte
   - `warnings` contains no unexpected discrepancies
3. **Apply the exact reviewed manifest (creates/updates draft):**
   ```bash
   MANIFEST=/tmp/tax-2027/manifest_2027_final.json \
   SOURCE_PDF=/tmp/tax-2027/p15t--2027.pdf \
   MANIFEST_SHA256=<exact_manifest_sha256_from_dry_run> \
   IMPORTED_BY=<active_staff_user_id_or_email> \
   APPLY=1 bin/rails tax:import_worksheet_1a
   ```
   Record the returned JSON (`tax_year`, `status: "draft"`, **`review_digest`**).
4. **Confirm staged state (read-only):**
   ```bash
   TAX_YEAR=2027 bin/rails tax:readiness_report
   ```
   Confirm `annual_tax_config.final_worksheet_1a` is `true`, `bracket_counts` is `8/8` × 3, `verification_status` is `"draft"`, and `ready_for_live_payroll` is still `false`.
5. Remove temporary PDF/JSON copies from `/tmp/tax-2027/` on Render.

**Replacing imported rules (if IRS issues a correction or a typo is found):**
Re-run dry run, get the current `review_digest`, and apply with a **different** active staff approver (`REPLACEMENT_APPROVED_BY != IMPORTED_BY`):
```bash
MANIFEST=... SOURCE_PDF=... MANIFEST_SHA256=... IMPORTED_BY=<staff_a> \
REPLACE_REVIEW_DIGEST=<current_review_digest> \
REPLACEMENT_APPROVAL="<Dafne revised approval ref>" \
REPLACEMENT_APPROVED_BY=<staff_b> \
APPLY=1 bin/rails tax:import_worksheet_1a
```
Any replacement resets `verification_status` to `"draft"` and invalidates the prior `review_digest`.

---

## Step 6 — Dafne's (CPA) review and signed approval

**Owner:** Dafne · **Time:** 30–60 min

1. Open **Tax Configuration** (`/settings/tax-config`) → **2027** → **View details**.
2. Inspect on screen:
   - **Worksheet 1A source** link, revision text, and printed page numbers
   - **Source PDF SHA-256**, **Manifest SHA-256**, **Rule dataset SHA-256**, and **Review digest** — confirm all four match Benjo's signed packet
   - **Compare with the prior year** FICA table (`$192,300`, `6.20%`, `1.45%`, `0.90%`, `$200,000`)
   - All three filing status disclosures (`single`, `married`, `head_of_household`) — line 1g adjustments, Standard schedule, and Step 2(c) checkbox schedule
   - **Annual 401(k) limits** panel (Notice 2026-66 values)
3. Record Dafne's signed written approval in restricted storage containing:
   - Reviewer name (**Dafne Shimizu, CPA**) and ChST approval timestamp
   - Exact **`review_digest`**, **`dataset_sha256`**, **`manifest_sha256`**, and **`source.sha256`**
   - Exact **git commit SHA / release build** to be deployed in Step 7
   - Written Guam mirror-code applicability determination (and any DRT correspondence)
   - Confirmed Notice 2026-66 401(k) limits and supported scope (ordinary pooled wages, 2020+ W-4s; standalone supplemental runs, pre-2020 W-4s, and special elections routed through Dafne's alternate procedure)
   - Earliest live 2027 payday/cutoff and approved fallback

---

## Step 7 — Flip the supported-year switch and deploy to production

**Owner:** Leon (Lead) · **Time:** 1.5–2 hr (incl. CI and quiet deploy)

> **Change-control note (Dec 15–Feb 1 freeze):** `api/app/models/annual_tax_config.rb` is a protected path (`MILESTONE_PLAN_FULL.md` §Change control). Apply the `freeze-exception` label (if inside Dec 24–Jan 4), obtain a named second reviewer, and obtain Leon's merge approval. **No database migration is needed.**

### Files to change in the activation PR

1. **`api/app/models/annual_tax_config.rb` (line 101):**
   Change `supported_withholding_year?`:
   ```ruby
   def self.supported_withholding_year?(year)
     year.to_i <= 2027
   end
   ```
2. **Update specs that currently assert `supported_withholding_year?(2027) == false`** (move unsupported-year hold assertions from `2027` to `2028`, and keep 2027 draft/unverified hold assertions):
   - `api/spec/models/annual_tax_config_spec.rb` (lines 34–63)
   - `api/spec/requests/api/v1/admin/pay_periods_spec.rb` (lines 1437, 2279)
   - `api/spec/requests/tax_configs_spec.rb` (lines 61–89)
   - `api/spec/services/guam_tax_calculator_v2_spec.rb` (lines 49–68)
   - `api/spec/services/tax_year_verification_spec.rb` (lines 20–29, 95–106, 180–204)
   - `api/spec/services/worksheet_1a_spec.rb` (lines 29–32, 54 — remove the 2027 stub and assert `supported_withholding_year?(2028)` is `false`)
3. **Final 2027 golden regression fixture:** Add `api/spec/fixtures/worksheet_1a/final_2027.json` and `final_2027_golden.json` (recomputed from the final published PDF and checked by Benjo) and assert all 48 rows + 30 golden cases + boundary cents (`-$0.01 / $0.00 / +$0.01`) + zero diff on 2026 replay (`guam_tax_calculator_v2_2026_pub_15_t_spec.rb`).
4. **If #865 has not yet merged:** also add `2027 => 192_300` to `AnnualTaxConfig::HISTORICAL_SS_WAGE_BASES`, `W2GuAggregator::SS_WAGE_BASE_BY_YEAR`, and `Form941GuAggregator::SS_WAGE_BASE_BY_YEAR` (or merge #865 first).

### Local checks, PR, merge, and deploy

1. Run targeted RSpec (`worksheet_1a_spec.rb`, `tax_year_verification_spec.rb`, `annual_tax_config_spec.rb`, `guam_tax_calculator_v2_spec.rb`, `guam_tax_calculator_v2_2026_pub_15_t_spec.rb`, `tax_configs_spec.rb`, `pay_periods_spec.rb`, `production_readiness_spec.rb`) and RuboCop locally (on local `cornerstone_payroll_test`, checking `uptime` < 20 before full suites).
2. Open the PR, wait for required checks (`backend`, `frontend`, `browser`) and review coverage, and enqueue via GraphQL merge queue (`AGENTS.md`).
3. Deploy the merged `main` commit using the lead's quiet-gated deploy script in the main checkout:
   ```bash
   EXPECT_RLS=<current_enforced_count> bash /Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll/tmp/deploy/deploy_and_record.sh \
     <merge_sha_on_main> \
     "Enable 2027 Worksheet 1A supported-year switch" \
     <latest_migration_version_on_main>
   ```
   - `deploy_and_record.sh` enforces the quiet check (0 running jobs, no staff activity in the last 2 hours), deploys Render web, worker, and employee API, runs `postcheck.sh`, publishes Netlify site1/site2, checks `ALL_CHECKS_PASS=yes`, and appends to `tmp/plan-audit-20261130/rls/GO_NO_GO_CHECKLIST.md`.
   - Note: right after this deploy (before Step 8 clicks Verify), `postcheck.sh` will still report `"2027 payroll tax tables are verified"` as FAIL because the 2027 row is still `draft`.

---

## Step 8 — Verify 2027 tax tables & confirm readiness turns green

**Owner:** Dafne (or Leon acting on Dafne's signed decision) · **Time:** 15 min

1. Open **Tax Configuration** (`/settings/tax-config`) → **2027** → **View details**.
   - The banner now shows **2027 · Draft — payroll blocked** (no longer "Withholding unavailable"), and the **Verify 2027 tax tables** form is enabled.
2. Confirm the **Review digest** displayed on screen matches Dafne's signed `review_digest` verbatim.
3. Paste the signed source note into **Verification source note (required)**, e.g.:
   > `2027 verified YYYY-MM-DD by Dafne Shimizu, CPA (ref: <approval doc>): IRS Pub 15-T (2027) final <revision> pp. <pages> (URL: https://www.irs.gov/pub/irs-prior/p15t--2027.pdf, PDF SHA-256: <pdf_sha>), Worksheet 1A standard & Step 2(c) schedules (48 rows), SSA 2027 wage base $192,300 (6.2%/1.45%/0.9%>$200k), Guam mirror-code confirmed. Review SHA-256: <review_digest>.`
4. Click **Verify 2027 tax tables**. (`TaxConfigsController#verify` verifies the `review_digest` under row lock, stamps `verification_status = "verified"`, `verified_by`, `verified_at`, and appends `/ review SHA-256: <digest>` to `TaxConfigAuditLog`.)
   - **Important:** Do **not** assume clicking "Activate" (`is_active`) is required — `AnnualTaxConfig.current(year)` selects strictly by `pay_period.pay_date.year`, never by `is_active`. Keep `2026` active through Dec 31 if desired, or switch `is_active` on Jan 1; pay-date selection is unaffected.
5. **Confirm readiness turns green (read-only over Render SSH):**
   ```bash
   cd /opt/render/project/src/api
   TAX_YEAR=2027 bin/rails tax:readiness_report
   bin/rails production:readiness
   ```
   - `tax:readiness_report` must report `"ready_for_live_payroll": true`, `"blockers": []`, `"verified_years": [2026, 2027]`.
   - `production:readiness` must **no longer** list `FAIL  2027 payroll tax tables are verified`.
6. **Recalculate any pre-existing 2027 draft pay periods** before approval or commitment (`PayPeriod#verified_tax_year_for_finalization` rejects any item whose `tax_year_verification_at` or `tax_year_rules_digest` is stale).

---

## Step 9 — Per-client rehearsal before each client's first live 2027 run

**Owner:** Mark + Benjo (Dafne signs exceptions) · **Time:** 30–45 min per client

> **Why this happens in a Test Workspace (not a live pay period):** `PayPeriodsController#pay_period_params` does not permit setting `parallel_run: true` on an already-live company (`api/app/controllers/api/v1/admin/pay_periods_controller.rb:1386`), and `PayrollCalculator.for` requires 2027 to be verified before calculating even in a Test Workspace (`api/app/services/payroll_calculator.rb:22`). Hold all live 2027 pay periods operationally until each client's Test Workspace rehearsal passes.

For every active client, in earliest-payday order (**Spike** first for Jan 1–2 payday, then **Sweep**, **Cornerstone**, **MoSa's** Jan 14, **AIRE** Jan 15, etc.):

1. **Create a noncommittable Test Workspace** (`sandbox` clone) from the live client (`POST /api/v1/admin/companies/:id/test_workspace` or the Test Workspace UI). Every pay period inside a `sandbox` workspace is forced to `parallel_run: true` and blocked from commit, live check printing (`rehearsal_preview_pdf` watermarks `VOID`), and Form 500/filing.
2. **Calculate one representative 2027 pay period** in the Test Workspace with realistic hours, tips, overtime, W-4 Steps 2–4, and 401(k) elections (including any age 50+ / 60–63 and Roth catch-up cases).
3. **Reconcile every check** using `docs/rollout/01-PARALLEL-RUN-VALIDATION-TEMPLATE.md`:
   - Benjo independently reconciles the first representative client (including tipped/OT and retirement) against his Excel formulas (`≤ $0.01/employee` tolerance; `$0.00` expected on exact decimal math).
   - Mark reconciles the remaining clients and records gross, FIT wages, Guam withholding, Step 4(c) extra withholding, employee/employer SS (confirming 2027 YTD reset to `$0`), Medicare, retirement, net pay, funding total, YTD, and liability postings.
   - Verify that 2026 YTD wages do **not** consume 2027 SS cap or 401(k) allowance.
4. **Live rollout gate:** Clear a client for live 2027 calculation only after its rehearsal passes. Where client paydays are staggered, reconcile the first live client (Spike) from calculation through net pay, funding, YTD, and liabilities before committing the next client.
5. **Archive** the Test Workspace after sign-off (`POST /api/v1/admin/companies/:id/archive_test_workspace`).

---

## Step 10 — Register the final 2027 Form W-4 edition (PR #811)

**Owner:** Leon (Lead) · **Time:** 2–3 hr (must deploy before **Dec 31, 2026 23:59 ChST**)

PR #811 (`feat/742-w4-2027-edition`) is prepared and held in draft for the IRS final 2027 Form W-4. It merges cleanly with `main` (verified at `3f963cc08`). Once the IRS posts the final 2027 Form W-4:

1. **Checkout and update the branch:**
   ```bash
   git fetch origin main feat/742-w4-2027-edition
   # In a worktree on feat/742-w4-2027-edition:
   git merge origin/main
   ```
2. **Download the final 5-page PDF and replace `api/lib/assets/irs_form_w4_2027.pdf`:**
   ```bash
   curl -fsSL -o api/lib/assets/irs_form_w4_2027.pdf https://www.irs.gov/pub/irs-pdf/fw4.pdf
   shasum -a 256 api/lib/assets/irs_form_w4_2027.pdf
   pdfinfo api/lib/assets/irs_form_w4_2027.pdf | grep -E "Pages|Page size"
   ```
   Confirm: **5 pages**, header says **Form W-4 (2027)**, **no** draft cover sheet, **no** `USE ONLY DRAFT` or `DO NOT FILE` marks, and **no** `$X,XXX` placeholders.
3. **Update `api/app/services/w4_form_edition.rb` (`EDITION_2027`, `FIELDS_2027`, `EDITIONS`):**
   - `template_sha256`: new SHA-256 from `shasum -a 256`.
   - `paper_available_on`: **actual IRS publication date of the final 2027 Form W-4** (replace the placeholder `Date.new(2026, 12, 1)` — never set earlier than publication, so paper entry refuses pre-publication draft forms).
   - `available_on`: keep `Date.new(2027, 1, 1)` (Guam electronic release date).
   - `exempt_renewal_deadline`: confirm `Date.new(2028, 2, 15)` on page 2 ("Exemption from withholding").
   - `step3_child_amount`: confirm `BigDecimal("2300")` on page 1 Step 3(a) (and `$500` on Step 3(b)).
   - `jurat`: diff verbatim against page 1 box `[94, 110, 576, 125]`:
     - If **unchanged** from 2026 (`"Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete."`), existing counsel-approved `W4CeremonyVersion` records carry into 2027 automatically.
     - If **changed**, track counsel review in **#577** and record approved 2027 ceremonies with **`approved_at = 2026-12-31T14:00:00Z`** (Guam midnight Jan 1, 2027 00:00 ChST — approving earlier breaks 2026 gates for real companies; approving later blocks 2027 signing at midnight).
   - `FIELDS_2027`: re-measure any moved AcroForm widget rect, signature/date line, or `nra_notation` box (`w4_form_edition_spec.rb` asserts exact `/Widget` `/Rect` equality).
   - Add `2027 => EDITION_2027` to `W4FormEdition::EDITIONS`.
4. **Re-extract and verify `api/lib/assets/irs_form_w4_2027_text.json`:**
   - Diff every section against the draft (filing options, Steps 1–4, exemption declaration & page 2 instructions, Multiple Jobs Worksheet, Deductions Worksheet, Privacy Act notice).
   - Replace `$X,XXX` in `credits.step3_children_credit` with `$2,300` (matching `step3_child_amount`).
   - Verify Deductions Worksheet lines (especially line 6(b) `$510,050`/`$255,025` and `$40,804`/`$20,402`, line 9 itemized thresholds, line 11 standard deductions).
   - Replace every `null` cell in the three Multiple Jobs `tables` (`15`, `14`, and `14` rows) with the final printed integer amounts.
5. **Clean up draft-only test scaffolding in PR #811:**
   - Remove `api/spec/support/w4_edition_spec_helpers.rb` (`register_2027_w4_edition!`) and its calls; use the real `W4FormEdition::EDITIONS` registry in acceptance specs.
   - Retire the draft-only exclusion assertion; keep absence tests that stub 2027 out of the registry and **keep** `"keeps draft PDF marks and unresolved amounts out of every registered edition"`.
6. **Verify and ship:**
   - Run PR #811's 6 backend specs + 3 frontend Vitest files locally (plus a local `SPEC_FUTURE_CLOCK_AT` Jan 6 run).
   - Push to PR #811 and trigger the time-shift workflow on the swap commit:
     ```bash
     gh workflow run time-shift.yml --ref feat/742-w4-2027-edition
     ```
     Confirm all three instants (`jan-1-next-year`, `jan-6`, `mar-1`) pass.
   - Mark PR #811 ready, merge once `backend`, `frontend`, and `browser` pass, and deploy via `tmp/deploy/deploy_and_record.sh` before Dec 31 23:59 ChST.

---

## Fallback plan — if final 2027 tables are still not out by Dec 24

Per `tmp/plan-audit-20261130/round5/MILESTONE_PLAN_FULL.md` (M1b) and `R3-2 §6`:

1. **Keep Cornerstone's 2027 payroll calculation hard-blocked.**
   - **Never** flip `supported_withholding_year?(2027)` or click Verify using the Nov 12 early-release draft (which contains 2026 illustrations) or Rev. Proc. 2026-35 projections.
   - **Never** silently move a Jan 1–2 payday into Dec 31, 2026 to use 2026 tables unless the client lawfully accelerates actual wage availability/funding into 2026 (constructive receipt governs the tax year, and changes 2026 W-2GU/Q4 941/W-1 totals).
   - **Never** pay on unapproved 2026 estimates or erase already-paid records.
2. **Trigger Dafne's approved alternate payroll route on Dec 24 (for any client whose cutoff cannot wait, starting with Spike's ~Dec 28 processing for Jan 1–2 payday):**
   - Dafne activates the named, pre-rehearsed alternate accountant or provider using **authoritative Guam-applicable rules**.
   - If neither IRS final Pub 15-T nor a DRT notice provides authoritative 2027 tables by Dec 24, **Dafne escalates immediately in writing to Guam DRT** (`pinadmin@revtax.guam.gov` / Income Tax Branch) for written direction before paying.
   - Mark and Benjo retain all calculation worksheets, check/ACH payment proofs, tax deposit receipts, and filings in restricted storage so those runs can be reconciled and imported into Cornerstone as **audited history** once 2027 tables are verified and accepted.
3. **If final 2027 Form W-4 is still not published by Dec 31:**
   - Leave PR #811 in draft. Electronic W-4 signing blocks cleanly at Jan 1, 2027 00:00 ChST (`:no_edition`).
   - Existing valid 2020–2026 nonexempt W-4s remain in force.
   - New hires and changes use paper W-4 intake; 2026 exempt claims remain valid through **Feb 16, 2027**, giving ~6 weeks for IRS publication and PR #811 deployment (or paper renewal per DRT direction).

---

## Separate 2027 tracks (do not bundle into day-of withholding activation)

- **2027 1099-NEC `$2,100` threshold** (Rev. Proc. 2026-35 §3.52): add to `api/db/seeds/information_return_thresholds.rb` only after DRT confirms local applicability; test `$2,099.99` vs `$2,100.00` boundaries.
- **2027 native Box 12 TP/TT proposals** (#790 / PR #813): keep the operating profile switch **off** until Dafne confirms Guam reporting rules (`docs/2027_NATIVE_BOX12_PROPOSALS.md`).
- **2027 form PDFs and e-file layouts** (`Form 941`, `W-2GU`, `W-3SS`, `1099-NEC`, `1096`, `EFW2` #815): remain gated to `2026` until 2027 templates/layouts publish and pass agency validation; do not block Jan 2027 payroll on them.
