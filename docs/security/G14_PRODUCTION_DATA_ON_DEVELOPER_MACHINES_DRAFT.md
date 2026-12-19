# Production Data on Developer Machines (WISP Gap G-14)

**Status:** **DRAFT for Cornerstone's CPA / Qualified Individual and counsel review** (not yet adopted).
**Date:** December 6, 2026.
**Covers:** Rules for Shimizu Technology developer laptops/workstations, local production mirrors (`ops/local-prod/`), temporary audit/verification files (`tmp/`, `/tmp/`), Git repositories, and AI tools or personal workspaces.
**Related docs:** [WISP Platform Security Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) (§3.2, §5 R13, §12 G-14) · [Local Production Copy README](../../ops/local-prod/README.md) · [Staging Environment](../STAGING_ENVIRONMENT.md) · [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md) (§4, Phase 6) · [Key and Credential Procedure (G-3)](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md)

This is an operational security rule, not legal advice. Once Cornerstone's CPA / Qualified Individual and Shimizu Technology's Qualified Individual approve it (and counsel reviews any CSA/DPA alignment), it closes WISP Gap G-14.

---

## 1. Default rule: no production data on developer machines

Day-to-day development, debugging, UI checks, and automated tests must use **synthetic data only** — such as the seeded Harbor Finch demo companies (`demo: true`, `900-01-XXXX` SSNs, `555-01xx` phones; `docs/DEMO_COMPANY_PLAN_2026-11-25.md`, `api/app/services/demo_company/roster.rb`).

Do **not** download production PostgreSQL dumps, bulk employee CSVs, W-2GU/EFW2 files, or real client R2 documents onto a developer laptop unless a documented exception under §3 applies.

---

## 2. Local production-shaped mirror (`ops/local-prod/`)

The repository includes `ops/local-prod/` to run the production Rails code path (`RAILS_ENV=production`, `DEPLOYMENT_ENV=local`) locally for testing (`ops/local-prod/README.md`).

- **Built-in technical isolation (`api/lib/local_deployment.rb`):**
  - Refuses to boot on hosted platforms or CI, refuses any live key (`sk_live_`, `pk_live_`), and refuses remote credentials (`RESEND_API_KEY`, `R2_*`, `BACKUP_S3_*`, `AWS_*`, `OPENROUTER_API_KEY`, `CST_*`, `WORKOS_*`; `api/lib/local_deployment.rb:21-66`).
  - Forces loopback PostgreSQL (`127.0.0.1:55432`) and Redis (`127.0.0.1:56379`), local disk storage (`~/.local/share/cornerstone-local-prod/storage/`), local mail capture (`mail/*.json`, mode `0600`), and a Clerk development instance (`sk_test_`; `ops/local-prod/README.md:16-40`, `api/lib/local_deployment.rb:59-70,180-194`).
  - Rejects `PG*` database routing overrides (`api/lib/local_deployment.rb:125-130`) and blocks outbound network traffic outside loopback and the Clerk development instance (`api/lib/local_deployment.rb:168-176`).
- **Required data rule for `ops/local-prod/`:**
  1. Populate `ops/local-prod/` **only with synthetic seed data** (`db:seed` + `DemoCompany::Seed`, `ops/local-prod/README.md:78-83`). **Never restore a live production database dump or copy real client R2 objects into `ops/local-prod/`.**
  2. When a test genuinely requires production-shaped data (such as the Milestone 3 recovery drill or an authorized staging rehearsal), run it on an **isolated Neon branch** in Neon's encrypted cloud with outbound containment enabled — never dump production Postgres to local disk (`docs/runbooks/RECOVERY_DRILL.md:61`; `docs/STAGING_ENVIRONMENT.md`).
  3. Keep `ops/local-prod/` state files in `~/.local/share/cornerstone-local-prod/` with mode `600` on `secrets.env` and `env/*.env` (`ops/local-prod/README.md:29`), and remove the mirror with `ops/local-prod/down.sh --purge` when no longer needed (`ops/local-prod/README.md:9,50`).

---

## 3. Rules for `tmp/` audit outputs and narrow local exceptions

### 3.1 Counts and digests only (standard practice)

Read-only production checks, rollout verifications, and incident triage scripts must output **non-PII summaries only**: table counts, migration versions, commit SHAs, status booleans, and SHA-256 digests (`docs/runbooks/RECOVERY_DRILL.md:77-83`, [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §10.2). Do not print or write SSNs, EINs, bank routing/account numbers, dates of birth, personal emails, or employee wages to terminal logs or `tmp/` files.

### 3.2 Narrow exception (temporary local inspection of real client data)

If a production bug, tax-filing reconciliation, or authorized recovery check cannot be completed without inspecting a real file or query output locally:

1. **Authorization and record:** Obtain authorization from Cornerstone's Qualified Individual (or operate under a standing incident/support task logged with date, client, purpose, and target deletion time).
2. **Approved storage location:** Write temporary outputs only to an encrypted local disk path outside tracked Git folders (for example, a gitignored `tmp/` or `/tmp/` working folder created with `0700` permissions, never synced to iCloud Drive, personal Google Drive, Dropbox, Desktop/Documents if cloud-synced, or removable USB media). Note that `api/tmp/*` is gitignored (`api/.gitignore:15`), whereas top-level `tmp/` is not broadly ignored unless explicitly untracked — verify `git status` before and after.
3. **Mandatory same-day deletion:** Delete temporary local files (`rm -f`) as soon as the check finishes and **no later than the same day (within 24 hours maximum)**, matching the cleanup steps in `docs/runbooks/RECOVERY_DRILL.md:254`, `docs/rollout/TRACK_B_DEMO_SHAPE_MIGRATION_RUNBOOK.md:231`, and `docs/tax/2027_FINAL_TABLES_DAY_OF.md:202`. Empty Trash if files were moved via Finder, and confirm removal.
4. **Long-term evidence:** Move any evidence that must be retained (such as signed recovery reconciliation manifests or filing receipts) to the private, MFA-protected WISP evidence folder or Cornerstone's restricted accounting archive — never leave it on a developer laptop.

---

## 4. Workstation security and encryption at rest

Every developer machine permitted to connect to production consoles, run read-only production checks, or handle an approved temporary file must maintain:

- **Full-disk encryption at rest:** macOS FileVault (or equivalent full-disk encryption) enabled and verified.
- **Screen lock:** Automatic lock after at most 5 minutes of inactivity, protected by a strong local password / biometric unlock.
- **Patching:** Prompt OS, browser, and local tool security updates.
- **Credential hygiene:** Local secrets/env files set to mode `600`, no production `RAILS_MASTER_KEY` or `SECRET_KEY_BASE` left in `.env` files on disk ([G-3](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md)), and terminal scrollback/shell history kept clear of secret values (read DB passwords from mode-`600` files or stdin, matching `ops/local-prod/README.md:45`).

---

## 5. Never in Git

Production data, client exports, `tmp/` audit outputs, and credentials must **never** be committed to Git — both while the repository is public (moving private before Jan 1, 2027 per WISP Gap G-18) and after it is private:

- `.gitignore` excludes legacy local client paths (`data/mosa-2025/raw/`, `data/mosa-2025/*.md`), `*.pdf` (except `api/lib/assets/form500_template.pdf`), `*.xlsx`, and staging runtime files (`.gitignore:1-15`); `api/.gitignore` excludes `.env*`, `/tmp/*`, `/log/*`, `/storage/*`, and `/config/master.key` (`api/.gitignore:1-33`).
- `.github/scripts/check-operator-artifact-safety.sh` (and `api/spec/security/operator_artifact_safety_spec.rb`) runs in CI to block retired client-data scripts and embedded credential assignments from re-entering the repository.
- Before pushing any commit, review `git status` and `git diff` to confirm zero real client names, SSNs, EINs, emails, wages, screenshots of real data, or secrets are staged.

---

## 6. Never sent to AI tools or personal workspaces without approval

1. **External AI tools prohibited for production PII:** Never paste, upload, or pipe production database rows, employee PII (names, SSNs, DOBs, addresses, bank numbers, pay amounts), client tax filings, QuickBooks/timecard PDFs, or `tmp/` outputs containing real client data into external AI tools — including chat web interfaces, coding assistants, third-party LLM APIs, or unapproved MCP integrations.
2. **Permitted coding-assistant scope:** AI coding assistants working in this repository may access only source code, documentation, synthetic fixtures/demo data, and non-PII counts or schema metadata.
3. **Personal workspaces prohibited:** Never copy production data, client files, or private WISP evidence into personal email accounts, personal notes/vaults, personal cloud drives, personal chat servers, or personal GitHub repositories.
4. **Approved in-app AI boundary:** The only permitted AI processing of real client content is through the explicit, optional staff-only in-app tools via OpenRouter when enabled in production and disclosed in the Privacy Policy (`web/src/pages/legal/PrivacyPolicy.tsx:20-24`; production status tracked in WISP Gap G-12). Any other AI tool or external workspace requires prior written approval from Cornerstone's Qualified Individual, a sub-processor/DPA review (WISP Gap G-4), and any Privacy Policy or IRC § 7216 update counsel advises ([Counsel Review Packet](../legal/M4_COUNSEL_REVIEW_PACKET_2026-12-06.md) A4, §6.1).

---

## 7. Open items for Cornerstone's CPA / Qualified Individual and counsel

1. **Exception retention ceiling:** Confirm whether the 24-hour maximum local retention window for approved diagnostic exceptions (§3.2) matches Cornerstone's expectations and CSA/DPA commitments.
2. **AI and § 7216 boundary:** Confirm with counsel (packet A4, §6.1) whether any additional consent or contractual restriction governs optional in-app OpenRouter tools or future AI workflows.
