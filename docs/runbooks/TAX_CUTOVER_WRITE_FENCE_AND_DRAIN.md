# Tax cutover: write fence, upload drain, and legacy URL switch

> **Going live?** Follow the [p4.08 live cutover runbook](TAX_LIVE_CUTOVER_P4_08.md) for production order and rollback. Keep Tax portal email held (the Tax-specific hold, not the deployment-wide flag) until Step 12. Use this page for the p4.07 rehearsal and fence details.

This runbook moves one accounting/tax firm from cornerstone-tax to Payroll Tax Practice (Phase 4, p4.06). It covers the two-step write fence on cornerstone-tax, the final data delta, the static site and legacy redirects, and the client portal invitations.

Run it with one operator at the keyboard and one reviewer reading along. Write each step's start time, result and evidence in the cutover log. Never paste a client's name, email, return data or invite link into the log, a ticket or chat. Counts and record IDs only.

## Before the window

Have all of these ready before Step A. Any missing item means the window doesn't start.

- **Software.** cornerstone-tax is running the build with `TAX_WRITE_FENCE_STAGE` support (the companion cornerstone-tax PR). Payroll is running a build that includes p4.02 through p4.06, with every migration applied and `DatabaseIntegrity.verify!` passing.
- **Rehearsal.** A rehearsal against a copy of production finished with parity green on all 23 tables. Use the timing from that run to plan this window.
- **Isolation.** `RlsDatabase.verify_isolated_runtime!` passes in the Payroll production console. Read the expected table and function counts from the release's PR, not from memory. Don't set `EXPECT_RLS` or other count variables by hand.
- **Organization.** The firm's Payroll organization is active and not a demo. `org.tax_practice.workspace` is on. An active `tax_practice_counsel` compliance clearance exists (the p4.08 runbook records it as Step 5, immediately before Step 9, not days ahead). The firm has a `portal_host_label`.
- **People.** At least one firm admin holds an active Tax admin grant (`tax_role: "admin"`). This is the `actor` for the campaign below.
- **Website.** Website publishing is on for the organization. `WEBSITE_PUBLISHER`, `TENANT_SITES_BASE_DOMAIN`, `WEBSITE_PUBLIC_API_ORIGIN` and `FRONTEND_URL` are set on the Payroll web service. Each origin is a plain `https://` origin.
- **Email.** Verify the sender configuration in advance. `PORTAL_EMAIL_NOTIFICATIONS_ENABLED` is deployment-wide: on a production deployment shared with other firms, do not set it to `false` for this cutover, because that skips their live notifications. Tax client-portal email has its own hold, `TaxPortal::EmailHold` (#1313), deployed before Step 5 and therefore Step 10 in the p4.08 runbook. It fails closed: a firm's Tax email is held unless its organization ID is listed in `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` (comma-separated IDs, for example `1` or `1,3`; unset, blank or any malformed entry holds every firm). Keep this firm's ID out of the list through Step 11, and check `TaxPortal::EmailHold.status_for(organization)` reports `held: true` with `reason` `env_unset` or `organization_not_released` (`invalid_configuration` means the list is malformed and holds every firm: fix it). Release the hold only in Step 12 after the staff and portal smoke checks pass.
- **Notice.** The firm's staff know when the window starts and that the old app becomes read-only.

## Isolated rehearsal

The rehearsal (p4.07) runs only in the throwaway Oregon rehearsal job, never against production. Two tasks run there, in this order:

1. `bin/rails operations:tax_migration:rehearse_time_history` builds Tax's Staff Time History export (#841) in memory from the read-only snapshot and imports it into the organization's practice company. It writes no file and opens nothing but the snapshot.
2. `bin/rails operations:tax_migration:rehearse` runs both migration passes, then the payroll backfill. The backfill maps `work_hour_rows.native_entry_ids` to the entries step 1 imported.

Both tasks refuse unless `DEPLOYMENT_ENV=rehearsal` and `TAX_REHEARSAL_MODE=isolated_oregon`. `rehearse_time_history` also needs `PRODUCTION_DATABASE_HOSTS` set, and none of Payroll's database settings or its connected database (pooled or direct) may be on that list. A refusal exits non-zero with nothing on stdout.

Phone clock is generally available for real companies (#1308), but turning it on through `ModuleSwitch.turn_on!` needs a live second factor, which the rehearsal job doesn't have. Under those same three conditions, `bin/rails operations:tax_migration:enable_rehearsal_phone_clock` turns it on for the organization's practice company only. It keeps the plan, wording approval and single-clock gates and records the second-factor waiver. Its row reads as off anywhere those conditions don't hold. In production, Phone clock goes on only through the company's Modules switch with its full readiness gates (p4.08 Step 8).

Before step 1, in the rehearsal database:

- The practice company is set in Client profitability settings, and it is a live (not demo) payroll company.
- The client's approval of the time clock rules and worker wording is recorded in Timekeeping policy.
- The organization's plan includes Phone clock.
- Phone clock is on for the practice company: run `bin/rails operations:tax_migration:enable_rehearsal_phone_clock` (same environment variables as `rehearse_time_history`) before step 1.
- `OPERATOR_USER_ID` is active firm staff with payroll access who can administer that company. That means a `super_admin`, `org_admin`, `admin` or `manager`, or an `accountant` with an active client-management assignment to the practice company (delegated access). For `rehearse`, the same person also needs an active Tax admin grant.

`rehearse_time_history` also refuses a snapshot that lacks any table the export reads (`time_entries`, `time_entry_allocations`, `time_entry_breaks`, `time_categories`, `report_exports`, `users`, `audit_logs`, `clients`, `tax_returns`, `operation_tasks`). An empty table is fine.

If `rehearse_time_history` stops part way, run it again against the same snapshot. The same snapshot always produces the same export and export ID, so the import resumes from the next chunk. Chunks already applied are acknowledged, not applied again.

Leave `RAILS_LOG_LEVEL` at `info`. At `debug`, stderr would include SQL values. Stdout carries only the counts-only JSON report. Record its `import_id`, `status` and counts in the rehearsal log.

## Step A: drain (65 minutes)

Set `TAX_WRITE_FENCE_STAGE=drain` on the cornerstone-tax web service and deploy it.

In drain, cornerstone-tax stops issuing new upload URLs and refuses new writes, but still accepts the completion of an upload that already has a URL. Staff and clients can still read. A presigned S3 upload URL issued just before the switch stays valid for up to 3,600 seconds, so the window has to outlast it.

While `TAX_WRITE_FENCE_STAGE` is `drain` or `locked`:

- Report export downloads that write `report_exports` rows (`GET`/`HEAD` on `/api/v1/payroll/time_summary` and `/api/v1/admin/hours_report/{pdf,timesheet_pdf,detailed_csv,summary_csv}`) and scheduled writers (`operations:auto_generate`, `time_entries:flag_stale`, recurring cycle jobs, and notification jobs) are automatically fenced.
- Skipped background jobs are **dropped, not deferred**. Upload and status notification emails suppressed while fenced will not be sent later if you roll back to `off`.
- **Do not run manual operator rake tasks** (`tax_staff_identity:link_legacy_identity`, `employment_recovery:*`, `users:populate_names`, `daily_tasks:seed_from_spreadsheet`) while the fence is on. Those tasks are not gated by `TAX_WRITE_FENCE_STAGE`.

1. Record the time the deploy went live as `drain_started_at`.
2. Confirm on the live app that an upload is refused and a page still loads.
3. Wait **65 minutes** from `drain_started_at`. That is the one-hour presign TTL plus five minutes for clock skew and slow uploads. Don't shorten it.
4. Don't preview the portal campaign yet. The final links aren't migrated yet, so its counts would be wrong. Run it after the final delta (Step 11D of the [cutover run sheet](TAX_LIVE_CUTOVER_P4_08.md)).

## Step B: lock

After the 65 minutes, set `TAX_WRITE_FENCE_STAGE=locked` and deploy. cornerstone-tax now refuses every write, upload completion included.

1. Record `locked_at`.
2. Confirm on the live app that a write is refused.

## Final delta, parity, and backfill

All of this runs in the Payroll production console against the locked source.

1. Run `TaxMigration::Runner` once more for the firm, using the final read-only snapshot. The run is idempotent. Rows already migrated are found again by legacy ID, and only the delta is written.
2. Check that the report's parity is green on all 23 tables (`report.ok?` is `true`). Record the per-table counts.
3. Run the p4.04 Payroll backfill exactly as described in its PR. Record its counts.

If parity isn't green or the backfill fails, stop and roll back (below). Don't keep going with a partial import.

## Rollback before the point of no return

Until the point of no return, cornerstone-tax is still the system of record.

1. Follow the [p4.08 rollback checklist](TAX_LIVE_CUTOVER_P4_08.md#rollback-decision). Hold Payroll traffic and confirm no publication, invitation or live business write has occurred or is pending.
2. Turn off the cutover switches in Payroll, including `org.tax_practice.native_clock_master`, `org.tax_practice.public_intake`, `org.tax_practice.client_portal` and `org.tax_practice.workspace`. Verify Payroll can no longer accept new work before reopening the legacy app.
3. Set `TAX_WRITE_FENCE_STAGE=off` on cornerstone-tax and deploy. Verify reads and writes before returning staff and clients. Background notifications skipped during the fence will not replay.
4. Keep the imported rows for reconciliation on retry. Record the failed gate and pick a new window.

## Point of no return

Run the read-only J2 and J3 smoke checks and get reviewer approval before publication. Rollback ends at the earliest of publication of the static site with legacy redirects, the first portal invitation sent or the first live Payroll Tax business write.

From then on, **forward-fix only**. Keep cornerstone-tax read-only at `TAX_WRITE_FENCE_STAGE=locked`. Never replay a snapshot over live work or migrate in reverse.

## Publish the static site and legacy redirects

`TaxMigration::FirmWebsiteSeed` creates the firm's five-page site: Home, About, Services, Form 2848 (`/form-2848`) and Contact. Running it again brings the pages back to the seeded content. The site address can't change once the site is published.

```ruby
operator = User.find(<operator id>)
seed = TaxMigration::FirmWebsiteSeed.new(
  organization: organization, actor: operator, site_host_label: "<site label>",
  profile: { phone: "...", email: "...", address: "...", hours: "...", form_2848_url: "<optional https URL>" }
)
seed.seed!
release = seed.publish!   # queues WebsitePublishJob
```

The release's `_redirects` file (generated by `TaxMigration::LegacyRedirectManifest`) keeps the old URLs working:

- `/admin/clients/:legacy_id`, `/admin/returns/:legacy_id`, `/portal/returns/:legacy_id`, `/staff/sign-in` and `/staff/sign-in/*` go to `GET /api/v1/public/legacy_tax_redirect`. That endpoint translates the ID through the crosswalk and redirects to the Payroll staff app or the firm's Tax Client Portal.
- The other `/admin`, `/staff` and `/portal` pages go straight to their Payroll pages. `/intake` goes to Contact.
- Home, About, Services, Form 2848 and Contact are static files. They load without the Payroll API.

After the job finishes, check on the live site:

1. Each of the five pages loads, along with `/sitemap.xml` and `/robots.txt`.
2. `/admin/clients/<a known legacy client ID>` lands on that client in Payroll after sign-in.
3. `/admin/clients/999999999` lands on the client list, the same answer an unknown ID always gets.
4. `/staff/sign-in?return_to=/admin/returns/<a known legacy return ID>` lands on that return after sign-in. If the static host drops the query but the visitor reaches Tax home (`/tax`), continue the cutover and log a follow-up to fix query forwarding on the static host.
5. `/portal/returns/<a known legacy return ID>` lands on the firm's portal.

All of these answers are `302`, so a later fix takes effect for visitors right away.

## Portal onboarding

The migration stages each legacy portal login as an invited self link with no token. It never matches a link to a login by email. `TaxMigration::PortalOnboardingCampaign` sends each staged link a fresh single-use invitation. It converts the link in place, so no second link is created.

Always start with a dry run. It changes nothing, sends nothing and writes no audit entry. It works while the Tax email hold is on and reports it as `report.email_held`:

```ruby
admin = User.find(<Tax admin user id>)
report = TaxMigration::PortalOnboardingCampaign.new(organization: organization, actor: admin).run!
report.counts   # e.g. { "ready" => N, "no_email" => N, "staged" => N }
```

Only in Step 12, after smoke checks pass and the reviewer approves, release the Tax email hold for this firm as a deliberate, recorded step (the p4.08 runbook's [Step 12](TAX_LIVE_CUTOVER_P4_08.md#step-12--onboard-clients-after-smoke) has the full procedure): add its organization ID to `TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS` on every Payroll service that runs the campaign (keep any IDs already listed, no trailing comma), apply the change and wait for every instance to restart on it. The deployment-wide `PORTAL_EMAIL_NOTIFICATIONS_ENABLED` must already be `true`; don't change it. Confirm the release (below) in a console on each restarted service that sends, then record `email_hold_released_at` (UTC), the organization ID, the full released-ID list, the services changed, and the operator's and approving reviewer's user IDs in the cutover log (IDs and timestamps only). Repeat the dry run (`report.email_held` is now `false`) and verify the counts before sending. To hold the firm's email again afterwards, follow the p4.08 runbook's [Step 12R](TAX_LIVE_CUTOVER_P4_08.md#step-12r--hold-the-firms-tax-email-again-only-if-needed): remove only this firm's ID, keep every other released ID, and on each restarted service confirm `held: true` with `reason` `env_unset` or `organization_not_released`, never `invalid_configuration`.

```ruby
TaxPortal::EmailHold.status_for(organization)
# => { organization_id: <id>, held: false, released: true, reason: "released" }
TaxPortal::InviteEmail.delivery_allowed_for?(organization)   # => true
```

```ruby
report = TaxMigration::PortalOnboardingCampaign.new(
  organization: organization, actor: admin, dry_run: false, confirm_live_onboarding: true
).run!
report.counts
```

The campaign refuses to send for a live firm unless the counsel clearance is active and you pass `confirm_live_onboarding: true`. While the Tax email hold is on for the firm it refuses before converting any link, and records the refusal in the Tax audit log (`tax_portal_onboarding_campaign#held`, IDs and a reason code only). It also refuses without the client portal switch, a portal host label, portal email delivery, an active Tax admin grant for `actor`, and a verified isolated runtime. In a demo organization, only allow-listed addresses get an invitation. Every other address is refused and recorded in the Tax audit log.

Record the counts. Each invitation gets its own Tax audit entry and the run gets one summary entry. Neither holds an email address or a token. A client in `no_email` or `invite_refused` needs a staff invite from the client's Portal Access page. Running the campaign again only picks up links that are still staged.

## Close the window

1. Leave cornerstone-tax at `TAX_WRITE_FENCE_STAGE=locked`. It stays read-only until the firm signs off on decommissioning it.
2. Tell the firm's staff the cutover is done and where things are now.
3. Attach the cutover log to the program issue.
