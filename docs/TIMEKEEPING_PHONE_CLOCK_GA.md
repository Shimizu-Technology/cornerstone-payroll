# Phone clock: general availability (GA) readiness gates

**Switch:** `timekeeping.phone_clock` (label "Phone clock"). It also opens the shared site kiosk, shift review, staff time pages, practice choices and the native hours preview.
**Status:** Eligible for real companies. **Off by default for every company.** Nothing in code, seeds or migrations turns it on for a real company.
**First real use:** Cornerstone Tax's practice company at the p4.08 cutover.

Phase 1 kept this switch behind `company.demo?`. This change lifts that block and replaces it with go-live gates that the server enforces when an administrator turns the switch on. It adds no migration and no database change.

## What stays demo-only

Phone clock being generally available does **not** unlock the features that still ship dark. Each of these keeps its own `company.demo?` check and stays 404 or refused on a real company even when Phone clock is on:

| Feature | Where it stays demo-only |
| --- | --- |
| Timekeeping cutoff notices and controls (`timekeeping.cutoff_controls`, p3.06) | `ModuleSwitch::DEMO_ONLY_KEY_BLOCKERS`, `Timekeeping::Cutoff.enabled?` |
| Certified payroll (`payroll.certified_payroll`) | `ModuleSwitch::DEMO_ONLY_KEY_BLOCKERS` |
| Workforce history snapshot (p3.12) | `ExternalWorkforceHistory::Gate` |
| Pay stub delivery and requests (p3.07) | `WorkerStatements` |
| Native pay apply and ownership (p2.11) | `Timekeeping::NativePayApply`, `Timekeeping::NativePayOwnership` |

`timekeeping.cutoff_controls` is a child of Phone clock, so it also needs Phone clock on; it additionally needs a demo company. The native hours preview a real company can now open is preview only: `"payable" => false`, and nothing feeds a payroll run.

## Readiness gates for turning it on (real company)

All gates run on the server in `ModuleSwitch.turn_on!`, under the same locks as every other switch. The switch screen (`CompanyModuleSwitchesController`) reads the same blockers, so what it shows is what turning on enforces.

| # | Gate | What it checks | Message when it fails |
| --- | --- | --- | --- |
| 1 | Plan | `PlatformEntitlements.require_switch!`. An enforced company needs the Time module in its plan. | module not entitled |
| 2 | Kiosk and worker wording approval | The client's recorded approval of the **current** wording revision (`Timekeeping::PolicySettings.kiosk_wording_approved_for_switch_on?`), read under a share lock so a withdrawal cannot race the turn-on. Demo companies are exempt. | "Record the client's approval of the time clock rules and worker wording in Timekeeping policy before turning on Phone clock." |
| 3 | Single active clock | The company has no active external `TimeTrackingSource` (AIRE, Cornerstone Tax or custom), unless a verified period ownership fence is `native_active` for the company. | "Disconnect or fence the active external timekeeping source before turning on Phone clock so workers cannot clock in two systems." |
| 4 | Readiness results | A written result for each readiness check: `workweek_and_breaks` ("Confirmed workweek, break and meal rules with the client") and `walkthrough` ("Phone clock and kiosk walkthrough passed for this client (clock in, break, clock out, shift review)"). They are stored on the activation. | "Supply a result for each readiness check" |
| 5 | Second factor | A second sign-in step verified within `MfaPolicy::STEP_UP_MAX_AGE_MINUTES`, with no first-factor fallback and no impersonation (Clerk `act`) token. `timekeeping.phone_clock` is in `ModuleSwitch::SECOND_FACTOR_KEYS`. Checked last, so the admin is not asked to verify for a change that would be refused anyway. | "Confirm it's you with your second sign-in step to turn on Phone clock." |

Notes on each gate:

- **Single clock (gate 3) protects AIRE.** A company connected to `aire-services` (for example AIRE `#2`) cannot turn Phone clock on while that source is active, so a worker is never in two clocks. A company with no active source, such as Cornerstone Tax's practice company, passes cleanly. The only way to turn it on with a source connected is a verified `TimekeepingPeriodOwnershipFence` (p3.16) in `native_active`, meaning native Payroll timekeeping owns the company's pay periods and the external writer is closed. The fence model is read behind `defined?(::TimekeepingPeriodOwnershipFence)`, so this change works before p3.16 merges (no fence exists, so a connected source always blocks) and picks the fence up when it lands. A fence in `activating_native`, `rolling_back_to_legacy` or `legacy_only` does not count.
- **The gate runs at turn-on only.** Connecting an external source later is a separate action; operators disconnect or fence the external source **before** the cutover and keep it that way. The turn-on audit entry records the readiness results.
- **Demo setup** (`turn_on_for_demo!`, `DemoCompany::EnableFeatures`) refuses real companies as before. It fills the two readiness checks with "Demo-only readiness override", skips the second factor (recorded in the audit entry as `second_factor_waived_for_demo`) and still never bypasses the plan entitlement.
- **The switch screen** needs no new UI. `required_checks`, `second_factor_required` and `activation_blocker` already drive the form, the "Sign-in check to turn on" prompt and the blocker text in `CompanyModules`.

## Employee App and RLS enforcement (verified, unchanged)

Phone clock does not weaken the Employee App gates for a real company. It sits behind them:

- **Switch off, or no employee app:** `GET /api/v1/employee/clock` and the writes answer `404 {"code":"module_switched_off"}`. `Timekeeping::Kiosk#phone_clock_allowed?` also needs `CompanyFeatures#employee_portal_enabled?`.
- **Live runtime protections** (`EmployeeAppSwitch::Enforcement.live_runtime_reasons`, WISP G-20): for a non-demo company, if runtime RLS or global MFA drifts off in production, the employee portal fails closed with the same 403 for every link. `employee_portal/base_controller.rb` and `activations_controller.rb` only skip that refusal for demo companies, so a real company is protected. Those two `demo?` checks are not Phone clock blocks and were left alone.
- **Origins:** `Timekeeping::PhoneClock` checks a real company's request origin against its enabled tenant subdomain (`TenantSubdomainRegistry`) and applies `EmployeeLinks.demo_boundary_allows?`. The `demo?` branches there only add the demo waiver checks, so real companies keep the stricter path.
- **Support View As and impersonation** stay read-only or refused on every clock route.

## Guard audit: Phase 1 `company.demo?` hard blocks

Every lifted guard still requires the switch (`ModuleSwitch.on?` or `ModuleSwitch.with_open!`), `company.active?`, `company.operating?` and `!company.practice_copy?`.

| Location | Decision |
| --- | --- |
| `ModuleSwitch` `DEMO_ONLY_KEY_BLOCKERS` and `REHEARSAL_PRACTICE_KEYS` | Phone clock removed from the demo-only list. `REHEARSAL_PRACTICE_KEYS` and `rehearsal_practice_key?` had Phone clock as their only member, and only the demo-only check used them, so both are removed. |
| `Timekeeping::Kiosk` admin and device lock (`with_admin_locked_company`, `with_kiosk_company_lock`) | Lifted. Still org-active, company active and operating, not a practice copy, switch open. |
| `Timekeeping::Kiosk#assert_kiosk_breaks_allowed!` | Removed. It kept kiosk breaks demo-only "until long-break corrections ship (spec 8.13)". Those shipped (`ShiftReview` meal-interval corrections, `timekeeping_long_break_corrections_spec`), and long breaks stay paid until a manager reviews them (`unpaid_until_reviewed` is still unavailable in `TimekeepingPolicySetting`). |
| `Timekeeping::KioskPinHelp` (`self_service_available?`, `kiosk_company_usable?`) | Lifted, plus explicit active, operating and not-a-practice-copy checks on the self-service check. |
| `Timekeeping::NativeDayProjection.with_locked_preview_company`, `TimekeepingNativeHoursPreviewsController#require_module_enabled!` | Lifted. Preview only, never payable. The worksheet's `demo_only` field now reports `company.demo?` instead of always `true`. |
| `Timekeeping::KioskSettings.ensure_demo_pin_only!` | Kept. A demo fixture helper, not a gate; only demo seeding calls it. |
| `Timekeeping::WorkLines::Review#practice_company_unset?` | Kept. A practice-company rule, not a Phase 1 block. |
| `employee_portal/base_controller.rb`, `activations_controller.rb`, `Timekeeping::PhoneClock` origin checks | Kept (see above). |
| `Timekeeping::Cutoff`, `ExternalWorkforceHistory::Gate`, `WorkerStatements`, `NativePayApply`, `NativePayOwnership`, `CERTIFIED_PAYROLL_KEY` | Kept demo-only. |

Web navigation: the Time pages (`usesTimekeeping` in `navigation.ts`) showed only for demo clients. A real client now sees them only when the server reports `timekeeping_used` (Phone clock has been on). With no hint a real client sees nothing. "Pay stub requests" and "Workforce history" stay demo-only.

## Side effects to know about

- **Staff time history.** The pages and import endpoints behind `timekeeping_staff_time_history` need only Phone clock, so a real company can use them once it is on. Before, only the practice company inside the isolated Oregon rehearsal could. The rehearsal rake import (`TaxMigration::RehearsalTimeHistoryImport.ready!`) keeps its own rehearsal-only guard. The importer itself is out of scope for this change.
- **Practice company in the rehearsal.** It now turns Phone clock on through the same five gates as any company. Record the wording approval and use a fresh second factor first.

## Evidence to record at each go-live

Before an administrator turns Phone clock on for a real company, record where each of these lives. The readiness results and the audit entry carry most of it.

1. **Wording approval:** the Timekeeping policy approval for the current wording revision (who, when, which revision).
2. **Single clock:** no active time source for the company, or the source disconnected, or a `native_active` ownership fence. Note the date and who disconnected it.
3. **Workweek and break rules:** the confirmed `CompanyWorkweek` and the break and meal choices the client approved. Put the summary in the `workweek_and_breaks` result.
4. **Walkthrough:** a dated clock in, break, clock out and shift review on a test worker, on the phone and the kiosk. Put the summary in the `walkthrough` result.
5. **Employee App:** the client's Employee App is on and verified, runtime RLS enforcement and global MFA are on in production, and the workers who will clock are linked.
6. **Second factor:** the administrator signs in with their own second factor. A support Sign in as session cannot turn it on.
7. **First day:** who watches shift review and stuck-time review, and the rollback: turn the switch off from the switch screen with a reason. Open shifts and history stay, and every clock surface answers 404 immediately.

For the Cornerstone Tax practice company at p4.08, items 2 and 5 are the ones to confirm: the practice company has no external source, and its Employee App and RLS runtime must be live first.

## Tests

- `spec/services/module_switch_phone_clock_ga_spec.rb`: gates, fence seam, step-up, checks, demo setup, and the demo-only keys staying dark.
- `spec/requests/timekeeping_phone_clock_ga_spec.rb`: a real company is 404 everywhere while off or refused, works on the staff, phone and kiosk surfaces once live, and the Phase 3 and native pay apply surfaces stay 404.
- `spec/security/employee_endpoint_isolation_spec.rb`: a live real company's clock stays scoped to its own workers.
- `spec/requests/api/v1/admin/company_module_switches_spec.rb`, `spec/services/module_switch_spec.rb`, `spec/services/module_switch_rehearsal_practice_company_spec.rb`, `spec/requests/employee_phone_clock_spec.rb`: updated for the new gates.
