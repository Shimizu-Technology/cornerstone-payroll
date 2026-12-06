# Shimizu Technology Platform Security Addendum to Cornerstone's WISP

**Status:** **DRAFT — not yet adopted.** Becomes part of Cornerstone's Written Information Security Program (WISP) once Dafne (Cornerstone) and Leon (Shimizu Technology) sign §13.
**Date:** December 6, 2026 (refreshes the November 24, 2026 draft from PR #547).
**Covers:** Cornerstone Payroll (`payroll.shimizu-technology.com`, its API web service, background worker, dedicated employee API, employee website, database, and R2 file storage) and the Milestone 4 employee app.
**Code baseline:** every technical statement was checked against `Shimizu-Technology/cornerstone-payroll` `origin/main` at `3f963cc08` on December 6, 2026, and cites its file path. Production rollout facts for MFA (December 5, 2026) and RLS (December 1, 2026) are verified against the rollout records cited below.
**Required by:** Milestone 4 gate G2 ([Milestone 4 build plan](../MILESTONE_4_EMPLOYEE_APP_BUILD_PLAN_2026-11-24.md) §3; [Milestone 3 build plan](../MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md) §5.2), following IRS Pubs 5708 and 4557 and the FTC Safeguards Rule (16 CFR 314.4), as summarized in [Guam legal compliance research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) Q8.

This document is an operational security addendum, not legal advice.

> **What is still a draft for counsel vs. what Dafne signs**
>
> - **Draft for counsel review (gate G1):** whether the Safeguards Rule applies directly to Shimizu Technology or Cornerstone's payroll line (packet A3); whether 16 CFR 314.6 small-entity relief applies; breach-notice ownership and timing under 9 GCA § 48.30 and 16 CFR 314.4(j) (packet A5); Guam record-retention authority (packet A2); SMS/PostHog disclosures (packet B1, tracker #11); and Cornerstone Tax's hosting region and return-data boundary.
> - **For Dafne to confirm and sign (gate G2, §13):** Cornerstone's Qualified Individual designation and backup (Leon asked Dafne on December 6, 2026; pending answer); whether Cornerstone already has a firm-wide WISP (§1 handles either answer); Cornerstone's March 2026 staff security training status (§11); incident contact and tabletop commitment (§10); and acceptance of the PR review / solo-developer policy (G-10).

**Status labels used below:**

- **In place:** verified in `origin/main` (`3f963cc08`) or in production per the cited rollout record.
- **Built, off:** in `origin/main` but switched off per company or environment variable in production.
- **Planned:** in an approved plan, not yet executed or built.
- **Gap:** missing, unverified, or awaiting a decision. Every open gap has an owner and target in §12.

---

## 1. Purpose, scope, and how this fits Cornerstone's WISP

Cornerstone needs a firm-wide WISP naming Cornerstone Payroll as a covered system (research Q8). On December 6, 2026, Leon asked Dafne whether Cornerstone already has a written WISP (following its March 2026 staff training on IRS Pubs 4557, 5708, 5709, and 5417) and whether she will serve as Cornerstone's Qualified Individual. Her reply is pending. This addendum works under **either answer**:

- **If Cornerstone already has a WISP:** Dafne attaches this addendum as the platform security schedule for Cornerstone Payroll and records the platform in Cornerstone's system inventory and service-provider oversight file (16 CFR 314.4(f)).
- **If Cornerstone does not yet have a WISP:** this addendum cannot stand alone for gate G2. Cornerstone must also adopt a companion office WISP covering its own laptops, office network, email, paper files, client EFTPS/GuamTax credentials, and Cornerstone Tax before G2 closes.

**Scope boundary:** This addendum covers the Cornerstone Payroll platform built and operated by Shimizu Technology. It does **not** cover Cornerstone's office devices/paper records, client EFTPS or GuamTax accounts, AIRE Services' separate time app, or Cornerstone Tax's separate hosting environment (counsel and Dafne to confirm Cornerstone Tax's hosting region and tax-return data boundary separately).

---

## 2. Qualified Individuals and reporting (16 CFR 314.4(a), (i))

| Organization | Qualified Individual | Backup | Responsibility |
|---|---|---|---|
| **Shimizu Technology** | **Leon Shimizu** (proposed) | Named backup to be recorded in §13 / recovery binder | Platform security program: this addendum, access reviews, change management, vulnerability scanning, backup/restore drills, platform incident response, and annual written report to Cornerstone. |
| **Cornerstone** | **Dafne [surname]** (proposed Dec 6, 2026; awaiting confirmation) | Named backup to be recorded in §13 | Cornerstone's firm-wide WISP, oversight of Shimizu Technology as service provider (§ 314.4(f)), Cornerstone staff security training, and client/employee breach-notice decisions with counsel. |

**Annual report (§ 314.4(i)):** Proposed — Leon delivers a written security status and risk-assessment report to Cornerstone's Qualified Individual annually (and after any material incident). Small-entity relief (§ 314.6, fewer than 5,000 consumers) was marked `[Primary, not re-read]` in our research brief; this addendum covers the full § 314.4 structure regardless.

---

## 3. Data and system inventory

### 3.1 Data held by the platform

| Data | Storage | Protection & notes |
|---|---|---|
| Employee identity: legal name, address, phone, email, date of birth | Neon Postgres (`employees`) | Protected by TLS, Postgres RLS (enforced), and role access. DOB and address are **not** application field-encrypted (`api/db/schema.rb`; see G-15). |
| SSN | Neon Postgres, field-encrypted (§4.2) | Displayed as last 4 digits on stubs (`api/app/services/pay_stub_generator.rb:182`) and employee W-2GU copies (`api/app/services/w2_gu_official_copies.rb`). Full SSNs are produced only for official filings (SSA EFW2, DRT Copy 1) restricted to `manage_client_administration` (`api/app/policies/staff_role_policy.rb:315-322`). |
| Bank routing & account numbers | Neon Postgres, field-encrypted (§4.2) | Never displayed on the employee app; MoSa's has zero bank numbers stored (M4 plan §2). |
| Contractor EINs & tax ID history | Neon Postgres, field-encrypted (§4.2) | `employees.contractor_ein` and `employee_tax_id_history.tin_encrypted`. |
| Employer EINs | Neon Postgres (`companies.ein`) | Business identifier; not field-encrypted. |
| Pay, tax, deduction, W-4, YTD & filing records | Neon Postgres | Tenant-isolated by RLS (`api/lib/rls_tables.rb`). |
| Generated PDFs (checks, stubs, W-2GUs, reports, filings) & uploaded files | Cloudflare R2 (private bucket) | Served via authenticated API endpoints or short-lived signed URLs (default 1 hour, `api/app/services/r2_storage_service.rb:183-193`). |
| Sensitive change-request payloads, assisted W-4 sessions, email-change challenges, notification delivery payloads, historical worker snapshots, integration secrets | Neon Postgres, field-encrypted (§4.2) | All 13 encrypted attributes listed in §4.2. |
| Login credentials, MFA factors, sessions | Clerk; Postgres `users` (role, company access, access level) | Payroll never stores passwords or MFA secrets. |
| Audit log | Neon Postgres (`audit_logs`) | Application read-only (`api/app/models/audit_log.rb:19-21`); DB append-only gap tracked in G-8. |

**Client bank, EFTPS, and GuamTax credentials:** No database column stores them (`api/db/schema.rb`). Because the platform has no technical filter blocking a user from typing a password into a free-text portal message or note, Cornerstone policy must prohibit sending or storing client agency/bank passwords in Payroll or email (G-11).

### 3.2 Systems, hosting locations, and sub-processors

Checked against `web/src/pages/legal/PrivacyPolicy.tsx:4-25,175-182`, `api/config/storage.yml`, `api/lib/staging_outbound_policy.rb:20`, `ops/render/employee-web.render.yaml`, and `docs/rollout/M4_EMPLOYEE_PLATFORM_RUNBOOK.md:45`:

| Provider | Role | Data handled | Hosting / processing region |
|---|---|---|---|
| **Render** | Hosts Payroll API web service, Solid Queue worker, and dedicated employee API (`cornerstone-payroll-employee-api`, `APP_PROCESS_ROLE=employee_web`) | All payroll data in memory during requests/jobs; runtime env secrets | **Singapore** |
| **Neon** | Hosts PostgreSQL database (primary, cache, queue, cable) | All structured data in §3.1 | **Singapore** |
| **Cloudflare** | DNS, network edge, and R2 private object storage (`api/config/storage.yml`) | Uploaded files and generated PDFs/artifacts | United States or other countries |
| **AWS** | Private S3 document backup bucket (`cornerstone-payroll-backups`, SSE-S3, versioning, 30-day Object Lock governance retention) and uptime health checks (Route 53 + CloudWatch, emailing via SNS) | **Backup copies only** of R2 uploaded files and generated PDFs/artifacts (no primary reads/writes from app users); non-PII health probe checks | **Singapore (`ap-southeast-1`)** |
| **Netlify** | Hosts static frontend bundles (staff/client site and separate employee site) | Static assets only; no customer database | United States or other countries |
| **Clerk** (Pro) | Authentication, invitations, mandatory two-step verification (SMS codes to Guam, backup codes, passkeys, TOTP), sessions | Names, emails, mobile numbers for SMS MFA, credentials/passkeys, session history | United States or other countries |
| **Resend** | Transactional email (invitations, pay-stub/W-2GU notices, portal alerts) | Recipient addresses and non-sensitive notice text (no amounts/SSNs) | United States or other countries |
| **Google** | Optional "Sign in with Google" and Google Fonts | OAuth identity for users who choose Google sign-in | United States or other countries |
| **PostHog** | Optional privacy-scrubbed anonymous device-level analytics (`VITE_PUBLIC_POSTHOG_ENABLED`, mounted on staff and employee builds via `web/src/employee-main.tsx:20`, off in staging and View-As sessions; `#token=` stripped before init; IP discarded; honors DNT/GPC; no names, emails, IDs, amounts, text, or recordings; `web/src/lib/analytics.ts`) | Anonymous route templates & product event names only when enabled (currently pending counsel review, `docs/legal/COUNSEL_REVIEW_TRACKER.md` #11) | United States (`https://us.i.posthog.com`, `web/src/lib/analytics.ts:7`) |
| **OpenRouter** (and upstream model provider) | Optional AI-assisted tools for Cornerstone staff (timecard OCR, pasted payroll emails, invoice drafts) when enabled | Only content staff explicitly submit to those optional tools | United States or other countries (G-12 tracks prod status) |
| **GitHub** | Source control and CI workflows | Code, docs, and synthetic test fixtures. **Repo is currently PUBLIC** (`gh repo view`, Dec 6, 2026); the former `data/` MoSa's reports were removed, but internal plans and this gap list are visible until moved private (target: before Jan 1, 2027; G-18). | United States / GitHub cloud |

**Non-production environments:**
- **Staging:** designed for restricted rehearsal with outbound mail, storage, database, and integration containment (`docs/STAGING_ENVIRONMENT.md`; `api/lib/staging_outbound_policy.rb`, `staging_database_policy.rb`, `staging_storage_policy.rb`). Confirm whether any production-data clone exists and its destruction schedule (G-13).
- **Staging v2:** local Docker stack using synthetic fixtures only (`ops/staging-v2/README.md`).
- **Demo companies in production:** Harbor Finch Kitchen (ID 14) and Harbor Finch Catering (ID 15), plus Harbor Finch Market for lifecycle showcase — `demo: true`, 100% synthetic data (`900-01-XXXX` SSNs, `555-01xx` phones), allow-listed outbound email only (`DemoOutbound`), excluded from firm totals, billing, filings, AIRE, and Cornerstone Tax (`docs/DEMO_COMPANY_PLAN_2026-11-25.md`, `api/app/services/demo_company/roster.rb`).
- **Developer laptops:** read-only checks return counts only; written rule for local exports is tracked in G-14.

---

## 4. Encryption and log scrubbing

### 4.1 In transit

- **In place:** Production forces HTTPS (`config.assume_ssl` and `config.force_ssl`, default `true`, `api/config/environments/production.rb:31,34`). `production:readiness` fails if TLS is not effectively forced (`api/app/services/production_readiness.rb:246`). Static files served by Rails emit `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `X-Permitted-Cross-Domain-Policies: none`, and `Referrer-Policy: no-referrer` (`api/config/application.rb`, verified in `docs/security/M4_SECURITY_VERIFICATION.md` §1 #2).

### 4.2 At rest, application field encryption (Active Record Encryption)

**In place.** Thirteen sensitive columns across ten models are encrypted by Rails before writing to PostgreSQL:

| Model and attribute | Mode | Source |
|---|---|---|
| `Employee#ssn_encrypted` | Deterministic | `api/app/models/employee.rb:173` |
| `Employee#bank_routing_number_encrypted` | Non-deterministic | `api/app/models/employee.rb:174` |
| `Employee#bank_account_number_encrypted` | Non-deterministic | `api/app/models/employee.rb:175` |
| `Employee#contractor_ein` | Deterministic (`support_unencrypted_data: true` for legacy rows) | `api/app/models/employee.rb:181` |
| `EmployeeChangeRequest#sensitive_payload_encrypted` | Non-deterministic | `api/app/models/employee_change_request.rb:60` |
| `EmployeeTaxIdHistory#tin_encrypted` | Non-deterministic | `api/app/models/employee_tax_id_history.rb:9` |
| `EmployeeW4AssistedSession#manager_clerk_session_id` | Non-deterministic | `api/app/models/employee_w4_assisted_session.rb:6` |
| `EmployeeAccountLink#profile_email_challenge` | Non-deterministic | `api/app/models/employee_account_link.rb:12` |
| `PortalNotificationDelivery#attempted_payload` | Non-deterministic | `api/app/models/portal_notification_delivery.rb:20` |
| `HistoricalWorker#private_snapshot` | Non-deterministic | `api/app/models/historical_worker.rb:12` |
| `TimeTrackingSource#shared_secret` | Non-deterministic | `api/app/models/time_tracking_source.rb:23` |
| `TimeTrackingDelegation#token` | Non-deterministic | `api/app/models/time_tracking_delegation.rb:8` |
| `UserSession#workos_access_token` | Non-deterministic | `api/app/models/user_session.rb:6` |

**Digests vs. legacy tokens:** Employee invite tokens/codes, View-As grant tokens, finance API tokens, and Cable tickets store SHA-256 digests only (`api/db/schema.rb`, `api/app/models/view_as_grant.rb:41`). The older `user_invitations` table still stores a plaintext `token` column (`api/app/models/user_invitation.rb:10`; Gap G-19).

**Encryption keys:** Loaded from encrypted Rails credentials or environment variables (`api/lib/active_record_encryption_configuration.rb`). Following the August 24, 2026 key-mismatch incident (`docs/PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md`), `production:readiness` verifies that encryption is configured, credentials and env sources do not conflict, and stored encrypted data decrypts cleanly (`api/app/services/production_readiness.rb:265-272`). Written key-backup and rotation procedure remains Gap G-3.

**Log & audit scrubbing (in place):** `api/config/initializers/filter_parameter_logging.rb` filters SSNs, TINs, bank numbers, DOBs, passwords, tokens, OTPs, invite codes, addresses, emails, wages/amounts, uploads, and staff notes from Rails logs. `Auditable::FILTERED_PARAM_KEYS` (`api/app/controllers/concerns/auditable.rb:26-30`) strips secrets, tokens, SSNs, bank numbers, and uploads from recorded audit metadata.

### 4.3 At rest, provider storage

Neon (Postgres) and Cloudflare R2 (files) are managed encrypted-at-rest services (`web/src/pages/legal/PrivacyPolicy.tsx:165`), but provider console documentation/settings have not yet been archived in our evidence folder (Gap G-1).

---

## 5. Risk assessment (16 CFR 314.4(b))

Refreshed December 6, 2026 for Cornerstone Payroll and the Milestone 4 employee app. Reviewed annually and before each major milestone release.

| # | Risk | Scenario | Controls in place (Dec 6, 2026) | Residual / open action |
|---|---|---|---|---|
| R1 | Account takeover (staff, client, or employee) | Phished or reused password | **In place:** Invitation-only accounts bound by Clerk metadata + nonce (`api/app/services/payroll_invitation.rb`); `ClerkTokenVerifier` issuer/`azp` validation; **mandatory global MFA (`REQUIRE_MFA=true`, Clerk Require MFA ON since Dec 5, 2026)** requiring `two_factor_enabled == true` + `fva[1] >= 0` for every role (`api/app/services/mfa_policy.rb:22-53`); in-app two-step reset requires out-of-band check + admin fresh second factor (`api/app/services/two_step_sign_in_reset.rb`). | Complete browser-token readiness sample verification & enroll remaining staff logins (`mfa-rollout-2026-12-05/README.md`). |
| R2 | Cross-company data exposure | Missing company scope in a query | **In place:** Role/company scoping in controllers + **PostgreSQL RLS enforced on 213 of 213 protected tables since Dec 1, 2026** (`api/lib/rls_tables.rb:7-103`) + `RLS_CONTEXT_GUARD_MODE=raise`. | Observe one complete normal enforced payroll cycle (G4). Live-client fail-closed gate on RLS/MFA drift (G-20) live since Dec 6, 2026. |
| R3 | Cross-employee data exposure | Forged ID, swapped `X-Employee-Link-Id`, or cross-subdomain request | **In place:** Employee routes resolve solely from verified Clerk user + link + subdomain `azp`; uniform non-enumerating 404 with `Cache-Control: no-store` (`api/app/controllers/api/v1/employee_portal/base_controller.rb:10-93`); route-generated isolation & enumeration suites pass in CI (`docs/security/M4_SECURITY_VERIFICATION.md` §§2.1–2.2). | Run live production ZAP baseline scan (G9) and Mark/Benjo G8 demo acceptance. |
| R4 | Unauthorized employee sign-up | Attacker knows DOB and SSN-4 | **In place:** Requires valid single-use invite token or staff-issued 10-char printed code (14-day expiry) + DOB + SSN-4; 5-attempt / 24-hour lockout per link; staff alert on lockouts; constant-time checks; generic errors; printed codes restricted to Cornerstone staff (`api/app/services/employee_links.rb:69-102`). | Accepted low residual on email-availability `next` branch after valid token + DOB + SSN-4 (`M4_SECURITY_VERIFICATION.md` §4); decide on DOB encryption (G-15). |
| R5 | Staff misuse of support access | Viewing client/employee data without cause | **In place:** Role capabilities (`api/app/policies/staff_role_policy.rb`); view-only "Sign in as" restricted to `super_admin` + `view_as_allowed` with fresh second factor, written reason, 30-min cap, write-blocking, audit attribution to `real_user_id`, and client-visible **Support access** log (`api/app/models/view_as_grant.rb`). | Staff plain reads outside View-As and downloads are not logged; `audit_logs` DB append-only is Gap G-8. |
| R6 | Data loss or unrecoverable corruption | Provider outage, bad migration, or deletion | Managed Neon and R2; local synthetic recovery drills pass (`docs/LOCAL_RECOVERY_CERTIFICATION.md`); AWS S3 document backup (`cornerstone-payroll-backups`, `ap-southeast-1`, versioning + 30-day Object Lock) configured. | **Isolated Neon + document restore drill still pending** (G-2; scheduled Jan 5–9, 2027). |
| R7 | Encryption key loss or mismatch | Bad deploy or lost master key | `production:readiness` verifies key agreement and live decryption (`api/app/services/production_readiness.rb:265-272`). | Written key backup/rotation procedure (G-3). |
| R8 | Sub-processor incident | Breach at Render, Neon, Clerk, R2, Resend, PostHog, or OpenRouter | Field encryption for highest-sensitivity columns; minimal data sent per vendor; PostHog scrubbed and env-gated. | Collect vendor security terms/DPAs (G-4); confirm OpenRouter prod state (G-12). |
| R9 | Email sent to wrong person | Shared inbox or placeholder email on employee record | **In place:** Shared/placeholder email guards and cleanup tools (`api/app/services/employee_contact_hygiene/`, `api/app/services/employee_links/invite.rb`); email invites must match `employees.email`; demo emails allow-list gated (`DemoOutbound`). | Clean MoSa's remaining contact gaps before Wave 1 (G7). |
| R10 | Brute force or shared-Wi-Fi lockout | Credential stuffing or a restaurant shift signing in together | **In place:** Session-keyed employee & tenant `/auth/me` throttles, per-token activation limits (5/15 min), high shared-Wi-Fi backstops (3000/min, 150/15 min), and tenant CORS headers on 429/400 (`api/config/initializers/rack_attack.rb:45-135,258-323`). | Verify shared-Wi-Fi smoke test during G8/pilot. |
| R11 | Vulnerable dependency ships | Advisory in Ruby gem or npm package | **In place:** CI gates Brakeman, `bundler-audit`, and `npm audit` (moderate+); daily scheduled advisory workflow opens GitHub issues at 06:00 ChST (`.github/workflows/dependency-advisories.yml`). | Add automatic dependency update PRs and confirm GitHub secret scanning / push protection (G-6). |
| R12 | Malware in uploaded PDFs | Infected client upload | Byte/type/size checks; pilot clients trusted (`docs/MILESTONE_3_FOUNDATIONS_BUILD_PLAN_2026-11-22.md` §9.1). | Fail-closed malware scanning before M5 uploads or wider book rollout (G-7). |
| R13 | Copied production data leaks | Staging clone or developer export | Staging containment policies (`api/lib/staging_*_policy.rb`). | Confirm staging clone inventory (G-13) and developer-machine export rule (G-14). |
| R14 | Client passwords stored in Payroll | Pasted into message or note | No credential columns in schema. | Cornerstone staff policy and training (G-11). |
| R15 | Internal security details public | GitHub repository is still PUBLIC | `data/` client reports removed; zero secrets committed. | Move repository to private before Jan 1, 2027 (G-18). |

---

## 6. Access control, MFA, RLS, audit, and quarterly access review

### 6.1 Role-based access control (in place)

- **Invitation-only identities:** Accounts are bound via Clerk invitation metadata + nonce, never auto-linked by email (`api/app/services/payroll_invitation.rb`).
- **Staff roles (`api/app/policies/staff_role_policy.rb`):** `super_admin`, `org_admin`, `admin`, `manager`, and `accountant` (with optional per-company `client_management` delegation for live accountants, `api/app/models/company_assignment.rb:54-68`). Privileged role writes (`super_admin`, `org_admin`) are restricted to `super_admin` (`staff_role_policy.rb:6-8,415-419`).
- **Client roles (`api/app/models/user.rb:9,196-198`, `api/app/controllers/concerns/client_portal_access.rb`):** `client` logins have `client_access_level` of `manager` (normal client writes, email invites/resends, non-self address approvals) or `viewer` (read-only; writes return HTTP 403 `client_view_only`). Printed sign-up codes are Cornerstone staff-only (`api/app/services/employee_links.rb:69-78`).
- **Employee-only logins (`portal_employee`):** Zero staff/client company access (`api/app/models/user.rb:259-260`; `api/spec/requests/employee_role_separation_spec.rb`).
- **View-only "Sign in as" (`api/app/models/view_as_grant.rb`):** In place for `super_admin` + `view_as_allowed`, fresh second factor, written reason, 30-min cap, read-only enforcement, and client-visible **Support access** log.

### 6.2 Mandatory two-step sign-in (in place — live Dec 5, 2026)

- **Production status:** Enforced since **December 5, 2026, 6:00 PM ChST** (`REQUIRE_MFA=true`, `CLERK_MFA_ATTESTED_INSTANCE_ID`, and `CLERK_MFA_EVIDENCE_REF` set on Payroll web, worker, and employee API; Clerk "Require multi-factor authentication" ON on the Clerk production instance). Exact instance ID and verification record are stored privately in `mfa-rollout-2026-12-05/README.md`; procedure in `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`.
- **Enforcement rules (`api/app/services/mfa_policy.rb:22-95`):** Covers **every user and role** (staff, client, and employee). Requires both `two_factor_enabled == true` and `fva[1] >= 0`; rejects new-device email-code-only and passkey-only sessions without SMS/TOTP enrolled. Route-enumeration spec enforces coverage on every Clerk-authenticated route (`api/spec/routing/clerk_mfa_coverage_spec.rb`). Step-up requires a fresh second factor strictly under 10 minutes (`mfa_policy.rb:65-95`).
- **Recovery and in-app admin reset (in place — live Dec 6, 2026 via PR #905):** Users retain single-use backup codes. When a user loses both phone and backup codes, a `super_admin` or `org_admin` resets two-step sign-in from **Users → Reset two-step sign-in** (`api/app/services/two_step_sign_in_reset.rb`, `api/app/policies/staff_role_policy.rb:38-40`). Requires live setup confirmation token (5-min expiry), recorded out-of-band identity verification (in person or callback to a number on file — never email/text alone), the admin's own fresh second factor + live Clerk session check, and optional **Sign them out everywhere** (on by default). Writes paired security audit events (`users#two_step_reset_requested` / `users#two_step_reset`). Clerk Dashboard remains the break-glass fallback (`docs/rollout/MFA_ROLLOUT_RUNBOOK.md` §3.3).

### 6.3 Database-level company separation — PostgreSQL RLS (in place — live Dec 1, 2026)

- **Production status:** Enforced since **December 1, 2026**; as of December 6, 2026, **213 of 213** protected tables are covered in `api/lib/rls_tables.rb:7-103` (203 directly scoped `RLS_PROTECTED_TABLES` + 10 `RLS_PARENT_PROTECTED_TABLES`, alongside 40 exempt, 23 global, 5 infrastructure, and 1 shared-read table).
- **Runtime guard:** `RLS_CONTEXT_GUARD_MODE` supports `off`, `log`, and `raise` (`api/lib/rls_configuration.rb`). Production enforcement uses the non-bypass `payroll_app` role (`api/db/rls_runtime_role.sql`) with `RLS_CONTEXT_GUARD_MODE=raise` and documented incident kill switch (`docs/rollout/RLS_ENFORCEMENT_RUNBOOK.md`).
- **Live-client fail-closed gate (G-20, live Dec 6, 2026 via PR #937):** `EmployeeAppSwitch::Readiness` checks RLS and MFA when a company's switch is turned on (`api/app/services/employee_app_switch/readiness.rb`), and `MfaEnforceable` checks `REQUIRE_MFA` on every request. At runtime, `EmployeeAppSwitch::Enforcement.app_open?` (`api/app/services/employee_app_switch/enforcement.rb`), which `CompanyFeatures` reads, now refuses a live company's employee app in production whenever the runtime RLS checks or global MFA drift off, instead of returning `true` for every non-demo company. Details in Gap G-20 (§12).

### 6.4 Audit logging

- **In place:** Admin and client controllers record mutations and sensitive reads (`download|export|pdf|print|preview`) via `Auditable` (`api/app/controllers/concerns/auditable.rb:25,118-135`). Employee portal controllers inherit `Api::V1::EmployeePortal::BaseController`, which includes `Auditable` and overrides `audit_worthy_request?` to `true` (`api/app/controllers/api/v1/employee_portal/base_controller.rb:17,44-46`), logging every successful employee view and download. `AuditActor.for_user` maps `employee` and `portal_employee` to `"employee"` (`api/app/models/audit_actor.rb:9`).
- **In place (app-level):** `AuditLog#readonly?` prevents application edits/deletes (`api/app/models/audit_log.rb:19-21`).
- **Gap G-8:** `payroll_app` still holds `UPDATE, DELETE` on all tables including `audit_logs` (`api/db/rls_runtime_role.sql:6`). Enforce database-level append-only rules on `audit_logs`.

### 6.5 Quarterly access review (procedure — planned, first review January 2027)

1. **Cadence:** First week of January, April, July, and October, plus immediately upon any staff departure.
2. **Owner & approver:** Leon runs the review; Cornerstone's Qualified Individual signs off.
3. **Checklist:**
   - All active Payroll staff users, roles, `client_management` delegations, `view_as_allowed` flags, and last sign-in (**Users** page).
   - All active client users (`manager` and `viewer`) per company, confirmed with each client's admin.
   - Clerk production users vs. active Payroll users (reconcile orphans; confirm MFA enrollment).
   - Console and secret access across Render, Neon, Cloudflare, Netlify, Clerk, Resend, PostHog, OpenRouter, and GitHub (inventory tracked in G-9).
4. **Record:** Save date, reviewer, findings, removals, and sign-off in private WISP evidence storage (no credentials).

---

## 7. Secure development, CI, and abuse protection

- **Branch protection & merge queue (in place):** `main` uses a GitHub merge queue and required checks (`backend`, `frontend`, `browser`); direct pushes and branch deletion are blocked. **Gap G-10:** 0 required human approvals in GitHub ruleset (reviews use automated CodeRabbit `.coderabbit.yaml`, Greptile `greptile.json`, and independent cross-family AI review; Leon and Dafne to decide whether to require human approval or document the solo-developer compensating rationale).
- **CI security & quality gates (in place, `.github/workflows/quality.yml`, `security-zap-baseline.yml`, `dependency-advisories.yml`):**
  - Backend: full RSpec suite (including real-JWT employee isolation, enumeration, View-As, MFA coverage, and RLS specs), `db:integrity`, RuboCop, **Brakeman**, and **bundler-audit**.
  - Frontend: **npm audit gate** (`web/scripts/audit-gate.mjs`, fails on moderate+), TypeScript, ESLint (zero warnings), Vitest, production build.
  - Browser: Playwright suites on synthetic fixtures.
  - Security scan: OWASP ZAP baseline workflow (`.github/workflows/security-zap-baseline.yml`) on PRs touching employee/security paths and weekly; local CI scan passed run `45559655167` (`docs/security/M4_SECURITY_VERIFICATION.md:84`).
  - Daily dependency advisory scan at 06:00 ChST opening GitHub issues (`.github/workflows/dependency-advisories.yml`).
- **Abuse protection — `Rack::Attack` (in place, `api/config/initializers/rack_attack.rb`):** Enabled outside tests; uses shared Redis (`RACK_ATTACK_REDIS_URL`) when configured (`api/config/initializers/early_rack_attack_store.rb`, required on `employee_web` by `production_readiness.rb:202-204`). Includes session-keyed employee and tenant `/auth/me` limits (`120/min` employee session, `20/min` tenant auth session), shared-Wi-Fi backstops (`3000/min` employee traffic IP, `150/15 min` activation IP), strict per-token activation (`5/15 min`) and PDF (`15/min` per session) limits, and tenant CORS headers on 429/400 responses (`rack_attack.rb:45-135,258-323`).
- **Secrets (in place):** Production secrets live in Render environment variables or encrypted Rails credentials, never in Git (`docs/STAGING_ENVIRONMENT.md`, `api/lib/active_record_encryption_configuration.rb`). Confirm GitHub secret scanning and push protection (G-6).

---

## 8. Retention and disposal

- **Retention baseline:** Payroll and wage records kept at least **6 years** (GDOL FLSA Handbook; regulation citation pending counsel A2) and employment tax records at least **4 years** (IRS rules, research Q5).
- **Current platform behavior:** Records are retained while a client uses the service; no automatic deletion of payroll or audit records (`web/src/pages/legal/PrivacyPolicy.tsx:184-194`). Automated cleanup currently covers abandoned portal uploads only (`api/app/jobs/portal_upload_cleanup_job.rb`).
- **Employee-app access windows (in place):** Posted W-2GUs stay available at least through October 15 of the following year; terminated employees retain read-only access until `former_access_until` (default 2 years, configurable per company via `CompanyFeatures#former_access_years`, `api/app/services/company_features.rb:190-192`).
- **Safeguards Rule disposal (§ 314.4(c)(6)):** Requires disposal of customer information within 2 years of last use unless needed for business or required by law. Written disposal schedule by record class, deletion tooling, and legal-hold procedure are Gap G-5 (awaiting counsel A2).

---

## 9. Vulnerability scanning, penetration testing, and recovery

- **Static & dependency scanning (in place):** On every PR and daily via CI (§7).
- **Automated web/API scanning (in place locally; prod pending G9):** OWASP ZAP baseline passed locally (`docs/security/M4_SECURITY_VERIFICATION.md:84`). Live passive ZAP baseline scan of the production employee API and `mosas.shimizu-technology.com` is required before any client invitation (`M4_SECURITY_VERIFICATION.md` §3.3, gate G9) and every 6 months thereafter.
- **External penetration test (Gap G-7):** Scheduled before onboarding clients outside Cornerstone's current book (16 CFR 314.4(d) annual pen test + semi-annual scans unless continuous monitoring applies).
- **Backups and disaster recovery (Gap G-2 — backup configured; restore drill planned Jan 5–9 & Feb 2–6, 2027):** Local synthetic database-restore and Solid Queue restart/idempotency drills pass (`docs/LOCAL_RECOVERY_CERTIFICATION.md`), live R2 upload/read/delete passed (`docs/PRODUCTION_READINESS_EVIDENCE_2026-08-24.md:38`), and AWS S3 document backup (`cornerstone-payroll-backups` in `ap-southeast-1` with SSE-S3, versioning, and 30-day Object Lock governance retention, synced by `StorageBackupJob`) is configured (`docs/runbooks/BACKUPS_AND_ALERTS.md`). However, **the isolated Neon production restore and document recovery drill is still pending** (`docs/runbooks/RECOVERY_DRILL.md`; `docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md:68-122`). Scheduled Jan 5–9, 2027 (technical recovery proof) and Feb 2–6, 2027 (backup-operator tabletop without Leon).

---

## 10. Incident response and breach notification plan

**Status:** Written here; tabletop exercise not yet run (Gap G-16). Notice ownership between employer, Cornerstone, and Shimizu is subject to counsel's answer on packet question A5.

### 10.1 Roles

- **Platform incident lead:** Leon Shimizu (Shimizu's Qualified Individual) + named backup.
- **Cornerstone contact:** Cornerstone's Qualified Individual (Dafne, pending confirmation) — coordinates client communication and breach-notice decisions with counsel.
- **Outside counsel:** `[Firm]`, once engaged.

### 10.2 Response steps

1. **Detect & log (T0):** Record the exact UTC/ChST time of discovery (alert, vendor notice, audit anomaly, or client report). This starts statutory notice clocks.
2. **Contain:** Use the lowest-blast-radius stop path immediately:
   - Single account: **Users → Sign them out everywhere** / **Reset two-step sign-in** (`api/app/services/two_step_sign_in_reset.rb`), deactivate user, or **Revoke access** on the employee link (ends sessions immediately).
   - Single company employee app: turn off `employee_portal_enabled` on **Employee app switch** (takes effect within ~1 minute; no step-up required; `docs/rollout/M4_GO_LIVE_RUNBOOK.md` §4).
   - Demo companies: **Stop demo employee access** kill switch (`docs/rollout/M4_EMPLOYEE_APP_SWITCH.md` "Demo kill switch").
   - Platform/secrets: rotate exposed keys, disable subdomain, or invoke documented rollback (`docs/rollout/RLS_ENFORCEMENT_RUNBOOK.md`, `MFA_ROLLOUT_RUNBOOK.md` §3.4).
3. **Assess:** Identify affected companies, record counts, data classes, whether data was encrypted (and whether keys were exposed), and whether unauthorized acquisition occurred. Use audit logs and provider logs; export counts and IDs only, never PII dumps.
4. **Notify Cornerstone and affected employers:** Guam 9 GCA § 48.30(c) requires notifying the data owner "as soon as practicable following discovery." Proposed internal SLA: within **24 hours** of confirming an incident (CSA may set a fixed window such as 72 hours, packet §6.1).
5. **External notices (decided by data owner with counsel, packet A5):**
   - **Guam residents (9 GCA § 48.30(a)–(b), (d)):** Without unreasonable delay (subject to law-enforcement delay) for unauthorized acquisition of unencrypted/unredacted SSN, Guam ID/driver's license, or financial account credentials (or encrypted data with compromised key). Guam law requires no territorial regulator notice (research Q8).
   - **FTC (16 CFR 314.4(j)):** As soon as possible and no later than **30 days** after discovery for unauthorized acquisition of unencrypted customer information of **500+ consumers**, if the Safeguards Rule applies (packet A3).
6. **Recover:** Remediate root cause, restore from verified backup if needed (G-2), and confirm via tests and `bundle exec rails production:readiness`.
7. **Post-incident review:** Within 14 days (proposed), publish an incident report (timeline, root cause, notices sent, corrective actions; pattern: `docs/PRODUCTION_ENCRYPTION_INCIDENT_2026-08-24.md`) and update §5.

### 10.3 Record retention

Retain incident logs, non-PII counts/evidence, notices, and post-mortems for at least the retention period of the affected payroll records (minimum 6 years).

---

## 11. Training and service-provider oversight

- **Cornerstone staff training:** Scheduled in March 2026 on IRS Pubs 4557, 5708, 5709, and 5417 (research Part 5). **Dafne to confirm** completion and annual repeat schedule in §13.
- **Shimizu Technology training:** Annual developer security training / written policy is tracked in Gap G-11.
- **Oversight (§ 314.4(f)):** Cornerstone oversees Shimizu through the CSA/DPA (packet §6.1), this addendum, quarterly access reviews (§6.5), and the annual written report (§2).

---

## 12. Open gaps and owners (status as of December 6, 2026)

*Closed since November 24, 2026 (no longer gaps or planned items):* mandatory global MFA for all users (`REQUIRE_MFA=true`, Clerk Require MFA ON, Dec 5), in-app admin two-step reset (#905, Dec 6), PostgreSQL RLS enforced on 213/213 tables (Dec 1), employee sign-up protections & staff-only printed codes (M4-2), shared-inbox guard (M4-3), view-only "Sign in as" (M4-9), Wi-Fi-friendly `Rack::Attack` limits & tenant CORS (M4-2), employee view logging & `AuditActor` fix (M4-2), local CI OWASP ZAP baseline scan (M4-11), and removal of `data/` reports from Git.

| # | Gap | Owner | Target |
|---|---|---|---|
| G-1 | Archive provider at-rest encryption documentation/settings for Neon and Cloudflare R2. | Leon | Before G2 sign-off |
| G-2 | **Restore drill pending:** AWS S3 document backup (`cornerstone-payroll-backups`, `ap-southeast-1`, SSE-S3, versioning + 30-day Object Lock) is configured (`docs/runbooks/BACKUPS_AND_ALERTS.md`); still record Neon PITR/retention settings and run and time the isolated Neon restore and document recovery drill (`docs/runbooks/RECOVERY_DRILL.md`, `docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md`). | Leon | Jan 5–9, 2027 (before pilot employees) |
| G-3 | **Drafted (pending Dafne and counsel review):** Written key and credential procedure — backup location, access list, rotation steps, and restore linkage ([G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md)). | Leon | Before G2 sign-off |
| G-4 | Collect sub-processor security terms / DPAs (Render, Neon, Cloudflare, AWS, Netlify, Clerk, Resend, Google, PostHog, OpenRouter). | Leon | Before G2 sign-off |
| G-5 | **Drafted (pending Dafne and counsel review):** Written retention and disposal schedule by record class, deletion tooling status, and legal-hold procedure ([G5_RETENTION_AND_DISPOSAL_SCHEDULE_DRAFT.md](G5_RETENTION_AND_DISPOSAL_SCHEDULE_DRAFT.md); depends on counsel A2; automated disposal tooling still pending). | Leon, with counsel | Before onboarding clients outside Cornerstone's current book |
| G-6 | Daily advisory workflow (`.github/workflows/dependency-advisories.yml`) is live; still enable automated dependency update PRs and confirm GitHub secret scanning + push protection. | Leon | Before employees go live |
| G-7 | External penetration test; fail-closed malware scanning for uploads before M5 document uploads / wider rollout. | Leon | Before M5 uploads / clients outside current book |
| G-8 | Enforce database-level append-only rules on `audit_logs` for `payroll_app` (`api/db/rls_runtime_role.sql:6`). | Leon | Before employees go live |
| G-9 | **Drafted (pending Dafne and counsel review):** Provider console and secret access review procedure and quarterly checklist template ([G9_PROVIDER_ACCESS_REVIEW_DRAFT.md](G9_PROVIDER_ACCESS_REVIEW_DRAFT.md)); complete first quarterly access review (§6.5) in January 2027. | Leon; sign-off by Cornerstone QI | January 2027 |
| G-10 | Decide on required human PR approval vs. documented solo-developer + automated/cross-family AI review rationale. | Leon & Dafne | Before G2 sign-off |
| G-11 | **Drafted (pending Dafne and counsel review):** Client password and email policy, phishing/"is this really from us?" guidance, and annual security training record template ([G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md](G11_CLIENT_PASSWORD_EMAIL_POLICY_AND_TRAINING_DRAFT.md)). | Dafne (Cornerstone), Leon (Shimizu) | Before employees go live |
| G-12 | Record whether OpenRouter is enabled in production and confirm employee-app data never reaches it. | Leon | Before G2 sign-off |
| G-13 | Confirm whether any production-data staging clone exists, where it is hosted, who can access it, and its destruction date. | Leon | Before G2 sign-off |
| G-14 | **Drafted (pending Dafne and counsel review):** Written rule governing production data on developer machines, `ops/local-prod/`, `tmp/` outputs, encryption, Git, and AI/personal workspaces ([G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md](G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md)). | Leon | Before G2 sign-off |
| G-15 | Decide whether to field-encrypt `employees.date_of_birth` (half of employee sign-up check). | Leon | Before employees go live |
| G-16 | Run incident & recovery tabletop exercise (backup operator without Leon). | Leon & Dafne | Feb 2–6, 2027 (before employees go live) |
| G-17 | Confirm Cornerstone's Qualified Individual (asked Dec 6), backup, and existing WISP status (§1, §2). | Dafne | Before G2 sign-off |
| G-18 | Move GitHub repository from PUBLIC to PRIVATE (`data/` already removed; internal plans and gap list remain public until moved). | Leon | Before Jan 1, 2027 |
| G-19 | Digest-hash `user_invitations.token` or retire the legacy table (`api/app/models/user_invitation.rb:10`). | Leon | Before employees go live |
| G-20 | **Implemented and live in production since Dec 6, 2026, about 9:50 PM ChST (PR #937, deploy `24c401cc5`, on staff web, worker, and employee API):** Live-client employee-app, View-As, invitation, and pay-stub posting paths fail closed (`403 employee_app_unavailable`) in production (`DEPLOYMENT_ENV=production`, or missing `DEPLOYMENT_ENV` under `RAILS_ENV=production`) whenever runtime RLS enforcement or global `REQUIRE_MFA` drifts off (`api/app/services/employee_app_switch/enforcement.rb`). Every denial is logged to telemetry with its user; audit rows are throttled to one per company, surface and reason set per minute (intentionally not per user). **Follow-ups (#948, PR #966, pending merge and deploy):** a check that can't reach the database (pool exhausted, connection reset, timeout) still refuses and is reused for 2 seconds before retrying; a runtime-role check the database refuses for lack of privilege counts as an invalid runtime role; a failed audit write holds further audit attempts for that company, surface and reason set for 2 seconds, so denials during a database outage don't each wait on a connection, and the row is written on the first denial after that. | Leon | Done for the gate; follow-ups ship with PR #966 |

---

## 13. Adoption and sign-off (Gate G2)

*Store the signed copy in private WISP evidence storage (never commit personal contact details or credentials to this repository).*

1. **Cornerstone WISP status (Dafne — check one):**
   - [ ] **Option A:** Cornerstone already has a firm-wide WISP (dated `__________`). This addendum is adopted as its Cornerstone Payroll platform schedule.
   - [ ] **Option B:** Cornerstone did not yet have a written firm-wide WISP. Cornerstone is adopting its office/firm WISP (dated `__________`) together with this addendum before gate G2 closes.
2. **Cornerstone Qualified Individual (16 CFR 314.4(a)):** Name / role: `____________________` · Backup: `____________________`
3. **Cornerstone staff security training (IRS Pubs 4557/5708/5709/5417):** Completed on `__________` · Annual repeat month: `__________`
4. **Shimizu Technology Qualified Individual:** Leon Shimizu · Backup: `____________________`
5. **Cornerstone Tax check noted:** Separate app hosting region and return-data flow flagged for counsel review (yes / pending).
6. **Adoption signatures:**
   - **Cornerstone Accounting and Business Management:** `_________________________` · Date: `__________`
   - **Shimizu Technology:** `_________________________` · Date: `__________`
