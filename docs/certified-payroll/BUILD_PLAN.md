# Certified Payroll — Build Plan

**Status:** Draft for spec approval. No application code yet.
**Date:** December 11, 2026
**Inputs:** [SPEC.md](SPEC.md), [RESEARCH.md](RESEARCH.md), [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md), [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md)

This plan turns the spec into PR-sized slices that agents can start now. Most of the module can be built **dark**: on demo companies only, behind a switch that real clients cannot turn on. The JMC discovery call decides order and a few formats, not the foundations.

Ground rules that apply to every slice:

- **Module, not client code.** No JMC-specific branches, craft lists, rates or forms in code. Anything that varies by contract, agency or client is data (section 4).
- **Off by default.** `company.certified_payroll` stays an unassigned add-on, and every certified-payroll switch is demo-only until Leon says a real client may turn it on (slice CP-5.3). Building, merging and deploying a slice never turns anything on for a real company.
- **Outside reviews never block.** Each open legal or agency point ships with the conservative default named in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) and a setting to change it.
- **Switch off means unchanged payroll.** With the switch off (or no certified hours on a paycheck), payroll output is byte-for-byte what it is today. The existing golden and parity suites prove it on every money slice.

---

## 1. How the platform builds modules today

The plan follows the patterns below. Paths are relative to the repo root.

### 1.1 Entitlement vs. operational switch

| Concern | Where it lives | What certified payroll does with it |
|---|---|---|
| Module catalog | `api/app/services/platform_module_catalog.rb` — `MODULES` (scope, kind, `requires`, `placeholder`), `SWITCHES` (switch → owning module and registry) | `company.certified_payroll` already exists as `kind: :addon, placeholder: true`. CP-0.1 drops `placeholder`, writes a real description, and maps the new switch keys to it. No `requires`: native timekeeping is optional (spec §2.1). |
| Plans and add-ons | `api/app/services/platform_plan_catalog.rb` — `COMPANY_ADDON_KEYS` already lists `company.certified_payroll` | No change. It stays an add-on outside every plan tier. |
| Entitlement checks | `api/app/services/platform_entitlements.rb` — `require_switch!` re-reads entitlements inside the lock and raises `ModuleNotEntitled` (403, `module_not_entitled`) | Every certified-payroll write goes through `require_switch!` after taking its locks, like loan schedules. |
| Switch registry | `api/app/services/module_switch.rb` — `KEYS`, `PARENTS`, `LABELS`, `CHECKS`, `NOTES`, `DEMO_ONLY_KEYS`, `NEW_SHAPE_DEMO_ONLY_KEYS`, `SECOND_FACTOR_KEYS`, `PAYROLL_LIFECYCLE_LOCK_KEYS` | Parent `payroll.certified_payroll` lands in CP-0.1. Each child switch lands with the first slice that gives it behaviour (not all at once; an empty switch is a switch someone can turn on for nothing). |
| Switch rows | `api/app/models/company_module_switch.rb` (`turned_on_at`, `turned_off_at`, `.open`) | Reused as-is. Calculation rows record the open switch row id, as `payroll_item_loan_schedule_lines.company_module_switch_id` does. |
| Locks | `ModuleSwitch.with_open!`, `with_open_family`, `with_open_locks` (Organization → Company → open switch rows in key order) | Readers and writers use `with_open_family(parent_key: "payroll.certified_payroll", ...)`. Payroll commit adds the key to `PAYROLL_LIFECYCLE_LOCK_KEYS` in CP-1.4. |
| Admin UI | `web/src/pages/CompanyPackage.tsx` (add-on cards; line ~489 hard-codes `company.certified_payroll` as "Reserved"), `web/src/pages/CompanyModules.tsx` (switches) | CP-0.1 removes the hard-coded placeholder fallback so the catalog flag drives it. |
| Tests that pin the catalog | `api/spec/services/platform_module_catalog_spec.rb`, `module_switch_spec.rb`, `module_switch_demo_activation_spec.rb`, `module_switch_lock_order_concurrency_spec.rb`, `module_switch_payroll_regression_spec.rb`, `company_entitlement_enforcement_spec.rb` | Updated in the slice that adds each key. |

The closest finished analog is **scheduled loan deductions** (`payroll.loan_deduction_schedules`): design doc `docs/payroll/LOAN_DEDUCTION_SCHEDULES.md`, migration `api/db/migrate/20261208200000_create_loan_deduction_schedules.rb`, DB guards `api/db/migrate/support/loan_schedule_guards.rb`, per-paycheck frozen lines `payroll_item_loan_schedule_lines`, and fixtures `api/spec/fixtures/loan_schedules/`. Certified payroll copies its shape: a money module that writes frozen per-paycheck calculation rows next to the existing payroll item.

### 1.2 Tables, tenancy and DB guards

- Every company table is listed in `RlsTables::RLS_PROTECTED_TABLES` (`api/lib/rls_tables.rb`); child-only tables can use `RLS_PARENT_PROTECTED_TABLES`; platform-wide reference data goes in `RLS_GLOBAL_TABLES` (for example `tax_tables`, `annual_tax_configs`).
- Creation migrations install the company policy the way the loan-schedule migration does (`install_rls_policies`: load `db/rls_policies.sql`, call `pg_temp.install_company_policy(...)`, and `ENABLE`/`FORCE` row level security when the database already enforces it).
- Composite tenant foreign keys (`column: %i[x_id company_id], primary_key: %i[id company_id]`) and `on_delete: :restrict`, as in the loan-schedule migration.
- Append-only and immutability triggers live in a `db/migrate/support/*_guards.rb` module and are registered in `api/lib/database_integrity.rb` so `db/integrity.sql` restores them.
- New admin controllers need entries in `api/app/policies/staff_role_policy.rb` (and `test_workspace_safety_policy.rb` if they write).

### 1.3 Web routes

Pages load through `lazyPage(...)` in `web/src/App.tsx` (117 today) and company-scoped pages are child routes wrapped in `StaffOnlyRoute` and `CapabilityRoute` (for example `timekeeping-review` at `web/src/App.tsx:434`). Certified payroll adds child routes under the same company route, staff-only at first:

| Route (company child) | Page | Slice |
|---|---|---|
| `certified-payroll/projects` | `CertifiedPayrollProjects` | CP-0.3 |
| `certified-payroll/projects/:projectId` | `CertifiedPayrollProject` (regimes, WDs, rates) | CP-0.3, CP-0.4 |
| `certified-payroll/classifications` | `CertifiedPayrollClassifications` | CP-0.3 |
| `certified-payroll/hours` | `CertifiedPayrollHours` (weekly grid + CSV import) | CP-1.1 |
| `certified-payroll/reports` | `CertifiedPayrollReports` (weekly reports, sign, download) | CP-1.6–CP-1.8 |

Client-portal exposure waits for the operating-model answer (B1).

### 1.4 How a paycheck is calculated today

- `PayPeriod` (`api/app/models/pay_period.rb`) moves through approve and commit in `api/app/services/pay_period_lifecycle_service.rb` (`approve!`, `commit!`), which locks switches in `PAYROLL_LIFECYCLE_LOCK_KEYS` order.
- Hours reach a paycheck as `DailyTimeRecord` → `PayrollTimeAllocation` (`api/app/models/payroll_time_allocation.rb`) → `PayrollItem#wage_rate_hours` buckets (`label`, `rate`, `regular_hours`, `overtime_hours`, `holiday_hours`, `pto_hours`). Native clock days are projected by `api/app/services/timekeeping/native_hours_worksheet_preview.rb` (`ledger_key: "native_clock"`).
- `PayrollCalculator.for(...)` (`api/app/services/payroll_calculator.rb`) picks `HourlyPayrollCalculator` (`api/app/services/hourly_payroll_calculator.rb`). `#calculate_multi_rate_gross_pay` pays `overtime_hours × rate × 1.5` **per bucket** (`OvertimePremium::EMPLOYEE_MULTIPLIER`, `api/app/services/overtime_premium.rb`). There is no weighted-average regular rate, no fringe exclusion and no WD floor. This is the main money change (CP-1.3).
- Earnings rows are `PayrollItemEarning`; deductions and employer contributions are `PayrollItemDeduction` keyed by `DeductionType`; tax treatment of each component comes from `PayComponentTaxRule` (`api/app/models/pay_component_tax_rule.rb`, versioned and effective-dated).
- Pre-commit warnings come from `api/app/services/payroll_wage_warnings.rb` (`warning(code, inputs, message)`, reviewed with `record_review!`); hard readiness blocks from `api/app/services/payroll_readiness_policy.rb`.
- Official forms are drawn over the agency PDF with `api/app/services/official_pdf_overlay.rb` and templates in `api/lib/assets/` (for example `irs_form_w2gu_2026.pdf`).
- The e-signature pattern to copy is `api/app/models/employee_w4_signature.rb` (ceremony version, SHA-256 payload/PDF/session digests, `auth_level`, immutable).
- Golden tests to copy: `api/spec/requests/golden_payroll_regression_spec.rb` with `api/spec/fixtures/golden_payroll/biweekly_2026.yml`, and the byte-exact file goldens `api/spec/fixtures/efw2_2026_golden.txt` and `pub1220_2026_golden.txt`.

---

## 2. Design decisions this plan adds to the spec

These refine [SPEC.md](SPEC.md). They go into the spec at approval time.

1. **Separate hours input from frozen calculation.** The spec's `certified_payroll_time_entries` mixes entered hours with resolved rates. Split it:
   - `certified_payroll_time_entries`: the **input** (employee, work date, project, classification, hours, source). Editable until the pay period is approved.
   - `payroll_item_certified_lines`: the **frozen output** written by the calculator (resolved WD and rule versions, applied rates, ST/OT split per day, cash fringe, plan credit, trace). Same lifecycle as `payroll_item_loan_schedule_lines`. Reports read only these rows.
2. **A versioned rule library.** Statutory parameters (OT threshold and multiplier, probation limit, retention years, CWHSSA damages rate, holiday count) are rows in a global, effective-dated `certified_payroll_rule_sets` table, not constants. Every frozen line stores the rule-set version it used. Section 4 lists what goes there.
3. **Versioned report formats.** Each output format (WH-347 Jan 2025, each portal template, GovGuam invoice certification) is a registered format with a version, a template file and a field map. A report stores the format version it was rendered with, so a re-render years later uses the same layout.
4. **Child switches arrive with their behaviour**, not all in CP-0.1.
5. **Salaried workers on covered work** are not in the spec. Default: a salaried employee with covered hours blocks the report until staff confirm hourly-equivalent treatment (new Q17, SR-16).
6. **Holiday and PTO hours on covered weeks** are not in the spec. Default: they are not hours worked (no OT, no WH-347 hours), paid at the employee's base rate, and shown in All Work gross only (new SR-17). GovGuam's 10 paid holidays stay in CP-2.4.

---

## 3. Phases and slices

Each slice is one PR. "Money" marks slices that change what someone is paid or what a certified report says; they follow the money review rules in section 7. "Dark" means it can be built and merged now without any JMC answer.

Legend for blockers: `Q#`/`B#` = [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md); `SR-#` = [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) (never blocking: ship the default).

### Phase 0 — Foundations (all dark)

#### CP-0.1 Register the module and parent switch
- **Scope:** Make `company.certified_payroll` a real add-on (drop `placeholder`, real description). Add `payroll.certified_payroll` to `ModuleSwitch::KEYS`, `LABELS`, `SECOND_FACTOR_KEYS` and `PlatformModuleCatalog::SWITCHES` (owning module `company.certified_payroll`). Add it to `DEMO_ONLY_KEYS` with its own blocker message ("Certified payroll is available for demo companies only until release."). `NOTES`: "Not usable yet: screens arrive in follow-up releases." `CHECKS`: `pay_schedule` (confirmed weekly pay schedule), `workweek` (confirmed workweek), `certifying_official` (named certifying official with MFA), `demo_script` (demo rehearsal passed).
- **Files:** `api/app/services/platform_module_catalog.rb`, `api/app/services/module_switch.rb`, `web/src/pages/CompanyPackage.tsx` (remove the hard-coded placeholder fallback), specs listed in 1.1.
- **Migration / RLS:** none.
- **Acceptance:** catalog spec lists the switch under `company.certified_payroll`; turning it on for a non-demo company fails with the blocker; turning it on without entitlement returns `module_not_entitled` when the company is enforced; turning it on needs a fresh second factor; Company Package shows the add-on without "Reserved".
- **Depends on:** nothing. **Blocked by:** nothing.

#### CP-0.2 Rule library (versioned statutory parameters)
- **Scope:** Global `certified_payroll_rule_sets` table: `regime_key`, `version`, `effective_from`, `effective_to`, `params` (jsonb validated against a Ruby schema per regime), `source_citations` (jsonb), `review_refs` (SR ids), `approved_by_id`, `approved_at`. Model, schema validator, seed rows for `federal_dbra`, `govguam_5gca_5801`, `govguam_ch55` from [RESEARCH.md](RESEARCH.md) (section 4 lists the keys). Read API: `CertifiedPayroll::Rules.for(regime_key, on: date)`. No UI beyond a read-only staff view; edits by migration or a platform-admin rake task with audit log, like tax tables.
- **Files:** new `api/app/models/certified_payroll_rule_set.rb`, `api/app/services/certified_payroll/rules.rb`, migration, `api/lib/rls_tables.rb`.
- **Migration / RLS:** one table in `RLS_GLOBAL_TABLES`. Append-only guard (new version instead of update) in `db/migrate/support/certified_payroll_guards.rb`, registered in `database_integrity.rb`.
- **Acceptance:** lookup returns the version effective on a date; overlapping ranges for one regime are rejected; updating `params` of a used version is refused by the DB; every seeded value cites its source.
- **Depends on:** CP-0.1. **Blocked by:** nothing.

#### CP-0.3 Projects, layered regimes and classifications
- **Scope:** `certified_payroll_projects`, `certified_payroll_project_regimes`, `certified_payroll_classifications` as in spec §4.1 (items 1, 2, 4), including per-project settings `overtime_method`, `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment`, `submission_channel`, `requires_no_work_reports`, `next_payroll_sequence_number`, `contractor_role`. Admin API (CRUD with archive, no hard delete once used) and staff pages `certified-payroll/projects`, `.../projects/:projectId`, `certified-payroll/classifications`. Optional links: project → `timekeeping_sites`, classification → `timekeeping_work_categories`.
- **Files:** models, `api/app/controllers/api/v1/admin/certified_payroll/*`, `staff_role_policy.rb`, `web/src/pages/certified-payroll/*`, `web/src/services/certified-payroll.ts`, lazyPage routes in `web/src/App.tsx`.
- **Migration / RLS:** three tables in `RLS_PROTECTED_TABLES`, composite tenant FKs, unique `(company_id, code)`.
- **Acceptance:** with the switch off, every endpoint answers 403/"module is off" and the routes show the off state; a project can hold zero, one or several regimes; settings default to the conservative values in SR-02/SR-08; audit log entries on every change.
- **Depends on:** CP-0.1. **Blocked by:** nothing. (Q3 and Q6 only change which regimes JMC configures.)

#### CP-0.4 Wage determinations and trade rates
- **Scope:** `certified_payroll_wage_determinations` and `certified_payroll_wd_rates` (spec §4.1 items 3, 5). Add a revision (new modification number with `effective_on`) without touching earlier ones. Upload the WD PDF to private storage (same private-bucket path as signed form uploads). Paste or CSV import of rates for one WD with a preview and per-row errors. Conformance fields stored but the SF-1444 workflow waits for CP-2.5.
- **Files:** models, controllers, `CertifiedPayroll::WdRateImport`, project detail page tabs.
- **Migration / RLS:** two tables, `RLS_PROTECTED_TABLES`. DB guard: a WD revision or rate referenced by any `payroll_item_certified_lines` row cannot be updated or deleted (added when that table lands in CP-1.3a; this slice adds the trigger function).
- **Acceptance:** J1 data set loads (`GU20260002` Mod 0 and Mod 1; layered `GU20260001` + `2015-5693` Rev. 27); revision effective dates cannot overlap inside one regime; import rejects unknown classifications with row numbers.
- **Depends on:** CP-0.3. **Blocked by:** nothing.

#### CP-0.5 Rate resolver (pure service) — Money
- **Scope:** `CertifiedPayroll::RateResolver.resolve(company:, employee:, project:, classification:, work_date:, employee_base_rate:, fringe_credit: 0, overrides: {})` returning an immutable result: governing WD base, fringe and total across all active regimes (spec §5.1 highest-rate-wins), required basic, applied basic, plan fringe, cash fringe, the rule-set and WD ids used, and a human-readable trace. Raises a typed error for a missing rate. No database writes, no payroll integration. Apprentice and H-2B inputs are accepted as nil and arrive in Phases 3–4.
- **Files:** `api/app/services/certified_payroll/rate_resolver.rb`, table-driven spec with fixture `api/spec/fixtures/certified_payroll/resolver_cases.yml`.
- **Migration / RLS:** none.
- **Acceptance:** every worked example in RESEARCH §1.9 and spec J1/J2 resolves to the documented cents; layered-regime case records both WD ids; missing rate raises; result is identical for the same inputs (no clock or DB reads beyond the locked records passed in).
- **Depends on:** CP-0.2, CP-0.4. **Blocked by:** nothing (SR-02, SR-08 default to conservative settings).

### Phase 1 — Weekly certified payroll with WH-347 (dark until CP-5.3)

#### CP-1.1 Certified hours entry (manual grid and CSV)
- **Scope:** `certified_payroll_time_entries` (input only, see decision 2): `company_id`, `pay_period_id`, `employee_id`, `work_date` (company workweek timezone), `project_id` (nullable = non-covered), `classification_id`, `regular_hours` (entered as hours worked; OT is derived), `source_type`, `source_reference_ids`, `entered_by_id`. Weekly grid page (employee × day × project/classification) and CSV import with preview. Validation: weekly pay period required when any line is on a covered project; work date inside the pay period; classification has a rate on that date (warning here, blocker at approval).
- **Files:** model, controller, `CertifiedPayroll::HoursImport`, `web/src/pages/certified-payroll/CertifiedPayrollHours.tsx`.
- **Migration / RLS:** one table, `RLS_PROTECTED_TABLES`; entries lock (DB trigger) once the pay period is approved.
- **Acceptance:** J2 week (20h Laborer, 16h Carpenter with a Wednesday split, 10h private) can be entered by grid and by CSV and produces identical rows; edits after approval are refused; totals per employee match the hours the paycheck will use.
- **Depends on:** CP-0.4. **Blocked by:** nothing. Q12 and Q8 decide whether this or CP-1.2 is JMC's main path, not whether it is built.

#### CP-1.2 Native timekeeping bridge
- **Scope:** Project approved native clock days into certified time entries: site → project and work category → classification mapping (from CP-0.3 links), one line per shift from `TimekeepingWorkChoiceRecord`. Add `timekeeping_work_lines` (spec §4.2 item 5) for **reviewer splits** in shift review. Meal-break and split-shift rules stay at shift level (`Timekeeping::PolicyEvaluator` untouched). Phone and kiosk mid-shift switching is CP-2.7.
- **Files:** `api/app/services/timekeeping/native_day_projection.rb` (new certified projection beside it), shift review page, migration.
- **Migration / RLS:** `timekeeping_work_lines` in `RLS_PROTECTED_TABLES`; exclusion constraint on `tsrange` inside the shift, mirroring `timekeeping_breaks`.
- **Acceptance:** a company without the switch sees no change in shift review or the hours worksheet (existing timekeeping specs pass unchanged); a split shift produces two entries whose hours sum to the shift's payable hours.
- **Depends on:** CP-1.1. **Blocked by:** nothing for the bridge; Q12 sets its priority.

#### CP-1.3a Calculation: straight time and cash fringe — Money
- **Scope:** `payroll_item_certified_lines` (frozen output). `CertifiedPayroll::WeeklyCalculation` groups a paycheck's entries by workweek, resolves each line (CP-0.5), and computes ST basic and cash-in-lieu on all hours. `HourlyPayrollCalculator#calculate_gross_pay` delegates to it only when the switch is open and the item has certified entries; otherwise today's path runs. New earning `prevailing_wage_cash_fringe` with a `PayComponentTaxRule` row (taxable for FIT, SS, Medicare; SR-11). In this slice any week over 40 hours on a covered line is a hard blocker ("overtime arrives in the next release").
- **Files:** `api/app/services/hourly_payroll_calculator.rb`, `api/app/services/certified_payroll/weekly_calculation.rb`, migration, seed for the tax rule.
- **Migration / RLS:** `payroll_item_certified_lines` in `RLS_PROTECTED_TABLES`; append-only after commit; enables the CP-0.4 WD/rate immutability trigger.
- **Acceptance:** golden cases (section 6) match to the cent; `golden_payroll_regression_spec.rb` and `api/spec/parity/*` pass unchanged; the cash fringe shows as its own stub line; recalculating an unchanged item writes identical lines.
- **Depends on:** CP-0.5, CP-1.1. **Blocked by:** nothing (SR-11 default).

#### CP-1.3b Calculation: CWHSSA/FLSA overtime — Money
- **Scope:** Chronological OT attribution across all lines (covered and private) past 40 hours in the workweek (threshold from the rule set). Weighted-average regular rate on basic cash only (29 CFR 778.115, 5.32), with `per_classification_wd_floor` (default) and `weekly_weighted_only`; `excess_cash_fringe_ot_treatment` both options; `rate_in_effect` allowed only with a recorded advance agreement (new small table `certified_payroll_ot_agreements`, employee + effective dates + document). Fringe never enters the 0.5× premium. Removes the CP-1.3a over-40 blocker.
- **Files:** `weekly_calculation.rb`, `api/app/services/certified_payroll/overtime_allocation.rb`, migration for agreements.
- **Migration / RLS:** one table, `RLS_PROTECTED_TABLES`.
- **Acceptance:** J2 OT figures match hand-computed goldens for each setting combination; invariants in section 6.2 hold over generated weeks; non-certified hourly employees in the same pay period are untouched.
- **Depends on:** CP-1.3a. **Blocked by:** nothing (SR-02 default `per_classification_wd_floor` + `include_full_cash_rate`; Q8 tells us whether JMC needs `rate_in_effect` soon).

#### CP-1.4 Compliance checks and payroll lifecycle — Money
- **Scope:** Certified checks in `PayrollWageWarnings` (reviewable) and `PayrollReadinessPolicy` / `PayPeriodLifecycleService#approve!` (hard blockers), from spec §5.3: missing WD rate, non-weekly pay period on a covered project, paid below WD base + fringe, salaried employee with covered hours (decision 5), missing worker contact details, approaching 7-day submission deadline. Copeland and H-2B checks join in CP-2.1 and Phase 4. Add `payroll.certified_payroll` to `PAYROLL_LIFECYCLE_LOCK_KEYS`.
- **Files:** `payroll_wage_warnings.rb`, `payroll_readiness_policy.rb`, `pay_period_lifecycle_service.rb`, `module_switch.rb`.
- **Acceptance:** each blocker stops approval with a plain message naming the worker and fix; switch turn-off racing a commit follows `module_switch_lock_order_concurrency_spec.rb` (no deadlock, no half-written lines).
- **Depends on:** CP-1.3a (CP-1.3b for OT checks). **Blocked by:** nothing.

#### CP-1.5 Weekly reports: numbering, No Work, Final, snapshot — Money
- **Scope:** `certified_payroll_reports` (spec §4.4 item 11) built from frozen lines after commit: one report per project per workweek, sequence numbers from `next_payroll_sequence_number`, No Work reports for idle weeks when the project asks for them, Final flag, `calculation_snapshot` with per-row figures and All Work gross/deductions/net taken from the committed paycheck, plus tie-out hashes. A paycheck spanning two workweeks (biweekly while not covered, or a corrective run) maps each week separately.
- **Files:** model, `CertifiedPayroll::ReportBuilder`, reports page list.
- **Migration / RLS:** one table, `RLS_PROTECTED_TABLES`; unique `(project_id, payroll_sequence_number)`.
- **Acceptance:** J2 report has two rows for the split worker; All Work figures equal the paycheck to the cent; No Work and Final reports number correctly (J3); snapshot is identical when rebuilt from the same committed data.
- **Depends on:** CP-1.3b, CP-1.4. **Blocked by:** nothing (Q16 only sets JMC's starting sequence number).

#### CP-1.6 WH-347 PDF (Jan 2025 edition)
- **Scope:** Download the official DOL WH-347 (OMB 1235-0008, rev. Jan 2025, exp. 01/31/2028) into `api/lib/assets/` (a federal form, public domain) and verify headers against it (SR-15, done in this slice by inspection). Register format `wh347_2025_01` with a field map. Render with `OfficialPdfOverlay`: page 1 rows (last 4 of SSN or worker ID only), continuation pages, page 2 Statement of Compliance with boxes, an unsigned "DRAFT" watermark until signed (reuse `pdf_preview_watermark.rb`).
- **Files:** `api/app/services/certified_payroll/wh347_pdf.rb`, `api/lib/assets/dol_wh347_2025_01.pdf`, format registry.
- **Acceptance:** golden field-value files for J2 and J3 match; no full SSN, address, phone or email appears in extracted PDF text (test asserts it); 30-worker week paginates.
- **Depends on:** CP-1.5. **Blocked by:** nothing (B3 is a courtesy check, SR-15 is resolved by inspecting the public form).

#### CP-1.7 Statement of Compliance e-signature
- **Scope:** Certifying-official designation per company (user, title, phone, email; MFA required). `certified_payroll_signatures` on the `EmployeeW4Signature` pattern (ceremony version, payload/PDF/session SHA-256, `auth_level: second_factor`, typed name and title, IP, user agent). Signing freezes the snapshot, stamps the verification footer, stores the signed PDF privately. Wet-signature path: download a DRAFT PDF, upload the signed scan, mark as wet-signed.
- **Files:** model, ceremony service, controller with MFA step-up (`MfaPolicy::STEP_UP_MAX_AGE_MINUTES`), reports page actions.
- **Migration / RLS:** `certified_payroll_signatures`, `certified_payroll_certifying_officials` in `RLS_PROTECTED_TABLES`; immutability trigger on signatures.
- **Acceptance:** J3 passes; a non-designated user or a stale second factor gets 403; signed PDF digest matches the stored digest; the signed report cannot be edited.
- **Depends on:** CP-1.6. **Blocked by:** nothing (Q5 and B2 set who JMC designates and whether wet ink is the default; SR-01, SR-12 defaults apply).

#### CP-1.8 Retention lock and corrections
- **Scope:** Retention date per spec §6.4 enforced by DB trigger on reports, signatures, frozen lines, time entries and WD PDFs. Corrections: a corrective paycheck (`PayPeriodCorrectionService`) that changes a reported week marks the old report `superseded` and builds a revised report with the same sequence number and a "Revised" note, needing a new signature.
- **Files:** `db/migrate/support/certified_payroll_guards.rb`, `database_integrity.rb`, `pay_period_correction_service.rb` hook, report builder.
- **Acceptance:** delete attempts before the lock date fail at the DB; a corrected paycheck produces a revised report whose All Work figures match the corrected paycheck; the original stays readable.
- **Depends on:** CP-1.7. **Blocked by:** nothing (Q16 tells us how much history JMC needs readable).

#### CP-1.9 Demo data set and end-to-end journeys
- **Scope:** Synthetic demo company seed (weekly schedule, Guam workweek, projects on `GU20260002`, `GU20260010`, layered `GU20260001` + `2015-5693`, classifications, workers with no real data). Browser journeys J1–J3 in `web/e2e/`. Operator script in `docs/certified-payroll/DEMO_SCRIPT.md` that the `demo_script` check points to.
- **Acceptance:** J1–J3 pass in CI's `browser` job on demo data; `application-qa` walkthrough recorded by an independent auditor before Leon tests.
- **Depends on:** CP-1.8.

### Phase 2 — Exports, GovGuam, deduction guards, field workflow

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by |
|---|---|---|---|---|---|
| **CP-2.1** Copeland deduction guard — Money | Add `copeland_category`, approval reference and expiry to `DeductionType`; blocker for restricted deductions on covered paychecks without DOL approval (J5). Part of the parent switch; no child switch. | Columns on `deduction_types` (already RLS) | CP-1.4 | Yes | Q10 only to classify JMC's deductions (data) |
| **CP-2.2** Export framework + `custom_csv` | Child switch `payroll.certified_payroll.portal_exports`; `certified_payroll_portal_mappings`; format registry entries with header lists, code maps, PII opt-in per SR-14, `max_rows_per_file` splitting (J4). | One table, `RLS_PROTECTED_TABLES` | CP-1.5 | Yes | — |
| **CP-2.3** LCPtracker and eMars templates | Exact column specs as versioned formats. | none | CP-2.2 | **No** | Q4, sample docs, SR-13 |
| **CP-2.4** GovGuam invoice certification + 10 holidays | `5 GCA § 5805` certification export per invoice period; holiday tracker per `paid_holidays_per_year_required`. | One table for holiday entries | CP-1.5 | Partly (framework yes, layout after a real DOA Form 295 contract) | Q3, SR-07 |
| **CP-2.5** SF-1444 conformance and retro pay — Money | Pending conformance rate → retro adjustment run when approved. | Columns already on `wd_rates`; adjustment link table | CP-1.8 | Yes | Q7 sets priority only |
| **CP-2.6** Field tickets | Child switch `payroll.certified_payroll.field_tickets`; daily crew report and/or T&M ticket. | TBD | CP-1.1 | **No** | Q13, field ticket sample |
| **CP-2.7** Phone and kiosk mid-shift switch | Worker picks a new project/classification mid-shift; writes `timekeeping_work_lines` with `phone_switch` / `kiosk_switch`. | none | CP-1.2 | Yes (build), priority waits | Q8, Q12 |

### Phase 3 — Fringe plans and apprentices

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by |
|---|---|---|---|---|---|
| **CP-3.1** Fringe plans and annualized credits — Money | Child switch `...fringe_plans`; `certified_payroll_fringe_plans`, `certified_payroll_fringe_credits`; annualization across all hours, DCPP exemption with attestation, admin-cost exclusion (J6). Resolver uses `fringe_credit`. | Two tables, `RLS_PROTECTED_TABLES` | CP-1.3b | Yes | Q9 sets priority; SR-04 default |
| **CP-3.2** WH-347 page 2 fringe table | Hourly credit table and column 6B totals. | none | CP-3.1, CP-1.6 | Yes | — |
| **CP-3.3** Employer fringe deposit tracker | Deposit cadence separate from the 5-day withheld-remittance queue. | One table | CP-3.1 | Yes | SR-10 default |
| **CP-3.4** Apprentice enrollments | Child switch `...apprentices`; `employee_apprentice_enrollments` with 90-day probation validation; step percent and fringe rule. | One table | CP-0.5 | Yes | Q11 sets priority |
| **CP-3.5** Daily ratio check and promotion — Money | Per project/classification/day ratio; excess or unregistered hours paid at journeyworker rate; operator picks which apprentice is promoted (SR-05), audited (J7). | none | CP-3.4, CP-1.3b | Yes | SR-05 default |

### Phase 4 — Guam H-2B pack

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by |
|---|---|---|---|---|---|
| **CP-4.1** CCPWR schedule | Global effective-dated `guam_ccpwr_schedules` seeded from the GDOL 8/24/2026 table. | `RLS_GLOBAL_TABLES` | CP-0.2 | Yes | — |
| **CP-4.2** H-2B profiles and site lock | Child switch `...h2b_guam`; `employee_h2b_profiles`, `employee_h2b_approved_projects`; clock-in and entry refusal outside approved project/trade. | Two tables | CP-4.1, CP-1.2 | Yes | Q2 sets priority |
| **CP-4.3** CCPWR floor and local parity — Money | Resolver inputs `ccpwr_floor`, `parity_floor`; `ccpwr_offsets_fringe` off by default (SR-08) (J8). | none | CP-4.2, CP-0.5 | Yes | SR-08 default |
| **CP-4.4** Board and lodging cap, remittance ban — Money | `$80/wk` or actual-cost cap with consent upload; off-island remittance deduction blocked. | Columns on profiles / deduction types | CP-4.2, CP-2.1 | Yes | SR-09 default |
| **CP-4.5** GDOL monthly workplace report | CSV + printable PDF, due by the 7th reminder. | none | CP-4.2 | Partly | SR-09 (format) |

### Phase 5 — Client cutover (waits for JMC)

| Slice | Scope | Blocked by |
|---|---|---|
| **CP-5.1** Historical carry-over | Starting sequence numbers per project; read-only archive of prior certified reports (upload as documents); YTD via the existing register import path. | Q15, Q16 |
| **CP-5.2** Parallel run | Use `payroll_parallel_run_reviews` to compare weekly results against the client's current system until the agreed bar is met. | B5, sample documents |
| **CP-5.3** Real-client release | Remove `payroll.certified_payroll` (and each ready child) from the demo-only list; assign the add-on to the client. **Only on Leon's explicit word.** | Leon; B1, B2 |

---

## 4. Rules and rates that must be data, not code

| What | Stored in | Scope | Versioning | Maintained by |
|---|---|---|---|---|
| Statutory parameters: OT threshold (40) and multiplier (1.5), fringe excluded from OT, probation max days (90), retention years (federal 3 after prime completion, 6 from pay date), CWHSSA damages per day (SR-06), submission deadline days (7), GovGuam paid holidays (10), Guam minimum wage | `certified_payroll_rule_sets` | Global per regime | Effective-dated rows; used versions are immutable; each frozen line stores the version | Platform admin via migration/rake, cited source required |
| Wage determinations and modifications | `certified_payroll_wage_determinations` | Project regime | Revision rows with `effective_on`; never edited once used | Staff or client per B4 |
| Trade rates (basic, fringe) | `certified_payroll_wd_rates` | WD revision × classification | Immutable once used | Same as WDs |
| Classifications (craft list) | `certified_payroll_classifications` | Company | Archive, never delete | Staff |
| Project policy: OT method, OT floor mode, excess-cash treatment, CCPWR-offsets-fringe, No Work reports, submission channel | `certified_payroll_projects` columns | Project | Audit log; frozen lines record the values used | Staff |
| Fringe handling: plans, funding type, annualization period, DCPP exemption, per-worker credits | `certified_payroll_fringe_plans`, `..._fringe_credits` | Company / employee | Effective-dated | Staff |
| Apprentice programs: step percent, fringe rule, program ratio, probation dates | `employee_apprentice_enrollments` | Employee | Effective-dated | Staff |
| Guam CCPWR rates | `guam_ccpwr_schedules` | Global | Effective-dated biennial schedules | Platform admin |
| Deduction rules (Copeland category, DOL approval, H-2B flags) | `deduction_types` columns | Company | Audit log | Staff |
| Tax treatment of cash in lieu | `pay_component_tax_rules` | Global (company override allowed) | Existing versioning | Platform admin |
| Report formats (WH-347 edition, portal templates, GovGuam certification, GDOL report) | Format registry (code + template file + field map), keyed `name@version` | Global | New edition = new version; reports store the version used | Engineering (a format is a reviewed file, not free-form data) |
| Portal code maps, PII columns, file row limits | `certified_payroll_portal_mappings` | Project | Audit log | Staff |

Report formats are the one place where "configurable" means a versioned, reviewed file in the repo rather than a settings screen: an agency form layout is not something an operator should edit, but adding a new edition must not touch old reports.

---

## 5. What can start now vs. what waits

**Start now (no JMC answer needed):** CP-0.1 through CP-0.5, CP-1.1 through CP-1.9, CP-2.1, CP-2.2, CP-2.5, CP-2.7 (build), all of Phase 3, CP-4.1 through CP-4.4. Order follows the dependency column; Phase 3 and 4 slices start after CP-1.3b.

**Waits for JMC:**

| Slice | Question(s) | What the answer changes |
|---|---|---|
| CP-2.3 LCPtracker / eMars templates | Q4, sample reports | Which templates to build at all, and exact columns |
| CP-2.4 GovGuam certification layout | Q3, sample WD/contract | Whether it is needed early; field layout |
| CP-2.6 Field tickets | Q13, field ticket sample | Whether it is a crew report, a T&M ticket, or both |
| CP-5.1 Historical carry-over | Q15, Q16 | Sequence numbers and history to carry |
| CP-5.2 Parallel run | B5 | The pass bar |
| CP-5.3 Release | B1, B2, Leon | Who does what; who signs; go decision |
| Client-portal screens (not yet sliced) | B1 | Whether JMC's own operator uses the screens or bureau staff do |

**Priority only (built either way, the answer reorders):** Q2 (Phase 4 earlier), Q8 and Q12 (CP-1.2 vs. CP-2.7 emphasis; `rate_in_effect` need), Q9 (Phase 3 earlier), Q11 (CP-3.4/3.5 earlier), Q5 (wet ink as the default), Q17 (salaried foremen handling).

**Configuration only (no code effect):** Q1, Q6, Q10, Q14, B4, B6, B7.

---

## 6. Test strategy

### 6.1 Layers

| Layer | What | Where |
|---|---|---|
| Unit, table-driven | Resolver and OT allocation cases from RESEARCH examples and J1/J2/J6/J7/J8, each row citing its source | `api/spec/services/certified_payroll/*`, `api/spec/fixtures/certified_payroll/*.yml` |
| Invariants | Generated weeks (random hours, classifications, private lines, rates) checked against the rules in 6.2 | Same, using a seeded generator so failures reproduce |
| Golden payroll | Full pay period through `PayPeriodLifecycleService` for named weeks; expected paycheck and report snapshot | `api/spec/requests/certified_payroll_golden_spec.rb` + `api/spec/fixtures/certified_payroll/golden/<case>/` |
| Golden files | WH-347 field values, portal CSV bytes, GovGuam certification, GDOL report | Same fixture folders |
| No-change guard | Existing `golden_payroll_regression_spec.rb`, `api/spec/parity/*`, `module_switch_payroll_regression_spec.rb` pass untouched on every money slice | Existing |
| DB guards | RLS registration (existing table-classification checks), immutability and retention triggers, composite tenant FKs | `api/spec/db/*`, `api/spec/migrations/*` |
| Concurrency | Switch turn-off during approve/commit/sign; two staff editing the same week | Pattern of `module_switch_lock_order_concurrency_spec.rb` |
| Authorization | 403 for switch off, not entitled, wrong role, stale MFA | Request specs |
| Browser | J1–J5 on the demo company | `web/e2e/certified-payroll-*.spec.ts` |
| Real-user audit | Independent `application-qa` walkthrough before Leon tests | QA notes in the PR |

### 6.2 Invariants every calculation must satisfy

1. Every covered hour's applied basic rate ≥ its WD basic rate, and basic + fringe paid ≥ WD total.
2. Cash in lieu is paid on every hour, ST and OT, and never enters the 0.5× premium.
3. With `per_classification_wd_floor`, each OT hour's premium ≥ 0.5 × that classification's WD basic rate.
4. OT hours in a workweek = max(total hours − threshold, 0), allocated in time order.
5. Sum of line earnings = the paycheck's wage earnings to the cent; WH-347 All Work gross, deductions and net = the paycheck.
6. Same inputs and versions give byte-identical frozen lines.
7. Switch off, or no certified entries: the paycheck equals the pre-module result.

### 6.3 Golden files

- One folder per case: `input.yml` (company settings, project, WDs, rule-set version, hours), `expected_paycheck.yml`, `expected_snapshot.json`, `expected_wh347_fields.json` (field name → printed value, read back from the rendered PDF), and for exports `expected_<format>.csv` (byte-exact).
- Starting cases: `j1_wd_revision_mid_period`, `j1_layered_regimes`, `j2_split_trades_private_ot` (each OT setting combination), `j3_no_work_and_final`, `cash_fringe_only_no_ot`, `thirty_workers_pagination`, `corrected_paycheck_revised_report`. Later phases add J4–J8.
- Expected values are **computed by hand** in a worksheet committed beside the case (`expected_workings.md`), not produced by the code under test. A reviewer from a second model family recomputes them independently (section 7).
- Regeneration only through `bin/rails certified_payroll:golden:regenerate CASE=...` with `CONFIRM_GOLDEN_REGENERATION=1`; a regenerated file must be explained line by line in the PR.
- WH-347 checks compare field values and assert each value sits inside its field box, rather than comparing pixels, so a font update doesn't break every test.
- When JMC's redacted sample reports arrive, add them as cases with synthetic names and IDs; never commit real worker data (the repo is public).

---

## 7. Review plan

- **Spec approval first.** This plan plus spec decisions 1–6 go through `shimizu-program`'s spec review (one Opus and one Gemini reviewer; add a GPT reviewer because the module touches money). Nothing in Phase 1 merges before spec approval. Phase 0 slices CP-0.1 to CP-0.4 carry no money logic and can merge once their own PR review passes.
- **Design notes for deep phases.** Before CP-1.3a, a short calculation design note (`docs/certified-payroll/CALCULATION_DESIGN.md`: data flow, lock order, recalculation behaviour, how lines map to `PayrollItemEarning` rows) reviewed by a GPT and a second-family reviewer.
- **Money slices** (marked "Money" above: CP-0.5, CP-1.3a, CP-1.3b, CP-1.4, CP-1.5, CP-2.1, CP-2.5, CP-3.1, CP-3.5, CP-4.3, CP-4.4):
  - At least two reviewers from model families different from the author's; one of them recomputes every new golden case by hand from `input.yml` before reading the code.
  - Reviewers check the no-change guard ran and passed on the final head.
  - Any change to a golden expected value needs a stated reason tied to a rule or SR item.
- **Security-sensitive slices** (CP-1.6 PII stripping, CP-1.7 signatures, CP-2.2 PII opt-in, CP-1.8 retention): one reviewer runs `security-review` against the diff.
- **Other slices:** normal `shimizu-pr-workflow` review.
- **Specialist reviews** run in parallel and update [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md). A confirmed answer that changes a default becomes a settings or rule-set change with a golden case, never a blocker on an in-flight slice.

---

## 8. Mapping questions to slices

| Question | Blocks | Reorders | Config only |
|---|---|---|---|
| Sample WH-347s / portal files | CP-2.3, CP-5.2 | | adds golden cases |
| Sample field ticket | CP-2.6 | | |
| Sample WDs and craft list | | | demo/golden realism; JMC setup |
| Q1 headcount, sites | | | rollout size |
| Q2 H-2B | | Phase 4 | |
| Q3 project mix | CP-2.4 layout | CP-2.4 | regimes per project |
| Q4 submission channel | CP-2.3 | | `submission_channel` |
| Q5 signer, wet ink | | | certifying official, wet-sign default |
| Q6 contract count, WD churn | | | |
| Q7 conformances | | CP-2.5 | |
| Q8 split days | | CP-1.2 vs. CP-2.7; `rate_in_effect` | |
| Q9 fringe practice | | Phase 3 | |
| Q10 deductions | | | Copeland categories |
| Q11 apprentices | | CP-3.4, CP-3.5 | |
| Q12 time capture | | CP-1.2 vs. CP-2.7 | |
| Q13 field ticket meaning | CP-2.6 | | |
| Q14 workweek, payday | | | workweek, pay schedule |
| Q15 current process | CP-5.1 | | |
| Q16 open contracts, sequence numbers | CP-5.1 | | `next_payroll_sequence_number` |
| Q17 salaried foremen (new) | | CP-1.4 rule | |
| Q18 holiday/PTO on covered weeks (new) | | | holiday handling (SR-17) |
| B1 operating model | CP-5.3; client-portal screens | | roles |
| B2 signing responsibility | CP-5.3 | | |
| B3 WH-347 template | | | courtesy check (SR-15 self-verified in CP-1.6) |
| B4 WD maintenance owner | | | permissions |
| B5 parallel-run bar | CP-5.2 | | |
| B6 packaging | | | commercial, outside code |
| B7 pipeline | | Phases 2–4 | |

---

## 9. Starting the work

1. Open the program: `/kickoff` for certified payroll so `program-state` tracks it (no program record exists yet), with this file and [SPEC.md](SPEC.md) as inputs.
2. Spec review round on SPEC + decisions in section 2.
3. In parallel, non-overlapping write slices: CP-0.1 (catalog and switch), then CP-0.2 and CP-0.3 in separate worktrees (different files), then CP-0.4, then CP-0.5.
4. Phase 1 after spec approval, in dependency order; CP-1.1 and CP-1.2 can run in parallel once CP-0.4 lands.
5. The JMC call can happen at any point; its answers update section 5 and reorder Phases 2–5.
