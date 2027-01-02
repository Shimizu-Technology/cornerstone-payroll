# p4.08 · Tax Practice live cutover

Move **one firm** from `cornerstone-tax` to Payroll Tax Practice. Use the
[write fence and drain runbook](TAX_CUTOVER_WRITE_FENCE_AND_DRAIN.md) for the
isolated `p4.07` rehearsal and fence internals. For production, follow the order
here, including the email hold and the [rollback decision](#rollback-decision).

One operator makes changes. One reviewer verifies each target and result
before proceeding. Stop on a failed or unknown gate. Keep a private
cutover log of **counts, IDs, booleans and timings only**. Record start and end
times, scope IDs, approval IDs and pass/fail for each step. Never copy names,
addresses, email, taxpayer data, tokens, invite links, raw reports, exports,
session claims or console transcripts into logs, tickets, chat or this repo.

Use the approved production Payroll runtime for Ruby blocks, outside any
existing tenant scope, with result echo and debug logging off. Replace
placeholders privately. Use authenticated admin requests for changes that
require a human session. Never construct MFA claims or use Clerk `act` or
View-As. Recheck the following bindings in each new session.

```ruby
organization = Organization.find(<org_id>)
actor = User.find(<actor_user_id>)
tax_admin = User.find(<tax_admin_user_id>)
raise unless organization.active? && !organization.demo? && actor.active? && tax_admin.active?
raise unless TaxStaffAccessGrant.lookup_active(user_id: tax_admin.id, organization_id: organization.id)&.admin?
```

Use the operator's active staff account for `actor` and an authorized firm
account with an active `tax_role: "admin"` grant for `tax_admin`. Verify the
operator has Payroll access and the roles below. A platform role alone does
not confer the Tax grant.

## Hard go/no-go gates

Check each gate before its dependent step and again before 11A.
**Any unchecked box means no window.**

- [ ] Finish the year-end filings due Feb 1 before moving Tax. Choose the
  first quiet window that meets these gates and falls outside the weekend
  when AIRE starts its time clock. D-3 means three days before the move day.
- [ ] The `p4.07` real-snapshot rehearsal passed history, both migration passes,
  all 23 tables, document verification, backfill and invitation preview. The
  fence rollback drill restored service in **< 5 minutes**. Budget the mandatory
  65-minute drain plus the measured work from the private rehearsal report,
  smoke checks and rollback margin.
- [ ] The deployed build has released `timekeeping.phone_clock` out of
  `ModuleSwitch::DEMO_ONLY_KEYS` for live companies. Require
  `ModuleSwitch.demo_only_key?("timekeeping.phone_clock") == false` in the
  production Payroll console. #1308 (merged) removed it from the list on
  `main` and gates real-company activation; confirm the deployed build includes
  it. PR #1276's `RehearsalDeployment.rehearsal_time_history_allowed?` exception is **isolated
  rehearsal only**. Never use it, rehearsal settings or any rehearsal rake
  task in production.
- [ ] If historical `unassigned_time` needs bulk acceptance, verify the deployed
  build includes #1300 (`p2.18`, merged), which adds audited bulk `accept_as_is`
  for open `unassigned_time` items (#841): the Staff Time History bulk action
  (`POST /api/v1/admin/timekeeping_staff_time_history/items/bulk_accept_unassigned`)
  or the dry-run-first `staff_time_history:bulk_accept_unassigned` task. For the
  task, privately supply `COMPANY_ID`, `EXPECTED_COMPANY_NAME`, `EXPECTED_COUNT`
  and `REASON`. Run without `APPLY` first. Match the database target and open
  item count before rerunning with `APPLY=true` and `ACTOR_USER_ID` for an
  authorized firm admin. Stop if bulk is needed and the deployed build lacks it.
- [ ] Both apps have the rehearsed changes and all required migrations. In
  production, `DatabaseIntegrity.verify!` and
  `RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)` pass
  without overrides, and `RlsContextGuard.enabled?` is true.
- [ ] The **Tax-specific portal email hold** (`TaxPortal::EmailHold`, #1313) is
  deployed before Step 5 records clearance, and therefore before live Step 10
  (`org.tax_practice.client_portal` activation). It holds **every Tax email
  to a client** (portal invitations, stage notices, requests for papers and
  bills) independently of the deployment-wide
  `PORTAL_EMAIL_NOTIFICATIONS_ENABLED` flag. That flag gates live Payroll,
  Employee, W-9 and Website notifications for every firm sharing the
  deployment, so it cannot serve as the Tax hold. The hold fails closed: an
  organization is held unless its ID is listed in
  `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` (comma-separated organization
  IDs, for example `1` or `1,3`). An unset or blank value holds every
  organization, and any malformed entry (`*`, `all`, `01`, a trailing comma)
  holds every organization. Verify the hold is on before Step 10 and stays on
  through Step 11 (see [Verify the Tax email hold](#verify-the-tax-email-hold)).
- [ ] The operator and firm leadership jointly approve the quiet window,
  rollback deadline and traffic plan (`gate-p4-a2`). Staff know when to stop
  entering time. Confirm authorized J2 and J3 test access and verify Steps
  1–10 before the drain.

### Verify the Tax email hold

In the Payroll production console:

```ruby
TaxPortal::EmailHold.status_for(organization)
# held:     { organization_id: <id>, held: true, released: false, reason: "env_unset" }
#           (or "organization_not_released" while other firms are listed)
# released: { organization_id: <id>, held: false, released: true, reason: "released" }
```

Stop if `reason` is `"invalid_configuration"`: the list is malformed and every
firm's Tax email is held until it is fixed. While held,
`TaxPortal::InviteEmail.deliver` returns `:held` without sending, the
onboarding campaign's send refuses before converting any link, and stage
notices, requests for papers and bills are skipped with `email_on_hold`. Held
invitations, campaign sends and notices are recorded in `tax_audit_logs` as
denied `security` entries (`tax_portal_email#held`,
`tax_portal_onboarding_campaign#held`, `tax_stage_notice#held`) with IDs and a
reason code only. After the portal is on, the campaign's dry run
reports `email_held: true` while the email hold is active.

## D-3 · dark staging, no downtime

Keep legacy traffic in place. Save prior settings privately for reversal.
Keep the portal off. Leave the invitation preview for Step 11D, after the
links are migrated.
**Dark means access is held externally.** Enabled switches can accept real
traffic. Keep staff, clock users, public intake, portal users and automated
business writers off the new paths until release. Verify those holds before
enabling anything. If a live write slips through, use the rollback decision
immediately.

### Step 1 · Prepare infrastructure

- Stage DNS, TLS and Clerk Allowed Subdomains for the approved sign-in hosts.
  Verify the portal at `<portal_host_label>.portal.<base_domain>` using
  `TAX_PORTAL_BASE_DOMAIN` and the site at `<site_host_label>.sites.<base_domain>`
  using `TENANT_SITES_BASE_DOMAIN`. Check routing and certificates without
  moving the old hostname. Prepare its switch to the published site.
- Configure `WEBSITE_PUBLISHER=netlify`, `NETLIFY_API_URL`,
  `NETLIFY_API_TOKEN`, `NETLIFY_SITE_NAME_PREFIX` and plain HTTPS origins for
  `WEBSITE_PUBLIC_API_ORIGIN` and `FRONTEND_URL` on the web and publish
  workers. Require `WebsitePublisher.configured?` and a working publish worker.
- Verify [private Tax storage and scanning](TAX_STORAGE_AND_MALWARE_SCANNING.md)
  on the API and workers. Use a dedicated `TAX_DOCUMENTS_BUCKET` with separate
  quarantine and vault prefixes, a separate `TAX_BACKUP_S3_BUCKET` and a
  dedicated `UPLOAD_SCAN_BUCKET` with GuardDuty result tagging. Set
  `UPLOAD_SCANNER=guardduty`. Verify the scan worker and backup path.
  Live `production:readiness` must show a worker polling the
  `tax_documents` queue, where scans, Tax backups and quarantine cleanup run,
  and `/health/dependencies` must return `200`.
- If the office uses a front-desk tablet for walk-in intake, a Tax admin makes
  a tablet code in Tax Practice settings and pastes it on the tablet's
  front-desk intake page, so it gets 300 intake submissions an hour instead of
  30 ([readiness checklist](../PRODUCTION_READINESS_CHECKLIST.md#tax-intake-front-desk-tablet-limit)).
- Configure and verify the sender, but **do not flip
  `PORTAL_EMAIL_NOTIFICATIONS_ENABLED` to `false`** for dark pre-staging on a
  multi-firm production deployment. The flag is deployment-wide: setting it to
  `false` skips live Payroll, Employee and W-9 notifications for the other
  firms, and skipped notifications do not replay. During dark pre-staging
  `org.tax_practice.workspace` and `org.tax_practice.client_portal` stay off,
  and `TaxMigration::PortalOnboardingCampaign` refuses while `client_portal` is
  off, so the switches already prevent Tax email delivery. Keep the firm's
  organization ID out of `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` (the Tax
  email hold, #1313) from before Step 10 through Step 11. Keep legacy read
  access, the signed choices and history feeds, and the protected migration
  inputs ready.
- Verify the expected active legacy staff bindings and historical exclusions.
  The migrator needs each active legacy staff member's exact `payroll_user_id`
  and `payroll_grant_id` for this organization. Missing, stale or unlinked
  bindings leave historical attribution only. Review the expected counts
  before the window so table parity alone cannot hide a missing staff binding.

To unwind, remove only the staged routes and restore prior configuration.
Preserve stored objects, backups and the existing production routes.

### Step 2 · Entitle the organization

**Check for pre-existing clearance first.** Before staging Step 2 entitlements
and the Step 6 portal host label, check
`OrganizationComplianceClearance.active_for?(organization, "tax_practice_counsel")`.
Read the clearance through Platform Admin or in a Payroll
`TenantScope.as_system` block with a cutover reason.
If a valid clearance already exists, the clearance-only activation lock below
will not be in effect once Steps 2 and 6 are staged: confirm
`TaxPortal::EmailHold.status_for(organization)` reports `held: true` and all
access holds are verified before proceeding.

For both entitlement steps use Platform Admin as a `super_admin`
(`:manage_platform`) in your own session. Preview with `dry_run: true`, check
the proposed scope and conflicts, then apply with a reason and fresh MFA.
Use the same process for reversal. Stop on unexpected downgrade effects.

Add `org.tax_practice` to the existing `OrganizationEntitlement` list
`enabled_module_keys` for `<org_id>`. Preserve the other keys. Verify effective
`org.website` through the implication in `PlatformModuleCatalog`. Confirm
`org.firm_ops` permits the Client profitability writes needed in Step 8.

**Include `org.firm_ops` alongside `org.tax_practice`.** This applies when you
assign `OrganizationEntitlement` for the first time and whenever you update
`enabled_module_keys` for a firm already using Firm Operations (open invoices,
draft transmittals, Client profitability settings). First-time assignments
default to `advisory` mode, which still permits access, while enforced
entitlements block or turn off omitted modules; in either mode, read the
`dry_run: true` preview first and confirm nothing in use will be turned off
before you apply.

**Undo** after closing dependent switches by restoring the previous list.

### Step 3 · Entitle the practice company

Under the same `:manage_platform` gate, verify access to `<practice_company_id>`
and confirm it is the firm's active, live operating company selected in
Client profitability settings. Exclude demos and practice copies. Set the
`CompanyEntitlement` plan (`plan_key`) to `workforce_suite` if needed. Verify
`company.portals_and_hr` and `company.timekeeping` are effective. Timekeeping
is part of that tier. Preserve the payer, limits and existing add-ons.

**Undo** by closing the new company switch first and restoring the prior plan.

### Step 4 · Check Tax settings and consent versions

Review `TaxPracticeSetting` against the approved policy. Check
`hosting_region_policy`, `self_approval_policy` (`nobody`,
`admins_with_reason`, the default, or `anyone_with_reason`), return, archive,
consent and audit retention, intake expiry, backup retention and
`default_consent_expiry_days`. For `us_only`,
match the four expected regions to `TAX_STORAGE_REGION`, `TAX_BACKUP_S3_REGION`,
`UPLOAD_SCAN_REGION` and `TAX_DATABASE_REGION`. Each must be configured and
US-based, as must `RENDER_REGION` if present. Do not relax policy to get a pass.

Run these region, storage and scanner checks in the **production Payroll
web service console** so they read the environment used by live requests.

```ruby
policy = TaxPracticeSetting.lookup_region_policy(organization)
raise unless TaxComplianceRegionCheck.evaluate(setting: policy, demo: false).passed?
raise unless TaxDocumentStorage.configuration_failure.nil?
raise unless TaxDocumentScanner.readiness_failure.nil?
```

The lookup returns defaults if there is no row. Check the retention settings and
each approved §7216 text version in the firm's audited Tax scope. Versions
belong to `TaxComplianceTemplate`, separate from the settings row. Bind
`approved_versions` to the approved map of consent keys to template version
strings, `approved_retention` to the approved map of retention field names
to counts (string keys for both), and `approved_self_approval_policy` to the
firm's choice of who may approve their own returns.

```ruby
TenantScope.as_tax_system(reason: "Review cutover policy", actor: actor, organization_id: organization.id) do
  settings = TaxPracticeSetting.current_for(organization)
  versions = TaxComplianceTemplate::CONSENT_KEYS.to_h do |key|
    template = TaxComplianceTemplate.effective_for(organization: organization, template_key: key)
    [key, template.version]
  end
  fields = TaxPracticeSetting::EDITABLE.map(&:to_s).grep(/retention|expiry|abandon|lock_days/)
  raise "Check consent versions" unless versions == approved_versions
  raise "Check retention" unless settings.attributes.slice(*fields) == approved_retention
  raise "Check self-approval" unless settings.self_approval_policy == approved_self_approval_policy
end
```

Check built-in defaults as carefully as published versions. The Tax admin
settings API requires the workspace. If defaults or existing policy cannot
pass activation, stop for approved provisioning before Step 9. Once the workspace opens under the hold,
have a Tax admin confirm or save the approved settings before Step 10.
Changing hosting policy also requires `super_admin`.

**Undo** any settings edits through the same authorized path while the
workspace is available. Preserve published template history. Stop for review
if a different published version is needed.

### Step 6 · Set the branded portal label

Use `:manage_organization_modules` (a `super_admin` or the firm's `org_admin`,
with Payroll access). Send
`PATCH /api/v1/admin/organizations/<org_id>/portal_host` with
`portal_host_label: "<portal_host_label>"`. The request runs
`OrganizationPortalHostService.update!` in the Payroll system scope.
Check `organizations.portal_host_label`, DNS and the resolved portal origin
together with the reviewer.

**Last chance to change the label.** Restore the previous label or `nil`
through the same endpoint **before the first** `org.tax_practice.client_portal`
activation. After that, `portal_host_label_locked?` checks activation history
and permanently locks the label, even if the switch is turned off.

**Step 5 is deliberately not staged here.** Step 5 (record clearance) keeps its
number but runs in the cutover sequence, after Steps 6–8 and immediately before
Step 9. Skip it during dark staging.

**Dark pre-staging readiness check.** After Steps 1–4 and 6 are staged and
clearance is still held, read the readiness for all three Tax switches
(`org.tax_practice.workspace`, `org.tax_practice.client_portal` and
`org.tax_practice.public_intake`). Each must report `on: false`,
`entitled: true`, `permitted: true` and `ready: false`, blocked **only** by
`tax_practice_counsel_clearance`. Any other failing check means staging is
incomplete: fix it before the window. (If a valid clearance already existed
before staging, confirm `on: false` and all other checks pass, and verify the
access holds and the Tax email hold are enforced before leaving the switches
reachable.)

## Before the window · timekeeping and #841, no downtime

### Step 7 · Record the client's clock approval

In the practice company's Timekeeping policy, confirm the rules and current
worker wording with the client. The page uses `:manage_client_administration`.
**Recording or withdrawing approval requires `:manage_organization`**
(`super_admin`, `org_admin` or `admin`) under the `wording_approval` action
override in `StaffRolePolicy`. Use
`POST /api/v1/admin/timekeeping_policy_settings/wording_approval` with the
practice company selected. Submit the loaded `expected_version` and
`expected_wording_revision` with `approved: true`. On the
`TimekeepingPolicySetting` row, verify
`kiosk_wording_approved_at` is present and `kiosk_wording_approved_revision` matches the deployed
`Timekeeping::PolicySettings::KIOSK_WORDING_REVISION`. Reconfirm stale wording.

### Step 8 · Load legacy choices before importing history

**Keep `org.tax_practice.native_clock_master` OFF through Step 11C.**
`Timekeeping::StaffTimeHistory::Reconciliation` looks up legacy `source_id`
values under `source_instance: "cornerstone_tax"`, including split allocations.
After switchover, `Timekeeping::PracticeChoices::NativeFeed` supplies native
IDs and Sync writes `source_instance: "tax_practice"`. Those rows cannot
satisfy the legacy lookups. Sync refuses a source that no longer matches.

1. Recheck the Phone clock release gate, then turn Phone clock on for the
   practice company through the authenticated company control only: the
   Modules switches on the company's client profile
   (`PATCH /api/v1/admin/companies/<company_id>/module_switches` with
   `key: "timekeeping.phone_clock"` in the request body),
   as an admin with `:manage_organization`, Payroll access and company
   access. Never call `ModuleSwitch.turn_on!` from a console or use a
   rehearsal task here. The control enforces the #1308 general-availability
   gates ([Phone clock GA](../TIMEKEEPING_PHONE_CLOCK_GA.md)), so have them
   ready first:
   - the client's recorded approval of the **current** wording revision
     (Step 7);
   - no active external timekeeping source on the company (single clock);
   - no AIRE history or held-run blocker (the control checks both, and so does
     the preflight after Step 8);
   - written results for both readiness checks, `workweek_and_breaks` and
     `walkthrough`, as the GA document describes;
   - the admin's own second factor verified within the last 10 minutes
     (`MfaPolicy::STEP_UP_MAX_AGE_MINUTES`), with no Sign in as or other
     impersonation session.

   The control uses the company's latest switch ID (even after a previous
   closure) or none when there is no history. Verify it is on, record the
   activation ID and the readiness evidence location in the cutover log, and
   keep live clock use on hold.
2. With `:manage_client_administration`, run
   `POST /api/v1/admin/timekeeping_practice_choices/refresh` for that company.
   This audited request runs `Timekeeping::PracticeChoices::Sync` with the
   legacy default (`source: Timekeeping::PracticeChoices::SOURCE`). The
   constructor takes `source:`, while `source_instance` is the stored field. Verify a
   successful refresh and compare client, category and task counts. A queued
   native refresh here means stop.
3. Obtain an authorized [Staff Time History v1 export](../STAFF_TIME_HISTORY_IMPORT.md)
   from `GET /api/v1/payroll/staff_time_history` on the legacy app. In company
   settings use **Tax time history** with `:manage_client_administration`.
   This covers the three admin roles, managers and accountants with active
   delegated client management for this company, subject to company access.
   Use `Api::V1::Admin::TimekeepingStaffTimeHistoryController` throughout,
   **never** `operations:tax_migration:rehearse_time_history`.
4. In Client profitability (`:view_client_profitability`, admin roles), apply
   the agreed active `WorkHourStaffLink` for each legacy staff ID. Choose
   `employee` with an employee of this practice company or `no_payroll` with
   no employee. Settle known links before import so reconciliation sees them.
5. Under `/api/v1/admin/timekeeping_staff_time_history`, POST the `manifest`
   to `/imports` (`create_import`). POST each `index` and `chunk` to
   `/imports/:import_id/chunks` (`apply_chunk`) in `next_chunk` order, starting
   at zero. Resume with the identical export and returned index. Stop on a
   checksum conflict. To abandon a damaged or partial import, use
   `POST /imports/:import_id/stop` with a nonempty, non-sensitive `reason`.
   Confirm `stopped` before starting a new export with a new ID. Previously
   applied chunks stay staged. Require `completed: true` on the final import.
   Compare expected and received entries, allocations, exports, practice
   references, minutes and approval counts. This creates no payable time.
6. Completion refreshes derived issues. After any later link edits, recheck
   them on a fresh import. Review open items and held corrections. Use
   `dispose_item` via
   `POST /items/:item_id/disposition` with an allowed `disposition` and a
   nonempty, non-sensitive `reason`. Use `accept_as_is` only for reviewed
   historical `unassigned_time`. For held unauthorized corrections choose
   `accept_correction` or `keep_prior_revision` after review. Recheck totals
   and open items. Stop for unexplained differences or unresolved mappings.

## Before the window · dark organization switches

After Steps 1–4 and 6–8, run the read-only preflight from the Payroll API
directory. Require `ok: true` and empty `blockers` in the JSON. The task exits
successfully even if a check fails. Check Clerk MFA enrollment in the
organization module screen and verify external holds and infrastructure
separately.

```bash
ORGANIZATION_ID=<org_id> PRACTICE_COMPANY_ID=<practice_company_id> \
  MODE=pre_cutover bundle exec rails operations:tax_cutover:preflight
```

### Step 5 · Record clearance (on the move day, immediately before Step 9)

Run this step only after Steps 1–4 and 6–8 are done, the Tax email hold
reports `held: true` for the firm (see the hard gates) and the access holds are
verified.

**Why it waits.** Once entitlements (Step 2) and the branded portal host label
(Step 6) are staged, `tax_practice_counsel` clearance is the **only** failing
readiness check on all three Tax switches (`workspace`, `client_portal` and
`public_intake`). Recording it days ahead would let any active `org_admin` with
MFA turn those switches on before the cutover window opens, and before the Tax
email hold or the staff holds are verified. Holding clearance until now keeps a hard
`super_admin` plus fresh-MFA fail-closed lock on all three switches during dark
staging. If a valid clearance already exists, that lock is not in effect:
confirm the holds before leaving the switches reachable.

Verify the firm's approval reference. If a valid active
`tax_practice_counsel` clearance already exists, preserve it, record its ID and
skip `grant!` (the service rejects duplicate active grants for the same kind).
Otherwise, an active `super_admin` with `:manage_platform` records the
`OrganizationComplianceClearance` via
`POST /api/v1/admin/organizations/<org_id>/compliance_clearances` with
`kind: "tax_practice_counsel"`, a `reason` and the approved reference in
`reference_note` when applicable.
Both grant and revoke require the admin's own fresh MFA, with no Clerk `act`
or View-As. Let the admin controller supply the verified claims. Confirm an
active record and save its ID.

**Undo** only the new grant after closing the Tax switches, using
`POST /api/v1/admin/organizations/<org_id>/compliance_clearances/<clearance_id>/revoke`
with a `reason`.

### Step 9 · Open the workspace under the access hold

For Steps 9, 10 and 11D, use `:manage_organization_modules` as in Step 6
and the authenticated organization module endpoint. Read `GET /api/v1/admin/organizations/<org_id>/module_switches`.
PATCH that path plus `/:key` with `{"on":true,"expected_id":null}` only for
the named switch at its step, after confirming it is off. Leave
`org.firm_ops.enabled` and `org.tax_staff_shared_login` unchanged.
The controller calls
`OrganizationModuleSwitchService.turn_on!(organization, key, actor: actor, expected_id: nil, session_claims: claims)`.
All Tax Practice activations require fresh MFA. Reload on conflict and verify
the open switch ID after each change.

For `org.tax_practice.workspace`, verify `organization_active`, entitlement
and all six Tax readiness checks before proceeding.

| Check | Required result |
| --- | --- |
| `tax_isolation_ready` | The production connection passes isolated runtime verification. |
| `org_admin_mfa_enrolled` | Clerk confirms MFA for an active, bound firm `org_admin`. Unknown blocks. |
| `tax_practice_counsel_clearance` | The firm's clearance is active (recorded in Step 5, immediately before this step). |
| `tax_malware_scanner_ready` | The real Tax scanner is ready. |
| `tax_document_storage_ready` | Private vault and quarantine configuration passes. |
| `tax_hosting_region_ready` | Step 4 policy passes against the running environment. |

In Step 9, enable only `org.tax_practice.workspace` using that PATCH and
confirm settings as in Step 4.
The authorized `turn_off!` kill switch needs
the current open ID and a reason, with **no MFA step-up**.

### Step 10 · Enable publishing and portal access

Use the same endpoint to enable `org.website.publishing` (active organization,
website entitlement and isolation, no Tax step-up). Leave the site unpublished.
Have the reviewer confirm the permanent label choice, then enable
`org.tax_practice.client_portal` (Tax checks plus `portal_host_label_configured`).
Verify both switches and the access holds. Leave public intake off until
Step 11D. Before enabling `client_portal`, confirm
`TaxPortal::EmailHold.status_for(organization)` reports `held: true` and keep
the firm's ID out of `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` through Step 11. Do not touch the deployment-wide
`PORTAL_EMAIL_NOTIFICATIONS_ENABLED` flag. Do not invite anyone.

## Step 11 · Live quiet window

Recheck every gate. Stop if the remaining window cannot cover the rehearsed
work and rollback. On any failure, follow the [rollback decision](#rollback-decision).

### 11A · Drain uploads for 65 minutes

Deploy `TAX_WRITE_FENCE_STAGE=drain` on **cornerstone-tax** across all writers.
Record `drain_started_at` when the last instance is serving that stage. Confirm
new upload URL requests and ordinary writes return `503` with
`tax_write_fence_active` and stage `drain`. Confirm read-only requests work.
Report GETs that save export rows also receive the refusal. Only existing
upload confirmations may finish. Suspend manual writer tasks. Skipped jobs
and notifications do not replay.

Wait **65 full minutes** from `drain_started_at`. This exceeds the **3,600 s**
presigned S3 upload TTL by five minutes. Restart the timer if any instance
could issue a new URL.

### 11B · Hard lock

After the timer expires, deploy `TAX_WRITE_FENCE_STAGE=locked` on
**cornerstone-tax**. Record `locked_at` after rollout. Confirm read-only
requests still work and all writes, including staff, portal and intake upload
confirmations, now return the fence refusal with stage `locked`. Check for in-flight writers.
Only then seal the final read-only snapshot and identify its matching legacy
object source.

### 11C · Finish #841, migrate twice, prove parity and backfill

1. Check the locked history against Step 8. For new entries, corrections or
   changed references, refresh legacy choices and repeat the Step 8 import with a fresh
   export covering every affected work date. Use the full range if uncertain.
   Resolve new items and confirm totals. Allow no pending legacy hours refresh
   to race the backfill.
2. Compare the destination organization and locked snapshot IDs with the
   reviewer. Supply the direct, unpooled snapshot connection and read-only
   legacy S3 client (GET/HEAD only) through the protected runtime. Verify the
   snapshot is distinct from Payroll and the legacy bucket is distinct from
   the Tax destination. Bind `snapshot_url`, `legacy_bucket`, `legacy_s3_client`,
   `primary_keys` (ordered escrowed key array) and `key_derivation_salt` in
   memory. Never type their values into command history.
3. Run the audit and both passes on the same snapshot. Leave production
   scanning enabled. A raised exception stops the sequence. `Runner` returns
   parity on each pass. Compute `idempotent` separately using the `p4.07`
   comparison below. The only adjustment excluded from that comparison
   occurs on creation, when duplicate workflow stage slugs are resolved.

```ruby
objects = TaxMigration::S3ObjectSource.new(bucket: legacy_bucket, client: legacy_s3_client)
decryptor = TaxMigration::LegacyBankDecryptor.new(
  primary_keys: primary_keys, key_derivation_salt: key_derivation_salt
)
TaxMigration::PostgresSource.open(snapshot_url) do |source|
  audit = TaxMigration::EnumAudit.new(source: source).call
  raise "Unmapped values" unless audit.ok?

  migrate = lambda do
    report = TaxMigration::Runner.new(
      organization: organization, operator: actor, source: source,
      objects: objects, bank_decryptor: decryptor
    ).run!
    parity = report.parity
    p tables: parity.tables, users: parity.users, documents: parity.documents, bank: report.bank,
      digit_runs: parity.unredacted_digit_runs, ok: report.ok?
    raise "Parity failed" unless report.ok? && parity.tables.size == 23
    report
  end

  first = migrate.call   # Pass 1
  second = migrate.call  # Pass 2
  skipped = ->(run) { run.stats.transform_values { |row| row.fetch("skipped") } }
  adjustments = ->(run) { run.adjustments.except("workflow_stage_slug_disambiguated") }
  idempotent = second.stats.values.all? { |row| row.fetch("created").zero? && row.fetch("updated").zero? } &&
    skipped.call(first) == skipped.call(second) &&
    adjustments.call(first) == adjustments.call(second) &&
    first.parity.to_h == second.parity.to_h
  p idempotent: idempotent
  raise "Second pass changed data" unless idempotent
end
```

Require `report.ok? == true` on both passes and `idempotent: true`. Check all
23 tables (`source = migrated + excluded`), exact cent parity, remapped lists
and transmittal numbers. Require S3 SHA-256 `verified` equal to `source`,
`mismatched: 0` and zero `unredacted_digit_runs` in imported audit metadata.
Reconcile encrypted bank rows against the locked source. `report.bank` counts
**values** by legacy format (`encrypted` and `plaintext`). Verify both tallies
against the source and confirm Payroll encryption is active for routing and
account fields. Never display bank values. Stop on unexplained differences.
Compare `parity.users` with the approved staff bindings and client exclusions.

**Review rules on moved returns.** The stages from Ready to Sign on ask for an
approved review before a return can enter them. A moved return that is already
in one of those stages, or already filed, arrives marked as from before the
rule (`review_rule_exempt`), so nobody is blocked from finishing it. People who
were assigned to it in the old app count as its preparers for the self-approval
check. If a return was already approved or sent back in Payroll before a rerun,
the migrator keeps Payroll's version and counts it as
`tax_return_reviewed_in_payroll`; on a clean move that count must be zero.

Moved documents start as `pending` in quarantine and open only after
`ScanTaxReturnDocumentJob` marks them `clean`.

Only after reviewer confirmation run the backfill separately.

```ruby
backfill = TaxMigration::PayrollCrosswalkBackfill.new(
  organization: organization, operator: actor
).run!
p backfill.tables
raise "Crosswalk incomplete" unless backfill.ok?
```

Require zero `conflicting` and zero `unmapped` across every table, specifically
`work_hour_rows` → `unmapped` → `native_entry_ids`. Review
`terminated_or_unlinked_staff_rows` separately against the agreed staff
dispositions. Those counts alone do not fail `ok?`. Do not flip readers with
a missing entry, a conflict or an unexplained staff difference.

### 11D · Switch readers, smoke-test, then publish

1. Verify `org.tax_practice.workspace` is on. The settings UI hides
   `org.tax_practice.native_clock_master` until the native master itself is on.
   Use Step 9's authenticated PATCH for that exact key, with fresh MFA. It runs
   `OrganizationModuleSwitchService.turn_on!` with the additional
   `tax_practice_workspace_on` check. Require
   `TaxPracticeNativeMaster.enabled?(organization)` to be true.
2. Repeat the practice choices refresh from Step 8. Expect `202` and
   `queued: true`. Wait for `TimekeepingNativePracticeChoicesSyncJob` to
   finish. Verify native clients, categories and tasks are available and
   legacy hours refresh is disabled. Keep business traffic held.

**Run both checks read-only before publication.** Use the direct Payroll
and branded portal hosts. Keep the Tax email hold on and public traffic held.

First confirm the moved documents have finished scanning: no document of this
firm is still `pending`, and any `infected` or `error` count is explained.

- **J2 staff smoke.** Sign in as approved firm staff: a Tax admin, and a
  preparer who only has Tax access.
  - **Home:** search by name, by phone number and by letter number, then open a
    client. "Your next one" and today's tasks load.
  - **Returns:** List loads with every stage, the firm's own included, and
    Board with every stage that isn't a finished one. Returns in review follow the firm's self-approval choice, and
    returns moved in at Ready to Sign or later don't ask for a review.
  - **One moved client and return:** check the assignment, amounts and history
    privately, and open a clean document.
  - **Letters:** moved notices are there ("Letter to read" when no subject was
    recorded) and don't ask for a review or signature.
  - **Already finished returns:** any return whose next step says "Already
    finished. Close it" was marked finished in the old app while in an open
    stage. Write them down and close them after Step 12.
  - Verify native clock choices without starting a shift.
- **J3 portal smoke.** Use the pre-authorized test profile to check branded
  sign-in, its own return, letter and clean document access. Staff-only drafts
  must not show, and no staff note or reviewer name may appear. Confirm no
  unrelated profile is visible. A staged link cannot sign in. Do not send an
  invitation or submit a change to complete this check.

Record both results. If either fails or cannot run, stop before publishing
and follow the [rollback decision](#rollback-decision). The pre-write
rollback target is **< 5 minutes**.

**Preview invitations under the email hold.** Verify the portal is on,
Step 11C migrated the links, and the Tax email hold reports `held: true`
for a valid reason. Run this preview before enabling public intake or
publishing anything.

```ruby
preview = TaxMigration::PortalOnboardingCampaign.new(
  organization: organization, actor: tax_admin, dry_run: true
).run!
raise "Tax email hold is off" unless preview.email_held
p preview.counts
```

Compare `staged`, `ready`, and each other outcome with the approved migrated
audience. An omitted outcome means zero. A count taken before migration can
be zero because there are no staged links yet. Record the migrated counts
for Step 12. Stop before publication if the population differs.

**Prepare the draft after both checks pass.** Bind `profile` to the privately
approved public site details. Check the planned label and existing draft
first. `seed!` restores the five seeded pages and can overwrite edits.

```ruby
seed = TaxMigration::FirmWebsiteSeed.new(
  organization: organization, actor: actor, site_host_label: "<site_host_label>",
  profile: profile
)
site = seed.seed!
raise "Unexpected site" unless site.site_host_label == "<site_host_label>"
```

**Stop for reviewer approval here.** Verify the legacy lock, parity, backfill,
both smoke results, draft, portal host and rollback decision.

Only if approved for launch, enable `org.tax_practice.public_intake` now
with Step 9's authenticated PATCH and fresh MFA. The `OrganizationModuleSwitch`
after-commit callback immediately invalidates the public host cache, so the
intake path can become available. Keep the external traffic hold in place
through publication. Otherwise leave intake off.

Treat the next call as the commitment to publish. A queued job can go live
even if the caller loses its connection.

```ruby
release = seed.publish!
p release.id
```

Wait for `WebsitePublishJob` and verify this release is `live` and the site
is `published`. The site label locks on first publication. Move the old
public hostname to the released bundle as planned. Verify TLS and check the
actual legacy hostname, including the `_redirects` rules from
`TaxMigration::LegacyRedirectManifest`.

| Probe | Expected result |
| --- | --- |
| `/`, `/about/`, `/services/`, `/form-2848/`, `/contact/` | All five static pages load with the approved content. |
| `/sitemap.xml` and `/robots.txt` | Both files load for the live site. |
| `/admin/clients/<known_id>` and `/admin/returns/<known_id>` | `302` through `GET /api/v1/public/legacy_tax_redirect` to the mapped staff record after sign-in. |
| `/admin/clients/<unknown_id>` | Same `302` to `/tax/clients` as a malformed or other-firm ID. No existence disclosure. |
| `/staff/sign-in?return_to=/admin/returns/<known_id>` | `302` resolves the mapped return. If the static host drops the query but the visitor reaches Tax home (`/tax`), continue the cutover and log a follow-up to fix query forwarding on the static host. |
| `/portal/returns/<known_id>` | `302` to the firm's branded portal at `/returns/<native_id>`. A miss goes to `/returns`. |

For any failure other than the Tax home fallback above, hold affected traffic
and invitations while you fix the problem and repeat the checks. Once the
checks pass or only that fallback remains, release staff and approved intake
traffic to Payroll and proceed to Step 12.

## Rollback decision

The **point of no return** is the earliest of **site/redirect publication, first
portal invitation sent or first live Payroll Tax business write**. Staging,
history imports, migration and backfill are preparation. Never treat new
staff work, clock entries or public submissions as preparation. If a publish
or send is pending, or the boundary is uncertain, keep the legacy lock and
resolve its outcome before considering rollback.

### Pre-write rollback · target < 5 minutes

1. Start the timer. Stop the cutover, hold Payroll traffic and keep the Tax
   email hold on. Confirm with the reviewer that nothing has published, sent or accepted
   live work and no job can still do so.
2. Close only switches opened for this cutover, in order. Disable native
   master, public intake, client portal, website publishing and workspace,
   skipping those already off. Use Step 9's PATCH with `on: false`, the
   current open `expected_id` and a reason. It calls
   `OrganizationModuleSwitchService.turn_off!(organization, key, actor: actor, expected_id: open_id, reason: reason)`.
   If the legacy app will reopen for more than a short window, repeat
   Step 8's legacy refresh (`Timekeeping::PracticeChoices::Sync`) after
   `org.tax_practice.native_clock_master` is off and while Phone clock is
   still on. If Phone clock is already off, refresh at the next Step 8
   before importing history. Keep live clock use held.
   Disable the newly enabled Phone clock using the company PATCH from Step 8
   with `key: "timekeeping.phone_clock"`, `on: false`, the latest switch ID as
   `expected_id`, and a `reason`.
   Verify closure and legacy reader selection. Keep prior services intact.
3. Only after Payroll is closed to new work, deploy `TAX_WRITE_FENCE_STAGE=off`
   on `cornerstone-tax`. Verify reads, a controlled write and upload issuance
   on the old app. Return staff there and record elapsed time. Escalate any
   delay without opening two writers.
4. Keep imported rows, objects and audit history for reconciliation on retry.
   Review dropped notifications manually. Record the failed gate and agree
   on a new window. The portal label stays locked after activation.

### At or past that boundary · forward-fix only

Keep `cornerstone-tax` at `TAX_WRITE_FENCE_STAGE=locked` and read-only.
Pause affected Payroll traffic and sends, preserve evidence, fix the fault
in Payroll and repeat affected checks. Never reopen legacy writes, replay
a snapshot over live work or migrate in reverse.

**Do not use kill switches as the first response after publication.**
Turning off `org.website.publishing` enqueues `WebsiteTeardownJob`, which
unpublishes the site and removes custom-domain routing. Turning off
`org.tax_practice.client_portal` takes the live portal down.

## Step 12 · Onboard clients after smoke

Require reviewer approval of both smoke results. The deployment-wide
`PORTAL_EMAIL_NOTIFICATIONS_ENABLED` flag must already be `true`, as it is for
the other live firms. If it is not, changing it affects every firm on the
deployment: stop and get separate approval first. Recheck the active Tax
admin grant, portal switch, host, isolated runtime and counsel clearance.

**Release the Tax email hold for this firm only.** This is a deliberate,
recorded step; nothing else releases it. It turns on **all** of this firm's
Tax emails to clients (invitations, stage notices, requests for papers and
bills), so finish both smoke checks first.

1. Read the current list (on the Payroll service's environment settings, not
   in chat) and confirm the firm is still held:
   `TaxPortal::EmailHold.status_for(organization)` reports `held: true`.
2. Set `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` to the current list plus
   this firm's organization ID (comma-separated, no spaces needed, no trailing
   comma; for example `3` becomes `3,7`) on every Payroll service that runs
   the campaign or sends portal invitations (web and workers), then apply the
   change and wait until every instance has restarted on it.
3. In a console on **each** restarted Payroll service that sends (web and
   workers), confirm:

   ```ruby
   TaxPortal::EmailHold.status_for(organization)
   # => { organization_id: <id>, held: false, released: true, reason: "released" }
   TaxPortal::InviteEmail.delivery_allowed_for?(organization)   # => true
   ```

   Stop and restore the previous list if `reason` is anything but
   `"released"` on any service; `"invalid_configuration"` means the list is
   malformed and holds every firm.
4. Record in the cutover log: `email_hold_released_at` (UTC), the organization
   ID released, the full released-ID list after the change, the services
   changed, the operator's and approving reviewer's user IDs, and the
   `status_for` result. IDs, booleans and timestamps only.

**Preview, then send.** Rerun the campaign in dry-run mode against the
migrated links after verifying release on each sender. Expect
`email_held: false` this time.

```ruby
preview = TaxMigration::PortalOnboardingCampaign.new(
  organization: organization, actor: tax_admin, dry_run: true
).run!
raise "Tax email hold is still on" if preview.email_held
p preview.counts
```

Compare `staged`, `ready` and every other outcome with the approved
population recorded in Step 11D.
The send below processes **all ready staged links**. Stop if
the audience differs. With the reviewer's go-ahead, run once.

```ruby
p TaxMigration::PortalOnboardingCampaign.new(
  organization: organization, actor: tax_admin,
  dry_run: false, confirm_live_onboarding: true
).run!.counts
```

Record **counts only**. Compare `invited` with `email_sent`. Investigate
`no_email`, `recipient_refused`, `invite_refused`, `invite_failed` and any
delivery shortfall in the private staff workflow. A failed or skipped delivery can leave an issued
invitation. Use Portal Access to resend after correction. A rerun selects
only still-staged links. Never assume a rerun resends issued invitations.

### Step 12R · Hold the firm's Tax email again (only if needed)

Not part of the normal send. Use it only if the reviewer decides to stop
client email for this firm after the release (for example, a delivery problem
or a wrong audience). It affects only this firm's Tax client-portal email.

1. Remove **only this firm's** organization ID from
   `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` on every Payroll service that
   sends (web and workers). Keep every other released ID exactly as it was,
   comma-separated with no trailing comma. If this firm was the only ID,
   remove the variable or leave it blank. Apply the change and wait until
   every instance has restarted on it.
2. In a console on **each** restarted service that sends, confirm the firm is
   held for a **valid** reason:

   ```ruby
   status = TaxPortal::EmailHold.status_for(organization)
   status[:held] && %w[env_unset organization_not_released].include?(status[:reason])   # => true
   ```

   `"invalid_configuration"` also reports `held: true`, but it means the list
   is malformed and silently holds **every** firm, including the others that
   were released. Treat it as a failure: fix the list, apply it again and
   recheck. For each other firm that was released, confirm its own
   `status_for` still reports `reason: "released"`.
3. Record in the cutover log: `email_hold_reheld_at` (UTC), the organization
   ID, the full released-ID list after the change, the services changed, the
   operator's and approving reviewer's user IDs, and each service's
   `status_for` result. IDs, booleans and timestamps only.

Invitations already issued stay valid while the firm is held again. End any
that shouldn't stand from Portal Access.

## Step 13 · Forward-fix burn-in and p4.09 handoff

Keep the old app **locked and read-only**. At opening and after the next
scheduled refresh, have the operator and reviewer verify the following.

- [ ] Native master remains on. New work uses native choices, historical
  links resolve and no legacy refresh overwrites Payroll hours.
- [ ] Repeat J2 and J3. Check a controlled clean upload and an approved
  harmless infected-test fixture through GuardDuty. Only clean content
  becomes downloadable. Verify the infected verdict blocks download and
  review pending scans and errors.
- [ ] Compare profitability hours, costs and invoice totals for the same
  closed period with the approved baseline. Log parity booleans only.
- [ ] Confirm zero `5xx` on `/api/v1/public/legacy_tax_redirect`, successful
  redirect probes and zero accepted legacy writes. Review invitation
  failures and assign every open issue an owner and recheck time.

Hand the private log, release and snapshot IDs, results and open issue IDs
to the `p4.09` owner. Keep legacy resources available until the encrypted
database and object archive has passed a restore test, offline key escrow
is confirmed and `gate-p4-a3` is signed off. Decommissioning belongs to
`p4.09`: follow the [p4.09 burn-in and retirement runbook](TAX_BURN_IN_AND_RETIREMENT_P4_09.md).

At each Step 13 check, also run the read-only preflight and log `ok` and its
`blockers`:

```bash
ORGANIZATION_ID=<org_id> PRACTICE_COMPANY_ID=<practice_company_id> \
  MODE=post_cutover_retirement bundle exec rails operations:tax_cutover:preflight
```

Until shared login is retired in p4.09, `tax_staff_shared_login_retired`,
`shared_login_dependent_organizations` and `legacy_env_retired` are the only
expected blockers, plus `legacy_feed_organizations` while another
organization still reads the legacy feed (it lists their IDs). The
`MODE=pre_cutover` report belongs before Step 5. Once Step 9 opens the
workspace, `dark_switches_off` is expected to fail in that mode.
