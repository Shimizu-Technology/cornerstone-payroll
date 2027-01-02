# Document Backups and Error Alerts Runbook

**Related docs:** [Nightly database backup](DATABASE_BACKUP.md) · [Technical Recovery Drill (M3)](RECOVERY_DRILL.md) · [Staging environment](../STAGING_ENVIRONMENT.md) · [Payroll write maintenance](WRITE_MAINTENANCE.md)

Backups and error alerts are configured in Oregon. Both are off by default in a new environment until the Render variables below are set.

> **Privacy rule:** Never place real SSNs, EINs, bank/routing numbers, employee names, tokens, or personal credentials in Git, PRs, or chat. Error alert emails scrub messages automatically and never include request params, headers, bodies, user names, or record contents.

---

## 1. Environment Variables to Set on Render

### A. Daily Document Backup (`StorageBackupJob`)

At **3:30 AM ChST** daily (`30 3 * * * Pacific/Guam` in `api/config/recurring.yml`), the job reads `cornerstone-payroll-wnam` in Cloudflare R2 with the existing `R2_*` credentials. It uses separate credentials to copy missing or changed objects to AWS S3 `cornerstone-payroll-backups-usw2` in `us-west-2` (Oregon). The bucket has versioning, Object Lock in governance mode with 30-day default retention, and SSE-S3 encryption.

- **Primary R2 bucket:** read-only (`ListObjectsV2`, `GetObject`). Never writes to or deletes from the primary bucket.
- **Backup S3 bucket:** append / new-version only (`ListObjectsV2`, `HeadObject`, `PutObject`). Never calls `DeleteObject`. Overwriting a changed object creates a new S3 version; deleted primary objects remain preserved in the backup bucket.
- **Encryption:** uses bucket-default SSE-S3 (`AES256`); no client-side encryption is required.

Set on **`cornerstone-payroll-usw-worker`** (and optionally **`cornerstone-payroll-usw`** if you want to run `operations:storage_backup:run` from the web service shell):

| Variable | Required to activate | Example / Default | Purpose |
|---|---|---|---|
| `BACKUP_S3_BUCKET` | Yes | `cornerstone-payroll-backups-usw2` | Separate private AWS S3 backup bucket (versioning + Object Lock governance 30-day default retention + SSE-S3). |
| `BACKUP_S3_REGION` | Yes | `us-west-2` | AWS S3 region for the backup bucket. |
| `BACKUP_S3_ACCESS_KEY_ID` | Yes | `<backup-iam-access-key-id>` | Separate IAM user/key scoped to the backup bucket only (`s3:ListBucket`, `s3:GetObject`, `s3:PutObject`; no `s3:DeleteObject`). |
| `BACKUP_S3_SECRET_ACCESS_KEY` | Yes | `<backup-iam-secret-access-key>` | Secret for the dedicated backup S3 IAM key. |
| `BACKUP_S3_ENDPOINT` | No | Unset (AWS S3 default) | Optional custom S3-compatible endpoint URL. Leave unset for AWS S3. |
| `BACKUP_S3_MAX_OBJECTS` | No | `500` | Maximum objects copied per run. Remaining objects continue on the next run. |
| `BACKUP_S3_MAX_BYTES` | No | `2147483648` (2 GiB) | Maximum total bytes copied per run. |
| `BACKUP_S3_MAX_DURATION_SECONDS` | No | `1500` (25 min) | Soft time cap per run before stopping with `status=partial`. |
| `BACKUP_S3_MAX_OBJECT_BYTES` | No | `524288000` (500 MiB) | Per-object streaming safety limit. |

**Staging and local containment:** When `DEPLOYMENT_ENV` is `staging` or `local`, `StorageBackupService` logs once and skips all S3 calls unless `BACKUP_S3_ALLOW_NON_PRODUCTION=true` is explicitly set (and staging still enforces `StagingOutboundPolicy`). `DEPLOYMENT_ENV=local` also rejects `BACKUP_S3_*` credentials at boot.

---

### B. Scrubbed Error Alert Emails (`ErrorAlertSubscriber`)

Cornerstone Payroll uses **two independent alert paths**:
1. **External uptime monitoring (already live):** AWS Route 53 health checks + CloudWatch alarms delivering notifications through AWS SNS when health endpoints fail.
2. **Application error alert emails (enabled in production):** `ErrorAlertSubscriber` subscribes to `Rails.error` and Solid Queue job failures (`SolidQueue::ClaimedExecution#failed_with`), scrubbing messages and delivering plain-text alerts through `StagingMailTransport` / Resend. Alerts are throttled to at most **1 email per `(exception class, location)` fingerprint per hour** plus a daily cap.

Set on **all three production Render services** (`cornerstone-payroll-usw`, `cornerstone-payroll-usw-worker`, `cornerstone-payroll-usw-employee-api`):

| Variable | Required to activate | Example / Default | Purpose |
|---|---|---|---|
| `ERROR_ALERT_RECIPIENTS` | Yes | `admin@shimizu-technology.com,<backup-recipient-email>` | Comma-separated alert recipients (primary + named backup). Unset or blank disables alerts completely. |
| `ERROR_ALERT_FROM_EMAIL` | No | Falls back to `RESEND_FROM_EMAIL`, then `MAILER_FROM_EMAIL` | Optional sender override on a verified Resend domain. |
| `ERROR_ALERT_FINGERPRINT_WINDOW_SECONDS` | No | `3600` (1 hour) | Cooldown per `(exception class, controller#action or job class)`. |
| `ERROR_ALERT_DAILY_CAP` | No | `50` | Maximum alert emails sent per UTC day. |
| `ERROR_ALERT_INCLUDE_RUNNER` | No | Unset (off) | Set to `true` to also email uncaught `rails runner` errors. Leave unset on the web, worker and employee API services. Set it only on a service whose scheduled work runs through `rails runner`. |

**Skipped by default:**
- Uncaught errors from `rails runner` (Rails source `application.runner.railties`). Every production runner is an interactive session, so the person running it already sees the exception. Set `ERROR_ALERT_INCLUDE_RUNNER=true` to email them. Errors reported explicitly with their own source still email when run inside a runner, including the `operations:error_alert:test` drill.
- `SystemExit` and signals (`SignalException`, including `Interrupt`) from any source. Calling `exit` or pressing Ctrl-C is never a fault.

Web requests, Solid Queue jobs, the Tax document scanner alerts and the recovery drill are unaffected.

The same recipients and sender also get one email when a client company's web address is turned on before it opens the employee app (`NewWebAddressAlertJob`). It isn't throttled, counts once per turn-on, and is never sent for demo companies or outside production.

Uses the existing `RESEND_API_KEY` and `RESEND_FROM_EMAIL` already configured on Render. Use dedicated operational alert addresses rather than vendor login/recovery addresses.

**Staging and local containment:**
- In `DEPLOYMENT_ENV=staging`, alerts route through `StagingMailTransport` and `StagingOutboundPolicy.mail_payload`, so only allow-listed staging testers receive `[STAGING]`-prefixed messages; all other recipients are captured locally without calling Resend.
- In `DEPLOYMENT_ENV=local`, `StagingMailTransport` writes alerts to `LOCAL_MAIL_CAPTURE_DIR` JSON files with zero network calls.

---

## 2. How to Check the Last Backup

### Option A — Rake task (recommended during drills)

Run from the `api/` directory on the worker or web shell (or against a read-only restored drill branch):

```bash
bundle exec rails operations:storage_backup:status
```

This prints JSON with `last_good_at` (the latest run with `status="succeeded"`, `failed_count=0`, `truncated=false`), `last_good`, and `latest` (including `scanned_count`, `copied_count`, `skipped_count`, `failed_count`, `bytes_copied`, `duration_ms`, and `truncated`).

### Option B — Read-only SQL check

```sql
SELECT id, status, reason, scanned_count, copied_count, skipped_count,
       failed_count, bytes_copied, duration_ms, truncated, finished_at
FROM storage_backup_runs
ORDER BY finished_at DESC, id DESC
LIMIT 5;
```

### Option C — Structured logs

Search Render worker logs for `"event":"storage_backup.completed"` (or `"event":"storage_backup.skipped"` if env vars are missing).

### Trigger an on-demand backup pass

```bash
bundle exec rails operations:storage_backup:run
```

Re-running immediately after a clean run is idempotent and should report `copied_count: 0` with every unchanged object counted under `skipped_count`.

---

## 3. How to Restore One Object from the Backup Bucket

During the [M3 Recovery Drill](RECOVERY_DRILL.md#phase-2--r2-replaced--deleted-document-recovery), run restore writes against a **scratch bucket or isolated drill prefix only** — never overwrite production prefixes during a drill.

If `BACKUP_S3_ENDPOINT` is unset (AWS S3), omit `--endpoint-url`. If you ever test against a custom S3-compatible backup endpoint, add `--endpoint-url "$BACKUP_S3_ENDPOINT"` to the backup commands.

1. **Inspect the object (and its version history if overwritten) in the backup bucket (read-only):**

   ```bash
   AWS_ACCESS_KEY_ID="$BACKUP_S3_ACCESS_KEY_ID" \
   AWS_SECRET_ACCESS_KEY="$BACKUP_S3_SECRET_ACCESS_KEY" \
   aws s3api list-object-versions \
     --region "$BACKUP_S3_REGION" \
     --bucket "$BACKUP_S3_BUCKET" \
     --prefix "<OBJECT_KEY>"
   ```

   Pick the `VersionId` for the desired pre-overwrite or pre-deletion version (or omit `--version-id` to fetch the latest version).

2. **Download the backup object version to a temporary file and verify byte size + SHA-256:**

   ```bash
   TMP_FILE="$(mktemp)"
   trap 'rm -f "$TMP_FILE"' EXIT

   AWS_ACCESS_KEY_ID="$BACKUP_S3_ACCESS_KEY_ID" \
   AWS_SECRET_ACCESS_KEY="$BACKUP_S3_SECRET_ACCESS_KEY" \
   aws s3api get-object \
     --region "$BACKUP_S3_REGION" \
     --bucket "$BACKUP_S3_BUCKET" \
     --key "<OBJECT_KEY>" \
     --version-id "<VERSION_ID>" \
     "$TMP_FILE"

   wc -c "$TMP_FILE"
   shasum -a 256 "$TMP_FILE"
   ```

   (For the latest version without specifying a version ID, drop `--version-id "<VERSION_ID>"`.)

3. **Upload the verified bytes to the target R2 bucket (scratch bucket for a drill, or primary R2 bucket during an authorized incident):**

   ```bash
   AWS_ACCESS_KEY_ID="$TARGET_R2_ACCESS_KEY_ID" \
   AWS_SECRET_ACCESS_KEY="$TARGET_R2_SECRET_ACCESS_KEY" \
   aws s3 cp \
     --endpoint-url "$TARGET_R2_ENDPOINT" \
     --region auto \
     "$TMP_FILE" \
     "s3://${TARGET_R2_BUCKET}/<OBJECT_KEY>"
   ```

4. **Verify the restored object matches byte-for-byte:**

   ```bash
   AWS_ACCESS_KEY_ID="$TARGET_R2_ACCESS_KEY_ID" \
   AWS_SECRET_ACCESS_KEY="$TARGET_R2_SECRET_ACCESS_KEY" \
   aws s3 cp \
     --endpoint-url "$TARGET_R2_ENDPOINT" \
     --region auto \
     "s3://${TARGET_R2_BUCKET}/<OBJECT_KEY>" - | shasum -a 256
   ```

Confirm the SHA-256 digest matches step 2 (and the baseline `T0` digest for a drill or DB metadata row for a real incident).

---

## 4. How to Test an Error Alert

Run the synthetic non-PII alert task from `api/`:

```bash
bundle exec rails operations:error_alert:test
```

This reports one synthetic `StandardError` through `Rails.error.report` with `job_class: "OperationsErrorAlertTest"` and prints `{"event":"error_alert_test_dispatched","configured":true,"environment":"..."}`.

**Verify:**
1. Both the primary recipient and the named backup recipient in `ERROR_ALERT_RECIPIENTS` receive the email within a few minutes.
2. The email contains only: `Exception`, scrubbed `Message`, `Location`, `Request ID`, `Release`, `Environment`, `Process Role`, `Severity`, and `Occurred At`.
3. Re-running `bundle exec rails operations:error_alert:test` immediately within the same hour is throttled (no duplicate email sent for the same `(StandardError, OperationsErrorAlertTest)` fingerprint).
4. In `DEPLOYMENT_ENV=local`, inspect the newest JSON file in `$LOCAL_MAIL_CAPTURE_DIR` instead of checking an inbox.
