# Region move: Singapore to US West (Oregon) — cutover plan

**Status:** Plan only. Nothing in this document has been executed. No production or infrastructure change was made while writing it.
**Approved by Leon:** Dec 11, 2026: move the whole stack to US West (Oregon, `us-west-2`) before any real tax-return data lands.
**Why:** IRS §7216 rules restrict hosting tax return information outside the United States. Tax tables share the Payroll Neon database, so the database, the app servers and every bucket that holds payroll or tax files move together.
**Related docs:** [Write maintenance](WRITE_MAINTENANCE.md) · [Backups and alerts](BACKUPS_AND_ALERTS.md) · [Recovery drill](RECOVERY_DRILL.md) · [Tax storage and malware scanning](TAX_STORAGE_AND_MALWARE_SCANNING.md) · [Staging environment](../STAGING_ENVIRONMENT.md) · local deploy kit `tmp/deploy/README.md` (git-ignored)

> **Privacy rule:** Keep secrets, connection strings, account keys, real names and taxpayer data out of Git, PRs and chat. Commands below read secrets from environment variables or Render. They never print secret values.

How the facts here were gathered (Dec 11, 2026): Render API (GET only) for services, regions, plans, env var **names** and non-secret host values; Netlify CLI `env:list` (names and API hosts only); this repo at `78df1e56d`; vendor docs (linked inline); latency measured from Leon's Mac in Hagåtña. I did not call the Neon or AWS APIs, so the Neon and AWS settings below marked **(confirm)** must be read from the console before executing.

---

## 0. Summary

| Item | Answer |
|---|---|
| Method | New Neon project in `aws-us-west-2`, new Render services in Oregon, new `us-west-2` S3 buckets plus a new GuardDuty plan, a new R2 bucket with a western-North-America location. Neither Neon nor Render can change a region in place. |
| Database copy | `pg_dump -Fc` piped to `pg_restore` from a temporary Oregon runner (`postgres:17` image). Database is about 142 MB (Recovery Drill figure; re-measure at D-7). Expected copy time is 5–10 minutes. |
| Expected downtime | **Full outage of 35–60 min** (Render maintenance page), preceded by **15 min of read-only** (`WRITE_MAINTENANCE`). Book a **2-hour window** on a non-payroll weekend evening. |
| Point of no return | When writes reopen on the Oregon stack (runbook step C13). Before that, rollback takes about 15 minutes and loses no data. |
| Cost delta | About **$0/month** once the move is done. One-time cost under **$25** (overlap days, runner, transfer). |
| Latency from Guam | Each API call gets about **40–100 ms slower** on office fiber (estimate) and about **120–200 ms slower** on Starlink (measured). |
| Must happen first | A prep PR for hard-coded hosts and staging deny-lists (§4.1), Leon's decisions (§8.3), and the staging rehearsal (§9). |

---

## 1. Inventory

Status key: **MUST MOVE** = holds or processes Payroll/Tax data at rest in Singapore; **SHOULD MOVE** = no data at rest but sits in the data path or is region-coupled to something that moves; **STAYS** = already US-hosted, global, or holds no taxpayer data.

| # | Component | Identifier | Current region | Status | Reason |
|---|---|---|---|---|---|
| 1 | Render web (staff API) | `cornerstone-payroll` `srv-d74hd8v5r7bs73ctg8a0`, Standard, 1 instance, pre-deploy `bundle exec rails db:safe_prepare` | Singapore | **MUST MOVE** | Processes all Payroll and Tax data. |
| 2 | Render worker (Solid Queue) | `cornerstone-payroll-background-worker` `srv-d75lj8muk2gs73dbg5og`, Standard, `bundle exec ruby bin/jobs` | Singapore | **MUST MOVE** | Runs jobs over Payroll/Tax data, backups and the GuardDuty scan flow. |
| 3 | Render employee API | `cornerstone-payroll-employee-api` `srv-dc39dufavr4c73eoiavg`, Starter, `APP_PROCESS_ROLE=employee_web` | Singapore | **MUST MOVE** | Serves pay stubs and W-2GU copies to employees. |
| 4 | Render staging web | `cornerstone-payroll-staging` `srv-dbemoodg1s2s7383eea0`, Starter, **suspended** | Singapore | **MUST MOVE** | Runs on a production clone (real PII). |
| 5 | Render staging worker | `cornerstone-payroll-staging-worker` `srv-dbemopdg1s2s7383egog`, 1c-2g, **suspended** | Singapore | **MUST MOVE** | Same as above. |
| 6 | Render Key Value (rate limit) | `cornerstone-payroll-ratelimit` `red-dc39djnavr4c73eohb3g`, Free | Singapore | **MUST MOVE** | `RACK_ATTACK_REDIS_URL` on web and employee API uses its internal hostname. Render's private network does not cross regions ([Render regions](https://render.com/docs/regions)). Holds only rate-limit counters, so it starts empty. |
| 7 | Neon production | project `royal-haze-68941541` "Cornerstone Payroll", endpoint `ep-bold-lab-a17qgpmw` (pooled `-pooler` + direct), PG 17, 7-day restore window | `aws-ap-southeast-1` | **MUST MOVE** | Primary, cache, queue and cable all share one database (`api/config/database.yml`). Payroll and Tax tables both live here. |
| 8 | Neon staging branch | endpoint `ep-summer-bird-a13f6coa` (pooled + direct). Likely a child branch of `royal-haze-68941541` **(confirm)** | `aws-ap-southeast-1` | **MUST MOVE** | Production clone. |
| 9 | S3 Tax documents | `cornerstone-tax-documents-prod-sg1` (`TAX_DOCUMENTS_BUCKET`) | `ap-southeast-1` | **MUST MOVE** | Tax vault and quarantine. |
| 10 | S3 Tax backups | `cornerstone-tax-backups-prod-sg1` (`TAX_BACKUP_S3_BUCKET`), Object Lock GOVERNANCE 30 d | `ap-southeast-1` | **MUST MOVE** | Copies of the Tax vault. |
| 11 | S3 upload scan | `cornerstone-tax-upload-scan-prod-sg1` (`UPLOAD_SCAN_BUCKET`), `scan/` expires after 1 day | `ap-southeast-1` | **MUST MOVE** | Transient copies of Tax uploads. Do not copy contents; new bucket starts empty. |
| 12 | S3 Payroll document backup | `cornerstone-payroll-backups` (`BACKUP_S3_BUCKET`), versioned, Object Lock GOVERNANCE 30 d | `ap-southeast-1` | **MUST MOVE** | The brief's "nightly document backups". Holds copies of R2 Payroll PDFs, including W-2GU and Form 941 filing files. These are employment tax returns that Cornerstone prepares. |
| 13 | GuardDuty Malware Protection for S3 | plan on bucket 11, tagging on, prefix `scan/` | `ap-southeast-1` | **MUST MOVE** | The plan protects one bucket in one region. It must be recreated for the new bucket. |
| 14 | Cloudflare R2 Payroll documents | bucket `cornerstone-payroll` (`R2_BUCKET_NAME`). Staging shares it under a `staging/` write prefix | Location hint **(confirm in Cloudflare → R2 → bucket → Settings)**. Probably APAC, since the bucket was created from Guam. | **MUST MOVE** | Pay stubs, W-2GU and 941 PDFs. See open question Q2 on R2's best-effort location. |
| 15 | Netlify staff site | site `1b8a6258-…` → `payroll.shimizu-technology.com`; `VITE_API_URL` host `cornerstone-payroll.onrender.com`; assisted W-4 edge function | Global CDN | **STAYS** (rebuild) | Static assets only. The bundle bakes in the API host, so it must be rebuilt with the new host. |
| 16 | Netlify employee site | site `bb4a2a1d-…`; `VITE_API_URL` host `cornerstone-payroll-employee-api.onrender.com` | Global CDN | **STAYS** (rebuild) | Same as above. |
| 17 | Tenant subdomains | `<slug>.shimizu-technology.com` are Netlify aliases with Cloudflare DNS-only CNAMEs ([CLIENT_SUBDOMAIN_ACTIVATION.md](../CLIENT_SUBDOMAIN_ACTIVATION.md)) | Global | **STAYS** | They point at Netlify, not Render, so nothing changes. |
| 18 | Clerk production | `clerk.shimizu-technology.com` | US (Clerk has no region choice) | **STAYS** | `CLERK_AUTHORIZED_PARTIES` and `CORS_ORIGINS` list frontend origins, which do not change. |
| 19 | Resend | API keys; webhook → `POST /api/v1/integrations/email_events` on staff web (`RESEND_WEBHOOK_SECRET`) | Account data in US. Sending region is set per domain **(confirm in Resend → Domains)** | **STAYS** (webhook URL changes) | Webhook endpoint must point at the new web host. If the sending region is `ap-northeast-1`, see Q5. |
| 20 | Sentry | `SENTRY_DSN` / `VITE_SENTRY_DSN` not set on any service or site | n/a (off) | **STAYS** | Not live. When it is turned on, create the org in the **US** region; Sentry cannot change region later. |
| 21 | PostHog | `VITE_PUBLIC_POSTHOG_HOST` = `us.i.posthog.com` | US Cloud | **STAYS** | Already US. |
| 22 | Route 53 health checks + CloudWatch alarms + SNS | checks on `GET /health/dependencies` for staff web and employee API ([BACKUPS_AND_ALERTS.md](BACKUPS_AND_ALERTS.md) §1B) | Global checkers; alarms in `us-east-1` | **STAYS** (retarget) | Change each check's host to the new Render hostnames. |
| 23 | Cloudflare DNS | `shimizu-technology.com` zone | Global | **STAYS** | Only changes if Leon chooses custom API domains (Q4). |
| 24 | AIRE production (`aire-services`, `srv-d76a676dqaus73csasm0`, its own Neon `ap-southeast-1`) | `CORNERSTONE_PAYROLL_EVENTS_URL` host `cornerstone-payroll.onrender.com` | Singapore | **STAYS** (env change) | Different app and data owner. Its link to Payroll must be repointed. Its own region is a separate decision. |
| 25 | Legacy Cornerstone Tax app (`cornerstone-tax`, `srv-d5nle894tr6s73da0450`) | `PAYROLL_API_BASE_URL` host `cornerstone-payroll.onrender.com`; own Neon `ap-southeast-2`; S3 `cornerstone-accounting-documents` in `ap-southeast-2` | Singapore (Render), Sydney (DB, S3) | **STAYS** for this plan (env change). See Q1. | It may hold client tax documents in Sydney. That falls outside this repo but inside the same §7216 concern. |
| 26 | OpenRouter (AI) | `OPENROUTER_API_KEY` on the worker | Vendor (US) | **STAYS** | Not hosting. Sending tax data to it is a separate §7216 disclosure question (Q7). |
| 27 | WorkOS | `WORKOS_*` set; redirect URI is `localhost` | n/a | **STAYS** | Appears unused. Copy as-is. |
| 28 | GitHub / GitHub Actions | repo, CI | US | **STAYS** | Code only. |

## 2. Target

### 2.1 Target per component

| # | Target | How it gets created |
|---|---|---|
| 1–3 | Render Oregon: `cornerstone-payroll-usw` (Standard), `cornerstone-payroll-usw-worker` (Standard), `cornerstone-payroll-usw-employee-api` (Starter). Same build, start and pre-deploy commands, `rootDir: api`, health check `/up`, auto-deploy **off**. Expected hostnames are `cornerstone-payroll-usw.onrender.com` and `cornerstone-payroll-usw-employee-api.onrender.com`; Render adds a suffix if a name is taken, so record the real ones. | Render cannot change a service's region ([render.com/docs/regions](https://render.com/docs/regions)), so these are new services. Create them in the dashboard (New → Web Service / Background Worker → Region **Oregon**) or with the Render API. Copy env with the script in §2.3. Deploy the same SHA that production runs. Web starts with `WRITE_MAINTENANCE=true`. The worker starts **suspended** with the guarded start command from [WRITE_MAINTENANCE.md](WRITE_MAINTENANCE.md). |
| 4–5 | Render Oregon staging pair `cornerstone-payroll-staging-usw` (Starter) and `-worker`, kept suspended between uses. | Created during the rehearsal (§9). Delete the Singapore pair afterwards. |
| 6 | Render Key Value Oregon `cornerstone-payroll-usw-ratelimit` (Free) | New instance. Copy its **internal** URL into `RACK_ATTACK_REDIS_URL` on the new web and employee API. |
| 7 | Neon project **"Cornerstone Payroll (us-west-2)"**, region `aws-us-west-2`, PG 17, history retention 7 days. Owner role and database name **identical** to production's. Same compute sizing and scale-to-zero setting as `royal-haze` **(confirm)**. Logical replication stays off. | Neon cannot change a project's region ([neon.com/docs/introduction/regions](https://neon.com/docs/introduction/regions)); create a project and migrate ([region migration](https://neon.com/docs/import/region-migration)). API call below. Then run the `payroll_app` role step in §3.1. |
| 8 | Staging becomes a child branch of the new production project, plus its own endpoint. | After cutover, follow the clone procedure in [STAGING_ENVIRONMENT.md](../STAGING_ENVIRONMENT.md) against the new project. |
| 9–12 | `cornerstone-tax-documents-prod-usw2`, `cornerstone-tax-backups-prod-usw2`, `cornerstone-tax-upload-scan-prod-usw2`, `cornerstone-payroll-backups-usw2`, all in `us-west-2`. Same posture as today (table below). | AWS CLI below. Copy any bucket policy from the old bucket with the ARNs swapped (`aws s3api get-bucket-policy --bucket <old>`). |
| 13 | GuardDuty Malware Protection plan in `us-west-2` on `cornerstone-tax-upload-scan-prod-usw2`, prefix `scan/`, tagging on | New IAM service role from the AWS console template (its EventBridge permissions are region-specific), then `create-malware-protection-plan`. Confirm Malware Protection for S3 is offered in `us-west-2` in the console before creating buckets. |
| 14 | R2 bucket `cornerstone-payroll-wnam` with location hint `wnam` (western North America) | `npx wrangler r2 bucket create cornerstone-payroll-wnam --location wnam`. Add the bucket to the existing R2 API token's bucket scope, so access keys do not change. See Q2 for the S3 alternative. |
| 15–16 | Same Netlify sites, rebuilt with the new `VITE_API_URL` | Netlify env change plus a pre-built deploy (§4, step C10). |
| 22 | Same Route 53 checks with new hosts | `aws route53 update-health-check` (step C12). |

Neon project creation (fill the two names from production's `MIGRATION_DATABASE_URL` user and database; do not paste the URL):

```bash
curl -sS -X POST https://console.neon.tech/api/v2/projects \
  -H "Authorization: Bearer $NEON_API_KEY" -H 'Content-Type: application/json' \
  -d '{"project":{"name":"Cornerstone Payroll (us-west-2)","region_id":"aws-us-west-2","pg_version":17,
       "history_retention_seconds":604800,
       "branch":{"name":"main","role_name":"<PROD_OWNER_ROLE>","database_name":"<PROD_DB_NAME>"}}}' \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);p=d["project"];print(p["id"],p["region_id"],p["pg_version"]);[print(e["host"]) for e in d["endpoints"]]'
```

The owner role name must match production's. `pg_dump` writes `ALTER DEFAULT PRIVILEGES FOR ROLE <owner>` and the SECURITY DEFINER functions belong to the owner.

S3 buckets. Run these with an admin profile. The `prod-usw2` names follow the existing `-prod-sg1` pattern.

```bash
R=us-west-2
for B in cornerstone-tax-documents-prod-usw2 cornerstone-tax-upload-scan-prod-usw2; do
  aws s3api create-bucket --bucket $B --region $R --create-bucket-configuration LocationConstraint=$R
done
for B in cornerstone-tax-backups-prod-usw2 cornerstone-payroll-backups-usw2; do
  aws s3api create-bucket --bucket $B --region $R --create-bucket-configuration LocationConstraint=$R --object-lock-enabled-for-bucket
  aws s3api put-object-lock-configuration --bucket $B --region $R --object-lock-configuration \
    '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"GOVERNANCE","Days":30}}}'
done
for B in cornerstone-tax-documents-prod-usw2 cornerstone-tax-backups-prod-usw2 cornerstone-tax-upload-scan-prod-usw2 cornerstone-payroll-backups-usw2; do
  aws s3api put-public-access-block --bucket $B --region $R --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket $B --region $R --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
done
aws s3api put-bucket-versioning --bucket cornerstone-tax-documents-prod-usw2 --region $R --versioning-configuration Status=Enabled
aws s3api put-bucket-lifecycle-configuration --bucket cornerstone-tax-upload-scan-prod-usw2 --region $R --lifecycle-configuration \
  '{"Rules":[{"ID":"expire-scan","Status":"Enabled","Filter":{"Prefix":"scan/"},"Expiration":{"Days":1}}]}'
# GuardDuty (role ARN from the console's guided role step for this bucket and region)
aws guardduty create-malware-protection-plan --region $R --role "$GD_ROLE_ARN" \
  --protected-resource '{"S3Bucket":{"BucketName":"cornerstone-tax-upload-scan-prod-usw2","ObjectPrefixes":["scan/"]}}' \
  --actions '{"Tagging":{"Status":"ENABLED"}}'
```

Posture check, which must match the old bucket for every row:

```bash
for B in <old> <new>; do echo "== $B"; aws s3api get-bucket-location --bucket $B
  aws s3api get-public-access-block --bucket $B; aws s3api get-bucket-encryption --bucket $B
  aws s3api get-bucket-versioning --bucket $B; aws s3api get-object-lock-configuration --bucket $B 2>&1 | tail -3
  aws s3api get-bucket-lifecycle-configuration --bucket $B 2>&1 | tail -3; done
aws guardduty list-malware-protection-plans --region us-west-2   # status ACTIVE
```

### 2.2 IAM changes

Plan: keep the same IAM users and access keys, so no Render secret changes for AWS. Change only the policy `Resource` ARNs, in two stages.

| Principal | Stage 1 (before the pre-copy) | Stage 2 (decommission, D+14) |
|---|---|---|
| `cornerstone-tax-storage` (User 1) | Add `arn:aws:s3:::cornerstone-tax-documents-prod-usw2/tax_quarantine/*`, `…/tax_vault/*` and the bucket ARN for `s3:ListBucket`, **alongside** the `-sg1` ARNs | Remove the `-sg1` ARNs |
| `cornerstone-tax-backup` (User 2) | Add `cornerstone-tax-backups-prod-usw2/tax_vault/*` plus the bucket ARN | Remove `-sg1` |
| `cornerstone-tax-scanner` (User 3) | Add `cornerstone-tax-upload-scan-prod-usw2/scan/*` plus the bucket ARN | Remove `-sg1` |
| Payroll backup user (`BACKUP_S3_*`) | Add `cornerstone-payroll-backups-usw2` and `…/*` for List, Get, Put (still no Delete) | Remove the old bucket |
| GuardDuty service role | New role for the `us-west-2` plan (console template) | Delete the `ap-southeast-1` plan and its role |
| **New, temporary** `cornerstone-region-move` user (copy runner) | Read on the four old buckets (`s3:ListBucket`, `s3:ListBucketVersions`, `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectTagging`, `s3:GetObjectRetention`). Write on the four new buckets (`s3:PutObject`, `s3:PutObjectTagging`, `s3:ListBucket`, `s3:ListBucketVersions`, `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectRetention`). No Delete, no BypassGovernanceRetention. | Delete the user and its keys |

The production bucket-separation check (`fails closed if any two share a name`) still passes because each new bucket has a distinct name.

### 2.3 Env var changes per service

Copy every variable from the old service to its Oregon twin, then apply only the overrides below. Use a small script that GETs `/v1/services/<old>/env-vars` and PUTs `/v1/services/<new>/env-vars` with the override map. It prints keys only, never values. Values for overrides come from Neon, Render and the bucket names above.

| Variable | New web `-usw` | New worker `-usw-worker` | New employee API | New value |
|---|---|---|---|---|
| `DATABASE_URL` | ✔ | ✔ | ✔ | new project **pooled** host `ep-<new>-pooler.us-west-2.aws.neon.tech`, same owner role |
| `MIGRATION_DATABASE_URL` | ✔ | (not set today; leave unset) | (not set today) | new **direct** host, owner role |
| `RLS_DATABASE_URL` | ✔ | ✔ | ✔ | new **direct** host, `payroll_app`, **new password** |
| `RACK_ATTACK_REDIS_URL` | ✔ | – | ✔ | internal URL of the Oregon Key Value |
| `EMPLOYEE_API_URL` | ✔ | ✔ | – | `https://<new employee API host>` |
| `R2_BUCKET_NAME` | ✔ | ✔ | ✔ | `cornerstone-payroll-wnam` (R2_ENDPOINT and keys unchanged) |
| `BACKUP_S3_BUCKET` / `BACKUP_S3_REGION` | ✔ | ✔ | – | `cornerstone-payroll-backups-usw2` / `us-west-2` |
| `TAX_DOCUMENTS_BUCKET` / `TAX_STORAGE_REGION` | ✔ | ✔ | – | `cornerstone-tax-documents-prod-usw2` / `us-west-2` |
| `TAX_BACKUP_S3_BUCKET` / `TAX_BACKUP_S3_REGION` | ✔ | ✔ | – | `cornerstone-tax-backups-prod-usw2` / `us-west-2` |
| `UPLOAD_SCAN_BUCKET` / `UPLOAD_SCAN_REGION` | ✔ | ✔ | – | `cornerstone-tax-upload-scan-prod-usw2` / `us-west-2` |
| `WRITE_MAINTENANCE` | `true` at creation, removed at step C13 | – | `true` at creation, removed at C13 | |

Unchanged and copied verbatim: `RAILS_MASTER_KEY` and `SECRET_KEY_BASE`, which must match so encrypted columns and `TaxIdDigest`/`FilingFileDigest` keep working. Also `CLERK_*`, `RESEND_*`, `R2_ACCESS_KEY_ID`/`R2_SECRET_ACCESS_KEY`/`R2_ENDPOINT`/`R2_ACCOUNT_ID`, all `*_SECRET`, `CORS_ORIGINS`, `FRONTEND_URL`, `TAX_STAFF_*`, `TIME_TRACKING_ALLOWED_HOSTS`, `CORNERSTONE_TAX_API_URL`, `RLS_CONTEXT_GUARD_MODE=raise`, `RLS_EXPECT_ENFORCED=true`, `DEPLOYMENT_ENV=production`, `APP_PROCESS_ROLE`, the `USE_SOLID_*` flags, `DB_*`, `WEB_CONCURRENCY` and `RAILS_MAX_THREADS`.

Other services and sites:

| Where | Variable | Change |
|---|---|---|
| Netlify staff site `1b8a6258-…` | `VITE_API_URL` | `https://<new web host>/api/v1` (step C10) |
| Netlify employee site `bb4a2a1d-…` | `VITE_API_URL` | `https://<new employee API host>/api/v1` (step C10) |
| `aire-services` (`srv-d76a676dqaus73csasm0`) | `CORNERSTONE_PAYROLL_EVENTS_URL` | same path, new web host (step C11) |
| `cornerstone-tax` (`srv-d5nle894tr6s73da0450`) | `PAYROLL_API_BASE_URL` | new web host (step C11) |
| Staging pair (both services; these lists **deny** staging from touching production) | `PRODUCTION_DATABASE_HOSTS` | **add** the new prod pooled and direct hosts and keep the old ones until decommission. Do this **before** any staging service starts again. |
| Staging pair | `PRODUCTION_INTEGRATION_HOSTS` | **add** the two new `-usw` hosts |
| Staging pair | `PRODUCTION_STORAGE_BUCKET`, `STAGING_STORAGE_BUCKET`, `R2_BUCKET_NAME` | `cornerstone-payroll-wnam` once R2 moves |
| Staging pair | `STAGING_DATABASE_HOSTS`, `DATABASE_URL`, `MIGRATION_DATABASE_URL` | new staging branch hosts (§9) |

---

## 3. Data move

### 3.1 Postgres

**Method: `pg_dump | pg_restore`, not logical replication.**

- Size: about 142 MB (Recovery Drill figure). Re-measure at D-7 with a read-only query through the existing deploy-check SSH path: `select pg_size_pretty(pg_database_size(current_database()))`. At this size a full copy takes minutes.
- Logical replication would need `wal_level=logical` on the source. That setting cannot be reverted and restarts every compute in the project ([Neon docs](https://neon.com/docs/guides/logical-replication-neon-to-neon)). Logical replication also does not copy DDL, sequence values or roles. Use it only if the database grows past about 5 GB before the move.
- Neon's Import Data Assistant (recommended under 10 GB) is the fallback if the runner below fails.

**Where it runs:** a temporary Render Background Worker in **Oregon**, `cornerstone-region-move-runner`, from Docker image `postgres:17` with start command `sleep infinity`. It has SSH access and env vars `SRC_DIRECT_URL` (old direct owner URL), `DST_DIRECT_URL` (new direct owner URL) and the copy-user AWS keys. The `postgres:17` image guarantees `pg_dump` ≥ the server version, whereas the Ruby native runtime's client version is unknown. Data streams through a pipe and is never written to disk, which follows Recovery Drill rule 3 (no PII on local disk). Delete the runner after cutover.

**Steps** (run in the runner shell):

```bash
# 0. Confirm targets: print host, database and user only (never the URL)
for U in "$SRC_DIRECT_URL" "$DST_DIRECT_URL"; do psql "$U" -Atc "select current_database(), current_user, version()"; done
python3 -c 'import os,urllib.parse as u;[print(k,u.urlparse(os.environ[k]).hostname) for k in ("SRC_DIRECT_URL","DST_DIRECT_URL")]'
#    SRC host must contain ep-bold-lab-a17qgpmw.ap-southeast-1; DST host must be the new us-west-2 endpoint.
pg_dump --version   # must be 17.x

# 1. Runtime role on the target (cluster-level, created once; set a NEW password at the prompt)
psql "$DST_DIRECT_URL" -v ON_ERROR_STOP=1 -c "CREATE ROLE payroll_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS" -c "\password payroll_app"
#    Only CREATE ROLE here. The GRANT/REVOKE lines of api/db/rls_runtime_role.sql come over from the dump's ACLs exactly.

# 2. Copy (source must be write-frozen first for the final run; see step C6)
time (pg_dump -Fc --no-subscriptions --no-publications -d "$SRC_DIRECT_URL" \
  | pg_restore --exit-on-error --no-owner --role=<PROD_OWNER_ROLE> -d "$DST_DIRECT_URL")
```

How each item survives the copy:

| Item | How it survives |
|---|---|
| Tables, data, indexes, constraints, triggers (incl. the append-only triggers on `audit_logs`) | in the dump |
| RLS: `ENABLE`/`FORCE ROW LEVEL SECURITY` and every `CREATE POLICY` | in the dump (pg_dump emits both) |
| `payroll_app` grants, revokes and default privileges | ACL entries in the dump. `payroll_app` must exist first (step 1), or `--exit-on-error` stops the restore. |
| SECURITY DEFINER functions (`payroll_employee_login_link_decision`, `tax_audit_log_append`, …) | Restored as owned by the owner role. `--no-owner` with the same role name gives identical ownership. |
| Sequences | `setval` is in the dump. Verified below. |
| Extensions | `btree_gist` and `plpgsql` (`api/db/schema.rb`). Neon supports both. Verified below. |
| Role attributes and passwords | Not in `pg_dump`. Step 1 recreates `payroll_app` with `NOBYPASSRLS` and a new password, which goes into `RLS_DATABASE_URL`. |
| Encrypted columns | Ciphertext copies byte for byte and decrypts with the same `RAILS_MASTER_KEY`. |

**Dry run at D-3:** restore today's production into the new project, run all verification below and record times. Before the final copy, drop and recreate the target database with the Neon API (`DELETE` then `POST /projects/{id}/branches/{branch}/databases` with the same name and owner). `payroll_app` survives because roles are cluster-level.

### 3.2 Verification

Save as `region_move_fingerprint.sql`. Run it on **both** databases from the runner as the owner, then `diff` the two outputs. It prints table names, counts and hashes only, with no row data.

```sql
\set ON_ERROR_STOP on
begin read only;
set local timezone = 'UTC'; set local extra_float_digits = 3;
-- 1. Per-table row count + order-independent content hash (all schemas the app owns)
select format('row %s.%s count=%s md5=%s', n.nspname, c.relname,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text,
  (xpath('/row/h/text()', query_to_xml(format('select md5(coalesce(string_agg(md5(t::text), '''' order by md5(t::text)), '''')) as h from %I.%I t', n.nspname, c.relname), false, true, '')))[1]::text)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('r','p') and n.nspname = 'public' order by 1;
-- 2. Sequences
select format('seq %s last=%s called=%s', schemaname||'.'||sequencename, last_value, last_value is not null) from pg_sequences where schemaname='public' order by 1;
-- 3. RLS flags per table
select format('rls %s enabled=%s forced=%s', relname, relrowsecurity, relforcerowsecurity) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and relkind in ('r','p') order by 1;
-- 4. Policies
select format('policy %s.%s cmd=%s roles=%s md5=%s', tablename, policyname, cmd, roles, md5(coalesce(qual,'')||'|'||coalesce(with_check,''))) from pg_policies where schemaname='public' order by 1;
-- 5. Table, function and default ACLs, plus SECURITY DEFINER flags
select format('acl %s %s', relname, relacl) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and relkind in ('r','p','S','v','m') order by 1;
select format('fn %s secdef=%s owner=%s acl=%s', p.oid::regprocedure, prosecdef, pg_get_userbyid(proowner), proacl) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' order by 1;
select format('defacl %s %s %s', pg_get_userbyid(defaclrole), defaclobjtype, defaclacl) from pg_default_acl order by 1;
-- 6. Runtime role, extensions, triggers, invalid indexes, migrations
select format('role %s super=%s bypassrls=%s login=%s', rolname, rolsuper, rolbypassrls, rolcanlogin) from pg_roles where rolname='payroll_app';
select format('ext %s %s', extname, extversion) from pg_extension order by 1;
select format('trigger %s.%s enabled=%s', tgrelid::regclass, tgname, tgenabled) from pg_trigger where not tgisinternal order by 1;
select 'invalid_idx=' || count(*) filter (where not indisvalid) from pg_index;
select 'migrations=' || count(*) || ' max=' || max(version) from schema_migrations;
rollback;
```

```bash
psql "$SRC_DIRECT_URL" -At -f region_move_fingerprint.sql > /tmp/fp_src.txt
psql "$DST_DIRECT_URL" -At -f region_move_fingerprint.sql > /tmp/fp_dst.txt
diff /tmp/fp_src.txt /tmp/fp_dst.txt && echo FINGERPRINT_MATCH
wc -l /tmp/fp_src.txt; rm -f /tmp/fp_src.txt /tmp/fp_dst.txt
```

Pass requires `FINGERPRINT_MATCH` with **no exceptions**. `solid_cache_entries` and `solid_queue_*` match too, because the source is frozen and the worker is suspended before the dump. The files hold only names and hashes and are deleted after the diff.

Then run the app-level checks on the new web shell. They are the same checks the deploy job runs:

```bash
D=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll/tmp/deploy
ssh -o BatchMode=yes <NEW_WEB_SRV_ID>@ssh.oregon.render.com 'bash -s' < $D/postcheck.sh
```

Expect `rls:status` `enforced_tables` = **EXPECT_RLS**. That value is `RLS_PROTECTED_TABLES + RLS_PARENT_PROTECTED_TABLES` at the deployed SHA, which was 251 at `78df1e56d`; recompute it with `cd api && ruby -e 'require "./lib/rls_tables"; puts RlsTables::RLS_PROTECTED_TABLES.size + RlsTables::RLS_PARENT_PROTECTED_TABLES.size'`. Also expect `not_enforced: []`, kill switch false, `production:readiness` with no new FAIL (FAIL only on 2027 tables, same as today), `db:integrity` passing, `invalid_idx=0`, the same `latest_migrations`, and `open_switches=none`. Then run `bundle exec rails runner 'puts EncryptedDataReadiness.verify!'`, which must print `true`.

### 3.3 S3 and R2

All copies run from the Oregon runner with the temporary `cornerstone-region-move` keys. Copy in bulk at D-3, then copy the delta during the freeze (C7).

**Tax documents** (`-sg1` to `-usw2`, current versions; `tax_vault/` and `tax_quarantine/`):

```bash
aws s3 sync s3://cornerstone-tax-documents-prod-sg1 s3://cornerstone-tax-documents-prod-usw2 \
  --source-region ap-southeast-1 --region us-west-2 --checksum-algorithm SHA256
```

**Backup buckets** (Tax backups and Payroll backups). Copy **every version, oldest first**, so the version history (pre-overwrite and deleted-primary copies) survives in order. A short script lists versions, asserts there are no delete markers, sorts by `LastModified` and copies each one:

```bash
aws s3api list-object-versions --bucket $OLD --region ap-southeast-1 --output json > /tmp/v.json   # keys only; deleted at the end
python3 - "$OLD" "$NEW" <<'PY'
import json,subprocess,sys
old,new=sys.argv[1:]; d=json.load(open('/tmp/v.json'))
assert not d.get('DeleteMarkers'), 'delete markers present: stop and review'
for v in sorted(d.get('Versions',[]), key=lambda v: v['LastModified']):
    subprocess.run(['aws','s3api','copy-object','--region','us-west-2','--bucket',new,'--key',v['Key'],
        '--copy-source',f"{old}/{v['Key']}?versionId={v['VersionId']}",'--metadata-directive','COPY',
        '--checksum-algorithm','SHA256'],check=True,stdout=subprocess.DEVNULL)
print('copied',len(d.get('Versions',[])))
PY
rm -f /tmp/v.json
```

`--metadata-directive COPY` keeps the `sha256` user metadata that the Tax backup job checks with `HeadObject`, so the next nightly run skips these objects instead of copying them again.

**Upload scan bucket:** do not copy. It holds only transient `scan/` copies.

**R2** (`cornerstone-payroll` to `cornerstone-payroll-wnam`), using rclone with two R2 remotes:

```bash
rclone copy r2:cornerstone-payroll r2:cornerstone-payroll-wnam --checksum --transfers 16
rclone check r2:cornerstone-payroll r2:cornerstone-payroll-wnam --download --one-way   # byte compare, ~136 MiB
```

**Checksum verification** for each S3 pair. Compare key, size and SHA-256 by streaming each object to `shasum` (no files on disk). The total is under 1 GB.

```bash
for K in $(aws s3api list-objects-v2 --bucket $OLD --region ap-southeast-1 --query 'Contents[].Key' --output text); do
  a=$(aws s3 cp "s3://$OLD/$K" - --region ap-southeast-1 | shasum -a 256 | cut -c1-64)
  b=$(aws s3 cp "s3://$NEW/$K" - --region us-west-2 | shasum -a 256 | cut -c1-64)
  [ "$a" = "$b" ] || echo "MISMATCH $K"
done; echo checked
# versions: per key, compare the version count on both sides
```

For the backup buckets, also compare the number of versions per key on both sides.

**Object Lock must hold on the new backup buckets.** A copy is a new object, so it gets the bucket's default retention: GOVERNANCE, 30 days from the copy date. That date is the same as or later than the original's retain-until date, so protection never shortens. Check every version:

```bash
aws s3api list-object-versions --bucket $NEW --region us-west-2 --query 'Versions[].[Key,VersionId]' --output text |
while read K V; do aws s3api get-object-retention --bucket $NEW --key "$K" --version-id "$V" --region us-west-2 \
  --query 'Retention.[Mode,RetainUntilDate]' --output text; done | awk '$1!="GOVERNANCE"{bad++} END{print "non_governance="bad+0}'
```

Pass: `non_governance=0`. Also spot-check that each new `RetainUntilDate` ≥ the old version's.

---

## 4. Cutover runbook

### 4.1 Before the window

| When | Step |
|---|---|
| D-14 | **Leon's decisions** in §8.3. |
| D-14 | **Prep PR** (code, merged and deployed through the normal `deploy_and_record.sh` flow before any Oregon service exists). Changes: add the new hosts to `StagingOutboundPolicy::KNOWN_PRODUCTION_HOSTS` (`api/lib/staging_outbound_policy.rb:20`) and to `EmployeeEmails::Brand::HOSTED_API_HOSTS` (`api/app/services/employee_emails/brand.rb:30`), or email logos fall back to initials. Point `DEFAULT_STAFF_API_ORIGIN` (`web/scripts/finalize-surface-dist.mjs:13`) and the report-only CSP in `web/public/_headers` at the new host while keeping the old one, and set `region: oregon` in `ops/render/employee-web.render.yaml`. Fix the probe base URL in `WRITE_MAINTENANCE.md`, which says `cornerstone-payroll-api.onrender.com` while the real host is `cornerstone-payroll.onrender.com`. |
| D-14 | **Privacy policy PR, user-facing, merged at cutover:** `web/src/pages/legal/PrivacyPolicy.tsx` says the servers and database are in Singapore. Change it to the United States (Oregon), and update `docs/legal` and `docs/security` drafts that name Singapore. The release note goes to Leon. |
| D-10 | Create the Neon project, the Oregon Key Value, the S3 buckets, the GuardDuty plan, the R2 bucket and the IAM stage 1 changes (§2). Add the new prod hosts to the **staging** deny-lists (§2.3). |
| D-7 | **Staging rehearsal** end to end (§9). Measure latency from the Cornerstone office. |
| D-3 | Create the runner and the three Oregon prod services (web and employee API with `WRITE_MAINTENANCE=true`, worker suspended with the guarded start command). Run the dry-run restore with verification (§3.1–3.2) and record the timings. Bulk-copy S3 and R2 (§3.3) and verify checksums. |
| D-2 | Tell Cornerstone staff and live clients (MoSa's, JMC, AIRE) the window. Confirm no payday, deposit or filing deadline within 48 h after it. Pick a Saturday 18:00–20:00 ChST: after the business day and well before the 03:15–03:45 ChST nightly jobs. |
| D-1 | Pre-build both Netlify sites against the new API hosts (C10 script, build half only) and record the current production deploy IDs for rollback. |

### 4.2 The window (every step names its owner: **L** = Leon at the keyboard, **V** = an independent verifier, Benjo or Mark)

Set once in the operator shell:

```bash
D=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll/tmp/deploy
OLD_WEB=srv-d74hd8v5r7bs73ctg8a0 OLD_WORKER=srv-d75lj8muk2gs73dbg5og OLD_EMP=srv-dc39dufavr4c73eoiavg
NEW_WEB=<srv-…> NEW_WORKER=<srv-…> NEW_EMP=<srv-…>
NEW_WEB_HOST=<cornerstone-payroll-usw.onrender.com> NEW_EMP_HOST=<…-employee-api.onrender.com>
RAPI() { curl -sS -H "Authorization: Bearer $RENDER_API_KEY" -H 'Content-Type: application/json' "$@"; }
```

**C1. Quiet gate (L), T-20.** This is the same gate `deploy_and_record.sh` uses: no claimed jobs and no staff audit activity in the last 2 hours.

```bash
Q=$(ssh -o BatchMode=yes $OLD_WEB@ssh.singapore.render.com 'bash -s' < $D/deploycheck.sh 2>&1)
RUN=$(echo "$Q" | grep -oE "jobs_running=[0-9]+" | cut -d= -f2); LAST=$(echo "$Q" | grep -oE "last_audit_guam=.*" | cut -d= -f2)
LAST_EPOCH=$(TZ=Pacific/Guam /bin/date -j -f "%Y-%m-%d %H:%M" "$(TZ=Pacific/Guam date +%Y)-$LAST" +%s 2>/dev/null || echo PARSE_FAIL)
echo "jobs_running=$RUN last_staff_activity=$LAST"; echo "$Q" | grep inflight_by_company
[ "$RUN" = 0 ] && [[ "$LAST_EPOCH" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - LAST_EPOCH )) -ge 7200 ] && echo GATE_PASS || echo GATE_FAIL
```

`GATE_FAIL` stops the window. Overriding needs Leon's written reason, as with `QUIET_OVERRIDE_REASON`. Record `inflight_by_company` (draft, calculated or approved pay periods) in the cutover log.

**C2. Read-only phase (L), T-15.** Follow [WRITE_MAINTENANCE.md](WRITE_MAINTENANCE.md) steps 1–2 on the **old** web and employee API (`WRITE_MAINTENANCE=true`, message "Moving to a new server. Back by <time> ChST."), then Save and deploy. Suspend the old worker:

```bash
RAPI -X POST https://api.render.com/v1/services/$OLD_WORKER/suspend
```

Probe until every POST returns `503` with `"code":"write_maintenance"`:

```bash
for h in cornerstone-payroll.onrender.com cornerstone-payroll-employee-api.onrender.com; do
  for i in 1 2 3; do curl -s -o /dev/null -w "$h %{http_code}\n" -X POST -H 'Connection: close' -H 'Content-Type: application/json' -d '{}' https://$h/api/v1/admin/departments; done; done
```

**C3. Drain (L).** Re-run the deploy check until `jobs_running=0` and `jobs_ready` stops changing. Wait at least 60 s after the last replacement instance is live.

**C4. Full stop, T0 (L).** Reads also write metadata (sign-in activity, access logs; see WRITE_MAINTENANCE "Scope"), so the final copy needs a hard stop. Turn on Render's maintenance page for the old web and employee API. It takes effect at once and needs no deploy:

```bash
for s in $OLD_WEB $OLD_EMP; do RAPI -X PATCH https://api.render.com/v1/services/$s -d '{"serviceDetails":{"maintenanceMode":{"enabled":true}}}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["serviceDetails"]["maintenanceMode"])'; done
curl -s -o /dev/null -w "%{http_code}\n" https://cornerstone-payroll.onrender.com/up   # expect 503 maintenance page
```

**The full outage starts here.** Record T0 in UTC and ChST.

**C5. Lock the old database (L, in the runner).** This guards against split-brain writes from any surviving connection:

```bash
psql "$SRC_DIRECT_URL" -c "ALTER DATABASE <PROD_DB_NAME> SET default_transaction_read_only = on" \
  -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid()"
psql "$SRC_DIRECT_URL" -Atc "show default_transaction_read_only"   # on (new session)
```

**C6. Final database copy (L, runner).** Recreate the target database (§3.1 dry-run note), then run §3.1 step 2. The `pg_dump` session reads normally under `default_transaction_read_only`. Target time: 5–10 min.

**C7. Final object delta (L, runner).** Re-run the Tax documents `aws s3 sync` and the R2 `rclone copy`. Re-run the version copy for the two backup buckets limited to versions newer than the D-3 run. Run the checksum loop on the delta only. Target time: 2–5 min.

**C8. Verify (L runs, V reads):** §3.2 fingerprint `diff` → `FINGERPRINT_MATCH`. Then restart the new web and employee API so their pools reconnect to the restored database:

```bash
for s in $NEW_WEB $NEW_EMP; do RAPI -X POST https://api.render.com/v1/services/$s/restart; done
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'bash -s' < $D/postcheck.sh   # rls = EXPECT_RLS, not_enforced [], integrity ok, invalid_idx=0, open_switches=none
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'cd /opt/render/project/src/api && bundle exec rails runner "puts EncryptedDataReadiness.verify!" && bundle exec rails operations:tax_document_backup:readiness'
```

V independently checks one committed pay period's item count and gross/net totals against the C1 pre-freeze values, through a read-only session on the new database. Any mismatch stops the window and triggers rollback R1.

**C9. Start the new worker (L).** Set its guarded start command to the deployed SHA ([WRITE_MAINTENANCE.md](WRITE_MAINTENANCE.md) step 6), resume it (`RAPI -X POST …/$NEW_WORKER/resume`), then check:

```bash
curl -s https://$NEW_WEB_HOST/health/dependencies   # 200 and "status":"ok" once the worker heartbeats
```

Only one worker may run at a time, so recurring Solid Queue tasks never run twice. The old worker stays suspended.

**C10. Switch the frontends (L).** Set `VITE_API_URL` on both Netlify sites, then publish the D-1 pre-builds. The build half (D-1) reuses the site1 build steps and the site2 block of `deploy.sh`, with two differences: the API URL env var is the new one, and the dist folders are copied to `$D/region-move/site1-dist` and `site2-dist`, plus the site1 `.netlify/edge-functions-dist`. The publish half:

```bash
cd $D/region-move/site1   # holds web/dist + .netlify edge bundle from the D-1 build
NETLIFY_SITE_ID=1b8a6258-1c42-4257-aed5-84616b44b504 npx -y netlify-cli@27.16.2 deploy --prod --no-build --dir web/dist --json | python3 -c 'import json,sys;print("site1",json.load(sys.stdin).get("deploy_id"))'
cd $D/region-move/site2
NETLIFY_SITE_ID=bb4a2a1d-92cd-41e4-a3ce-a79649e9b9b2 npx -y netlify-cli@27.16.2 deploy --prod --no-build --dir web/dist --json | python3 -c 'import json,sys;print("site2",json.load(sys.stdin).get("deploy_id"))'
```

If the env var was changed since the D-1 build, rebuild first. A build-time env mismatch breaks the bundle. Check the live bundle: fetch `/assets/index-*.js` on `payroll.shimizu-technology.com`, find the entry chunk and grep it for `$NEW_WEB_HOST` (per `tmp/deploy/README.md`, grep only that chunk). Run the `edge_functions_present/context` check from `deploy_and_record.sh`; it must show `True production`.

**C11. Integrations (L).** These can run in parallel with C10.

- `aire-services`: set `CORNERSTONE_PAYROLL_EVENTS_URL` to the new host, then Save and deploy. AIRE's outbox retries events rejected during the window (backoff capped at 1 h).
- `cornerstone-tax`: set `PAYROLL_API_BASE_URL` to the new host, then Save and deploy.
- Resend → Webhooks: change the endpoint URL to `https://$NEW_WEB_HOST/api/v1/integrations/email_events` and keep the signing secret. Send a test event and expect `2xx`.
- Clerk: no change expected. Confirm in the Clerk dashboard that no webhook or redirect URL names an `onrender.com` host.

**C12. Monitoring (L).**

```bash
aws route53 list-health-checks --query 'HealthChecks[].[Id,HealthCheckConfig.FullyQualifiedDomainName,HealthCheckConfig.ResourcePath]' --output text
aws route53 update-health-check --health-check-id <web check> --fully-qualified-domain-name $NEW_WEB_HOST
aws route53 update-health-check --health-check-id <employee check> --fully-qualified-domain-name $NEW_EMP_HOST
```

Both checks must turn healthy. The CloudWatch alarms in `us-east-1` keep their SNS targets.

**C13. Reopen writes: POINT OF NO RETURN (L, with V's sign-off).** Proceed only if C8–C12 all passed. Remove `WRITE_MAINTENANCE` on the new web and employee API, then Save and deploy. Expect the unauthenticated POST to return `401` instead of `503`. **The full outage ends here.**

**C14. Smoke tests (L does them; V watches and checks).** Target time: 10–15 min.

1. `curl https://$NEW_WEB_HOST/up` → 200. `/health/dependencies` on both new hosts → 200 `"status":"ok"`.
2. The `deploy_and_record.sh` checks against `https://payroll.shimizu-technology.com`: POST `/api/v1/assisted_w4/sessions/abort` and `/redeem` return the same codes as the last deploy record, and the `/employees` deep link → 200.
3. Leon signs in to staff Payroll. The dashboard loads. Open the C8 pay period and check its totals. Download one existing pay stub PDF, which proves R2 reads from the new bucket.
4. Make a harmless write in a **demo** company (for example, edit a demo department name and revert it). The audit log row appears.
5. Sign in as a test employee on the employee site. The pay stub list and one PDF open.
6. In the Tax Practice Demo org, run the [TAX_STORAGE runbook](TAX_STORAGE_AND_MALWARE_SCANNING.md) §6 step 4. EICAR → `infected`; a clean PDF → `tax_vault/`. This proves GuardDuty works in `us-west-2`.
7. On the new worker: `operations:storage_backup:run` and `operations:tax_document_backup:run` → `succeeded`, with copied ≈ 0 because the metadata was preserved. The queue probe (`operations:queue_probe:enqueue`/`status`/`cleanup`) passes. `operations:error_alert:test` sends an email to both recipients.
8. The AIRE outbox drains, so the window's 503s are now accepted. The Resend test event appears in the logs.
9. Write a deploy-style record for the move in `tmp/plan-audit-20261130/rls/GO_NO_GO_CHECKLIST.md`.

**C15. Retire the old front door (L), T+30 after C14 passes.** Suspend the old web and employee API (`…/suspend`). Open tabs and kiosk tablets get errors and must be refreshed. Message the timekeeping kiosk sites (`TIMEKEEPING_PHONE_CLOCK.md`) to reload. The old database stays read-only, and nothing is deleted.

### 4.3 Downtime estimate

| Phase | Low | High |
|---|---|---|
| C2–C3 read-only (staff can still look things up) | 10 min | 15 min |
| C4–C13 **full outage** | | |
| C5 lock + C6 dump/restore | 6 | 12 |
| C7 object delta | 2 | 5 |
| C8 verify + restart + postcheck | 8 | 15 |
| C9 worker | 2 | 5 |
| C10–C12 frontends, integrations, monitoring (in parallel) | 8 | 15 |
| C13 reopen (env deploy) | 3 | 5 |
| **Full outage total** | **≈ 35 min** | **≈ 60 min** |
| C14 smoke tests (system open) | 10 | 15 |

Book 2 hours. The D-3 dry run and the §9 rehearsal give measured numbers. Update this table with them before Leon approves the date.

---

## 5. Rollback

**Point of no return: C13, when writes reopen on Oregon.** Until then, the old database is a frozen, complete copy, and nothing new has been written anywhere.

**R1 — before C13 (any failed check):** about 15 minutes, no data loss.

1. Keep the new web and employee API in `WRITE_MAINTENANCE` and suspend the new worker.
2. If C10 ran: restore both Netlify sites to the recorded pre-cutover deploy IDs (`npx netlify-cli@27.16.2 api restoreSiteDeploy --data '{"site_id":"<id>","deploy_id":"<old>"}'`), then set `VITE_API_URL` back to the old hosts.
3. Revert the `aire-services` and `cornerstone-tax` env vars, the Resend webhook URL and the Route 53 hosts.
4. Unlock the old database: `ALTER DATABASE <PROD_DB_NAME> RESET default_transaction_read_only`.
5. Turn off maintenance mode on the old web and employee API (PATCH `enabled:false`), and remove `WRITE_MAINTENANCE` (Save and deploy). Resume the old worker, then run `postcheck.sh` over the Singapore SSH address and the C1 probe.
6. Record why it failed. The Oregon resources stay up for the next attempt.

**R2 — after C13, first 72 hours:** emergency use only, and Leon decides. Prefer a forward fix: the Oregon stack has its own PITR and a Neon branch restore takes minutes. A true return to Singapore means rerunning §4.2 in reverse: freeze Oregon, then dump and restore into a **fresh** Singapore database, because the old one is missing every write since C13. It is not allowed once real tax-return data exists, because that would put the data back in Singapore.

**Hard point of no return: decommission at D+14** (next paragraph). After that, Singapore no longer holds a copy.

**Decommission at D+14** (Leon approves first): delete the old Render services and the Singapore Key Value. Delete Neon project `royal-haze-68941541` after a final Neon branch snapshot is no longer needed (see Q6). Delete the ap-southeast-1 GuardDuty plan and role. Empty and delete the four `ap-southeast-1` buckets; the Object Lock buckets need the retention to lapse, or an admin with `s3:BypassGovernanceRetention`. Delete the old R2 bucket. Run IAM stage 2 and delete the runner and the copy user. Remove the old hosts from the staging deny-lists and from the prep-PR host lists. Update `tmp/deploy/*.sh` to the new service IDs and `ssh.oregon.render.com`. **Gate:** Live Tax Practice for Organization #1 must not activate until this decommission is done.

---

## 6. Cost delta

Prices are list prices as I understand them; verify each on the vendor's pricing page at execution time.

| Item | Today (Singapore) | After (Oregon) | Monthly delta | One-time |
|---|---|---|---|---|
| Render web Standard, worker Standard, employee API Starter, KV Free | $25 + $25 + $7 + $0 | same plans, same prices | $0 | Overlap D-3 to C15: about 4 days × $57/mo ≈ **$8** |
| Render staging pair (suspended when idle) | billed only while running | same | $0 | rehearsal hours ≈ $2 |
| Render runner (Starter, D-3 to D+1) | – | $7/mo prorated | $0 | ≈ $2 |
| Neon (same per-unit rates in every region; [neon.com/pricing](https://neon.com/pricing)) | 1 project | 1 project | $0 | Two projects for 14 days. Storage about 0.2 GB × $0.35 ≈ $0.10, and the old compute scales to zero once frozen |
| S3 Standard storage (< 2 GB across 4 buckets) | ~$0.025/GB-mo | ~$0.023/GB-mo | ≈ −$0.01 | duplicate storage for 30 days of retention: cents |
| Inter-region transfer Singapore → Oregon (S3 + Neon dump, < 1 GB) | – | – | – | ≈ $0.10 |
| GuardDuty Malware Protection (per GB scanned + per object; Tax volume is near zero before go-live) | ~$0 | ~$0 | $0 | – |
| R2 (storage $0.015/GB-mo, no egress fees) | ~136 MiB | same | $0 | cents during overlap |
| Netlify, Clerk, Resend, PostHog, Route 53 | unchanged | unchanged | $0 | – |
| **Total** | | | **≈ $0/month** | **< $25** |

The real cost is people's time: about 1 day of preparation, half a day for the rehearsal and a 2-hour window for Leon plus a verifier.

---

## 7. Latency impact from Guam

**Measured Dec 11, 2026** from Leon's Mac in Hagåtña over Starlink (AS14593), 5–6 samples each, using `curl -w` against AWS regional endpoints:

| Path | Singapore (`ap-southeast-1`) | Oregon (`us-west-2`) |
|---|---|---|
| TCP connect, EC2 regional endpoint (≈ 1 round trip) | 74–99 ms | 193–326 ms |
| HTTPS time to first byte, S3 regional endpoint | 236–439 ms | 630–902 ms |
| Today's `cornerstone-payroll.onrender.com/up` TTFB (Cloudflare edge → Singapore origin) | 294–371 ms | measure at rehearsal |

**Reasoned estimate for office fiber** (GTA, Docomo or IT&E), not measured:

- Light in fiber covers about 200 km per ms, so each 1,000 km of cable adds about 10 ms to the round trip.
- Guam to Singapore is about 4,700 km in a straight line and about 5,500–6,000 km by cable. Minimum RTT is about 55–60 ms; 70–110 ms is typical with routing.
- Guam to Oregon goes through Hawaii, about 6,100 + 4,100 km ≈ 10,200 km. Minimum RTT is about 100 ms; 110–150 ms is typical.
- Guam carriers often send Asian traffic through Japan or the US mainland, which shrinks the difference.

Starlink appears to leave Guam through an Asian gateway, which is why Oregon looks much worse from this Mac than it is likely to look on office fiber.

**What users notice:** the app and database stay in the same region (Oregon to Oregon), so database query time does not change. Clerk and the Netlify CDN are global and also unchanged. Each API call gets slower by the extra user-to-origin round trip:

- Office fiber: **+40–100 ms per request** (estimate).
- Starlink: **+120–200 ms** (measured).
- A screen that makes 3–5 sequential API calls loads about 0.2–0.5 s slower on fiber, or 0.4–1 s slower on Starlink.
- Polling-based realtime is unaffected in practice.

**Confirm during the rehearsal** from a Cornerstone office machine and from one phone on cellular:

```bash
for u in https://cornerstone-payroll.onrender.com/up https://<staging-usw host>/up; do for i in 1 2 3 4 5; do curl -s -o /dev/null -w "$u connect=%{time_connect} ttfb=%{time_starttransfer}\n" $u; done; done
```

---

## 8. Risks and open questions

### 8.1 Risks and mitigations

| Risk | Mitigation |
|---|---|
| Staging deny-lists do not know the new production hosts, so a staging clone could reach new production | Prep PR updates `KNOWN_PRODUCTION_HOSTS`. Staging env `PRODUCTION_DATABASE_HOSTS` and `PRODUCTION_INTEGRATION_HOSTS` get the new hosts at D-10, **before** any staging service starts. |
| `pg_dump` client older than server | Runner uses the `postgres:17` image. Step 0 prints the version. |
| Owner role name differs, so `ALTER DEFAULT PRIVILEGES FOR ROLE` fails | Create the project with the same `role_name`. `--exit-on-error` stops at the first error. |
| `payroll_app` missing during restore, so grants are dropped | Step 1 creates it first. The fingerprint `acl`/`defacl` lines prove the grants. |
| Hidden writes after the dump (sign-in metadata, a stray connection) | C4 maintenance page plus C5 `default_transaction_read_only` and session termination. The fingerprint matches only if nothing changed. |
| Two workers run recurring jobs at once | The old worker is suspended at C2. The new worker starts only at C9. |
| Hard-coded hosts in code (`brand.rb`, CSP, finalize default) | Prep PR. |
| Old tabs, the installed staff PWA and kiosk tablets keep calling the old API | The staff service worker is network-first for navigation (`web/public/sw.js`), so a reload fixes it. C15 suspends the old hosts so stale clients fail visibly instead of reading stale data. Message the kiosk sites. |
| AIRE events rejected during the window | The AIRE outbox retries with backoff. C14 step 8 confirms it drained. |
| Render's maintenance-mode API field name differs from the PATCH shown | Prove it in the rehearsal on the staging web. The fallback is the dashboard toggle. |
| Netlify publish with a stale env | C10 checks the live bundle and the edge-function `production` context. |
| R2 `wnam` is a location **hint**, not a guarantee | See Q2. |
| The new Neon project starts with empty PITR history | It fills over 7 days. The old project (frozen) stays as the recovery point until D+14. Update the RECOVERY_DRILL target project before the Jan 5–9 drill. |
| The Jan 5–9 recovery drill and the Feb tabletop reference Singapore | Update RECOVERY_DRILL.md and BACKUPS_AND_ALERTS.md in a follow-up docs PR right after cutover. |

### 8.2 Guam mirror code (48 USC 1421i)

Guam's income tax is a mirror of the US Internal Revenue Code. Under 48 USC 1421i(e), "United States" in the mirrored code can read as "Guam" when applied to Guam taxpayers and Guam returns. A strict reading could treat Guam-only return information under the Guam mirror of §7216 as allowed to stay "in Guam", not in "the United States". Counsel needs to answer this (`gate-p4-a1`). It does not block the move. Oregon hosting meets the federal rule for federal returns (Forms 941 and W-2 filed with the IRS/SSA, and federal individual returns), and is plainly better than Singapore under either reading. No major cloud provider offers a Guam region, so "keep it in Guam" is not a practical hosting option.

### 8.3 Needs Leon

| # | Question | Recommendation |
|---|---|---|
| Q1 | The legacy `cornerstone-tax` app keeps its database in Neon `ap-southeast-2` (Sydney), stores files in S3 bucket `cornerstone-accounting-documents` (`ap-southeast-2`) and runs on Render Singapore. Does it hold client tax documents or intake data? | If yes, it needs its own move plan (separate repo) before Tax season. Check what is in that bucket and database without opening any files. |
| Q2 | R2 location hints are best-effort. Is "best-effort western US" enough for §7216, or must Payroll PDFs be in a guaranteed US region? | For this cutover, use R2 `wnam`, which needs no code change. If counsel wants a guarantee, move Payroll documents to S3 `us-west-2` in a follow-up. That needs a small code change because `r2_storage_service.rb` and `storage.yml` hard-code `region: auto`, and `StagingStoragePolicy` checks the endpoint. Decide before the rehearsal so documents move only once. |
| Q3 | Which window? | A Saturday 18:00–20:00 ChST, at least 48 h before any payday, deposit or filing deadline, and after the rehearsal. |
| Q4 | Custom API domains (for example `api.payroll.shimizu-technology.com`) instead of new `onrender.com` names? | Not for this cutover, because they add DNS and TLS steps to the window. Add them later so any future move is a DNS-only change. |
| Q5 | The Resend sending region for `shimizu-technology.com` (check the dashboard). | If it is `ap-northeast-1`, plan a separate change to `us-east-1`. That requires deleting the domain, adding it back and updating DNS, which affects every Shimizu app that sends from it. |
| Q6 | After D+14, keep an archive of the Singapore database? | No archive in Singapore. If wanted, keep a `pg_dump` in a locked `us-west-2` bucket, then delete the Neon project. |
| Q7 | OpenRouter (AI) receives some data from the worker. | Not a hosting issue. Add it to the §7216 counsel packet as a possible disclosure. |
| Q8 | AIRE's production database and app are also in Singapore. | AIRE is a different data owner and not tax data. Leave it as is and only repoint the URL (C11). |
| Q9 | Approve the D+14 decommission and the gate that Tax Practice for Org #1 cannot activate until Singapore is empty. | Approve. |

---

## 9. Staging rehearsal (D-7)

Move staging end to end with this same runbook, using staging's own resources. Staging is a production clone, so the rehearsal uses production-shaped data and its real size.

1. **Database:** create a throwaway Neon project "Cornerstone Payroll staging rehearsal" in `aws-us-west-2` with the same owner role name. Bring up the runner. Run §3.1 with source = the staging branch's direct endpoint `ep-summer-bird-a13f6coa`, then §3.2 fingerprint → `FINGERPRINT_MATCH`.
2. **Services:** create `cornerstone-payroll-staging-usw` and its worker in Oregon. Copy env from the suspended Singapore staging pair with the §2.3 staging overrides: `STAGING_DATABASE_HOSTS` and the URLs point at the rehearsal project; `PRODUCTION_DATABASE_HOSTS` and `PRODUCTION_INTEGRATION_HOSTS` include **both** old and new production hosts. Follow [STAGING_ENVIRONMENT.md](../STAGING_ENVIRONMENT.md): run `staging:clone:quarantine` and `staging:clone:verify` before any worker starts, with outbound containment on.
3. **Run C2–C14 against staging,** with these substitutions:
   - Old and new staging services in place of production.
   - The staging Netlify site (`cornerstone-payroll-staging.netlify.app`) in place of the two production sites.
   - `aire-services-staging` in place of AIRE.
   - No Resend, Route 53 or GuardDuty steps; staging rejects the tax bucket variables by design.
   Time every step.
4. **S3/R2:** the real D-3 bulk copy and checksum and Object Lock checks rehearse §3.3 on production data, since a copy is safe to repeat and changes nothing at the source. Rehearse the R2 copy into a scratch `wnam` bucket only if Q2 is still open.
5. **Latency:** run the §7 command from the Cornerstone office against the Oregon staging host.
6. **Clean up:** suspend the rehearsal staging services. Delete the rehearsal Neon project after cutover, when staging moves to a branch of the new production project.

**What the rehearsal proves:**

- The `postgres:17` runner can reach both regions.
- The dump and restore keep RLS, policies, grants, default privileges, SECURITY DEFINER ownership, sequences, extensions and triggers. The fingerprint diff and `rls:status` show it.
- Encrypted columns decrypt with the existing master key.
- Rails boots in Oregon with `RLS_CONTEXT_GUARD_MODE=raise` against the copied database.
- The staging deny-lists block the new production hosts.
- The Render maintenance-mode API works, and so does the `WRITE_MAINTENANCE` flow on a fresh service.
- The Netlify rebuild against a new API host works.
- The real timing for §4.3 and real latency for §7.

**What it does not prove:**

- Production Clerk, because staging uses the development instance.
- The production Netlify edge function context.
- The Resend webhook, Route 53 checks and GuardDuty in `us-west-2` (C14 step 6 covers GuardDuty on the night).
- AIRE production delivery.
- The behavior of real staff tabs and kiosk tablets.

C14 covers these on the night, and R1 is the safety net.
