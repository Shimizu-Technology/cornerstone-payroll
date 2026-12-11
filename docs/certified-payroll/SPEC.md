# Certified Payroll Module — Draft Technical & Product Specification

**Status:** Draft (Pre-Kickoff Architecture & Phased Plan)  
**Date:** December 11, 2026  
**Research Basis:** [RESEARCH.md](RESEARCH.md), [GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md), and [WORKFORCE_PLATFORM_FULL_BUILD_PLAN_2026-11-18.md](../WORKFORCE_PLATFORM_FULL_BUILD_PLAN_2026-11-18.md)  
**Design Principle:** Certified payroll ships as a **first-class, tenant-configurable platform module** — configurable per client company and per project, with zero client-specific code paths.

---

## 1. Goals & Non-Goals

### Goals
1. Enable any Guam construction employer on Cornerstone Payroll to run weekly certified payroll for federal DBRA projects (e.g., military/NAVFAC, federally assisted civil works), Government of Guam construction projects (under **5 GCA §§ 5801–5805 / DOA Form 295 with USDOL WD `2015-5693`** or **5 GCA Ch. 55**), **layered** federally assisted GovGuam contracts, and mixed public/private workweeks without leaving the platform.
2. Guarantee single-source-of-truth reconciliation: pay stubs, tax withholdings, quarterly/W-2GU totals, and weekly certified payroll reports (WH-347 PDF, portal exports, and GovGuam invoice compliance certifications) derive from the **same** calculation snapshot and tie to the penny.
3. Reuse Cornerstone's existing multi-tenant security, RLS, effective-dated compensation, deduction taxonomy, native timekeeping, MFA e-signature ceremony, and audit infrastructure.
4. Keep every policy area that varies by contract or client configurable at the company or project level (layered funding/wage regimes, WD source/revisions, cash vs. plan fringes, OT calculation & excess-cash rules, submission format/portal code mapping, apprentice tracking, and Guam H-2B rules).

### Non-Goals (Out of Scope for Initial Program)
- Non-construction federal Service Contract Act (SCA) prime/subcontract administration (such as federal base-operations service contracts with SCA seniority-based vacation accruals); GovGuam construction contracts governed by DOA Form 295 / `5 GCA §§ 5801–5805` (WD `2015-5693`) **are in scope**.
- Full construction ERP job costing, AIA progress billing, general ledger accounting, or automated SAM.gov/LCPtracker live API writes (Phase 1–3 use structured import/export files and verified operator workflows).
- Client-specific hard-coded craft lists, rate tables, or custom prime-contractor forms.

---

## 2. Module, Entitlement & Switch Architecture

Cornerstone Payroll already separates **entitlement** ("is this company allowed to use the module?") from **operational switches** ("has readiness been verified and turned on?"). Certified payroll plugs directly into both registries:

### 2.1 Platform Entitlement (`PlatformModuleCatalog` & `PlatformPlanCatalog`)
- `api/app/services/platform_module_catalog.rb` already defines `"company.certified_payroll"` as a `scope: :company`, `kind: :addon` placeholder, and `api/app/services/platform_plan_catalog.rb` already lists `"company.certified_payroll"` in `COMPANY_ADDON_KEYS`.
- **Change:** Promote `"company.certified_payroll"` from `placeholder: true` to an active company add-on with **no hard requirement** on `"company.timekeeping"` — clients using native phone/kiosk timekeeping integrate directly, while clients entering hours via crew sheets, manual entry, or external `TimeTrackingSource` imports can still use certified payroll.

### 2.2 Operational Switches (`ModuleSwitch` / `CompanyModuleSwitch`)
All certified payroll switches belong to `owning_module: "company.certified_payroll"` in `PlatformModuleCatalog::SWITCHES` and are registered in `ModuleSwitch::KEYS`:

| Switch Key | Parent Switch | Purpose & Per-Client Configurability |
|---|---|---|
| `payroll.certified_payroll` | *(none)* | Core certified payroll: projects, WD revisions, trade rates, prevailing-wage & CWHSSA OT engine, WH-347 PDF, Statement of Compliance e-signature, and retention lock. Added to `ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS` and `ModuleSwitch::SECOND_FACTOR_KEYS` (MFA step-up required for activation & signing). |
| `payroll.certified_payroll.fringe_plans` | `payroll.certified_payroll` | Funded/unfunded fringe benefit plans, annualization ledger, DCPP 500-hour vesting safe harbor, and admin-cost guardrails. Clients paying 100% cash-in-lieu leave this off. |
| `payroll.certified_payroll.apprentices` | `payroll.certified_payroll` | OA/SAA registered apprentice enrollments, step percentage rates, 90-day probation tracking, and daily job-site craft ratio checks. |
| `payroll.certified_payroll.portal_exports` | `payroll.certified_payroll` | LCPtracker/eMars per-project craft & deduction code mapping and batched CSV/Excel export templates. |
| `payroll.certified_payroll.h2b_guam` | `payroll.certified_payroll` | Guam H-2B layer: GDOL CCPWR table, `max(DBA, CCPWR)` resolution, `22 GCA § 3106` local wage parity checks, `17 GAR § 7118` approved-site/trade locks, `$80/wk` board-and-lodging deduction gate, and monthly GDOL Workplace Report export. |
| `payroll.certified_payroll.field_tickets` | `payroll.certified_payroll` | Foreman daily crew field report and/or T&M extra-work ticket workflow (gated until client discovery confirms field-ticket format). |

### 2.3 Activation Readiness Checks (`ModuleSwitch::CHECKS`)
Turning on `payroll.certified_payroll` for a real company enforces:
1. A confirmed `CompanyPaySchedule` (weekly schedule required for any DBRA / `5 GCA Ch. 55` project; `MAX_PAY_DATE_OFFSET_DAYS = 7` already enforces Guam's 7-day payday limit) and a confirmed `CompanyWorkweek` (using its configurable `timezone` column, typically `Pacific/Guam` for Guam employers).
2. At least one designated certifying official (user with verified MFA and authorized role).
3. Demo-first rollout gate (mirrors `DEMO_ONLY_KEYS` during initial build until synthetic rehearsal passes).

---

## 3. Mapping to Existing Codebase (Reuse vs. Extend vs. New)

| Area | Existing Codebase Assets | Disposition | What Changes / Gaps to Close |
|---|---|---|---|
| **Pay schedules & workweeks** | `CompanyPaySchedule` (`weekly`, `MAX_PAY_DATE_OFFSET_DAYS = 7`), `CompanyWorkweek` (configurable `timezone` column, e.g. `Pacific/Guam`) | **Reuse as-is** | Add validation warning/gate if a DBRA or `5 GCA Ch. 55` project is assigned to a non-weekly pay period (weekly pay required). |
| **Worker basic records** | `Employee` (`ssn_encrypted`, `address_line1/2`, `city`, `state`, `zip`, `phone`, `email`) | **Reuse + light check** | Already captures all `29 CFR 5.5(a)(3)(i)(B)` basic fields including 2023 phone/email. Add certified-payroll readiness warning when phone/email/address/SSN is missing for a covered worker; never print full SSN/address/phone/email on weekly transmittals. |
| **Multi-rate compensation** | `EmployeeWageRate`, `EmployeeWageRateVersion`, `EmployeeCompensationChangeService` | **Reuse for non-covered/base rates** | Keep employee base rates separate from project WD schedules. Rate resolver reads effective employee rate as one input alongside project WD and H-2B CCPWR floors. |
| **Deductions & employer contributions** | `DeductionType` (`pre_tax`, `post_tax`, `employer_contribution`; subcategories `retirement`, `insurance`, `benefit`, `loan`, `garnishment`, `child_support`, `rent`, etc.), `PayrollItemDeduction` | **Extend** | Add Copeland Act metadata (`copeland_category`: `permitted_3_5`, `dol_approved_3_6`, `restricted`; optional DOL approval reference & expiry; `h2b_board_lodging` flag; disallow off-island remittance deductions for H-2B). |
| **Native timekeeping** | `TimekeepingSite`, `TimekeepingWorkCategory`, `TimekeepingShift`, `TimekeepingPunch`, `TimekeepingBreak`, `TimekeepingWorkChoiceRecord`, `Timekeeping::PolicyEvaluator`, `Timekeeping::ShiftReview`, `Timekeeping::NativeHoursWorksheetPreview` | **Extend** | Today `TimekeepingShift` has `has_one :work_choice_record` (single `site_id` + `work_category_id` at `clock_in`); there is **no `timekeeping_work_lines` table yet**. Add `timekeeping_work_lines` for mid-shift project/trade splits while keeping Guam 5-hour meal and 14-hour split-shift evaluation untouched at the shift/day level. |
| **External time imports** | `TimeTrackingSource`, `TimeTrackingEntryAllocation`, `TimeTrackingCategoryMapping`, `TimeTracking::OvertimeCalculator` | **Reuse + extend** | Reuse `TimeTrackingEntryAllocation` immutable allocation pattern; extend category mapping to optionally bind external project/cost codes to `CertifiedPayrollProject` and trade classifications. |
| **Payroll calculation engine** | `PayrollCalculator`, `HourlyPayrollCalculator`, `PayrollItemEarning`, `PayrollWageWarnings` | **Extend core engine** | `HourlyPayrollCalculator#calculate_multi_rate_gross_pay` currently calculates `overtime_hours * rate * 1.5` per line with no weighted-average OT (`29 CFR 778.115`), no fringe exclusion from `0.5×` OT (`29 CFR 5.32`), and no WD/fringe shortfall logic. Add `CertifiedPayroll::CalculationService` integrated into `HourlyPayrollCalculator` and `PayrollWageWarnings`. |
| **Electronic signatures** | `EmployeeW4Signature` (ceremony version, SHA-256 payload/PDF digests, `auth_level: second_factor`, IP/session hash, immutable `readonly?`) | **Reuse pattern** | Build `CertifiedPayrollSignature` on the exact same cryptographic + MFA step-up ceremony architecture to satisfy `29 CFR 3.3(b)` and `5.5(a)(3)(ii)(E)` (explicitly prohibiting static pasted signature images). |
| **Tenant isolation & locking** | `AuditLog`, `api/lib/rls_tables.rb`, `api/lib/database_integrity.rb`, canonical lock ordering | **Reuse pattern** | Every new table carries `company_id`, composite tenant FKs, RLS policies registered in `rls_tables.rb`, append-only/immutability DB triggers on certified snapshots/signatures, and canonical lock ordering (`Organization -> Company -> CompanyModuleSwitch -> ...`). |

---

## 4. Data Model

All tables are tenant-scoped (`company_id NOT NULL`), registered in `api/lib/rls_tables.rb`, and use `BigDecimal` (`numeric(12, 4)` for hourly rates/hours, `numeric(12, 2)` for currency totals).

### 4.1 Projects, Contracts & Wage Determinations

1. **`certified_payroll_projects`**
   - `company_id`, `code`, `name`, `status` (`active`, `completed`, `archived`)
   - `timekeeping_site_id` (optional FK to `timekeeping_sites` so a job site links cleanly to geofence/kiosk/phone clock)
   - `contractor_role`: `prime` | `subcontractor`
   - `contract_number`, `subcontract_number`, `prime_contractor_name`, `contracting_agency_name`, `project_location`
   - `cwhssa_applicable` (boolean; default `true` for federal projects > $100k; configurable per project)
   - `overtime_method`: `weighted_average` (default per `29 CFR 778.115`) | `rate_in_effect` (requires documented advance worker agreement per `29 U.S.C. 207(g)(2)`)
   - `weighted_ot_floor_mode`: `per_classification_wd_floor` | `weekly_weighted_only` (configurable per project; default pending [SR-02](SPECIALIST_REVIEW_LIST.md))
   - `excess_cash_fringe_ot_treatment`: `include_full_cash_rate` (compliant default; overpays relative to `40 U.S.C. § 3142(e)` when excess cash offsets fringe) | `exclude_up_to_wd_fringe` (opt-in under `40 U.S.C. § 3142(e)` & `29 CFR 5.32(c)` when cash-in-lieu designation is documented in advance)
   - `submission_channel`: `wh347_pdf` | `lcptracker_csv` | `emars_csv` | `custom_csv` | `both_pdf_and_portal` | `govguam_invoice_certification`
   - `requires_no_work_reports` (boolean; prompts weekly "No Work Performed" filings during idle active weeks)
   - `starts_on`, `subcontract_completed_on`, `prime_contract_completed_on` (drives retention lock), `retention_locked_until` (computed/enforced floor: `NULL`/indefinite while `prime_contract_completed_on` is blank, else `max(last_pay_date + 6 years, prime_contract_completed_on + 3 years)`)
   - `next_payroll_sequence_number` (integer, default `1`, configurable for mid-project cutover from another payroll system)

2. **`certified_payroll_project_regimes`** (layered wage/compliance regimes per project)
   - `company_id`, `project_id`
   - `regime_key`: `federal_dbra` | `govguam_5gca_5801` (DOA Form 295 / USDOL WD `2015-5693`, including 10 paid holidays & invoice certification) | `govguam_ch55` (`5 GCA Ch. 55` public works) | `guam_h2b_ccpwr` (when H-2B workers are assigned to the project)
   - *Layering & highest-rate-wins:* A project may hold **zero** rows (private/non-covered) or **multiple** active regime rows simultaneously (for example, a federally assisted GovGuam job carrying both `federal_dbra` and `govguam_5gca_5801`, or a military buildup project carrying `federal_dbra` plus `guam_h2b_ccpwr`). Rate resolution evaluates every active regime and applies the highest-rate-wins floor across all of them.
   - `paid_holidays_per_year_required` (integer, default `10` when `regime_key == "govguam_5gca_5801"` per `5 GCA § 5802`)
   - `effective_on`, `ends_on`

3. **`certified_payroll_wage_determinations`**
   - `company_id`, `project_id`, `project_regime_id` (links each WD to the specific regime layer on the project)
   - `wd_number` (e.g., `GU20260002`, `GU20260010`, `GU20260001`, `2015-5693`, or a GovGuam Ch. 55 schedule ID)
   - `modification_number` (e.g., `0`, `1`, `2`, or `Rev 27` for `2015-5693`)
   - `wd_source_type`: `sam_dba` | `sam_sca_govguam` (`2015-5693`) | `gdol_ch55`
   - `construction_type` (`building`, `heavy`, `highway`, `residential`, `multi`, `service_procurement`)
   - `effective_on`, `ends_on` (nullable; supports mid-contract option-year, IDIQ anniversary, out-of-scope modification updates under `29 CFR 1.6(c)(2)(iii)`, and GovGuam renewal updates under `5 GCA § 5801` without mutating historical pay runs)
   - `source_url`, `source_document_storage_key` (private R2 PDF of the incorporated WD), `change_reason` (`initial_award`, `option_exercise`, `annual_anniversary`, `renewal`, `scope_modification`, `conformance`)

4. **`certified_payroll_classifications`** (company-level trade catalog)
   - `company_id`, `code`, `name` (e.g., `Carpenter (Form Work Only)`, `Laborer: Common or General`, `Operator: Backhoe/Excavator/Trackhoe`)
   - `timekeeping_work_category_id` (optional FK linking existing `TimekeepingWorkCategory` so clock-in choices map directly to a certified classification)
   - `guam_ccpwr_occupation_key` (optional key mapping to the 14 Guam H-2B CCPWR trades when `h2b_guam` is enabled)
   - `status` (`active`, `archived`)

5. **`certified_payroll_wd_rates`** (effective-dated trade rates per WD revision)
   - `company_id`, `wage_determination_id`, `classification_id`
   - `basic_hourly_rate` (`numeric(12, 4)`), `fringe_hourly_rate` (`numeric(12, 4)`)
   - `is_conformance` (boolean), `conformance_sf1444_status` (`none`, `pending_dol`, `approved`, `denied`), `conformance_retroactive_from` (date)
   - Unique index on `(wage_determination_id, classification_id)`

### 4.2 Time Entry by Project & Classification

5. **`timekeeping_work_lines`** (extends native `TimekeepingShift` for mid-shift splits)
   - `company_id`, `shift_id` (FK to `timekeeping_shifts`), `clock_subject_id`, `employee_id`
   - `started_at`, `ended_at` (non-overlapping half-open `tsrange '[)'` exclusion constraint contained inside the shift's effective interval, mirroring `timekeeping_breaks`)
   - `site_id` (FK to `timekeeping_sites`), `work_category_id` (FK to `timekeeping_work_categories`)
   - `project_id` (optional FK to `certified_payroll_projects`), `classification_id` (optional FK to `certified_payroll_classifications`)
   - `capture_source`: `clock_in_default` (auto-projected from `TimekeepingWorkChoiceRecord` when no mid-shift switch occurred) | `phone_switch` | `kiosk_switch` | `foreman_field_entry` | `reviewer_split`
   - `recorded_by_user_id`, `client_action_key`, `note`
   - *Backward compatibility:* Existing non-certified companies using `TimekeepingWorkChoiceRecord` require zero changes; a shift with no explicit `timekeeping_work_lines` projects as a single line using its `work_choice_record`.

6. **`certified_payroll_time_entries`** (normalized daily payroll allocation — the single source of truth feeding both `HourlyPayrollCalculator` and weekly certified reports)
   - `company_id`, `pay_period_id`, `payroll_item_id`, `employee_id`
   - `work_date` (date in the company's configured `CompanyWorkweek#timezone`, e.g. `Pacific/Guam`), `workweek_started_on`
   - `project_id` (nullable — `NULL` represents private/shop/non-covered work so "All Work" ties out)
   - `classification_id` (nullable for non-covered lines)
   - `source_type`: `native_timekeeping` | `foreman_sheet` | `manual_entry` | `csv_import` | `external_time_tracking`
   - `source_reference_ids` (jsonb array of `timekeeping_work_line_id`s or `time_tracking_entry_allocation_id`s)
   - `regular_hours`, `overtime_hours`, `double_time_hours` (`numeric(8, 4)`)
   - `resolved_wd_id`, `resolved_wd_rate_id`, `employee_base_rate`, `wd_basic_rate`, `wd_fringe_rate`, `h2b_ccpwr_floor_rate`, `applied_basic_rate`, `applied_plan_fringe_rate`, `applied_cash_fringe_rate`, `is_apprentice`, `apprentice_level`, `apprentice_ratio_override_to_journeyworker` (boolean)
   - Frozen at `PayPeriod` commit (append-only corrections via corrective pay runs, matching Cornerstone's existing financial immutability rules).

### 4.3 Fringe Benefit Plans, Apprentices & Guam H-2B

7. **`certified_payroll_fringe_plans`** (enabled by `payroll.certified_payroll.fringe_plans`)
   - `company_id`, `name`, `benefit_type` (`health`, `dental`, `vision`, `retirement_dcpp`, `retirement_other`, `vacation`, `holiday`, `apprenticeship_training`, `other`)
   - `funding_type`: `funded_irrevocable` | `unfunded_dol_approved`
   - `unfunded_dol_approval_ref`, `unfunded_dol_approved_on` (required when `funding_type == "unfunded_dol_approved"` per `29 CFR 5.5(a)(1)(v)`)
   - `dcpp_annualization_exempt` (boolean — requires attestation of immediate participation + `<= 500` hours vesting + non-continuous per `29 CFR 5.25(c)(2)–(3)`)
   - `annualization_period`: `annual` | `quarterly` | `monthly` | `weekly`
   - `deduction_type_id` (optional FK to `employer_contribution` `DeductionType`)
   - `excludes_contractor_admin_overhead` (boolean, must be `true` per `29 CFR 5.33(b)` — UI explicitly warns that internal compliance/admin fees cannot be included)

8. **`certified_payroll_fringe_credits`** (per-worker effective-dated annualized hourly credit)
   - `company_id`, `employee_id`, `fringe_plan_id`, `effective_on`, `ends_on`
   - `period_employer_cost`, `period_total_all_hours` (private + DBRA), `computed_hourly_credit` (`period_employer_cost / period_total_all_hours`, or direct hourly contribution when DCPP exempt), `calculation_notes`

9. **`employee_apprentice_enrollments`** (enabled by `payroll.certified_payroll.apprentices`)
   - `company_id`, `employee_id`, `classification_id`
   - `program_name`, `registration_authority` (`dol_oa`, `saa`), `program_registration_number`, `individual_registration_number`
   - `probationary_only` (boolean), `probationary_started_on`, `probationary_ends_on` (hard validation: `<= 90` days from start per `29 CFR 5.5(a)(4)(i)(A)`)
   - `step_level` (e.g., `Level 1`, `Period 2`), `journeyworker_rate_percent` (`numeric(5, 2)`), `fringe_rule` (`full_wd_fringe` | `program_percent` | `program_fixed_rate`), `program_fixed_fringe_rate`
   - `program_ratio_apprentices` (int), `program_ratio_journeyworkers` (int), `proof_document_storage_key`

10. **`employee_h2b_profiles` & `guam_ccpwr_schedules`** (enabled by `payroll.certified_payroll.h2b_guam`)
    - `guam_ccpwr_schedules`: global/org-maintained effective-dated schedule of the 14 Guam DOL CCPWR occupations (seeded with verified `2026-08-24` GDOL rates; updatable whenever GDOL publishes a new biennial schedule without a code deploy).
    - `employee_h2b_profiles`: `company_id`, `employee_id`, `visa_class` (`H-2B`, `US_citizen`, `LPR`, `COFA`, `other`), `gdol_tlc_number`, `approved_classification_id`, `tlc_effective_on`, `tlc_expires_on`, `approved_project_ids` (join table `employee_h2b_approved_projects` mirroring GDOL's Project Summary Sheet), `board_lodging_weekly_actual_cost`, `board_lodging_gdol_consent_storage_key`, `board_lodging_gdol_above_80_approval_ref`.

### 4.4 Weekly Certified Payroll Reports, Signatures & Portal Mappings

11. **`certified_payroll_reports`**
    - `company_id`, `project_id`, `pay_period_id` (nullable only when `no_work_performed == true`)
    - `payroll_sequence_number` (unique per `project_id`), `week_starting_on`, `week_ending_on`
    - `no_work_performed` (boolean), `final_report` (boolean)
    - `status`: `draft` | `ready_for_signature` | `signed` | `submitted` | `superseded`
    - `wd_number_snapshot`, `wd_modification_snapshot`
    - `statement_of_compliance_boxes` (jsonb: exact booleans for boxes 1–6 + apprentice program details + itemized fringe plan credit table)
    - `calculation_snapshot` (immutable JSONB frozen on `signed` status containing all rows, totals, and tie-out hashes)
    - `wh347_pdf_storage_key`, `wh347_pdf_sha256`
    - `retention_locked_until` (DB trigger prevents delete/truncate before lock expiry)

12. **`certified_payroll_signatures`** (modeled directly on `EmployeeW4Signature`)
    - `company_id`, `certified_payroll_report_id`, `signer_user_id`
    - `ceremony_version`, `ceremony_digest`, `payload_sha256`, `pdf_sha256`, `session_ref_sha256`
    - `auth_level` (`second_factor`), `signer_typed_name`, `signer_title`, `signer_phone`, `signer_email`, `signed_at`, `ip_address`, `user_agent`
    - Immutable (`readonly?` + DB trigger prohibiting `UPDATE`/`DELETE`).

13. **`certified_payroll_portal_mappings`** (enabled by `payroll.certified_payroll.portal_exports`)
    - `company_id`, `project_id`, `portal_type` (`lcptracker`, `emars`, `custom_csv`)
    - `portal_project_code`, `portal_contractor_id`, `max_rows_per_file` (default `200`)
    - `classification_mappings` (`internal_classification_id -> { portal_craft, portal_classification }`)
    - `deduction_mappings` (`deduction_type_id -> portal_deduction_column`)

---

## 5. Rate Application & Payroll Calculation Rules

### 5.1 Deterministic Hourly Rate Resolution (Per Daily Line — Layered Highest-Rate-Wins)
For each `certified_payroll_time_entries` line on `work_date`:
1. **Non-covered line (`project_id IS NULL` or project has zero active `certified_payroll_project_regimes`):**
   - `applied_basic_rate = employee_base_rate` (checked against Guam `$9.25/hr` minimum wage floor via `PayrollWageWarnings`).
   - `applied_plan_fringe_rate = 0`, `applied_cash_fringe_rate = 0`.
2. **Covered line (one or more active `certified_payroll_project_regimes` on `work_date`):**
   - For each active WD-backed regime on the project (`federal_dbra`, `govguam_5gca_5801`, `govguam_ch55`), look up the active `wage_determination_revision` for `(project_regime_id, work_date)` and `wd_rate` for `classification_id`. Block pay-run approval if a required WD rate is missing (for example, Laborer on `GU20260001`, which has no listed Laborer classification and requires an SF-1444 conformance).
   - **Layered highest-rate-wins across regimes:** Compute `governing_wd_base = max(regime_wd_base_r)` and `governing_wd_total = max(regime_wd_base_r + regime_wd_fringe_r)` across all active regimes, with `governing_wd_fringe = max(governing_wd_total - governing_wd_base, max(regime_wd_fringe_r))` (recording every participating regime and WD ID in the audit snapshot).
   - **Apprentice check (if `apprentices` switch on & worker enrolled, for DBRA/Ch. 55 regimes):**
     - Verify registration or active `<= 90`-day probation window on `work_date`.
     - Run daily job-site craft ratio check (`count(apprentices on project + classification + work_date)` vs. allowed ratio against `count(journeyworkers on project + classification + work_date)`).
     - Any unregistered worker, expired probationer, or excess-ratio apprentice is **automatically promoted to full journeyworker WD base + fringe** with an audit-logged compliance alert.
     - Compliant apprentice gets `wd_base = governing_wd_base * (step_percent / 100)` and fringe per `fringe_rule` (default `full_wd_fringe` if program is silent).
   - **Guam H-2B & local parity floor (if `h2b_guam` switch on):**
     - If worker is H-2B: validate `(project_id, classification_id)` against `employee_h2b_profiles` approved sites & occupation (hard compliance blocker if violated per `17 GAR § 7118`). Set `ccpwr_floor = active_guam_ccpwr_rate(classification, work_date)`.
     - If worker is U.S./local resident and the company employs any active H-2B worker in the same classification: compute `parity_floor = max(h2b_rates_in_same_classification, ccpwr_floor)` per `22 GCA § 3106`.
   - **Basic & fringe resolution (`29 CFR 5.31`):**
     - `required_basic = max(wd_base, employee_base_rate, ccpwr_floor, parity_floor)`
     - `plan_fringe_credit = sum(active annualized hourly credits from certified_payroll_fringe_credits)` (zero if `fringe_plans` switch is off)
     - `excess_cash_above_wd_base = max(required_basic - wd_base, 0)`
     - `remaining_fringe_needed = max(governing_wd_fringe - plan_fringe_credit - excess_cash_above_wd_base, 0)` *(with a configurable H-2B toggle per [SR-08](SPECIALIST_REVIEW_LIST.md) for whether CCPWR cash above `wd_base` offsets DBA fringe)*
     - `applied_basic_rate = required_basic`
     - `applied_plan_fringe_rate = min(plan_fringe_credit, governing_wd_fringe)` *(recorded for Page 2 / Column 6B credit; never reduces `applied_basic_rate` below `wd_base`)*
     - `applied_cash_fringe_rate = remaining_fringe_needed` *(paid as taxable cash in lieu of fringes on the paycheck)*

### 5.2 CWHSSA & FLSA Overtime Engine (Fixing `HourlyPayrollCalculator`)
Integrated directly into `HourlyPayrollCalculator` whenever a `PayrollItem` has `certified_payroll_time_entries`:
1. **Workweek attribution:** Group all lines (covered + private) using the company's confirmed `CompanyWorkweek` (using its configurable `timezone` column and `starts_on_weekday`). Hours over **40.00** in a workweek are overtime hours (allocated chronologically across days/lines so daily WH-347 ST vs. OT columns match exact work order).
2. **OT-eligible basic rate per line & `40 U.S.C. § 3142(e)` excess-cash choice:**
   - Explicit cash-in-lieu (`applied_cash_fringe_rate`) and bona fide plan credits (`applied_plan_fringe_rate`) are always excluded from the `0.5×` OT multiplier (`29 CFR 5.32`).
   - When `applied_basic_rate_i > wd_base_i` and excess cash above `wd_base_i` is used to offset `governing_wd_fringe_i`:
     - Under `excess_cash_fringe_ot_treatment = "include_full_cash_rate"` (default): `ot_basic_rate_i = applied_basic_rate_i`. This is always compliant (zero underpayment risk), though it overpays relative to `40 U.S.C. § 3142(e)`.
     - Under `excess_cash_fringe_ot_treatment = "exclude_up_to_wd_fringe"` (explicit per-company/per-project opt-in when the cash-in-lieu split is documented in advance): `offset_used_i = min(applied_basic_rate_i - wd_base_i, max(governing_wd_fringe_i - plan_fringe_credit_i, 0))`, and `ot_basic_rate_i = max(applied_basic_rate_i - offset_used_i, wd_base_i)`.
3. **Straight-time basic earnings (all hours):**
   $$\text{ST Basic} = \sum_i (\text{regular\_hours}_i + \text{overtime\_hours}_i) \times \text{applied\_basic\_rate}_i$$
4. **Overtime half-time premium (excluding fringes per `29 CFR 5.32`):**
   - **Default (`weighted_average`, `29 CFR 778.115`):**
     $$\text{Weighted Regular Rate} = \frac{\sum_i (\text{ot\_basic\_rate}_i \times (\text{regular\_hours}_i + \text{overtime\_hours}_i))}{\text{Total Weekly Hours}}$$
     - **Per-classification floor test (routed via [SR-02](SPECIALIST_REVIEW_LIST.md)):** Every covered line's `ot_basic_rate_i` is already individually floored at its own classification's `wd_base_i` before averaging. For each overtime hour attributed chronologically to classification `k` (with WD basic rate `wd_base_k`), the project's `weighted_ot_floor_mode` selects cleanly between:
       - `per_classification_wd_floor`: each OT hour in classification `k` pays `0.5 × max(Weighted Regular Rate, wd_base_k)` (conservative — guarantees no covered OT hour ever receives a half-time premium below its own classification's WD basic rate).
       - `weekly_weighted_only`: every OT hour pays `0.5 × Weighted Regular Rate` (pure FLSA `29 CFR 778.115` weighted average across all basic wages).
     - Allocate the resulting OT premium to OT lines for WH-347 display while preserving exact paycheck penny tie-out.
   - **Opt-in (`rate_in_effect`, `29 U.S.C. 207(g)(2)`):** Permitted only when an active advance written agreement record exists for the employee. Computes `0.5 × ot_basic_rate_i × overtime_hours_i` on each overtime line.
5. **Cash in lieu of fringes (paid straight-time on ALL hours, including OT, per `29 CFR 5.32`):**
   $$\text{Cash Fringe Pay} = \sum_i (\text{regular\_hours}_i + \text{overtime\_hours}_i) \times \text{applied\_cash\_fringe\_rate}_i$$
6. **Gross pay & taxability:**
   - `PayrollItem.gross_pay = ST Basic + OT Premium + Cash Fringe Pay + tips/bonuses/other taxable additions`.
   - Bona fide funded plan fringe credits (`applied_plan_fringe_rate`) are **not** included in taxable `gross_pay` (they flow as `employer_contribution` rows and populate WH-347 Column 6B / Page 2).
   - Cash paid in lieu of fringes **is** taxable wages (included in `gross_pay`, FIT, FICA, W-2GU, and 941-SS/941) and appears as its own clearly labeled `PayrollItemEarning` line (`"Prevailing Wage Cash Fringe"`) so workers, accountants, and auditors see exact math.

### 5.3 Pre-Commit Compliance Warnings & Blockers
Extend `PayrollWageWarnings` with certified-payroll checks (configurable severity: hard blocker vs. audit-logged staff review):
- **Hard blockers (cannot certify report until resolved):** Missing WD rate for a worked covered classification; non-weekly pay period on a DBRA project; unauthorized deduction flagged `restricted` under Copeland Act (`29 CFR 3.6`) without DOL approval reference; H-2B worker assigned to unapproved project/trade (`17 GAR § 7118`) or off-island remittance deduction (`22 GCA § 3212(b)`); H-2B board-and-lodging deduction exceeding `$80/wk` (or actual cost) without GDOL approval + filed consent (`17 GAR § 7108`); unpaid wages below WD base + fringe.
- **Reviewable warnings (require audit-logged review):** Worker missing internal phone/email (`29 CFR 5.5(a)(3)(i)(B)`); apprentice ratio exceeded (shows automatic journeyworker promotion applied); local worker paid below H-2B peer (`22 GCA § 3106` parity alert); pending SF-1444 conformance rate (flags future retro adjustment); 7-day post-payday WH-347 submission deadline approaching (`29 CFR 3.4(a)`).

---

## 6. Reports, E-Signature Ceremony & Retention Controls

1. **Official Form WH-347 PDF (Rev. Jan 2025, OMB 1235-0008, exp. 01/31/2028):**
   - Renders Page 1 (header with `Final` checkbox, prime/sub indicator, project/contract #, WD # & mod, sequential payroll #, week ending date; worker table with entry #, name, last-4 SSN or worker ID **only**, Journeyworker / Registered Apprentice + level, classification, daily ST/OT hours, total ST/OT hours, **Column 6A** basic hourly ST/OT rates, **Column 6B** weekly total fringe benefit credit, **Column 6C** weekly total payment in lieu of fringe benefits, Project Gross, All-Work Gross, itemized deductions, All-Work Net Pay — confirming exact printed 6B/6C headers against the official printed Jan 2025 PDF prior to Phase 1 layout lock) and Page 2 (exact 6-checkbox Statement of Compliance + apprentice program details + hourly fringe credit breakdown table + certifying official block).
   - Split-classification workers on the same project automatically render as **one row per classification** with shared paycheck "All Work" gross/deductions/net tie-out.
   - "No Work Performed" weeks generate a valid numbered statement with zero worker rows and a signable Statement of Compliance.
2. **Statement of Compliance E-Signature Ceremony (`CertifiedPayrollSignature`):**
   - Authorized certifying official (company owner, officer, or designated agent who pays/supervises payment) reviews the exact rendered WH-347 preview, confirms the applicable Statement of Compliance checkboxes (boxes 1, 2, 3, 6 required; box 4 when apprentices present; **box 5 whenever the applicable WD includes a fringe benefit requirement — including when fringes are paid wholly in cash in lieu of benefits**, with the Page 2 hourly credit table populated whenever plan credits are claimed), completes MFA step-up verification (`MfaPolicy::STEP_UP_MAX_AGE_MINUTES`), and submits their typed name and title.
   - System freezes `calculation_snapshot`, stamps the PDF with the cryptographic verification footer (`Signed electronically by <Name>, <Title> on <UTC & Guam timestamp>, SHA-256 <prefix>, Auth: MFA`), stores the immutable PDF in private R2 storage, and writes the `readonly` signature + `AuditLog` record.
   - Supports wet-signature download option (unsigned PDF marked `DRAFT — REQUIRES WET SIGNATURE` with upload of signed archival copy) when a prime explicitly requires wet ink.
3. **Portal Export Engine (LCPtracker / eMars / Custom CSV):**
   - Uses `certified_payroll_portal_mappings` to translate internal classification & deduction codes into exact portal dictionary values.
   - Pre-flight validates zero unmapped classifications/deductions and automatically splits files at `max_rows_per_file` (default `200`).
4. **Retention Lock Enforcement:**
   - Every `certified_payroll_report`, `certified_payroll_signature`, `certified_payroll_time_entry`, WD PDF, and linked contract/modification document is protected from deletion/purging until `max(pay_date + 6 years, prime_contract_completed_on + 3 years)` (indefinite hold while `prime_contract_completed_on` is unset).

---

## 7. Phased Delivery Plan

Each phase ships behind `CompanyModuleSwitch` gates, starts on the demo company, and passes full automated + operator QA before client enablement.

| Phase | Scope | Target Outcome |
|---|---|---|
| **Phase 0: Discovery & Catalog Prep** | Run client/bureau discovery ([QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md)), confirm actual contract WDs, prime portals, fringe practice, H-2B presence, and field-ticket definition. Register switches & finalize `/kickoff` tickets. | Locked scope for Phase 1 vs. later phases; zero guesswork on prime formats or field tickets. |
| **Phase 1: Core Certified Payroll & WH-347** | `payroll.certified_payroll`: projects with layered regimes (`federal_dbra`, `govguam_5gca_5801`, `govguam_ch55`), effective-dated WDs & trade rates, highest-rate-wins resolver, cash-in-lieu fringe handling, `timekeeping_work_lines` mid-shift splits + manual/CSV daily project-classification entry, compliant `HourlyPayrollCalculator` weighted-average & fringe-excluded CWHSSA OT (with configurable per-class floor & `40 U.S.C. § 3142(e)` excess-cash options), Form WH-347 (01/31/2028) PDF, MFA Statement of Compliance e-signature, "No Work" & "Final" flags, retention lock. | End-to-end weekly certified payroll for a federal or GovGuam construction client paying cash-in-lieu fringes, ready for parallel run. |
| **Phase 2: Portal Exports, GovGuam Invoice Certs & Field Workflow** | `payroll.certified_payroll.portal_exports` (LCPtracker/eMars code-mapping tables + batched CSV/Excel export) + GovGuam `5 GCA §§ 5801–5805` invoice compliance certification export & 10-paid-holiday tracker + `payroll.certified_payroll.field_tickets` (foreman daily crew report and/or T&M extra-work ticket, per Phase 0 discovery) + Copeland Act deduction guardrails (`29 CFR 3.5/3.6`) + SF-1444 retro conformance workflow. | Zero weekly manual re-keying into prime portals; GovGuam DOA Form 295 invoice certifications; contemporaneous daily field backup tied directly to WH-347. |
| **Phase 3: Fringe Plans & Apprentices** | `payroll.certified_payroll.fringe_plans` (funded/unfunded plans, annualization calculator across private + DBRA hours, 500-hr DCPP safe harbor, admin-cost guardrail) + `payroll.certified_payroll.apprentices` (OA/SAA registration, 90-day probation, step rates, daily on-site ratio enforcement & auto-promotion). | Full DBRA coverage for contractors offering health/401(k)/vacation fringe credits or employing registered apprentices. |
| **Phase 4: Guam H-2B Compliance Pack** | `payroll.certified_payroll.h2b_guam`: effective-dated Guam CCPWR table, `max(DBA, CCPWR)` resolution, `22 GCA § 3106` local wage parity alerts, `17 GAR § 7118` approved-project/trade hard locks, `$80/wk` board-and-lodging cap with GDOL-filed consent gate, off-island remittance ban, and monthly GDOL Workplace Report export (due by the 7th) + 15-day exit clearance tracker. | Complete Guam-native construction compliance pack combining federal DBRA and GDOL ALPCD H-2B mandates in one payroll run. |

---

## 8. Acceptance Journeys

Every phase is accepted only when its end-to-end journeys pass in automated tests and synthetic demo walkthroughs:

- **J1 — Project, Layered Regimes, Effective-Dated WD & Mid-Contract Revision (Phase 1):**
  - *Scenario:* Operator enables `company.certified_payroll` and `payroll.certified_payroll` on a weekly demo company, creates a federal DBRA project with `GU20260002` Mod 0 (`01/02/2026`), then adds Mod 1 (`05/18/2026`) effective mid-month (option/anniversary update); also tests a federally assisted GovGuam project carrying layered `federal_dbra` (`GU20260001` Mod 1) + `govguam_5gca_5801` (WD `2015-5693` Rev. 27) regimes.
  - *Expected:* Shifts before the revision date resolve Mod 0 rates; shifts on/after resolve Mod 1 rates; historical committed pay runs remain bit-for-bit unchanged; layered-regime project resolves highest-rate-wins across both WDs and records both WD references in the audit snapshot.
- **J2 — Single Worker Split Across Two Trades & Private Work in One Week (Phase 1):**
  - *Scenario:* Using real **`GU20260010` Mod 1 (`05/18/2026`, NDAA Heavy)** rates on Project A, a worker clocks 20h as `Laborer: Common or General` (`$11.45` base + `$0.00` fringe), 16h as `Carpenter (Form Work Only)` (`$17.48` base + `$1.25` cash fringe, including a mid-shift switch on Wednesday via `timekeeping_work_lines`), and 10h private shop work (`$15.00/hr`) = 46h total (6h OT).
  - *Expected:* Weighted regular rate uses basic cash wages only (`29 CFR 778.115` & `5.32`), excluding the `$1.25/hr` cash fringe from the `0.5×` OT multiplier while still paying `$1.25/hr` straight-time fringe on all 16 Carpenter hours. Project A's WH-347 displays **two separate rows** for the worker (Laborer and Carpenter), Column 6C shows the **weekly total** cash in lieu (`$20.00` on the Carpenter row), Statement of Compliance **Box 5 is checked** (since the WD includes a fringe), Project Gross reflects Project A only, All-Work Gross/Deductions/Net tie to the exact penny of the worker's paycheck, and full SSN/address/phone/email are omitted from the PDF while retained internally.
- **J3 — Statement of Compliance MFA E-Signature, "No Work", & "Final" Sequence (Phase 1):**
  - *Scenario:* Authorized certifying official reviews WH-347 `#1`, completes MFA step-up ceremony, and signs. Next week has zero hours on Project A -> operator generates and signs `#2` ("No Work Performed"). Final week generates `#3` with `Final` checked.
  - *Expected:* Immutable `CertifiedPayrollSignature` records SHA-256 payload/PDF digests and second-factor auth; unauthorized users or non-MFA sessions are rejected (`403`); PDFs lock under retention policy and cannot be deleted.
- **J4 — LCPtracker Code-Mapped Export & Batch Splitting (Phase 2):**
  - *Scenario:* Operator maps internal classifications (`Carpenter`, `Common Laborer`) and deductions to exact portal strings, sets `max_rows_per_file = 200`, and exports a 250-row week.
  - *Expected:* Unmapped codes block export with actionable error messages; valid export produces two clean files (`200` + `50` rows) matching portal headers and tying 100% to WH-347 totals.
- **J5 — Copeland Act Deduction Guardrail (Phase 2):**
  - *Scenario:* Operator attempts to apply a non-exempt tool deduction on a covered federal pay run without a `29 CFR 3.6` DOL approval reference.
  - *Expected:* Pre-commit check blocks certification with regulatory explanation until either removed or linked to a documented DOL approval record.
- **J6 — Fringe Annualization & 500-Hour DCPP Safe Harbor (Phase 3):**
  - *Scenario:* Employer pays $600/month ($7,200/yr) health insurance for a worker working 1,000 DBRA hours and 1,000 private hours (2,000 total), plus $2.00/hr into an immediate-entry 401(k) vesting within 500 hours.
  - *Expected:* Health credit annualizes across all 2,000 hours (`$3.60/hr`, never `$7.20/hr`); DCPP exempts from annualization (`$2.00/hr`); contractor admin overhead cannot be added; WH-347 Box 5 table itemizes both credits and computes any remaining cash-in-lieu shortfall.
- **J7 — Daily Apprentice Ratio Enforcement & 90-Day Probation Expiry (Phase 3):**
  - *Scenario:* Registered 1:1 Carpenter apprenticeship program has 1 journeyworker and 2 registered apprentices on Project A on Tuesday; a third worker's 90-day probation expired Monday.
  - *Expected:* Excess apprentice on Tuesday and expired probationer are flagged and automatically paid full journeyworker WD base + fringe for affected hours; compliant hours pay apprentice step percentage and program fringe rule.
- **J8 — Guam H-2B Highest-Rate-Wins, Parity, Site Lock & Monthly Report (Phase 4):**
  - *Scenario:* Company with `h2b_guam` enabled has an H-2B Carpenter (approved for Project A only) and a U.S.-resident Carpenter on Project A governed by **`GU20260002` Mod 1 (`05/18/2026`, NDAA Building)** (`Carpenter` `$18.03` base + `$0.00` fringe) vs. GDOL `8/24/2026` CCPWR (`Carpenters` `$19.10`). H-2B worker tries to clock into unapproved Project B, and has a `$90/wk` lodging deduction without GDOL >$80 approval.
  - *Expected:* Clock-in to Project B is blocked (`17 GAR § 7118`); `$90/wk` lodging deduction is blocked until capped at `min(actual_cost, $80)` with filed consent or GDOL approval (`17 GAR § 7108`); both H-2B and local Carpenters resolve to at least `$19.10/hr` (`22 GCA § 3106`); monthly GDOL Workplace Report exports accurately by the 7th.
