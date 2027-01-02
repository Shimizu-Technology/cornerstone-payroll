# Technical Recovery Drill Runbook (M3)

**Target execution window:** January 5–9, 2027 (Guam time, ChST)  
**Follow-on tabletop (backup runs without Leon):** February 2–6, 2027  
**Related docs:** [Nightly database backup](DATABASE_BACKUP.md) · [Document backups and error alerts](BACKUPS_AND_ALERTS.md) · [Payroll write maintenance](WRITE_MAINTENANCE.md) · [Staging environment](../STAGING_ENVIRONMENT.md) · [Local recovery certification](../LOCAL_RECOVERY_CERTIFICATION.md) · [Operator and recovery acceptance](../OPERATOR_AND_RECOVERY_ACCEPTANCE.md)

This runbook defines the isolated production-shaped recovery drill required by Milestone 3. Every recovery step runs against **isolated infrastructure** (a temporary Neon branch, a scratch R2 bucket or isolated prefix, and a non-production or local Rails instance with outbound containment enabled). **Never run destructive tests, synthetic queue replays, or restore writes against the live production Neon branch or production R2 prefixes.**

> **Privacy rule:** Keep real employee/client records, SSNs, EINs, bank numbers, exact Neon branch/account IDs, personal email addresses, and secret values out of Git, GitHub issues/PRs, and chat. Store sensitive evidence (keys, screenshots with real records, reconciliation manifests, fallback credentials) only in the restricted recovery binder.

---

## 1. Proposed Recovery Targets (RPO / RTO)

Since the [Dec 12, 2026 region move](REGION_MOVE_US_WEST_PLAN.md) (§10.10), production runs on Render in Oregon (web, Solid Queue worker and employee API) and Neon PostgreSQL 17 in `aws-us-west-2` (~142 MB). Cloudflare R2 stores documents in `cornerstone-payroll-wnam` (~136 MiB, fewer than 1,000 objects). The `wnam` location hint requests western North America without guaranteeing residency.

Use the Oregon Neon project **Cornerstone Payroll (us-west-2)** for point-in-time recovery. The Singapore services remain suspended and the database is a read-only fallback frozen at cutover. It lacks all later writes. Keep it out of the drill. Decommissioning is planned for Dec 26, 2026 (D+14), subject to Leon’s approval. See [the region move plan](REGION_MOVE_US_WEST_PLAN.md#5-rollback) for emergency rollback limits.

| Store / Capability | Proposed RPO | Proposed RTO | Basis |
|---|---|---|---|
| **PostgreSQL (Neon PITR)** | **≤ 15 minutes** (Neon continuous WAL PITR within plan restore window) | **≤ 60 minutes** (create PITR branch, verify encryption/RLS/migrations, swap Render URLs under `WRITE_MAINTENANCE`, verify worker) | Neon branch creation takes seconds; most RTO is verification, Render Save-and-deploy across 3 services, and safe queue audit. |
| **Documents (Cloudflare R2 backup copy)** | **≤ 24 hours** (daily automated sync to locked/versioned backup bucket; **0** for committed immutable uploads once backup sync runs post-payroll) | **≤ 60 minutes** (identify deleted/replaced key, copy object back from backup bucket, verify byte size and SHA-256) | Cloudflare R2 does not support native S3 object versioning (`PutBucketVersioning`), so RPO equals the backup sync cadence. |
| **Application & Worker (Render + Netlify)** | **0** (Git-tracked releases on `main`; Netlify immutable deploys) | **≤ 30 minutes** (Render rollback or redeploy of last known-good SHA on staff web, worker, and employee API) | Auto-deploy is off; all three Render services deploy from explicit commits. |
| **Payday / Statutory Filing Continuity** | **0 missed statutory deadlines** | **Same business day** (activate manual payroll or alternate filing fallback within 4 hours of an unresolved outage on a cutoff/payday) | Manual fallback (§8) ensures wages, EFTPS/Form 500 deposits, and W-2GU/941/W-1/SWICA filings do not wait on cloud recovery. |

Dafne (Payroll owner / Qualified Individual) and Leon (Engineering lead) confirm or adjust these targets at the Jan 5 pre-drill sign-off and record the signed values in the restricted recovery binder.

---

## 2. Roles and Responsibilities

| Role | Named owner | Responsibilities |
|---|---|---|
| **Drill operator / Incident lead** | **Leon** | Provisions the isolated Neon branch and scratch R2 target, runs restore/decryption/queue/alert steps, enforces outbound containment, completes full cleanup, and logs timings. |
| **Independent verifier** | **Benjo** or **Mark** | Independently inspects one restored committed payroll record and one restored document against the recorded business point (counts, totals, file byte size, and SHA-256), verifies alert receipt as backup (if designated), and co-signs the drill scorecard. |
| **Payroll owner & fallback authority** | **Dafne** | Approves RPO/RTO targets, authorizes activation of manual payroll/filing fallback if production is unavailable on a payday/cutoff, and signs final M3 recovery acceptance. |
| **Backup operator (Feb 2–6 tabletop)** | **Named backup** (Benjo or Mark, confirmed by Jan 9) | Runs the Feb 2–6 recovery tabletop without Leon using the restricted recovery binder and this runbook. |

---

## 3. Prerequisites (Gate Before Starting the Drill)

Do **not** start the Jan 5–9 drill until every prerequisite below is verified and checked off:

- [ ] **Nightly database copy opens:** The newest `db-nightly/` copy is from last night, and the offline key opens it and restores it into the drill's own database (see [Nightly database backup](DATABASE_BACKUP.md#open-a-copy)).
- [ ] **R2 backup copy exists:** A separate private backup bucket (AWS S3 `cornerstone-payroll-backups-usw2` in `us-west-2` with versioning, Object Lock in governance mode with 30-day default retention, and SSE-S3) receives automated copies of the production `cornerstone-payroll-wnam` bucket via `StorageBackupJob` (see [Document backups and error alerts](BACKUPS_AND_ALERTS.md)), and at least one fresh backup snapshot exists (`bundle exec rails operations:storage_backup:status`). (Cloudflare R2 does not offer native S3 object versioning.)
- [ ] **Neon PITR window confirmed:** Neon plan and PITR restore window (target ≥ 7 days) are confirmed in the Neon Console.
- [ ] **Offline encryption/signing key backup verified:** `RAILS_MASTER_KEY` (decrypts `api/config/credentials.yml.enc` → Active Record encryption keys) and `SECRET_KEY_BASE` (preserves persisted HMAC digests such as `TaxIdDigest` and `FilingFileDigest`) are confirmed stored in the restricted recovery binder outside Render.
- [ ] **Alerts configured for primary and backup:** Route 53 uptime checks on `GET /up` (both Oregon hosts, per [the move plan](REGION_MOVE_US_WEST_PLAN.md) §10.10), error alerting, and Render failure notifications route to **both** a primary recipient (`admin@shimizu-technology.com`) and a named backup recipient.
- [ ] **Scratch storage ready:** A dedicated scratch R2 bucket (or an isolated `recovery-drill/YYYY-MM-DD/` prefix on a non-production bucket) is ready for the synthetic document delete/replace test.
- [ ] **Production quiet / zero-impact rule:** Confirm no live client payroll commit is mid-flight when capturing the baseline timestamp `T0`.
- [ ] **Historical failed Solid Queue jobs reviewed:** Production's historical failed queue executions are audited/pruned (or their exact baseline count is recorded so nobody retries them).

---

## 4. Isolation and Safety Rules

A restored Neon branch contains **real client PII** (encrypted SSNs, bank numbers, EINs, wages, emails) and **real Solid Queue tables** (`primary`, `cache`, `queue`, and `cable` all share one Neon database). Follow every safety rule below during the drill:

1. **Never start a worker against a restored Neon branch with live outbound keys.** Before running any Solid Queue process against the drill branch:
   - Use `DEPLOYMENT_ENV=staging` (or `DEPLOYMENT_ENV=local` with local mail capture), **or** unset `RESEND_API_KEY`, `CLERK_SECRET_KEY`, `OPENROUTER_API_KEY`, and set `PORTAL_EMAIL_NOTIFICATIONS_ENABLED=false` and `CONNECTED_PAYROLL_MODE=disabled`.
   - Point `R2_BUCKET_NAME` at the **scratch/backup verification target**, never write/delete against production prefixes in `cornerstone-payroll-wnam`. (Note: `PortalUploadCleanupJob` calls `R2StorageService#delete` for uncompleted rows in `portal_upload_cleanups` if uncontained.)
2. **Quarantine copied outbound queues before starting a drill worker.** Run `staging:clone:quarantine` (or inspect and hold `solid_queue_ready_executions`, `solid_queue_scheduled_executions`, `solid_queue_claimed_executions`, `portal_notification_deliveries`, `invoice_send_schedules`, `employee_document_notices`, `employee_email_change_notices`, `employee_account_links`, `payroll_reminder_configs`, `portal_upload_cleanups`, and `aire_*` dispatch tables) before starting `bin/jobs`.
3. **Never copy production data to unencrypted local files.** Keep the restore on Neon's encrypted cloud infrastructure; if running a local Rails console pointed at the isolated Neon branch over TLS, do not dump PII to disk.
4. **Never run `SolidQueue::FailedExecution.retry_all`** on a restored database.
5. **Confirm target DB before every command.** Before any Rails/SQL command, print `current_database()`, host, and branch endpoint and verify it is the temporary drill branch — never production.

---

## 5. Step-by-Step Drill Procedure

Record the UTC and ChST timestamps at the start and end of every phase to measure actual RTO against §1.

### Phase 0 — Capture Coordinated Business Point (`T0`)

**Goal:** Establish one exact, verifiable business point across Neon and R2 before restoring.

1. Record the live deployed Git SHA on all three production Render services (`cornerstone-payroll-usw`, `cornerstone-payroll-usw-worker`, `cornerstone-payroll-usw-employee-api`) via `render deploys list`.
2. Record UTC timestamp `T0` right after a verified backup sync of R2 (so the database point `T0` and R2 backup point correspond to the same business state — zero new payroll commits or document uploads between R2 backup completion and `T0`).
3. Via a **read-only** session (`BEGIN READ ONLY`) on production, record non-PII baseline fingerprints at `T0` in the restricted drill log:
   - `schema_migrations` count and max version
   - Row counts: `companies`, `employees`, `pay_periods` (committed), `payroll_items`, `check_print_runs`, `client_documents`, `employee_documents`, `payroll_filing_records`, `audit_logs`
   - One committed `pay_period` ID (non-PII totals only: item count, sum of gross pay, sum of net pay) for Benjo/Mark's independent verification
   - One existing committed document record (e.g., a `check_print_runs` or `employee_documents` row) — record its table, row ID, R2 object key, byte size, and SHA-256 digest (never its contents)
   - Solid Queue counts: `ready`, `scheduled`, `claimed`, `failed`, and latest `SolidQueue::Process` heartbeat

**Pass criteria (Phase 0):** Baseline SHA, `T0`, DB counts, committed pay-period totals, and reference document key/size/SHA-256 are recorded privately with zero production writes.

---

### Phase 1 — Isolated Neon PITR Restore and Encryption Verification

**Goal:** Prove a point-in-time Neon branch can be restored on isolated infrastructure, enforces RLS, passes migrations/integrity, and decrypts real encrypted columns using the backed-up `RAILS_MASTER_KEY`.

1. **Create the isolated Neon branch (start RTO clock):**
   - In the Oregon project in Neon Console (or `neonctl branches create`), create a temporary branch named `recovery-drill-YYYYMMDD` from the production primary branch at timestamp `T0` (PITR).
   - Attach a temporary compute endpoint with restricted credentials. Record creation start time and endpoint-ready time.
2. **Verify branch isolation before connecting Rails:**
   - Run a read-only `psql` check against the new branch URL (`SHOW transaction_read_only;`, `SELECT current_database(), current_user, pg_is_in_recovery();`) and verify the hostname is the **new drill branch endpoint**, not production.
3. **Boot an isolated Rails instance against the drill branch:**
   - Use either the suspended staging Render service (updated to the current `main` SHA with strict containment env vars) **or** a local Rails one-off console on the exact production Git SHA with:
     - `RAILS_ENV=production`
     - `RLS_DATABASE_URL=<drill branch direct payroll_app URL>`
     - `DATABASE_URL=<drill branch pooled owner URL>`
     - `RAILS_MASTER_KEY=<value retrieved from restricted recovery binder, NOT copied from Render>`
     - `SECRET_KEY_BASE=<value retrieved from restricted recovery binder>`
     - `RLS_CONTEXT_GUARD_MODE=raise`, `RLS_EXPECT_ENFORCED=true`
     - Outbound disabled: `CONNECTED_PAYROLL_MODE=disabled`, `PORTAL_EMAIL_NOTIFICATIONS_ENABLED=false`, and `RESEND_API_KEY` / `CLERK_SECRET_KEY` / `OPENROUTER_API_KEY` **unset**
4. **Run read-only verification checks against the drill branch:**
   - Confirm migrations: `bundle exec rails runner 'puts [ActiveRecord::Base.connection.select_value("SELECT count(*) FROM schema_migrations"), ActiveRecord::Base.connection.select_value("SELECT max(version) FROM schema_migrations")].join(" / ")'`
   - Confirm RLS enforcement: `bundle exec rails rls:status` → expect `enforced`, 0 `not_enforced`, 0 `enabled_xor_forced`, kill switch `false`, role `payroll_app` (`rolbypassrls=false`).
   - Confirm DB integrity: `bundle exec rails db:integrity` (or `payroll_child_companies:verify`) → expect clean pass.
   - **Confirm Active Record encryption access:** Run `bundle exec rails runner 'puts EncryptedDataReadiness.verify!'` (must return `true`) **and** verify decryption across the four additional encrypted models (`EmployeeTaxIdHistory`, `EmployeeW4AssistedSession`, `EmployeeAccountLink#profile_email_challenge`, `PortalNotificationDelivery#attempted_payload`) so all 10 models declaring `encrypts` are proven readable.
   - **Confirm `SECRET_KEY_BASE` digest continuity:** Verify `TaxIdDigest` / `FilingFileDigest` produces the same digest as stored rows (if any exist) when using the binder's `SECRET_KEY_BASE`.
5. **Record elapsed time (stop Neon RTO clock).**

**Pass / Fail checks (Phase 1):**
- [ ] **PASS:** Temporary Neon branch created at `T0` within target RTO (≤ 60 min).
- [ ] **PASS:** Migration count and latest version match `T0` baseline exactly.
- [ ] **PASS:** `rls:status` shows `enforced` across all protected tables, `kill_switch: false`, runtime role `payroll_app`.
- [ ] **PASS:** `EncryptedDataReadiness.verify!` returns `true` using the offline-backed-up `RAILS_MASTER_KEY`, and all 10 encrypted models decrypt without error.
- [ ] **FAIL** if any decryption error occurs, if `RAILS_MASTER_KEY` had to be pulled from Render instead of the recovery binder, or if any row count differs from `T0`.

---

### Phase 2 — R2 Replaced / Deleted Document Recovery

**Goal:** Prove a replaced or deleted document can be recovered byte-for-byte from the R2 backup copy on isolated storage.

1. **Prepare isolated scratch target (start R2 RTO clock):**
   - Use a dedicated scratch bucket (e.g., `cornerstone-payroll-recovery-drill`) or an approved isolated drill prefix (`recovery-drill/YYYY-MM-DD/`) outside all production prefixes.
   - Upload a synthetic test PDF (e.g., a freshly generated synthetic non-PII check/stub PDF, or copy an approved synthetic demo document) to `<SCRATCH_BUCKET>/recovery-drill/YYYY-MM-DD/sample-doc.pdf`.
   - Record its exact key, byte size (`wc -c`), and SHA-256 digest (`shasum -a 256`).
2. **Capture backup copy:**
   - Run the production backup mechanism (the same sync/copy job configured in §3) so `<SCRATCH_BUCKET>/recovery-drill/YYYY-MM-DD/sample-doc.pdf` is present in the backup bucket/snapshot.
3. **Simulate both failure modes on the scratch object:**
   - **Case A (Overwrite / corruption):** Upload a different payload ("corrupted replacement") to the exact same key `<SCRATCH_BUCKET>/recovery-drill/YYYY-MM-DD/sample-doc.pdf`. Confirm the scratch key now returns a different SHA-256.
   - Recover the prior version from the backup bucket back to the scratch key. Verify byte size and SHA-256 match the original exactly.
   - **Case B (Deletion):** Delete `<SCRATCH_BUCKET>/recovery-drill/YYYY-MM-DD/sample-doc.pdf` from the scratch target. Confirm `HEAD`/`GET` returns `404` / `NoSuchKey`.
   - Recover the deleted object from the backup bucket back to the scratch key. Verify byte size and SHA-256 match the original exactly.
4. **Verify real backup bucket coverage (read-only):**
   - Without mutating production, locate the Phase 0 reference document key inside the **backup bucket** (read-only `HEAD` + download to `/dev/null` through `shasum -a 256`) and confirm its byte size and SHA-256 match the production reference recorded at `T0`.
5. **Record elapsed time (stop R2 RTO clock).**

**Pass / Fail checks (Phase 2):**
- [ ] **PASS:** Overwritten scratch object recovered with exact matching byte size and SHA-256.
- [ ] **PASS:** Deleted scratch object recovered with exact matching byte size and SHA-256.
- [ ] **PASS:** Production reference document from `T0` exists in the separate backup bucket with identical byte size and SHA-256.
- [ ] **PASS:** Total recovery elapsed time ≤ 60 min.
- [ ] **FAIL** if no independent backup copy exists, if digests differ, or if any production prefix was modified.

---

### Phase 3 — Cross-Store Consistency Check (One Business Point)

**Goal:** Prove that the restored Neon branch, the recovered R2 object content, and the Active Record encryption keys all align to the same business point `T0`, verified independently by Benjo or Mark.

1. Compare Phase 0 (`T0`) table counts against the restored Neon drill branch (`companies`, `employees`, `pay_periods`, `payroll_items`, `check_print_runs`, `client_documents`, `employee_documents`, `payroll_filing_records`, `audit_logs`). All counts must match exactly.
2. Have **Benjo or Mark** independently inspect (on the isolated restored instance, without exporting PII):
   - The reference committed `pay_period` selected at `T0`: confirm status (`committed`), item count, gross pay sum, and net pay sum match `T0`.
   - One employee record on that pay period: confirm encrypted fields (e.g., last-4 SSN display) render cleanly via the restored encryption keys.
   - The reference document from `T0`: confirm the DB metadata row in the restored Neon branch points to the exact R2 object key verified in the backup bucket in Phase 2, and its downloaded bytes match the `T0` SHA-256 and open cleanly as a valid PDF.

**Pass / Fail checks (Phase 3):**
- [ ] **PASS:** All DB counts match `T0` with zero unexplained variance.
- [ ] **PASS:** Independent verifier (Benjo or Mark) confirms committed pay-period totals, decrypted field display, and matching DB↔R2 document reference/SHA-256 for one business point `T0`.
- [ ] **FAIL** if DB row points to a missing R2 object, if totals or digests diverge, or if Leon is the only verifier.

---

### Phase 4 — Queue Restart and Duplicate-Prevention Verification

**Goal:** Prove Solid Queue restarts cleanly against the restored Neon branch and does **not** duplicate payroll, filings, notices, or emails.

1. **Audit pending queue & outbound ledgers on the restored Neon branch BEFORE starting any worker:**
   - Query counts (read-only) on the drill branch:
     - `solid_queue_ready_executions`, `solid_queue_scheduled_executions`, `solid_queue_claimed_executions`, `solid_queue_failed_executions`
     - Pending outbound rows: `portal_notification_deliveries (status='pending')`, `invoice_send_schedules (status IN ('pending','queued','sending'))`, `employee_document_notices (status IN ('pending','failed'))`, `employee_email_change_notices (status IN ('pending','failed'))`, `employee_account_links (activation_notice_status IN ('pending','failed'))`, `aire_payroll_acknowledgements (delivered_at IS NULL)`, `aire_payroll_entry_acknowledgements (delivered_at IS NULL)`, `time_tracking_correction_receipts (delivered_at IS NULL)`, `aire_payroll_calendar_publications (delivery_status IN ('pending','failed'))`, `portal_upload_cleanups (completed_at IS NULL)`
   - Record all counts in the drill log.
2. **Apply outbound containment on the drill branch (mandatory before starting `bin/jobs`):**
   - Confirm `RESEND_API_KEY`, `CLERK_SECRET_KEY`, and `OPENROUTER_API_KEY` are **unset**, `PORTAL_EMAIL_NOTIFICATIONS_ENABLED=false`, `CONNECTED_PAYROLL_MODE=disabled`, and `R2_BUCKET_NAME` points to scratch (never production).
   - Clear copied active Solid Queue executions on the drill branch (do **not** retry copied `solid_queue_failed_executions`) and cancel/suppress any copied pending outbound rows so the drill worker cannot attempt real sends.
3. **Exercise the durable queue restart and replay probe (`operations:queue_probe`):**
   - With **no worker running** against the drill branch, enqueue a synthetic non-payroll probe:
     ```bash
     PROBE_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
     bundle exec rails operations:queue_probe:enqueue PROBE_ID="$PROBE_ID"
     ```
   - Restart the isolated web process (confirm PID changes), then start one isolated Solid Queue worker (`bundle exec ruby bin/jobs`) against the drill branch.
   - Verify the probe finishes with `attempt_count: 1`, `effect_count: 1`, `passed: true`:
     ```bash
     bundle exec rails operations:queue_probe:status PROBE_ID="$PROBE_ID"
     ```
   - Replay the same `PROBE_ID` and confirm `attempt_count: 2`, `effect_count: 1`, and identical `completed_at` (no second effect):
     ```bash
     bundle exec rails operations:queue_probe:replay PROBE_ID="$PROBE_ID"
     bundle exec rails operations:queue_probe:status PROBE_ID="$PROBE_ID"
     ```
   - Clean up the probe row:
     ```bash
     bundle exec rails operations:queue_probe:cleanup PROBE_ID="$PROBE_ID"
     ```
4. **Verify zero duplicate payroll, filing, or notice side effects after worker run:**
   - Let the isolated worker run through one recurring scheduler cycle (at least 5 minutes, with outbound disabled/captured).
   - Confirm against `T0` baseline on the drill branch:
     - `pay_periods` committed count unchanged; `payroll_items` count unchanged (no job commits payroll)
     - `payroll_filing_records` count unchanged (no job transmits filings)
     - `check_print_runs` count unchanged
     - `employee_documents` count unchanged (or only expected idempotent no-op)
     - Zero outbound HTTP requests attempted to production Resend, Clerk, AIRE, or production R2 prefixes (verified via worker logs and Resend/AIRE logs).
   - Stop the isolated worker immediately after verification.

**Pass / Fail checks (Phase 4):**
- [ ] **PASS:** Queue probe survives web restart, completes with `effect_count: 1`, and replay produces `attempt_count: 2` with `effect_count: 1` and unchanged `completed_at`.
- [ ] **PASS:** Worker heartbeat appears in `solid_queue_processes` and `/health/dependencies` on the isolated instance returns `200 {"status":"ok"}`.
- [ ] **PASS:** Zero duplicate payroll items, filings, check print runs, or external notices/emails sent.
- [ ] **PASS:** Historical `solid_queue_failed_executions` were **not** retried.
- [ ] **FAIL** if any external email/webhook reached a real recipient or production AIRE, or if any committed payroll/filing count changed.

---

### Phase 5 — Primary and Backup Alert Delivery Proof

**Goal:** Prove that failures trigger timely alerts that actually reach **both** the primary recipient (`admin@shimizu-technology.com`) and the named backup recipient.

Test each alert path safely without disrupting live production users:

1. **Uptime alert (`/up`):**
   - Point a test monitor check (or temporarily toggle a synthetic monitor check against a staging/isolated endpoint returning `503 {"status":"degraded"}`) and trigger a synthetic failure.
   - Verify **both** primary and backup recipients receive the alert; record trigger time, receipt time for primary, and receipt time for backup.
   - Restore the test check and confirm the recovery ("up") notification arrives at both recipients. Verify `/health/dependencies` separately for database and worker health.
2. **Application error alert:**
   - Trigger a synthetic, non-PII test exception on the isolated drill instance via `bundle exec rails operations:error_alert:test` (or `Rails.error.report`; see [Document backups and error alerts](BACKUPS_AND_ALERTS.md#4-how-to-test-an-error-alert)).
   - Verify **both** primary and backup recipients receive the alert, and confirm the alert payload contains **zero** SSNs, EINs, bank numbers, payroll amounts, or tokens.
3. **Render platform notification:**
   - Trigger a safe synthetic deploy-failure notification on a non-production/scratch Render service (or use Render's test notification if available) and confirm delivery to primary and backup recipients (or configured forwarding/webhook).
4. **Log hygiene spot check:**
   - Sample recent Render logs across staff web, worker, and employee API to confirm zero SSNs, bank numbers, EINs, raw credentials, or session tokens appear in logs.

**Pass / Fail checks (Phase 5):**
- [ ] **PASS:** Primary recipient confirms receipt of uptime, error, and platform alerts (with timestamps recorded).
- [ ] **PASS:** Backup recipient independently confirms receipt of uptime, error, and platform alerts (with timestamps recorded).
- [ ] **PASS:** Alert payloads and sampled logs contain zero PII or secrets.
- [ ] **FAIL** if only Leon receives alerts, if delivery takes > 15 minutes, or if any alert leaks PII/secrets.

---

### Phase 6 — Mandatory Cleanup and Destruction

Because the restored Neon branch holds real client PII, cleanup is **mandatory on the same day** before closing the drill:

1. Stop any isolated web/worker processes started for the drill (and verify `dev-lifecycle status` has zero leftover local processes).
2. Delete the temporary Neon drill branch (`recovery-drill-YYYYMMDD`) and confirm its compute endpoint is gone in Neon Console.
3. Delete all synthetic objects under `<SCRATCH_BUCKET>/recovery-drill/YYYY-MM-DD/` (and delete the scratch bucket if created solely for the drill). Leave the production `cornerstone-payroll-wnam` bucket and its production backup bucket untouched.
4. Re-suspend staging Render services if unsuspended for the drill.
5. Verify production health (`GET /up` and `GET /health/dependencies` return `200` on both production web services) and confirm production DB counts and latest deploy SHAs are untouched.
6. Remove any temporary local scratch files/logs created during the drill.
7. Save the signed non-PII scorecard summary (timings, pass/fail results, operator/verifier names, revision SHA) and store any private reconciliation evidence only in the restricted recovery binder.

**Pass / Fail checks (Phase 6):**
- [ ] **PASS:** Temporary Neon branch deleted and confirmed absent.
- [ ] **PASS:** Drill scratch R2 objects deleted; production bucket and backup bucket verified intact.
- [ ] **PASS:** Production `/up` and `/health/dependencies` return `200`, worker heartbeat fresh.

---

## 6. Production Cutover Procedure (Real Incident — Reference Only)

Do **not** execute this section during the Jan 5–9 drill. Use it only during a real production database incident authorized by Leon (and Dafne if during a payroll window):

1. Put production into write maintenance and suspend the worker following [Payroll write maintenance](WRITE_MAINTENANCE.md) (`WRITE_MAINTENANCE=true` on `srv-dce6fot6e07s73dkclig`, suspend `srv-dce6fpo473hc73brjpeg`, and suspend `srv-dce6fql6e07s73dkcs6g` if employee portal access must halt).
2. Create the PITR branch in the Oregon Neon project at the verified clean timestamp `T_clean`, attach compute, and verify `rls:status`, migrations, `db:integrity`, and `EncryptedDataReadiness.verify!`.
3. **Before resuming the worker**, inspect and reconcile every outbound table whose rows may have been sent *after* `T_clean` (especially `payroll_reminder_logs`, `users.invite_email_status`, `portal_notification_deliveries`, `invoice_send_schedules`, `employee_document_notices`, `employee_email_change_notices`, `aire_payroll_acknowledgements`, `portal_upload_cleanups`). Cross-check Resend's sent-email log and AIRE's received-event log for the window `[T_clean, T_incident]` so already-delivered rows are marked sent/cancelled instead of resent (Resend deduplicates identical `Idempotency-Key`s for 24 hours only, and reminders/invites currently have no Resend idempotency key).
4. Restore any missing/corrupted R2 objects from the backup bucket and verify SHA-256 digests against the restored DB references.
5. Point `DATABASE_URL` and `RLS_DATABASE_URL` on all three Oregon services and `MIGRATION_DATABASE_URL` on the web service only at the promoted Neon branch. Preserve `RAILS_MASTER_KEY` and `SECRET_KEY_BASE`. Deploy with `WRITE_MAINTENANCE=true`, verify probes, turn off `WRITE_MAINTENANCE`, and resume `srv-dce6fpo473hc73brjpeg`.
6. Record the incident, data loss window (if any), and reconciled transactions in the restricted binder.

---

## 7. Restricted Recovery Binder Contents

Keep the following artifacts in Cornerstone/Shimizu's restricted, MFA-protected recovery binder (never in Git):

- Signed RPO / RTO targets and named owners (Leon, Dafne, Benjo, Mark, plus Feb 2–6 backup operator)
- Offline copies of `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` (plus break-glass access procedure for the backup operator)
- Vendor recovery & contact sheet: Neon, Cloudflare R2, Render, Netlify, Clerk, Resend, AIRE integration contact
- Approved alert recipient list (primary + backup emails and phone/SMS) and uptime monitor URL
- Current client payroll calendar (paydays, approval cutoffs, check/funding lead times) and per-client fallback owner
- Agency filing access & fallback credentials register (EFTPS, PayGuam / DRT GuamTax, SSA BSO, ezW2 license/workstation owner) — stored in the MFA-protected password manager, never emailed
- Signed drill scorecards (Jan 5–9 technical drill + Feb 2–6 backup tabletop)

---

## 8. Manual Payroll and Filing Fallback (If Production Is Down on a Payday or Filing Deadline)

If Cornerstone Payroll is unavailable and cannot be restored with at least **4 hours** remaining before a client's payroll funding/check cutoff or statutory filing/deposit deadline, **Dafne** (or her named delegate) activates this fallback:

### A. Payday / Wage Delivery Fallback
1. **Trigger & notice:** Leon declares an outage with an ETA that threatens the client cutoff; Dafne authorizes fallback and notifies the affected client admin.
2. **Gather authoritative inputs:**
   - Approved hours/timecards from the client's source system (AIRE time app export, client-submitted hours workbook, or emailed/signed time sheets).
   - Prior-period payroll register / YTD summary (retained in Cornerstone's restricted accounting archive after every committed run) and current employee W-4/pay-rate records.
3. **Calculate gross-to-net using authoritative rules:**
   - Run payroll through Dafne's named alternate payroll software/accountant worksheet (verified against the active IRS Pub. 15-T / Guam withholding tables and current Social Security/Medicare limits).
   - Independently check gross, FIT/Guam withholding, FICA, deductions, and net pay (Mark prepares, Benjo checks, Dafne approves — preserving two-person review).
4. **Deliver wages on time:**
   - Issue manual/alternate-system checks or client bank disbursements before the client's statutory payday (respecting Guam wage-payment timing and final-pay rules).
   - Furnish written/PDF pay stubs to employees with required breakdown details.
5. **Reconcile back into Cornerstone once restored:**
   - Retain all calculation sheets, check stubs, and payment proofs in the restricted archive.
   - Import/record the off-system run into Cornerstone Payroll through the audited historical/manual reconciliation workflow before the client's next in-app payroll so YTD FICA caps, liabilities, and W-2GU/941/W-1 totals remain exact.

### B. Tax Deposit Fallback (EFTPS & Guam Form 500)
1. **Federal (FICA / Form 941 deposits):** Submit timely deposits directly via the client's authorized **EFTPS** login (or Cornerstone's authorized Form 8655 reporting-agent/Batch Provider route) using the reconciled fallback payroll totals before the federal deposit cutoff (8:00 PM ET the day before due date for EFTPS). Save the EFTPS confirmation number and date in the restricted archive.
2. **Guam withholding (Form 500):** Submit timely Guam withholding payments via **PayGuam (`500WAGE`)** or bank-counter triplicate stamped **Form 500** using the reconciled Guam FIT totals. Retain the PayGuam receipt or stamped Form 500 scan.
3. **Third-party remittances (401(k), child support, insurance):** Remit directly through each plan/agency's normal payment channel within the shorter governing deadline (Guam 5-day rule or plan/order deadline) and save receipts.

### C. Quarterly and Year-End Filing Fallback (941, W-1, SWICA, W-2GU/W-3SS, 1099-NEC/1096)
1. **Form 941 & Schedule B:** Complete the official IRS Form 941 (and Schedule B for semiweekly depositors) from the reconciled quarterly payroll registers and EFTPS receipts; file through Cornerstone's authorized e-file software or certified mail fallback before the statutory due date.
2. **Guam Form W-1 & SWICA:** File directly in **GuamTax** using the reconciled Guam withholding and quarterly wage/employee totals (prepared from retained payroll registers and Form 500 receipts).
3. **W-2GU / W-3SS (SSA + DRT) and 1099-NEC / 1096:**
   - Use the rehearsed **ezW2** (or Dafne's approved alternate filing software) workflow to generate validated EFW2 / Pub. 1220 files and paper recipient copies from reconciled annual registers.
   - Validate layouts in SSA AccuWage / approved agency test channels before live submission.
   - Record every external submission in Cornerstone's restricted external-filing register (client, form, tax period, agency, file SHA-256, filer, reviewer, submission timestamp, agency receipt, and employee/contractor furnishing proof). Cross-check filing status before re-enabling in-app filing so no duplicate original is ever transmitted.

---

## 9. Drill Acceptance Scorecard (Record Non-PII Summary Only)

| Field | Value |
|---|---|
| Drill date (ChST) | |
| Production Git SHA | |
| Reference business point `T0` (UTC / ChST) | |
| Operator | Leon |
| Independent verifier | Benjo / Mark |
| Payroll owner sign-off | Dafne |
| Phase 1 — Neon PITR restore + encryption (actual time vs ≤ 60m RTO) | PASS / FAIL (___ min) |
| Phase 2 — R2 overwrite + delete recovery (actual time vs ≤ 60m RTO) | PASS / FAIL (___ min) |
| Phase 3 — Cross-store consistency at `T0` (independent verifier) | PASS / FAIL |
| Phase 4 — Queue restart + replay + zero duplicates | PASS / FAIL |
| Phase 5 — Primary & backup alert delivery (uptime, error, Render) | PASS / FAIL |
| Phase 6 — Temp Neon branch & scratch R2 cleanup verified | PASS / FAIL |
| Restricted binder updated (targets, roles, keys, manual fallback) | PASS / FAIL |
| Overall M3 Technical Recovery Result | **PASS / FAIL** |

Any `FAIL` item blocks M3 recovery closure; fix the root cause and repeat the affected phase end-to-end.
