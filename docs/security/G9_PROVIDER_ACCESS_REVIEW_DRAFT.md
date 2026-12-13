# Provider Console and Secret Access Review (WISP Gap G-9)

**Status:** **DRAFT for Cornerstone's CPA / Qualified Individual and counsel review** (not yet adopted).
**Date:** December 6, 2026.
**Covers:** Quarterly and offboarding access reviews for Cornerstone Payroll application roles and all 11 platform infrastructure/sub-processor consoles.
**Related docs:** [WISP Platform Security Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-12.md) (§3.2, §6.1, §6.5, §12 G-9) · [Key and Credential Procedure (G-3)](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md) · [Document Backups and Error Alerts](../runbooks/BACKUPS_AND_ALERTS.md) · [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md)

> **Public-repo privacy rule:** Never list real people's account emails, login IDs, console account numbers, or credentials in this repository. This document defines access by **role**. The private mapping of roles to specific account emails and console IDs lives only in the MFA-protected WISP evidence folder and recovery binder.

This is an operational security procedure, not legal advice.

---

## 1. Roles covered by this review

| Role | What they do | Expected Payroll app access | Expected cloud/provider console access |
|---|---|---|---|
| **Owner/engineer** (Shimizu Technology Qualified Individual) | Builds, deploys, secures, and operates Cornerstone Payroll | `super_admin` (with `view_as_allowed` gated by fresh MFA and reason, `api/app/models/view_as_grant.rb:28-30`) | Administrative console and production secret access across the providers in §2 (MFA required on every console). |
| **Qualified Individual** (Cornerstone) | Owns Cornerstone's firm-wide WISP, oversees Shimizu Technology (16 CFR 314.4(f)), approves staff/client access policy, signs off quarterly reviews | `org_admin` (`api/app/policies/staff_role_policy.rb:8,40`) | None required for routine operations. Cornerstone's own Google Workspace admin (if used) is separate. |
| **Backup operator** (named in WISP §13 and recovery binder) | Runs disaster recovery if the Owner/engineer is unavailable (`docs/runbooks/RECOVERY_DRILL.md` §2) | Existing Cornerstone role (if staff) or none | Break-glass recovery-binder access only; no routine standing console sessions. |
| **Preparer** (Cornerstone payroll staff) | Prepares payroll runs, enters time/adjustments, drafts filings | `manager` or `accountant` (plus optional per-company `client_management` delegation, `api/app/models/company_assignment.rb:54-68`) | **None.** Zero provider console or runtime secret access. |
| **Checker** (Cornerstone payroll reviewer) | Independently reviews payroll math, tax filings, and recovery drill checks | `admin`, `manager`, or `accountant` (`api/app/policies/staff_role_policy.rb:16-31`) | **None.** Zero provider console or runtime secret access (unless explicitly designated as Backup operator for break-glass recovery). |
| **Client users & Employees** | Client `manager` / `viewer` (`api/app/models/user.rb:9,196-198`); employee `portal_employee` (`api/app/models/user.rb:259-260`) | Scoped to their own company or employee record only | **None.** |

---

## 2. Provider console and secret inventory

Every sub-processor and infrastructure provider listed in [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-12.md) §3.2 is reviewed every quarter:

| Provider | Platform role & repo reference | Authorized console roles | What to verify each quarter |
|---|---|---|---|
| **Render** | Hosts Payroll web in Oregon (`cornerstone-payroll-usw`), Solid Queue worker (`cornerstone-payroll-usw-worker`), and employee API (`cornerstone-payroll-usw-employee-api`, `ops/render/employee-web.render.yaml`); holds production env vars | Owner/engineer (+ break-glass Backup operator via binder) | Team member list, console MFA, production env vars across all 3 services, no stale staging services left running, no unauthorized API keys. |
| **Neon** | Hosts the PostgreSQL database in `aws-us-west-2` (Oregon; Singapore until the Dec 12, 2026 region move) (RLS enforced on 213/213 tables, `api/lib/rls_tables.rb:7-103`, runtime role `payroll_app` in `api/db/rls_runtime_role.sql`) | Owner/engineer (+ break-glass Backup operator via binder) | Organization members, console MFA, DB roles (`payroll_app` has `rolbypassrls = false`), no leftover temporary drill/staging branches, active API keys. |
| **Cloudflare** | DNS, network edge, and private R2 bucket `cornerstone-payroll-wnam` (`api/config/storage.yml`, `api/app/services/r2_storage_service.rb`) | Owner/engineer | Account members, console MFA, R2 buckets remain private (`R2_PUBLIC_URL` unset), R2 API tokens are bucket-scoped and least-privilege, no unused tokens. |
| **Netlify** | Hosts static frontend bundles for staff/client site and separate employee site (`web/`) | Owner/engineer | Team members, console MFA, deploy keys/PATs, build environment variables contain no backend secrets, deploy previews match Shimizu policy. |
| **Clerk** | Authentication, invitations, mandatory two-step verification (`REQUIRE_MFA=true`, `api/app/services/mfa_policy.rb:22-53`, `docs/rollout/MFA_ROLLOUT_RUNBOOK.md`) | Owner/engineer (+ break-glass Backup operator via binder) | Dashboard members, console MFA, "Require multi-factor authentication" remains ON in production, Clerk users reconcile 1:1 with active Payroll users, API keys valid. (Routine user MFA resets use in-app reset by `super_admin`/`org_admin`, `api/app/services/two_step_sign_in_reset.rb`, not Clerk Dashboard.) |
| **Resend** | Transactional email and scrubbed error alerts (`docs/runbooks/BACKUPS_AND_ALERTS.md` §1.B, `api/app/services/employee_documents/tax_form_notice.rb`) | Owner/engineer | Team members, console MFA, API keys scoped to sending, `RESEND_WEBHOOK_SECRET` active, verified domains limited to authorized sending domains. |
| **AWS** | Private S3 document backup bucket (`cornerstone-payroll-backups-usw2`, `us-west-2` (Oregon; `cornerstone-payroll-backups` in `ap-southeast-1` until the Dec 12, 2026 region move), SSE-S3, versioning, 30-day Object Lock, `docs/runbooks/BACKUPS_AND_ALERTS.md` §1.A) + Route 53 health checks, CloudWatch alarms, SNS alerts (§1.B) | Owner/engineer (+ break-glass Backup operator via binder) | Root account MFA enabled and unused day-to-day; IAM users/roles minimal; backup IAM key scoped to `s3:ListBucket`, `s3:GetObject`, `s3:PutObject` with **no** `s3:DeleteObject`; SNS alert subscribers include primary + backup. |
| **GitHub** | Source repository, merge queue, CI workflows (`.github/workflows/quality.yml`, `security-zap-baseline.yml`, `dependency-advisories.yml`) | Owner/engineer | Collaborators, org/repo admins, 2FA enforced, deploy keys, fine-grained PATs, GitHub Actions secrets, branch protection ruleset, secret scanning/push protection (G-6), and private repo visibility (G-18). |
| **Google** | Google Cloud OAuth client for optional "Sign in with Google" (`web/src/pages/legal/PrivacyPolicy.tsx:11-14`) and organization email/Workspace | Owner/engineer (OAuth project); Qualified Individual (Cornerstone Workspace) | OAuth project IAM members, console MFA, authorized redirect URIs match production origins only, no unused OAuth client secrets. |
| **PostHog** | Optional privacy-scrubbed anonymous analytics (`VITE_PUBLIC_POSTHOG_ENABLED`, `web/src/lib/analytics.ts`; pending counsel tracker #11) | Owner/engineer | Project members, console MFA, verify whether flag is OFF or ON in production; if ON, spot-check that zero PII/IDs/recordings are ingested. |
| **OpenRouter** | Optional AI-assisted tools for Cornerstone staff (`web/src/pages/legal/PrivacyPolicy.tsx:20-24`; prod status tracked in G-12) | Owner/engineer | Account members, console MFA, verify whether `OPENROUTER_API_KEY` is unset or set in production, confirm employee API has no key, verify spend limits and zero-data-retention/privacy settings if enabled. |

---

## 3. Review procedure

1. **Schedule:** First week of **January, April, July, and October** (first review: **January 2027**, WISP §6.5).
2. **Offboarding trigger (unscheduled):** Run an immediate targeted review on the **same business day** whenever any Owner/engineer, Backup operator, Qualified Individual, Preparer, Checker, or client admin leaves, changes roles, or reports a compromised device/account. Follow [G-3 Key and Credential Procedure](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md) §4–5 if the departing person had access to any shared secret or recovery binder.
3. **Execution steps:**
   - **Step A — Payroll application users:** Open **Users** in Cornerstone Payroll. Verify every active staff user's role (`super_admin`, `org_admin`, `admin`, `manager`, `accountant`), per-company `client_management` delegations (`api/app/models/company_assignment.rb:54-68`), `view_as_allowed` flags, and last sign-in date. Confirm each active client's `manager` and `viewer` accounts with that client's admin. Deactivate dormant or departed users.
   - **Step B — Clerk reconciliation:** Compare active Clerk production users against active Payroll users. Remove or disable orphan Clerk accounts and confirm 100% two-step verification enrollment (`two_factor_enabled == true`, `api/app/services/mfa_policy.rb:47-53`).
   - **Step C — Provider consoles & secrets:** Walk through all 11 rows of the quarterly checklist below against the private role-to-account roster. Confirm MFA is enabled on every human console login and revoke any unused API key, PAT, IAM key, or temporary database branch.
   - **Step D — Recovery binder check:** Confirm `RAILS_MASTER_KEY`, `SECRET_KEY_BASE`, and break-glass operator access in the offline MFA-protected recovery binder match current production ([G-3](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md)).
   - **Step E — Remediate & sign off:** Fix findings within 5 business days (same day for unauthorized access or missing MFA), have Cornerstone's Qualified Individual review and sign off, and file the completed checklist in the **private WISP evidence folder** (never in Git).

---

## 4. Quarterly access review checklist template

Copy this template into the private WISP evidence folder for each quarter. Never paste real account emails, passwords, or key values into Git.

```markdown
# Quarterly Access Review Record — [Q1 / Q2 / Q3 / Q4] [YYYY]

- **Review date (ChST):** YYYY-MM-DD
- **Reviewer (Shimizu Owner/engineer):** [Role / initials]
- **Approver (Cornerstone Qualified Individual):** [Role / initials]
- **Private roster reference:** [Path/ID in private WISP binder]

## A. Payroll application and Clerk reconciliation
- [ ] All active staff roles reviewed (Owner/engineer, Qualified Individual, Preparer, Checker)
- [ ] All `client_management` delegations and `view_as_allowed` flags confirmed
- [ ] All active client `manager` and `viewer` accounts confirmed with each client admin
- [ ] Departed or dormant (> 90 days inactive) staff/client accounts deactivated
- [ ] Clerk production user list reconciled 1:1 with active Payroll users (0 orphans)
- [ ] Clerk "Require MFA" ON and 100% active user MFA enrollment confirmed
- [ ] Recovery binder key entries (`RAILS_MASTER_KEY`, `SECRET_KEY_BASE`) confirmed current

## B. Provider console and secret audit
| Provider | Authorized roles only? | Console MFA on? | API keys / tokens / branches reviewed? | Status & action taken |
|---|---|---|---|---|
| Render | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Neon | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Cloudflare | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Netlify | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Clerk | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Resend | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| AWS | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| GitHub | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| Google | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| PostHog | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |
| OpenRouter | [ ] Yes / [ ] Action | [ ] Yes | [ ] Yes | |

## C. Findings and remediations
- Finding 1: [Description — no secrets/PII] · Owner: [Role] · Closed: [YYYY-MM-DD]
- Offboarding events since last quarter: [None / count and date verified]

## D. Sign-off
- **Reviewed by (Owner/engineer):** ______________________  Date: __________
- **Approved by (Cornerstone Qualified Individual):** ______________________  Date: __________
```
