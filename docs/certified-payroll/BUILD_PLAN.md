# Certified Payroll — Build Plan

**Status:** Draft for spec approval, revision 3 (review fixes, see the end of this file). No application code yet.
**Date:** December 11, 2026
**Inputs:** [SPEC.md](SPEC.md), [RESEARCH.md](RESEARCH.md), [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md), [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md)

This plan turns the spec into PR-sized slices that agents can start now. Most of the module can be built **dark**: on demo companies only, behind a switch that real clients cannot turn on. The JMC discovery call decides order and a few formats, not the foundations.

Ground rules that apply to every slice:

- **Module, not client code.** No JMC-specific branches, craft lists, rates or forms in code. Anything that varies by contract, agency or client is data (section 4).
- **Off by default.** `company.certified_payroll` stays an unassigned add-on, and every certified-payroll switch is demo-only until the product owner says a real client may turn it on (slice CP-5.3). Building, merging and deploying a slice never turns anything on for a real company.
- **Outside reviews never block.** Each open legal or agency point ships with the conservative default named in [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md) and a setting to change it. Slices list SR items under "Defaults from", never under "Blocked by".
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
| Switch registry | `api/app/services/module_switch.rb` — `KEYS`, `PARENTS`, `LABELS`, `CHECKS`, `NOTES`, `DEMO_ONLY_KEYS`, `DEMO_ONLY_KEY_BLOCKER`, `NEW_SHAPE_DEMO_ONLY_KEYS`, `SECOND_FACTOR_KEYS`, `PAYROLL_LIFECYCLE_LOCK_KEYS` | Parent `payroll.certified_payroll` lands in CP-0.1. Each child switch lands with the first slice that gives it behaviour (an empty switch is a switch someone can turn on for nothing). |
| Switch rows | `api/app/models/company_module_switch.rb` (`turned_on_at`, `turned_off_at`, `.open`) | Reused as-is. Calculation rows record the open switch row id, as `payroll_item_loan_schedule_lines.company_module_switch_id` does. |
| Locks | `ModuleSwitch.with_open_locks` takes the canonical chain (Organization → Company → open switch rows in key order); `with_open_family` locks only the switch rows (`FOR SHARE`) | Writers that touch `Company`, `PayPeriod`, `PayrollItem` or reports use `with_open_locks`. Read-only screens and writers that touch only certified-payroll setup rows may use `with_open_family(parent_key: "payroll.certified_payroll", ...)`. Payroll approve and commit add the key to `PAYROLL_LIFECYCLE_LOCK_KEYS` in CP-1.3a ([CALCULATION_DESIGN.md](CALCULATION_DESIGN.md) D5). |
| Admin UI | `web/src/pages/CompanyPackage.tsx` (add-on cards; line ~489 hard-codes `company.certified_payroll` as "Reserved"), `web/src/pages/CompanyModules.tsx` (switches) | CP-0.1 removes the hard-coded placeholder fallback so the catalog flag drives it. |
| Tests that pin the catalog | `api/spec/services/platform_module_catalog_spec.rb`, `module_switch_spec.rb`, `module_switch_demo_activation_spec.rb`, `module_switch_lock_order_concurrency_spec.rb`, `module_switch_payroll_regression_spec.rb`, `company_entitlement_enforcement_spec.rb` | Updated in the slice that adds each key. |

The closest finished analog is **scheduled loan deductions** (`payroll.loan_deduction_schedules`): design doc `docs/payroll/LOAN_DEDUCTION_SCHEDULES.md`, migration `api/db/migrate/20261208200000_create_loan_deduction_schedules.rb`, DB guards `api/db/migrate/support/loan_schedule_guards.rb`, per-paycheck frozen lines `payroll_item_loan_schedule_lines` (built by the calculator, saved by `LoanSchedules::Lines.sync!` in `PayrollItem#calculate!`, `api/app/models/payroll_item.rb:890`), an approval guard (`PayPeriodLifecycleService#validate_loan_schedule_lines!`, `api/app/services/pay_period_lifecycle_service.rb:47`), and fixtures `api/spec/fixtures/loan_schedules/`. Certified payroll copies this shape.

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
| `certified-payroll/reports` | `CertifiedPayrollReports` (weekly reports, sign, download, revise) | CP-1.6–CP-1.8b |

Client-portal exposure waits for the operating-model answer (B1).

### 1.4 How a paycheck is calculated today

- `PayPeriod` (`api/app/models/pay_period.rb`) moves through approve, unapprove and commit in `api/app/services/pay_period_lifecycle_service.rb` (`approve!`, `unapprove!`, `commit!`), which locks switches in `PAYROLL_LIFECYCLE_LOCK_KEYS` order.
- Hours reach a paycheck as `DailyTimeRecord` → `PayrollTimeAllocation` (`api/app/models/payroll_time_allocation.rb`) → `PayrollItem#wage_rate_hours` buckets (`label`, `rate`, `regular_hours`, `overtime_hours`, `holiday_hours`, `pto_hours`). Native clock days are projected by `api/app/services/timekeeping/native_hours_worksheet_preview.rb` (`ledger_key: "native_clock"`).
- `PayrollCalculator.for(...)` (`api/app/services/payroll_calculator.rb`) picks `HourlyPayrollCalculator` (`api/app/services/hourly_payroll_calculator.rb`). `#calculate` runs `calculate_gross_pay` **twice**: once inside `calculate_base_gross_for_payroll_fields` (`payroll_calculator.rb:275`) and again directly. `#calculate_multi_rate_gross_pay` pays `overtime_hours × rate × BigDecimal("1.5")` **per bucket** (the 1.5 is hard-coded there and in `#calculate_single_rate_gross_pay`; `OvertimePremium::EMPLOYEE_MULTIPLIER` in `api/app/services/overtime_premium.rb` is used elsewhere). There is no weighted-average regular rate, no fringe exclusion and no WD floor. This is the main money change (CP-1.3a/b).
- `PayrollCalculator#historical_calculation?` (`payroll_calculator.rb:1284`) marks recalculation of history; certified resolution must not run there.
- Earnings rows are `PayrollItemEarning` with a closed `CATEGORIES` list (`api/app/models/payroll_item_earning.rb:6`), written by `HourlyPayrollCalculator#record_earnings_breakdown`. Deductions and employer contributions are `PayrollItemDeduction` keyed by `DeductionType` (`api/app/models/deduction_type.rb`, sub-categories include `loan`, `rent`, `phone`, `reimbursement`, `other`). Component tax treatment comes from `PayComponentTaxRule` (`api/app/models/pay_component_tax_rule.rb`), consumed through `PayComponentRuleSnapshotBuilder` (`api/app/services/pay_component_rule_snapshot_builder.rb`).
- Pre-commit warnings come from `api/app/services/payroll_wage_warnings.rb` (`warning(code, inputs, message)`, reviewed with `record_review!`; minimum wage from `MINIMUM_WAGES`, loaded from `api/config/guam_minimum_wages.yml`). `api/app/services/payroll_readiness_policy.rb` covers onboarding readiness and honors overrides, so it is **not** a place for certified blockers.
- Corrections run two ways: `PayPeriodCorrectionService` (`api/app/services/pay_period_correction_service.rb`, void and replace) and `IssueCorrectivePaycheckService` (`api/app/services/issue_corrective_paycheck_service.rb`, single-employee supplemental runs holding deltas, where original + active supplementals = corrected).
- Official forms are drawn over the agency PDF with `api/app/services/official_pdf_overlay.rb` and templates in `api/lib/assets/` (for example `irs_form_w2gu_2026.pdf`).
- The e-signature pattern to copy is `api/app/models/employee_w4_signature.rb` (ceremony version, SHA-256 payload/PDF/session digests, `auth_level`, immutable). Note `MfaPolicy.step_up_level` (`api/app/services/mfa_policy.rb:38`) falls back to `first_factor` while `REQUIRE_MFA` is off; signing must not use that fallback.
- Golden tests to copy: `api/spec/requests/golden_payroll_regression_spec.rb` with `api/spec/fixtures/golden_payroll/biweekly_2026.yml`, and the byte-exact file goldens `api/spec/fixtures/efw2_2026_golden.txt` and `pub1220_2026_golden.txt`.
- Parallel runs: `payroll_parallel_run_reviews` has a check constraint `source_system = 'quickbooks'` (`api/db/schema.rb:5550`).

---

## 2. Design decisions this plan adds to the spec

These are now written into [SPEC.md](SPEC.md) (sections cited).

1. **Separate hours input from frozen calculation** (SPEC §4.2). `certified_payroll_time_entries` holds the input (employee, work date, ordering key, project, classification, hours, source), editable until the pay period is approved. `payroll_item_certified_lines` holds the frozen output written by the calculator (resolved WD and rule versions, binding regime, applied rates, ST/OT split per day, cash fringe, plan credits, trace). Same lifecycle as `payroll_item_loan_schedule_lines`. Reports read only frozen lines.
2. **A versioned rule library** (SPEC §4.1 item 0). Statutory parameters are rows in a global, effective-dated `certified_payroll_rule_sets` table per regime: weekly-pay requirement, whether excess cash may offset fringe, OT thresholds, probation limit, retention years, damages rate, holiday count, H-2B lodging cap and report days. Every frozen line stores the rule-set version used. Guam minimum wage stays in `config/guam_minimum_wages.yml` (one source).
3. **Versioned report formats** (SPEC §6). Each output format (WH-347 Jan 2025, each portal template, GovGuam invoice certification, GDOL report) is a registered format with a version, a template file and a field map. A report stores the format version it was rendered with.
4. **Child switches arrive with their behaviour**, not all in CP-0.1 (SPEC §2.2).
5. **Salaried workers on covered work** (SPEC §5.3). Default: a salaried employee with covered hours blocks approval until staff confirm hourly treatment for that worker (Q17, SR-16).
6. **Holiday and PTO hours on covered weeks** (SPEC §5.2). Default: not hours worked (no OT, no WH-347 hours), paid at the employee's base rate, included in All Work gross only (Q18, SR-17). GovGuam's 10 paid holidays stay in CP-2.4.
7. **Layered regimes are resolved constraint by constraint** (SPEC §5.1). Each active regime is a separate set of floors; excess cash may offset fringe only in regimes whose rule set allows it (DBRA yes, SCA-style GovGuam `5 GCA §§ 5801–5805` no). Replaces the old `governing_wd_fringe = max(...)` formula.
8. **Overtime settings have a defined scope** (SPEC §5.2). The overtime method is chosen per employee per workweek (rate-in-effect only with a recorded advance agreement covering that week); the OT floor mode and excess-cash treatment apply per line from that line's project. Same-day entries carry an ordering key so OT attribution is deterministic.
9. **Deductions fail closed on covered paychecks** (SPEC §5.3). Any non-statutory deduction type without a Copeland Act classification is treated as restricted on a paycheck with covered hours. The guard ships in Phase 1, before signing.
10. **Reports have revisions** (SPEC §4.4). A report is identified by project, sequence number and revision number; corrections and non-money fixes create a new revision that needs a new signature.

---

## 3. Phases and slices

Each slice is one PR. "Money" marks slices that change what someone is paid or what a certified report says; they follow the money review rules in section 7. "Dark" means it can be built and merged now without any JMC answer.

Legend: `Q#`/`B#` = [QUESTIONS_FOR_JMC.md](QUESTIONS_FOR_JMC.md); `SR-#` = [SPECIALIST_REVIEW_LIST.md](SPECIALIST_REVIEW_LIST.md), always a default, never a blocker.

### Phase 0 — Foundations (all dark)

#### CP-0.1 Register the module and parent switch
- **Scope:** Make `company.certified_payroll` a real add-on (drop `placeholder`, real description). Add `payroll.certified_payroll` to `ModuleSwitch::KEYS`, `LABELS`, `SECOND_FACTOR_KEYS` and `PlatformModuleCatalog::SWITCHES` (owning module `company.certified_payroll`). Add it to `DEMO_ONLY_KEYS`, and turn `DEMO_ONLY_KEY_BLOCKER` (today a single phone-clock string, used at `module_switch.rb:496`) into a per-key map that keeps the phone clock's message word for word and adds "Certified payroll is available for demo companies only until release." `NOTES`: "Not usable yet: screens arrive in follow-up releases." `CHECKS`: `pay_schedule` (confirmed pay schedule meeting each project regime's weekly-pay rule), `workweek` (confirmed workweek), `certifying_official` (named certifying official with MFA), `demo_script` (demo rehearsal passed).
- **Files:** `api/app/services/platform_module_catalog.rb`, `api/app/services/module_switch.rb`, `web/src/pages/CompanyPackage.tsx` (remove the hard-coded placeholder fallback), specs listed in 1.1.
- **Migration / RLS:** adds the key to `company_module_switches_key_check` (NOT VALID, then validated, as for `payroll.register_import`). No new table.
- **Acceptance:** catalog spec lists the switch under `company.certified_payroll`; turning it on for a non-demo company fails with its own blocker, and the phone clock blocker is unchanged; turning it on without entitlement returns `module_not_entitled` when the company is enforced; turning it on needs a fresh second factor; Company Package shows the add-on without "Reserved".
- **Depends on:** nothing. **Blocked by:** nothing.

#### CP-0.2 Rule library (versioned statutory parameters)
- **Scope:** Global `certified_payroll_rule_sets` table: `regime_key`, `version`, `effective_from`, `effective_to`, `params` (jsonb validated against a Ruby schema per regime), `source_citations` (jsonb), `review_refs` (SR ids), `approved_by_id`, `approved_at`. Model, schema validator, and seed rows for all four regimes — `federal_dbra`, `govguam_5gca_5801`, `govguam_ch55`, `guam_h2b_ccpwr` — with the keys in section 4. Read API: `CertifiedPayroll::Rules.for(regime_key, on: date)`. No edit UI; changes by migration or a platform-admin rake task with audit log, like tax tables.
- **Files:** new `api/app/models/certified_payroll_rule_set.rb`, `api/app/services/certified_payroll/rules.rb`, migration, `api/lib/rls_tables.rb`.
- **Migration / RLS:** one table in `RLS_GLOBAL_TABLES`. Append-only guard (new version instead of update) in `db/migrate/support/certified_payroll_guards.rb`, registered in `database_integrity.rb`.
- **Acceptance:** lookup returns the version effective on a date; overlapping ranges for one regime are rejected; updating `params` of a used version is refused by the DB; every seeded value cites its source; `govguam_5gca_5801` seeds `requires_weekly_pay: false` and `excess_cash_offsets_fringe_allowed: false`; no rule set carries a minimum wage.
- **Depends on:** CP-0.1. **Blocked by:** nothing. **Defaults from:** SR-06, SR-07, SR-08.

#### CP-0.3 Projects, layered regimes and classifications
- **Scope:** `certified_payroll_projects`, `certified_payroll_project_regimes`, `certified_payroll_classifications` as in SPEC §4.1, including per-project line settings `weighted_ot_floor_mode`, `excess_cash_fringe_ot_treatment`, `ccpwr_offsets_fringe`, plus `submission_channel`, `requires_no_work_reports`, `next_payroll_sequence_number`, `contractor_role`. Admin API (create, edit, archive; no hard delete once used) and staff pages `certified-payroll/projects`, `.../projects/:projectId`, `certified-payroll/classifications`. Optional links: project → `timekeeping_sites`, classification → `timekeeping_work_categories`.
- **Files:** models, `api/app/controllers/api/v1/admin/certified_payroll/*`, `staff_role_policy.rb`, `web/src/pages/certified-payroll/*`, `web/src/services/certified-payroll.ts`, lazyPage routes in `web/src/App.tsx`.
- **Migration / RLS:** three tables in `RLS_PROTECTED_TABLES`, composite tenant FKs, unique `(company_id, code)`.
- **Acceptance:** with the switch off, every endpoint answers 403/"module is off" and the routes show the off state; a project can hold zero, one or several regimes; settings default to the conservative values in SR-02/SR-08; audit log entries on every change.
- **Depends on:** CP-0.1. **Blocked by:** nothing. (Q3 and Q6 only change which regimes JMC configures.)

#### CP-0.4 Wage determinations and trade rates
- **Scope:** `certified_payroll_wage_determinations` and `certified_payroll_wd_rates` (SPEC §4.1). Add a revision (new modification number with `effective_on`) without touching earlier ones. Upload the WD PDF to private storage (same private-bucket path as signed form uploads). Paste or CSV import of rates for one WD with a preview and per-row errors. Conformance fields stored; the SF-1444 workflow is CP-2.5.
- **Files:** models, controllers, `CertifiedPayroll::WdRateImport`, project detail page tabs.
- **Migration / RLS:** two tables, `RLS_PROTECTED_TABLES`. The "used WD can't change" trigger arrives with `payroll_item_certified_lines` in CP-1.3a. **Hand-off from CP-0.3 (done in CP-0.4):** a project regime layer could still be removed or have its dates changed, because nothing referenced it. The WD foreign key now makes a layer with a WD undeletable (`remove_regime!` answers 409 "set an end date instead"), and a layer refuses a change to `effective_on` or `ends_on` that would leave one of its WDs uncovered, in both the model (`CertifiedPayrollProjectRegime#keeps_wage_determinations_covered`) and a DB trigger (`keep_certified_payroll_regime_wd_coverage`). A WD covers the dates from its `effective_on` to its `ends_on`, or to the end of its layer when it has none; the layer must contain every WD. CP-1.3a extends the same trigger to layers named in a frozen line's `regime_floors` (stored as JSONB, so no foreign key protects it), and CP-1.8a adds layers to the retention lock.
- **As built:** a WD revision belongs to one layer (composite key `(project_regime_id, company_id, project_id)`), takes its source type from the layer's regime (`sam_dba`, `sam_sca_govguam`, `gdol_ch55`; the H-2B layer takes none), and two revisions of one layer can't overlap (exclusion constraint). Adding a revision leaves earlier revisions and their rates as they were, except that an earlier revision with no end date is closed the day before the new one takes effect, and an out-of-order revision ends the day before the next one; each is audit-logged. **CP-1.3a note:** the "used WD can't change" trigger must still allow that one close (`ends_on` NULL to a date) on a used revision, as the rule-set guard does. WD revisions are never deleted (the DB refuses); rates can be removed until CP-1.3a freezes the ones a line used. The PDF goes to private storage under `certified_payroll/company_<id>/wage_determinations/`, immutable per key, with its SHA-256 checked on download; a replaced PDF stays in storage (CP-1.8a's retention hold covers it). Rate import (`CertifiedPayroll::WdRateImport`) previews every row and applies all or none.
- **Acceptance:** J1 data set loads (`GU20260002` Mod 0 and Mod 1; layered `GU20260001` + `2015-5693` Rev. 27); revision effective dates cannot overlap inside one regime; import rejects unknown classifications with row numbers.
- **Depends on:** CP-0.3. **Blocked by:** nothing.

#### CP-0.5 Rate resolver (pure service) — Money
- **Scope:** `CertifiedPayroll::RateResolver.resolve(company:, employee:, project:, classification:, work_date:, employee_base_rate:, plan_credit: 0, overrides: {})` returning an immutable result per SPEC §5.1: each active regime's base, fringe and offset rule; applied basic; actual and applied plan credit; cash fringe; the binding regime(s); the rule-set and WD ids used; and a readable trace. Raises a typed error for a missing rate. No database writes, no payroll integration. Apprentice and H-2B inputs are accepted as nil and arrive in Phases 3–4.
- **Files:** `api/app/services/certified_payroll/rate_resolver.rb`, table-driven spec with fixture `api/spec/fixtures/certified_payroll/resolver_cases.yml`.
- **Migration / RLS:** none.
- **Acceptance:** every worked example in RESEARCH §1.9 and J1/J2 resolves to the documented cents; two DBRA regimes `$16+$0` and `$14+$3` resolve to `$16` basic + `$1` cash fringe (`$17`); DBRA `$16+$2` layered with SCA-style `$15+$4.50` and employee base `$18` resolves to `$18` basic + `$4.50` cash fringe (excess cash may not offset the SCA fringe); applied basic never falls below any regime's base; missing rate raises; same inputs give the same result.
- **Depends on:** CP-0.2, CP-0.4. **Blocked by:** nothing. **Defaults from:** SR-02, SR-07, SR-08.

### Phase 1 — Weekly certified payroll with WH-347 (dark until CP-5.3)

#### CP-1.1 Certified hours entry (manual grid and CSV)
- **Scope:** `certified_payroll_time_entries` (input only, SPEC §4.2): `company_id`, `pay_period_id`, `employee_id`, `work_date` (company workweek timezone), `started_at` (optional), `sequence_in_day` (integer, required, unique per pay period, employee and work date), `project_id` (nullable = non-covered), `classification_id`, `hours_worked` (OT is derived), `source_type`, `source_reference_ids`, `entered_by_id`. Weekly grid page (employee × day × project/classification, rows in day order) and CSV import with preview; CSV requires a sequence column when a day has more than one line. Validation: pay period meets each covered regime's weekly-pay rule; work date inside the pay period; classification has a rate on that date (warning here, blocker at approval).
- **Files:** model, controller, `CertifiedPayroll::HoursImport`, `web/src/pages/certified-payroll/CertifiedPayrollHours.tsx`.
- **Migration / RLS:** one table, `RLS_PROTECTED_TABLES`. Lock trigger checks the pay period's **current** status (`approved` or `committed`), so `unapprove!` reopens entries before commit.
- **Acceptance:** J2 week (20h Laborer, 16h Carpenter with a Wednesday split, 10h private) can be entered by grid and by CSV and produces identical rows with the same order; edits while approved are refused and allowed again after unapprove; a duplicate `(pay_period, employee, work_date, sequence_in_day)` is refused, while a void-and-replace correction can re-enter the same days.
- **As built:** the grid and the CSV import both hand their lines to `CertifiedPayroll::TimeEntries::Batch` and save through `TimeEntries.replace!`, which replaces the named employees' entries on one pay period, all or none, under `Setup.with_open_switch!` (the `with_open_locks` chain) plus the pay period `FOR SHARE`. The DB trigger `protect_certified_payroll_time_entries` locks every insert, update and delete unless the period's current status is `draft` or `calculated` and it isn't voided, and keeps the work date inside the period. A day with more than one line needs a sequence on each line, and start times are all or none per day and must follow the sequence, so the SPEC §4.2 order always equals sequence order. `workweek_started_on` comes from the workweek in effect on the work date (Sunday when none is set). A covered line on a period longer than 7 days is refused when any regime in force that day requires weekly pay; a missing or ambiguous rate (checked with the CP-0.5 resolver) is a warning only. A pay period with entries can't be deleted until they are removed. **CP-1.3a note:** entries carry `source_type`, so a calculation that needs to tell grid and CSV rows apart can; the rows are otherwise identical.
- **Depends on:** CP-0.4. **Blocked by:** nothing. Q12 and Q8 decide whether this or CP-1.2 is JMC's main path.

#### CP-1.2 Native timekeeping bridge
- **Scope:** Project approved native clock days into certified time entries: site → project and work category → classification mapping (from CP-0.3 links), one entry per shift from `TimekeepingWorkChoiceRecord`, with `started_at` from the shift and `sequence_in_day` in clock order. Add `timekeeping_work_lines` (SPEC §4.2) for **reviewer splits** in shift review. Meal-break and split-shift rules stay at shift level (`Timekeeping::PolicyEvaluator` untouched). Phone and kiosk mid-shift switching is CP-2.7.
- **Files:** `api/app/services/timekeeping/native_day_projection.rb` (new certified projection beside it), shift review page, migration.
- **Migration / RLS:** `timekeeping_work_lines` in `RLS_PROTECTED_TABLES`; exclusion constraint on `tsrange` inside the shift, mirroring `timekeeping_breaks`.
- **Acceptance:** a company without the switch sees no change in shift review or the hours worksheet (existing timekeeping specs pass unchanged); a split shift produces two ordered entries whose hours sum to the shift's payable hours.
- **Depends on:** CP-1.1. **Blocked by:** nothing; Q12 sets its priority.

#### CP-1.3a Calculation: straight time and cash fringe — Money
- **Prerequisite:** `docs/certified-payroll/CALCULATION_DESIGN.md` reviewed (section 7): data flow, lock order, rounding and penny allocation (SPEC §5.2 step 7), bonus treatment, and how frozen lines map to `PayrollItemEarning` rows.
- **Scope:** `payroll_item_certified_lines` (frozen output). `CertifiedPayroll::WeeklyCalculation` groups a paycheck's entries by workweek, resolves each line (CP-0.5), and computes ST basic and cash in lieu on all hours. `HourlyPayrollCalculator#calculate_gross_pay` delegates to it only when the switch is open, the item has certified entries, and `historical_calculation?` is false; otherwise today's path runs. The calculator only **builds** lines in memory (`calculator.certified_lines`), so the double `calculate_gross_pay` call is harmless; `PayrollItem#calculate!` saves them with `CertifiedPayroll::Lines.sync!` next to `LoanSchedules::Lines.sync!` (`payroll_item.rb:890`). Historical recalculation reads frozen lines and never re-resolves. Holiday and PTO hours keep flowing through today's buckets (decision 6). Add earning category `prevailing_wage_cash_fringe` to `PayrollItemEarning::CATEGORIES`, write it in `record_earnings_breakdown`, add its `PayComponentTaxRule` row (taxable for FIT, SS, Medicare; SR-11) and cover it in `PayComponentRuleSnapshotBuilder` and every report that switches on earning category (register, stub, summaries; list them in the PR). **Interim blocker:** while CP-1.3b is unmerged, approval is blocked when the employee's total hours worked in any workweek touched by a paycheck with certified entries (covered, private, and hours on other paychecks in that workweek) exceed the weekly OT threshold (the lowest covered rule-set threshold, never above the statutory 40), whether or not any of those hours are covered, and the same check runs inside correction services. **Single paycheck per covered week:** a covered employee-workweek may be paid on only one financially included paycheck; there is no cross-paycheck rounding in CP-1.3a (CALCULATION_DESIGN.md §5.2 G6, §6).
- **Files:** `api/app/services/hourly_payroll_calculator.rb`, `api/app/models/payroll_item.rb`, `api/app/models/payroll_item_earning.rb`, `api/app/services/certified_payroll/weekly_calculation.rb`, `api/app/services/certified_payroll/lines.rb`, `api/app/services/pay_component_rule_snapshot_builder.rb`, migration, tax-rule seed.
- **Migration / RLS:** `payroll_item_certified_lines` in `RLS_PROTECTED_TABLES`; append-only after commit. Adds the trigger function and triggers that refuse updates or deletes of a WD revision or rate referenced by any frozen line.
- **Acceptance:** golden cases (section 6) match to the cent; `golden_payroll_regression_spec.rb` and `api/spec/parity/*` pass unchanged; the cash fringe shows as its own stub line; recalculating an unchanged item writes identical lines once; a 35h covered + 10h private week and a 45h all-private week are both blocked by the interim rule; a covered week split across two paychecks is blocked; a historical recalculation does not touch frozen lines.
- **Depends on:** CP-0.5, CP-1.1. **Blocked by:** nothing. **Defaults from:** SR-11, SR-17.

#### CP-1.3b Calculation: CWHSSA/FLSA overtime — Money
- **Scope:** OT attribution per employee per workweek across all of the employee's lines (covered and private), in order of `(work_date, started_at nulls last, sequence_in_day, pay_period_id, id)`, skipping voided pay periods; hours past the weekly threshold (and past `daily_ot_threshold` when a rule set sets one) are OT. Overtime method per employee per workweek (SPEC §5.2): weighted average on basic cash only (29 CFR 778.115, 5.32) unless an advance agreement in `certified_payroll_ot_agreements` (employee, effective dates, document) covers the whole workweek, in which case rate in effect. Per-line settings from each line's project: `weighted_ot_floor_mode` (`per_classification_wd_floor` default, `weekly_weighted_only`) and `excess_cash_fringe_ot_treatment`. Non-discretionary bonuses and shift differentials join the regular rate for the workweeks they were earned in (29 CFR 778.208–778.211); discretionary bonuses stay out. Fringe never enters the 0.5× premium. Rounding and penny allocation per SPEC §5.2 step 7. Removes the CP-1.3a interim blocker.
- **Files:** `weekly_calculation.rb`, `api/app/services/certified_payroll/overtime_allocation.rb`. (Planned: a migration for agreements; deferred with the rate in effect to issue #1405.)
- **Migration / RLS:** none as built (planned `certified_payroll_ot_agreements` deferred to issue #1405).
- **Acceptance:** J2 OT figures match hand-computed goldens for each setting combination; the two-covered-projects case (section 6.3) is deterministic and matches; invariants in section 6.2 hold over generated weeks; non-certified hourly employees in the same pay period are untouched.
- **Depends on:** CP-1.3a. **Blocked by:** nothing. **Defaults from:** SR-02. (Q8 tells us whether JMC needs `rate_in_effect` soon.)
- **As built:** see [CALCULATION_DESIGN.md](CALCULATION_DESIGN.md) §11. Overtime is computed when one delegating paycheck holds all of the employee's hours in the workweek; FinalGate's G5 still blocks a week with overtime whose hours are split across payrolls or include ordinary (non-certified) hours, until O11, and any week with certified hours that a workweek change touches (29 CFR 778.301–778.302). Thresholds include the company workweek policy (R10). Regular-rate additions (bonus, custom earnings, taxable adjustments, service-charge wages) are treated as non-discretionary and taken as earned in the paycheck's one workweek; a multi-week paycheck with overtime and an addition blocks until the earning week can be recorded (issue #1404), as do a recurring payroll field on a certified overtime paycheck, an addition on another payroll in an overtime week, and any correction that changes a certified overtime paycheck's additions. **Weighted average only:** the rate in effect and `certified_payroll_ot_agreements` were taken out in review round 2 and are a later slice gated on Q8 (issue #1405). CP-1.3b has **no migration**; EXPECT_RLS stays 316, and the line digest is unchanged from main, so checks committed before it still correct normally. Certified overtime runs must not be reversed or reported from a build older than CP-1.3b. `PayrollItem#overtime_pay` returns the frozen lines' premium on a certified paycheck, so YTD adds and reverses the same amount; premium row hours are units, left out of worked-hour breakdowns. A multiplier other than 1.5 stops the calculation, naming the worker and saying to contact Cornerstone support. Independent money review round 1 and its fixes: CALCULATION_DESIGN.md §11.10; round 2: §11.11. Follow-ups: issue #1404 (earning week of additions, including a committed multi-week check that needs a missed addition), #1406 (premium rate display rounding), #1407 (non-numeric custom earning amounts).

#### CP-1.4 Certified approval guard and warnings — Money
- **Scope:** `CertifiedPayroll::ApprovalGuard` (built in CP-1.3a as `CertifiedPayroll::FinalGate`, the single money gate at approve, commit, void and correction; CALCULATION_DESIGN.md §5.4), called from `PayPeriodLifecycleService#approve!` next to `validate_loan_schedule_lines!` and re-checked in `commit!`. Not part of `PayrollReadinessPolicy`, and no override can bypass it. Hard blockers (SPEC §5.3): missing WD rate; pay period not meeting a covered regime's weekly-pay rule; paid below any regime's floors; salaried employee with covered hours (decision 5); interim OT rule from CP-1.3a. Reviewable warnings through `PayrollWageWarnings`: missing worker contact details, approaching submission deadline, pending conformance. Add `payroll.certified_payroll` to `PAYROLL_LIFECYCLE_LOCK_KEYS` (moved into CP-1.3a, which also creates the first `ApprovalGuard`; see [CALCULATION_DESIGN.md](CALCULATION_DESIGN.md) D5, D11).
- **Files:** `api/app/services/certified_payroll/approval_guard.rb`, `pay_period_lifecycle_service.rb`, `payroll_wage_warnings.rb`, `module_switch.rb`.
- **Acceptance:** each blocker stops approval with a plain message naming the worker and the fix; an org-admin readiness override does not lift it; switch turn-off racing a commit follows `module_switch_lock_order_concurrency_spec.rb` (no deadlock, no half-written lines).
- **Depends on:** CP-1.3a (CP-1.3b removes the interim rule). **Blocked by:** nothing. **Defaults from:** SR-16.
- **As built:** FinalGate already held most of the scope: weekly pay (F2), the salaried and contractor rule (G4), minimum wage (F6), overtime and split weeks (F3), and the lifecycle lock key (CP-1.3a/b). CP-1.4 adds a missing-rate message: when a worked classification has no usable WD rate (missing, ambiguous, SF-1444 denied, or no rule set in effect), approval names the worker, the date, the trade and the fix, instead of the generic recalculate message. "Paid below a regime's floor" gets no separate check. The resolver pays the higher of the employee's base and every floor, and F1 refuses any saved line that differs from a fresh resolution (a tampered line is covered by a spec). Three reviewable warnings in `PayrollWageWarnings`, only for paychecks with covered lines: `certified_contact_missing` (no phone or email, 29 CFR 5.5(a)(3)(i)); `certified_conformance_pending` (a line used a rate with SF-1444 `pending_dol`); and `certified_report_deadline` (payday + the rule set's `certified_report_due_days_after_payday`, shown from 3 days before the due date (`CERTIFIED_DEADLINE_WARNING_DAYS`) and after it passes, Guam date, one stable key per project and due date). They are advisory like the other wage warnings: staff can record an audited review, but approval doesn't wait for one. Requiring review would need `pay_period_lifecycle_service.rb`, which is frozen for the AIRE cutover.

#### CP-1.4b Copeland Act deduction guard — Money (moved from CP-2.1)
- **Scope:** Add `copeland_category` (`statutory`, `permitted_3_5`, `dol_approved_3_6`, `restricted`, `unclassified`), `written_authorization_required`, `dol_approval_reference`, `dol_approval_expires_on` to `deduction_types`. **Fail closed:** on any paycheck with covered hours, a deduction whose type is `unclassified` or `restricted` (without a current DOL approval) blocks approval through `ApprovalGuard`. Taxes and court-ordered garnishments and support are `statutory`. `permitted_3_5` types need, where 29 CFR 3.5 requires it, the worker's written authorization on file; loan and advance repayments (`DeductionType` sub-category `loan`, including scheduled loans under `payroll.loan_deduction_schedules`) must show no interest, fee or other profit to the employer (29 CFR 3.5(b)). Deductions for items mainly for the employer's benefit (tools, uniforms, required equipment, housing on the job) are `restricted` unless DOL-approved, and may never take pay below the required wages (29 CFR 3.5, 531.35). A one-time classification screen lists each company's existing deduction types. WH-347 "Other" deductions are itemized (CP-1.6 handles overflow).
- **Files:** `api/app/models/deduction_type.rb`, `approval_guard.rb`, deduction type admin screen, migration.
- **Migration / RLS:** columns on `deduction_types` (already RLS), default `unclassified`.
- **Acceptance:** J5 passes; an unclassified tool deduction on a covered paycheck blocks with the regulation named; a loan with interest blocks; a non-covered paycheck is unaffected; existing deduction behaviour off the module is unchanged.
- **Depends on:** CP-1.4. **Must merge before CP-1.7.** **Blocked by:** nothing (Q10 classifies JMC's deductions as data). **Defaults from:** SR-12.
- **As built:** Migration `20261221130000` (renumbered from `20261221120000`, which another migration took) adds the four `deduction_types` columns (CHECK constraints on the class, a reference required for `dol_approved_3_6`, and an end date only with a reference) and `employee_deductions.written_authorization_on_file_on`, the date a worker's written authorization went on file. Both tables were already RLS-protected, so EXPECT_RLS is unchanged. `CertifiedPayroll::CopelandCheck` runs in FinalGate after F6, and on the corrected paycheck at correction issue. It applies only when a paycheck has a frozen line with a regime floor, and it nets deductions per type across the paycheck and its active supplementals. Blocks:
  - an `unclassified` type;
  - a `restricted` type without a DOL approval current on the pay date, or approved restricted deductions above the covered cash pay over the required wage. The required cash per hour is the least that meets every layer at once (SPEC §5.1, 29 CFR 5.31, 4.177(a)(1)): `max(min_basic + no-offset fringe, every offset floor's base + fringe)`. Here `min_basic` is the highest floor base or minimum wage, each floor's fringe is net of plan credit (never below 0), and a no-offset fringe stacks on `min_basic`. The room is `(applied basic + cash fringe − required)` × regular hours (never overtime, 29 CFR 531.37), floored to the cent. It is 0 for a line with a floor that has no base, or a date with no minimum wage on file. (Review round 1: the per-floor minimum let 5801 no-offset fringe count as room.)
  - a `dol_approved_3_6` type whose approval is missing or expired;
  - a `permitted_3_5` type that needs written authorization, with none on file by the pay date;
  - a loan or advance with no tracked balance, an opening balance above the amount lent, or an adjustment that raised the balance and wasn't reversed (29 CFR 3.5(b)). The adjustment a payroll void or reversal writes to put back a payroll payment (same loan, same amount, source `payroll`) doesn't count;
  - any deduction amount with no deduction type: built-in retirement, a worksheet loan amount, a lump loan payment, payroll adjustments, custom deductions, or the legacy insurance amount.

  Voiding a supplemental run re-runs F5, F6 and this check on the parent's corrected paycheck (`PayPeriodCorrectionService.void!`).

  A loan type can't be `statutory`. The classification screen (`/certified-payroll/deductions`, dark with the module) lists employee deduction types (not employer contributions) with a suggested class that staff confirm, and records each worker's authorization date (never in the future). Writes go through `Setup.with_open_switch!` and are audit-logged. **Follow-ups:** built-in retirement elections need a Copeland home before JMC uses them on covered pay. A payroll-field deduction whose type needs written authorization has no employee deduction row to hold the date, so it blocks with a message saying so; it needs a place to record the date. A loan "addition" is treated as more money lent, so a fee booked as an addition isn't caught. The `h2b_board_lodging` flag and the remittance ban stay in CP-4.4.

#### CP-1.5 Weekly reports: numbering, revisions, No Work, Final, snapshot — Money
- **Scope:** `certified_payroll_reports` (SPEC §4.4) built from frozen lines after commit: one report per project per workweek; `payroll_sequence_number` from `next_payroll_sequence_number`; `revision_number` (starts at 0); No Work reports for idle weeks when the project asks for them; Final flag; `calculation_snapshot` with per-row figures and All Work gross/deductions/net from the committed paycheck(s), plus tie-out hashes. Rows are one per worker per classification per applied basic rate, so a mid-week WD modification that changes the rate gives two rows (one that keeps the rate, like `GU20260002` Mod 0 → Mod 1 for Carpenter, keeps one row); the header WD field lists every WD and modification used that week. Journeyworker versus registered apprentice status (and apprentice level) stays in the row grouping key even when basic rates coincide. A paycheck spanning two workweeks maps each week separately.
- **Files:** model, `CertifiedPayroll::ReportBuilder`, reports page list.
- **Migration / RLS:** one table, `RLS_PROTECTED_TABLES`; unique `(project_id, payroll_sequence_number, revision_number)` and a partial unique index on `(project_id, payroll_sequence_number) WHERE status <> 'superseded'`.
- **Acceptance:** J2 report has two rows for the split worker; All Work figures equal the paycheck to the cent; No Work and Final reports number correctly (J3); a mid-week WD modification that changes the rate (synthetic fixture `synthetic_wd_rate_change_mid_week`) produces two rows, and the real `GU20260002` Mod 0 → Mod 1 week (same 18.03 rate) produces one row with both mods in the header; snapshot is identical when rebuilt from the same committed data.
- **Depends on:** CP-1.3b, CP-1.4. **Blocked by:** nothing (Q16 only sets JMC's starting sequence numbers). **Defaults from:** SR-15.
- **As built:**
  - **Migration and table.** Migration `20261224160000` adds `certified_payroll_reports`, which is RLS-protected (EXPECT_RLS goes from 332 to 333).
    - It has the two specified indexes, plus partial unique indexes so there is one live report per project and week, and one live Final report per project.
    - CHECKs: a week is 7 days; a No Work report has no pay period and no source periods, and any other report's pay period is one of its sources; the SHA-256 is hex.
    - Composite tenant foreign keys point to project, pay period and the superseded report.
  - **Database trigger** (`protect_certified_payroll_reports`, in `db/migrate/support/certified_payroll_report_guards.rb`):
    - refuses DELETE and TRUNCATE (records are kept, 29 CFR 5.5(a)(3)(i));
    - a report is inserted as a draft only, and a revision above 0 must supersede revision − 1 of the same number and week;
    - identity columns never change, and content changes only while the report stays a draft;
    - status moves only draft ⇄ ready_for_signature → signed → submitted, and signed or submitted → superseded.
    - A CHECK keeps `ready_at` and `ready_by_user_id` both empty on a draft and both set on every later status (reopen clears them).
    - The migration's `down` refuses while any report exists.
  - **Numbering.** `CertifiedPayroll::Reports.build!` takes the project lock and the next number, then increments `next_payroll_sequence_number`. Numbers follow week order where they can (29 CFR 5.5(a)(3)(ii)(A)) and never deadlock. Weeks buildable at the same time go in order: a later week is refused only while an earlier week can be built right now, or while an earlier week the project could report ends within 6 days (both temporary). A week that becomes reportable only after a later week's report exists (late certified work, a setup change, a correction) is never refused: it takes the next number and is marked late (`late_after_report_id`, the later report with the highest number), and its snapshot `notes` (the WH-347 notes area), the report JSON (`late_note`) and the page say "Late report for the week of X, submitted after report #N". A revision keeps the flag, and a late report is never the Final report (`build!` refuses it with the same wording as the Final box, and the `certified_reports_late_final_check` CHECK backs it). The page gates the Final box on the server's `later_report_label` (by week order, not number). The trigger accepts a new late report only when it names a live report of the same project with a lower number, and a revision only with its predecessor's flag; the column is fixed from insert. No week after a live Final report is built (an earlier week still can, late). A draft is never renumbered or discarded for a late week (reports are never deleted, and the number is fixed from insert), so the late flag is the whole answer. Wording and practice: SR-18, defaulted as above. Setup refuses to set the next number at or below one already used. A week that starts after today (Guam date) is refused before any lock unless it has certified work (a payroll processed ahead), so a far-future date can't scan the calendar under the project lock. The wait on an earlier unended week checks known weeks directly and scans only the days a project week could start on (from today − 6 and the project's first day − 6, to its completion), stopping at the first match, so a week with work years ahead costs no more than one near today.
  - **No Work reports.** A new No Work report is built (and numbered for good) only when the project has `requires_no_work_reports` and the week is within the project's dates (`Reports::NoWorkWindow`, the one rule both the weeks list and `build!` use): the week holds at least one date from `starts_on` or the first reported or worked date, whichever is earlier, through the completion date, and comes before the Final week. A contract that completes mid-week keeps that last partial week; a transition week holding only dates after completion gets no report. The week must have ended (Guam date: 2026-06-20 15:00 UTC is already June 21 in Guam), and no open payroll may overlap it; mark-ready and revise check the same. An already-numbered draft whose payroll was voided can still rebuild into No Work, keeping its number.
  - **Workweek changes.** Report weeks are payroll workweeks: each date belongs to the week that starts on the start day in effect that date (`Reports::WeekCalendar`, the rule `TimeEntries.workweek_for` and the frozen lines' `workweek_started_on` use). A change of start day leaves transition weeks holding fewer than 7 dates (Sunday weeks through June 13 and Monday weeks from June 14: a week keyed June 8 holding only June 14; Monday weeks through June 9 and Sunday weeks from June 10: week June 8 holding June 8-9 and week June 7 holding June 10-13). Every check reads one value, `Reports::CalendarWeek` (key, dates held, first, last, sort key), never `start..start + 6`: whether the week has ended (its last date is before today, Guam date), whether it is in the No Work window, which open payrolls hold it and which wage determinations its No Work header lists (both against the dates it holds, so a week split by two changes skips the gap), and where it falls in order. The No Work window scans every date its own test accepts (up to Final's first date + 5 when there is a Final report, since no week before Final holds a later date) and applies the Final cutoff only in that test, so an interleaved week before the Final report is never missed. Weeks are ordered by `[first date held, key]` everywhere (weeks list, numbering, the earlier and later checks, Final, setup changes); this differs from key order only across a change to an earlier start day. Two changes a few days apart can interleave weeks (week June 8 holding June 8-9 and 12-14, week June 7 holding June 10-11), so a week can end after one that comes later: the later week shows "waiting_on_earlier" and `build!` refuses it until the earlier week has ended (at most 6 days) and is reported. Only weeks the project could report hold it back: weeks with work or a report, and weeks holding a project date. (Chosen over refusing such calendars in Setup: it costs a few days' wait and needs no new setup rule.) The stored report keeps the WH-347 7-day frame (`week_ending_on` = key + 6, the row's CHECK); the weeks list sends `partial` and `held_ranges`, and the page shows the dates a transition week holds, split ones included. Certified hours in any week within 6 days of a change stay blocked (CALCULATION_DESIGN.md §11.6), so a transition week only gets a No Work report. `reports_walk_forward_spec.rb` walks the Guam date one day at a time across a backward change, a forward change on the old start day, a forward change mid-week and a double change, building whatever is offered each day; it also walks project start and completion inside transition weeks (the inner week of a double change too), the Final box set and cleared mid-walk, setup changes mid-walk (No Work turned on, an earlier start whose weeks report late, the completion extended), and Gemini's three deadlocks on 151c88b (a double change with the completion cleared, a standard calendar with an earlier start revealed, late certified work after a later report). Its invariant: no refusal ever, every required week has exactly one live report, numbers run 1..N, and a report is marked late exactly when it is out of week order.
  - **Corrections.** A week whose paycheck has an active supplemental correction shows as `blocked_correction` with the reason and no Build action; later weeks aren't held back (a week that can't be built never holds the project), so once CP-1.8b can report the corrected week, it is built as a late report.
  - **Setup changes.** A change to No Work reporting, the start date, the contractor role or a completion date that makes a week before the latest live report reportable is allowed: those weeks are built as late reports, and the audit entry lists them (`late_report_weeks`). Refusing would leave a real earlier start or a missed No Work week unreportable for good; skipping them would drop weekly payrolls 29 CFR 5.5(a)(3)(ii)(A) requires. The weeks are compared as of the later of today and the latest report's first date + 7, when every week before it has ended, so a revealed week that hasn't ended yet still counts. That comparison date is capped at Guam today + 14 (`Reports.weeks_made_late`), so a report built ahead for a far-future week doesn't list every week up to it. The cap only limits the audit list: numbering doesn't use it, and weeks past it become late reports when they end, like any other.
  - **Acting on what was reviewed.** Every report carries `version`, a digest of its status, Final box, `snapshot_sha256`, `built_at`, `ready_at` and `updated_at` (microseconds), so any write that changes what was reviewed changes it. Ready, reopen, the Final box and revise must send it, and the server compares it under the project lock: a mismatch answers 409 "This report changed since you opened it. Review it again.", and the page reloads the report.
  - **Weeks list.** Uncommitted runs' entries mark a week as worked; committed runs count only through frozen, reportable lines, so a paycheck reversed on its own drops its week instead of leaving a phantom idle week. An empty week is listed as needing No Work only when the project files them.
  - **Snapshot** (`CertifiedPayroll::ReportBuilder`):
    - It reads committed, included, financially reportable paychecks only. An uncommitted run with work that week blocks the build with "Commit … first".
    - Each row is one worker × classification × applied basic rate × apprentice status and level × override, split again by overtime premium rate.
    - All Work is the whole paycheck, not pro-rated, so a paycheck that spans two workweeks appears in full on both weeks' reports. The page shows the paycheck's period and says it also appears on the other week(s).
    - Rows split by overtime premium compare premiums as numbers; an unitemized deduction remainder shows as one "Other deductions" line.
    - Worker ID is `XXX-XX-####` from the last four of the SSN. For a worker with no SSN it was "Employee <id>", which CP-1.6 replaced with a company-scoped worker ID (snapshot schema version 2).
    - The snapshot carries tie-out hashes over the lines and money, and holds no clock time, so a rebuild from the same data is byte-identical (same `snapshot_sha256`).
  - **Report lifecycle.**
    - A draft can be rebuilt; a rebuild is a no-op when the digest is unchanged.
    - Mark ready is refused when a rebuild would differ (stale); reopen returns a ready report to draft.
    - Final can be set on a draft only, and only when no later live report exists.
    - Revising is allowed from signed or submitted only: the old report becomes superseded, and revision + 1 is a new draft with a reason.
  - **Pages and access.** Pages: `/companies/:id/certified-payroll/reports` (payroll_operations; linked from Projects). The API is `admin/certified_payroll/reports` with index, show, create, update (final), rebuild, ready, reopen and revise. Every write runs inside the module switch and is audit-logged.
  - **Golden fixtures** keep their expectations in `expected_report.yml`, not `expected_snapshot.json`:
    - `j2_split_trades_private_ot` gives two rows for the split worker;
    - `j1_wd_revision_mid_period` gives one row with both mods in the header;
    - `synthetic_wd_rate_change_mid_week` gives two rows;
    - the new `j3_no_work_and_final` gives #1 work, #2 No Work, #3 Final.
    - Each checks that All Work equals the paycheck to the cent and that a rebuild is identical.
  - **Follow-ups:**
    - Weeks touched by a supplemental correction refuse to build until CP-1.8b, which builds them as late reports (done in CP-1.8b).
    - Late-week numbering and wording: confirm with Dafne and the agency (SPECIALIST_REVIEW_LIST.md SR-18). Shipped with the default above.
    - The trigger allows ready → signed today, and CP-1.7 must require a signature row for it.
    - Columns for the WH-347 PDF, Statement of Compliance boxes and format version are left for CP-1.6/CP-1.7, and `retention_locked_until` for CP-1.8a.
    - No frozen file was touched.

#### CP-1.6 WH-347 PDF (Jan 2025 edition)
- **Scope:** Download the official DOL WH-347 (OMB 1235-0008, rev. Jan 2025, exp. 01/31/2028) into `api/lib/assets/` (a federal form, public domain) and verify headers against it (SR-15, done in this slice by inspection). Register format `wh347_2025_01` with a field map. Render with `OfficialPdfOverlay`: page 1 rows (last 4 of SSN or worker ID only), continuation pages, page 2 Statement of Compliance with boxes and the fringe credit table, an unsigned "DRAFT" watermark until signed (reuse `pdf_preview_watermark.rb`). When a worker has more itemized "Other" deductions than the form has columns, the form shows the total in "Other" and the itemization prints on a continuation page referenced from the row.
- **Files:** `api/app/services/certified_payroll/wh347_pdf.rb`, `api/lib/assets/dol_wh347_2025_01.pdf`, format registry.
- **Acceptance:** golden field-value files for J2 and J3 match; no full SSN, address, phone or email appears in extracted PDF text (test asserts it); a 30-worker week paginates; a worker with five "Other" deductions renders the overflow page.
- **Depends on:** CP-1.5. **Blocked by:** nothing (B3 is a courtesy check).
- **As built:**
  - **Template.** `api/lib/assets/dol_wh347_2025_01.pdf`, downloaded on 2026-12-25 from `https://www.dol.gov/sites/dolgov/files/WHD/legacy/files/wh347.pdf` (the PDF the DOL forms page links), SHA-256 `fa28f033a8250dc3c209fe9c8e7f5cfcde70f8f0cb11a6ab2486eaebdd5db557`. It prints "Rev. January 2025, OMB No.: 1235-0008, Expires: 01/31/2028" and has 2 landscape pages with no fillable fields. A changed file is refused, never drawn on.
  - **SR-15, by inspection.** Column 6B prints "TOTAL FRINGE BENEFIT CREDIT", 6C "PAYMENT IN LIEU OF FRINGE BENEFITS". Statement of Compliance box 5 starts "Fringe benefits have been paid in cash and/or to bona fide fringe benefit plans, funds, or programs." Page 1 holds 8 worker rows, each split ST/OT, and one "Other" deductions column.
  - **Format registry.** `CertifiedPayroll::ReportFormats` registers `wh347_2025_01` with its source, digest and field map. The map's rectangles come from the template's own ruled borders and checkbox glyphs.
  - **Renderer.** `CertifiedPayroll::Wh347Pdf` (on `OfficialPdfOverlay`) reads only the frozen `calculation_snapshot` and the report row (number, revision, status, Final). It reads no employee, company or project record, so editing a name or address later never changes a report already built; the report shows as stale until it is rebuilt. It recalculates no pay. The pages are:
    - Page 1 sheets of 8 rows, each with the full header.
    - Page 2: boxes 1, 2, 3 and 6 always; 4 when an apprentice is on the payroll; 5 when any row has cash in lieu or a fringe credit. The certifying official confirms them in CP-1.7.
    - Continuation pages only when needed.
  - **Columns 7B, 8 and 9** print once per worker, on their first row.
  - **"Other" deductions.** One item prints with its label when the label is legible in the cell (4pt or larger). More items, or a longer label, print the total and "Note N, p. X"; that note itemizes them on a continuation page.
  - **Remarks.** The snapshot's notes (the late report note), the revision reason, "No work performed…" and "Final certified payroll…" go in Additional Remarks. Remarks too long for the box move to a continuation page.
  - **Watermark.** Every page carries "Page x of y" and a diagonal watermark:
    - SUPERSEDED on a replaced revision (`_SUPERSEDED.pdf`), checked first so it holds once CP-1.7 signs reports;
    - otherwise DRAFT until the report is signed (`_DRAFT.pdf`). Signing is CP-1.7, so every live report downloads as a draft today.
  - **Worker ID** (review round 1). A worker with no SSN on file is identified by `CertifiedPayroll::WorkerId`, never the global `employees.id`. The ID is "W-" plus 8 Crockford base32 characters, from an HMAC of (company, employee) with a key derived from `secret_key_base` under a dedicated salt, like `TaxIdDigest`.
    - **Stability:** the same company and employee give the same ID for as long as `secret_key_base` is unchanged, which holds across restarts and deploys. A report keeps the ID it was built with in its frozen snapshot, so rotating the secret changes only reports built afterwards.
    - **Scope:** different companies get unrelated IDs, and the primary key can't be read back from one.
    - **Box 1E:** an ID too wide for one line (wide letters such as W and M) wraps inside the box instead of refusing the download.
    - **Snapshot:** `ReportBuilder::SCHEMA_VERSION` went from 1 to 2. CP-1.5 is dark and off for every real company, so no live snapshot holds the old form. A demo draft built before this shows as stale and rebuilds.
  - **Frozen display fields** (CodeRabbit review, same snapshot v2). The snapshot also freezes everything the form prints to identify the report: `company_address`, and each worker's `last_name`, `first_name` and `middle_initial` (the initial only), next to the company name and project details already there.
  - **Outdated snapshots.** A snapshot older than v2, or one missing those fields (it could hold "Employee <id>"), is refused before drawing (`SnapshotOutdated`, 422 `snapshot_outdated`, "Rebuild this report to download the WH-347 (reopen it first, or build a new revision if it was signed or submitted)"). Nothing is recalculated during a download. The report JSON carries `pdf_unavailable_reason`; the page disables the button and shows the reason.
  - **Any accepted snapshot downloads** (review rounds 1 and 2). A text value too long for its box, at the box's smallest legible size, prints whole in a numbered note on a continuation page, and the box shows "Note X, p. N". This covers every header box on page 1 and page 2 (H notes), worker last and first name, the J/RA status and the fringe table name (W notes), the labor classification (C notes, the cell keeps the code when it fits), and Other deductions (numbered notes). One note serves every box that holds the same value. Specs cover every drawn free-text field at its model's maximum length (unlimited strings at 255).
    - Every string drawn is checked as printable first, so an unprintable character refuses the download and names the field.
    - Continuation pages are laid out by measured height, title included, and drawn at fixed positions. A block taller than a page splits across pages; later pieces start "(continued)". Each split comes from one Prawn dry run (the text it leaves over), checked against the measured height, with galloping plus binary search as the fallback. A 2,700-word remark takes 31 text measurements; the spec counts them (budget 150) rather than timing them, so a slow CI runner can't flake it. The CP-1.5 far-future specs likewise count calendar-date scans (`week_scans`, budget 5,000; a day-by-day walk to 9999 would make millions), each with a 15-second wall-clock backstop.
    - Each note references its own page. The page-2 remarks fit check includes the fringe table pointer.
    - Day hours (column 4) stay on one line: thin padding, down to 3.5pt, then slightly tighter letter spacing.
    - Money figures stay on one line up to $99,999.99 in the narrowest money column (8, total deductions); a larger figure wraps inside its cell instead of refusing. The only refusal left for layout is an overlay whose page count differs from the layout (422).
  - **Data parity:** `wh347_pdf.rb` is a covered surface in the serializer coverage guard. `Parity::Extractors::Wh347PdfExtractor` reads the printed rows by cell position. `spec/parity/wh347_pdf_parity_spec.rb` ties every row figure to the frozen snapshot, and columns 7B, 8 and 9 to the committed paycheck (PayrollItem), for J2 and for two covered projects sharing one paycheck.
  - **Download.** `GET admin/certified_payroll/reports/:id/pdf` has the same access as viewing a report and stays dark with the module. It sends `Cache-Control: private, no-store`. Each download writes an audit entry, `certified_payroll_report#download_pdf`, holding only the format, status, page count and SHA-256 digests (no worker data). The reports page has a "Download WH-347 (PDF)" button for anyone who can open the report.
  - **No migration.** The report doesn't store its format yet; `pdf_format` in the JSON is the current format, and CP-1.7 records it at signing.
  - **Goldens.** `expected_wh347_fields.yml` for J2 and J3.
  - **Follow-ups:**
    - Page 2's plan name, type and number cells, and the apprenticeship program rows, stay blank until fringe plans and apprenticeship programs exist (plan credits are zero today). The table's hourly credit is the weekly 6B total divided by hours, for display.
    - Review later: box 5 is marked when a row has cash in lieu or a plan credit. When excess basic cash fully offsets the WD fringe (DBRA), neither shows, so the draft leaves box 5 unmarked although the WD carries a fringe. That default stands for the draft; CP-1.7 must have the certifying official confirm box 5 before signing.
    - A wage determination modification already labelled (such as "Rev 27") prints as it is; a bare number prints "Mod N".

#### CP-1.7 Statement of Compliance e-signature
- **Scope:** Certifying-official designation per company (user, title, phone, email; MFA enrolled). `certified_payroll_signatures` on the `EmployeeW4Signature` pattern (ceremony version, payload/PDF/session SHA-256, `auth_level: second_factor`, typed name and title, IP, user agent). Signing requires a verified second factor within `MfaPolicy::STEP_UP_MAX_AGE_MINUTES` **with no first-factor fallback**, the same rule as `ModuleSwitch::SECOND_FACTOR_KEYS`, whatever `REQUIRE_MFA` says. Signing freezes the snapshot, stamps the verification footer, stores the signed PDF privately. Wet-signature path: download a DRAFT PDF, upload the signed scan, mark as wet-signed.
- **Files:** model, ceremony service, controller, reports page actions.
- **Migration / RLS:** `certified_payroll_signatures`, `certified_payroll_certifying_officials` in `RLS_PROTECTED_TABLES`; immutability trigger on signatures.
- **Acceptance:** J3 passes; a non-designated user, a stale second factor, or a session with only a first factor while `REQUIRE_MFA` is off gets 403; signed PDF digest matches the stored digest; the signed report cannot be edited; signing is refused while CP-1.4b is not merged (feature check in the ceremony).
- **Depends on:** CP-1.6, CP-1.4b. **Blocked by:** nothing (Q5 and B2 set who JMC designates and whether wet ink is the default). **Defaults from:** SR-01, SR-12.
- **As built:**
  - **Migration `20261225090000`** adds `certified_payroll_certifying_officials` and `certified_payroll_signatures`, both in `RLS_PROTECTED_TABLES` (EXPECT_RLS 333 → 335), with composite tenant foreign keys (a signature names its report and official by `(id, company_id)`, and the official's user must be the signer). `down` refuses while any signature exists.
  - **Triggers** (`db/migrate/support/certified_payroll_signature_guards.rb`, verified by `DatabaseIntegrity`):
    - Officials are never deleted or truncated. A designation is inserted active; its user, company and details don't change; it can be revoked once.
    - A signature row can't be updated, deleted or truncated. An insert locks the report and needs it in `ready_for_signature` with the same snapshot digest, signed by an active official of the same company.
    - The report trigger (`CertifiedPayrollReportGuards.schema_sql(require_signature: true)`) now lets ready → signed through only with exactly one signature row on the current snapshot, and refuses reopening a signed report.
    - The model refuses changes to a signed, submitted or superseded report's frozen columns as well ("Build a revision instead").
  - **Certifying officials** (`CertifiedPayroll::CertifyingOfficials`, projects page card): someone with client setup access (`manage_client_configuration`, like the other certified payroll setup screens) names a company user who can run payroll for the company. Payroll operations staff can see the list but can't change it. That user must have two-step sign-in enrolled (their own session claims when they name themselves, otherwise checked with Clerk; if Clerk can't be reached the request is refused). Title, phone and email are stored on the designation and print on the form. One active designation per person; revoking keeps the record. Writes are audit-logged (user id, title and revoked only), go through `Setup.with_open_switch!`, and stay dark behind the module switch.
  - **Signing** (`CertifiedPayroll::SigningCeremony`, `POST /reports/:id/sign`):
    - Only the company's active certifying official can sign, only from `ready_for_signature`, and only with a second factor verified within `MfaPolicy::STEP_UP_MAX_AGE_MINUTES` (the model and a DB CHECK hold the same window). The official is checked first, so anyone else is refused before a second-factor prompt or a file read. Under the lock the designation must be the same one the document was drawn with, and a No Work report is refused while a payroll overlapping its week is open. There is no first-factor fallback, whatever `REQUIRE_MFA` says. A stale factor gets Clerk's reverification 403, so the page prompts and retries. Impersonated and view-as sessions are refused.
    - The official sees the statement text (version `cp-soc-2026-12`, its SHA-256 checked on submit). They confirm Box 5 (yes or no), type their name and title (both must match their account name and designation; up to 120 characters each, the designation's title limit, which the WH-347 fits), and attest.
    - Box 5 (fringe benefits paid in cash and/or to bona fide plans) can't be cleared when the payroll pays cash in lieu or a plan credit. It can be marked when the draft left it off, which covers the excess-cash DBRA case from CP-1.6.
    - The ceremony refuses with `copeland_guard_missing` (409) unless the CP-1.4b Copeland check and its columns are present.
  - **Signed PDF:** the WH-347 is re-rendered with the official's name, title, phone (written into the form's digit boxes), email, the date, `/s/ Name (signed electronically, signature #id)` and a verification footer ("Signed electronically by … · Signature #id · SHA-256 … · Auth: MFA (second factor)"), without the DRAFT mark.
    - It is stored privately and immutably under `certified_payroll/company_<id>/signed_reports/YYYY/MM/<uuid>.pdf`.
    - The signature row keeps the signed payload and the SHA-256 of the payload, snapshot, session, PDF and form template, the form and renderer versions, IP, user agent, signed time and the six statement boxes.
    - Report downloads of a signed report return the stored bytes as they are, after checking size and SHA-256 against the row (a mismatch answers 503). After a revision supersedes it, `pdf` draws the report marked SUPERSEDED and `GET /reports/:id/signed_pdf` still returns the signed original ("Download signed original" on the page). All PDF responses send `Cache-Control: private, no-store`.
    - Audit entries hold ids and digests only.
  - **Ink signature:** `GET /reports/:id/wet_signature_pdf` gives a DRAFT marked "requires wet signature". `POST /reports/:id/wet_signature` takes the signed scan (PDF, PNG or JPEG by extension, file signature and detected type; up to 10 MB). It runs the same official, second-factor, Box 5 and typed-name checks, and records `signing_method: wet` with `auth_level: second_factor`. The scan is stored and downloaded byte for byte.
  - **Page:** the reports page shows a signing section on a ready report: Sign electronically, Download draft to sign in ink, and Upload ink-signed scan. Anyone who isn't the official is told who can sign. A signed report shows who signed, when, the Box 5 answer and a short fingerprint, and offers Download signed WH-347. Evidence: `docs/evidence/cp-1-7-signature/` (390px and 1280px, made-up data).
  - **Rollback:** once any signature exists, roll forward. The migration's `down` refuses, so the schema stays, and its message gives these steps. If application code must go back past CP-1.7, first close the `payroll.certified_payroll` module switch for every company that has a signature. An older build doesn't know about signatures: with the switch on, it would answer a signed report's download with a fresh DRAFT instead of the stored signed file. With the switch off, every certified payroll endpoint answers `module_off`. Turn the switch back on only after a signature-aware build is deployed again. This build never substitutes a draft: if a signed report's stored file can't be read or fails its SHA-256 check, `pdf` and `signed_pdf` answer 503.
  - **Follow-ups:**
    - CP-1.8a must put the `signed_reports/` prefix under the retention hold.
    - Submission (signed → submitted) is CP-2.
    - Upload cleanup on a failed signing goes through `PortalUploadCleanup` when the immediate delete fails; the cleanup job keeps any key a signature row names. The signing runs in its own savepoint, so that cleanup works inside a caller's transaction.

#### CP-1.8a Retention lock
- **Scope:** Retention date per SPEC §6.4, enforced by DB triggers on reports, signatures, frozen lines, time entries, WDs and their PDFs, project contract and modification documents, OT agreements, and (when Phase 3 lands) apprentice enrollments and ratio evidence. Employee delete paths (and any future anonymization) refuse to remove basic-record fields (name, full SSN, address, phone, email, classification history) for an employee who appears on a retained report. Object storage: a `CertifiedPayroll::RetentionHold.held?(storage_key)` check that every cleanup job deleting stored files must call (today `portal_upload_cleanup_job.rb` and `release_note_screenshot_cleanup_job.rb`; a lint spec fails if a new cleanup job deletes objects without it), and retained files written under a dedicated key prefix so a bucket lock rule can be added in production config.
- **Files:** `db/migrate/support/certified_payroll_guards.rb`, `database_integrity.rb`, retention hold service, cleanup jobs, lint spec.
- **Acceptance:** delete attempts before the lock date fail at the DB; deleting an employee on a retained report fails; a cleanup job cannot delete a held object.
- **Depends on:** CP-1.7.
- **As built (PR A, tables certified payroll owns):**
  - **Migration `20261225130000`** adds `retention_locked_until` to `certified_payroll_projects` and `certified_payroll_reports` and backfills both. No new table, so `RLS_PROTECTED_TABLES` is unchanged (336 on main after CP-2.2). `down` refuses while any report, signature or wage determination exists, or any hours on a committed payroll ("roll forward").
  - **Retention date** (`db/migrate/support/certified_payroll_retention_guards.rb`): the later of the pay date + 6 years and the prime contract completion date + 3 years. While the project has no completion date the date is blank, which means the record is held with no end date. A date that falls on Feb 29 lands on Mar 1 in a year without one.
    - A report's pay date is the latest pay date of its pay periods. A No Work report has none, so its week ending date stands in. If any of its pay periods can't be read, the report gets no date (held).
    - A project's date uses the latest pay date of its reports and of its hours on committed payrolls, so the project, its WDs and their PDFs are held from the first committed payroll, before any report exists. A project with neither is held for completion + 3 years. If any report has no pay date, the project has no date.
    - Triggers keep both dates. Building or rebuilding a report refreshes its project. Changing a project's completion date recomputes every report of the project. Correcting a pay period's pay date, or committing or reopening it, recomputes the reports built from it and the projects with hours on it (a trigger on `pay_periods`; nothing on `payroll_items`). A period that is committed neither before nor after costs nothing. The trigger locks the projects first, in id order, then the reports, the same order as every other path, and finds the reports through a GIN index on their source pay periods. Any date the application writes is replaced by the computed one.
  - **The lock** (`enforce_certified_payroll_retention`, two triggers per table, checked by `DatabaseIntegrity`). Before the date, the database refuses to delete:
    - a report (its own date);
    - a signature (the latest date of its report's chain: every revision of the report number, and any late report filed after one of them, so a superseded report's signature stays while its revision is kept);
    - a project or a wage determination row, which holds the WD PDF's key (the project's date). A WD named by frozen payroll lines can't be deleted while they exist (`certified_payroll_wage_determinations_frozen` only blocks updates, so this rule covers deletes);
    - certified hours once their payroll is committed. A covered entry uses its pay date and its project's completion date; a private entry is held for its pay date + 6 years. Hours on an open payroll can still be fixed.
    - The database's UTC date (`now() AT TIME ZONE 'UTC'`) is compared, whatever TimeZone a session sets, so "today" counts as before.
    - TRUNCATE is always refused. Records leave one at a time, after their date.
    - A row whose report, project or pay period can't be read is held. A table the function has no rule for is refused too, so a later slice can't attach the trigger and forget the rule.
  - **After the date** (SPEC §6 item 4): the lock lets the delete through. Earlier slices refused every delete of reports, signatures, projects and WDs and left the dated lock to this slice; their guards now hand a DELETE to the lock, while updates and truncation stay as before. The other rules still apply: the CP-1.1 hours lock keeps hours on a committed payroll, foreign keys keep a report while its signature exists, and a WD a frozen line names stays until the line goes.
  - **Tables that don't exist yet:** OT agreements, project contract and modification documents, apprentice enrollments and ratio evidence (Phase 3) are listed in `CertifiedPayrollRetentionGuards::FUTURE_RETAINED_TABLES`. Each slice that builds one adds a branch to the function and its table to `RETAINED_TABLES`, so `DatabaseIntegrity` installs and checks its triggers. Certifying officials and classifications keep their never-delete rule.
  - **Stored files:** `CertifiedPayroll::RetentionHold.held?(key)` says whether a stored file is a record still held:
    - a signed WH-347 or ink-signed scan, held by its report chain's date;
    - a wage determination PDF, current or replaced (found through its `attach_document` audit entry, as attached or as the replaced document), held by its project's date.
    - A key that isn't in the one shape the app writes (`StagingStoragePolicy.canonical_key?`: no empty, `.` or `..` segment, so no leading, doubled or trailing slash, and no backslash, `%`, `?`, `#` or control character) is held without a query, since a backend or `File.expand_path` may resolve it to a retained file. `R2StorageService` also refuses such a key for local files. Only prefixes (the staging write check, a prefix delete) may end in one slash.
    - A key that mentions `certified_payroll/` and has an uppercase letter anywhere is held without a query: the app writes these keys in lowercase, and a case-insensitive filesystem resolves any casing to the same file.
    - Otherwise it asks the database function `certified_payroll_storage_key_held`, which can see every company's rows and returns only yes or no; `db/rls_runtime_role.sql` grants it to `payroll_app`. A canonical key that doesn't mention `certified_payroll/` in any case costs no query and is never held. A key that does but doesn't name its company in the lowercase form `certified_payroll/company_<id>/` is held. An upload no record names, such as one left by a failed signing, isn't held, so its cleanup still runs.
  - **Who checks:**
    - `PortalUploadCleanupJob` and `ReleaseNoteScreenshotCleanupJob` (through `ReleaseNoteScreenshotCleanup#process_now!`) skip a held key and mark the cleanup done.
    - The two tax cleanup jobs refuse loudly if one ever meets a held key.
    - The storage adapters that call the object store's delete API (`R2StorageService#delete`, `TaxDocumentStorage#delete`, the GuardDuty scan adapter, and the staging ActiveStorage service's `delete` and `delete_prefixed`, which share the bucket) refuse a held key (`RetentionHold::Held`), so every other service is covered too. Staging's `delete_prefixed` refuses a non-canonical prefix or one naming `certified_payroll/` in any case (`RetentionHold.refuse_delete_prefix!`), and deletes each listed key of any other prefix through the checked `delete`.
    - `spec/lint/retention_hold_lint_spec.rb` fails when a job deletes stored objects without calling `RetentionHold`, or when code in `app` or `lib` calls the object store's delete API without it: SDK `delete_object(s)` with its keywords in any order, `batch_delete!`, `object(...).delete`, `delete_prefixed`, ActiveStorage `purge` and `purge_later`, a paren-less `storage.delete key`, and a local name for an adapter (`r2 = R2StorageService.new; r2.delete`). A stub tree in the spec proves each.
  - **Key prefix and bucket lock:** CP-1.7 already writes signed files under `certified_payroll/company_<id>/signed_reports/YYYY/MM/<uuid>.<ext>`, and CP-0.4 writes WD PDFs under `certified_payroll/company_<id>/wage_determinations/YYYY/MM/<uuid>.pdf`. The fixed top-level prefix `certified_payroll/` holds only certified payroll files, so it serves as the dedicated prefix and nothing moved. Suggested production rule, not applied: an R2 bucket lock rule on prefix `certified_payroll/` keeping each object 2,192 days (6 years, leap days included) from upload. The application's hold covers the longer completion-date periods. The rule would also keep the rare upload left by a failed signing; that cleanup then retries without harm. Staging writes under its own write prefix, which this rule doesn't match. No bucket setting was changed.
  - **Not in PR A:** the frozen lines (`payroll_item_certified_lines`) and the employee delete paths sit on shared payroll tables and models, so they follow in PR B.
- **As built (PR B, shared tables):**
  - **Migration `20261225140000`**, no new table. `up` installs only the lock function (now with the line branch), the two line triggers and the employee guard, so it locks only `payroll_item_certified_lines` and `employees`. `down` refuses while any report under the lock, or any frozen line on a committed payroll, exists ("roll forward"); otherwise it drops the line and employee guards and reinstalls PR A's lock function. Its lock order includes `pay_periods`, which it reads.
  - **Frozen lines.** `payroll_item_certified_lines` joins the retention lock with the same rule as certified hours: a line on a committed payroll is kept until the later of its pay date + 6 years and its project's completion date + 3 years (held with no end date while that date is blank). A private line is kept for its pay date + 6 years. TRUNCATE is always refused. The CP-1.3a freeze still refuses any change on an approved or committed run first. An ordinary paycheck has no rows in this table, so deleting or editing one never reaches the trigger. No trigger was added to `payroll_items`.
  - **Employees.** An employee is kept (`certified_payroll_employee_hold`) when they have a frozen project line for a held report's project, week and pay period, or a held frozen project line on a committed payroll. The second rule holds them from the commit, before any report is built.
    - Such an employee can't be deleted.
    - Their first and last name, SSN, street address, city, state, ZIP, phone and email can't be cleared (set from a value to blank), which is what anonymizing would do. A middle name or second address line can be cleared, for example when a worker moves out of an apartment. Ordinary edits, such as a move or a corrected name, still save: the retained reports keep their own frozen copy.
    - Blank means NULL or only whitespace, with whitespace as Ruby's `blank?` reads it (the 25 Unicode White_Space codepoints, so a tab, newline or no-break space counts), in the trigger and the model alike. A blank SSN can also be the encryption of an empty string: the trigger parses a JSON object (`IS JSON OBJECT`, PostgreSQL 16+; CI runs 16, production 17) and reads its `"p"` payload, so key order, spacing, escaped key names and duplicate keys don't matter. The SSN is read only when it changes. Text that passes `IS JSON OBJECT` but can't become jsonb (a `\u0000` escape, an unpaired surrogate, an out-of-range number) counts as a value when it's the old SSN, so it can be repaired, and as blank when it's the new one, so a held employee is refused and nobody else's save fails. This means a raw write (`update_all`, `update_columns`, `save(validate: false)`) can't clear it either. The model now saves a cleared SSN as NULL.
    - Staff's bulk clear of a shared placeholder email (`EmployeeContactHygiene::ClearSharedEmailService`) leaves a kept employee's email in place, clears the others, and says how many it kept and why (`retained_employee_ids` in the result and audit).
      - What was emailed to the shared inbox still closes for a kept employee, through `EmployeeLinks::EmailChange.close_shared_inbox_access!`: a pending W-4 link and its sessions, a contractor's W-9 links and an open app invite emailed to that address. A printed sign-up code never went to the shared inbox, so it stays open; it's how staff reach a kept worker. A closed invite stays closed, so a retry closes and records nothing. No notice is sent, because the address didn't change.
      - A request that finds only kept employees writes one company audit entry, listing the kept IDs and no cleared IDs. A retry by the same staff user that changes nothing writes no second entry; another staff user's request gets its own. After the address is unmarked, such a retry still answers with the kept IDs instead of a 422. The placeholder check still runs before any email is cleared.
      - The shared-email report gives each marked address a `retained_count`. A company with no certified project lines runs no hold query; the rest are counted in one grouped query (`CROSS JOIN LATERAL certified_payroll_employee_hold`). The panel leaves kept employees out of the count it will clear and says how many are kept. When only kept employees are left, it offers "Close shared-inbox links" instead. That sends the same request with `close_links_only: true`: it changes no email, and if any matching record could be cleared by then (a hold released since the report loaded), it answers 409 before writing anything. The answer says when links were closed. The report's count always wins; the last clear's answer stands in only when the report has none.
    - A frozen line without a project (private work in a certified week) doesn't hold the employee. SPEC §6 item 4 ties the hold to appearing on a retained report, and a private line never prints on a WH-347. A week that has any project line is held through that line. The private line itself stays under the six-year lock.
    - Classification history stays because the certified hours and frozen lines that carry it are under the lock.
    - The model (`CertifiedPayroll::RetainedEmployee`, called from `Employee`) refuses with a plain message ("This employee appears on a certified payroll report that must be kept until Jun 19, 2032 … can't be deleted"). The `employees_certified_retention` triggers refuse the same at the database for any other path.
    - The app has no employee delete endpoint (staff terminate instead) and no anonymize or scrub feature today, so these guards cover every future path.
  - **Cost for everyone else.**
    - A save that clears none of those fields runs no extra query, and its trigger returns without reading a table.
    - A destroy, or a save that clears one, adds exactly one query.
    - In the database, a delete makes one lookup on the lines index `(company_id, employee_id, …)`, which is empty for a non-certified employee.
    - Bulk `update_all` and `delete_all` on employees and timekeeping records are still a single statement (spec counts them).
  - **Timekeeping tables are untouched:** certified hours live only in `certified_payroll_time_entries`, which PR A covers.

#### CP-1.8b Corrections and report revisions — Money
- **Scope:** Three paths, each producing a new revision (same sequence number, `revision_number + 1`, a "Revised" note, new signature) and marking the previous revision `superseded`:
  1. **Void and replace** through `PayPeriodCorrectionService`: rebuild from the replacement paycheck.
  2. **Supplemental corrective paycheck** through `IssueCorrectivePaycheckService`: rebuild from the original plus all active supplemental deltas for that employee and workweek, so the restated row equals the corrected totals.
  3. **Non-money revision** (wrong classification label, WD modification number, Statement of Compliance box, worker ID): staff edit the report header or row labels with a required reason; amounts are untouched and recomputed tie-out hashes must match the prior revision's money figures.
  Multi-week retroactive conformance revisions (CP-2.5) reuse path 2.
- **CP-1.5 limitation this slice lifts:** until CP-1.8b, a week whose paycheck has an active supplemental correction can't be reported (`blocked_correction`). Later weeks don't wait on it; they are reported as usual. CP-1.8b's path 2 builds that week, which then takes the next number as a late report (`late_after_report_id`, the WH-347 note).
- **Files:** report builder, both correction services (hook points), revision controller and page actions.
- **Acceptance:** each path produces a revision whose All Work figures match the corrected paycheck(s); the original stays readable; the partial unique index allows exactly one non-superseded revision; a non-money revision that changes an amount is refused.
- **Depends on:** CP-1.8a.
- **As built:**
  - **No correction service changed, no migration.** Neither `PayPeriodCorrectionService` nor `IssueCorrectivePaycheckService` is edited. Staff start a revision from the reports page, and it reads what those services already commit: a voided run drops out of `FinalGate.included_runs`, its correction run's paychecks come in, and supplemental paychecks name their original through `correction_for_payroll_item_id`. The revision's kind and label corrections live in the report's frozen snapshot (a `revision` block), so no column or trigger changed, `RLS_PROTECTED_TABLES` stays at 336, and nothing needs rolling back.
  - **Supplemental corrections in the snapshot** (`ReportBuilder`). A worker's All Work figures are each paycheck plus its active supplemental corrections (committed, not reversed, on an included run), which equals the corrected paycheck. The rows still come from the frozen lines, which a supplemental never changes (`CorrectionInputs` refuses certified hours and rates). `all_work.corrections` lists each supplemental's deltas and `sources.correction_payroll_item_ids` names them, both only when there are any, so a week without a correction keeps the same snapshot and digest. The supplemental's run joins `source_pay_period_ids`, so the CP-1.8a date follows its pay date. `blocked_correction` now only covers shapes the services don't write (a certified line on a supplemental paycheck, or a supplemental for another worker).
  - **The `blocked_correction` limitation is lifted.** A week with an active supplemental correction builds. When a later week was reported first, it takes the next number as a late report with the usual late note.
  - **Revisions** (`Reports.revise!`, `kind`). Either kind needs a reason, keeps the number, takes revision + 1, supersedes the signed or submitted report (still readable, its signed original still downloadable) and needs a new signature. The snapshot's notes get "Revised report: revision N of payroll #X replaces revision N − 1", ending "with corrected pay." or "Labels or the statement were corrected; amounts are unchanged."
    - `correction` (paths 1 and 2): rebuilt from committed payroll as it is now. It's refused while a correction run is still open ("Commit … first"), and refused when both the money digest and the record digest equal the replaced revision's (nothing to correct). A void and replace with the same amounts, or supplementals that net to zero, changes the record, so it is a pay correction. The audit entry lists the paychecks dropped, added and the supplementals counted, by id.
    - `non_money` (path 3): label corrections (`CertifiedPayroll::RevisionLabels`), which are a classification's code and name, a WD modification number, and a worker ID (`XXX-XX-####` or a `W-` worker ID only, never a full SSN). Any key that isn't one of these is refused. The rebuilt snapshot's `tie_out.money_sha256` and its record digest (`Reports.record_sha256`: the snapshot's `sources` (runs, paychecks, supplementals, frozen line ids) plus a digest of those frozen line records, reloaded by id) must both equal the replaced revision's, or the revision is refused ("Amounts or the paychecks behind this report changed…"). Both digests are recomputed from each snapshot with the current formula (canonical JSON with sorted keys, so a jsonb round trip matches), never read from the stored `tie_out`, and they fail closed: a snapshot without readable sources, a frozen line it names that can't be found, or a replaced revision that isn't the one the draft supersedes (same company and project) refuses the revision, rebuild or conversion instead of counting as changed. The money digest covers every figure a row prints or derives pay from: hours, rates, straight-time basic and overtime premium amounts, fringe credit (applied WD credit included), cash-in-lieu rates and total, apprentice status and level, project gross and the daily hours. The revision block stores `replaces_record_sha256` beside `replaces_money_sha256`. With no label change it is a Statement of Compliance revision: the official answers box 5 again when signing.
    - Label corrections carry forward to every later revision, a pay correction included. A WD entry is keyed by the modification number the lines carry, so a rebuild keeps it, and setting it back drops it.
    - A non-money draft whose amounts or record move can't be rebuilt as non-money, and a pay correction draft whose amounts and record are back to the replaced revision's (its supplemental voided) can't stay a pay correction. `rebuild` with `convert_to` switches the kind (the note changes, and the audit entry records `converted_to`). A conversion is bound to the report's `version` and to `conversion_sha256`, the money and record digest the page showed, so a change since then refuses it. The page offers a conversion only when it would succeed (a label draft whose amounts or record moved, or a pay correction draft back to the replaced revision's); a draft that stays its kind, such as a pay correction with a second supplemental, just rebuilds.
    - Label edits name a label as the report shows it. When corrections made two WD references show the same number, an edit applies to every reference showing that number, each keyed by its own source number. Two changes to the same classification, WD reference or worker in one revision are refused.
    - The revision block is re-keyed in a fixed order before digesting (jsonb doesn't keep key order), so a rebuild gives the same digest.
  - **When a report needs a revision** (`Reports.correction_notices`, batched for the page in four queries however many reports): a live report says so on the weeks list, its collapsed row and the report when its source payroll was voided, a paycheck was reversed, paychecks were committed for the week since it was built (a No Work report's week getting certified hours included, or a second worker on a separate run), a supplemental correction was added, or one it shows was reversed or voided. The next step depends on its status ("Rebuild it from payroll.", "Reopen it and rebuild it.", or "Build a pay correction revision once the corrected pay is committed.").
  - **`blocked_correction` still covers two shapes** the services never write: a certified line on a supplemental paycheck, and a supplemental belonging to another worker. Either week stays blocked for support, and a later week still builds (`reports_spec.rb`, "the correction shapes a report still can't show").
  - **Page:** a signed or submitted report has "Revise this report": "Pay was corrected" or "Labels or the statement only" (classification code and name, WD modification numbers, worker IDs), and a reason printed on the form. A stale label draft has "Rebuild as a pay correction". Evidence: `docs/evidence/cp-1-8b-revisions/` (390px and 1280px, made-up data).
  - **Retention (CP-1.8a, unchanged):** a superseded revision, its signature and its stored file stay held while the revision that replaces it is held. The spec has the supplemental's later pay date extend the chain date to 2032-06-26, and deleting the superseded signature or report is refused.
  - **Tie-out:** `report_revisions_spec.rb` checks each path's All Work against the corrected paycheck(s). `wh347_pdf_parity_spec.rb` ties a pay correction revision's printed 7B, 8 and 9 to the original paycheck plus its supplemental, with the rows unchanged.

#### CP-1.9 Demo data set and end-to-end journeys
- **Scope:** Synthetic demo company seed (weekly schedule, Guam workweek, projects on `GU20260002`, `GU20260010`, layered `GU20260001` + `2015-5693`, classifications, workers with no real data). Browser journeys J1–J3 and J5 in `web/e2e/`. Operator script in `docs/certified-payroll/DEMO_SCRIPT.md` that the `demo_script` check points to.
- **Acceptance:** journeys pass in CI's `browser` job on demo data; an independent `application-qa` walkthrough is recorded before the product owner tests.
- **Depends on:** CP-1.8b.

### Phase 2 — Exports, GovGuam, field workflow

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by | Defaults from |
|---|---|---|---|---|---|---|
| **CP-2.1** | Moved to CP-1.4b. | — | — | — | — | — |
| **CP-2.2** Export framework + `custom_csv` | Child switch `payroll.certified_payroll.portal_exports`; `certified_payroll_portal_mappings`; format registry entries with header lists, code maps, PII opt-in, `max_rows_per_file` splitting (J4). | One table, `RLS_PROTECTED_TABLES` | CP-1.5 | Yes | — | SR-14 |
| **CP-2.3** LCPtracker and eMars templates | Exact column specs as versioned formats. | none | CP-2.2 | **No** | Q4, sample reports | SR-13 |
| **CP-2.4** GovGuam invoice certification + 10 holidays | `5 GCA § 5805` certification export per invoice period; holiday tracker per `paid_holidays_per_year_required`. | One table for holiday entries | CP-1.5 | Partly (framework yes, layout after a real DOA Form 295 contract) | Q3, sample contract | SR-07, SR-17 |
| **CP-2.5** SF-1444 conformance and retro pay — Money | Pending conformance rate → retro supplemental paychecks when approved → report revisions via CP-1.8b path 2. | Adjustment link table | CP-1.8b | Yes | — (Q7 sets priority) | — |
| **CP-2.6** Field tickets | Child switch `payroll.certified_payroll.field_tickets`; daily crew report and/or T&M ticket. | TBD | CP-1.1 | **No** | Q13, field ticket sample | — |
| **CP-2.7** Phone and kiosk mid-shift switch | Worker picks a new project/classification mid-shift; writes `timekeeping_work_lines` with `phone_switch` / `kiosk_switch`. | none | CP-1.2 | Yes (build); priority waits | — (Q8, Q12 set priority) | — |

#### CP-2.2 As built
- **Switch.** `payroll.certified_payroll.portal_exports`, a child of Certified payroll, demo-only like its parent, with no readiness checks or second factor of its own (the parent already needs both). Turning the parent off closes it. Migration `20261225120000` adds the key to `company_module_switches_key_check` (NOT VALID, then validated; rollback refuses while the key has history).
- **Table.** Migration `20261225120100` adds `certified_payroll_portal_mappings`, RLS-protected (EXPECT_RLS 335 → 336 after CP-1.7; the RLS-count specs read one pinned constant, `EXPECTED_PAYROLL_RLS_TABLES` in `api/spec/support/expected_rls_counts.rb`). One row per project and portal type (`lcptracker`, `emars`, `custom_csv`), with the portal project code, contractor ID, `max_rows_per_file` (default 200, 1 to 10,000), the classification map (classification id → portal craft and classification) and the deduction map. A composite tenant foreign key points at the project. CHECKs keep the maps JSON objects and keep `include_pii`, `pii_opted_in_at` and `pii_opted_in_by_user_id` set or empty together. Rollback refuses while any mapping exists.
- **Deduction map keys are the report's "Other" deduction names**, not `deduction_type_id` as SPEC item 14 says: the frozen snapshot holds names only (retirement, the paycheck's deduction rows, the unitemized remainder), and exports read nothing else. Names are matched trimmed, so "Union dues " and "Union dues" are one code. The setup screen lists the names on the project's live reports with a Postgres `jsonb_array_elements` query, so no snapshot is loaded into Ruby. Classification ids are parsed base 10 and must fit a bigint, or the save answers 422.
- **Format registry.** `CertifiedPayroll::PortalFormats`. Each format has a versioned key, an exact header list, the code maps it needs, whether personal details may be opted in, and the personal-detail columns. A released list never changes: `HEADERS_SHA256` pins it, and a different list is a new key. Only `custom_csv_v1` ships (56 columns: report identity, worker ID and name, portal craft and classification, 7 days of ST/OT hours, rates, fringe, cash in lieu, project gross, then All Work gross, taxes, Other deductions with a coded detail, total deductions and net). LCPtracker and eMars keep empty slots that refuse with a plain message until sample files confirm their columns (CP-2.3).
- **Export.** `CertifiedPayroll::PortalExport` reads only the report's frozen snapshot and recalculates nothing. All Work columns (7B, 8, 9) print on each worker's first row only, as on the WH-347, so column totals equal the report's. Every classification and Other deduction on the report must be mapped, or the export is refused with a list of what's missing (J4). Superseded revisions and pre-v2 snapshots are refused in plain words; drafts, ready, signed and submitted reports export (`_DRAFT` in the name until signed).
- **Splitting (J4).** A week with more rows than `max_rows_per_file` splits into parts, each with the header row; rows are never split or repeated. One file downloads as CSV, several as a ZIP. Output is byte-identical for the same snapshot: fixed row order, fixed names (`Certified_<project>_Payroll_<n>[_Rev<r>]_week_ending_<date>_custom_csv_v1[_DRAFT][_part_i_of_n].csv`), UTF-8 with CRLF and no byte-order mark, ZIP entries stamped with the week's ending date.
- **CSV injection.** `CsvFormulaGuard` (shared helper): a cell that starts with a control character, or with `=`, `+`, `-`, `@`, their full-width forms or the Unicode minus `−` after any run of whitespace (NBSP included), control or invisible format characters (zero-width space, BOM), gets a leading apostrophe. Plain numbers, negative ones included, are left alone.
- **Personal details (SR-14 default).** Off by default: no SSN, address, phone or email column, and workers are identified by the snapshot's worker ID (`XXX-XX-####` or `W-…`). Turning it on needs client configuration access to edit the mapping, plus `manage_i9_verification` (platform, organization and company admins: the roles that already see Form I-9 identity documents, never a manager or a delegated accountant), checked under the lock against the re-read user, and a confirmed on-screen privacy notice; the mapping records who and when. Then 8 columns are added (SSN, address lines, city, state, ZIP, phone, email). These are the only values read outside the snapshot, from the company's own employee records by the snapshot's employee ids, because the snapshot deliberately never stores them (CP-1.6). So with personal details on, two exports of the same report can differ if a worker's record changed in between; each such file name carries its export time (`_PII_exported_<UTC time>`). With personal details off, the same snapshot always gives byte-identical files and the same name, whatever changes in employee records (specced).
- **Audit.** Mapping changes log field names, the short codes, and SHA-256 digests and counts of the code maps; a personal-details change logs `pii_change` under the compliance category. Each export logs `certified_payroll_report#export_portal` with the format, row and file counts, `pii_included`, the export time (`exported_at`, UTC) and SHA-256 digests only, so a file can be traced to its audit entry by digest. No worker data goes in either.
- **Endpoints.** `GET/POST/PATCH admin/certified_payroll/projects/:id/portal_mappings` (reading is payroll operations, changing is client configuration; `lock_version` guards stale edits with 409) and `GET admin/certified_payroll/reports/:id/export?portal_type=custom_csv` (same access as viewing a report, `Cache-Control: private, no-store`). With the child switch off both answer 403 `portal_exports_off`; with Certified payroll off, 403 `module_off`.
- **Pages.** The project page shows a "Portal export" card (settings, code maps, rows per file, personal-details box with the privacy notice) and the reports page an "Export for portal (Custom CSV)" button on each report, both only while the child switch is on. Evidence: `docs/evidence/cp-2-2-exports/` (390px and 1280px, fictional data).
- **Parity.** The export isn't a presenter, serializer or PDF, so the serializer coverage guard doesn't list it; `portal_export_spec.rb` ties the golden J2 export's columns to the snapshot totals and the committed paycheck.
- **Follow-ups:** LCPtracker and eMars columns (CP-2.3). Confirm with Guam primes how they want full PII sent (SR-14). No frozen file was touched.

### Phase 3 — Fringe plans and apprentices

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by | Defaults from |
|---|---|---|---|---|---|---|
| **CP-3.1** Fringe plans and annualized credits — Money | Child switch `...fringe_plans`; `certified_payroll_fringe_plans` (with `contributes_on_overtime_hours` and an optional craft scope for apprenticeship training plans, 29 CFR 5.29(g)), `certified_payroll_fringe_credits`; annualization across all hours, DCPP exemption with attestation, admin-cost exclusion (J6). Frozen lines store `actual_plan_fringe_credit` and `applied_wd_fringe_credit` (SPEC §5.1). When a plan pays only on straight-time hours, the fringe owed on OT hours is paid as cash (29 CFR 5.32(b)). | Two tables, `RLS_PROTECTED_TABLES` | CP-1.3b | Yes | — (Q9 sets priority) | SR-04 |
| **CP-3.2** WH-347 page 2 fringe table | Hourly credit table from actual plan credits; column 6B weekly totals. | none | CP-3.1, CP-1.6 | Yes | — | SR-15 |
| **CP-3.3** Employer fringe deposit tracker | Deposit cadence separate from the 5-day withheld-remittance queue. | One table | CP-3.1 | Yes | — | SR-10 |
| **CP-3.4** Apprentice enrollments | Child switch `...apprentices`; `employee_apprentice_enrollments` with 90-day probation validation, step percent, fringe rule, ratio tiers (SPEC §4.3), and an optional per-project override for ratio and wage schedule where the program's standards for that locality apply. Records join the retention lock. | One table + override table | CP-0.5, CP-1.8a | Yes | — (Q11 sets priority) | SR-05 |
| **CP-3.5** Daily ratio check and promotion — Money | Per project/classification/day ratio from the tiers; with zero journeyworkers on site no apprentice hours qualify (no division); excess or unregistered hours paid at journeyworker rate; operator picks which apprentice is promoted, audited (J7). | none | CP-3.4, CP-1.3b | Yes | — | SR-05 |

### Phase 4 — Guam H-2B pack

| Slice | Scope | Migration / RLS | Depends on | Dark now? | Blocked by | Defaults from |
|---|---|---|---|---|---|---|
| **CP-4.1** CCPWR schedule | Global effective-dated `guam_ccpwr_schedules` seeded from the GDOL 8/24/2026 table. | `RLS_GLOBAL_TABLES` | CP-0.2 | Yes | — | — |
| **CP-4.2** H-2B profiles and site lock | Child switch `...h2b_guam`; `employee_h2b_profiles`, `employee_h2b_approved_projects`; clock-in and entry refusal outside approved project/trade. | Two tables | CP-4.1, CP-1.2 | Yes | — (Q2 sets priority) | — |
| **CP-4.3** CCPWR floor and local parity — Money | Resolver and weekly calculation take `ccpwr_floor`, `parity_floor`. The CCPWR schedule applies by the H-2B certification's filing date, not the work date; certifications approved before a new schedule keep their prior rates for their duration (GDOL 2026 notice; see `GuamCcpwrSchedule`). `ccpwr_offsets_fringe` off by default (J8). | none | CP-4.2, CP-0.5, CP-1.3b | Yes | — | SR-08 |
| **CP-4.4** Board and lodging cap, remittance ban — Money | Lodging cap and exit-notice days from the `guam_h2b_ccpwr` rule set; consent upload; off-island remittance deduction blocked through `ApprovalGuard`. | Columns on profiles / deduction types | CP-4.2, CP-1.4b | Yes | — | SR-09 |
| **CP-4.5** GDOL monthly workplace report | CSV + printable PDF, due-day reminder from the rule set. | none | CP-4.2 | Yes (CSV and fields); printable layout adjusts if GDOL names a format | — | SR-09 |

### Phase 5 — Client cutover (waits for JMC)

| Slice | Scope | Blocked by |
|---|---|---|
| **CP-5.1** Historical carry-over | Starting sequence numbers per project; read-only archive of prior certified reports (upload as documents under the retention hold); YTD via the existing register import path. | Q15, Q16 |
| **CP-5.2** Parallel run | Use `payroll_parallel_run_reviews` to compare weekly results against the client's current system until the agreed bar is met. Needs a small migration to widen the `source_system = 'quickbooks'` check constraint for other source systems and to store WH-347 comparison diffs. | B5, sample documents |
| **CP-5.3** Real-client release | Remove `payroll.certified_payroll` (and each ready child) from the demo-only list; assign the add-on to the client. **Hard gates:** CP-1.4b and CP-1.8a merged, CP-1.9 journeys green, the product owner's explicit go-ahead. | Product owner; B1, B2 |

---

## 4. Rules and rates that must be data, not code

| What | Stored in | Scope | Versioning | Maintained by |
|---|---|---|---|---|
| Statutory parameters per regime (keys below) | `certified_payroll_rule_sets` | Global per regime | Effective-dated rows; used versions are immutable; each frozen line stores the version | Platform admin via migration/rake, cited source required |
| Guam minimum wage | `api/config/guam_minimum_wages.yml` via `PayrollWageWarnings::MINIMUM_WAGES` (existing) | Global | Existing effective-dated file | Platform admin |
| Wage determinations and modifications | `certified_payroll_wage_determinations` | Project regime | Revision rows with `effective_on`; never edited once used | Staff or client per B4 |
| Trade rates (basic, fringe) | `certified_payroll_wd_rates` | WD revision × classification | Immutable once used | Same as WDs |
| Classifications (craft list) | `certified_payroll_classifications` | Company | Archive, never delete | Staff |
| Project line policy: OT floor mode, excess-cash OT treatment, CCPWR-offsets-fringe, No Work reports, submission channel | `certified_payroll_projects` columns | Project (applies per line) | Audit log; frozen lines record the values used | Staff |
| Overtime method (rate in effect) | `certified_payroll_ot_agreements` | Employee, whole workweeks | Effective-dated, document required | Staff |
| Fringe handling: plans, funding type, annualization period, OT-hour contributions, DCPP exemption, per-worker credits | `certified_payroll_fringe_plans`, `..._fringe_credits` | Company / employee | Effective-dated | Staff |
| Apprentice programs: step percent, fringe rule, ratio tiers, probation dates, locality overrides | `employee_apprentice_enrollments` + project overrides | Employee / project | Effective-dated | Staff |
| Guam CCPWR rates | `guam_ccpwr_schedules` | Global | Effective-dated biennial schedules | Platform admin |
| Deduction rules (Copeland category, authorization, DOL approval, H-2B flags) | `deduction_types` columns | Company | Audit log | Staff |
| Tax treatment of cash in lieu | `pay_component_tax_rules` | Global (company override allowed) | Existing versioning | Platform admin |
| Report formats (WH-347 edition, portal templates, GovGuam certification, GDOL report) | Format registry (code + template file + field map), keyed `name@version` | Global | New edition = new version; reports store the version used | Engineering (a reviewed file, not free-form data) |
| Portal code maps, PII columns, file row limits | `certified_payroll_portal_mappings` | Project | Audit log | Staff |

**Rule-set keys** (seeded in CP-0.2; values cite RESEARCH and the SR list):

| Key | `federal_dbra` | `govguam_5gca_5801` | `govguam_ch55` | `guam_h2b_ccpwr` |
|---|---|---|---|---|
| `requires_weekly_pay` | true | false (biweekly or semimonthly allowed) | true | n/a (inherits the project's other regimes) |
| `excess_cash_offsets_fringe_allowed` | true (29 CFR 5.31) | false (29 CFR 4.170(a), 4.177(a)(1)) | true | configurable, default false (SR-08) |
| `weekly_ot_threshold_hours` / `ot_multiplier` | 40 / 1.5 | 40 / 1.5 | 40 / 1.5 | 40 / 1.5 |
| `daily_ot_threshold_hours` | null | null | null | null |
| `apprentice_probation_max_days` | 90 | n/a | 90 | n/a |
| `certified_report_due_days_after_payday` | 7 | n/a (invoice certification) | 7 | n/a |
| `retention` | 3 years after prime completion | per contract (default federal rule) | per contract | 6 years (GDOL) |
| `liquidated_damages_per_day` | 33 (SR-06) | n/a | n/a | n/a |
| `paid_holidays_per_year` | 0 | 10 | 0 | 0 |
| `board_lodging_weekly_cap` | n/a | n/a | n/a | 80.00 (17 GAR § 7108) |
| `monthly_report_due_day` | n/a | n/a | n/a | 7 (17 GAR § 7110) |
| `exit_clearance_notice_days` | n/a | n/a | n/a | 15 |

Report formats are the one place where "configurable" means a versioned, reviewed file in the repo rather than a settings screen: an agency form layout is not something an operator should edit, but adding a new edition must not touch old reports.

---

## 5. What can start now vs. what waits

**Start now (no JMC answer needed):** CP-0.1 through CP-0.5; CP-1.1 through CP-1.9 (including CP-1.4b); CP-2.2, CP-2.5, CP-2.7 (build); all of Phase 3; CP-4.1 through CP-4.5. Order follows the dependency column; Phase 3 and 4 money slices start after CP-1.3b.

**Waits for JMC:**

| Slice | Question(s) | What the answer changes |
|---|---|---|
| CP-2.3 LCPtracker / eMars templates | Q4, sample reports | Which templates to build at all, and exact columns |
| CP-2.4 GovGuam certification layout | Q3, sample contract | Whether it is needed early; field layout |
| CP-2.6 Field tickets | Q13, field ticket sample | Whether it is a crew report, a T&M ticket, or both |
| CP-5.1 Historical carry-over | Q15, Q16 | Sequence numbers and history to carry |
| CP-5.2 Parallel run | B5 | The pass bar |
| CP-5.3 Release | B1, B2, product owner | Who does what; who signs; go decision |
| Client-portal screens (not yet sliced) | B1 | Whether JMC's own operator uses the screens or bureau staff do |

**Priority only (built either way, the answer reorders):** Q2 (Phase 4 earlier), Q8 and Q12 (CP-1.2 vs. CP-2.7 emphasis; `rate_in_effect` need), Q9 (Phase 3 earlier), Q11 (CP-3.4/3.5 earlier), Q7 (CP-2.5 earlier), Q5 (wet ink as the default), Q17 (salaried foremen handling).

**Configuration only (no code effect):** Q1, Q6, Q10, Q14, Q18, B4, B6, B7.

---

## 6. Test strategy

### 6.1 Layers

| Layer | What | Where |
|---|---|---|
| Unit, table-driven | Resolver and OT allocation cases from RESEARCH examples and J1/J2/J6/J7/J8, each row citing its source | `api/spec/services/certified_payroll/*`, `api/spec/fixtures/certified_payroll/*.yml` |
| Invariants | Generated weeks (random hours, classifications, private lines, regimes, rates) checked against the rules in 6.2 | Same, using a seeded generator so failures reproduce |
| Golden payroll | Full pay period through `PayPeriodLifecycleService` for named weeks; expected paycheck and report snapshot | `api/spec/requests/certified_payroll_golden_spec.rb` + `api/spec/fixtures/certified_payroll/golden/<case>/` |
| Golden files | WH-347 field values, portal CSV bytes, GovGuam certification, GDOL report | Same fixture folders |
| No-change guard | Existing `golden_payroll_regression_spec.rb`, `api/spec/parity/*`, `module_switch_payroll_regression_spec.rb` pass untouched on every money slice | Existing |
| DB guards | RLS registration (existing table-classification checks), immutability, revision uniqueness and retention triggers, composite tenant FKs | `api/spec/db/*`, `api/spec/migrations/*` |
| Concurrency | Switch turn-off during approve/commit/sign; two staff editing the same week | Pattern of `module_switch_lock_order_concurrency_spec.rb` |
| Authorization | 403 for switch off, not entitled, wrong role, stale or first-factor-only MFA | Request specs |
| Browser | J1–J5 on the demo company | `web/e2e/certified-payroll-*.spec.ts` |
| Real-user audit | Independent `application-qa` walkthrough before the product owner tests | QA notes in the PR |

### 6.2 Invariants every calculation must satisfy

1. For every covered hour and every active regime: applied basic ≥ that regime's base; if the regime allows offset, basic + applied plan credit + cash fringe ≥ base + fringe; if not, applied plan credit + cash fringe ≥ fringe.
2. Cash in lieu is paid on every hour, ST and OT, and never enters the 0.5× premium.
3. With `per_classification_wd_floor`, each OT hour's premium ≥ 0.5 × the highest base among the regimes on that hour's line.
4. OT hours in a workweek = max(total hours − weekly threshold, daily excess where a daily threshold applies, 0), attributed in the documented order.
5. Sum of line earnings = the paycheck's wage earnings to the cent; WH-347 All Work gross, deductions and net = the paycheck(s).
6. Same inputs and versions give byte-identical frozen lines, including same-day splits.
7. Switch off, or no certified entries: the paycheck equals the pre-module result.
8. No deduction on a covered paycheck is `unclassified`, and no `restricted` deduction appears without a current DOL approval.

### 6.3 Golden files

- One folder per case: `input.yml` (company settings, project, WDs, rule-set versions, hours with ordering keys), `expected_paycheck.yml`, `expected_snapshot.json`, `expected_wh347_fields.json` (field name → printed value, read back from the rendered PDF), and for exports `expected_<format>.csv` (byte-exact).
- Starting cases:
  - `j1_wd_revision_mid_period` (real `GU20260002` Mod 0 → Mod 1 mid-week, same rate: one row; tests revision attribution per line and both mods in the header)
  - `synthetic_wd_rate_change_mid_week` (a synthetic rate change mid-week: two rows; tests rate grouping)
  - `j1_layered_regimes` (DBRA + SCA-style GovGuam, employee base above both bases, no offset of the SCA fringe)
  - `layered_dbra_and_ch55_offset` (`$16+$0` DBRA and `$14+$3` Ch. 55 → `$17`; the two-DBRA form stays a resolver unit case, because one project can't hold two overlapping layers of one regime)
  - `j2_split_trades_private_ot` (each OT setting combination)
  - `two_covered_projects_same_week` (one worker, two covered projects with different floor and excess-cash settings, a same-day split ordered by `sequence_in_day`, 48 hours)
  - `mixed_week_covered_under_40_total_over_40` (35h covered + 10h private)
  - `private_week_over_40`, `split_covered_week_blocked`, `void_and_replace_single_paycheck`, `govguam_5801_biweekly_two_workweeks`, `holiday_on_covered_week`, `partial_excess_cash_offset`, `penny_allocation_three_lines` (CALCULATION_DESIGN.md §7)
  - `nondiscretionary_bonus_in_regular_rate`
  - `j3_no_work_and_final`
  - `cash_fringe_only_no_ot`
  - `thirty_workers_pagination`, `other_deductions_overflow`
  - `corrected_paycheck_void_replace`, `corrected_paycheck_supplemental`, `non_money_revision`
  - Later phases add J4–J8.
- Expected values are **computed by hand** in a worksheet committed beside the case (`expected_workings.md`), not produced by the code under test. A reviewer from a second model family recomputes them independently (section 7).
- Regeneration only through `bin/rails certified_payroll:golden:regenerate CASE=...` with `CONFIRM_GOLDEN_REGENERATION=1`; a regenerated file must be explained line by line in the PR.
- WH-347 checks compare field values and assert each value sits inside its field box, rather than comparing pixels, so a font update doesn't break every test.
- When JMC's redacted sample reports arrive, add them as cases with synthetic names and IDs; never commit real worker data (the repo is public).

---

## 7. Review plan

- **Spec approval first.** This plan plus SPEC decisions go through `shimizu-program`'s spec review (one Opus and one Gemini reviewer; add a GPT reviewer because the module touches money). Nothing in Phase 1 merges before spec approval. CP-0.1 to CP-0.4 carry no money logic and can merge once their own PR review passes.
- **Design notes for deep phases.** Before CP-1.3a, `docs/certified-payroll/CALCULATION_DESIGN.md` (data flow, lock order, line persistence and `historical_calculation?` behaviour, earnings categories and every consumer of them, bonus treatment, rounding and penny allocation) reviewed by a GPT and a second-family reviewer.
- **Money slices** (CP-0.5, CP-1.3a, CP-1.3b, CP-1.4, CP-1.4b, CP-1.5, CP-1.8b, CP-2.5, CP-3.1, CP-3.5, CP-4.3, CP-4.4):
  - At least two reviewers from model families different from the author's; one of them recomputes every new golden case by hand from `input.yml` before reading the code.
  - Reviewers check the no-change guard ran and passed on the final head.
  - Any change to a golden expected value needs a stated reason tied to a rule or SR item.
- **Security-sensitive slices** (CP-1.6 PII stripping, CP-1.7 signatures, CP-1.8a retention, CP-2.2 PII opt-in): one reviewer runs `security-review` against the diff.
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
| Q10 deductions | | | Copeland categories (CP-1.4b) |
| Q11 apprentices | | CP-3.4, CP-3.5 | |
| Q12 time capture | | CP-1.2 vs. CP-2.7 | |
| Q13 field ticket meaning | CP-2.6 | | |
| Q14 workweek, payday | | | workweek, pay schedule |
| Q15 current process | CP-5.1 | | |
| Q16 open contracts, sequence numbers | CP-5.1 | | `next_payroll_sequence_number` |
| Q17 salaried foremen | | CP-1.4 rule | |
| Q18 holiday/PTO on covered weeks | | | holiday handling (SR-17) |
| Q19 per-job field rates | | | which wage rate certified entries name (CP-1.3a) |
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
2. Spec review round on SPEC and this plan.
3. In parallel, non-overlapping write slices: CP-0.1 (catalog and switch), then CP-0.2 and CP-0.3 in separate worktrees (different files), then CP-0.4, then CP-0.5.
4. Phase 1 after spec approval, in dependency order; CP-1.1 and CP-1.2 can run in parallel once CP-0.4 lands; `CALCULATION_DESIGN.md` can be drafted while Phase 0 is in review.
5. The JMC call can happen at any point; its answers update section 5 and reorder Phases 2–5.

---

## Revision 2 changes (review of PR #1217)

- Layered regimes resolved per regime with `excess_cash_offsets_fringe_allowed` (no offset under SCA-style GovGuam rules); removed the `governing_wd_fringe = max(...)` formula. SPEC §4.1, §5.1.
- Overtime method scoped to the employee's workweek; floor mode and excess-cash treatment applied per line; `sequence_in_day` / `started_at` ordering; new golden cases. SPEC §4.1, §4.2, §5.2.
- Copeland guard moved into Phase 1 as CP-1.4b, fail-closed, with loan and consent rules; hard gate on signing and release. SPEC §5.3.
- Report revisions (`revision_number`, partial unique index), both correction services, non-money revisions (CP-1.8b). SPEC §4.4, §6.
- Calculator integration: line persistence in `PayrollItem#calculate!`, `historical_calculation?`, earning category and consumers, interim OT blocker on total weekly hours, bonuses, rounding. SPEC §5.2.
- Per-regime `requires_weekly_pay`; `guam_h2b_ccpwr` rule keys; `daily_ot_threshold_hours`; minimum wage kept in its existing file. Section 4.
- Actual vs. applied plan credit; OT-hour fringe for straight-time-only plans; craft-scoped training plans; wider retention scope, employee record protection and storage cleanup holds. SPEC §4.3, §6.4.
- Dedicated `ApprovalGuard` instead of `PayrollReadinessPolicy`.
- Cited internals corrected; SR items moved to "Defaults from"; CP-4.5 added to §5; CP-4.3 dependencies; apprentice ratio tiers and zero-journeyworker rule; mid-week WD rows; "Other" deduction overflow.
- Personal names removed from the docs; client software detail removed from the question list.

### Revision 3 changes (second review)

- `exclude_up_to_wd_fringe` subtracts the cash fringe already paid (`fringe_r − P_i − C_i`), so a fringe covered by explicit cash isn't excluded from the regular rate twice. SPEC §5.2.
- `sequence_in_day` is unique per pay period, employee and work date, so void-and-replace corrections and second paychecks for the same day work; voided pay periods' entries are excluded. SPEC §4.2, CP-1.1.
- Penny allocation starts from floored cents and hands out the remaining cents by largest remainder. WH-347 Column 6A's OT rate is `applied_basic_rate + premium`, so the row ties to project gross. SPEC §5.2 step 7.
- CP-1.4b cross-references corrected: overflow is CP-1.6, and it merges before CP-1.7.
- The OT ordering key includes `pay_period_id` and skips voided pay periods everywhere it appears (SPEC §4.2, §5.2 step 1; CP-1.3b).
