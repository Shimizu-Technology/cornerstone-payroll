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
| 3 | Single active clock | The company has no active external `TimeTrackingSource` (AIRE, Cornerstone Tax or custom). There is no fence bypass for now (see below). | "Disconnect or deactivate the active external timekeeping source before turning on Phone clock so workers cannot clock in two systems." |
| 3a | No earlier payroll the hold rule would pause | `Timekeeping::GoLiveGuard.blocker`, read uncached. **With `PAYROLL_SOURCE_HOLD_RULE` off** (the default), exactly as #1480 merged it: the company has no committed pay run, of any type (regular, off-cycle, bonus, adjustment and the rest, voided included), without a commit seal, and no approved run without the approval seal `PayrollSourceFreshness#reference_seal` checks it against (Cornerstone's approval seal, or the client's once a required client approval is recorded). **With it on** (W-F, `docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md` 5.4), it lists only committed runs the new rule would hold (`missing_seal_hold_code`) that have no confirmation, and approved runs that couldn't commit under it; never a voided run. A company with no native time then has none, so Phone clock can start while old checks are still outstanding. The same blocker fails `earlier_payroll_unsealed` in Tax cutover readiness and refuses an external workforce history conversion. It also refuses every worker's **first** clock subject (`refuse_new_subject!`, 409 `earlier_payroll_unsealed`): phone clock-in, leave requests, work lines, kiosk credentials and PINs, assignments, the schedule board and staff-assisted entry. With the setting on and Phone clock already on, that check is skipped, because the hold itself protects each run. Bulk Give PINs uses the same new-subject check (`new_subject_blocker`), skips and counts those workers (`skipped_for_unsealed_payroll_count`) and still commits the rest. Staff and managers see the list of runs, and the switch screen links to each one (`activation_blocker_runs`); workers see only "Time tracking isn't ready for you yet. Please ask your manager." Demo companies and test workspaces are exempt. | Off: "Time tracking can't start for this company yet. It has N pay runs approved or committed before time tracking existed: … Starting time tracking now would put those runs on a payment hold …" On: "Time tracking can't start for this company yet. It has N pay runs to review first: …" |
| 3b | No AIRE time history yet | `Timekeeping::GoLiveGuard.aire_history_blocker`. A real company with any `TimeTrackingSource` of type `aire_services`, active **or deactivated**, or any `ExternalWorkforceSnapshot`. It applies whatever `PAYROLL_SOURCE_HOLD_RULE` says and with Phone clock already on, and comes before 3a. It refuses switch-on, every new clock subject (409 `converted_history_not_excluded`), bulk Give PINs for new workers, and history conversion, and fails `converted_history_not_excluded` in Tax cutover readiness. It lifts only when `PayrollSourceFreshness.excludes_converted_history?` returns true, which W-F PR 5 adds; the evidence version alone never lifts it. Cornerstone Tax has neither source, so it is not affected. | "Time tracking can't start for this company yet. Its earlier time records come from AIRE, and the update that keeps them apart from new clock time hasn't shipped." |
| 4 | Readiness results | A written result for each readiness check: `workweek_and_breaks` ("Confirmed workweek, break and meal rules with the client") and `walkthrough` ("Phone clock and kiosk walkthrough passed for this client (clock in, break, clock out, shift review)"). They are stored on the activation. | "Supply a result for each readiness check" |
| 5 | Second factor | A second sign-in step verified within `MfaPolicy::STEP_UP_MAX_AGE_MINUTES`, with no first-factor fallback and no impersonation (Clerk `act`) token. `timekeeping.phone_clock` is in `ModuleSwitch::SECOND_FACTOR_KEYS`. Checked last, so the admin is not asked to verify for a change that would be refused anyway. | "Confirm it's you with your second sign-in step to turn on Phone clock." |

Notes on each gate:

- **Single clock (gate 3) protects AIRE, from both sides.** A company connected to `aire-services` (for example AIRE `#2`) cannot turn Phone clock on while that source is active, so a worker is never in two clocks. A company with no active source, such as Cornerstone Tax's practice company, passes cleanly. The reverse holds too: while Phone clock is on, connecting a new external source or reactivating an inactive one is refused ("Turn off Phone clock before connecting or reactivating an external timekeeping source so workers cannot clock in two systems."). `TimeTracking::SourceConfigurationService` and `ModuleSwitch.turn_on!` take the same locks in the same order (Organization `FOR SHARE`, Company `FOR KEY SHARE`, then the module switch family advisory lock for `timekeeping.phone_clock`) before they check the other side, so two requests at the same moment cannot both win. `TimeTrackingSource` itself holds the same lock around any activating save (a create, or an update that turns `active` on) and re-reads the switch uncached once it has it, so even a direct `create!` or `update!` serializes against a turn-on; inactive saves take no lock. Both directions have two-connection specs.
- **No fence bypass yet.** The period ownership fence (p3.16, #1116) is not on `main`. Until it merges and its dated, source-bound contract is wired in here, a company with an active external source stays blocked, whatever fence rows exist.
- **Pre-GA rows stay inert.** A real company's open Phone clock row counts only if its `checks` hold, for both readiness checks, a JSON **string** with something other than whitespace in it (numbers, booleans, arrays, objects and null never count). The SQL scope `CompanyModuleSwitch.phone_clock_go_live_ready` and the Ruby `ModuleSwitch` check use the same rule and the same blank characters (space, tab, newline, return, form feed, vertical tab), and a spec runs both over the same values. A row written before general availability, or any other way, reads as off everywhere (`ModuleSwitch.on?`, `with_open!`, the lock helpers, the open activation id the kiosk uses, the kiosk lookup key check, the plan conflict checker, the cutover boundary preflight, the switch screen and the nav hint) and is replaced, not blocked, when an admin turns Phone clock on through the gates. Demo companies are exempt, so their existing rows keep working. No migration is needed.
- **Rehearsal rows stay in the rehearsal.** A row made by `turn_on_for_rehearsal!` carries a `second_factor_waived_for_rehearsal` entry in its checks. It reads as on only while `RehearsalDeployment.rehearsal_time_history_allowed?` holds and the company is still the organization's active practice company with an active organization; once any of that stops holding (a production configuration, another practice company) it reads as off, and an ordinary `turn_on!` with a second factor replaces it.
- **The isolated rehearsal** has no live Clerk session, so no second factor can be verified there. `ModuleSwitch.turn_on_for_rehearsal!` (run through `operations:tax_migration:enable_rehearsal_phone_clock`, before `rehearse_time_history`) turns Phone clock on for the organization's practice company only, only while `RehearsalDeployment.rehearsal_time_history_allowed?` holds (checked again under the company lock), and for no other key or company. It keeps the plan, wording approval and single-clock gates and records the readiness results as a rehearsal override, and its audit entry carries `second_factor_waived_for_rehearsal`. Production and every other company still need the second factor through `ModuleSwitch.turn_on!`.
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
| `PayPeriodsController#native_hours_preview_available?` | Lifted (active, operating, not a practice copy, switch on, reviewer scope). `native_time_pay_available?` now also requires `company.demo?`, so paying from the preview stays demo-only (p2.11); the database also refuses a pay authorization for a real company. |
| `TimekeepingKioskIntentSweepJob`, `TimekeepingKioskRenewalReminderJob` | Lifted. A real company's kiosk now sweeps abandoned action intents (even with the switch off, so the Didn't save list stays true) and gets the 7-day and 1-day renewal reminders (active, operating, organization active, not a practice copy, switch on for the reminders). |
| `Timekeeping::KioskSettings.ensure_demo_pin_only!` | Kept. A demo fixture helper, not a gate; only demo seeding calls it. |
| `Timekeeping::WorkLines::Review#practice_company_unset?` | Kept. A practice-company rule, not a Phase 1 block. |
| `employee_portal/base_controller.rb`, `activations_controller.rb`, `Timekeeping::PhoneClock` origin checks | Kept (see above). |
| `Timekeeping::Cutoff`, `ExternalWorkforceHistory::Gate`, `WorkerStatements`, `NativePayApply`, `NativePayOwnership`, `CERTIFIED_PAYROLL_KEY` | Kept demo-only. |

Web navigation: the Time pages (`usesTimekeeping` in `navigation.ts`) showed only for demo clients. A real client now sees them only when the server reports `timekeeping_used` (Phone clock has been on). With no hint a real client sees nothing. "Client & task choices" and "Tax time history" show only for the organization's practice company (the `timekeeping_practice_company` hint) and for demo clients, because their pages answer only the practice company. "Pay stub requests" and "Workforce history" stay demo-only.

## Side effects to know about

- **Staff time history.** The pages and import endpoints behind `timekeeping_staff_time_history` still answer only the organization's practice company (`practice_company_only`), and now also need only Phone clock on for it, so the practice company can use them outside the rehearsal. Other real companies still get 404. The rehearsal rake import (`TaxMigration::RehearsalTimeHistoryImport.ready!`) keeps its own rehearsal-only guard. The importer itself is out of scope for this change.
- **Practice company in the rehearsal.** It turns Phone clock on with `operations:tax_migration:enable_rehearsal_phone_clock` (wording approval first); there is no Clerk session to verify a second factor there.

## Evidence to record at each go-live

Before an administrator turns Phone clock on for a real company, record where each of these lives. The readiness results and the audit entry carry most of it.

1. **Wording approval:** the Timekeeping policy approval for the current wording revision (who, when, which revision).
2. **Single clock:** no active time source for the company, or the source disconnected. Note the date and who disconnected it. Do not reconnect it while Phone clock is on.
2a. **Earlier payroll:** the switch screen shows no earlier-payroll or AIRE blocker. With `PAYROLL_SOURCE_HOLD_RULE` off, a company with approved or committed payroll from before time tracking can't go live; finishing and releasing those runs isn't enough, because reprints would still be held. With it on, only runs with clock time on their dates block: open each linked run and have an Organization Admin review its time. An AIRE company also waits for W-F PR 5.
2b. **Start date:** if the switch screen warns that a committed or approved run covers today or later ("Time clocked on dates already covered by a committed payroll will pause that payroll's checks until an admin reviews it. Start on the first day of a pay period to avoid this."), start on the first day of the next pay period.
3. **Workweek and break rules:** the confirmed `CompanyWorkweek` and the break and meal choices the client approved. Put the summary in the `workweek_and_breaks` result.
4. **Walkthrough:** a dated clock in, break, clock out and shift review on a test worker, on the phone and the kiosk. Put the summary in the `walkthrough` result.
5. **Employee App:** the client's Employee App is on and verified, runtime RLS enforcement and global MFA are on in production, and the workers who will clock are linked.
6. **Second factor:** the administrator signs in with their own second factor. A support Sign in as session cannot turn it on.
7. **First day:** who watches shift review and stuck-time review, and the rollback: turn the switch off from the switch screen with a reason. Open shifts and history stay, and the phone, kiosk tablet and staff review surfaces answer 404 immediately. Kiosk administration (listing and revoking tablets) deliberately stays reachable while Phone clock is paused, so staff can still revoke devices.

For the Cornerstone Tax practice company at p4.08, items 2 and 5 are the ones to confirm: the practice company has no external source, and its Employee App and RLS runtime must be live first.

## Tests

- `spec/services/module_switch_phone_clock_ga_spec.rb`: gates, no fence bypass, inert pre-GA rows, the source-side block, step-up, checks, demo setup, and the demo-only keys staying dark.
- `spec/services/timekeeping/go_live_guard_spec.rb`: the earlier-payroll blocker for every run type, sealed runs, demo exemption, turn-on refusal and Tax cutover readiness.
- `spec/services/timekeeping/go_live_guard_hold_rule_spec.rb`: the list with the setting on and off, confirmed and voided runs, approved runs that couldn't commit, the AIRE blocker (active and deactivated source, snapshot only, setting off and on, clock on, lifting only through `excludes_converted_history?`), Cornerstone Tax unaffected, bulk Give PINs, a company with the clock already on, and the switch-screen warning.
- `spec/services/module_switch_phone_clock_single_clock_concurrency_spec.rb`: two connections racing a turn-on against connecting or reactivating a source; the second is refused and one clock ends up open.
- `spec/services/module_switch_rehearsal_practice_company_spec.rb`, `spec/tasks/tax_migration_rehearsal_time_history_rake_spec.rb`: the rehearsal-only activation and its refusals.
- `spec/requests/timekeeping_phone_clock_ga_spec.rb`: a real company is 404 everywhere while off or refused, works on the staff, phone and kiosk surfaces once live, and the Phase 3 and native pay apply surfaces stay 404.
- `spec/security/employee_endpoint_isolation_spec.rb`: a live real company's clock stays scoped to its own workers.
- `spec/requests/api/v1/admin/company_module_switches_spec.rb`, `spec/services/module_switch_spec.rb`, `spec/services/module_switch_rehearsal_practice_company_spec.rb`, `spec/requests/employee_phone_clock_spec.rb`: updated for the new gates.
