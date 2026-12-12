# Record Retention and Disposal Schedule (WISP Gap G-5)

**Status:** **DRAFT for Cornerstone's CPA / Qualified Individual and parallel counsel review** (not yet adopted). Legal retention periods are researched in [M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md](../legal/M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md) (A2, identifying `17 GAR § 4104(b)`) with parallel agency inquiries in [agency-inquiry-letters-2026-12-11.md](../legal/final/agency-inquiry-letters-2026-12-11.md).
**Date:** December 6, 2026.
**Covers:** Cornerstone Payroll database records, uploaded/generated files in Cloudflare R2, audit logs, and database/document backups.
**Related docs:** [WISP Platform Security Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-19.md) (§8, §12 G-5) · [Guam Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) (Q5, Q6, Q7, Q8) · [Document Backups and Error Alerts](../runbooks/BACKUPS_AND_ALERTS.md) · [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md) · [Production Data on Developer Machines (G-14)](G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md)

This is an operational draft, not legal advice. Verification tags (`[Confirmed]`, `[Primary, not re-read]`, `[Secondary]`, `[Not found]`) preserve the exact source status from [Guam Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md).

---

## 1. Governing principles

1. **Longest legal minimum wins:** Where Guam and federal rules differ, retain each record class for the longest applicable period (Guam research Q5).
2. **Safeguards Rule disposal ceiling (16 CFR 314.4(c)(6)):** Dispose of customer information securely no later than **2 years after the last date the information is used** in connection with providing a product or service, **unless** retention is required by law, needed for a legitimate business purpose, or covered by a legal hold (Guam research Q8 `[Confirmed]`).
3. **Electronic retention under Guam UETA (18 GCA § 91112):** Electronic records satisfy legal retention requirements when they accurately reflect the information and remain accessible for later reference, including when stored by a third-party service provider (Guam research Q5 `[Confirmed]`).
4. **Access window vs. archival retention:** Ending an employee's self-service app access (`former_access_until`) does not delete the employer's underlying payroll or tax records.

---

## 2. Retention and disposal schedule by record class

| Record class | Examples in Cornerstone Payroll | Proposed minimum retention | Authority & verification status | Disposal rule (after retention expires and no legal hold applies) |
|---|---|---|---|---|
| **Payroll records and pay statements** | Employee identity/pay rates, hours, additions/deductions, `pay_periods`, `payroll_items`, check registers, posted pay stubs, payment advices | **6 years** after the later of record creation, tax year end, or employee separation | Guam DOL FLSA Handbook pp. 7–8 states **6 years** under 22 GCA § 3110 (`[Confirmed]` handbook statement; **`[Not found]` — underlying GDOL regulation unverified; counsel A2 & GDOL inquiry**). 22 GCA § 3212(a) requires **3 years** for pay-stub copies (`[Confirmed]`). Federal FLSA: **3 years** payroll (29 CFR 516.5) and **2 years** timecards/wage tables (29 CFR 516.6) (`[Confirmed]`). | Dispose within 2 years after the 6-year minimum expires (or upon client instruction after offboarding once statutory retention ends). Former employees lose app access at `former_access_until` (default 2 years, `CompanyFeatures#former_access_years`, `api/app/services/company_features.rb:190-192`; enforced by `ExpireEmployeeLinksJob`, `api/app/jobs/expire_employee_links_job.rb:20-22`), while records stay archived. |
| **Employment tax filings and deposits** | Forms 941, 941-X, Guam Form 500, Form W-1, SWICA, W-2GU / W-3SS, 1099-NEC / 1096, EFTPS / PayGuam receipts, tip records, undeliverable W-2GU copies | **At least 4 years** after the tax is due or paid, whichever is later (**6 years** when bundled with payroll registers, or longer during an open 941-X / audit statute) | IRS Pub 15 and IRS W-2/W-3 instructions (`[Confirmed]`, research Q5). Guam Territorial Income Tax withholding records presumed **4 years** under mirror IRC § 6001 (**`[Not found]` — confirm with counsel & DRT**). Posted W-2GU copies stay online at least through **October 15** of the following year (corrected copies: later of Oct 15 or 90 days after posting, 26 CFR 31.6051-1(j) `[Confirmed]`; DRT mirror rule **`[Not found]`**). | Dispose within 2 years after the later of the 4-year tax minimum (or 6-year bundled payroll minimum) and closure of any open filing correction/audit. |
| **Form W-4 and Form W-9 handling** | Electronic/paper Form W-4 elections, W-4 signatures/PDFs, Form W-9 submissions, supplemental scans (`employee_signed_form_uploads`) | **At least 4 years** after the tax is due or paid, whichever is later (for W-4, after the last tax period the form was in effect; for W-9, after the related 1099-NEC return is due or paid) | IRS Pub 15; 26 CFR 31.3402(f)(5)-1(c) (`[Confirmed]`); `EmployeeSignedFormUpload::RETENTION_GUIDANCE` (`api/app/models/employee_signed_form_upload.rb:29-33`). Whether Guam uses federal Form W-4 exclusively is **`[Secondary]` / pending DRT confirmation**. | Uploaded scans are **supplemental copies only**; employers must retain signed paper originals (`SignedFormUploadActions::PAPER_RETENTION_NOTICE`, `api/app/controllers/concerns/signed_form_upload_actions.rb:6`). Unfinished W-4 drafts auto-delete nightly via `DeleteExpiredW4DraftsJob` (`api/app/jobs/delete_expired_w4_drafts_job.rb:9`). Committed uploads are currently append-only (`employee_signed_form_upload.rb:68-69,225-228`) until post-retention disposal tooling ships. |
| **Form I-9 handling** (and E-Verify remote-exam copies, if used) | `employee_i9_records`, Supplement B rehires, supplemental I-9 scans (`form_kind: "i9"`) | **The later of 3 years after hire or 1 year after termination** (never dispose while employed) | 8 CFR 274a.2(b)(2)(i) and USCIS remote-examination guidance (`[Confirmed]`, research Q5–Q6). Calculated per worker in `EmployeeI9Record#retention_details` (`api/app/models/employee_i9_record.rb:18-37`). | Access restricted to `super_admin`, `org_admin`, and `admin` (`manage_i9_verification`, `api/app/policies/staff_role_policy.rb:42-44`). Paper originals remain with the employer (`employee_signed_form_upload.rb:31`). **Counsel to confirm** target purge window promptly after `retain_until` so expired I-9s are not over-retained. |
| **Employee app and platform audit logs** | `audit_logs` (staff/client mutations and downloads via `Auditable`, `api/app/controllers/concerns/auditable.rb:25,118-135`; every employee-portal view and download via `Api::V1::EmployeePortal::BaseController`, `api/app/controllers/api/v1/employee_portal/base_controller.rb:17,44-46`; security incident records) | **At least 6 years** (matching payroll and incident retention, [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-19.md) §10.3) | Operational baseline aligned to 6-year payroll retention and Guam UETA attribution (18 GCA § 91109 `[Confirmed]`). **`[For counsel review]`**: confirm exact period and interaction with 16 CFR 314.4(c)(6). | Read-only in the app (`api/app/models/audit_log.rb:19-21`); DB append-only for `payroll_app` tracked in Gap G-8 (`api/db/rls_runtime_role.sql:6`). Retain unchanged through the 6-year window (or longer under legal hold), then purge via audited operator/scheduled disposal once tooling ships. |
| **Uploaded documents and generated files (Cloudflare R2)** | Client portal uploads (`client_documents`), QuickBooks historical stubs, generated pay stubs/checks/W-2GUs/reports, signed form scans | **Follows the underlying record class** (6 years for payroll/stubs/timesheets; 4+ years for tax/W-4/W-9; I-9 formula for I-9 scans). Unmatched email webhook events (`EmailProviderEvent`) expire after **90 days** (`api/app/models/email_provider_event.rb:11`). | Matches underlying record class above. | **Abandoned uploads** (never attached to a committed record) are auto-deleted from R2 every 5 minutes by `PortalUploadCleanupJob` (`api/app/jobs/portal_upload_cleanup_job.rb`, `api/config/recurring.yml:77-80`), which skips committed W-4/W-9/signed-form keys (`portal_upload_cleanup_job.rb:19-22`). Committed R2 objects await post-retention disposal tooling. |
| **Backups (AWS S3 document backup and Neon PITR)** | AWS S3 `cornerstone-payroll-backups-usw2` (`us-west-2`, Oregon; `cornerstone-payroll-backups` in Singapore `ap-southeast-1` until the Dec 19, 2026 region move; synced daily at 3:30 AM ChST by `StorageBackupJob`, `api/config/recurring.yml:31-34`, `api/app/services/storage_backup_service.rb`); Neon PostgreSQL WAL PITR | **AWS S3:** Objects locked **30 days** under Object Lock (governance mode) and **old (noncurrent) versions expire after 90 days** (per `docs/runbooks/BACKUPS_AND_ALERTS.md` §1.A and S3 bucket lifecycle policy — archive lifecycle rule JSON in G-1/G-2 private evidence). **Neon PITR:** Plan restore window (target ≥ 7 days; exact window recorded in G-2, `docs/runbooks/RECOVERY_DRILL.md:19,44`). | Operational continuity / recovery controls (`docs/runbooks/BACKUPS_AND_ALERTS.md`, `docs/runbooks/RECOVERY_DRILL.md`). **`[For counsel review]`**: confirm 30-day lock / 90-day noncurrent version aging satisfies disposal rules for deleted objects. | `StorageBackupService` is append/new-version only and never calls `DeleteObject` (`docs/runbooks/BACKUPS_AND_ALERTS.md:18`). When an object is deleted from primary R2, backup copies remain immutable during the 30-day Object Lock window and old versions age out after 90 days. Temporary Neon drill branches are deleted the **same day** (`docs/runbooks/RECOVERY_DRILL.md` Phase 6). |

### Future / specialized record classes (not active in Milestone 4 — for counsel awareness)

From [Guam Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) Q5:

- **FMLA records:** 3 years (29 CFR 825.500 `[Primary, not re-read]`).
- **Personnel records (hiring, discipline, termination):** 1 year Title VII/ADA (29 CFR 1602.14); 3 years ADEA payroll (29 CFR 1627.3) (`[Primary, not re-read]`).
- **Benefit plan records:** 6 years (ERISA § 107, 29 U.S.C. § 1027 `[Primary, not re-read]`).
- **OSHA 300 logs:** 5 years (29 CFR 1904.33 `[Primary, not re-read]`).
- **Davis-Bacon certified payroll:** 3 years after all work on the prime contract completes (29 CFR 5.5(a)(3), 5.6 `[Secondary]`).
- **Guam new-hire reports (5 GCA ch. 34) & Guam H-2B records (17 GAR § 7110):** Retention period **`[Not found]`** — confirm before enabling those modules.

---

## 3. Current deletion tooling status

**Automated cleanup running in production today:**

- `PortalUploadCleanupJob` (`api/app/jobs/portal_upload_cleanup_job.rb`, every 5 min) — deletes abandoned, unreferenced R2 uploads.
- `DeleteExpiredW4DraftsJob` (`api/app/jobs/delete_expired_w4_drafts_job.rb`, nightly) — deletes expired, unsigned W-4 drafts.
- `EmployeeDocuments::NoticeDeliveryEvent` (`api/app/services/employee_documents/notice_delivery_event.rb:82`) — deletes unmatched `EmailProviderEvent` rows older than 90 days (`api/app/models/email_provider_event.rb:11`).
- `ExpireEmployeeLinksJob` (`api/app/jobs/expire_employee_links_job.rb`, nightly) — closes expired 14-day invites and ended former-employee app windows, and deactivates employee-only logins with no active link.
- `SolidQueue::Job.clear_finished_in_batches` (`api/config/recurring.yml:82-84`, hourly) — clears completed background job rows.

**Not yet built (tracked to finish after counsel answers A2 and before onboarding clients outside Cornerstone's current book):**

- No automated end-of-retention purge job exists yet for payroll records, tax filings, `audit_logs`, `client_documents`, `employee_documents`, or `employee_signed_form_uploads` (`web/src/pages/legal/PrivacyPolicy.tsx:184-194`; [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-19.md) §8).
- No automated client-offboarding export-and-purge command or database `legal_hold` lock flag exists yet.
- **Interim disposal process:** Until automated tooling ships, any post-retention deletion requires written authorization from the client employer and Cornerstone's Qualified Individual, an audited operator runbook verifying no active legal hold, deletion from PostgreSQL and primary R2, and documentation of the 30-day S3 Object Lock / 90-day version expiration window.

---

## 4. Legal hold procedure

A legal hold immediately overrides all scheduled or manual disposal for covered records.

1. **Trigger:** Any written notice of litigation, government audit/inquiry (IRS, Guam DRT, Guam DOL, U.S. DOL, USCIS/ICE), subpoena, wage claim, or security incident affecting a client or employee.
2. **Activation (same business day):**
   - Cornerstone's Qualified Individual (with outside counsel) issues a written hold notice to Shimizu Technology's Qualified Individual naming: affected company(ies), record classes, employee/date scope, requester, and effective date.
   - Shimizu Technology logs the hold in the private WISP legal-hold register and suspends any manual or automated disposal affecting the scoped records.
   - If records are near a backup expiration boundary (e.g., an S3 noncurrent version or Neon PITR window needed as evidence), export an encrypted preservation copy to restricted, MFA-protected archive storage and record its SHA-256 hash.
3. **Maintenance:** Keep the hold active until written release. Confirm active holds during every quarterly access/compliance review.
4. **Release:** Only Cornerstone's Qualified Individual or outside counsel may release a hold in writing. Record the release date in the private register before normal disposal resumes.
5. **Planned tooling:** Build a per-company / per-record `legal_hold` flag into the automated disposal job so held records fail closed and cannot be purged while a hold is active.

---

## 5. Open items for Cornerstone's CPA / Qualified Individual and counsel

1. **Guam 6-year rule (packet A2):** Identify the GDOL regulation behind the 6-year handbook statement and reconcile it with the 3-year pay-stub retention in 22 GCA § 3212(a).
2. **Guam tax records:** Confirm whether Guam DRT enforces the 4-year IRC § 6001 mirror period for withholding/W-2GU records.
3. **Safeguards Rule disposal (16 CFR 314.4(c)(6)):** Confirm that retaining records through statutory minimums and disposing within 2 years after expiry (with 30-day S3 Object Lock and 90-day noncurrent version expiration on backups) satisfies the Safeguards Rule.
4. **Form I-9 post-window purge:** Confirm how soon after `EmployeeI9Record#retain_until` expired I-9 scans and records should be purged.
5. **Client exit terms (packet §6.1):** Align CSA/DPA offboarding export, retention carve-outs, and post-termination deletion timing with this schedule.
