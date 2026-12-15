# Key and Credential Procedure (WISP Gap G-3)

**Status:** **DRAFT for Cornerstone's CPA / Qualified Individual and counsel review** (not yet adopted).
**Date:** December 6, 2026.
**Covers:** Cornerstone Payroll production encryption keys, signing secrets, and runtime provider credentials (`cornerstone-payroll-usw`, `cornerstone-payroll-usw-worker`, and `cornerstone-payroll-usw-employee-api`).
**Related docs:** [WISP Platform Security Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) (§4.2, §12 G-3) · [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md) · [Payroll Write Maintenance](../runbooks/WRITE_MAINTENANCE.md) · [August 24, 2026 Encryption Incident](../PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md) · [Provider Access Review (G-9)](G9_PROVIDER_ACCESS_REVIEW_DRAFT.md)

This is an operational security procedure, not legal advice. Once Cornerstone's CPA / Qualified Individual and Shimizu Technology's Qualified Individual approve it, it attaches to the WISP platform addendum and closes Gap G-3.

---

## 1. Keys and secrets in scope

| Key or secret | What it protects | Where the running app reads it |
|---|---|---|
| `RAILS_MASTER_KEY` | Decrypts `api/config/credentials.yml.enc`, which holds the production Active Record Encryption key set (`primary_key`, `deterministic_key`, `key_derivation_salt`; `api/lib/active_record_encryption_configuration.rb:4-8,54-58`) protecting all 13 encrypted columns across 10 models (`api/app/services/encrypted_data_readiness.rb:10-21`; listed in [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §4.2), plus the versioned HMAC/lookup keys: W-4 SSN fingerprint (`W4_SSN_FINGERPRINT_KEY_V1`, `api/app/services/w4_ssn_fingerprint.rb:18`), W-9 TIN fingerprint (`W9_TIN_FINGERPRINT_KEY_V1`, `api/app/services/w9_tin_fingerprint.rb:71`), and timekeeping kiosk PIN/code lookup (`TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V1`, `api/app/services/timekeeping/kiosk_lookup_key.rb:20,39`). | Render environment variable on all three production services. In production, a complete Rails credentials key set takes precedence over environment `ACTIVE_RECORD_ENCRYPTION_*` variables, and conflicting sources fail `production:readiness` (`api/config/initializers/000_active_record_encryption.rb:22-38`, `api/app/services/production_readiness.rb:265-274`). |
| `SECRET_KEY_BASE` | Signs Rails sessions and cookies, and derives the HMAC-SHA256 keys for persisted `TaxIdDigest` (`api/app/services/tax_id_digest.rb:12-24`) and `FilingFileDigest` (`api/app/services/filing_file_digest.rb:16-73`). | Render environment variable on all three production services. Must be identical across web, worker, and employee API. |
| Provider and database runtime secrets | Database URLs (`DATABASE_URL`, `RLS_DATABASE_URL`, `MIGRATION_DATABASE_URL`), Clerk (`CLERK_SECRET_KEY`), Cloudflare R2 (`R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`), AWS S3 backup (`BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY`), Resend (`RESEND_API_KEY`, `RESEND_WEBHOOK_SECRET`), Redis (`RACK_ATTACK_REDIS_URL`), integration secrets (`PAYROLL_SHARED_SECRET`), and optional AI key (`OPENROUTER_API_KEY` if enabled). | Render environment variables scoped to the services that need them (`docs/runbooks/BACKUPS_AND_ALERTS.md` §1, `docs/rollout/M4_EMPLOYEE_PLATFORM_RUNBOOK.md`). |

**Why single-source encryption matters:** After the August 24, 2026 key-mismatch incident (`docs/PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md`), the application resolves Active Record Encryption atomically from Rails credentials when present and rejects conflicting environment overrides in `production:readiness` (`api/app/services/production_readiness.rb:268-274`). Do not maintain a second copy of `ACTIVE_RECORD_ENCRYPTION_*` variables on Render when Rails credentials are authoritative.

---

## 2. Where keys must be backed up

1. **Offline copy outside Render:** Keep authoritative backups of `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` outside Render in an **MFA-protected password manager** inside the restricted recovery binder (`docs/runbooks/RECOVERY_DRILL.md` §3, §7). Losing `RAILS_MASTER_KEY` makes every encrypted SSN, bank number, contractor EIN, and encrypted payload in PostgreSQL and in Neon backups permanently unreadable.
2. **Labeling and metadata:** Store each key as its own vault item showing the service name, environment (`production`), key purpose, date created or rotated, and last recovery-drill verification date. Store break-glass instructions for the backup operator alongside it.
3. **Never in Git, chat, or email:**
   - Never commit `api/config/master.key`, `api/config/credentials/*.key`, `.env` files, or raw secret values to Git (`api/.gitignore:1-3,31-33`; `docs/STAGING_ENVIRONMENT.md:7`).
   - Never paste `RAILS_MASTER_KEY`, `SECRET_KEY_BASE`, or provider keys into email, SMS, Slack/Teams, GitHub issues/PRs, AI chat tools, or support tickets (`docs/runbooks/RECOVERY_DRILL.md:9`).
4. **Separate non-production secrets:** Staging (`docs/STAGING_ENVIRONMENT.md:19,26`) and local production mirrors (`ops/local-prod/README.md:29`; `api/lib/local_deployment.rb:53-56`) must use separate non-production secrets. `DEPLOYMENT_ENV=local` refuses to boot with live keys or remote credentials.

---

## 3. Who may access production keys

| Role | Access level | Scope and rules |
|---|---|---|
| **Owner/engineer (Shimizu Qualified Individual)** | Primary custodian | Holds routine MFA-protected access to Render and the recovery binder for deploys, readiness checks, and incident rotation. |
| **Named backup operator** (recorded in WISP §13 and the recovery binder) | Break-glass only | Uses recovery-binder access only when the primary custodian is unavailable or during an authorized recovery tabletop (`docs/runbooks/RECOVERY_DRILL.md` §2, §7). Never holds routine day-to-day console sessions outside approved drills or emergencies. |
| **Cornerstone Qualified Individual** | Oversight and approval | Does not hold raw encryption keys for routine work; authorizes emergency rotations/cutovers during payroll windows and signs off quarterly access reviews ([G-9](G9_PROVIDER_ACCESS_REVIEW_DRAFT.md)). |
| **Cornerstone Preparers/Checkers, client admins, employees, contractors, AI tools** | **No access** | Never granted Render, Neon, recovery-binder, or key access. |

---

## 4. When to rotate keys and credentials

Rotate immediately (same day) when any of these occurs:

- **Staff or operator departure / role change:** Anyone who had access to Render, Neon, the password manager vault, or the recovery binder leaves or moves to a role that no longer requires access. Revoke console access first, then rotate exposed credentials.
- **Suspected or confirmed exposure:** A key is accidentally logged, pasted into chat/email, committed to a repository, stored on a lost/stolen device, or implicated in a vendor security notice.
- **Routine review (counsel / Cornerstone's CPA / Qualified Individual to confirm cadence):**
  - Verify `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` binder copies during every annual recovery drill (`docs/runbooks/RECOVERY_DRILL.md` Phase 1) and review active provider keys every quarter ([G-9](G9_PROVIDER_ACCESS_REVIEW_DRAFT.md)).
  - **Open decision for Cornerstone's CPA / Qualified Individual and counsel:** Confirm whether non-encryption provider API tokens (Resend, R2, S3 backup IAM, Clerk) should also rotate on a fixed annual schedule or on event triggers only.

---

## 5. Rotation procedures

Before any production key rotation that requires service restarts or database writes, schedule a quiet window and place production in write maintenance (`docs/runbooks/WRITE_MAINTENANCE.md`). Never test a destructive key change against live production first; verify on a temporary Neon branch (`docs/runbooks/RECOVERY_DRILL.md` Phase 1) whenever database ciphertext or digests are affected.

### 5.1 Provider API keys and database passwords

Applies to `DATABASE_URL` / `RLS_DATABASE_URL` / `MIGRATION_DATABASE_URL`, `CLERK_SECRET_KEY`, `R2_*`, `BACKUP_S3_*`, `RESEND_API_KEY`, `RESEND_WEBHOOK_SECRET`, `RACK_ATTACK_REDIS_URL`, `PAYROLL_SHARED_SECRET`, and `OPENROUTER_API_KEY` (if set):

1. Create the replacement key/password in the provider console with least-privilege scope (for example, keep the S3 backup IAM key limited to `s3:ListBucket`, `s3:GetObject`, and `s3:PutObject` with no `s3:DeleteObject`; `docs/runbooks/BACKUPS_AND_ALERTS.md:27`).
2. Update the variable on every affected Render service (`cornerstone-payroll-usw`, `cornerstone-payroll-usw-worker`, `cornerstone-payroll-usw-employee-api`).
3. Deploy the services and run `bundle exec rails production:readiness` (`api/app/services/production_readiness.rb`) to confirm live probes pass.
4. Revoke or delete the old key in the provider console.
5. Update the recovery binder entry (if backed up there) and record the rotation date, reason, and operator in private WISP records.

### 5.2 `RAILS_MASTER_KEY` (without changing inner encryption keys)

Use this when the master key file/env var was exposed or an operator left, and you need to re-encrypt `api/config/credentials.yml.enc` without touching database ciphertext:

1. On a FileVault-encrypted workstation, generate a new 32-hex-character master key and re-encrypt `api/config/credentials.yml.enc` while keeping the inner `active_record_encryption` keys and versioned HMAC/lookup keys (`W4_SSN_FINGERPRINT_KEY_V*`, `W9_TIN_FINGERPRINT_KEY_V*`, and `TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V*`) unchanged.
2. Open and merge a PR containing only the re-encrypted `api/config/credentials.yml.enc` (never commit `api/config/master.key`).
3. Enter write maintenance (`docs/runbooks/WRITE_MAINTENANCE.md`).
4. Save the new `RAILS_MASTER_KEY` in the offline MFA-protected recovery binder (keep the prior entry tagged "retired — pre-<date>" only until the deploy and next backup verify cleanly, then delete it if compromised).
5. Update `RAILS_MASTER_KEY` on all three Render services and deploy the new commit together.
6. Run `bundle exec rails production:readiness` and `bundle exec rails runner 'puts EncryptedDataReadiness.verify!'` (`api/app/services/encrypted_data_readiness.rb:23-39`) to confirm all 10 encrypted models decrypt cleanly.
7. Exit write maintenance, delete any temporary local key files, and confirm `api/config/master.key` is absent or contains no production value left behind.

### 5.3 Inner Active Record Encryption keys (only if inner keys were exposed)

**Never overwrite `primary_key`, `deterministic_key`, or `key_derivation_salt` in place while encrypted rows exist** (`docs/PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md`; `docs/STAGING_ENVIRONMENT.md:88`).

1. Rehearse the full sequence on an isolated Neon PITR branch first (`docs/runbooks/RECOVERY_DRILL.md` Phase 1).
2. Configure Rails Active Record Encryption multi-key arrays (retaining the old key for decryption while adding the new key for new writes) inside `api/config/credentials.yml.enc`.
3. Deploy, then run a rehearsed, audited re-encryption pass across every target returned by `EncryptedDataReadiness.targets` (`api/app/services/encrypted_data_readiness.rb:10-21`), including deterministic columns (`employees.ssn_encrypted`, `employees.contractor_ein`).
4. Verify on an isolated branch that `EncryptedDataReadiness.verify!` passes with **only** the new key configured.
5. Remove the old inner key from `api/config/credentials.yml.enc`, redeploy under write maintenance, and re-run `production:readiness` and `EncryptedDataReadiness.verify!`.

### 5.4 Versioned HMAC/lookup keys (`W4_SSN_FINGERPRINT_KEY_V<N>`, `W9_TIN_FINGERPRINT_KEY_V<N>`, `TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V<N>`)

All three keys in `api/config/credentials.yml.enc` are versioned by design so new writes can move to `V2` without breaking existing records:

- **`W4_SSN_FINGERPRINT_KEY_V<N>`** (`api/app/services/w4_ssn_fingerprint.rb:6,18`): add `W4_SSN_FINGERPRINT_KEY_V2` to `api/config/credentials.yml.enc`, bump `W4SsnFingerprint::CURRENT_VERSION`, and **keep `V1`** in credentials so historical signed W-4 evidence remains verifiable (`docs/plans/DIGITAL_W4_PLAN_2026-12.md:445`).
- **`W9_TIN_FINGERPRINT_KEY_V<N>`** (`api/app/services/w9_tin_fingerprint.rb:4,71`): add `W9_TIN_FINGERPRINT_KEY_V2` to `api/config/credentials.yml.enc`, bump `W9TinFingerprint::CURRENT_VERSION`, and **keep `V1`** in credentials so historical signed W-9 evidence and tax-ID history remain verifiable (`docs/plans/DIGITAL_W4_PLAN_2026-12.md:253,568`).
- **`TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V<N>`** (`api/app/services/timekeeping/kiosk_lookup_key.rb:14,20,39`): add `TIMEKEEPING_KIOSK_PIN_LOOKUP_KEY_V2` to `api/config/credentials.yml.enc`, bump `Timekeeping::KioskLookupKey::CURRENT_VERSION`, and **keep `V1`** in credentials so active kiosk PIN/code lookups and recent lock-event digests remain verifiable until no active credentials or 24-hour lock events reference `V1` (`Timekeeping::KioskLookupKey.required_versions`, `api/app/services/timekeeping/kiosk_lookup_key.rb:51-62`).

### 5.5 `SECRET_KEY_BASE`

Treat `SECRET_KEY_BASE` rotation as a coordinated event because `TaxIdDigest` (`api/app/services/tax_id_digest.rb:23`) and `FilingFileDigest` (`api/app/services/filing_file_digest.rb:71`) derive their HMAC keys from `secret_key_base`. Rotating `SECRET_KEY_BASE` invalidates Rails signed cookies/sessions and changes newly computed filing digests compared to historical `AuditLog` rows created under the old key.

1. Confirm no year-end filing download/sign-off workflow is mid-flight, and archive any needed pre-rotation filing digest verification evidence.
2. Enter write maintenance (`docs/runbooks/WRITE_MAINTENANCE.md`).
3. Generate a new 128-hex-character `SECRET_KEY_BASE` (`bin/rails secret`) and save it in the offline MFA-protected recovery binder. If historical `FilingFileDigest` offline verification may be needed later and the old key was **not** compromised, archive the old key in a separate retired-verification binder entry with its active date range (delete it if rotated due to compromise).
4. Update `SECRET_KEY_BASE` identically on all three Render services, deploy, and run `bundle exec rails production:readiness`.
5. Exit write maintenance and record the exact rotation timestamp in private WISP records.
6. *Engineering follow-up (for Cornerstone's QI and Shimizu's QI to prioritize):* If routine periodic rotation of `SECRET_KEY_BASE` is required, move `TaxIdDigest` and `FilingFileDigest` to dedicated versioned keys (matching `W4SsnFingerprint`) so historical audit digests stay verifiable without retaining old `SECRET_KEY_BASE` values.

---

## 6. How disaster recovery uses these keys

Full step-by-step restore instructions live in the [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md):

- **Pre-drill gate (§3):** Confirm offline copies of `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` exist in the restricted recovery binder outside Render before starting.
- **Neon PITR restore and decryption proof (Phase 1, lines 98–119):** The operator boots an isolated Rails instance against the restored Neon branch using `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` **pulled from the offline recovery binder** (never copied from Render during a drill — pulling from Render fails Phase 1). The operator then runs:
  - `bundle exec rails runner 'puts EncryptedDataReadiness.verify!'` (`api/app/services/encrypted_data_readiness.rb:23`) and confirms all 10 encrypted models decrypt cleanly;
  - `TaxIdDigest` and `FilingFileDigest` continuity checks against stored rows using the binder's `SECRET_KEY_BASE`.
- **Production cutover (§6, step 5):** When promoting a restored Neon branch during a real incident, update `DATABASE_URL` and `RLS_DATABASE_URL` across all three Oregon services and `MIGRATION_DATABASE_URL` on web only while preserving the matching `RAILS_MASTER_KEY` and `SECRET_KEY_BASE`, then verify `bundle exec rails production:readiness` before ending write maintenance.

---

## 7. Open questions for Cornerstone's CPA / Qualified Individual and counsel

1. **Backup custodian:** Confirm the named backup operator who will hold break-glass recovery-binder access for the February 2–6, 2027 recovery tabletop (WISP §13).
2. **Scheduled rotation cadence:** Confirm whether event-driven rotation (departure or suspected exposure) plus annual drill verification is sufficient for `RAILS_MASTER_KEY` / `SECRET_KEY_BASE`, and whether provider API tokens should rotate on an annual calendar schedule.
