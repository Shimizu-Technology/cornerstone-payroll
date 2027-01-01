# Shimizu Technology Platform Security Addendum to Cornerstone's WISP

**Status:** **FINAL — ready for adoption and signature by Cornerstone's CPA / Qualified Individual and Shimizu Technology's Owner / Qualified Individual in §13.** Becomes part of Cornerstone's Written Information Security Program (WISP) upon signature.
**Version / Date:** `2026-12-13` (December 13, 2026; supersedes [`2026-12-11`](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md)). The only changes are hosting locations and the names of the moved services and backup bucket, after the region move to US West (Oregon) on December 12, 2026 ([plan](../runbooks/REGION_MOVE_US_WEST_PLAN.md)). Everything else, including the code baseline below, is as of `2026-12-11`.
**Covers:** Cornerstone Payroll (`payroll.shimizu-technology.com`, its API web service, background worker, dedicated employee API, employee website, database, R2 file storage, and S3 document backups) and the Milestone 4 employee app.
**Code baseline:** Every technical statement below was verified against `Shimizu-Technology/cornerstone-payroll` `origin/main` at `78df1e56d` on December 11, 2026, with cited file paths. Production rollout facts for MFA (December 5, 2026), RLS (December 1, 2026), and live-client drift gating (December 6, 2026) reflect the cited rollout records. The employee-record rule for full SSNs and EINs in §3 and the audit entry for showing one in §4 were added on January 1, 2027, and take effect when that change is released.
**Regulatory alignment:** Mapped to the FTC Safeguards Rule (**16 CFR Part 314**, with `§ 314.4` controls implemented or scheduled and `§ 314.6` small-entity scope noted in §2), IRS Publications 4557 and 5708, Guam Breach Notification Law (**9 GCA Chapter 48**), Guam Accountancy Act (**22 GCA § 35117** / AICPA ET §§ 1.150.040, 1.700.040), and Guam recordkeeping rules (**17 GAR § 4104(b)**; **22 GCA § 3212(a)**).
**Parallel specialist review:** Outside legal and agency items run in parallel (non-blocking) and are tracked in [SPECIALIST_REVIEW_LIST.md](../legal/SPECIALIST_REVIEW_LIST.md) and [M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md](../legal/M4_COUNSEL_RESEARCH_POSITIONS_2026-12-11.md). This document is an operational security addendum, not formal legal advice.

**Status labels used below:**

- **In place:** Verified in `origin/main` (`78df1e56d`) or live in production per the cited rollout record.
- **Built, off:** Merged in `origin/main` but switched off per company or environment variable in production.
- **Planned:** Scheduled operational task or future milestone control.
- **Gap:** Open operational action with a named owner role and target date in §12.

---

## 1. Purpose, Scope, and Integration with Cornerstone's WISP

Under the FTC Safeguards Rule (`16 CFR 314.2(h)`, `314.4`) and IRS Publications 4557 and 5708, Cornerstone Accounting and Business Management ("Cornerstone") must maintain a firm-wide Written Information Security Program (WISP) covering its tax and accounting operations, including **Cornerstone Payroll** as a covered system operated by Shimizu Technology as a service provider (`16 CFR 314.2(r)`, `314.4(f)`).

This addendum works under **either** of Cornerstone's current WISP postures (selected by Cornerstone's CPA / Qualified Individual in §13):

- **Option A (Existing Firm WISP):** Cornerstone's CPA / Qualified Individual attaches this addendum as the Cornerstone Payroll platform security schedule and records Shimizu Technology in Cornerstone's system inventory and service-provider oversight file (`16 CFR 314.4(f)`).
- **Option B (Companion Office WISP Adopted Together):** This addendum covers only the Cornerstone Payroll platform and **cannot stand alone** for Gate G2. Cornerstone simultaneously adopts a companion office WISP covering its office laptops, network, email, paper files, client EFTPS/GuamTax credentials, and Cornerstone Tax before Gate G2 closes.

**Scope boundary & IRC § 7216 / Guam mirror-code firewall:**
- This addendum covers the **Cornerstone Payroll** platform built and operated by Shimizu Technology. It does **not** cover Cornerstone's office devices, paper records, client EFTPS or GuamTax logins, or AIRE Services' separate time app.
- **Tax Practice isolation (`IRC § 7216` / `48 U.S.C. § 1421i`):** While the repository also contains an isolated Tax Practice module (`22` tables in `RlsTables::RLS_TAX_PROTECTED_TABLES`, separate `tax_audit_logs`, and dedicated AWS storage/GuardDuty malware-scanning infrastructure per `docs/runbooks/TAX_STORAGE_AND_MALWARE_SCANNING.md`), that module remains **inert/off** for live clients. Because Payroll servers and database run in the **United States (Oregon)** and other sub-processors also run on the U.S. mainland, all off-island, Cornerstone Payroll must be used strictly for employer payroll and W-2GU furnishing—not as a Chapter 1 income tax preparation repository—pending tax-counsel review of federal `Treas. Reg. §§ 301.7216-2(d)`, `301.7216-3`, `301.7216-3(b)(4)`, and Guam mirror-code substitution under `48 U.S.C. § 1421i` (tracked as HIGH priority in [SPECIALIST_REVIEW_LIST.md](../legal/SPECIALIST_REVIEW_LIST.md) #1).

---

## 2. Qualified Individuals and Annual Reporting (16 CFR 314.4(a), (i))

| Organization | Qualified Individual | Backup | Responsibility |
|---|---|---|---|
| **Shimizu Technology** | **Shimizu Technology Owner / Qualified Individual** *(named in §13)* | Named backup recorded in §13 / private recovery binder | Platform security program: this addendum, quarterly access reviews, change management, vulnerability scanning, backup/restore drills, platform incident response, and annual written security report to Cornerstone. |
| **Cornerstone Accounting and Business Management** | **Cornerstone's CPA / Qualified Individual** *(designated in §13)* | Named backup recorded in §13 | Cornerstone's firm-wide WISP, contractual and periodic oversight of Shimizu Technology as service provider (`16 CFR 314.4(f)`), Cornerstone staff security training, and client/employee/FTC breach-notice decisions with counsel. |

**Annual written report (`16 CFR 314.4(i)`):** Shimizu Technology's Qualified Individual delivers a written security status and risk-assessment report to Cornerstone's Qualified Individual annually (and after any material security event), covering overall program compliance, risk assessment updates, service-provider status, scan/drill results, security events, and recommended changes.

**Small-entity exemption note (`16 CFR 314.6`):** If Cornerstone holds customer information on fewer than 5,000 consumers, `16 CFR 314.6` exempts only written risk assessments (`§ 314.4(b)(1)`), penetration testing/scanning (`§ 314.4(d)(2)`), written incident response plans (`§ 314.4(h)`), and board reports (`§ 314.4(i)`)—never Qualified Individual, MFA, encryption, disposal, service-provider contracts, or FTC breach notification. This addendum maps the full `§ 314.4` control structure as **implemented or scheduled**; because the annual external penetration test (G-7), live passive production ZAP scan (G9), and first quarterly access review (G-9) are still scheduled rather than completed, Cornerstone effectively relies on `§ 314.6` for those scheduled items until each is completed.

---

## 3. Data and System Inventory

### 3.1 Data Held by the Platform

| Data class | Primary storage | Protection & notes |
|---|---|---|
| Employee identity: legal name, address, phone, email, date of birth | Neon PostgreSQL (`employees`) | TLS in transit, PostgreSQL RLS (enforced), role-based access. DOB and address are not application field-encrypted (`api/db/schema.rb`; G-15 tracks DOB evaluation). |
| Social Security numbers (SSNs) | Neon PostgreSQL, field-encrypted (§4.2) | Displayed only as last 4 digits (`XXX-XX-1234`) on pay stubs (`api/app/services/pay_stub_generator.rb:182`) and employee W-2GU copies (`api/app/services/w2_gu_official_copies.rb:365-373`). Full SSNs are produced for official filings (SSA EFW2, DRT Copy 1) restricted to `manage_client_administration` (`api/app/policies/staff_role_policy.rb:315-322`). On an employee's record, staff pages and API answers carry the last 4 digits only. Staff who can open that employee can press **Show** for the full number (`POST /api/v1/admin/employees/:id/reveal_tax_id`), and each view is recorded (see log & audit below). |
| Bank routing & account numbers | Neon PostgreSQL, field-encrypted (§4.2) | Never displayed or editable in the employee app; MoSa's has zero bank numbers stored in Payroll. |
| Contractor EINs, tax ID history & W-2c SSN snapshots | Neon PostgreSQL, field-encrypted (§4.2) | `employees.contractor_ein`, `employee_tax_id_history.tin_encrypted`, `w2c_correction_items.before_ssn` / `after_ssn`. The EIN on a contractor's record follows the same last-4 and recorded **Show** rule as an SSN. |
| Employer EINs | Neon PostgreSQL (`companies.ein`) | Business identifier; tenant-isolated by RLS. |
| Pay, tax, deduction, W-4, YTD & filing records | Neon PostgreSQL | Tenant-isolated by enforced PostgreSQL RLS (`api/lib/rls_tables.rb`). |
| Generated PDFs (checks, stubs, W-2GUs, reports, filings) & uploaded files | Cloudflare R2 (private bucket) + AWS S3 encrypted backups (`us-west-2`) | Served via authenticated API endpoints or short-lived signed URLs (default 1 hour, `api/app/services/r2_storage_service.rb:183-193`); PDFs served to employees with `Cache-Control: no-store` and SHA-256 fingerprint verification. |
| Sensitive payloads, challenges, sessions & integration secrets | Neon PostgreSQL, field-encrypted (§4.2) | All 20 encrypted attributes across 13 models listed in §4.2. |
| Login credentials, MFA factors & sessions | Clerk; PostgreSQL `users` (role, company access, access level) | Cornerstone Payroll never stores user passwords or MFA secrets. |
| Audit log | Neon PostgreSQL (`audit_logs`) | Application read-only (`api/app/models/audit_log.rb:19-21`); DB `REVOKE UPDATE, DELETE, TRUNCATE` for `payroll_app` in `api/db/rls_runtime_role.sql:8` (verify live application in G-8). |

**Client bank, EFTPS, and GuamTax credentials:** No database column stores client agency or bank passwords (`api/db/schema.rb`). Cornerstone staff policy (`docs/security/G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md`) prohibits typing or sending client credentials in Payroll notes, portal messages, or email (G-11).

### 3.2 Systems, Hosting Locations, and Sub-Processors

Verified against `web/src/pages/legal/PrivacyPolicy.tsx`, `api/config/storage.yml`, `web/scripts/finalize-surface-dist.mjs`, `docs/runbooks/BACKUPS_AND_ALERTS.md`, and `docs/runbooks/SENTRY_ERROR_TRACKING.md` on December 11, 2026:

| Provider | Role | Data handled | Hosting / processing region |
|---|---|---|---|
| **Render** | Hosts Payroll API web service, Solid Queue background worker, and dedicated employee API (`cornerstone-payroll-usw-employee-api`, `APP_PROCESS_ROLE=employee_web`) | All payroll data in memory during requests/jobs; runtime env secrets | **United States (Oregon)** |
| **Neon** | Hosts PostgreSQL database (primary, cache, queue, cable) with enforced RLS | All structured data in §3.1 | **United States (Oregon, `aws-us-west-2`)** |
| **AWS** | Private S3 document backup bucket (`cornerstone-payroll-backups-usw2`, SSE-S3, versioning, 30-day Object Lock governance retention) and Route 53 / CloudWatch / SNS uptime health checks. *(Separate Tax storage & GuardDuty malware-scanning buckets are wired in code but inert/off until provisioned.)* | Backup copies of R2 uploaded files and generated PDFs/artifacts; non-PII uptime probes | **United States** (backups in Oregon, `us-west-2`; uptime alarms in `us-east-1`) |
| **Cloudflare** | DNS, network edge, and R2 private object storage (`api/config/storage.yml`) | Uploaded files and generated PDFs/artifacts | United States or other countries |
| **Netlify** | Hosts static frontend bundles (staff/client site and separate employee site) | Static assets only; no customer database | United States or other countries |
| **Clerk (Pro)** | Authentication, invitations, mandatory two-step verification (SMS verification codes to Guam numbers, backup codes, passkeys, TOTP), and sessions | Names, emails, mobile numbers enrolled for SMS MFA, credentials/passkeys, session metadata | United States or other countries |
| **Resend** | Transactional email (invitations, W-2GU / corrected-stub availability notices, portal alerts) and signed delivery/bounce webhooks | Recipient addresses and non-sensitive notice text (never dollar amounts or SSNs) | United States or other countries |
| **Google** | Optional "Sign in with Google" and Google Fonts | OAuth identity only for users who choose Google sign-in | United States or other countries |
| **PostHog** | Optional privacy-scrubbed anonymous device-level usage analytics (`VITE_PUBLIC_POSTHOG_ENABLED`; off by default; disabled in staging, local, support sessions, and `/assisted-w4`; UUIDv7 anonymous ID only; IP discarded; honors DNT/GPC; no PII, amounts, IDs, text, or recordings; `web/src/lib/analytics.ts`) | Anonymous route templates & product event names only when enabled | United States (`https://us.i.posthog.com`) |
| **Sentry** | Optional technical crash/error tracking (`SENTRY_DSN` / `VITE_SENTRY_DSN`; **off by default** until DSN set; disabled in local, support sessions, and `/assisted-w4`; server-side Data Scrubber ON, IP storage OFF, sensitive fields scrubbed; `docs/runbooks/SENTRY_ERROR_TRACKING.md`) | Scrubbed technical exception traces only when enabled | United States (`sentry.io`) |
| **OpenRouter** (and upstream model provider) | Optional AI-assisted tools for Cornerstone staff only (timecard OCR, pasted payroll emails, invoice drafts), only when enabled and explicitly invoked by staff. **Never invoked by the employee app.** | Only content staff explicitly submit to optional staff tools | United States or other countries (G-12 confirms prod state) |
| **GitHub** | Source control and CI workflows | Code, docs, and synthetic test fixtures. **Repo is currently PUBLIC** (`gh repo view`, Dec 11, 2026); former client reports removed, zero secrets committed. Target private before Jan 1, 2027 (G-18). | United States / GitHub cloud |

**Non-production environments:**
- **Staging:** Restricted rehearsal environment with outbound mail, storage, database, and integration containment (`docs/STAGING_ENVIRONMENT.md`; `api/lib/staging_*_policy.rb`). Production-clone inventory confirmed in G-13.
- **Staging v2:** Local Docker stack using synthetic fixtures only (`ops/staging-v2/README.md`).
- **Demo companies in production:** Harbor Finch Kitchen (ID 14), Harbor Finch Catering (ID 15), and Harbor Finch Market (`demo: true`) — 100% synthetic data (`900-01-XXXX` SSNs, `555-01xx` phones), allow-listed outbound email only (`DemoOutbound`), excluded from firm totals, billing, filings, AIRE, and Cornerstone Tax (`api/app/services/demo_company/roster.rb`).
- **Developer laptops:** Governed by the developer-machine production-data policy (`docs/security/G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md`, G-14).

---

## 4. Encryption and Log Scrubbing (16 CFR 314.4(c)(3))

### 4.1 In Transit

- **In place:** Production forces HTTPS (`config.assume_ssl` and `config.force_ssl`, default `true`, `api/config/environments/production.rb:31,34`). `production:readiness` fails if TLS is not effectively forced (`api/app/services/production_readiness.rb:246`). Both Rails responses and the employee Netlify surface emit strict security headers (`Strict-Transport-Security`, strict `Content-Security-Policy`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, `X-Robots-Tag: noindex, nofollow`, and `Cache-Control: no-store`; verified in `web/src/lib/employeeSurfaceDeploy.test.ts` and `docs/security/M4_SECURITY_VERIFICATION.md`).

### 4.2 At Rest — Application Field Encryption (Active Record Encryption)

**In place.** Twenty sensitive columns across thirteen concrete models are encrypted by Rails before writing to PostgreSQL (auto-discovered and live-decryption-verified by `EncryptedDataReadiness.targets` in `api/app/services/encrypted_data_readiness.rb:10-37`):

| Model and attribute(s) | Mode | Source |
|---|---|---|
| `Employee#ssn_encrypted` | Deterministic | `api/app/models/employee.rb:175` |
| `Employee#bank_routing_number_encrypted` | Non-deterministic | `api/app/models/employee.rb:176` |
| `Employee#bank_account_number_encrypted` | Non-deterministic | `api/app/models/employee.rb:177` |
| `Employee#contractor_ein` | Deterministic (`support_unencrypted_data: true` for legacy rows; plaintext count checked by `EncryptedDataReadiness`) | `api/app/models/employee.rb:183` |
| `EmployeeAccountLink#profile_email_challenge` | Non-deterministic | `api/app/models/employee_account_link.rb:12` |
| `EmployeeChangeRequest#sensitive_payload_encrypted` | Non-deterministic | `api/app/models/employee_change_request.rb:60` |
| `EmployeeTaxIdHistory#tin_encrypted` | Non-deterministic | `api/app/models/employee_tax_id_history.rb:9` |
| `EmployeeW4AssistedSession#manager_clerk_session_id` | Non-deterministic | `api/app/models/employee_w4_assisted_session.rb:6` |
| `HistoricalWorker#private_snapshot` | Non-deterministic | `api/app/models/historical_worker.rb:12` |
| `PortalNotificationDelivery#attempted_payload` | Non-deterministic | `api/app/models/portal_notification_delivery.rb:20` |
| `W2cCorrectionItem#before_ssn`, `after_ssn` | Non-deterministic | `api/app/models/w2c_correction_item.rb:25-26` |
| `TimeTrackingSource#shared_secret` | Non-deterministic | `api/app/models/time_tracking_source.rb:23` |
| `TimeTrackingDelegation#token` | Non-deterministic | `api/app/models/time_tracking_delegation.rb:8` |
| `UserSession#workos_access_token` | Non-deterministic | `api/app/models/user_session.rb:6` |
| `TaxClient#date_of_birth`, `spouse_dob`, `bank_routing_number`, `bank_account_number` *(Tax module, inert/off)* | Non-deterministic | `api/app/models/tax_client.rb:27` |
| `TaxDependent#date_of_birth` *(Tax module, inert/off)* | Non-deterministic | `api/app/models/tax_dependent.rb:8` |

**Token hashing (in place):** Employee invite tokens/codes, View-As grant tokens, finance API tokens, and Action Cable tickets store SHA-256 digests only. The legacy `user_invitations` table with plaintext tokens was **retired and removed** in commit `29e681cec` (closing former Gap G-19).

**Encryption keys & readiness:** Keys load from encrypted Rails credentials (`RAILS_MASTER_KEY`) or environment variables (`api/lib/active_record_encryption_configuration.rb`). `production:readiness` verifies key presence, zero credential/env conflict, and live decryption of stored rows across every concrete encrypted model (`api/app/services/production_readiness.rb:265-274`, `encrypted_data_readiness.rb`). Key backup and rotation procedure is documented in `docs/security/G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md` (G-3).

**Log & audit scrubbing (in place):** `api/config/initializers/filter_parameter_logging.rb` filters SSNs, TINs, bank numbers, DOBs, passwords, tokens, OTPs, invite codes, addresses, emails, wages/amounts, uploads, and staff notes from Rails logs. `Auditable::FILTERED_PARAM_KEYS` (`api/app/controllers/concerns/auditable.rb:26-30`) strips secrets, tokens, SSNs, bank numbers, and uploads from audit metadata. Showing a worker's full SSN or EIN saves an audit entry first (who, whose, when, IP address; never the number). If the entry can't be saved, the number isn't sent.

### 4.3 At Rest — Provider Storage

Neon PostgreSQL, Cloudflare R2, and AWS S3 (`SSE-S3` AES-256 + Object Lock governance mode) provide managed encryption at rest. Provider console encryption settings/attestations are archived in private evidence storage (G-1).

---

## 5. Risk Assessment (16 CFR 314.4(b))

Refreshed December 11, 2026 for Cornerstone Payroll and the Milestone 4 employee app. Reviewed annually and before each major milestone release.

| # | Risk | Scenario | Controls in place (Dec 11, 2026) | Residual / open action |
|---|---|---|---|---|
| R1 | Account takeover (staff, client, or employee) | Phished or reused password | **In place:** Invitation-only accounts bound by Clerk metadata + nonce (`api/app/services/payroll_invitation.rb`); `ClerkTokenVerifier` issuer/`azp` validation; **mandatory global MFA (`REQUIRE_MFA=true`, Clerk Require MFA ON since Dec 5, 2026)** requiring `two_factor_enabled == true` + `fva[1] >= 0` for every role (`api/app/services/mfa_policy.rb`); 10-min step-up for sensitive actions; in-app two-step reset requires out-of-band check + admin fresh second factor (`api/app/services/two_step_sign_in_reset.rb`). | Encourage TOTP/passkeys for staff & client admins (reduces SMS SIM-swap exposure); confirm all staff enrolled. |
| R2 | Cross-company data exposure | Missing company scope in query | **In place:** Role/company scoping in controllers + **PostgreSQL RLS enforced on 251/251 protected payroll tables** (+ 11 org & 22 tax-isolated tables; `api/lib/rls_tables.rb`) + `RLS_CONTEXT_GUARD_MODE=raise` + live-client fail-closed drift guard (`EmployeeAppSwitch::Enforcement`, PR #937 & #966). | Observe one complete normal enforced payroll cycle (G4). |
| R3 | Cross-employee data exposure | Forged ID, swapped `X-Employee-Link-Id`, or cross-subdomain request | **In place:** Employee routes resolve solely from verified Clerk user + link + subdomain `azp`; uniform non-enumerating 404 with `Cache-Control: no-store` (`api/app/controllers/api/v1/employee_portal/base_controller.rb`); route-generated isolation & enumeration suites pass in CI (`docs/security/M4_SECURITY_VERIFICATION.md`). | Run live production passive ZAP baseline scan (G9) and internal demo acceptance (G8a). |
| R4 | Unauthorized employee sign-up | Attacker knows DOB and SSN-4 | **In place:** Requires valid single-use invite token or staff-issued 10-char printed code (14-day expiry) + DOB + SSN-4; 5-attempt / 24-hour lockout per link; staff alert on lockouts; constant-time checks; generic errors; printed codes restricted to Cornerstone staff (`api/app/services/employee_links.rb:69-102`). | Accepted low residual on email-availability branch after valid token + DOB + SSN-4; evaluate DOB field encryption (G-15). |
| R5 | Staff misuse of support access | Viewing client/employee data without cause | **In place:** Role capabilities (`api/app/policies/staff_role_policy.rb`); view-only "Sign in as" restricted to `super_admin` + `view_as_allowed` with fresh second factor, written reason, 30-min cap, write-blocking, audit attribution to `real_user_id`, analytics/Sentry disabled during session, and client-visible **Support access** log (`api/app/models/view_as_grant.rb`). | Verify `audit_logs` DB append-only `REVOKE` (`rls_runtime_role.sql:8`) is applied in live production Neon (G-8). |
| R6 | Data loss or unrecoverable corruption | Provider outage, bad migration, or deletion | Managed Neon and R2; local synthetic recovery drills pass (`docs/LOCAL_RECOVERY_CERTIFICATION.md`); AWS S3 document backup (`cornerstone-payroll-backups-usw2`, `us-west-2`, SSE-S3, versioning + 30-day Object Lock) live. | Run and time isolated Neon + document restore drill (G-2; target Jan 5–9, 2027). |
| R7 | Encryption key loss or mismatch | Bad deploy or lost master key | `production:readiness` verifies key agreement and live decryption across all 13 encrypted models (`EncryptedDataReadiness`). | Finalize/adopt key backup & rotation procedure (`G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md`, G-3). |
| R8 | Sub-processor incident or § 7216 off-island boundary | Breach at vendor, or Chapter 1 tax data crossing into off-island (U.S.-mainland) servers | Field encryption for SSNs/bank numbers; minimal data per vendor; PostHog & Sentry scrubbed and off by default; Tax Practice module inert/off. | Archive vendor DPAs/terms (G-4); confirm OpenRouter prod state (G-12); specialist § 7216 + Guam mirror-code tax-counsel review (parallel HIGH priority). |
| R9 | Email sent to wrong person | Shared inbox or placeholder email on employee record | **In place:** Shared/placeholder email guards and cleanup tools (`api/app/services/employee_contact_hygiene/`, `employee_links/invite.rb`); email invites must match `employees.email`; demo emails allow-list gated (`DemoOutbound`). | Clean MoSa's remaining contact gaps before Wave 1 (G7). |
| R10 | Brute force or shared-Wi-Fi lockout | Credential stuffing or a restaurant shift signing in together | **In place:** Session-keyed employee & tenant `/auth/me` throttles, per-token activation limits (5/15 min), shared-Wi-Fi backstops (3000/min, 150/15 min), and tenant CORS headers on 429/400 (`api/config/initializers/rack_attack.rb`). | Verify shared-Wi-Fi smoke test during G8/pilot. |
| R11 | Vulnerable dependency ships | Advisory in Ruby gem or npm package | **In place:** CI gates Brakeman, `bundler-audit`, and `npm audit` (moderate+); daily scheduled advisory workflow opens GitHub issues at 06:00 ChST (`.github/workflows/dependency-advisories.yml`). | Enable automated dependency PRs and confirm GitHub secret scanning / push protection (G-6). |
| R12 | Malware in uploaded PDFs | Infected client upload | Byte/type/size checks; pilot clients trusted. GuardDuty/ClamAV malware-scanning adapters built for Tax module (`docs/runbooks/TAX_STORAGE_AND_MALWARE_SCANNING.md`). | Enable fail-closed malware scanning before M5 employee/client document uploads or wider book rollout (G-7). |
| R13 | Copied production data leaks | Staging clone or developer export | Staging containment policies (`api/lib/staging_*_policy.rb`). | Confirm staging clone inventory (G-13) and adopt developer-machine rule (G-14). |
| R14 | Client passwords stored in Payroll | Pasted into message or note | No credential columns in schema. | Adopt Cornerstone staff password/email policy (`G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md`, G-11). |
| R15 | Internal security details public | GitHub repository is still PUBLIC | Former `data/` reports removed; zero secrets committed. | Move GitHub repo from PUBLIC to PRIVATE before Jan 1, 2027 (G-18). |

---

## 6. Access Control, MFA, RLS, Audit Logging, and Quarterly Access Reviews

### 6.1 Role-Based Access Control (In Place)

- **Invitation-only identities:** Accounts bind via Clerk invitation metadata + nonce, never auto-linked by email (`api/app/services/payroll_invitation.rb`).
- **Staff roles (`api/app/policies/staff_role_policy.rb`):** `super_admin`, `org_admin`, `admin`, `manager`, and `accountant` (with optional per-company `client_management` delegation). Privileged role writes (`super_admin`, `org_admin`) are restricted to `super_admin`.
- **Client roles (`api/app/models/user.rb`, `api/app/controllers/concerns/client_portal_access.rb`):** `client` logins hold `client_access_level` of `manager` (client writes, email invites/resends, non-self address approvals) or `viewer` (read-only; writes return HTTP 403 `client_view_only`). Printed sign-up codes are Cornerstone staff-only (`api/app/services/employee_links.rb:69-78`).
- **Employee-only logins (`portal_employee`):** Zero staff/client company access (`api/app/models/user.rb:259-260`).
- **View-only "Sign in as" (`api/app/models/view_as_grant.rb`):** Restricted to `super_admin` + `view_as_allowed`, fresh second factor, written reason, 30-min cap, strictly read-only, PostHog/Sentry disabled, logged to `audit_logs` and client **Support access**.

### 6.2 Mandatory Two-Step Sign-In — MFA (In Place — Live Dec 5, 2026)

- **Production status:** Enforced globally since **December 5, 2026, 6:00 PM ChST** (`REQUIRE_MFA=true`, `CLERK_MFA_ATTESTED_INSTANCE_ID`, and `CLERK_MFA_EVIDENCE_REF` set on Payroll web, worker, and employee API; Clerk "Require multi-factor authentication" ON). Evidence stored privately (`mfa-rollout-2026-12-05/README.md`; runbook: `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`).
- **Enforcement rules (`api/app/services/mfa_policy.rb`):** Covers **every user and role** (staff, client, employee). Requires `two_factor_enabled == true` and `fva[1] >= 0`; rejects email-code-only new-device sessions and passkey-only sessions without SMS/TOTP enrolled. Route-enumeration spec enforces coverage on every Clerk-authenticated route (`api/spec/routing/clerk_mfa_coverage_spec.rb`). Sensitive actions require a fresh second factor strictly under 10 minutes.
- **Recovery & in-app admin reset (live Dec 6, 2026, PR #905):** Users retain single-use backup codes. When a user loses both phone and backup codes, a `super_admin` or `org_admin` resets two-step sign-in via **Users → Reset two-step sign-in** (`api/app/services/two_step_sign_in_reset.rb`) only after a recorded out-of-band identity check (in person or callback to a number on file — never email/text alone) and the admin's own fresh second factor, signing the user out everywhere by default and logging paired security audit events.

### 6.3 Database-Level Company Separation — PostgreSQL RLS (In Place — Live Dec 1, 2026)

- **Production status:** Enforced since **December 1, 2026**. As of December 11, 2026 (`78df1e56d`), **`api/lib/rls_tables.rb`** covers **251 protected payroll tables** (241 directly scoped `RLS_PROTECTED_TABLES` + 10 `RLS_PARENT_PROTECTED_TABLES`), plus **11** `RLS_ORG_PROTECTED_TABLES` and **22** isolated `RLS_TAX_PROTECTED_TABLES`, alongside 39 exempt, 24 global, 5 infrastructure, and 1 shared-read table.
- **Runtime guard & fail-closed drift gate (G-20, live Dec 6, 2026; follow-ups merged in PR #966 / `a5e1e4f28`):** Production runs as the non-bypass `payroll_app` role (`api/db/rls_runtime_role.sql`) with `RLS_CONTEXT_GUARD_MODE=raise`. `EmployeeAppSwitch::Enforcement.app_open?` (`api/app/services/employee_app_switch/enforcement.rb`) refuses live-company employee-app, View-As, invitation, and pay-stub posting paths (`403 employee_app_unavailable`) whenever runtime RLS enforcement or global `REQUIRE_MFA` drifts off or the database check fails/times out.

### 6.4 Audit Logging

- **In place:** Admin and client controllers log mutations and sensitive reads (`download|export|pdf|print|preview`) via `Auditable` (`api/app/controllers/concerns/auditable.rb`). Every employee-portal view and download is logged via `Api::V1::EmployeePortal::BaseController` (`audit_worthy_request?` = `true`).
- **Append-only enforcement:** `AuditLog#readonly?` prevents app-level edits/deletes (`api/app/models/audit_log.rb:19-21`), and `api/db/rls_runtime_role.sql:8` revokes `UPDATE, DELETE, TRUNCATE` on `public.audit_logs` from `payroll_app` (confirm applied to live production Neon database in G-8).

### 6.5 Quarterly Access Review (Planned — First Review January 2027)

1. **Cadence:** First week of January, April, July, and October, plus immediately upon any staff departure.
2. **Owner & approver:** Shimizu Technology's Qualified Individual executes the review using `docs/security/G9_PROVIDER_ACCESS_REVIEW_DRAFT.md`; Cornerstone's CPA / Qualified Individual signs off.
3. **Scope:** Active Payroll staff roles/`view_as_allowed` flags; active client `manager`/`viewer` accounts confirmed with each client; Clerk vs. Payroll user reconciliation and MFA enrollment; and console/secret access across Render, Neon, AWS, Cloudflare, Netlify, Clerk, Resend, Google, PostHog, Sentry, OpenRouter, and GitHub.
4. **Record:** Archive date, reviewer, findings, removals, and QI sign-off in private WISP evidence storage (zero credentials).

---

## 7. Secure Development, CI, and Abuse Protection (16 CFR 314.4(c)(2), (7), (8))

- **Branch protection & merge queue (in place):** `main` enforces a GitHub merge queue and required checks (`backend`, `frontend`, `browser`); direct pushes and branch deletion are blocked. Gap G-10 records acceptance of the solo-developer + automated/cross-family review compensating policy.
- **CI security gates (in place, `.github/workflows/quality.yml`, `security-zap-baseline.yml`, `dependency-advisories.yml`):**
  - Backend: full RSpec suite (including real-JWT employee isolation, enumeration, View-As, MFA coverage, and RLS specs), `db:integrity`, RuboCop, **Brakeman**, and **bundler-audit**.
  - Frontend: **npm audit gate** (`web/scripts/audit-gate.mjs`, fails on moderate+), TypeScript, ESLint (zero warnings), Vitest, production build.
  - Browser: Playwright suites on synthetic fixtures.
  - Security scanning: OWASP ZAP baseline workflow on security/employee paths and weekly; daily 06:00 ChST dependency advisory scan opening GitHub issues.
- **Abuse protection — `Rack::Attack` (in place, `api/config/initializers/rack_attack.rb`):** Backed by shared Redis (`RACK_ATTACK_REDIS_URL`, required on `employee_web` by `production_readiness.rb`); session-keyed throttles (`120/min` employee session, `20/min` tenant auth), shared-Wi-Fi backstops (`3000/min` employee IP, `150/15 min` activation IP), per-token activation limits (`5/15 min`), PDF limits (`15/min`), and tenant CORS headers on 429/400.
- **Secrets management (in place):** Production secrets live solely in Render/Netlify environment variables or encrypted Rails credentials, never in Git.

---

## 8. Retention and Disposal (16 CFR 314.4(c)(6); 17 GAR § 4104(b))

- **Statutory retention floors:**
  - **Payroll records, pay statements & audit logs:** At least **6 years** (`17 GAR, Div. 1, Ch. 4, § 4104(b)` requires 6 years for employer wage/hour/deduction records under `22 GCA § 3110`; `22 GCA § 3212(a)` sets a 3-year floor for pay-stub copies; FLSA `29 CFR 516.5–516.6` sets 3/2 years).
  - **Employment tax filings, W-2GUs, W-4s & W-9s:** At least **4 years** after the tax is due or paid, whichever is later (IRS Pub 15 & W-2/W-3 instructions; 6 years when bundled with payroll registers).
  - **Form I-9 records (when enabled):** Later of **3 years after hire or 1 year after termination** (`8 CFR 274a.2(b)(2)(i)`).
- **Employee-app access windows (in place):** Posted Form W-2GUs stay online through at least **October 15** of the following year (`26 CFR 31.6051-1(j)(6)`); terminated employees retain read-only access until `former_access_until` (default **2 years**, `CompanyFeatures#former_access_years`, `api/app/services/company_features.rb:190-192`). Ending app access does not delete required employer archival records.
- **Safeguards Rule disposal (`16 CFR 314.4(c)(6)(i)`):** Customer information must be securely disposed of within **2 years after last use**, *except* where required by law/regulation, needed for legitimate business operations, or under legal hold. Full schedule by record class and legal-hold rules live in `docs/security/G5_RETENTION_AND_DISPOSAL_SCHEDULE_DRAFT.md` (automated end-of-retention purge tooling tracked in G-5). Automated cleanup already runs for abandoned R2 uploads (`PortalUploadCleanupJob`), expired W-4 drafts (`DeleteExpiredW4DraftsJob`), unmatched email webhook events >90 days (`EmailProviderEvent`), and expired employee links (`ExpireEmployeeLinksJob`).

---

## 9. Vulnerability Scanning, Penetration Testing, and Disaster Recovery (16 CFR 314.4(d))

- **Static & dependency scanning (in place):** Every PR and daily via CI (§7).
- **Automated web/API scanning (in place locally; prod scheduled for G9):** Local CI OWASP ZAP baseline passed (`docs/security/M4_SECURITY_VERIFICATION.md`). Live passive ZAP baseline scan of `mosas.shimizu-technology.com` and the production employee API is required before inviting any real client user (Gate G9) and every 6 months thereafter.
- **External penetration test (scheduled — G-7):** Scheduled annually (starting before onboarding clients outside Cornerstone's current book, per `16 CFR 314.4(d)(2)`).
- **Backups and disaster recovery (G-2):** Local synthetic database-restore and Solid Queue restart drills pass (`docs/LOCAL_RECOVERY_CERTIFICATION.md`); live R2 read/write/delete verified; AWS S3 document backup (`cornerstone-payroll-backups-usw2`, `us-west-2`, SSE-S3, versioning, 30-day Object Lock governance retention, synced nightly by `StorageBackupJob`) is configured (`docs/runbooks/BACKUPS_AND_ALERTS.md`). Isolated Neon production restore + document recovery drill is scheduled **January 5–9, 2027**, followed by a backup-operator tabletop without Shimizu Technology's primary operator **February 2–6, 2027** (`docs/runbooks/RECOVERY_DRILL.md`).

---

## 10. Incident Response and Breach Notification Plan (16 CFR 314.4(h), (j); 9 GCA Ch. 48)

### 10.1 Roles & Decision Authority

- **Platform Incident Lead:** Shimizu Technology's Qualified Individual + named backup in §13.
- **Cornerstone Incident Coordinator:** Cornerstone's CPA / Qualified Individual (§13) — coordinates client communication, resident-notice decisions with affected employers, and any FTC reporting with outside counsel.
- **Outside Counsel:** Engaged in parallel per [SPECIALIST_REVIEW_LIST.md](../legal/SPECIALIST_REVIEW_LIST.md).

### 10.2 Response Steps

1. **Detect & Log (`T0`):** Record exact UTC and ChST discovery timestamps (alerts, Sentry/CloudWatch, vendor notices, audit anomalies, or user reports). Under `16 CFR 314.4(j)(2)`, discovery begins when any non-perpetrator employee, officer, or agent learns of the event.
2. **Contain (lowest blast radius immediately):**
   - *Single account:* **Users → Sign them out everywhere** / **Reset two-step sign-in**, deactivate user, or **Revoke access** on the employee link (immediately ends sessions).
   - *Single company employee app:* Toggle `employee_portal_enabled` off on **Employee app switch** (~1-minute effect; no step-up required).
   - *Demo companies:* **Stop demo employee access** kill switch.
   - *Platform / secrets:* Rotate exposed keys/credentials (`G3`), disable subdomain, or follow documented rollback runbooks (`RLS_ENFORCEMENT_RUNBOOK.md`, `MFA_ROLLOUT_RUNBOOK.md`).
3. **Assess:** Identify affected companies, consumer/employee counts, data classes, whether data was field-encrypted (and whether keys were exposed), and whether unauthorized acquisition occurred. Export counts and IDs only—never raw PII dumps.
4. **Notify Cornerstone & Affected Employers (`9 GCA § 48.30(c)`):** As data maintainer, Shimizu notifies Cornerstone (and affected employers per contract) **as soon as practicable and no later than 24 hours after confirming an incident** (within 72 hours of discovery in all cases).
5. **External Statutory Notices (decided by data owner / Cornerstone QI with counsel):**
   - **Guam residents (`9 GCA § 48.30(a)–(b), (d)`) — primary payroll breach obligation:** Affected employer (owner) — or Cornerstone if authorized — notifies affected Guam residents **without unreasonable delay** (subject to law-enforcement delay) for unauthorized access and acquisition of unencrypted, unredacted SSN (>5 digits visible), Guam ID/driver's license, or financial account + access credentials (or encrypted data with compromised key) reasonably believed to cause identity theft or fraud. Guam law requires no territorial regulator filing; civil penalties run up to $150,000 per breach (`§ 48.50`).
   - **FTC Safeguards Rule (`16 CFR 314.4(j)`):** Applies if a notification event involves unencrypted customer information of **500 or more covered consumers** (note: B2B payroll employees are likely not Cornerstone's "consumers" under `16 CFR 314.2(b)(1)` unless also individual tax clients). Where applicable, Cornerstone's QI files the FTC electronic notice (`https://www.ftc.gov`) **as soon as possible and no later than 30 days after discovery** (including all required fields under `§ 314.4(j)(1)(i)–(vi)`).
6. **Recover:** Fix root cause, restore from verified backups if needed, and verify via test suite and `bundle exec rails production:readiness`.
7. **Post-Incident Review:** Within 14 days, publish an incident report (timeline, root cause, notices sent, corrective actions; pattern: `docs/PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md`), update §5 Risk Assessment, and revise this plan (`§ 314.4(h)(7)`).

### 10.3 Record Retention

Retain incident logs, non-PII scope counts, notices, and post-mortems for at least **6 years** (matching payroll record retention).

---

## 11. Security Training and Service-Provider Oversight (16 CFR 314.4(e), (f))

- **Cornerstone staff training:** Annual training covering IRS Pubs 4557, 5708, 5709, and 5417, phishing, and the client password/email policy (`G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md`). Cornerstone's CPA / Qualified Individual records Cornerstone's March 2026 training completion and annual repeat month in §13.
- **Shimizu Technology training:** Annual developer security training and written policy adherence tracked in G-11.
- **Service-provider oversight (`16 CFR 314.4(f)`):** Cornerstone oversees Shimizu through the executed Pilot Agreement / CSA & DPA (`§ 314.4(f)(2)`), this addendum, quarterly access reviews (§6.5), and the annual written security report (§2).

---

## 12. Open Operational Gaps and Owners (Status as of December 11, 2026)

*Closed prior to December 11, 2026:* Mandatory global MFA (`REQUIRE_MFA=true`, Dec 5); in-app admin two-step reset (PR #905, Dec 6); PostgreSQL RLS enforced on all protected payroll tables (251/251, Dec 1); live-client fail-closed RLS/MFA drift guard + outage/timeout hardening (**G-20**, PR #937 & PR #966 `a5e1e4f28`); retirement of legacy `user_invitations` plaintext token table (**G-19**, `29e681cec`); `audit_logs` DB append-only `REVOKE` SQL (`rls_runtime_role.sql:8`, live application verified in G-8); employee isolation/enumeration suites & local ZAP scan; removal of former client `data/` files from Git.

| # | Open Operational Gap | Owner Role | Target |
|---|---|---|---|
| **G-1** | Archive provider at-rest encryption documentation/settings for Neon, Cloudflare R2, and AWS S3 lifecycle rules in private WISP evidence storage. | Shimizu Technology QI | Before G2 sign-off |
| **G-2** | Record Neon PITR retention settings and execute & time the isolated Neon production restore + S3 document recovery drill (`docs/runbooks/RECOVERY_DRILL.md`). | Shimizu Technology QI | Jan 5–9, 2027 (before Wave 1 employees) |
| **G-3** | Adopt finalized key and credential backup/rotation procedure (`docs/security/G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md`). | Shimizu Technology QI & Cornerstone QI | Before G2 sign-off |
| **G-4** | Archive sub-processor security terms / DPAs (Render, Neon, AWS, Cloudflare, Netlify, Clerk, Resend, Google, PostHog, Sentry, OpenRouter). | Shimizu Technology QI | Before G2 sign-off |
| **G-5** | Adopt retention & disposal schedule (`docs/security/G5_RETENTION_AND_DISPOSAL_SCHEDULE_DRAFT.md`, updated for `17 GAR § 4104(b)`) and build automated end-of-retention disposal & `legal_hold` tooling. | Shimizu Technology QI | Schedule before G2; automated purge before external book |
| **G-6** | Enable automated dependency update PRs (e.g., Dependabot) and confirm GitHub secret scanning + push protection are enabled. | Shimizu Technology QI | Before Wave 1 employees |
| **G-7** | External annual penetration test; enable fail-closed upload malware scanning (GuardDuty/ClamAV) before M5 uploads or clients outside Cornerstone's current book. | Shimizu Technology QI | Before M5 uploads / external book |
| **G-8** | Confirm `REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM payroll_app` (`api/db/rls_runtime_role.sql:8`) has been applied on live production Neon Postgres and archive proof. | Shimizu Technology QI | Before Wave 1 employees |
| **G-9** | Adopt quarterly provider access review procedure (`docs/security/G9_PROVIDER_ACCESS_REVIEW_DRAFT.md`) and execute the first quarterly review (§6.5). | Shimizu Technology QI; sign-off by Cornerstone QI | January 2027 |
| **G-10** | Confirm acceptance of solo-developer + automated (CodeRabbit/Greptile) + cross-family AI review compensating policy for `main` PR merges (or enable required human approval). | Shimizu Technology QI & Cornerstone QI | Recorded in §13 at G2 sign-off |
| **G-11** | Adopt client password/email policy and annual security training log (`docs/security/G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md`). | Cornerstone QI & Shimizu Technology QI | Before Wave 1 employees |
| **G-12** | Record production `OPENROUTER_API_KEY` status and confirm employee-app data never reaches OpenRouter. | Shimizu Technology QI | Before G2 sign-off |
| **G-13** | Confirm whether any production-data staging clone exists, access list, and destruction date. | Shimizu Technology QI | Before G2 sign-off |
| **G-14** | Adopt developer-machine production-data rule (`docs/security/G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md`). | Shimizu Technology QI | Before G2 sign-off |
| **G-15** | Decide whether to field-encrypt `employees.date_of_birth` (half of employee sign-up identity check). | Shimizu Technology QI | Before Wave 1 employees |
| **G-16** | Run incident & recovery tabletop exercise (backup operator executing recovery independently). | Shimizu Technology QI & Cornerstone QI | Feb 2–6, 2027 (before Wave 1 employees) |
| **G-17** | Confirm Cornerstone's Qualified Individual, backup, and office WISP status in §13 below. | Cornerstone QI | At G2 sign-off |
| **G-18** | Move GitHub repository `Shimizu-Technology/cornerstone-payroll` from PUBLIC to PRIVATE. | Shimizu Technology QI | Before Jan 1, 2027 |

---

## 13. Adoption and Sign-Off (Gate G2)

*Print or export this document for signature. Store the signed copy in private WISP evidence storage — never commit personal names, contact details, credentials, or signed files to Git.*

1. **Cornerstone Firm-Wide WISP Status (Cornerstone's CPA / Qualified Individual — check one):**
   - [ ] **Option A:** Cornerstone already maintains a firm-wide WISP (dated `______________`). This Platform Security Addendum (`2026-12-13`) is adopted as its Cornerstone Payroll platform schedule and service-provider oversight record (`16 CFR 314.4(f)`).
   - [ ] **Option B:** Cornerstone is adopting its companion office/firm WISP (dated `______________`, covering office laptops, network, email, paper files, EFTPS/GuamTax logins, and Cornerstone Tax) simultaneously with this Platform Security Addendum before Gate G2 closes.
2. **Cornerstone Qualified Individual (`16 CFR 314.4(a)`):**
   - Primary Name & Title: `____________________________________`
   - Named Backup: `____________________________________`
3. **Cornerstone Staff Security Training (IRS Pubs 4557 / 5708 / 5709 / 5417):**
   - Last Completed Date: `______________` · Annual Repeat Month: `______________`
4. **Shimizu Technology Qualified Individual:**
   - Primary Name & Title: `____________________________________`
   - Named Backup: `____________________________________`
5. **Solo-Developer Change-Management Policy (Gap G-10 — check one):**
   - [ ] Approved: `main` merge queue + required CI (`backend`, `frontend`, `browser`) + automated security/code review + cross-family AI review accepted as compensating change-management controls.
   - [ ] Require additional human PR approval before merge.
6. **IRC § 7216 & Guam Mirror-Code Tax Hosting Boundary Acknowledged:**
   - [ ] Confirmed: Cornerstone Payroll is restricted to employer payroll processing and W-2GU furnishing; live Chapter 1 Tax Practice workflows remain off until tax-counsel § 7216 / `48 U.S.C. § 1421i` hosting and consent requirements are settled.
7. **Adoption Signatures:**
   - **Cornerstone Accounting and Business Management (Qualified Individual):** `____________________________________` · Date: `______________`
   - **Shimizu Technology (Qualified Individual):** `____________________________________` · Date: `______________`
