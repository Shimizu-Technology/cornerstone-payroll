# M3-7 shadow-phase caller inventory

[Build plan, §2.1 and PR M3-7](MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md#21-postgres-rls-safely-with-rails--neon)

Cornerstone Payroll staff and client users operate on behalf of companies. Employee and AIRE callers use verified links or source credentials. Organization finance, identity and queue infrastructure retain their existing authorization paths. The primary schema has 252 classified tables: 179 directly protected, 10 protected through parent FKs, 40 exempt and 23 global. This includes the 26 tables promoted in #541, the four Milestone 3 tables, employee notes, payroll history review items, signed paper form uploads, W-4 review evidence, drafts and assisted sessions, digital W-9 signing and review, and employee withholding letters. The classification test checks the live schema against [the registry](../api/lib/rls_tables.rb).

`company` uses a company selected through the existing authorization or trusted job payload. `system` is explicit cross-company access for a listed purpose. Review the application’s existing authorization and query predicates when adding a system caller. `exempt_tables_only` covers identity, organization, finance or infrastructure reads without tenant policies.

## Lead rollout

1. Confirm direct connection capacity for both web and worker and allow headroom for advisory-lock connections, maintenance and other apps. Set the primary pool budget per process using existing `DB_POOL_MAX` or `RAILS_MAX_THREADS`. The primary pool uses the new direct URL. Queue, cache and cable keep their current URLs.
2. Use the direct `MIGRATION_DATABASE_URL` as the migration owner. On a fresh environment, run the Rails migrations first: they create `payroll_employee_login_link_decision`, which the script grants. In a lead-controlled `psql` session, run [`db/rls_runtime_role.sql`](../api/db/rls_runtime_role.sql) with `ON_ERROR_STOP` enabled. Set the password at the prompt. Create the role through SQL so it receives only the declared privileges. Keep the owner connection separate and ensure `payroll_app` neither owns the schema/tables nor inherits the owner role.
3. From `api/`, run `RLS_CONTEXT_GUARD_MODE=off bundle exec rails rls:install` with the direct migration-owner URL available as `MIGRATION_DATABASE_URL`; never run it over the runtime or pooled connection. Run this during low traffic. The installer takes table locks with a three-second lock timeout. The installer commits each table’s policies separately so previously staged tables release their locks promptly. It also creates `rls_admin.rls_kill_switch` with SELECT-only runtime privileges. Existing deployments require this explicit command. Fresh Rails schema loads stage policies automatically. Check `bundle exec rails rls:status` for 189 tables with staged policies and both enforcement flags false.
4. On **both web and worker**, add `RLS_DATABASE_URL` containing a direct PostgreSQL URL for `payroll_app` on the same primary database. Keep the existing pooled `DATABASE_URL` and owner-only migration credentials. Set `RLS_CONTEXT_GUARD_MODE=log` in production and `raise` in the configured staging rehearsal. Leave `RLS_EXPECT_ENFORCED` unset in step 2. Restart the processes and check the runtime role, guard and policies with `rls:status` and production readiness. Boot verifies the runtime role and kill-switch grants when the guard is enabled.
5. Process one full pay cycle and collect warnings from both processes. Filter for `rls_missing_context` and `rls_unclassified_sql`. Export the application JSON-lines messages and feed them to `bundle exec rails rls:shadow_report < exported.log` from `api/`. It groups by event, call site and sorted table names. The event contains application stack frames, process role and request ID when available. SQL text and bind values stay out of the event. Step 3 needs a full warning-free cycle and its own enforcement window.

Before turning on enforcement (phase 3):

- `bundle exec rails rls:status` shows `login_link_decision` with `security_definer`, `row_security_off` and `owner_bypasses_rls` true, `execute_grantees` exactly the owner and `payroll_app`, `public_can_execute` and `grant_option_granted` false, and `runtime_can_execute` true.
- Production readiness passes, including "Cross-company login link decision is a restricted SECURITY DEFINER function".
- One enforced contact save works end to end: on a company 1 test employee, a same-person email confirmation saves, and a login linked to another client's employee is refused. If the function's owner ever changes, the new owner must bypass RLS; otherwise every such check fails closed.

With the guard off, Rails keeps its existing primary connection. For shadow rollback, set `RLS_CONTEXT_GUARD_MODE=off`, remove `RLS_DATABASE_URL` from web and worker and restart. Once any Tax Practice or Website switch is on in production, use the Payroll rollback in "Payroll rollback once Tax or Website is live" instead. Policy definitions can stay staged. After a future enforcement deploy, the owner can use the following immediate rollback before using `bundle exec rails rls:disable` over the direct owner URL. The task disables active policies table by table with a three-second lock timeout and bounded retries.

```sql
UPDATE rls_admin.rls_kill_switch
SET bypass_enabled = true, updated_at = CURRENT_TIMESTAMP, reason = 'operator incident reference'
WHERE singleton;
```

New scopes pick up the switch within five seconds per process and enter system mode. In-flight scopes retain their original settings. A protected statement that arrives without a scope logs a warning and uses system mode for that statement during bypass. Clear the switch with the same owner connection when the incident is resolved. With enforcement disabled, application authorization is the active tenant boundary. Even with enforcement enabled, system mode is intended to contain application scoping errors and is available to trusted callers within the runtime DB session.

## Enforcement window (phase 3)

Phase 3 turns the staged policies on. Hold it in its own window during low traffic, at least one full pay cycle apart from the Clerk production cutover (`M3-0b`), and never while a payroll is being calculated or checks are printing. The lead runs every production command. Run the owner commands from `api/` the same way as `rls:install`, with the direct migration-owner URL in `MIGRATION_DATABASE_URL`. Never use the runtime or pooled URL.

`OWNER` below stands for `RLS_CONTEXT_GUARD_MODE=off MIGRATION_DATABASE_URL=<direct owner URL>`.

### Pre-checks

Complete these before the window opens. Any failure postpones it.

1. **Shadow report.** Export the JSON-lines application logs from web, worker and the employee API for at least the last full pay cycle. `bundle exec rails rls:shadow_report < exported.log` must print `[]`. Scope any caller it reports before going further.
2. **Status.** `bundle exec rails rls:status` on web and on worker must show:
   - `guard_mode` of `log`;
   - `role.rolname` of `payroll_app`, with `rolbypassrls` and `rolsuper` both false;
   - `kill_switch` of `false`;
   - `enforcement.phase` of `shadow`, with `enforced_tables` at 0 of `protected_tables` and an empty `enabled_xor_forced`;
   - `policy: true` on every table;
   - `login_link_decision` as listed under "Before turning on enforcement".
3. **Readiness.** Production readiness passes with `RLS_EXPECT_ENFORCED` unset.
4. **Child companies.** The contract migration deploys whenever this PR merges, so check this against production before merging: `bundle exec rails payroll_child_companies:verify` prints `nulls=0 parent_fk=valid` for all 26 promoted children. Merge at low traffic.
5. **Kill-switch drill.** Hold an owner `psql` session open for the whole window. Set the switch with the SQL above and confirm `rls:status` reports `kill_switch: true`. Clear it and confirm `false`. Record how long each step took.
6. **Postgres version.** The contract migration's `SET NOT NULL` relies on the validated `CHECK` to skip a full table scan, and CI runs Postgres 16. From the owner session, `SELECT current_setting('server_version_num')::int >= 160000 AS ok, version();` must return `ok = t`. On an older server, postpone and upgrade first.
7. **Demo employee access.** List the demo companies with an open early-access window and their active employee logins (the employee app switch screen shows both). Pick one active demo account to check during the window. Tell its users that demo employee access pauses from the first enforced table until enforcement is verified (see "Demo employee access during the window").

### Order

1. **Deploy the contract migration.** `ContractPayrollChildCompanies` makes `company_id` NOT NULL on the 26 promoted children. It does not depend on the window and normally ships before it, with the deploy that follows this PR's merge. For each table it adds a `CHECK (company_id IS NOT NULL) NOT VALID`, validates the check without blocking writes, then sets NOT NULL and drops the check. Each step uses a five-second lock timeout and three attempts. If any NULL remains, it refuses and names the tables. In that case, run `payroll_child_companies:backfill` and deploy again. A rerun skips the tables already contracted. Afterwards, `OWNER bundle exec rails rls:enforce DRY_RUN=1` must not mention a nullable `company_id`.
2. **Guard to `raise` on web and worker.** Set `RLS_CONTEXT_GUARD_MODE=raise` on both services and restart them. The employee API service already uses `raise`. `rls:status` then reports `guard_mode: raise`. An unscoped protected query now fails its request or job. Run the smoke tests below and watch the logs for 15 minutes. If anything fails, set the guard back to `log` and stop.
3. **Enforce in batches.**
   1. `OWNER bundle exec rails rls:enforce DRY_RUN=1` lists the tables that still need ENABLE and FORCE, in batches of 10. It does not take the enforcement lock, so it never delays a rollback. It refuses if the kill switch is not readable and off, if any policy is unstaged, if any policy's USING, WITH CHECK, roles or command differ from what `rls:install` would create now (it names the tables; run `OWNER bundle exec rails rls:install` to reinstall them, then dry-run again), if the login link decision is not restricted, if `payroll_app` can bypass RLS or write the switch, if the owner does not bypass RLS, or if a promoted `company_id` is still nullable.
   2. Pilot one batch: `OWNER bundle exec rails rls:enforce TABLES="<the dry run's batch 1>"`. Run the smoke tests and watch the logs for five minutes.
   3. Run the rest: `OWNER bundle exec rails rls:enforce`. The busiest payroll tables (`timecards` through `employees` and `audit_logs`) go last. Each table commits separately with a three-second lock timeout and three attempts. Five seconds separate each batch; change that with `BATCH_PAUSE` and the batch size with `BATCH_SIZE`. A table that cannot be locked is reported. Rerun the same command to resume: tables already enforced are skipped. The task checks the kill switch before every table and stops once it is set. Only one live `rls:enforce` runs at a time, and `rls:disable` waits up to 60 seconds for a running one to stop. Any other error stops the run without a summary. The tables already enforced stay enforced, so read `rls:status` and rerun.
4. **Verify.**
   - The task prints `all_enforced: true` and `All protected tables are enabled and forced`.
   - `rls:status` shows `enforcement.phase` of `enforced`, with `enforced_tables` equal to `protected_tables`.
   - Set `RLS_EXPECT_ENFORCED=true` on web, worker and the employee API and restart them. Production readiness then passes, including "RLS policy installation matches the selected phase" and "RLS kill switch is off".
   - The employee app switch's database check reports `enforced`. Demo early-access windows retire on the next demo read or expiry sweep, which ends the waiver.
   - The active demo account from pre-check 7 signs in and opens its pay stubs again. Verified enforcement needs no waiver.

### Demo employee access during the window

A demo company's employee app opens under its early-access waiver only while the database is in shadow mode with the kill switch off. Expect it to pause:

- **From the first enforced table until verification.** The pilot batch moves the database to `partial`, which closes the waiver. Each demo's window and stored switches stay as they are, so nobody has to act: once every table is enforced and the kill switch is off, the database check reports `enforced` and the demo opens again without a waiver (within five seconds per process).
- **Up to five seconds late.** Each process caches the database state for five seconds, so for up to five seconds after the pilot batch starts, or after the kill switch is set, a process that read shadow mode just before can still open a demo under its waiver. That is acceptable: demo companies hold only fake data, and under the waiver the employee API still runs the guard in raise mode as the restricted role, so a request without company context fails instead of reading across companies.
- **While the kill switch is set.** A bypassed database also closes the waiver. If the switch is set and cleared before full enforcement, the waiver applies again once the database is back in shadow mode with the switch off, provided the window hasn't expired.

Verified enforcement retires every open window for good. If enforcement is then rolled back with `rls:disable`, the expiry sweep turns the demo's stored switches off and revokes their switch activations, because no window covers it. To reopen demo access after that rollback:

1. Confirm `rls:status` shows `enforcement.phase` of `shadow` with `kill_switch: false`.
2. A super_admin sets a new early-access window on the employee app switch screen, with a reason that names the rollback. Retired windows never apply again, but a new one can be set while the database is not enforcing.
3. A switch admin turns the demo's employee app back on from the same screen. That re-runs its readiness checks and records new switch activations. The sweep leaves employee logins alone, so demo employees then sign in as before.

### Smoke tests

Run these after the guard change, after the pilot batch and after the full run. Use the test workspace or a test employee in company 1, as in the earlier enforced contact check.

- **Payroll staff.** Open the dashboard, a client's employee list, an employee profile and a pay period's payroll items. Save a draft change on a test employee.
- **Cross-company.** A staff user assigned to one client gets "not found" for another client's employee or pay period.
- **Client portal.** Open documents, messages and payroll submissions. Upload a test file.
- **Employee app.** Open pay stubs and W-2GU documents. A same-person email confirmation saves. A login linked to another client's employee is refused.
- **Demo employee app.** With the active demo account from pre-check 7: after the guard change it still opens; after the pilot batch it is paused; after the full run and verification it opens again.
- **AIRE.** A worker statement (My Pay) request and an event post succeed.
- **Worker.** Recurring jobs run. The count of Solid Queue failed executions does not grow, and the worker heartbeat stays current.

### What to watch

- `TenantScope::MissingContextError`, `rls_missing_context` and `rls_unclassified_sql`.
- `RLS context missing` (SQLSTATE 42501) and `new row violates row-level security policy`, both `PG::InsufficientPrivilege`.
- The 5xx rate on web and the employee API, and new Solid Queue failed executions.
- Lists that come back unexpectedly empty. A missing context fails loudly, but a wrong company context returns no rows.

### Instant rollback

1. **Kill switch.** Takes seconds and needs no deploy. Set it with the SQL above from the owner session. Each process enters system mode for new scopes within five seconds, and unscoped statements log instead of raising. While the switch is on, readiness fails "RLS kill switch is off", which is expected.
2. **Disable.** `MIGRATION_DATABASE_URL=<direct owner URL> bundle exec rails rls:disable` disables RLS table by table. It waits up to 60 seconds (`LOCK_WAIT=` whole seconds from 1 to 600 to change) for a live `rls:enforce`, which stops before its next table once the kill switch is set. If the wait runs out it stops and says so: confirm the switch is set, then rerun. `rls:status` then shows `enforcement.phase` of `shadow`.
3. **Settle.** Unset `RLS_EXPECT_ENFORCED` on web, worker and the employee API. Set the guard back to `log` if the guard caused the incident, and restart. Confirm `rls:status` shows `enforcement.phase` of `shadow` before clearing the kill switch, with a reason. If the run had already reached full enforcement, reopen demo employee access as described under "Demo employee access during the window".

The contract migration does not need rolling back. NOT NULL is independent of enforcement, and the fill triggers keep supplying `company_id` on insert.

### Payroll rollback once Tax or Website is live

Tax Practice and Website tables (`RlsTables::RLS_TAX_PROTECTED_TABLES` and `RLS_WEBSITE_PROTECTED_TABLES`) are a separate RLS class. They are never in `PROTECTED_TABLES`, their creation migrations ENABLE and FORCE row level security unconditionally, and their policies ignore the kill switch and plain `app.rls_mode = 'system'`. `rls:disable`, `rls:enforce` and Payroll's `enforcement` phase never list them. They depend on the runtime role instead: Tax and Website run only on `RLS_DATABASE_URL` (the non-owner `payroll_app` role) with `RLS_CONTEXT_GUARD_MODE` set to `log` or `raise`, and every Tax and Website entry point fails closed (503) unless `RlsDatabase.verify_isolated_runtime!` passes.

`tax_audit_logs` is the append-only Tax audit log (#969). Staff read only their own organization's entries and `TenantScope.as_tax_system` reads all of them; entries with no organization are visible only to `as_tax_system`. `payroll_app` holds `SELECT` only, so `db/rls_runtime_role.sql` re-revokes its writes after the blanket grant, and BEFORE UPDATE OR DELETE and BEFORE TRUNCATE triggers refuse changes even if grants drift. Every write goes through the `SECURITY DEFINER` `tax_audit_log_append`, which accepts only the active Tax scope's organization (any organization before a scope, for denials) and accepts `occurred_at` and `legacy_*` fields only inside `as_tax_system`. Every `as_tax_system` entry appends an entry with its actor and reason before its block runs, and doesn't run the block if that write fails.

`tax_staff_grant_lookup(user_id, organization_id)` (#970) is the `SECURITY DEFINER` read every Tax Practice request makes, uncached, before entering `TenantScope.with_tax_staff`. It returns only the one active grant (id, organization, user, Tax role and status) of an active staff login in that organization (never an employee, client or employee-app role), and inside a tenant scope only for that scope's own organization. `payroll_app` holds `EXECUTE` (granted in the migration and in `db/rls_runtime_role.sql`), `PUBLIC` holds nothing, and `verify_isolated_runtime!` checks its attributes and grantees with the other isolated functions.

The Tax Client Master and service catalog tables (#971: `tax_clients`, `tax_client_contacts`, `tax_dependents`, `practice_service_types`, `practice_service_tasks`, `tax_client_service_types`) are Tax tables with the staff and `as_tax_system` policies. Child rows reference their client or service type through composite `(id, organization_id)` foreign keys, and `refuse_tax_organization_change` refuses moving any row to another organization, so no row can point across organizations even in SQL. `tax_intake_match_email_digest(organization_id, normalized_email)` returns only an active client's id for public intake, and `company_has_tax_or_website_links(company_id)` returns only a boolean for `OrganizationCompanyTransfer#blockers`; both are `SECURITY DEFINER` functions. The email match answers only Tax callers: the Tax system scope, a Tax staff or intake scope for its own organization, or a caller before any scope; Payroll `company` and `system`, `website_system` and a Tax portal scope get `NULL`. The company check answers before any scope, in the system scopes, in a Tax scope for that organization's companies, and in a Payroll company scope for that company. `payroll_app` holds `EXECUTE` on both through the migration and `db/rls_runtime_role.sql`, and `verify_isolated_runtime!` checks them with the other isolated functions. `TaxServiceCatalogSyncJob` copies catalog names (never client data) into the primary company's `timekeeping_work_categories`: it reads the catalog under `as_tax_system`, leaves that scope, then writes under `company`. It runs only for demo organizations until the native timekeeping switchover.

The Operations Boards and Daily Task Board tables (#977: `practice_operation_templates`, `practice_operation_template_tasks`, `practice_client_operation_assignments`, `practice_operation_cycles`, `practice_operation_tasks`, `practice_daily_tasks`) are Tax tables with the staff and `as_tax_system` policies. Every reference between them, and to tax clients, service types, tax returns and users, is a composite `(id, organization_id)` foreign key, and SECURITY INVOKER triggers keep the dependency and exclusion ID arrays inside one template or cycle. Payroll-category templates, assignments and cycles must be `legacy_readonly`, and only `as_tax_system` (the Phase 4 importer) may write `legacy_readonly` rows, so payroll runs stay on the Payroll Run Board. `PracticeOperationCycleGenerationJob` generates each day's cycles under one `as_tax_system` scope per organization with `org.tax_practice.workspace` on, reading and writing only that organization's rows; it touches no Tax table while no organization has the workspace on.

`organization_compliance_clearances` (#970) is a Payroll organization table, not a Tax table: it is in `RLS_PROTECTED_TABLES` and `RLS_ORG_PROTECTED_TABLES` and gets the same organization `company_isolation` policy as `organization_module_switches`, so `rls:enforce`, `rls:disable` and `table_status` include it. Platform admins grant and revoke clearances under `system` in `Admin::Organizations::ComplianceClearancesController`, and `OrganizationModuleSwitchService` reads it under `system` for the `org.tax_practice.*` readiness check.

Once any Tax or Website switch (`org.tax_practice.*`, `org.website.publishing`, `company.website.publishing`) is on in production, roll back **Payroll** RLS like this:

1. Use the kill switch and, if needed, `rls:disable`, exactly as in "Instant rollback" above.
2. **Keep `RLS_DATABASE_URL`** on web, worker and the employee API, and keep the guard on. Set `RLS_CONTEXT_GUARD_MODE=log` (not `off`) if the guard's raise mode caused the incident. Payroll then runs in system mode under the kill switch, or unenforced after `rls:disable`, while Tax and Website stay online and enforced by PostgreSQL.
3. Confirm `rls:status` shows `isolated_runtime.ready` true and every `isolated_runtime.tables` row with `enabled` and `forced` true. A Payroll rollback must never change that row.

Setting `RLS_CONTEXT_GUARD_MODE=off` and removing `RLS_DATABASE_URL` is a last resort, only for a defect in the guard itself. That moves Rails back to the owner connection, so `verify_isolated_runtime!` fails and every Tax and Website request returns 503 until the runtime role and guard are restored. Accept that outage explicitly before taking this step.

## Nullable company IDs

The schema audit reconciled every nullable `company_id` against the expand migration and the policy registry.

| Tables | Meaning of NULL |
| --- | --- |
| `pay_component_tax_rules` | A shared reference rule available to all company scopes. The staged SELECT policy exposes shared and same-company rules. Separate INSERT, UPDATE and DELETE policies require company ownership or explicit system mode. |
| `audit_logs` | An organization or authentication event. These records remain visible only in system mode. |
| `finance_books`, `invoice_chat_sessions`, `invoice_recipients`, `invoices`, `work_hour_client_links` | Optional company links to organization-scoped data. These tables remain exempt and keep their organization or finance book authorization. |
| `users` | A standalone `tax_only` login with no Payroll company (#970). `users_company_required_unless_tax_only` refuses NULL for every other role; `users` stays exempt, and a `tax_only` login has no Payroll company access. |

The 26 [promoted children](../api/db/migrate/support/m3_7_child_companies.rb) no longer allow NULL. The contract migration requires `company_id` after the backfill. The global reference and framework tables in the registry carry no `company_id`. The parent-protected tables derive ownership from their declared relationships.

## Module switch callers

The staff Modules endpoints use the route company's tenant scope. Work created under a module stores its activation ID. A composite foreign key prevents notification events from referencing another company's activation. Staff audit actors are user identities that can administer several companies.

The system-scoped portal dispatcher rechecks the activation under a share lock before committing a send authorization. The pending delivery ledger keeps one reservation per recipient key and activation until the provider attempt finishes. `Dispatcher::CLAIM_TIMEOUT` (10 minutes) lets another worker reclaim an ordinary stale claim. A pending reservation survives that timeout and continues to defer other batches for the same recipient and activation.

To recover, hold dispatch and verify the authorizing worker has stopped. Run the detection query through a connection inside `TenantScope.as_system(reason: "Inspect stale module send reservations")` for a cross-company sweep. For one company, use `TenantScope.with_company(company_id)` and filter by that company. Use the same scope for the repair.

```sql
SELECT id, company_id, status, claimed_at
FROM portal_notification_deliveries
WHERE module_send_authorization_key IS NOT NULL
  AND (status <> 'pending'
       OR (status = 'pending' AND claimed_at < CURRENT_TIMESTAMP - INTERVAL '10 minutes'));
```

Clear only the confirmed delivery's `module_send_authorization_key`. Preserve its attempted payload and batch key so a retry uses the same provider idempotency key. A closed activation still skips on retry.

## HTTP controllers

Paths in this table are relative to `api/app/controllers/`. The base callbacks cover record lookups, the action, serializers, audit callbacks and action-level exception handlers. The portal failure audit uses a narrow system block because it can run before authentication or after a company scope has closed. Streamed CSV exports open a system scope for each authorized batch. Clerk authentication and MFA run before business scoping. An accepted invitation checks MFA against the locked Payroll user before the system-scoped binding write. MFA denial is an organization security audit written in system mode without opening company scope.

| Controller file | RLS mode |
| --- | --- |
| `api/v1/activity_heartbeats_controller.rb` | `exempt_tables_only` for throttled user presence and daily area rollups. `company` when validating an optional pay period inside the user’s authorized company. |
| `api/v1/admin/activity_controller.rb` | `system` for admin activity overview and deploy-readiness reads scoped to the admin’s organization (or platform-wide for super admins). |
| `api/v1/admin/aire_history_approvals_controller.rb` | `company` via base scope. |
| `api/v1/admin/aire_payroll_calendars_controller.rb` | `company` via base scope. |
| `api/v1/admin/aire_payroll_cockpits_controller.rb` | `company` via base scope. |
| `api/v1/admin/annual_retirement_limits_controller.rb` | `exempt_tables_only` for the global reference read. `system` for updates and organization audit. |
| `api/v1/admin/audit_logs_controller.rb` | `system` for organization events and authorized company events. |
| `api/v1/admin/base_controller.rb` | `company` by default. `system` for organization finance and its audit. |
| `api/v1/admin/check_numbers_controller.rb` | `company` via base scope. |
| `api/v1/admin/check_print_generations_controller.rb` | `company` via base scope. |
| `api/v1/admin/check_print_runs_controller.rb` | `company` via base scope. |
| `api/v1/admin/check_register_controller.rb` | `company` via base scope. |
| `api/v1/admin/checks_controller.rb` | `company` via base scope. |
| `api/v1/admin/client_documents_controller.rb` | `company` via base scope. |
| `api/v1/admin/client_inbox_controller.rb` | `system` across the staff user’s authorized companies. |
| `api/v1/admin/client_operating_profiles_controller.rb` | `company` from the authorized route company. |
| `api/v1/admin/client_profitability_controller.rb` | `system` for org profitability across clients. |
| `api/v1/admin/companies_controller.rb` | `system` for authorized company administration, cloning and promotion. |
| `api/v1/admin/company_assignments_controller.rb` | `system` for managing assignments and org audit. |
| `api/v1/{admin,client}/employee_hr_tasks_controller.rb` | Selected company from the authorized company header. Includes paper I-9 records and CSED manual evidence and roster. |
| `api/v1/admin/hr_offboarding_options_controller.rb` | `company` from the authorized route company. |
| `api/v1/{admin,client}/company_policies_controller.rb` | Selected company from the authorized company header. |
| `api/v1/{admin,client}/employee_policies_controller.rb` | Selected company from the authorized company header. |
| `api/v1/{admin,client}/company_credential_types_controller.rb` | Selected company from the authorized company header. |
| `api/v1/{admin,client}/employee_credentials_controller.rb` | Selected company from the authorized company header. |
| `SeedHrTasksJob`, `RepairHrTasksJob`, `SendCredentialExpiryRemindersJob`, `DeactivateEmployeeCredentialsForTerminationJob` | Company ID from the queued source. Nightly repair and credential reminders discover active switches in system scope, then visit each in company scope. |
| `api/v1/admin/company_module_switches_controller.rb` | `company` from the authorized route company. |
| `api/v1/admin/companies/checklist_items_controller.rb` | `company` from the authorized route company; reads the organization's checklist defaults through the organization-scoped policy. |
| `api/v1/admin/organizations/checklist_defaults_controller.rb` | `system` for organization close-out checklist defaults; checks the route organization against the actor and any `X-Organization-Id`. |
| `api/v1/admin/organizations/compliance_clearances_controller.rb` | `system` for one organization's compliance clearances (`organization_compliance_clearances`) and their security audit; platform admins only. |
| `api/v1/admin/organizations/config_defaults_controller.rb` | `system` for one organization's firm configuration defaults (`organization_config_defaults`), after an explicit own-organization or platform-admin check; saves also read inheriting companies' operating profiles and pay periods. |
| `api/v1/admin/pay_periods/custom_checklist_items_controller.rb` | `company` via base scope. Commit, corrective paycheck and rollback write run checklist items inside their existing company scope. |
| `api/v1/admin/departments_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_bulk_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_change_requests_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_document_requirements_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_hours_evidence_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_intake_settings_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_loans_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_notes_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_payroll_fields_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_retirement_elections_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_retirement_year_inputs_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_time_records_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_wage_rates_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_work_profiles_controller.rb` | `company` via base scope. |
| `api/v1/admin/employees_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_withholding_letters_controller.rb` | `company` via base scope. Staff with client configuration access read or append same-worker letters. |
| `api/v1/admin/employee_w4_paper_entries_controller.rb` | `company` via base scope. |
| `api/v1/admin/employee_w4_assisted_sessions_controller.rb` | `company` via base scope. Enforces `hr.w4_assisted_signing`, facilitator step-up, pre-launch second-reviewer check, and audit-logged in-person masked copy issuance. |
| `api/v1/admin/employee_signed_form_uploads_controller.rb` | `company` via base scope. Enforces `hr.signed_form_uploads` + matching form switch and 8 CFR §274a.2(b)(4) I-9 verification role restriction. |
| `api/v1/admin/w4_exempt_renewals_controller.rb` | `company` via base scope. |
| `api/v1/admin/expense_payments_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/expense_vendors_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/expenses_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/filing_submitters_controller.rb` | `company` via base scope. |
| `api/v1/admin/finance_api_tokens_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/finance_books_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/finance_overviews_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/general_transmittals_controller.rb` | `company` via base scope. |
| `api/v1/admin/historical_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/historical_paycheck_adjustments_controller.rb` | `company` via base scope. |
| `api/v1/admin/historical_reports_controller.rb` | `company` via base scope. |
| `api/v1/admin/imported_pay_periods_controller.rb` | `company` via base scope. |
| `api/v1/admin/invoice_billing_profiles_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_chat_sessions_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_credit_notes_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_payments_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_receivables_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_recipients_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_recurrences_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoice_send_schedules_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/invoices_controller.rb` | `system` via admin finance scope. |
| `api/v1/admin/non_employee_checks_controller.rb` | `company` via base scope. |
| `api/v1/admin/onboarding_forms_controller.rb` | `company` via base scope. Forms tracker reads, bulk W-4 invite batches, one-person W-4 invites, paper-search records, the redo-all setting and blank-form PDFs. |
| `api/v1/admin/organizations_controller.rb` | `system` for organization administration and audit. |
| `api/v1/admin/pay_component_tax_rules_controller.rb` | `company` via base scope. |
| `api/v1/admin/pay_period_excluded_employees_controller.rb` | `company` via base scope. |
| `api/v1/admin/pay_periods_controller.rb` | `company` via base scope. |
| `api/v1/admin/pay_schedule_settings_controller.rb` | `company` via base scope. |
| `api/v1/admin/pay_stubs_controller.rb` | `company` via base scope. |
| `api/v1/admin/overrides_report_controller.rb` | `system` scope for the list and CSV. Source relations, including `federal_deposit_schedule_second_reviews`, filter by authorized company and workspace. CSV export writes an organization-level audit event with the effective filters and row count. |
| `api/v1/admin/payroll_entry_resolutions_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_fields_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_filing_records_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_filing_responsibilities_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_final_records_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_go_live_controller.rb` | `system` for setup comparisons and transfers between authorized companies. |
| `api/v1/admin/payroll_history_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_history_review_items_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_intake_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_items_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_liabilities_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_liability_center_controller.rb` | `company` via base scope. The configured evidence reader uses this scope and the supplied company ID. |
| `api/v1/admin/remittance_recordings_controller.rb` | `company` via base scope for settlements, applications and wage-delivery attestations. Recording and attestation share-lock the active module switch inside their company transaction. |
| `RemittanceSettlements::VoidPaymentRecord`, `RemittanceSettlements::FitCheckStatus`, `PayrollLiabilityPaymentGuard` and `PayrollRevisionPaymentPreflight` | Reuse the caller's company scope for settlement lookups. Void and correction use the same company lock as settlement recording. |
| `api/v1/admin/payroll_reminder_configs_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_standing_changes_controller.rb` | `company` via base scope. |
| `api/v1/admin/payroll_submission_periods_controller.rb` | `company` via base scope. |
| `api/v1/admin/portal_file_requests_controller.rb` | `company` via base scope. |
| `api/v1/admin/portal_messages_controller.rb` | `company` via base scope. |
| `api/v1/admin/portal_notification_recipients_controller.rb` | `company` via base scope. |
| `api/v1/admin/portal_threads_controller.rb` | `company` via base scope. |
| `api/v1/admin/print_history_controller.rb` | `company` via base scope. |
| `api/v1/admin/printer_profile_selections_controller.rb` | `company` via base scope. |
| `api/v1/admin/printer_profiles_controller.rb` | `company` via base scope. |
| `api/v1/admin/prior_provider_histories_controller.rb` | `company` via base scope. |
| `api/v1/admin/punch_entries_controller.rb` | `company` via base scope. |
| `api/v1/admin/record_activities_controller.rb` | `company` via base scope. |
| `api/v1/admin/reports_controller.rb` | `company` via base scope, including inserts and reads on `federal_deposit_schedule_second_reviews` for the evidence editor and Form 941 packet. |
| `api/v1/admin/tax_configs_controller.rb` | `company` via base scope. |
| `api/v1/admin/tax_year_readiness_controller.rb` | `company` via base scope. |
| `api/v1/admin/time_tracking_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/time_tracking_source_health_controller.rb` | `company` via base scope. |
| `api/v1/admin/time_tracking_sources_controller.rb` | `company` via base scope. |
| `api/v1/admin/timecard_imports_controller.rb` | `company` via base scope. |
| `api/v1/admin/timecards_controller.rb` | `company` via base scope. |
| `api/v1/admin/user_invitations_controller.rb` | `company` via base scope. |
| `api/v1/admin/users_controller.rb` | `system` for user administration and audit. |
| `api/v1/admin/year_end_box12_classifications_controller.rb` | `company` via base scope. |
| `api/v1/admin/year_end_controller.rb` | `system` for clients overview. `company` for checklist and write actions. |
| `api/v1/auth_controller.rb` | `system` for verified user’s links and accessible company capabilities. |
| `api/v1/cable_tickets_controller.rb` | `exempt_tables_only` for authorized, one-time ticket issuance. |
| `api/v1/client/base_controller.rb` | `company`. |
| `api/v1/client/departments_controller.rb` | `company` via base scope. |
| `api/v1/client/documents_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_change_requests_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_document_requirements_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_intake_settings_controller.rb` | `company` via base scope. |
| `api/v1/client/employees_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_signed_form_uploads_controller.rb` | `company` via base scope. Enforces `hr.signed_form_uploads`, `hr.w4_digital`, `hr.w4_summary`, and `hr.checklists.client_view` for W-4 scans; client viewers see W-4 metadata only and are refused raw download; all client users (managers and viewers) are refused Form I-9 scan access (`403`) until per-user client I-9 manager designation exists. |
| `api/v1/client/imported_pay_periods_controller.rb` | `company` via base scope. |
| `api/v1/client/onboarding_forms_controller.rb` | `company` via base scope. Same forms tracker actions for client managers; viewers get a reduced read-only row list and every write is refused. |
| `api/v1/client/pay_periods_controller.rb` | `company` via base scope. |
| `api/v1/client/pay_stubs_controller.rb` | `company` via base scope. |
| `api/v1/client/payroll_submission_periods_controller.rb` | `company` via base scope. |
| `api/v1/client/portal_file_requests_controller.rb` | `company` via base scope. |
| `api/v1/client/portal_messages_controller.rb` | `company` via base scope. |
| `api/v1/client/portal_threads_controller.rb` | `company` via base scope. |
| `api/v1/client/reports_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_withholding_status_controller.rb` | `company` via base scope. Client managers receive the lock-in flag for their employee on the selected rehire date. |
| `api/v1/client/w4_exempt_renewals_controller.rb` | `company` via base scope. |
| `api/v1/client/employee_w4_assisted_sessions_controller.rb` | `company` via base scope. Enforces `hr.w4_assisted_signing`, facilitator step-up, client-manager write access, and refuses in-person masked copy issuance when client-manager W-4 PDF access (`hr.w4_summary` + `hr.checklists.client_view`) is off. |
| `api/v1/assisted_w4/sessions_controller.rb` | Narrow `system` digest lookup (`launch_grant_digest` or `session_token_digest`) that immediately enters `TenantScope.with_company(session.company_id)`. Rejects client-supplied `session_id`, `employee_id`, `company_id`, and manager `Authorization` headers. |
| `api/v1/companies_controller.rb` | `system` for counts across accessible companies. |
| `api/v1/employee_portal/base_controller.rb` | `system` for the verified user’s link lookup after MFA. `company` from the authorized link. |
| `api/v1/employee_portal/context_controller.rb` | `company`. |
| `api/v1/employee_portal/w4_controller.rb` | `company` from the authorized employee link; own W-4 drafts, signatures and masked copies only. |
| `api/v1/employee_portal/w4_uploads_controller.rb` | `company` from the authorized employee link; lists and downloads only the employee's own `w4` supplemental scans when `tax_forms`, `hr.w4_digital`, and `hr.signed_form_uploads` are on. |
| `api/v1/finance/access_controller.rb` | `system` after finance book-token checks, including org audit. |
| `api/v1/form_500s_controller.rb` | `company` for the selected and authorized payroll period. |
| `api/v1/integrations/aire/cutoff_changes_controller.rb` | `system` for authenticated period discovery, then `company` for the cutoff change. |
| `api/v1/integrations/aire/events_controller.rb` | `system` for authenticated source discovery in the receiver, then `company` for receipt and dispatch. |
| `api/v1/integrations/aire/worker_statements_controller.rb` | `system` for credential matching, then `company` for statements and audit. |
| `api/v1/notification_settings_controller.rb` | `system` for authorized delivery history and organization-level audit. |
| `api/v1/public/tenant_branding_controller.rb` | `system` for the public subdomain registry cache fill, exposing public branding only. |
| `api/v1/tax_practice/base_controller.rb` | No Payroll scope. `exempt_tables_only` for authentication and the organization; `tax_staff_grant_lookup` and `organization_module_runtime_state` before any scope; then `TenantScope.with_tax_staff` for the action. Denials and reads go to `tax_audit_logs` only. |
| `api/v1/tax_practice/clients_controller.rb`, `client_contacts_controller.rb`, `client_dependents_controller.rb`, `client_service_types_controller.rb`, `service_types_controller.rb`, `service_tasks_controller.rb`, `client_imports_controller.rb` | Inherit `TaxPractice::BaseController`: `TenantScope.with_tax_staff` only. Client import takes the organization lock through `OrganizationLock`. |
| `application_controller.rb` | `exempt_tables_only` for base identity context. `system` for invitation binding and session audit. |
| `health/dependencies_controller.rb` | `exempt_tables_only` for database and queue health probes. |

## Cable

| Caller | RLS mode |
| --- | --- |
| `ApplicationCable::Connection` | `exempt_tables_only` for ticket consumption and authorization. `system` for a denied MFA attempt’s organization audit. |
| `ApplicationCable::Channel` | `exempt_tables_only` for base connection accessors. |
| `ClientPortalThreadChannel` | `exempt_tables_only` for subscribe and delivery rechecks. Broadcast serialization uses `company` from the thread, or an existing `system` scope for a batch. |
| `ClientInboxChannel` | `exempt_tables_only` for organization membership and a data-free invalidation stream. |

## Jobs

Paths are relative to `api/app/jobs/`. The scope covers Active Job deserialization, execution and retry/discard handlers. A standalone record-ID job uses trusted queued IDs in system mode. When an existing tenant runs such work inline, its company scope continues to constrain the lookup.

| File | RLS mode |
| --- | --- |
| `aire_history_operation_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_manual_allocation_sync_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_payroll_acknowledgement_dispatch_job.rb` | `system` for batch, clone or dispatch work. |
| `aire_payroll_calendar_delivery_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_payroll_calendar_dispatch_job.rb` | `system` for batch, clone or dispatch work. |
| `aire_payroll_calendar_source_refresh_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_payroll_entry_status_sync_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_payroll_event_verification_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `aire_payroll_status_sync_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `application_job.rb` | `exempt_tables_only`. |
| `check_print_generation_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `check_print_generation_recovery_job.rb` | `system` for batch, clone or dispatch work. |
| `client_document_scan_recovery_job.rb` | `system` for batch, clone or dispatch work. |
| `connected_payroll_job.rb` | `exempt_tables_only`. |
| `expire_practice_portal_access_job.rb` | `system` for batch, clone or dispatch work. |
| `generate_client_document_preview_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `historical_client_bootstrap_dispatch_job.rb` | `system` for batch, clone or dispatch work. |
| `invoice_recurrence_dispatch_job.rb` | `system` to read Firm Operations entitlements (`organization_entitlements`); skips organizations enforced without `org.firm_ops`. |
| `invoice_send_dispatch_job.rb` | `system` to read Firm Operations entitlements (`organization_entitlements`); skips organizations enforced without `org.firm_ops`. |
| `invoice_send_job.rb` | `system` to read Firm Operations entitlements (`organization_entitlements`); skips organizations enforced without `org.firm_ops`. |
| `onboarding_form_batch_job.rb` | `company` (first argument is the company ID). Sends one bulk W-4 invite batch under a per-company advisory lock. |
| `seed_w4_hire_task_job.rb` | `company` from the source company and pinned Digital W-4 activation. |
| `remind_w4_exempt_renewals_job.rb` | `system` to discover open Digital W-4 activations, then `company` for candidates and notification writes. |
| `delete_expired_w4_drafts_job.rb` | `system` for the expiry cutoff. |
| `lapse_expired_w4_exemptions_job.rb` | `system` for active `hr.w4_digital` switch discovery, then `company` per active company. |
| `migration_rehearsal/clone_job.rb` | `system` for batch, clone or dispatch work. |
| `ocr_process_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `portal_notification_dispatch_job.rb` | `system` for batch, clone or dispatch work. |
| `portal_upload_cleanup_job.rb` | `system` for batch, clone or dispatch work; verifies no committed signed-form upload or W-4 signature references a key before deleting. |
| `practice_operation_cycle_generation_job.rb` | `as_tax_system` per organization with `org.tax_practice.workspace` on, reading and writing only that organization's Operations Board rows; nothing while no organization has the workspace on. |
| `queue_durability_probe_job.rb` | `exempt_tables_only`. |
| `quickbooks_history/client_bootstrap_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `quickbooks_history/cutover_verification_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `revoke_payroll_access_job.rb` | `exempt_tables_only`. |
| `scan_client_document_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `send_payroll_reminders_job.rb` | `system` for batch, clone or dispatch work. |
| `send_user_invite_email_job.rb` | `exempt_tables_only`. |
| `sync_effective_compensation_job.rb` | `system` for batch, clone or dispatch work. |
| `tax_service_catalog_sync_job.rb` | `as_tax_system` to read the organization's service catalog, then `company` for the primary company's work categories; never nested. Demo organizations only until the native timekeeping switchover. |
| `tax_work_hours_import_job.rb` | `system` to read Firm Operations entitlements (`organization_entitlements`); skips organizations enforced without `org.firm_ops`. |
| `tax_work_hours_nightly_refresh_job.rb` | `system` to read Firm Operations entitlements (`organization_entitlements`); skips organizations enforced without `org.firm_ops`. |
| `test_workspace/clone_job.rb` | `system` for batch, clone or dispatch work. |
| `time_tracking_correction_receipt_job.rb` | `system` for the queued ID, existing `company` when called inline in a tenant scope. |
| `training_replay/clone_job.rb` | `system` for batch, clone or dispatch work. |
| `year_end_efile_check_job.rb` | `company` from the queued company argument. |

### Recurring scheduler entries

| Entry | Job or command | RLS mode |
| --- | --- | --- |
| `expire_practice_portal_access` | `ExpirePracticePortalAccessJob` | `system` |
| `retry_portal_upload_cleanups` | `PortalUploadCleanupJob` | `system` |
| `sync_effective_compensation` | `SyncEffectiveCompensationJob` | `system` |
| `remind_w4_exempt_renewals` | `RemindW4ExemptRenewalsJob` | `system` for activation discovery, then `company` per active company |
| `delete_expired_w4_drafts` | `DeleteExpiredW4DraftsJob` | `system` |
| `lapse_expired_w4_exemptions` | `LapseExpiredW4ExemptionsJob` | `system` for switch discovery, then `company` per active company |
| `send_payroll_reminders` | `SendPayrollRemindersJob` | `system` |
| `send_credential_expiry_reminders` | `SendCredentialExpiryRemindersJob` | `system` for switch discovery, then `company` per active company |
| `refresh_tax_work_hours` | `TaxWorkHoursNightlyRefreshJob` | `system` |
| `create_recurring_invoice_drafts` | `InvoiceRecurrenceDispatchJob` | `system` |
| `dispatch_scheduled_invoice_emails` | `InvoiceSendDispatchJob` | `system` |
| `dispatch_aire_payroll_acknowledgements` | `AirePayrollAcknowledgementDispatchJob` | `system` |
| `dispatch_aire_payroll_calendar_sync` | `AirePayrollCalendarDispatchJob` | `system` |
| `dispatch_historical_client_bootstraps` | `HistoricalClientBootstrapDispatchJob` | `system` |
| `recover_abandoned_check_print_generations` | `CheckPrintGenerationRecoveryJob` | `system` |
| `recover_pending_client_document_scans` | `ClientDocumentScanRecoveryJob` | `system` |
| `dispatch_portal_notifications` | `PortalNotificationDispatchJob` | `system` |
| `clear_solid_queue_finished_jobs` | `SolidQueue::Job.clear_finished_in_batches` | `exempt_tables_only` |

## Cross-company and other scoped services

| Caller | RLS mode |
| --- | --- |
| `year_end/input_revision.rb` | `company` for a single company, `system` for authorized batches. An existing system reader keeps its scope. Includes payroll history review items and Box 12 classifications. |
| `YearEnd::ClientsOverview` | `system` for grouped year-end status across the user’s accessible companies. |
| `audit_log_presenter.rb` | `system` for standalone authorized multi-company preloads. Reuses the caller’s `company` or `system` scope for presenting logs. |
| `ClientInboxQuery` | `system` through the client inbox controller, with per-company authorization predicates. |
| `TenantSubdomainRegistry` | `system` on the effective registry cache fill, used by CORS, Clerk origin verification and public branding. |
| `AirePayrollEvents::Receiver` | `system` for source authentication, `company` for the authenticated event. |
| `StagingCloneContainment` | `system` for quarantine, configuration and validation of a contained staging clone. `exempt_tables_only` for queue schema probes. The clone manifest is staging infrastructure. |
| `EncryptedDataReadiness`, `ProductionReadiness`, `StagingReadiness` | `system` for across-company encrypted reads and integration destinations. `exempt_tables_only` for dependency probes. |
| `PayrollAccess::SessionRevoker`, `CableTicketService` | `exempt_tables_only` for revocation and connection handshakes. Ticket denial audits use `system` via `MfaPolicy`. |
| M3-4 compensation writers, wage-rate versions and history reader | `company` during staff/client payroll setup, with existing `system` scope for authorized clone and reconciliation flows. |
| Client operating profile updates and parity checks | `company` for edits and lookups. `system` for operator parity checks and registry discovery. |
| `PayrollHistoryReview` detection and resolution | `company` for admin review and the operator detector. `system` for grouped year-end reads. |
| M3-8 request telemetry, process roles, shared rate limiting and queue health | `exempt_tables_only` for telemetry, Solid Queue and cache probes. The tenant-origin registry has its own scope. |
| `W4AssistedSigning.facilitator_session_fenced?` | Narrow `system` existence check (`assisted_by_user_id` + `manager_session_ref_sha256` with `redemption_attempted_at IS NOT NULL`) inside `ClerkAuthenticatable` and `EmployeePortalRequestContext` to reject already-issued manager/dual-role JWTs immediately after assisted W-4 handoff revocation. |

## Rake tasks

| Task | RLS mode |
| --- | --- |
| `aire_lock_rollout:configure` | `system` |
| `aire_lock_rollout:preview_historical_imports` | `system` |
| `aire_rollout:apply` | `system` |
| `aire_rollout:configure_categories` | `system` |
| `aire_rollout:ensure_complete` | `system` |
| `aire_rollout:export` | `system` |
| `aire_rollout:preview` | `system` |
| `clerk:cutover:apply` | `system` |
| `clerk:cutover:build_import` | `exempt_tables_only` |
| `clerk:cutover:build_manifest` | `exempt_tables_only` |
| `clerk:cutover:dry_run` | `exempt_tables_only` |
| `clerk:cutover:inventory` | `exempt_tables_only` |
| `clerk:cutover:preflight` | `exempt_tables_only` |
| `clerk:cutover:rollback` | `system` |
| `clerk:jwks:clear` | `exempt_tables_only` |
| `compensation:lint_writes` | `exempt_tables_only` |
| `compensation:reconcile_rollout` | `system` |
| `compensation:sync_effective` | `system` |
| `connected_payroll:status` | `exempt_tables_only` |
| `db:clear_advisory_locks` | `exempt_tables_only` |
| `db:integrity` | `exempt_tables_only` |
| `db:safe_prepare` | `exempt_tables_only` |
| `e2e:seed` | `system` |
| `employees:decrypt_contractor_eins` | `system` |
| `employees:encrypt_contractor_eins` | `system` |
| `mosa:rebuild` | `system` |
| `operating_profiles:parity` | `system` |
| `operations:queue_probe:cleanup` | `exempt_tables_only` |
| `operations:queue_probe:enqueue` | `exempt_tables_only` |
| `operations:queue_probe:replay` | `exempt_tables_only` |
| `operations:queue_probe:status` | `exempt_tables_only` |
| `payroll:fica_legacy:inventory` | `system` |
| `payroll:fica_legacy:reconcile_imports` | `system` |
| `payroll:fica_legacy:recover` | `system` |
| `payroll:fica_legacy:review_sources` | `system` |
| `payroll:legacy_check_voids` | `system` |
| `payroll:legacy_employer_benefits:inventory` | `system` |
| `payroll:legacy_empty:apply` | `system` |
| `payroll:legacy_empty:preview` | `system` |
| `payroll_child_companies:backfill` | `system` |
| `payroll_child_companies:verify` | `system` |
| `payroll_history_review:detect` | `company` |
| `payroll_liabilities:backfill` | `system` |
| `production:readiness` | `system` |
| `quickbooks_history:import` | `system` |
| `rls:disable` | `exempt_tables_only` |
| `rls:enforce` | `exempt_tables_only` |
| `rls:install` | `exempt_tables_only` |
| `rls:shadow_report` | `exempt_tables_only` |
| `rls:status` | `exempt_tables_only` |
| `solid_queue:setup` | `exempt_tables_only` |
| `staging:clone:configure` | `system` |
| `staging:clone:quarantine` | `system` |
| `staging:clone:verify` | `system` |
| `staging:readiness` | `system` |
| `timekeeping:aire_salary_backfill` | `system` |
| `year_end:wage_impact` | `system` |

Rails schema tasks and `rls:install`, `rls:enforce` and `rls:disable` operate on catalog or DDL through the owner connection. The status and shadow report tasks inspect metadata or exported events. Operational scripts accessing protected data use their matching scoped Rake entry point.

The Rake re-audit traced task calls into their services. `mosa:rebuild` scopes tenant payroll and compensation writes including employees, deduction types and employee deductions. `production:readiness` enters system scope for the open pay-period scan and the other readiness probes that span companies. Clerk inventory and dry-run use identity tables, and the import builder only reads files. Clerk apply and rollback retain system mode for audit writes. Queue probes use operational and Solid Queue tables. Staging readiness and containment open scopes in their services. Owner schema tasks run with the guard off.

## Verification boundary

The backend suite defaults to guard mode `raise`. Request and Active Job entry points and `:rls` examples have no implicit tenant scope. Legacy fixture setup and direct unit calls use the test owner exemption. The isolation spec uses direct sessions and temporarily enables the staged policy in a rollback-only test transaction. CI's transaction-lock lane uses a real PgBouncer service in transaction mode, separate from session-based tenant scoping. The production shadow run is still needed to observe live callers and direct-connection usage.

### Federal deposit schedule determinations

| Caller | Scope | Operation |
| --- | --- | --- |
| Staff quarterly report and evidence editor | company | Read the selected company's current and preceding effective years. Save evidence for the selected company and year only. |
| Client quarterly preparation report | company | Read the determination to compute line 16. The client payload excludes the filed evidence, source references and reviewer. |
| Quarterly filing readiness and submission | company | Recheck the same company's current evidence before federal sign-off or recording a submission. |
| C6 date projection accessor | company | Read by explicit company and year. The caller owns scope establishment. |

The migration stages the company policy and mirrors the existing enforcement phase.

### W-4 review and evidence (W4-3)

| Table | Callers and scope |
| --- | --- |
| `employee_w4_assisted_sessions` | `company` for launch, replacement, step recording, signing, cancellation, and copy-issuance audit. Grant redemption, abort, step, sign, and cancel resolve the session ID and company ID by SHA-256 digest in a narrow `TenantScope.as_system` lookup, then immediately open `TenantScope.with_company(company_id)` before reading or writing any tenant data. Lifecycle triggers refuse deletion, truncation, and mutation of launch facts or terminal rows. |
| `employee_w4_drafts` | `company`. The employee W-4 controller uses the verified active link and scopes every draft read and write to that worker and signer. Link closure and reassignment delete the draft through a trigger. `system`. The daily cleanup job only deletes expired drafts. |
| `employee_w4_signatures` | `company`. `W4ReviewSubmission` locks the company and worker before inserting evidence through the signer. Staff reads use the company-scoped W-4 review controller. The SSN replacement callback looks up fingerprint versions for the same worker. |
| `w4_ceremony_versions` | `company`. The signing services and readiness panels select versions for the current company. Signature creation binds the ceremony version and digest. Wording is append-only. `system`. The company directory checks assisted signing readiness only for accessible companies with both W-4 modules open. Employee app early-access and stop actions compute readiness for the selected company while operating in the organization-wide system scope. These responses expose readiness, without returning the ceremony text. |
| `employee_tax_id_history` | `company` (and `system` during authorized `MigrationPromotion::W4EvidencePromoter` rehearsal-to-live promotion). The employee SSN replacement callback writes prior encrypted values for previously signed forms using a transaction-local insert policy (`replace`). The audited W-4 agency copy opens the W-4 read policy (`agency_copy`), and rehearsal promotion copies W-4 SSN history (`w9_tin_key IS NULL`) using `agency_copy`/`replace` inside `Rails.logger.silence` while verifying promoted signatures. W-9 signing captures one encrypted version per worker, TIN type and fingerprint key version under a separate insert flag. Only the audited W-9 agency copy and review Apply open the W-9 read policy. All modes require tenant scope, and the W-4 and W-9 flags select disjoint rows. |
| `employee_tin_match_results` | `company`. Append-only IRS TIN Matching results staff record (`Admin::EmployeeTinMatchResultsController` through `TinMatchStatus.record!`), read through `TinMatchStatus.for` and `TinMatchStatus.for_many` (W-9 review details, the TIN match endpoint, the year-end checklist and the 1099 inputs fingerprint) in the active company context. `system`: `YearEnd::ClientsOverview` calls `TinMatchStatus.for_many` inside `TenantScope.as_system` ("Read year-end status across authorized companies"); that one query is filtered by the listed payees' `company_id` and `employee_id`, which come from the companies the user can open. Holds no taxpayer ID or name: only the keyed TIN fingerprint and key version and a keyed name hash. |
| `employee_change_requests`, `employee_signed_form_uploads`, `employee_w4_elections` | `company`. Staff queue and PDF endpoints, client paper entry and uploads and payroll approval/commit run in the active company context. Exempt lapse and due-review reminders discover candidate companies in a reason-tagged system scope and run one company at a time. Links are scoped to the same worker. |

### Digital W-9 (W9-1)

| Table | Callers and scope |
| --- | --- |
| `w9_ceremony_versions` | `global` (`RLS_GLOBAL_TABLES`). Append-only global Form W-9 (Rev. March 2024) Part II certification text and program notice versions; read during contractor signing and invite creation. |
| `employee_w9_invites` | `company` (plus a narrow `system` lookup in `Public::W9InvitesController` that reads only the ID and company for one credential digest: the emailed token, the link session or the verified session, then enters `TenantScope.with_company`). Staff and client managers confirm the profile email under company, worker and actor locks. Every public action locks company, worker, then invite, and rechecks the link. `W9Routes.close_others!` closes the other open links, with a reason, when one route finishes or the worker's record changes. The audited employee email-change flow still revokes pending invites itself. |
| `employee_w9_submissions` | `company`. Append-only contractor e-signed and paper-upload Form W-9 evidence. A same-worker foreign key references the immutable TIN version in `employee_tax_id_history`. Submissions contain the masked payload and requester text. |
| `employee_w9_review_requests` | `company`. Staff and client manager review queue (`Admin::W9ReviewsController`, `Client::W9ReviewsController`), apply, invalidation, and 60-day `"Applied For"` follow-up tracking run in the active company context. `system`: `SendW9TinReplacedNoticeJob` (`rls_mode :system`) sends the contractor's notice after an Apply that replaced a taxpayer ID, and, as the recurring sweep, finds notices still owed from `employee_w9#applied` audit rows. It locks one review by ID (`FOR UPDATE SKIP LOCKED` in the sweep), reads that review's audit rows filtered by its `company_id`, and writes one outcome audit row for that company. It reads no TIN. `SendW9QuarantinedNoticeJob` (`rls_mode :system`) emails the organization's admins after a quarantine and, as the recurring sweep, finds quarantined reviews still owed a notice. It reads one review by ID and its outcome audit rows, writes one outcome audit row for that company, and reads nothing from the form. |
| `onboarding_form_requests` | `company`. One row per W-9 (later W-4) request, written inside the company → employee lock by `OnboardingFormRequests` (from `W9InviteService.create!`, `W9Routes.close_others!`, the cancel service, Close intake and **Request a W-9 first**) and read by the staff and client form-request endpoints (`Admin::W9IntakeContractorsController`, `Client::W9IntakeContractorsController`) in the active company context. Same-company composite keys to the worker, the W-9 link and the app link. Holds no contact details or taxpayer IDs. |

### Onboarding forms tracker (MVP-1)

| Table | Callers and scope |
| --- | --- |
| `onboarding_form_settings` | `company`. One row per company holding the "ask everyone for a new form" date. Staff and client managers change it through `OnboardingForms::Settings`; the tracker reads it. |
| `onboarding_form_batches` | `company`. Bulk W-4 invite batches (1 to 50 people, one running per company). Created by `OnboardingForms::Batch.start!` after a direct second factor; processed by `OnboardingFormBatchJob` in the batch's company. |
| `onboarding_form_sends` | `company`. One row per W-4 request sent or queued (bulk or one person), with channel, wording and status. Composite foreign keys keep the employee, batch and account link in the same company. |
| `employee_form_searches` | `company`. Append-only "searched, not found" records for a missing paper W-4 or W-9 (trigger `employee_form_searches_append_only`). Written by `OnboardingForms::PaperSearch`; read by the tracker. No taxpayer IDs. |

### Company break types (W-B1)

| Table | Callers and scope |
| --- | --- |
| `timekeeping_break_types` | `company`. A company's own break types (name, kind, paid, length, unpaid minimum; unpaid only for a meal of 30+ minutes, checked in the database). Staff (`Admin::TimekeepingPolicySettingsController`, the staff kiosks page) and client managers (`Client::TimekeepingBreakSettingsController`) save them through `Timekeeping::BreakTypes.save!` under the policy-setting lock and version; archived, never deleted. Read in the company context by the phone clock (`EmployeePortal::ClockController`), the kiosk (`Kiosk::KiosksController`, inside `TenantScope.with_company` for the paired device's company) and staff-assisted entry, which snapshot a type's kind, minimum and name onto the break at break start. `timekeeping_breaks.company_break_type_id` references it through the composite `(id, company_id)` key. |

### Withholding letters and follow-up (W4-5)

| Table | Callers and scope |
|---|---|
| `employee_withholding_letters` | `company`. Staff create/read under the active company. Payroll, W-4 paper entry and review, the employee's verified signing link, and rehire status use the same-worker timeline. Corrections append new evidence. |
| `employee_w4_elections`, `employee_hr_tasks` | `company`. Staff record the letter, any agency election, and the copy task in one transaction. Company-scoped hire and rehire jobs pin the Digital W-4 activation. |
| `portal_notification_events`, `portal_notification_deliveries` | `company`. W-4 receipt, decision, renewal, and lapse events record dates and IDs. The dispatcher rechecks access and the active switch before sending. |
