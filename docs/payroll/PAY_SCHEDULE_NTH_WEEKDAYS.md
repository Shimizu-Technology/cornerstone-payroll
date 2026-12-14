# Twice-a-Month on Set Weekdays Pay Schedule (Configurable)

Status: design, **revision 2** (Dec 9, 2026). Cross-family review by Claude and Neon complete; Leon approved building with both in agreement. No application code in this PR. Ready for implementation (PR 1 backend off `main` after #1128 merges, then PR 2 UI).

This is a **general pay-schedule rule** for any semimonthly client paid twice a calendar month on fixed weekday occurrences (for example, the 2nd and 4th Wednesday or the 1st and 3rd Friday), fully configurable by Cornerstone admins with no code changes as client schedules evolve. It touches payroll-calendar and money-adjacent code (payday derivation, pay period defaults, scheduled loan deductions, operational deadlines, and intake validation). All examples and test cases use synthetic companies and synthetic employees only.

> **Revision 2 summary (folding in Claude's 5 review changes + Leon's decisions):**
> 1. **Holiday rule default & unified screen (§3.2, §4.4):** Preselect `next_business_day` when confirming a lag-0 `semimonthly_nth_weekdays` schedule, surface the holiday rule directly on **Pay Schedule & Workweek** (backed by `ClientOperatingProfile` as single source of truth, versioned on the same `effective_on`), and record all 6 admin-configurable settings and their current screens.
> 2. **Lag-0 connected time-tracking refusal (§3.2, §5.1, §6.1, §6.3):** State the `TimeTracking::PayrollCalendarContract` lag-0 refusal plainly in the settings UI and test that any active calendar-capable `TimeTrackingSource` surfaces the exact refusal message (`"The scheduled payday must follow the work period"`), never a silent failure.
> 3. **`MonthPaydays` change ordering (§4.5, §6.2, §7):** Build PR 1 directly off `main` after #1128 (`feat/loan-schedules-pr2-calc`) merges so `PAYDAY_COLUMNS` and `segment_problem` narrowing land in PR 1 with no follow-up commit, plus a three-way regression test proving the narrowing never hides an in-month or straddling off-grid run.
> 4. **Prior-provider history gate (§3.2, §4.5, §7):** Treat retiring pre-takeover `calculated` runs as a go-live gate (not a suggestion) and show a plain notice in the admin confirm flow whenever non-retired, uncommitted `calculated` runs exist before `effective_on`.
> 5. **Migration spec assertions (§2.2, §6.1):** Assert that the replaced `period_rule` CHECK still admits every existing value and that `down` refuses (under `SET LOCAL row_security = off`) when any `semimonthly_nth_weekdays` row exists.
> 6. **Decisions recorded (§8):** Q2 decided (`next_business_day` default at lag 0), Q4 decided (plain `accountant` operator; Cornerstone admins edit), Q1 and Q3 recorded as setup-time confirmations that do not block the build.

---

## 1. Problem & Design Goals

### Why today's rules do not fit
`CompanyPaySchedule` currently supports:
- `PERIOD_RULES = %w[manual weekly biweekly semimonthly]` (`api/app/models/company_pay_schedule.rb:5`), where `semimonthly` is hardcoded to the **1st–15th** and **16th–month end**.
- `PAY_DATE_RULES = %w[manual days_after_period_end semimonthly_15th_and_month_end]` (`api/app/models/company_pay_schedule.rb:6`), where `semimonthly_15th_and_month_end` is a legacy-only preset blocked for new configurations (`company_pay_schedule.rb:112-114`).

A semimonthly employer that pays on the **2nd and 4th Wednesday of every calendar month** (with pay periods running from the day after the previous payday through the payday, lag 0, yielding 14-day or 21-day periods) cannot use any existing automatic rule:
- `biweekly` drifts into 3-payday months (26 paydays/year instead of 24).
- `semimonthly` forces 1st–15th and 16th–month end boundaries.
- `manual` sets `manual_dates? == true`, which blocks enabling scheduled loan deductions (`ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER`, `api/app/services/module_switch.rb:67-68, 377-382`), disables the payday calendar and holiday rule, disables automatic period suggestions, and disables employee-app next-payday projection for drafts (`api/app/services/employee_profiles/next_payday.rb:26`).

### Core design goals
1. **Strictly two paydays per calendar month (24/year), configurable:** Staff with configuration access can choose the weekday, which two occurrences in the month, and the pay-date offset (default 0 days after period end). Months with 5 occurrences of that weekday never produce a 3rd payday; the extra week folds into the adjacent period (21 days).
2. **Built for a non-expert day-to-day operator:** A client's own office staffer on an `accountant` login (without `client_management`) runs everyday payroll herself. Once an admin confirms the schedule, **every normal month must produce zero questions and zero blocking cards**, default period dates must prefill accurately (including 21-day periods), and any rare notice she does see must be short and plain.
3. **Clean first live month after prior-provider history:** A client onboarding from a prior provider may have historical `calculated` runs (none committed, with missing months or one-off historical dates). Going live must not trigger `needs_review` storms from off-grid history.
4. **Smallest change that fits existing versioning and RLS:** Extend `company_pay_schedules` with nullable columns and one new `period_rule` value. Zero new tables, zero RLS policy changes, and byte-identical behavior for all existing schedules and switch-off goldens.
5. **Preserve 24 periods/year for tax withholding and salary math:** `frequency` stays `"semimonthly"`.

---

## 2. Data Model, Migrations, RLS & Validations

### 2.1 Representation: nominal-payday anchored `period_rule` + existing `pay_date_rule`

Add one new value to `CompanyPaySchedule::PERIOD_RULES`:
- `period_rule = "semimonthly_nth_weekdays"`

Keep `frequency = "semimonthly"` and **reuse** the existing `pay_date_rule = "days_after_period_end"` with `pay_date_offset_days` (default `0`, standard range `0..7`, super-admin payday exception up to `31`).

Add three nullable `integer` columns to `company_pay_schedules`:

| Column | Type | Allowed values when `period_rule = 'semimonthly_nth_weekdays'` | Meaning |
|---|---|---|---|
| `semimonthly_weekday` | `integer` (nullable) | `0..6` (0 = Sunday .. 6 = Saturday; same encoding as `period_start_weekday` and `CompanyWorkweek#starts_on_weekday`) | The nominal payday weekday |
| `semimonthly_first_ordinal` | `integer` (nullable) | `1` or `2` | First payday occurrence in each calendar month (`1` = 1st, `2` = 2nd) |
| `semimonthly_second_ordinal` | `integer` (nullable) | `3`, `4`, or `-1` (`-1` = last) | Second payday occurrence in each calendar month (`3` = 3rd, `4` = 4th, `-1` = last) |

#### Why nominal-payday anchored (instead of period-end anchored or a new `pay_date_rule`)
- **Guarantees two nominal paydays in every calendar month even when lag > 0:** Under this model, `(semimonthly_weekday, semimonthly_first_ordinal, semimonthly_second_ordinal)` defines the two **nominal paydays** of each calendar month, and **`period_end = nominal_payday - pay_date_offset_days`**.
  - When `pay_date_offset_days = 0`: `period_end == nominal_payday` (e.g. 2nd and 4th Wednesday).
  - When `pay_date_offset_days = 5` (e.g. paid 2nd and 4th Friday, 5 days after Sunday period end): `nominal_payday` is still the 2nd and 4th Friday of every month; `period_end` is 5 days earlier (Sunday). Anchoring on period end instead would cause a 4th Sunday on Feb 28 + 5 days to spill into March 5, leaving February with 1 payday and March with 3.
- **Reuses every `days_after_period_end` caller untouched:** Because `period_end = nominal_payday - offset`, `CompanyPaySchedule#scheduled_pay_date_for(period_end)` (`company_pay_schedule.rb:74`) is still simply `period_end + pay_date_offset_days.days`, returning the exact `nominal_payday`. `manual_dates?`, `payday_exception?`, `PaydayRule::Decider`, `PaydayRule::PayPeriodGuard`, `OverridesReport#payday`, `RemittanceEstimateReadiness`, and `PayScheduleSettings.tsx`'s `<PaydayCalendarCard>` gate all work without adding a new `pay_date_rule` branch.
- **No overload of `period_start_weekday`:** `period_start_weekday` means the weekday a weekly/biweekly period *starts* on. For a lag-0 Wednesday payday, the period *ends* on Wednesday and *starts* on Thursday. Dedicated columns avoid off-by-one confusion across model, SQL constraints, and UI.

#### Why the five allowed ordinal pairs
Every Gregorian calendar month (28–31 days) has either 4 or 5 occurrences of every weekday. Requiring `semimonthly_first_ordinal IN (1, 2)`, `semimonthly_second_ordinal IN (3, 4, -1)`, and `(semimonthly_second_ordinal = -1 OR semimonthly_second_ordinal >= semimonthly_first_ordinal + 2)` yields exactly five pairs, all at least 2 weeks apart inside each month:

| Pair `(first, second)` | Plain label | Intra-month gap | Cross-month gap | Resulting period lengths (verified 2025–2045) |
|---|---|---|---|---|
| `(1, 3)` | 1st and 3rd | 14 days | 14 or 21 days | **14 or 21 days** |
| `(2, 4)` | 2nd and 4th | 14 days | 14 or 21 days | **14 or 21 days** |
| `(2, -1)` | 2nd and last | 14 or 21 days | 14 days | **14 or 21 days** |
| `(1, 4)` | 1st and 4th | 21 days | 7 or 14 days | **7, 14, or 21 days** |
| `(1, -1)` | 1st and last | 21 or 28 days | 7 days | **7, 21, or 28 days** |

Rejecting adjacent pairs like `(1, 2)`, `(2, 3)`, `(3, 4)`, or `(3, -1)` prevents misconfigurations with 7-day/28-day lopsided months and guarantees two nominal paydays in the same month can never collide even after a 3-day bank holiday shift.

### 2.2 Schema migrations & RLS impact

- **No new table.** `company_pay_schedules` is already registered in `api/lib/rls_tables.rb:14` under the `company_isolation` RLS policy (`api/db/rls_policies.sql:136`). Adding three nullable integer columns requires **zero RLS changes**.
- **Existing rows untouched:** All existing rows have `period_rule <> 'semimonthly_nth_weekdays'` and `NULL` in all three new columns. No backfill is needed.
- **Two-step safe migration pattern** (matching `20261208200100`/`20261208200200` for minimal lock duration):
  1. **Migration 1 (expand + `NOT VALID` constraints):**
     - `SET LOCAL lock_timeout = '5s'`
     - `add_column :company_pay_schedules, :semimonthly_weekday, :integer`
     - `add_column :company_pay_schedules, :semimonthly_first_ordinal, :integer`
     - `add_column :company_pay_schedules, :semimonthly_second_ordinal, :integer`
     - Replace `company_pay_schedules_period_rule_check` with `period_rule IN ('manual', 'weekly', 'biweekly', 'semimonthly', 'semimonthly_nth_weekdays')` (`validate: false`).
     - Add `company_pay_schedules_semimonthly_weekday_check` (`validate: false`):
       ```sql
       semimonthly_weekday IS NULL OR (semimonthly_weekday >= 0 AND semimonthly_weekday <= 6)
       ```
     - Add `company_pay_schedules_semimonthly_ordinals_check` (`validate: false`):
       ```sql
       (semimonthly_first_ordinal IS NULL AND semimonthly_second_ordinal IS NULL) OR (
         semimonthly_first_ordinal IN (1, 2)
         AND semimonthly_second_ordinal IN (3, 4, -1)
         AND (semimonthly_second_ordinal = -1 OR semimonthly_second_ordinal >= semimonthly_first_ordinal + 2)
       )
       ```
     - Add `company_pay_schedules_semimonthly_nth_weekdays_check` (`validate: false`):
       ```sql
       (
         period_rule <> 'semimonthly_nth_weekdays'
         AND semimonthly_weekday IS NULL
         AND semimonthly_first_ordinal IS NULL
         AND semimonthly_second_ordinal IS NULL
       ) OR (
         period_rule = 'semimonthly_nth_weekdays'
         AND frequency = 'semimonthly'
         AND pay_date_rule = 'days_after_period_end'
         AND pay_date_offset_days IS NOT NULL
         AND semimonthly_weekday IS NOT NULL
         AND semimonthly_first_ordinal IS NOT NULL
         AND semimonthly_second_ordinal IS NOT NULL
         AND period_start_weekday IS NULL
         AND period_anchor_date IS NULL
       )
       ```
     - **`down` migration:** Run `SET LOCAL lock_timeout = '5s'` and `SET LOCAL row_security = off` (matching `20261208200100:26`, because `company_pay_schedules` has RLS enabled), and fail with `ActiveRecord::IrreversibleMigration` if any `company_pay_schedules` row has `period_rule = 'semimonthly_nth_weekdays'` (matching `20261003030000_add_fixed_semimonthly_paydays.rb:15`). When none exists, drop the three new constraints and three new columns and restore the original 4-value `company_pay_schedules_period_rule_check`.
  2. **Migration 2 (validate):** `validate_check_constraint` for each of the four constraints (takes `SHARE UPDATE EXCLUSIVE`, non-blocking for reads/writes).

### 2.3 ActiveRecord validations (`api/app/models/company_pay_schedule.rb`)

Mirror every DB constraint in Ruby with plain error messages:
- `PERIOD_RULES = %w[manual weekly biweekly semimonthly semimonthly_nth_weekdays].freeze`
- `SEMIMONTHLY_FIRST_ORDINALS = [ 1, 2 ].freeze`
- `SEMIMONTHLY_SECOND_ORDINALS = [ 3, 4, -1 ].freeze`
- `validates :semimonthly_weekday, inclusion: { in: 0..6 }, allow_nil: true`
- `validates :semimonthly_first_ordinal, inclusion: { in: SEMIMONTHLY_FIRST_ORDINALS }, allow_nil: true`
- `validates :semimonthly_second_ordinal, inclusion: { in: SEMIMONTHLY_SECOND_ORDINALS }, allow_nil: true`
- Custom validation `semimonthly_nth_weekdays_configuration`:
  - When `period_rule == "semimonthly_nth_weekdays"`:
    - `frequency` must be `"semimonthly"`.
    - `pay_date_rule` must be `"days_after_period_end"` and `pay_date_offset_days` present.
    - `semimonthly_weekday`, `semimonthly_first_ordinal`, `semimonthly_second_ordinal` must be present.
    - `semimonthly_second_ordinal == -1 || semimonthly_second_ordinal >= semimonthly_first_ordinal + 2`.
    - `period_start_weekday` and `period_anchor_date` must be `nil` (cleared automatically in UI/controller when switching rules).
  - When `period_rule != "semimonthly_nth_weekdays"`:
    - `semimonthly_weekday`, `semimonthly_first_ordinal`, `semimonthly_second_ordinal` must all be `nil`.

---

## 3. Configurability, Permissions, Versioning & UI Copy

### 3.1 Permissions: who edits the schedule vs. who runs payroll

| Action | Required capability (`api/app/policies/staff_role_policy.rb`) | Cornerstone admin / manager | Client office operator (`accountant`, no `client_management`) |
|---|---|---|---|
| View Pay Schedule & Workweek (`show`, `payday_calendar`, `payday_proposal`) | `payroll_operations` (`:17`) | Allowed | **Allowed (read-only)** |
| Confirm or edit Pay Schedule & Workweek (`update`) | `manage_client_configuration` (`:30, :285`) | **Allowed** | **Denied** (read-only banner at `PayScheduleSettings.tsx:312`) |
| Turn on/off `payroll.loan_deduction_schedules` | `manage_organization` (`:44, :236`) | **Allowed** (admin+) | **Denied** |
| Approve >7-day payday exception | `super_admin?` (`company_pay_schedule.rb:118`) | Super admin only | **Denied** |
| Create, calculate, approve, commit pay periods | `payroll_operations` (`:17`) | Allowed | **Allowed** |
| Record / activate Prior-Provider History | `payroll_operations` (`:169`) | Allowed | **Allowed** |
| Answer a rare scheduled-loan run decision | `manage_loan_schedule_exceptions` (`:28`) | Allowed (admin+) | **Allowed** (designed so normal months never ask) |

**Permission decision (confirmed by Leon):** Keep `pay_schedule_settings#update` (and `payday.non_business_day_rule` via `OperatingProfileCatalog:512`) on `:manage_client_configuration`. A client's office staffer on a plain `accountant` login should not accidentally alter effective-dated pay-schedule rules, holiday rules, or workweek boundaries. Cornerstone admins/managers set up and update every schedule setting when the client asks for a change, and confirm the schedule before turning on scheduled loan deductions. The office staffer sees the confirmed schedule read-only in Settings and runs everyday payroll without needing to touch Settings.

### 3.2 Full admin configurability & current screen/setting inventory

Every setting a Cornerstone admin needs to configure initially—or update later with **zero code changes**—sits on the **Pay Schedule & Workweek** screen (`web/src/pages/PayScheduleSettings.tsx`) and is effective-date versioned together on the same `effective_on`:

| Setting | Backing storage & column/key | Existing screen today | Revision 2 behavior on Pay Schedule & Workweek |
|---|---|---|---|
| **Payday weekday** | `company_pay_schedules.semimonthly_weekday` (new, `0..6`) | None (new) | Editable dropdown on **Pay Schedule & Workweek**, versioned by `CompanyPayScheduleChangeService`. |
| **The two occurrences** | `company_pay_schedules.semimonthly_first_ordinal` (`1, 2`) & `semimonthly_second_ordinal` (`3, 4, -1`) (new) | None (new) | Two editable dropdowns (2nd filtered to valid pairs) on **Pay Schedule & Workweek**, versioned by `CompanyPayScheduleChangeService`. |
| **Days after the period ends** | `company_pay_schedules.pay_date_offset_days` (existing) | **Pay Schedule & Workweek** (`PayScheduleSettings.tsx:337`) | Editable numeric input (`0..7`, or `8..31` super-admin exception), defaults to `0` for `semimonthly_nth_weekdays` (unless AIRE is connected). |
| **Effective date** | `effective_on` on `company_pay_schedules`, `company_workweeks`, and (when holiday rule changes) `client_operating_profiles` | **Pay Schedule & Workweek** (`PayScheduleSettings.tsx:315`) | Single shared date picker versioning the schedule, legal workweek, and holiday rule together. |
| **Holiday rule** | `client_operating_profiles.options["payday"]["non_business_day_rule"]` (existing; `OperatingProfileCatalog:505`, `PaydayRule::RULE_SETTING`) | **How this client runs → Paydays** (`/app/client-operating-profile`, `ClientOperatingProfile.tsx:60`); shown **read-only** on Pay Schedule & Workweek (`PaydayCalendarCard.tsx:55-56`) | **Surfaced directly as an editable selector on Pay Schedule & Workweek** (preserving `ClientOperatingProfile` as single source of truth — no duplicate column on `company_pay_schedules`), versioned on the same `effective_on` via `ClientOperatingProfiles::UpdateService`, plus a clear link to **How this client runs → Paydays** for bank-closure calendar (`fed_and_guam`/`fed_only`) and firm-default inheritance. |
| **Legal overtime workweek start day** | `company_workweeks.starts_on_weekday` (existing) | **Pay Schedule & Workweek** (`PayScheduleSettings.tsx:368`) | Editable weekday dropdown, versioned by `CompanyPayScheduleChangeService` on the same `effective_on`. |

#### Detailed controls & notices in `web/src/pages/PayScheduleSettings.tsx`
Under **Payroll cadence**:
- **Period boundary rule** adds option: `"Twice a month on set weekdays"` (`semimonthly_nth_weekdays`).
- Selecting `"Twice a month on set weekdays"`:
  - Automatically sets **Pay frequency** to `Semimonthly` (and locks or hints that this rule is semimonthly) and **Pay-date rule** to `Days after period ends` (defaulting `pay_date_offset_days` to `0` unless AIRE is connected, and clearing `period_start_weekday` and `period_anchor_date`).
  - Reveals three compact controls:
    1. **Payday weekday:** Sunday–Saturday (`0..6`, default Wednesday = `3`; if Saturday or Sunday is picked, show a short inline note: *"Weekend paydays move under this client's holiday rule unless 'Keep the scheduled date' is selected."*).
    2. **First payday of the month:** `1st` (`1`) or `2nd` (`2`).
    3. **Second payday of the month:** dynamically filtered to valid choices for the selected first payday (`3rd`, `4th`, `Last` when first = `1st`; `4th`, `Last` when first = `2nd`), so invalid combinations cannot be chosen.
  - Keeps **Days after period end** editable (`0` = paid on the period end; `1–7` for standard lag; `8–31` super-admin exception), **Effective date**, **Time-tracking lock**, **Legal overtime workweek**, and **Confirmation source / notes** working as today.
  - **Holiday rule (`payday.non_business_day_rule`) surfaced & preselected for lag 0 (Change 1):**
    - Show a **Holiday rule** selector (all four `PaydayRule::RULES`, plain labels) right beneath **Days after period end** whenever `pay_date_rule !== 'manual'`, along with a direct link to **How this client runs → Paydays** (`/app/client-operating-profile`) for bank-closure calendar and firm-default provenance.
    - When an admin selects `semimonthly_nth_weekdays` with `pay_date_offset_days === 0` (and has not manually picked another rule in this edit), **preselect `next_business_day`** and display plain text: *"If a payday falls on a bank holiday, pay the next business day."* The admin can still change it to any of the four rules at confirmation or on any future edit.
  - **Lag-0 connected time-tracking note (Change 2):**
    - When `pay_date_rule === 'days_after_period_end'` and `pay_date_offset_days === 0`, show a short plain note under **Days after period end**: *"Connected time-tracking calendar sync requires payday to be at least 1 day after the period ends. If a calendar-capable time-tracking source is turned on for a lag-0 schedule, Cornerstone will refuse to publish the calendar with the contract message (`The scheduled payday must follow the work period`) rather than failing silently."*
    - Note on codebase distinction: `TimeTracking::PayrollCalendarContract` (`api/app/services/time_tracking/payroll_calendar_contract.rb:45`) governs connected calendar-capable `TimeTrackingSource` integrations (`payroll_calendar_v2` via `TimeTracking::Connector#calendar_contract` and `AirePayrollCalendar::Presenter`/`Publisher`, rendered in `AirePayrollCalendarCard.tsx:212-217`), whereas Cornerstone's demo-only `timekeeping.phone_clock` does not use `PayrollCalendarContract`.
  - **Prior-provider history gate notice (Change 4):**
    - `PayScheduleSettingsController#payload` includes the dates of any non-retired, uncommitted `calculated` regular pay periods (`status: "calculated"`, `committed_at: nil`, `parallel_run: false`, `test_workspace_role: nil`).
    - Whenever at least one such run has `end_date < form.effective_on` (or `pay_date < form.effective_on`), show a prominent non-blocking notice right in the confirm flow with a link to `/companies/${activeCompanyId}/prior-provider-history`:
      > *"Older history entries are still open. Record them as prior-provider history before the first live payroll."*
  - Shows a **plain live preview** right beneath the selectors (computed from the selected weekday, ordinals, and offset):
    > *"Paid on the 2nd and 4th Wednesday of each month (24 paydays/year). Periods run Thursday through Wednesday (14 or 21 days). Next two: Wed Dec 9, 2026 (Nov 26 – Dec 9) and Wed Dec 23, 2026 (Dec 10 – Dec 23)."*

### 3.3 Versioning & effective date rules (`CompanyPayScheduleChangeService` + `ClientOperatingProfiles::UpdateService`)

- **Schedule & workweek versioning:** `CompanyPayScheduleChangeService` (`api/app/services/company_pay_schedule_change_service.rb:9-98`) closes the current open schedule (`ends_on = effective_on - 1.day`) and inserts a new `operator_confirmed` / `confirmed` row with the new weekday/ordinals/offset. Prior committed payroll runs keep their pinned `company_pay_schedule_id` and are never recalculated.
- **Unified holiday-rule versioning (single source of truth in `ClientOperatingProfile`):**
  - `PayScheduleSettingsController#payload` returns `payday_rule` (`{ rule, rule_label, calendar }`) plus `operating_profile_lock_version` (the latest `ClientOperatingProfile#lock_version`, or `0` if none exists yet).
  - `PayScheduleSettingsController#update` accepts optional `payday_non_business_day_rule` and `operating_profile_lock_version`.
  - If `payday_non_business_day_rule` is submitted and differs from the company's effective rule on `effective_on` (`PaydayRule.settings_for(company, on: effective_on).first`), `CompanyPayScheduleChangeService` updates `ClientOperatingProfile` atomically inside the same transaction via `ClientOperatingProfiles::UpdateService.new(company:, actor:, effective_on: effective_on.iso8601, changes: { PaydayRule::RULE_SETTING => rule }, reason: schedule.notes, lock_version: operating_profile_lock_version).call`:
    - **Lock-ordering safety:** `CompanyPayScheduleChangeService` passes `organization_lock: "FOR SHARE"` (instead of the default `"FOR KEY SHARE"`) to `ModuleSwitch.with_open_locks` (`api/app/services/module_switch.rb:233`) whenever a holiday-rule update is included, matching `ClientOperatingProfiles::UpdateService:54` (`OrganizationLock.acquire!(..., mode: "FOR SHARE")`) and preventing `OrganizationLock::NestedUpgradeError`.
    - **Draft-period gate relaxation for `payday.non_business_day_rule`-only edits:** Today, `ClientOperatingProfiles::EffectiveDates#date_error` (`api/app/services/client_operating_profiles/effective_dates.rb:65-68`) requires an existing `draft` pay period starting on `effective_on` for every operating-profile change—even though `PlatformConfigCatalog` (`api/app/services/platform_config_catalog.rb:46-55`) already marks `payday.non_business_day_rule` as `pay_calc: false` because changing it never alters stored pay dates on existing periods. Allow a `payday.non_business_day_rule`-only change without a pre-existing draft pay period on `effective_on` (while **still** blocking overlap with `calculated`/`approved`/`committed`/`retired_history` periods and enforcing `effective_on > latest.effective_on` / amendment / baseline-collision rules). That lets an admin confirm the schedule and set `next_business_day` together before creating the first live draft pay period, overrides any legacy `companies.payday_rule_baseline = "no_shift"` from `effective_on` onward, preserves pre-`effective_on` history untouched, and keeps `operating_profiles:parity` replay intact.
    - When `payday_non_business_day_rule` is omitted or matches the already-effective rule on `effective_on`, no `ClientOperatingProfile` version is created (zero noise for existing callers).
- **Important effective-date rule for periods that cross a month boundary:** Because `PayPeriod#assign_schedule_foundation` (`pay_period.rb:836`), `PayPeriodGuard` (`pay_period_guard.rb:97`), and `PayrollSubmissions::Catalog` (`catalog.rb:71`) look up the schedule on **`period.start_date`**, the `effective_on` date when starting live payroll or changing the rule must be **on or before the first live period's `start_date`** (for example, `2026-12-24` for a Jan 13, 2027 period covering `2026-12-24..2027-01-13`, or `2026-12-10` for a Dec 23, 2026 period covering `2026-12-10..2026-12-23`).
- Help text under **Effective date** when `semimonthly_nth_weekdays` is selected:
  > *"Use the first day of the pay period where this schedule starts (for example, the day after the last prior payday)."*

### 3.4 Handling a one-off date (history vs. live)

- **Historical one-off dates (e.g., an earlier prior-provider run paid on the 1st Wednesday instead of the 2nd):** Treat as history, not a schedule rule. Prior-provider runs are converted to `retired_history` via **Prior-provider history** before live payroll starts (see §4.5).
- **Live one-off date after go-live (e.g., client pays one run a week early by choice):**
  - Unlike legacy `semimonthly_15th_and_month_end`, `PayPeriod` does **not** reject off-grid dates on `semimonthly_nth_weekdays` (`pay_period.rb:986` remains scoped to `semimonthly_15th_and_month_end` only). The operator can still type a one-off start/end/pay date in **New Pay Period** or **Edit Pay Period**.
  - Once created, **recorded runs win** in `PaydayRule.year_calendar` (`payday_rule.rb:198-218`): the saved run appears with `status: "recorded"` and its actual `pay_date`, suppressing any projected period whose `end_date` falls inside the saved run (`payday_rule.rb:205`).
  - If the one-off run is in a month with scheduled loans enabled, `LoanSchedules::MonthPaydays` checks whether the one-off run is off-grid (`month_paydays.rb:120`) and asks a single plain question only for that off-grid run—never for normal on-grid months.

### 3.5 Plain-language UI copy (short, non-technical)

Every string visible to the client's office operator must avoid jargon ("ordinal", "cadence", "anchor", "period boundary rule", "offset"):

| Screen | Copy |
|---|---|
| `PayScheduleSettings.tsx` — Period boundary rule option | `Twice a month on set weekdays` |
| `PayScheduleSettings.tsx` — Field labels | `Payday weekday`, `First payday of the month`, `Second payday of the month`, `Days after period ends` (helper: `Enter 0 if payday is the last day of the pay period.`), `If a payday falls on a bank holiday` |
| `PayScheduleSettings.tsx` — Lag-0 holiday default note | `If a payday falls on a bank holiday, pay the next business day.` (with link to **How this client runs → Paydays** for bank-closure calendar and firm defaults) |
| `PayScheduleSettings.tsx` — Lag-0 connected time-tracking note | `Connected time-tracking calendar sync requires payday to be at least 1 day after the period ends.` |
| `PayScheduleSettings.tsx` — Open prior-provider history gate notice | `Older history entries are still open. Record them as prior-provider history before the first live payroll.` (with link to **Prior-provider history**) |
| `PayScheduleSettings.tsx` — Read-only summary for `accountant` | `Twice a month: 2nd and 4th Wednesday, paid on the last day of the period (24 paydays/year).` |
| `PayPeriods.tsx` — New Pay Period schedule banner (`scheduleContext`) | Normal: `Dates filled from your schedule (2nd & 4th Wednesday).` Holiday shift: `Dates filled from your schedule. Pay date moved for a bank holiday — check Pay Date below.` |
| `PaydayRuleNotice.tsx` — Lag-0 holiday `needs_decision` | Existing plain message from `PaydayRule::Decider` (e.g., *"Wed Nov 11, 2026 is Veterans Day, a bank holiday. The previous business day, Tue Nov 10, 2026, is on or before the period end (Wed Nov 11, 2026). The next business day is Thu Nov 12, 2026, 1 day after the period ended. Proposed: Thu Nov 12, 2026. Confirm this pay date to use it."*) |
| `CompanyModules.tsx:288` — Remittance readiness line | When `pay_date_offset_days === 0`: `paid on period end` (instead of `payday 0 days after period end`). |

---

## 4. Period Derivation, Calendar Invariants & Edge Cases

### 4.1 Pure calendar algorithm (`PaySchedule::NthWeekdayCalendar` PORO)

Extract a small, stateless domain helper `PaySchedule::NthWeekdayCalendar` (no DB queries) used by `CompanyPaySchedule`, `PaydayRule`, `PayrollSubmissions::Catalog`, `TimeTracking::PayrollCalendarContract`, and `PayScheduleSettingsController`:

```ruby
# 1. Resolve one occurrence in (year, month):
#    ord in 1..4  -> Date.new(year, month, 1) + ((wday - first.wday) % 7) + (ord - 1) * 7
#    ord == -1    -> last = Date.new(year, month, -1); last - ((last.wday - wday) % 7)
#
# 2. Two nominal paydays for (year, month):
#    [ resolve(year, month, wday, first_ord), resolve(year, month, wday, second_ord) ]
#
# 3. Period end for each nominal payday:
#    period_end = nominal_payday - offset_days
#
# 4. Period start for a given on-grid period_end:
#    nominal = period_end + offset_days
#    d1, d2  = nominal_paydays(nominal.year, nominal.month)
#    prev_nominal =
#      if nominal == d2      then d1
#      elsif nominal == d1   then resolve(nominal.prev_month.year, nominal.prev_month.month, wday, second_ord)
#      else return nil # off-grid
#      end
#    period_start = (prev_nominal - offset_days) + 1
#
# 5. Period ends in (from..to):
#    Scan calendar months from (from + offset_days).beginning_of_month
#    through (to + offset_days).beginning_of_month;
#    emit (nominal - offset_days) for both occurrences, filtered to from..to.
#
# 6. Period containing an arbitrary date `ref`:
#    Scan months (ref + offset_days).prev_month .. (ref + offset_days).next_month;
#    find the unique [start_date, end_date] where start_date <= ref && ref <= end_date.
```

### 4.2 Mathematical guarantees (verified across 2025–2045, all 7 weekdays, all 5 pairs)

1. **Always exactly 2 nominal paydays per calendar month (24/year):** Every Gregorian month has 4 or 5 occurrences of each weekday; `first_ordinal ∈ {1, 2}` and `second_ordinal ∈ {3, 4, -1}` with gap ≥ 2 weeks always resolve to two strictly ordered dates inside the same calendar month.
2. **Continuous, non-overlapping partition of the calendar:** For every consecutive pair of periods $P_i, P_{i+1}$, $P_{i+1}.\text{start} = P_i.\text{end} + 1$.
3. **Every period length is an exact multiple of 7 days:** Because every nominal payday shares weekday `w` and `offset` is constant within a schedule version, every `period_end` shares weekday `(w - offset) % 7` and every `period_start` shares weekday `(w - offset + 1) % 7`.
   - For `(1, 3)`, `(2, 4)`, and `(2, -1)`: every period is **14 or 21 days**.
   - For `(1, 4)`: **7, 14, or 21 days**.
   - For `(1, -1)`: **7, 21, or 28 days**.

### 4.3 Months with 5 weekdays & synthetic 2026–2027 worked table

For **2nd & 4th Wednesday, offset 0** (`semimonthly_weekday: 3, first: 2, second: 4, pay_date_offset_days: 0`):
- In 2026, four months have 5 Wednesdays: **April** (1, 8, 15, 22, **29**), **July** (1, 8, 15, 22, **29**), **September** (2, 9, 16, 23, **30**), and **December** (2, 9, 16, 23, **30**).
- The 5th Wednesday is **never** a payday. Instead, the following month's 1st period absorbs that extra week and runs **21 days**:
  - `2025-12-25..2026-01-14` (21d, after Dec 2025's 5th Wed Dec 31) → Jan 14; `2026-01-15..2026-01-28` (14d) → Jan 28
  - `2026-04-23..2026-05-13` (21d, after Apr 29) → May 13; `2026-05-14..2026-05-27` (14d) → May 27
  - `2026-07-23..2026-08-12` (21d, after Jul 29) → Aug 12; `2026-08-13..2026-08-26` (14d) → Aug 26
  - `2026-09-24..2026-10-14` (21d, after Sep 30) → Oct 14; `2026-10-15..2026-10-28` (14d) → Oct 28
  - `2026-11-26..2026-12-09` (14d) → Dec 9; `2026-12-10..2026-12-23` (14d) → Dec 23
  - `2026-12-24..2027-01-13` (21d, after Dec 30) → Jan 13, 2027; `2027-01-14..2027-01-27` (14d) → Jan 27, 2027

### 4.4 Holidays, weekends & December / year-end boundary

Checked against `BankingCalendar` (`api/app/services/banking_calendar.rb`) for `fed_and_guam` across 2026–2035, **2nd & 4th Wednesday** collides with a bank holiday only four times in ten years:
- **Wed Nov 11, 2026** (2nd Wed): Veterans Day (`prev = Tue Nov 10`, `next = Thu Nov 12`)
- **Wed Dec 8, 2027** (2nd Wed): Our Lady of Camarin Day (`prev = Tue Dec 7`, `next = Thu Dec 9`)
- **Wed Dec 25, 2030** (4th Wed): Christmas Day (`prev = Tue Dec 24`, `next = Thu Dec 26`)
- **Wed Dec 8, 2032** (2nd Wed): Our Lady of Camarin Day (`prev = Tue Dec 7`, `next = Thu Dec 9`)

#### Critical interaction: `pay_date_offset_days == 0` + `PaydayRule` (decided default: `next_business_day`)
`PayPeriod#pay_date_after_end_date` (`api/app/models/pay_period.rb:961-967`) requires `pay_date >= end_date`. Verified directly against `PaydayRule::Decider` (`api/app/services/payday_rule.rb:341-345, 410-416, 436-484`) and `BankingCalendar` (`api/app/services/banking_calendar.rb`):
- When `pay_date_offset_days == 0`, `scheduled_on == period_end`, so `floor_days = [days, 0].min = 0` (`payday_rule.rb:482`) and `floor_on == period_end` (`:452`).
- Any backward shift (`previous_on < period_end`) fails `previous_ok?` (`payday_rule.rb:410-412`) because paying Tuesday for a period ending Wednesday violates `pay_date >= end_date`.
- **Why `next_business_day` is lawful and the right default at lag 0:**
  - `next_rule` (`payday_rule.rb:341-345`) auto-shifts to `@next_on` only when `next_ok?` (`@next_on <= period_end + 7`, Guam's 7-day limit under 22 GCA § 3201) **and** `same_year?(@next_on)` both hold.
  - On a mid-week holiday (e.g., Wed Nov 11, 2026 or Wed Dec 8, 2027), `@next_on` is 1 day after `period_end` (`status: "shifted"`, zero confirmation needed). Even across the longest weekend + holiday cluster in `BankingCalendar` (2025–2045), `@next_on - period_end` is at most 3–4 days, strictly within the 7-day Guam limit.
  - On a year-boundary holiday (e.g., Fri Dec 31, 2027 observed New Year's Day 2028 on a `(1, -1)`/`(2, -1)` Friday schedule), `same_year?(@next_on)` is `false`, so `next_rule` still safely drops to `needs_decision` with `year_change: true` and never moves wages across tax years silently.
- Behavior by `payday.non_business_day_rule` on a lag-0 holiday (e.g., Wed Dec 8, 2027):
  - **`next_business_day` (preselected default at lag 0):** auto-shifts cleanly to `Thu Dec 9` (`status: "shifted"`, 1 day after period end, zero confirmation needed).
  - `keep_in_calendar_year` or `previous_business_day`: returns `status: "needs_decision"`, proposes `Thu Dec 9`, and requires one checkbox confirmation when creating the run.
  - `no_shift`: keeps `Wed Dec 8` (`status: "kept"`, zero confirmation needed, though direct deposits do not settle on bank holidays; legacy companies predating `PaydayRule` default to `no_shift` via `company.payday_rule_baseline`, `payday_rule.rb:72-75`, until overridden via `ClientOperatingProfile`).
- With `pay_date_offset_days >= 1` (e.g., period ends Sunday, paid Wednesday, lag = 3), `previous_on` (Tuesday) is still after `period_end` (Sunday), so `keep_in_calendar_year` and `previous_business_day` auto-shift backward cleanly to Tuesday.

#### Year-boundary cases (December / January)
- **21-day period crossing Dec → Jan** (e.g. `2026-12-24..2027-01-13`, paid `2027-01-13`): `PaydayRule.year_calendar(schedule, 2027)` scans `window = 2026-11-01..2027-12-31` (`payday_rule.rb:196`). `period_end` is `2027-01-13`, inside `window`. Wages belong to 2027 by `pay_date` (Treas. Reg. § 31.3121(a)-2(a)). Even with `offset = 7` on a Jan 1 nominal payday (`period_end = Dec 25`), `period_end` is well inside the prior-year `Nov 1` scan start.
- **Last weekday of December on a holiday** (for `(1, -1)` or `(2, -1)` schedules, e.g., Fri Dec 31, 2027 = New Year's Day 2028 observed on `fed_and_guam`): `PaydayRule` never silently moves a payday across calendar years (`payday_rule.rb:5-7`). With lag ≥ 1, `keep_in_calendar_year` shifts backward to Thu Dec 30, 2027 (same year). With lag 0, `previous_on` (Dec 30) is before `period_end` (Dec 31) and `next_on` (Jan 3, 2028) crosses the year, so `PaydayRule` returns `needs_decision` with `year_change: true` and requires explicit confirmation.
- **1st weekday of January on New Year's Day** (for `(1, 3)` / `(1, 4)` / `(1, -1)` schedules, e.g. Mon Jan 1, 2029): `previous_on` is in 2028, so `keep_in_calendar_year` auto-shifts forward to Tue Jan 2, 2029 (`same_year?(next_on)` is true and 1 day after period end ≤ 7), keeping 24 paydays in 2029.
- **Scheduled loan deduction safety on holiday shifts:** On a 2nd & 4th weekday schedule, the 2nd occurrence is always day `8..14` and the 4th is always day `22..28` (and Feb 28 has no Fed/Guam holiday). Even a 1-day holiday shift on Nov 11 or Dec 8 stays well inside its own calendar month, so `LoanSchedules::MonthPaydays` has unambiguous candidates and **never** asks a `needs_review` question for that month.

### 4.5 First live month & interaction with prior-provider `calculated` history runs

A client onboarding from a prior provider may have native `pay_periods` rows entered as `status: "calculated"` (none committed, possibly missing months paid outside the system, and possibly containing one-off historical dates such as an off-grid 1st-Wednesday run). Here is how those runs interact with every calendar reader and how the design keeps the first live month clean with **zero `needs_review` storms**:

#### Path A — Required go-live gate: retire prior-provider history first (enforced in confirm flow & rollout)
Retiring pre-takeover `calculated` runs through **Prior-provider history** is the **go-live gate, not an optional suggestion**:
1. **Confirm-flow gate notice:** Whenever the company has non-retired, uncommitted `calculated` regular runs before `effective_on`, **Pay Schedule & Workweek** displays a plain notice linking directly to **Prior-provider history**: *"Older history entries are still open. Record them as prior-provider history before the first live payroll."*
2. **Retire prior-provider history first (`docs/PRIOR_PROVIDER_HISTORY.md`):**
   - Staff converts the pre-takeover `calculated` runs (plus any missing historical periods) via **Prior-provider history → Record history** and **Turn on year-to-date**.
   - `PriorProviderHistory::Conversion` (`api/app/services/prior_provider_history/conversion.rb:65`) sets those source runs to `status = "retired_history"`.
   - Both `PaydayRule#recorded_periods` (`api/app/services/payday_rule.rb:267`) and `LoanSchedules::MonthPaydays.recorded_runs` (`origin/feat/loan-schedules-pr2-calc:api/app/services/loan_schedules/month_paydays.rb:75`) **already filter `.where.not(status: "retired_history")`**. Once retired, historical runs—including any off-grid dates like Oct 7—are completely invisible to `year_calendar` and `MonthPaydays`.
3. **Confirm the new schedule with `effective_on` = the first live period's `start_date`:**
   - Because this is the company's first `CompanyPaySchedule` row (`first_row = true` in `MonthPaydays#merged_segment`), two clean cases cover every possible go-live date:
     - **Full first live month** (e.g., first live run is Jan 13, 2027 covering `2026-12-24..2027-01-13`, with `effective_on = 2026-12-24`):
       - `PayPeriod#assign_schedule_foundation` (`pay_period.rb:836`) binds the schedule on `start_date = 2026-12-24`.
       - `MonthPaydays` for Jan 2027 sees `window_begin = 2026-12-25` (`@month - 7`). Since `segment[:begins_on] (2026-12-24) <= window_begin (2026-12-25)`, `segment_problem` returns `nil` immediately (`month_paydays.rb:164`).
       - Jan 13 is `not_scheduled` (position 1); Jan 27 is `scheduled` (position 2). **Zero questions.**
     - **Mid-month first live run** (e.g., 1st payday of the month was paid by the prior provider and retired; first live run is the 2nd payday, e.g. Dec 23 covering `2026-12-10..2026-12-23`, with `effective_on = 2026-12-10`):
       - `PayPeriod#assign_schedule_foundation` binds the schedule on `start_date = 2026-12-10`.
       - `MonthPaydays` for Dec 2026 sees `segment[:begins_on] (2026-12-10) > window_begin (2026-11-24)`, `first_row = true`, and no off-grid non-retired runs → `segment_problem` returns `:first_row` (`month_paydays.rb:174`).
       - Line 103 (`month_paydays.rb:103`) drops the uncreated pre-`effective_on` projected row (Dec 9), leaving Dec 23 as the sole live payday of December → **`scheduled` (position 1, sole payday rule). Zero questions.**

#### Path B — Defense-in-depth if unretired `calculated` runs still exist during transition or preview
Even though Path A is the required go-live gate, unretired `calculated` runs may sit in the database while an admin previews the schedule or transitions a company:
1. **`CompanyPayScheduleChangeService#validate_workweek_periods!` (`company_pay_schedule_change_service.rb:50, 191`):** Refuses backdating `effective_on` before `today` over any non-draft (`calculated`, `approved`, `committed`, or `retired_history`) period. Setting `effective_on` to the first live period's `start_date` (which is after the last history period's `end_date`) succeeds cleanly without touching any history run.
2. **`PaydayRule.year_calendar` (`payday_rule.rb:198-218, 262-268`):** `recorded_periods` includes non-retired `calculated` runs. Before retirement, those historical runs render as `status: "recorded"` in the calendar preview (an off-grid run like `Sep 24..Oct 7` renders as its own recorded row; an adjacent run like `Oct 8..Oct 28` suppresses the projected `Oct 14` row at line 205; missing months like Nov show projected dates). That is read-only and non-blocking.
3. **`LoanSchedules::RunContext#missed_entries` (`origin/feat/loan-schedules-pr2-calc:run_context.rb:246`):** Queries only `pay_periods.status = 'committed'`. Uncommitted `calculated` history runs **never** create missed-month blockers or `already_recorded` blockers (`employee_loan_schedule_entries` are only written on commit).
4. **Targeted narrowing in `LoanSchedules::MonthPaydays#segment_problem` (`month_paydays.rb:170-172`, landing in PR 1 off `main` after #1128 merges):**
   Today, `segment_problem` checks:
   ```ruby
   off_grid = recorded_runs.any? do |run|
     run.start_date < g && run.end_date >= window_begin && !run_on_grid?(run, grid, schedule)
   end
   ```
   **Bug exposed by off-grid history:** If an unretired `calculated` history run from the prior month ended inside `[window_begin, g)` with an off-grid `start_date` (for example, `2026-10-08..2026-10-28`, paid `2026-10-28`, when going live in November with `g = 2026-10-29` and `window_begin = 2026-10-25`), `run_on_grid?` is `false` because `start_date` is `Oct 8` instead of `Oct 15`—even though `run.pay_date` is `Oct 28` (not in November!) and `run.end_date < g` (does not overlap November's first period!). That falsely returns `"recorded_run_off_new_schedule"` and causes a `needs_review` storm on every run in the first live month.
   **Fix:** Narrow `off_grid` to runs that can actually affect `@month`:
   ```ruby
   off_grid = recorded_runs.any? do |run|
     run.start_date < g && run.end_date >= window_begin &&
       (in_month?(run.pay_date) || run.end_date >= g) &&
       !run_on_grid?(run, grid, schedule)
   end
   ```
   A recorded run whose `pay_date` is outside `@month` and whose `end_date < g` cannot land in `@month` and cannot overlap any period starting at or after `g`. (If a run ended before `g` yet overlapped a projected period whose `period_start < g <= period_end`, `MonthPaydays#partially_overlapped` at `month_paydays.rb:125-128, 277-284` still catches it as `off_schedule_overlap`.) Meanwhile, any off-grid run paid **inside `@month`** (`in_month?(run.pay_date)`) or **straddling `g`** (`run.end_date >= g`) still triggers `recorded_run_off_new_schedule` as intended.

### 4.6 Industry comparison & FLSA overtime / workweek interplay

- **How other payroll systems handle this:** Gusto, ADP RUN, and QuickBooks Payroll do not ship a native "2nd & 4th `<weekday>`" semimonthly preset; standard semimonthly templates assume fixed calendar dates (1st/15th or 15th/month-end) and biweekly templates assume 26 paydays/year. Clients needing 24 weekday-anchored paydays in those tools must maintain custom per-year calendar tables by hand. Modeling `(weekday, first_ordinal, second_ordinal)` natively in `CompanyPaySchedule` avoids annual manual calendar maintenance.
- **FLSA 7-day workweek rule (29 CFR § 778.104):** Overtime is always computed per fixed 7-day `CompanyWorkweek`, never averaged across a 14-day or 21-day pay period.
  - Because every `semimonthly_nth_weekdays` period is an exact multiple of 7 days, if an employer's legal `CompanyWorkweek` starts on the period's start weekday (e.g., Thursday–Wednesday workweek for a Wednesday-ending period), every period contains 2 or 3 complete legal workweeks with zero split weeks.
  - If the employer's legal `CompanyWorkweek` starts on a different day (e.g., Sunday–Saturday), every period splits two workweeks—the same FLSA constraint as 1st–15th semimonthly.
  - **Intake policy in v1:** Cornerstone's universal hours workbook (`api/app/services/payroll_intake/universal_workbook/template.rb:18-35`) only has `Week 1 Hours` and `Week 2 Hours` columns (no `Week 3 Hours` for 21-day periods). Therefore, `semimonthly_nth_weekdays` keeps the existing `semimonthly` overtime intake policy (`source_reports` — hours submitted as Regular + Overtime), while relaxing `PayrollIntake::WorkweekEvidence` period-length validation so 14/21-day (or 7/14/21/28-day) periods are accepted instead of rejected by `SEMIMONTHLY_DAYS_RANGE = (13..16)`.

---

## 5. Consumer Inventory

### 5.1 Must change to understand `semimonthly_nth_weekdays`

| Area | File & lines | Required change |
|---|---|---|
| Pure calendar math | **New** `api/app/services/pay_schedule/nth_weekday_calendar.rb` | Stateless helper implementing §4.1 (`nominal_paydays_for_month`, `period_ends`, `period_start_for`, `period_containing`, `describe_rule`). |
| Schedule model | `api/app/models/company_pay_schedule.rb:5, 21, 45-51, 143-163` | Add `"semimonthly_nth_weekdays"` to `PERIOD_RULES`; add ordinal constants, `nth_weekday_schedule?`, and validations mirroring the DB `CHECK` constraints. `scheduled_pay_date_for` (`:74`) and `manual_dates?` (`:67`) need no change. |
| Payday rule & calendar | `api/app/services/payday_rule.rb:160-180, 279-285, 463` | Add `"semimonthly_nth_weekdays"` branch to `period_ends` (`:161`) and `period_start` (`:280`, plus `period_start_for` on Loan Schedules PR 2); include `"semimonthly_nth_weekdays"` in `previous_payday_lock_floor` allowlist (`:463`). |
| Loan schedules calendar | `api/app/services/loan_schedules/month_paydays.rb:16-19, 170-172` *(landed directly in PR 1 off `main` after #1128 merges)* | Add `semimonthly_weekday`, `semimonthly_first_ordinal`, `semimonthly_second_ordinal` to `PAYDAY_COLUMNS` (shared by `LoanSchedules::NextPayday.month_schedule` at `next_payday.rb:49`); narrow `segment_problem`'s `off_grid` check (`:170-172`) per §4.5. |
| Schedule change service | `api/app/services/company_pay_schedule_change_service.rb:9-98` | Accept optional `payday_non_business_day_rule` + `operating_profile_lock_version`; when the rule differs from `PaydayRule.settings_for(company, on: effective_on).first`, acquire `organization_lock: "FOR SHARE"` on `ModuleSwitch.with_open_locks` and delegate to `ClientOperatingProfiles::UpdateService` atomically in the same transaction on the same `effective_on`. |
| Operating profile effective dates | `api/app/services/client_operating_profiles/effective_dates.rb:58-75` | Allow a `payday.non_business_day_rule`-only change (already `pay_calc: false` in `PlatformConfigCatalog:46-55`) without requiring a pre-existing `draft` pay period starting on `effective_on`, while keeping all non-draft overlap and version-order guards intact. |
| Period derivation catalog | `api/app/services/payroll_submissions/catalog.rb:53-61, 246-264` | Add `"semimonthly_nth_weekdays"` to `derivable?` (`:56`) and `derived_ranges` (`:246`). Automatically covers `FirmPayrollRunBoardQuery`, `ClientDashboardSummary`, `PayrollReminderService#expected_firm_cycles`, `W4Timing`, and `next_firm_schedule`. |
| Non-firm-ops reminders | `api/app/services/payroll_reminder_service.rb:93-120, 204-228` | In `check_create_payroll`, when `company`'s active schedule has `period_rule == "semimonthly_nth_weekdays"`, compute the next expected cycle from the schedule (`Catalog#next_scheduled_entry`) instead of the hardcoded 1st–15th/16th–EOM fallback. |
| Intake period length | `api/app/services/payroll_intake/workweek_evidence.rb:7, 107-138` | When `pay_period.company_pay_schedule&.period_rule == "semimonthly_nth_weekdays"` (with `source_reports_overtime?`), accept valid weekday-schedule period lengths (`7, 14, 21, 28` days, or specifically on-grid / allowed for the pair) instead of rejecting >16 days. Classic `semimonthly` stays `13..16` days. |
| Connected time-tracking contract | `api/app/services/time_tracking/payroll_calendar_contract.rb:72-87` | Add `"semimonthly_nth_weekdays"` branch to `valid_dates?` (end date on-grid and start date equals `period_start_for`). Line 45 (`pay_date > end_date`, refusing lag 0 with `"The scheduled payday must follow the work period"`) stays intact and surfaces through `AirePayrollCalendar::Presenter`/`Publisher`. |
| Go-live setup transfer | `api/app/services/payroll_go_live_setup_transfer_service.rb:135-138` | Add `:semimonthly_weekday, :semimonthly_first_ordinal, :semimonthly_second_ordinal` to `copy_schedule!`'s `.slice(...)`. |
| Settings API controller | `api/app/controllers/api/v1/admin/pay_schedule_settings_controller.rb:78-81, 115-133, 169-175` | Permit & serialize the 3 new schedule columns plus optional `payday_non_business_day_rule` and `operating_profile_lock_version`; return `operating_profile_lock_version`, server-computed `suggested_period` (`start_date`, `end_date`, `pay_date`), and uncommitted non-retired `calculated` run dates (`open_calculated_history_runs`) for the confirm-flow prior-provider history gate notice. Rescue `ClientOperatingProfiles::UpdateService::Invalid` (`422`), `Forbidden` (`403`), and `Conflict` (`409`). |
| Frontend API types | `web/src/services/api.ts:5221-5244, 5342` | Extend `CompanyPayScheduleSetting`, `PayScheduleSettingsResponse`, and `payScheduleSettingsApi.update` with `'semimonthly_nth_weekdays'`, the 3 new fields, `payday_non_business_day_rule`, `operating_profile_lock_version`, `open_calculated_history_runs`, and optional `suggested_period`. |
| Pay Schedule Settings UI | `web/src/pages/PayScheduleSettings.tsx:28, 70, 186-261, 326-343` | Add `"Twice a month on set weekdays"` controls, live two-payday preview, editable **Holiday rule** selector (preselecting `next_business_day` at lag 0 with plain text + link to How this client runs → Paydays), lag-0 connected time-tracking refusal note, prior-provider history gate notice when uncommitted `calculated` runs precede `effective_on`, client validation, read-only plain summary for `accountant` viewers, and effective-date helper text. |
| New Pay Period defaults | `web/src/pages/PayPeriods.tsx:677-774` | Use `suggested_period` when `period_rule === 'semimonthly_nth_weekdays'` and run existing `paydayProposal` check; show short plain-language `scheduleContext`. |
| Remittance readiness copy | `web/src/pages/CompanyModules.tsx:288-291` | Render `"paid on period end"` when `pay_date_rule === 'days_after_period_end'` and `pay_date_offset_days === 0`. |

### 5.2 Verified to work automatically (no code changes needed)

- **Loan switch blocker:** `ModuleSwitch.loan_schedules_activation_blocker` (`api/app/services/module_switch.rb:67-68, 377-382`) checks `schedule&.confirmed? && !schedule.manual_dates?`.
- **Tax withholding periods-per-year (stays 24/yr):** `GuamTaxCalculatorV2::PAY_FREQUENCIES` (`api/app/services/guam_tax_calculator_v2.rb:16-21`), `GuamTaxCalculator::PAY_FREQUENCIES` (`api/app/services/guam_tax_calculator.rb:16-21`), `TaxTable` (`api/app/models/tax_table.rb:10`), `Company` (`api/app/models/company.rb:174`), and `Employee` (`api/app/models/employee.rb:192`) all key on `frequency == "semimonthly"` → **24 periods/year**.
- **Salary division & minimum-wage equivalent check:** `SalaryPayrollCalculator::PERIODS_PER_YEAR` (`api/app/services/salary_payroll_calculator.rb:16-21`) and `PayrollWageWarnings.salary_rate` (`api/app/services/payroll_wage_warnings.rb:19`) key on `"semimonthly"` → **24**.
- **Expected annual paydays:** `PaydayRule::EXPECTED_PAYDAYS_PER_YEAR` (`api/app/services/payday_rule.rb:38`) keys on `"semimonthly"` → **24**.
- **Payday guard, calendar card & notice:** `PaydayRule::PayPeriodGuard` (`api/app/services/payday_rule/pay_period_guard.rb:33-59`), `PaydayCalendarCard.tsx`, and `PaydayRuleNotice.tsx` consume `decide_for` / `year_calendar` directly.
- **Employee app next payday:** `EmployeeProfiles::NextPayday` (`api/app/services/employee_profiles/next_payday.rb:25-26`) checks `schedule&.confirmed? && !schedule.manual_dates?`.
- **Firm run board, client dashboard & W-4 timing:** `FirmPayrollRunBoardQuery` (`:223-232`), `ClientDashboardSummary` (`:28, :142`), and `W4Timing` (`:290, :336`) all flow through `PayrollSubmissions::Catalog`.
- **Firm operational deadlines:** `PayrollOperationalDeadlines.call` (`api/app/services/payroll_operational_deadlines.rb:53-106`) clamps deadlines to `[min(end_date, pay_date), pay_date]`; lag 0 clamps cleanly to `pay_date`.
- **Remittance estimates & overrides report:** `RemittanceEstimateReadiness` (`:65-71`), `RemittanceEstimateProjection` (`:44`), and `OverridesReport#payday` (`:201`) read `scheduled_pay_date_for`, `recorded_payday`, and `days_after_period_end`.
- **Workspace cloning & promotion sync:** `TestWorkspace::SetupCloner` (`:19-23, :276`), `MigrationPromotion::SetupSynchronizer` (`:35, :378`), and `MigrationPromotion::TargetFingerprint` (`:8, :54-61`) copy all columns automatically and fingerprint by `(COUNT(*), MAX(updated_at))`.
- **Quarterly & year-end tax reports (Form 941, Guam W-1/SW-2, Form 500, W-2GU/W-3SS, 1099-NEC, Payroll Register, YTD):** All aggregate by `pay_period.pay_date`, never by `period_rule`.

### 5.3 Must NOT change (existing clients & goldens byte-identical)

- **`AirePayrollCalendar::Contract` (`api/app/services/aire_payroll_calendar/contract.rb:87, 105, 222-256`) and `TimeTrackingSource` (`api/app/models/time_tracking_source.rb:96`):** Remain scoped to classic 1st–15th / 16th–EOM `period_rule == "semimonthly"`.
- **`PayPeriod#fixed_semimonthly_schedule_dates` (`api/app/models/pay_period.rb:979-996`):** Remains scoped to legacy `pay_date_rule == "semimonthly_15th_and_month_end"`.
- **Intake overtime policy & universal workbook template (`cornerstone_workbook.rb:99-111`, `effective_settings.rb:95-102`, `template.rb:227`, `extra_hours_policy.rb:58-71`):** Remain `source_reports` for semimonthly; no template column changes.
- **`PayrollCalculationContext` (`api/app/services/payroll_calculation_context.rb`):** Does not include `company_pay_schedules` columns in `paycheck_input_fingerprint` or `intake_setup_fingerprint`; switch-off and calculation goldens stay byte-identical.
- **All existing `manual`, `weekly`, `biweekly`, `semimonthly` (1st–15th/16th–EOM), and legacy `semimonthly_15th_and_month_end` schedules:** Keep `NULL` in all three new columns and execute unchanged branches.

---

## 6. Test Plan

All tests use synthetic companies and synthetic employees only (no real client names or production identifiers).

### 6.1 Unit & model / DB constraint specs (RSpec)
- **`PaySchedule::NthWeekdayCalendar` spec:**
  - Exhaustive invariant check across 2025–2045 for all 7 weekdays × all 5 allowed pairs (`[1,3]`, `[2,4]`, `[2,-1]`, `[1,4]`, `[1,-1]`): strictly 2 nominal paydays/month, 24/year, gap-free contiguous periods, all lengths exact multiples of 7.
  - Golden table matching a synthetic 2nd & 4th Wednesday lag-0 company across full 2026 & 2027 (verifying all four 2026 5-Wednesday months Apr/Jul/Sep/Dec produce 21-day following periods and never a 3rd payday; verifying `2026-12-24..2027-01-13` crosses year boundary cleanly).
  - Non-zero lag (`offset = 5`, 2nd & 4th Friday paid 5 days after Sunday period end): verifies `period_end = nominal - 5`, `scheduled_pay_date_for(period_end) == nominal`, and Dec → Jan boundary (`period_end` in Dec, `nominal` in Jan).
  - Off-grid `period_end` returns `nil` from `period_start_for`.
- **`CompanyPaySchedule` model + PostgreSQL `CHECK` constraint spec:**
  - Accepts all 5 valid ordinal pairs with `frequency = "semimonthly"` and `pay_date_rule = "days_after_period_end"`.
  - Rejects (both in ActiveRecord AND via direct SQL / `update_columns` against DB constraints): adjacent pairs (`[1,2]`, `[2,3]`, `[3,4]`, `[3,-1]`), invalid frequency (`biweekly`), `pay_date_rule = "manual"`, non-null ordinal columns on a `weekly`/`manual`/`semimonthly` row, non-null `period_start_weekday` or `period_anchor_date` on `semimonthly_nth_weekdays`.
- **Migration safety spec (Change 5):**
  - Assert that the replaced `company_pay_schedules_period_rule_check` still admits every existing value (`manual`, `weekly`, `biweekly`, `semimonthly`) as well as `semimonthly_nth_weekdays`, and rejects invalid values.
  - Assert that `down` raises `ActiveRecord::IrreversibleMigration` when a `semimonthly_nth_weekdays` row exists (with `SET LOCAL row_security = off`), leaving rows and constraints intact.
  - Assert that `down` succeeds cleanly when no `semimonthly_nth_weekdays` row exists, restoring the original 4-value `period_rule` CHECK and dropping the 3 columns and 3 new constraints.
- **`CompanyPayScheduleChangeService` & `ClientOperatingProfiles::EffectiveDates` spec (Change 1):**
  - Confirming a `semimonthly_nth_weekdays` lag-0 schedule together with `payday_non_business_day_rule: "next_business_day"` persists both the schedule and a new `ClientOperatingProfile` version on the same `effective_on` without requiring a pre-existing `draft` pay period, overrides a legacy `payday_rule_baseline = "no_shift"` from `effective_on` onward (keeping `no_shift` before `effective_on`), and raises no `OrganizationLock::NestedUpgradeError`.
  - Still rejects `effective_on` overlapping a `calculated`/`approved`/`committed`/`retired_history` period or a stale `operating_profile_lock_version` (rolling back the schedule save atomically).
  - Leaving `payday_non_business_day_rule` unchanged creates no extra `ClientOperatingProfile` version.
- **`PaydayRule` spec:**
  - `year_calendar` for synthetic 2nd & 4th Wednesday lag-0 company in 2026 & 2027: count = 24, zero count flags; **Nov 11, 2026** (Veterans Day) and **Dec 8, 2027** (Our Lady of Camarin Day) produce `shifted` to next day (1 day after period end, within 22 GCA § 3201) under `next_business_day`, `needs_decision` proposing next day under `keep_in_calendar_year`, and `kept` under `no_shift`.
  - Lag-3 holiday (e.g. Wed Nov 11, 2026 with Sunday Nov 8 period end) auto-shifts cleanly backward to Tue Nov 10 under `keep_in_calendar_year`.
  - Year-end Dec 31, 2027 (`(2, -1)` Friday) at lag 0 under `next_business_day` still drops to `needs_decision` (`year_change: true`, never silently crossing years); Jan 1, 2029 (`(1, 3)` Monday) auto-shifts forward to Tue Jan 2, 2029.
- **Consumer specs:**
  - `PayrollSubmissions::Catalog` (`derivable?`, `derived_ranges`, `next_scheduled_entry`, `scheduled_cycles`) including across 5-weekday months and year boundaries.
  - `PayrollReminderService` (`check_create_payroll` when `firm_ops` is off, and `expected_firm_cycles` when `firm_ops` is on).
  - `PayrollIntake::WorkweekEvidence`: accepts 14-day and 21-day `semimonthly_nth_weekdays` periods with `source_reports`; still rejects >16-day classic 1st–15th `semimonthly` periods.
  - `TimeTracking::PayrollCalendarContract` & `AirePayrollCalendar::Presenter` / `Publisher` (Change 2): accepts on-grid `semimonthly_nth_weekdays` with offset ≥ 1; rejects off-grid dates; for lag 0 with an active calendar-capable `TimeTrackingSource`, raises and surfaces `"The scheduled payday must follow the work period"` (`eligibility_code: "pay_date_invalid"`, `eligible: false`) with zero silent failure.
  - `PayrollGoLiveSetupTransferService`: copies the 3 new columns during setup transfer.
  - `AirePayrollCalendar::Contract`: continues rejecting `semimonthly_nth_weekdays` unchanged.
  - `GuamTaxCalculatorV2` & `SalaryPayrollCalculator`: confirm `semimonthly` stays 24 periods/year.

### 6.2 Loan-schedule & prior-provider history integration specs (RSpec)
Using a synthetic semimonthly company seeded with the exact 2026 2nd & 4th Wednesday dates (Jan 14 through Oct 28 including an off-grid Oct 7 `calculated` run, missing November, and Dec 9 `calculated` run):
1. **Before schedule confirmation:** `ModuleSwitch.loan_schedules_activation_blocker` blocks enabling `payroll.loan_deduction_schedules`.
2. **After confirming `semimonthly_nth_weekdays` (2nd & 4th Wednesday, lag 0):** blocker clears; module switch turns on cleanly.
3. **Canonical first live month (after retiring 2026 `calculated` runs to `retired_history`):**
   - Mid-month start (`effective_on = 2026-12-10`, first live run Dec 23): `MonthPaydays` returns `scheduled` with **zero `needs_review`**; scheduled loan deducts cleanly.
   - Full-month start (`effective_on = 2026-12-24`, first live runs Jan 13 & Jan 27, 2027): Jan 13 returns `not_scheduled` (position 1), Jan 27 returns `scheduled` (position 2), **zero `needs_review`**; `NextPayday` predicts Jan 27, then Feb 24.
4. **Three-way `MonthPaydays#segment_problem` narrowing regression tests (Change 3):**
   - **Prior-month non-straddling off-grid run does not false-trigger:** Synthetic company with unretired `calculated` `2026-09-24..2026-10-07` and `2026-10-08..2026-10-28` (paid `2026-10-28`), schedule confirmed `effective_on = 2026-10-29`: November runs (`Nov 11`/`12`, `Nov 25`) return `not_scheduled` / `scheduled` with **zero `needs_review`** (no false `recorded_run_off_new_schedule` storm from Oct 28).
   - **In-month off-grid run is NEVER hidden:** An off-grid run with `start_date < g` and `end_date < g` whose `pay_date` falls **inside `@month`** (e.g., `2026-10-10..2026-10-28`, paid `2026-11-02`, with `g = 2026-10-29`) still returns `needs_review` (`reason: "recorded_run_off_new_schedule"`).
   - **Off-grid run straddling `g` is NEVER hidden:** An off-grid run with `start_date < g` and `end_date >= g` (e.g., `2026-10-15..2026-10-31`, paid `2026-10-31`, with `g = 2026-10-29`) still returns `needs_review` (`reason: "recorded_run_off_new_schedule"`).
5. **Version edit without payday change vs. with payday change:**
   - Editing notes or cutoff time merges seamlessly in `MonthPaydays#merged_segment` (no `needs_review`).
   - Editing `semimonthly_weekday` or ordinals mid-month is detected by `PAYDAY_COLUMNS` and properly triggers `schedule_changes_later_in_month`.
6. **Switch-off & golden byte-identity:** Existing `switch_off_golden_spec.rb` and `payday_rule_spec.rb` pass with zero diff.

### 6.3 Request & frontend specs
- **Request spec (`pay_schedule_settings_spec.rb`):**
  - Admin confirms `semimonthly_nth_weekdays` with `payday_non_business_day_rule: "next_business_day"`, edits weekday/ordinals/holiday rule later (verifying versioning closes prior rows), receives `suggested_period`, `operating_profile_lock_version`, `open_calculated_history_runs` (including uncommitted `calculated` runs and excluding `retired_history`), `payday_calendar` (24 dates), and `payday_proposal`.
  - Plain `accountant` (no `client_management`) gets `200` on `GET` (`show`, `payday_calendar`, `payday_proposal`) and `403` on `PUT /pay_schedule_settings`.
- **Frontend Vitest specs:**
  - `PayScheduleSettings.test.tsx`:
    - Selecting `"Twice a month on set weekdays"` sets semimonthly + days after period end (default 0), restricts 2nd ordinal options, **preselects `next_business_day`** with plain text (*"If a payday falls on a bank holiday, pay the next business day."*) while allowing the admin to change it, shows the lag-0 connected time-tracking refusal note (Change 2), shows the live 2-payday preview, submits exact payload (including `payday_non_business_day_rule` + `operating_profile_lock_version`), and shows read-only plain summary for `accountant`.
    - Shows *"Older history entries are still open. Record them as prior-provider history before the first live payroll."* with a link to Prior-provider history when `open_calculated_history_runs` has a run before `effective_on`, and hides it when none precedes `effective_on` (Change 4).
  - `PayPeriods.test.tsx`: New Pay Period modal prefills `suggested_period` (including a 21-day period and a date on a 5th Wednesday jumping to next month's 2nd Wednesday) and displays short plain copy.
  - `CompanyModules.test.tsx`: offset 0 displays `"paid on period end"`.
- **Browser QA (Chromium on ASUS runner for UI PR):** Admin configures 2nd & 4th Wednesday schedule + holiday rule on Pay Schedule & Workweek, checks 2026/2027 payday calendar; `accountant` user opens New Pay Period, verifies prefilled dates and zero blocking cards on a normal month.

---

## 7. Rollout Plan & PR Split

There is no hard calendar deadline; rollout is sequenced as soon as safely ready and gated on when the client's office operator begins running live payroll in Cornerstone.

### Build size & PR split (2 PRs, ~20–24 files total)

| PR | Scope | Files (approx.) | Dependencies |
|---|---|---|---|
| **PR 1: Schema, calendar engine & backend consumers** | 2 migrations (columns + `NOT VALID` checks; `VALIDATE CONSTRAINT`) + migration spec, `PaySchedule::NthWeekdayCalendar`, `CompanyPaySchedule`, `PaydayRule`, `CompanyPayScheduleChangeService` + `ClientOperatingProfiles::EffectiveDates` (unified `payday.non_business_day_rule` versioning), `LoanSchedules::MonthPaydays` (`PAYDAY_COLUMNS` + `segment_problem` narrowing + 3-way regression test — **landed directly in PR 1, no follow-up commit**), `PayrollSubmissions::Catalog`, `PayrollReminderService`, `PayrollIntake::WorkweekEvidence`, `TimeTracking::PayrollCalendarContract` (+ lag-0 refusal presenter/publisher test), `PayrollGoLiveSetupTransferService`, `PayScheduleSettingsController` (params, serialization, `suggested_period`, `operating_profile_lock_version`, `open_calculated_history_runs`), and full backend RSpec suite. | ~16–18 files | **Built straight off `main` after #1128 (`feat/loan-schedules-pr2-calc`) merges.** Merges cleanly to `main` (dark: no existing client uses the new `period_rule`). Cross-family code review required. |
| **PR 2: Settings UI, New Pay Period defaults & plain copy** | `web/src/services/api.ts`, `PayScheduleSettings.tsx` (all 6 admin-configurable settings including holiday rule with lag-0 `next_business_day` preselect, lag-0 connected time-tracking note, prior-provider history gate notice), `PayPeriods.tsx`, `CompanyModules.tsx`, Vitest specs, and Chromium QA pass (admin setup + `accountant` read-only & normal-month run walkthrough). | ~6–8 files | Depends on PR 1. Cross-family code review required. |

Estimated engineering effort: ~1–2 days per PR (including cross-family review and ASUS test runs).

### Safe client rollout sequence (post-merge)
1. **Dark deploy:** PR 1 and PR 2 merge and deploy. Zero existing clients change behavior.
2. **Prior-provider history gate (required before live payroll):** Before the office operator runs her first live payroll in Cornerstone, record and activate prior-provider history for all earlier paid runs in the year (retiring pre-takeover `calculated` runs to `retired_history`). If any older `calculated` run remains open before `effective_on`, the confirm flow surfaces the plain gate notice (*"Older history entries are still open. Record them as prior-provider history before the first live payroll."*) linking directly to **Prior-provider history**.
3. **Admin confirms schedule, holiday rule & legal workweek (one screen):** A Cornerstone admin/manager opens **Pay Schedule & Workweek**, selects **Twice a month on set weekdays** (weekday, two occurrences, offset `0`, legal workweek start day), verifies the preselected holiday rule (**Next business day** — editable here at any time), sets **Effective date** to the first live period's `start_date`, verifies the 2026/2027 payday calendar preview, and confirms.
4. **Enable scheduled loan deductions (once Loan Schedules PRs 1–3 are live):** Cornerstone admin turns on `payroll.loan_deduction_schedules` (now unblocked) and configures scheduled loans on the relevant employees.
5. **First live run by the client's office operator:** She opens **New Pay Period**, verifies the auto-filled start/end/pay dates, runs and commits payroll with zero extra questions in normal months.

---

## 8. Decisions & Setup-Time Confirmations

Leon approved proceeding with Claude and Neon's recommendations and confirmed all schedule parameters must stay admin-configurable without code changes:

1. **Q1 — First live payroll date (setup-time confirmation; does not block the build):** Confirm with the client during onboarding which exact pay period the office operator will run first in Cornerstone (for example, late December or the first January 2027 run). The design handles both mid-month and full-month starts; this sets the prior-provider history cutoff and the schedule's initial `effective_on` (the first live period's `start_date`).
2. **Q2 — Bank holiday rule at lag 0 (DECIDED: default to `next_business_day`):** Preselect `next_business_day` in the confirm flow when configuring `semimonthly_nth_weekdays` with offset `0`, showing plain text (*"If a payday falls on a bank holiday, pay the next business day."*). Lawful under Guam's 7-day rule (22 GCA § 3201) and `PaydayRule::Decider`'s floor/year-boundary logic, and editable by any Cornerstone admin on **Pay Schedule & Workweek** (or **How this client runs → Paydays**) at confirmation or later.
3. **Q3 — Exact client rule & legal overtime workweek start day (setup-time confirmation; does not block the build):** Confirm the client's exact weekday, two occurrences, offset (`0`), and legal 7-day overtime workweek start day (Thursday–Wednesday vs. Sunday–Saturday) during setup. All six settings are editable on **Pay Schedule & Workweek** with no code change.
4. **Q4 — Operator role (DECIDED: plain `accountant`):** Keep the client's office operator on a plain `accountant` login (no `client_management`). Cornerstone admins own schedule, holiday-rule, and workweek edits; the operator views the confirmed schedule read-only and runs everyday payroll.
