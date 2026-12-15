# Region move: Singapore to US West (Oregon) — cutover plan

**Status:** **Done Dec 12, 2026, 20:13–21:06 ChST (§10.10): production runs in Oregon.** Plan, corrected after a staging rehearsal on Dec 11, 2026 (§10). Leon approved the move on Dec 12, 2026, for **Sat Dec 19, 18:00–20:00 ChST** (or earlier if ready). The Oregon services, Key Value and Neon project were created empty and suspended on Dec 12 (§11). No existing production service, env var, DNS record or database has been changed. The rehearsal used only the Oregon staging copy, plus the Singapore staging web for speed measurements.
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
| Database copy | `pg_dump -Fc` piped to `pg_restore` from a temporary Oregon runner (a `postgres:17`-based image with the AWS CLI, rclone and Python added; §3.1). Database is about 142 MB (Recovery Drill figure; re-measure at D-7). Expected copy time is 5–10 minutes. |
| Expected downtime | **Full outage of about 35–60 min** (Render maintenance page), preceded by **15 min of read-only** (`WRITE_MAINTENANCE`). Re-estimated from the staging rehearsal (§4.3, §10). Book a **2-hour window** on a non-payroll weekend evening. |
| Point of no return | Step C13, when the new worker starts and writes reopen on the Oregon stack. Before that no Oregon job runs and no writes are accepted, so rollback takes about 15 minutes and loses nothing from the Singapore database. (Between C10 and C13, page loads on the new stack can still log sign-ins and access records to Oregon. R1 discards that database, so this doesn't affect rollback.) |
| Cost delta | About **+$10/month** (the Oregon Key Value must be on Starter, because Render allows only one Free instance per workspace). One-time cost under **$25** (overlap days, runner, transfer). |
| Latency from Guam | Each sequential API round trip gets about **40–100 ms slower** on office fiber (estimate) and about **130–200 ms slower** from Leon's Mac (measured Dec 12 on staging). On current `main` a page load has 2–3 sequential round trips, so pages feel about **0.3–0.5 s slower** from Leon's Mac (§10.3). |
| Must happen first | A prep PR for hard-coded hosts and staging deny-lists (§4.1), Leon's decisions (§8.3), the staging rehearsal (§9, first run in §10), and the go/no-go checklist (§10.5). |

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
| 6 | Render Key Value (rate limit) | `cornerstone-payroll-ratelimit`, Free | Singapore | **MUST MOVE** | `RACK_ATTACK_REDIS_URL` on web and employee API uses its internal hostname. Render's private network does not cross regions ([Render regions](https://render.com/docs/regions)). Holds only rate-limit counters, so it starts empty. |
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
| 1–3 | Render Oregon: `cornerstone-payroll-usw` (Standard), `cornerstone-payroll-usw-worker` (Standard), `cornerstone-payroll-usw-employee-api` (Starter). Same build, start and pre-deploy commands, `rootDir: api`, health check `/up`, auto-deploy **off**. **Reserved Dec 12 (§11). Real hostnames, no suffix: `cornerstone-payroll-usw.onrender.com` (`srv-dce6fot6e07s73dkclig`), worker `srv-dce6fpo473hc73brjpeg`, `cornerstone-payroll-usw-employee-api.onrender.com` (`srv-dce6fql6e07s73dkcs6g`).** | Render cannot change a service's region ([render.com/docs/regions](https://render.com/docs/regions)), so these are new services. **Reserve them at D-14** so the prep PR knows the exact hostnames. Create them in the dashboard (New → Web Service / Background Worker → Region **Oregon**) or with the Render API, auto-deploy off, on the **pinned branch `region-move/pinned`** (see the note below this table), then **suspend all three before any deploy finishes**. Their env must not point at a database yet. The first real deploy happens at D-3, **after** the dry-run restore (§3.1), because the pre-deploy `db:safe_prepare` runs `db:prepare` and `solid_queue:setup` (`api/lib/database_predeploy.rb:15`). On an empty database that would load the schema and make `pg_restore` fail. Boot also runs `RlsDatabase.verify_runtime!` (`api/config/initializers/rls.rb`), which fails until `rls_admin.rls_kill_switch` exists. Copy env with the script in §2.3. Deploy the same SHA that production runs. Web and employee API start with `WRITE_MAINTENANCE=true`. The worker is **built** at D-3 on the production SHA with a hold start command, then suspended until C13 (§4.1 D-3). This is the same idea as the guarded command in [WRITE_MAINTENANCE.md](WRITE_MAINTENANCE.md), but this service's real command is `bundle exec ruby bin/jobs`, not that runbook's `bundle exec bin/jobs` example. |
| 4–5 | Render Oregon staging pair `cornerstone-payroll-staging-usw` (Starter) and `-worker`, kept suspended between uses. | Created during the rehearsal (§9). Delete the Singapore pair afterwards. |
| 6 | Render Key Value Oregon `cornerstone-payroll-usw-ratelimit` (**Starter, $10/mo**). **Created Dec 12**, external access off (empty IP allow list). Its instance ID and internal URL stay out of Git: read the internal URL from Render (dashboard → the Key Value → Connect → Internal) at D-3 when setting env, or keep it in the git-ignored `tmp/deploy` kit. | New instance. It cannot be Free: Render allows one Free Key Value per workspace, and the Singapore one stays until D+14. Starter also lifts Free's memory, connection and no-persistence limits. Copy its **internal** URL into `RACK_ATTACK_REDIS_URL` on the new web and employee API. |
| 7 | Neon project **"Cornerstone Payroll (us-west-2)"**, region `aws-us-west-2`, PG 17, history retention 7 days. **Created empty Dec 12: `autumn-mouse-51694980`, branch `production` (`br-fragrant-dawn-bf2ii4c6`), endpoint `ep-wandering-surf-bftjy256` (direct `ep-wandering-surf-bftjy256.c-5.us-west-2.aws.neon.tech`, pooled `ep-wandering-surf-bftjy256-pooler.c-5.us-west-2.aws.neon.tech`), owner `neondb_owner`, database `neondb`.** Owner role and database name **identical** to production's. Same compute sizing and scale-to-zero setting as `royal-haze` **(confirm)**. Logical replication stays off. | Neon cannot change a project's region ([neon.com/docs/introduction/regions](https://neon.com/docs/introduction/regions)); create a project and migrate ([region migration](https://neon.com/docs/import/region-migration)). API call below. Then run the `payroll_app` role step in §3.1. |
| 8 | Staging becomes a child branch of the new production project, plus its own endpoint. | After cutover, follow the clone procedure in [STAGING_ENVIRONMENT.md](../STAGING_ENVIRONMENT.md) against the new project. |
| 9–12 | `cornerstone-tax-documents-prod-usw2`, `cornerstone-tax-backups-prod-usw2`, `cornerstone-tax-upload-scan-prod-usw2`, `cornerstone-payroll-backups-usw2`, all in `us-west-2`. Same posture as today (table below). | AWS CLI below. Copy any bucket policy from the old bucket with the ARNs swapped (`aws s3api get-bucket-policy --bucket <old>`). |
| 13 | GuardDuty Malware Protection plan in `us-west-2` on `cornerstone-tax-upload-scan-prod-usw2`, prefix `scan/`, tagging on | New IAM service role from the AWS console template (its EventBridge permissions are region-specific), then `create-malware-protection-plan`. Confirm Malware Protection for S3 is offered in `us-west-2` in the console before creating buckets. |
| 14 | R2 bucket `cornerstone-payroll-wnam` with location hint `wnam` (western North America) | `npx wrangler r2 bucket create cornerstone-payroll-wnam --location wnam`. Add the bucket to the existing R2 API token's bucket scope, so access keys do not change. See Q2 for the S3 alternative. |
| 15–16 | Same Netlify sites, rebuilt with the new `VITE_API_URL` | Netlify env change plus a pre-built deploy (§4, step C10). |
| 22 | Same Route 53 checks with new hosts | `aws route53 update-health-check` (step C12). |

**Pinned branch (rehearsal finding).** Render's `/resume` does not restart the last deploy. It starts a **new deploy from the head of the service's branch** (trigger `service_resumed`). In the rehearsal, `main` moved while the worker was suspended, so resuming it built a newer commit than the web was running. Every resume in this plan (C8, C13, R1 step 5) would do the same on `main`. So:

- At D-3, create `region-move/pinned` at the production SHA (`git push origin <SHA>:refs/heads/region-move/pinned`) and set all three Oregon services to that branch with auto-deploy off.
- At C2, also set the **old** worker's branch to `region-move/pinned` before suspending it, so an R1 resume rebuilds the production SHA and not whatever `main` holds by then: `RAPI -X PATCH https://api.render.com/v1/services/$OLD_WORKER -d '{"branch":"region-move/pinned"}'`.
- Don't move the branch until after C15. Then set the services back to `main`.
- Render keeps the build and pre-deploy commands under `serviceDetails.envSpecificDetails` (`startCommand`, `preDeployCommand`). Read them there. To change `preDeployCommand`, PATCH it at the **top level** of `serviceDetails` (`{"serviceDetails":{"preDeployCommand":"…"}}`): on Dec 12 a PATCH under `envSpecificDetails` returned 200 and silently changed nothing. `POST /services` also drops a `preDeployCommand` given under `envSpecificDetails`. Read the value back after every PATCH.
- Creating a service through the API always starts a first deploy. On Dec 12 each was suspended in the same second and the deploy ended `canceled`, before the build ran.

Neon project creation (fill the two names from production's `MIGRATION_DATABASE_URL` user and database; do not paste the URL):

```bash
curl -sS -X POST https://console.neon.tech/api/v2/projects \
  -H "Authorization: Bearer $NEON_API_KEY" -H 'Content-Type: application/json' \
  -d '{"project":{"name":"Cornerstone Payroll (us-west-2)","region_id":"aws-us-west-2","pg_version":17,
       "history_retention_seconds":604800,
       "default_endpoint_settings":{"autoscaling_limit_min_cu":<PROD_MIN_CU>,"autoscaling_limit_max_cu":<PROD_MAX_CU>,"suspend_timeout_seconds":<PROD_SUSPEND_SECONDS>},
       "branch":{"name":"main","role_name":"<PROD_OWNER_ROLE>","database_name":"<PROD_DB_NAME>"}}}' \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);p=d["project"];print(p["id"],p["region_id"],p["pg_version"]);[print(e["host"]) for e in d["endpoints"]]'
```

Read the three compute values from `GET /api/v2/projects/royal-haze-68941541/endpoints`, for the endpoint `ep-bold-lab-a17qgpmw`, before running the create call. (Dec 12: min 0.25 CU, max 8 CU, `suspend_timeout_seconds` 0, which means Neon's default; owner `neondb_owner`, database `neondb`. The project was created with exactly these values and production's maintenance window, Fri 19:00–20:00 UTC.) Without `default_endpoint_settings` the new project gets Neon's defaults, which may be smaller (less RAM, fewer direct connections for `RLS_DATABASE_URL`) or use a different autosuspend. Also check that the plan allows one more project; there are three during the rehearsal. After the create, confirm the session timezone is UTC-equivalent on the new endpoint. Neon reports `GMT`, not `UTC` (both Oregon and Singapore staging did), which is the same offset; the §3.2 fingerprint checks equivalence, not the name.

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
# Lifecycle rules: copied from the source buckets by copy_lifecycle.sh (below this block), never retyped.
# GuardDuty (role ARN from the console's guided role step for this bucket and region)
aws guardduty create-malware-protection-plan --region $R --role "$GD_ROLE_ARN" \
  --protected-resource '{"S3Bucket":{"BucketName":"cornerstone-tax-upload-scan-prod-usw2","ObjectPrefixes":["scan/"]}}' \
  --actions '{"Tagging":{"Status":"ENABLED"}}'
```

Lifecycle copy. Save it as `copy_lifecycle.sh` and run it with **bash** (`bash copy_lifecycle.sh`), not zsh, using the admin profile. It copies every source bucket's rules exactly. Two of them matter: `cornerstone-payroll-backups` has a 90-day noncurrent-version expiry (`docs/security/G5_RETENTION_AND_DISPOSAL_SCHEDULE_DRAFT.md`), and `scan/` expires after 1 day.

- AWS now returns an extra top-level field, `TransitionDefaultMinimumObjectSize`, which `put` rejects, so the script keeps only `Rules`.
- `NoSuchLifecycleConfiguration` is the only error it treats as "no rules". Anything else, such as AccessDenied, stops it.

Tested Dec 11, 2026 with a stubbed `aws` covering a no-rule bucket, the extra field, and AccessDenied, invoked from zsh through bash.

```bash
# bash copy_lifecycle.sh   (admin AWS profile; run with bash, not zsh)
set -euo pipefail
while read -r OLD NEW; do
  if ! OUT=$(aws s3api get-bucket-lifecycle-configuration --bucket "$OLD" --region ap-southeast-1 --output json 2>&1); then
    if grep -q NoSuchLifecycleConfiguration <<<"$OUT"; then echo "no lifecycle on $OLD"; continue; fi
    echo "lifecycle read failed on $OLD: $OUT" >&2; exit 1
  fi
  # get returns extra top-level fields (e.g. TransitionDefaultMinimumObjectSize) that put rejects; keep Rules only
  RULES=$(python3 -c 'import json,sys; print(json.dumps({"Rules": json.load(sys.stdin)["Rules"]}))' <<<"$OUT")
  aws s3api put-bucket-lifecycle-configuration --bucket "$NEW" --region us-west-2 --lifecycle-configuration "$RULES"
  echo "lifecycle copied $OLD -> $NEW ($(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])["Rules"]))' "$RULES") rules)"
done <<'PAIRS'
cornerstone-tax-documents-prod-sg1 cornerstone-tax-documents-prod-usw2
cornerstone-tax-backups-prod-sg1 cornerstone-tax-backups-prod-usw2
cornerstone-tax-upload-scan-prod-sg1 cornerstone-tax-upload-scan-prod-usw2
cornerstone-payroll-backups cornerstone-payroll-backups-usw2
PAIRS
```

If the scan bucket prints `no lifecycle`, add its rule explicitly: `aws s3api put-bucket-lifecycle-configuration --bucket cornerstone-tax-upload-scan-prod-usw2 --region us-west-2 --lifecycle-configuration '{"Rules":[{"ID":"expire-scan","Status":"Enabled","Filter":{"Prefix":"scan/"},"Expiration":{"Days":1}}]}'`.

Posture check, which must match the old bucket for every row:

```bash
for B in <old> <new>; do echo "== $B"; aws s3api get-bucket-location --bucket $B
  aws s3api get-public-access-block --bucket $B; aws s3api get-bucket-encryption --bucket $B
  aws s3api get-bucket-versioning --bucket $B; aws s3api get-object-lock-configuration --bucket $B 2>&1 | tail -3
  aws s3api get-bucket-lifecycle-configuration --bucket $B --output json 2>&1; done   # rules must be identical
aws guardduty list-malware-protection-plans --region us-west-2   # status ACTIVE
```

Two more checks before C13 (added Dec 12 after a second read):

```bash
# 1. The Payroll backup bucket must have its 90-day noncurrent expiry; a silent "no lifecycle" skip fails here
aws s3api get-bucket-lifecycle-configuration --bucket cornerstone-payroll-backups-usw2 --region us-west-2 --output json \
  | python3 -c 'import json,sys; r=json.load(sys.stdin)["Rules"]; d=[x.get("NoncurrentVersionExpiration",{}).get("NoncurrentDays") for x in r if x.get("Status")=="Enabled"]; print("noncurrent_days",d); assert 90 in d'
# 2. Compare Rules only, normalized, so extra response fields don't cause a false difference
norm(){ aws s3api get-bucket-lifecycle-configuration --bucket "$1" --region "$2" --output json 2>/dev/null \
  | python3 -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["Rules"], key=lambda r: r.get("ID","")), sort_keys=True))' || echo NO_RULES; }
while read -r OLD NEW; do [ "$(norm "$OLD" ap-southeast-1)" = "$(norm "$NEW" us-west-2)" ] && echo "rules match $NEW" || echo "RULES DIFFER $NEW"; done <<'PAIRS'
cornerstone-tax-documents-prod-sg1 cornerstone-tax-documents-prod-usw2
cornerstone-tax-backups-prod-sg1 cornerstone-tax-backups-prod-usw2
cornerstone-tax-upload-scan-prod-sg1 cornerstone-tax-upload-scan-prod-usw2
cornerstone-payroll-backups cornerstone-payroll-backups-usw2
PAIRS
```

The scan pair can differ only by the 1-day `scan/` fallback rule, when the source had none.

### 2.2 IAM changes

Plan: keep the same IAM users and access keys, so no Render secret changes for AWS. Change only the policy `Resource` ARNs, in two stages.

| Principal | Stage 1 (before the pre-copy) | Stage 2 (decommission, D+14) |
|---|---|---|
| `cornerstone-tax-storage` (User 1) | Add `arn:aws:s3:::cornerstone-tax-documents-prod-usw2/tax_quarantine/*`, `…/tax_vault/*` and the bucket ARN for `s3:ListBucket`, **alongside** the `-sg1` ARNs | Remove the `-sg1` ARNs |
| `cornerstone-tax-backup` (User 2) | Add `cornerstone-tax-backups-prod-usw2/tax_vault/*` plus the bucket ARN | Remove `-sg1` |
| `cornerstone-tax-scanner` (User 3) | Add `cornerstone-tax-upload-scan-prod-usw2/scan/*` plus the bucket ARN | Remove `-sg1` |
| Payroll backup user (`BACKUP_S3_*`) | Add `cornerstone-payroll-backups-usw2` and `…/*` for List, Get, Put (still no Delete) | Remove the old bucket |
| GuardDuty service role | New role for the `us-west-2` plan (console template) | Delete the `ap-southeast-1` plan and its role |
| **New, temporary** `cornerstone-region-move` user (copy runner) | Read on the four old buckets (`s3:ListBucket`, `s3:ListBucketVersions`, `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectTagging`, `s3:GetObjectVersionTagging` (CopyObject with a source version ID copies its tags), `s3:GetObjectRetention`, `s3:GetObjectLegalHold`). Without the last one, the legal-hold check would fail with AccessDenied, and `copy_versions.py` stops on that rather than ignoring it. Write on the four new buckets (`s3:PutObject`, `s3:PutObjectTagging`, `s3:ListBucket`, `s3:ListBucketVersions`, `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectRetention`). No Delete, no BypassGovernanceRetention. | Delete the user and its keys |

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
| `TAX_DATABASE_REGION` (**new**, not set in Singapore) | ✔ | ✔ | ✔ (not read there; set for parity) | `aws-us-west-2`, exactly (see below) |
| `RENDER_REGION` (**new**, not set in Singapore) | ✔ | ✔ | ✔ (not read there) | `oregon` |
| `WRITE_MAINTENANCE` | `true` at first deploy, removed at step C13 | – | `true` at first deploy, removed at C13 | |

**Region vars and the Tax region check.** The four S3 `*_REGION` vars (`BACKUP_S3_REGION`, `TAX_STORAGE_REGION`, `TAX_BACKUP_S3_REGION`, `UPLOAD_SCAN_REGION`) are `ap-southeast-1` on the Singapore web and worker today (read Dec 12). All four flip to `us-west-2` on NEW_WEB and NEW_WORKER. The employee API has none and needs none. `TaxComplianceRegionCheck` (`api/app/services/tax_compliance_region_check.rb`) reads those three Tax ones plus `TAX_DATABASE_REGION` and `RENDER_REGION`. Under the default `us_only` policy it fails a live Tax organization when a required var is unset or names a non-US region. It also fails when a value differs from the organization's `expected_*_region`, and the comparison is **exact**. The schema defaults are `us-west-2` for storage, backup and scan, and **`aws-us-west-2`** (Neon's region ID) for the database, so `TAX_DATABASE_REGION=us-west-2` would fail. `RENDER_REGION=oregon` counts as US and has no expected value. `production:readiness` runs this check on the payroll web and worker ("Tax hosting regions match compliance policy"), not on the employee API. On Dec 12 the production snapshot had **no** `tax_practice_settings` rows, so every organization uses those defaults.

After the copy, the script prints a **parity line** for each secret variable: the SHA-256 of its value on the old and new service, plus `match` or `MISMATCH`. Every copied secret must print `match`, with `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` required. Hashes reveal nothing; values are never printed. The script also checks that `SOLID_QUEUE_IN_PUMA=false` on the new web and employee API, that `DB_PREPARED_STATEMENTS=false` on all three (the pooled `-pooler` endpoint is PgBouncer, and `database.yml` defaults this to true), and that `TZ` is unset everywhere (Rails stays on UTC; Guam-time schedules are pinned in `recurring.yml`). It also prints the region vars: the four S3 ones `us-west-2` and `TAX_DATABASE_REGION=aws-us-west-2` on web and worker, and `RENDER_REGION=oregon` on all three.

Unchanged and copied verbatim: `RAILS_MASTER_KEY` and `SECRET_KEY_BASE`, which must match so encrypted columns and `TaxIdDigest`/`FilingFileDigest` keep working. Also `CLERK_*`, `RESEND_*`, `R2_ACCESS_KEY_ID`/`R2_SECRET_ACCESS_KEY`/`R2_ENDPOINT`/`R2_ACCOUNT_ID`, all `*_SECRET`, `CORS_ORIGINS`, `FRONTEND_URL`, `TAX_STAFF_*`, `TIME_TRACKING_ALLOWED_HOSTS`, `CORNERSTONE_TAX_API_URL`, `RLS_CONTEXT_GUARD_MODE=raise`, `RLS_EXPECT_ENFORCED=true`, `DEPLOYMENT_ENV=production`, `APP_PROCESS_ROLE`, the `USE_SOLID_*` flags, `DB_*`, `WEB_CONCURRENCY` and `RAILS_MAX_THREADS`.

Other services and sites:

| Where | Variable | Change |
|---|---|---|
| Netlify staff site `1b8a6258-…` | `VITE_API_URL` | `https://<new web host>/api/v1` (step C10) |
| Netlify employee site `bb4a2a1d-…` | `VITE_API_URL` | `https://<new employee API host>/api/v1` (step C10) |
| `aire-services` (`srv-d76a676dqaus73csasm0`) | `CORNERSTONE_PAYROLL_EVENTS_URL` | same path, new web host (step C11) |
| `cornerstone-tax` (`srv-d5nle894tr6s73da0450`) | `PAYROLL_API_BASE_URL` | new web host (step C11) |
| Staging pair (both services; these lists **deny** staging from touching production) | `PRODUCTION_DATABASE_HOSTS` | **add** the new prod pooled and direct hosts and keep the old ones until decommission. Do this **before** any staging service starts again. **Done Dec 12** on both the Singapore and Oregon staging pairs (`ep-wandering-surf-bftjy256` and its `-pooler`). |
| Staging pair | `PRODUCTION_INTEGRATION_HOSTS` | **add** the two new `-usw` hosts. **Done Dec 12** on both pairs, plus `cornerstone-payroll-employee-api.onrender.com`, which the Singapore pair was missing. |
| Staging pair | `PRODUCTION_STORAGE_BUCKET`, `STAGING_STORAGE_BUCKET`, `R2_BUCKET_NAME` | `cornerstone-payroll-wnam` once R2 moves |
| Staging pair | `STAGING_DATABASE_HOSTS`, `DATABASE_URL`, `MIGRATION_DATABASE_URL` | new staging branch hosts (§9) |

---

## 3. Data move

### 3.1 Postgres

**Method: `pg_dump | pg_restore`, not logical replication.**

- Size: about 142 MB (Recovery Drill figure). Re-measure at D-7 with a read-only query through the existing deploy-check SSH path: `select pg_size_pretty(pg_database_size(current_database()))`. At this size a full copy takes minutes.
- Logical replication would need `wal_level=logical` on the source. That setting cannot be reverted and restarts every compute in the project ([Neon docs](https://neon.com/docs/guides/logical-replication-neon-to-neon)). Logical replication also does not copy DDL, sequence values or roles. Use it only if the database grows past about 5 GB before the move.
- Neon's Import Data Assistant (recommended under 10 GB) is the fallback if the runner below fails.

**Where it runs:** a temporary Render Background Worker in **Oregon**, `cornerstone-region-move-runner`, built from the Dockerfile below with start command `sleep infinity`. It has SSH access, env vars `SRC_DIRECT_URL` (old direct owner URL) and `DST_DIRECT_URL` (new direct owner URL), the copy-user AWS keys, and an rclone config for R2 (env-based remotes, below). The `postgres:17` base guarantees `pg_dump` ≥ the server version, whereas the Ruby native runtime's client version is unknown. The stock image has no AWS CLI, rclone or Python, so the Dockerfile adds them. Data streams through a pipe and is never written to disk, which follows Recovery Drill rule 3 (no PII on local disk). Delete the runner after cutover.

Runner Dockerfile. Keep it in a private repo or a gist that Render can build; it is not committed here.

```dockerfile
FROM postgres:17-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip python3 python3-boto3 rclone \
 && curl -sSfL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o /tmp/awscli.zip \
 && unzip -q /tmp/awscli.zip -d /tmp && /tmp/aws/install && rm -rf /tmp/aws /tmp/awscli.zip /var/lib/apt/lists/*
# R2 remotes come from env: RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare
#   RCLONE_CONFIG_R2_ACCESS_KEY_ID / _SECRET_ACCESS_KEY / RCLONE_CONFIG_R2_ENDPOINT (set as Render secrets)
CMD ["sleep", "infinity"]
```

Rehearsal note: Render's native Ruby runtime already ships `pg_dump`, `pg_restore` and `psql` **18.7** (Debian bookworm). From an Oregon staging shell, pg_dump 18 dumped the PG 17 database and pg_restore 18 restored it into PG 17 with no errors. It has **no** `aws`, `rclone` or `boto3`, so the runner is still needed for §3.3. If the runner build fails at D-10, the database copy can run from the NEW_WORKER shell instead. NEW_WEB and NEW_EMP are suspended during C6, so their shells can't run it, and NEW_EMP's 512 MB is too small anyway (§3.2).

Linux has `sha256sum`, not `shasum`; the checks below use Python's `hashlib`. Smoke-test the image at D-10: `pg_dump --version` (17.x), `aws --version` (2.x), `rclone version`, `python3 -c 'import boto3'`.

**Steps** (run in the runner shell):

```bash
set -o pipefail   # so a pg_dump failure is not hidden by pg_restore's exit code
# 0. Confirm targets: print host, database and user only (never the URL)
for U in "$SRC_DIRECT_URL" "$DST_DIRECT_URL"; do psql "$U" -Atc "select current_database(), current_user, version()"; done
python3 -c 'import os,urllib.parse as u;[print(k,u.urlparse(os.environ[k]).hostname) for k in ("SRC_DIRECT_URL","DST_DIRECT_URL")]'
#    SRC host must contain ep-bold-lab-a17qgpmw.ap-southeast-1; DST host must be the new us-west-2 endpoint.
pg_dump --version   # must be 17.x

# 1. Runtime role on the target (cluster-level, created once). DONE Dec 12 by the D-3 dry run (§10.7): payroll_app exists
#    on autumn-mouse with LOGIN NOBYPASSRLS, and its password is only in NEW_EMP's RLS_DATABASE_URL. Copy that URL's password
#    to NEW_WEB and NEW_WORKER (§2.3); don't create the role again. For a fresh project:
#      psql "$DST_DIRECT_URL" -v ON_ERROR_STOP=1 -c "CREATE ROLE payroll_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS"
#    then set a plaintext password from an env var. Neon refuses \password and any pre-hashed SCRAM verifier
#    ("Neon only supports being given plaintext passwords"); the connection is TLS:
#      printf '%s\n' '\getenv pw PAYROLL_APP_PASSWORD' "alter role payroll_app password :'pw';" | psql "$DST_DIRECT_URL" -v ON_ERROR_STOP=1
#    Only CREATE ROLE here. The GRANT/REVOKE lines of api/db/rls_runtime_role.sql come over from the dump's ACLs exactly.

# 1b. Per-database and per-role settings are not in pg_dump (no -C). Read them on the source and re-apply any on the target:
psql "$SRC_DIRECT_URL" -Atc "select coalesce(datname,'*'), coalesce(rolname,'*'), setconfig from pg_db_role_setting s left join pg_database d on d.oid=s.setdatabase left join pg_roles r on r.oid=s.setrole"
#    Expected: none for this database, payroll_app or the owner. Apply anything listed with ALTER DATABASE/ALTER ROLE ... SET on the target.
#    (After C5, the source also shows default_transaction_read_only=on for the database. Do NOT copy that one.)

# 2. Copy (source must be write-frozen first for the final run; see step C6)
#    Neon creates two DEFAULT ACL entries owned by cloud_admin in every database. The owner can't
#    restore them ("permission denied to change default privileges"), so restore from a TOC list
#    without them. The list comes from the archive header only (pg_dump is cut off after it).
L=$(mktemp)
pg_dump -Fc --no-subscriptions --no-publications -d "$SRC_DIRECT_URL" | pg_restore -l > "$L.full" 2>/dev/null || true
grep cloud_admin "$L.full"                     # expect exactly 2 lines: DEFAULT ACL ... SEQUENCES / TABLES cloud_admin
grep -v cloud_admin "$L.full" > "$L"; grep -vc '^;' "$L"   # entry count (6,177 on Dec 11 staging; 7,889 on the Dec 12 production snapshot)
#    Cross-region, this list step alone took 118 s (pg_dump reads the whole catalog first). For the final copy,
#    build the list during C3, while writes are frozen and no deploy can change the schema, and keep $L for C6.
time (pg_dump -Fc --no-subscriptions --no-publications -d "$SRC_DIRECT_URL" \
  | pg_restore --exit-on-error --no-owner --role=<PROD_OWNER_ROLE> -L "$L" -d "$DST_DIRECT_URL")
echo "exit=$?"   # must be 0 (set -o pipefail above makes a pg_dump failure show here)
rm -f "$L" "$L.full"
```

Rehearsed Dec 11, 2026 on the Oregon staging copy (109 MB): without the list, the restore stopped on the first `cloud_admin` entry, the same failure as the first Oregon copy. With the list it finished with exit 0 for both pg_dump and pg_restore in **37 s** in-region, and the fingerprint matched. **Rehearsal 2 (Dec 12) timed the real cross-region copy:** a snapshot branch of production in Singapore (159 MB) into Oregon staging, run from an Oregon Render one-off job, took **213 s** with exit 0 for both, plus 118 s for the list step (§10.6). The list holds only object names. If `grep cloud_admin` shows anything other than those two DEFAULT ACL lines, stop and review before excluding it.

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

**Dry run at D-3:** restore today's production into the new project **before** the Oregon web and employee API deploy for the first time. Take the source from a **child branch** of the production branch, not the live endpoint: production keeps writing (sign-ins, audit rows, Solid Queue), so a fingerprint against the live database can't match. A branch is a frozen snapshot created in about 4 s. Give it a role created through the Neon API on that branch only (`POST …/branches/<child>/roles`); that role has `BYPASSRLS` and `pg_read_all_data`, so it can dump every table, and it disappears with the branch. Delete the branch after the fingerprint. Rehearsal 2 used exactly this (§10.6), and so did the D-3 dry run on Dec 12 (§10.7): `FINGERPRINT_MATCH` with no exceptions, copy 207 s. Run all verification below and record the times. Only then deploy NEW_WEB and NEW_EMP, so `db:safe_prepare` finds the schema already current and the RLS boot check finds `rls_admin`.

**Recreating the target before the final copy (C6):** NEW_WEB and NEW_EMP are live from D-3 and keep connections open (Solid Cable polls `solid_cable_messages`). Render's `/suspend` returns before the processes stop, so confirm each step before moving on. Steps alternate between two shells: the **operator shell** (Leon's Mac, with `RAPI` and the service IDs defined at the top of §4.2) and the **runner shell**.

```bash
# operator shell: suspend, then wait until Render reports both suspended
for s in $NEW_WEB $NEW_EMP; do RAPI -X POST https://api.render.com/v1/services/$s/suspend; done
for i in $(seq 1 30); do
  n=0; for s in $NEW_WEB $NEW_EMP; do
    [ "$(RAPI https://api.render.com/v1/services/$s | python3 -c 'import json,sys;print(json.load(sys.stdin)["suspended"])')" = suspended ] && n=$((n+1)); done
  [ $n = 2 ] && { echo BOTH_SUSPENDED; break; }; sleep 10; done
```

```bash
# runner shell: end remaining app sessions, then confirm none are left
psql "$DST_DIRECT_URL" -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and usename in (current_user, 'payroll_app')"
psql "$DST_DIRECT_URL" -Atc "select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and usename in (current_user, 'payroll_app')"   # must be 0
```

Only after `BOTH_SUSPENDED` and a count of `0`, in the operator shell, delete and recreate the database through the Neon API, then wait until Neon's operations finish. Both calls return while their operations are still running:

```bash
NB=https://console.neon.tech/api/v2/projects/$NEW_PROJECT; DBS=$NB/branches/$NEW_BRANCH/databases
NAPI() { curl -sS -H "Authorization: Bearer $NEON_API_KEY" -H 'Content-Type: application/json' "$@"; }
opwait() { for i in $(seq 1 60); do n=$(NAPI "$NB/operations?limit=10" | python3 -c 'import json,sys;print(sum(o["status"] not in ("finished","skipped","cancelled") for o in json.load(sys.stdin)["operations"]))'); [ "$n" = 0 ] && { echo OPS_DONE; return; }; sleep 2; done; echo OPS_TIMEOUT; }
NAPI -X DELETE $DBS/<PROD_DB_NAME> >/dev/null; opwait
NAPI -X POST $DBS -d '{"database":{"name":"<PROD_DB_NAME>","owner_name":"<PROD_OWNER_ROLE>"}}' >/dev/null; opwait
```

Rehearsed: delete 2 s and create 4 s, both to `OPS_DONE`. If the delete fails because sessions still exist, repeat the runner-shell step. Once, the first connection from Leon's Mac to a just-created database took 3 minutes. From the Render shell it connected at once. Run the copy from the runner, not the Mac.

`payroll_app` survives because roles are cluster-level. NEW_WEB and NEW_EMP are resumed at C8, after the fingerprint matches.

### 3.2 Verification

Save as `region_move_fingerprint.sql`. Run it on **both** databases from the runner as the owner, then `diff` the two outputs. It prints table names, counts and hashes only, with no row data.

```sql
\set ON_ERROR_STOP on
begin read only;
set local extra_float_digits = 3;
-- 0. Session timezone must be UTC-equivalent on both sides (Neon reports GMT; Rails runs UTC; Guam schedules are pinned in recurring.yml)
select 'timezone_utc=' || (now() at time zone current_setting('TimeZone') = now() at time zone 'UTC');
set local timezone = 'UTC';
-- Scope: every schema the app owns. rls_admin holds the kill switch that payroll_app must be able to read.
-- 1. Per-table row count + order-independent content hash
select format('row %s.%s count=%s md5=%s', n.nspname, c.relname,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text,
  (xpath('/row/h/text()', query_to_xml(format('select md5(coalesce(string_agg(md5(t::text), '''' order by md5(t::text)), '''')) as h from %I.%I t', n.nspname, c.relname), false, true, '')))[1]::text)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('r','p') and n.nspname in ('public','rls_admin') order by 1;
-- 2. Schemas: owner and ACL
select format('schema %s owner=%s acl=%s', nspname, pg_get_userbyid(nspowner), coalesce(nspacl, acldefault('n', nspowner))) from pg_namespace where nspname in ('public','rls_admin') order by 1;
-- 3. Sequences
select format('seq %s.%s last=%s', schemaname, sequencename, last_value) from pg_sequences where schemaname in ('public','rls_admin') order by 1;
-- 4. Tables, views, sequences: owner, RLS flags, ACL
select format('rel %s.%s kind=%s owner=%s rls=%s force=%s acl=%s', n.nspname, c.relname, c.relkind, pg_get_userbyid(c.relowner), c.relrowsecurity, c.relforcerowsecurity, coalesce(c.relacl, acldefault((case c.relkind when 'S' then 's' else 'r' end)::"char", c.relowner)))
from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname in ('public','rls_admin') and c.relkind in ('r','p','S','v','m') order by 1;
-- 5. Policies
select format('policy %s.%s.%s cmd=%s permissive=%s roles=%s md5=%s', schemaname, tablename, policyname, cmd, permissive, roles, md5(coalesce(qual,'')||'|'||coalesce(with_check,''))) from pg_policies where schemaname in ('public','rls_admin') order by 1;
-- 6. Functions: owner, SECURITY DEFINER, volatility, per-function settings (search_path, row_security), ACL, body hash
select format('fn %s secdef=%s volatile=%s owner=%s config=%s acl=%s body=%s', p.oid::regprocedure, prosecdef, provolatile, pg_get_userbyid(proowner), proconfig, coalesce(proacl, acldefault('f', proowner)), md5(prosrc))
from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ('public','rls_admin') order by 1;
-- 7. Default privileges, with their schema. Neon's own cloud_admin entries differ per project and are not restored (§3.1), so skip them.
select format('defacl role=%s schema=%s type=%s acl=%s', pg_get_userbyid(defaclrole), coalesce(defaclnamespace::regnamespace::text,'(all)'), defaclobjtype, defaclacl) from pg_default_acl where pg_get_userbyid(defaclrole) <> 'cloud_admin' order by 1;
-- 8. Roles: the runtime role and the database owner (owner must bypass RLS for the SECURITY DEFINER checks).
--    The owner comes from pg_database, not current_user, so a run as another role still compares equal.
select format('role %s super=%s bypassrls=%s login=%s', rolname, rolsuper, rolbypassrls, rolcanlogin) from pg_roles where rolname in ('payroll_app', (select pg_get_userbyid(datdba) from pg_database where datname = current_database())) order by 1;
-- 9. Extensions, triggers, invalid indexes, migrations
select format('ext %s %s', extname, extversion) from pg_extension order by 1;
select format('trigger %s.%s enabled=%s', tgrelid::regclass, tgname, tgenabled) from pg_trigger where not tgisinternal order by 1;
select 'invalid_idx=' || count(*) filter (where not indisvalid) from pg_index;
select 'migrations=' || count(*) || ' max=' || max(version) from schema_migrations;
rollback;
```

```bash
psql "$SRC_DIRECT_URL" -qAt -f region_move_fingerprint.sql > /tmp/fp_src.txt
psql "$DST_DIRECT_URL" -qAt -f region_move_fingerprint.sql > /tmp/fp_dst.txt
diff /tmp/fp_src.txt /tmp/fp_dst.txt && echo FINGERPRINT_MATCH
wc -l /tmp/fp_src.txt; rm -f /tmp/fp_src.txt /tmp/fp_dst.txt
```

Pass requires `FINGERPRINT_MATCH` with **no exceptions**, and the first line must read `timezone_utc=true` on both sides.

The `acldefault()` wrapping is a rehearsal fix. When an object's ACL holds only the owner's default rights written out (for example `{owner=arwdDxtm/owner}`), pg_dump emits no GRANT, so the copy has a NULL ACL. NULL means the same default rights, but the first version of this script compared the raw columns and reported 5 false mismatches on staging (`rls_admin` schema, `audit_logs`, `demo_shape_conversions`, `tax_audit_logs`, `tax_return_workflow_events`). Normalizing both sides with `acldefault()` compares effective rights. Real grant differences, such as a missing `payroll_app` grant, still fail. Rehearsed result: 2,217 lines, 344 tables, `FINGERPRINT_MATCH`, about 5 s per side. Rehearsal 2 (§10.6) added two fixes. Section 8 reads the owner from `pg_database`, because a dump run as another role printed a different `current_user` on each side. Section 7 skips `cloud_admin`: copying into a **different** Neon project showed Neon's own `cloud_admin` table default ACL differing (`a*r*w*d*D*x*t*m*` in Singapore, `a*r*w*d*D*m*` in Oregon). Those are the two entries the restore list drops, and the production target is a different project too. Rehearsal 2 result: 2,614 lines, 371 tables, matching except the staging-only `payroll_app` NOLOGIN line, 8.6 s on the Singapore side. The `role` line for the owner prints the owner role's name, which is not a secret but stays in the runner. `solid_cache_entries` and `solid_queue_*` match too, because the source is frozen and the worker is suspended before the dump. The files hold only names and hashes and are deleted after the diff.

Then run the app-level checks on **both** new services, NEW_WEB and NEW_EMP. They are the same checks the deploy job runs. Only run them after the fingerprint diff: `production:readiness` writes (an encryption check writes a `tax_audit_logs` row, and it does cache and R2 round trips), so running it first would break the match.

The employee API has no `MIGRATION_DATABASE_URL` (by design, §2.3). The owner-SQL block at the end of `postcheck.sh` (`latest_migrations`, `invalid_idx`, `forced_tables`, `open_switches`) therefore applies to **NEW_WEB only**. `tmp/deploy/postcheck.sh` stays unchanged. At D-10, create its Rails-only twin `tmp/deploy/postcheck_emp.sh`; it holds the first six lines of `postcheck.sh` (cd, rev, `production:readiness`, the two `rls:status` lines, `db:integrity`). The twin is local and git-ignored like the rest of `tmp/deploy`.

```bash
D=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll/tmp/deploy
head -6 $D/postcheck.sh > $D/postcheck_emp.sh; grep -c MIGRATION_DATABASE_URL $D/postcheck_emp.sh   # 0 (one-time, D-10)
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'bash -s' < $D/postcheck.sh
# NEW_EMP is Starter (512 MB): do NOT run Rails over its SSH shell (see the warning below).
```

**OOM warning (rehearsal finding).** Running `bin/rails` tasks over SSH on a 512 MB Starter instance OOM-killed the Oregon staging web: Render logged `server_failed … oomKilled memoryLimit 512Mi`, and the service returned 502 until it restarted. NEW_EMP is Starter, so running `postcheck_emp.sh` over its SSH shell could take the employee API down during the window. Run the employee checks as a Render **one-off job** instead. NEW_WEB (Standard, 2 GB) and the worker (2 GB) are safe for SSH checks.

**NEW_EMP checks as a one-off job (proven on staging Dec 12).** A job runs in its **own** instance, from the service's latest successful build and with the service's env. It never shares memory with the running web process. Tested on `cornerstone-payroll-staging-usw` (Starter, **suspended**) with the six `postcheck_emp.sh` lines, using `staging:readiness` in place of `production:readiness`:

- The job ran while the service was suspended, on the live deploy's commit (`cb9e3306d`), and took **46 s** from create to `succeeded`.
- Memory peaked at 312 MB of the 512 MiB limit for the whole sequence, so Starter is enough. If it is ever not, add `"planId"` with a larger plan to the job body.
- `rls:status`, `isolated_runtime` and `db:integrity` printed exactly as over SSH. `staging:readiness` prints one JSON line, so the `^(FAIL|WARN)` filter shows nothing on staging; `production:readiness` prints `FAIL`/`WARN` lines, so the filter is correct for NEW_EMP.
- `git rev-parse` works in the job (`rev=cb9e330`). The block below also prints `RENDER_GIT_COMMIT` and `APP_PROCESS_ROLE` first, so the log shows which build and role ran.
- The block below was run verbatim on the same staging service (`job-dce6o48u01pc73eb57g0`, `succeeded`, log ended `POSTCHECK_EMP_DONE`). It takes the log window from the job's own timestamps, because `date -v` is BSD-only and the Mac's `date` may be GNU coreutils.

Run it from the operator shell (§4.2 defines `RAPI` and `RENDER_OWNER_ID`). Base64 avoids quoting problems in the job's start command:

```bash
{ echo 'echo "commit=$RENDER_GIT_COMMIT role=$APP_PROCESS_ROLE"'; cat $D/postcheck_emp.sh; echo 'echo POSTCHECK_EMP_DONE'; } | base64 | tr -d '\n' > /tmp/emp_job.b64
JOB=$(RAPI -X POST https://api.render.com/v1/services/$NEW_EMP/jobs \
  -d "$(python3 -c 'import json,sys;print(json.dumps({"startCommand":"bash -c \"echo "+open(sys.argv[1]).read()+" | base64 -d | bash\""}))' /tmp/emp_job.b64)" \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'); rm -f /tmp/emp_job.b64; echo "job $JOB"
until ST=$(RAPI https://api.render.com/v1/services/$NEW_EMP/jobs/$JOB | python3 -c 'import json,sys;print(json.load(sys.stdin)["status"])'); [ "$ST" != pending ] && [ "$ST" != running ]; do sleep 5; done; echo "job $ST"
read T0 T1 < <(RAPI https://api.render.com/v1/services/$NEW_EMP/jobs/$JOB | python3 -c 'import json,sys,datetime as d;j=json.load(sys.stdin);t=lambda k,m:(d.datetime.strptime(j[k][:19],"%Y-%m-%dT%H:%M:%S")+d.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ");print(t("createdAt",-1),t("finishedAt",2))')
RAPI "https://api.render.com/v1/logs?ownerId=$RENDER_OWNER_ID&resource=$JOB&startTime=$T0&endTime=$T1&direction=forward&limit=200" \
  | python3 -c 'import json,sys;[print(l["message"]) for l in json.load(sys.stdin,strict=False)["logs"]]'
```

Pass: `job succeeded`, the log ends with `POSTCHECK_EMP_DONE`, `role=employee_web`, `commit=` is the production SHA, and the lines meet the gate below. Logs can take a few seconds to appear after `succeeded`; rerun the last command if the list is empty. Prove it once on NEW_EMP at D-3 (§4.1); a Standard upgrade for the window is no longer needed.

Expected on both:

- `rls:status` `enforced_tables` = **EXPECT_RLS**. That value is `RLS_PROTECTED_TABLES + RLS_PARENT_PROTECTED_TABLES` at the deployed SHA, which was 251 at `78df1e56d` and is **272** at `e180f7b64`, the pin for the Dec 12 window. Recompute it with `cd api && ruby -e 'require "./lib/rls_tables"; puts RlsTables::RLS_PROTECTED_TABLES.size + RlsTables::RLS_PARENT_PROTECTED_TABLES.size'`.
- `not_enforced: []` and kill switch false.
- **`isolated_runtime` with `"ready":true` and `"failures":[]`.** This line covers the 22 Tax-protected tables and the Tax SECURITY DEFINER functions. It is the same `EXPECT_ISOLATED` check that `deploy_and_record.sh` applies. Required, not optional, for a §7216 move.
- `db:integrity` passing on both. On NEW_WEB only, where the owner-SQL block runs: `invalid_idx=0`, `open_switches=none`, and the same `latest_migrations` as the source.
- `production:readiness`: FAIL lines only on the **allowed set**, which the old web shows too: `2025 payroll tax tables are verified`, `2027 payroll tax tables are verified`, `Clerk session token includes the MFA enrollment claim` and `Pre-flip MFA check: Clerk session token includes boolean two_factor_enabled claim`. The tax-year checks come from the code and the date; the two MFA checks need `CLERK_MFA_SAMPLE_TOKEN_FILE`, which neither the old web nor NEW_WEB sets. **Plus one expected FAIL, `a Solid Queue worker has a recent heartbeat`.** No worker runs between C2 and C13, so that check cannot pass yet. Every other FAIL stops the window. Rerun readiness on both services after the worker starts at C13; it must then show only the allowed set.
- NEW_EMP must also pass its `employee_web` checks in readiness: `DB_POOL_MAX` ≤ 3, the Oregon Key Value round trip, and surface isolation.

Then run `bundle exec rails runner 'puts EncryptedDataReadiness.verify!'` on NEW_WEB, which must print `true`. (On the Dec 11 staging copy it raised `PlaintextValue: 230 contractor EIN(s) are not encrypted`. Production already ran `employees:encrypt_contractor_eins`; that staging clone is older. See §10.4.) `SECRET_KEY_BASE`, which the `TaxIdDigest` and `FilingFileDigest` digests depend on, is proven by the env-copy parity line (§2.3).

### 3.3 S3 and R2

All copies run from the Oregon runner with the temporary `cornerstone-region-move` keys. Copy in bulk at D-3, then copy the delta during the freeze (C7).

**Tax documents** (`-sg1` to `-usw2`, current versions; `tax_vault/` and `tax_quarantine/`):

```bash
aws s3 sync s3://cornerstone-tax-documents-prod-sg1 s3://cornerstone-tax-documents-prod-usw2 \
  --source-region ap-southeast-1 --region us-west-2 --checksum-algorithm SHA256
```

**Backup buckets** (Tax backups and Payroll backups). Copy **every version, oldest first per key**, so the version history (pre-overwrite and deleted-primary copies) survives in order. Save the script below on the runner as `copy_versions.py`.

- It stops if it finds any delete marker, legal hold, COMPLIANCE lock or retention over 30 days, because a copy would not carry those over.
- It treats only `NoSuchObjectLockConfiguration` as "no lock". AccessDenied or any other error stops it, so a missing permission can't quietly switch off the legal-hold check.
- `LastModified` has 1-second resolution, so it never sorts by time. It uses the newest-first order that S3 returns for each key's versions, reversed.
- It passes `CopySource` as a dict, so keys with spaces, `+`, `%` or non-ASCII characters copy correctly.
- It records each copied `(key, version)` pair in a manifest written atomically, so the C7 delta copies only what is new and an interrupted run can resume.

The manifest holds keys and version IDs only, no contents. Keep it on the runner and delete it with the runner.

```python
# python3 copy_versions.py OLD NEW MANIFEST   (run on the runner; copy-user keys in env)
import boto3, botocore, collections, datetime as dt, json, os, sys
old, new, manifest = sys.argv[1:4]
src = boto3.client('s3', region_name=os.environ.get('SRC_REGION', 'ap-southeast-1'))
dst = boto3.client('s3', region_name=os.environ.get('DST_REGION', 'us-west-2'))

def lock_call(fn, **kw):
    # "No lock set" is the only error treated as empty; AccessDenied or anything else stops the run.
    try:
        return fn(**kw)
    except botocore.exceptions.ClientError as e:
        if e.response['Error']['Code'] == 'NoSuchObjectLockConfiguration':
            return None
        raise

done = {tuple(x) for x in json.load(open(manifest))} if os.path.exists(manifest) else set()
def save():
    tmp = manifest + '.tmp'
    with open(tmp, 'w') as f:
        json.dump(sorted(done), f)
    os.replace(tmp, manifest)

by_key, markers = collections.OrderedDict(), []
for page in src.get_paginator('list_object_versions').paginate(Bucket=old):
    for v in page.get('Versions', []):
        by_key.setdefault(v['Key'], []).append(v)   # S3 returns each key's versions newest first
    markers += page.get('DeleteMarkers', [])
assert not markers, f'{len(markers)} delete markers: stop and review'

limit = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=31)
total = sum(len(vs) for vs in by_key.values())
for key, vs in by_key.items():   # locks that a copy would not carry over
    for v in vs:
        hold = lock_call(src.get_object_legal_hold, Bucket=old, Key=key, VersionId=v['VersionId'])
        assert not hold or hold.get('LegalHold', {}).get('Status') != 'ON', f'legal hold on a version of {key!r}: stop'
        ret = lock_call(src.get_object_retention, Bucket=old, Key=key, VersionId=v['VersionId'])
        r = ret and ret['Retention']
        assert not r or (r['Mode'] == 'GOVERNANCE' and r['RetainUntilDate'] <= limit), f'COMPLIANCE or >30d retention on {key!r}: stop'

copied = 0
for key, vs in by_key.items():
    for v in reversed(vs):   # oldest first, so the new version stack keeps the same order
        ident = (key, v['VersionId'])
        if ident in done:
            continue
        dst.copy_object(Bucket=new, Key=key, CopySource={'Bucket': old, 'Key': key, 'VersionId': v['VersionId']},
                        MetadataDirective='COPY', ChecksumAlgorithm='SHA256')
        done.add(ident); copied += 1
        save()
save()
print(f'versions={total} copied_now={copied} total_in_manifest={len(done)}')
```

```bash
python3 copy_versions.py cornerstone-tax-backups-prod-sg1 cornerstone-tax-backups-prod-usw2 /tmp/m_tax_backups.json
python3 copy_versions.py cornerstone-payroll-backups cornerstone-payroll-backups-usw2 /tmp/m_payroll_backups.json
```

Running it again with the same manifest is the C7 delta. Versions already copied are skipped, so nothing is copied twice.

`MetadataDirective='COPY'` keeps the `sha256` user metadata that the Tax backup job checks with `HeadObject`, so the next nightly run skips these objects instead of copying them again. Tags carry over through the default `TaggingDirective=COPY`, which is why the copy user needs `s3:GetObjectVersionTagging` (§2.2).

The payroll backup bucket's 90-day noncurrent-version rule starts counting again from the copy date. Old versions therefore live up to 90 days longer in Oregon than they would have in Singapore. This is acceptable; Leon may note it in the G5 retention draft.

**Upload scan bucket:** do not copy. It holds only transient `scan/` copies.

**R2** (`cornerstone-payroll` to `cornerstone-payroll-wnam`), using rclone with one R2 remote, `r2` (configured from the runner's `RCLONE_CONFIG_R2_*` env vars), for both buckets:

```bash
rclone copy r2:cornerstone-payroll r2:cornerstone-payroll-wnam --checksum --transfers 16
rclone check r2:cornerstone-payroll r2:cornerstone-payroll-wnam --download --one-way   # byte compare, ~136 MiB
```

**Checksum and Object Lock verification** for each S3 pair, run as `verify_copy.py` on the runner.

- For the backup buckets it covers **every version**, paired per key in S3's own version order (newest first, reversed), never by `LastModified`.
- It hashes each object by streaming it into SHA-256, with nothing written to disk.
- It handles empty buckets and any key characters.
- It checks that every new version carries GOVERNANCE retention that ends no earlier than the source's.
- Only `NoSuchObjectLockConfiguration` counts as "no retention"; any other error stops it.

Total volume is under 1 GB.

```python
# python3 verify_copy.py OLD NEW [--versions] [--lock]
import boto3, botocore, hashlib, os, sys
old, new = sys.argv[1:3]; versions = '--versions' in sys.argv; lock = '--lock' in sys.argv
src = boto3.client('s3', region_name=os.environ.get('SRC_REGION', 'ap-southeast-1'))
dst = boto3.client('s3', region_name=os.environ.get('DST_REGION', 'us-west-2'))

def retention(c, b, k, vid):
    try:
        return c.get_object_retention(Bucket=b, Key=k, VersionId=vid)['Retention']
    except botocore.exceptions.ClientError as e:
        if e.response['Error']['Code'] == 'NoSuchObjectLockConfiguration':
            return None
        raise

def listing(c, b):
    out = {}
    if versions:
        for pg in c.get_paginator('list_object_versions').paginate(Bucket=b):
            for v in pg.get('Versions', []):
                out.setdefault(v['Key'], []).append(v)   # newest first, as S3 returns them
        for k in out:
            out[k].reverse()                              # oldest first; no LastModified sort (1 s resolution)
    else:
        for pg in c.get_paginator('list_objects_v2').paginate(Bucket=b):
            for v in pg.get('Contents', []):
                out[v['Key']] = [dict(v, VersionId=None)]
    return out

def sha(c, b, k, vid):
    kw = {'Bucket': b, 'Key': k, **({'VersionId': vid} if vid else {})}
    h = hashlib.sha256()
    for chunk in c.get_object(**kw)['Body'].iter_chunks(1 << 20):
        h.update(chunk)
    return h.hexdigest()

s, d = listing(src, old), listing(dst, new); bad = 0; n = 0
for k, svs in s.items():
    dvs = d.get(k, [])
    if len(dvs) != len(svs):
        print('VERSION_COUNT_MISMATCH', repr(k), len(svs), len(dvs)); bad += 1; continue
    for sv, dv in zip(svs, dvs):
        n += 1
        if sv['Size'] != dv['Size'] or sha(src, old, k, sv['VersionId']) != sha(dst, new, k, dv['VersionId']):
            print('CONTENT_MISMATCH', repr(k)); bad += 1
        if lock:
            r = retention(dst, new, k, dv['VersionId'])
            sr = retention(src, old, k, sv['VersionId'])
            if not r or r['Mode'] != 'GOVERNANCE' or (sr and r['RetainUntilDate'] < sr['RetainUntilDate']):
                print('LOCK_WEAKER', repr(k)); bad += 1
extra = set(d) - set(s)
print(f'objects_checked={n} keys_src={len(s)} keys_dst={len(d)} extra_in_dst={len(extra)} problems={bad}')
sys.exit(1 if bad else 0)
```

```bash
python3 verify_copy.py cornerstone-tax-documents-prod-sg1 cornerstone-tax-documents-prod-usw2
python3 verify_copy.py cornerstone-tax-backups-prod-sg1   cornerstone-tax-backups-prod-usw2   --versions --lock
python3 verify_copy.py cornerstone-payroll-backups         cornerstone-payroll-backups-usw2   --versions --lock
```

Pass: `problems=0` on each pair. `extra_in_dst` may be above 0 only after C13, once the new backup jobs have written. An empty source bucket prints `objects_checked=0 … problems=0`, which also passes.

**How these scripts were tested (Dec 11, 2026):** both ran against moto's in-memory S3 (moto 5.2.7, boto3 1.44), with no AWS calls. The test covered:

- three versions of one key written in the same second, with a key containing a space, `+`, `%` and `é`;
- a rerun copying 0 versions;
- the newest destination version having the newest content;
- `--versions --lock` passing;
- empty buckets passing;
- a tampered destination failing;
- a legal hold stopping the copy;
- an AccessDenied on the legal-hold read stopping the copy instead of being swallowed.

Moto 5.2.7 has two bugs that the test harness works around. It returns HTTP 500 for `GetObjectRetention`/`GetObjectLegalHold`, so the harness serves those from `HeadObject`. It applies PutObject's Content-MD5 rule to CopyObject, so the harness adds the header it expects. Real S3 behaviour is proved on the D-3 bulk copy.

**D-3 bulk copy from an admin CloudShell (lead, instead of the runner).** The lead runs the D-3 S3 copy from AWS CloudShell with the admin identity, so no copy-user access key is created (the `cornerstone-region-move` user stays keyless). What that needs:

- CloudShell in any region, with its own AWS CLI v2, `python3` and `boto3` (check with `aws --version; python3 -c 'import boto3'`). Save `copy_versions.py` and `verify_copy.py` from this section in `$HOME`, which persists, not in `/tmp`, which doesn't.
- Run the three copy commands above, in this order: the Tax documents `aws s3 sync`, then `copy_versions.py` for the Tax backups and the Payroll backups. Give the manifests `$HOME` paths: `$HOME/m_tax_backups.json` and `$HOME/m_payroll_backups.json`. Every copy is server-side (`CopyObject`), so no object reaches CloudShell storage. The manifests hold keys and version IDs only.
- Then run the three `verify_copy.py` commands above. The two backup pairs use `--versions --lock`. Every line must pass. `verify_copy.py` streams objects through CloudShell memory to hash them and writes nothing to disk.
- The admin identity must not use `s3:BypassGovernanceRetention`. The scripts never ask for it, so Object Lock on the new buckets applies as it would for the copy user.
- **C7 delta:** it needs the same two manifests. Either run C7 from the same CloudShell, which keeps the window free of copy-user keys, or copy the two manifests to the runner and create the copy user's keys at D-1. Delete the manifests after cutover.
- R2 (`rclone`) is not part of this step. It still needs the runner or another host with R2 keys.

**Why Object Lock holds:** a copy is a new object, so it takes the bucket default, GOVERNANCE for 30 days from the copy date. That is the same as or later than the original's retain-until date, so protection never shortens. `copy_versions.py` refuses to run if any legal hold, COMPLIANCE lock or retention over 30 days exists, because CopyObject would not carry those over. `--lock` proves the result version by version.

---

## 4. Cutover runbook

### 4.1 Before the window

| When | Step |
|---|---|
| D-14 | **Leon's decisions** in §8.3. **Done Dec 12:** move approved; Q2 = R2 `wnam`, no code change; backups to AWS `us-west-2`. |
| D-14 | **Done Dec 12 (§11).** **Reserve the Oregon services** (§2.1 rows 1–3): create them in Oregon with auto-deploy off, suspend them, and give them no database env. Record the exact `onrender.com` hostnames, since Render adds a suffix if a name is taken. The prep PR needs these. |
| D-14 | **Prep PR**, written with the hostnames just recorded and merged and deployed through the normal `deploy_and_record.sh` flow. Changes: add both new hosts **and the current `cornerstone-payroll-employee-api.onrender.com`** (missing today) to `StagingOutboundPolicy::KNOWN_PRODUCTION_HOSTS` (`api/lib/staging_outbound_policy.rb:20`). Add the new hosts to `EmployeeEmails::Brand::HOSTED_API_HOSTS` (`api/app/services/employee_emails/brand.rb:30`), or email logos fall back to initials. Set `DEFAULT_STAFF_API_ORIGIN` (`web/scripts/finalize-surface-dist.mjs:13`), a single fallback constant, to the new web host. Builds normally take the host from `VITE_API_URL`; this is only the fallback. Add the new host to the report-only CSP in `web/public/_headers` and keep the old one there until decommission, and set `region: oregon` in `ops/render/employee-web.render.yaml`. Fix the probe base URL in `WRITE_MAINTENANCE.md`, which says `cornerstone-payroll-api.onrender.com` while the real host is `cornerstone-payroll.onrender.com`. |
| D-14 | **Privacy policy PR, user-facing, merged at cutover (#1228, step C16):** `web/src/pages/legal/PrivacyPolicy.tsx` says the servers and database are in Singapore. Change it to the United States (Oregon), and update `docs/legal` and `docs/security` drafts that name Singapore. Dated documents get new `2026-12-13` versions and the `2026-12-11` files stay as they are, because recorded Terms versions and signatures point at them: the employee privacy notice (`web/deploy/employee/legal/employee-privacy-2026-12-13.html`, served at `/privacy`), the pilot agreement and the WISP addendum. The release note goes to Leon. |
| D-10 | Create the Neon project (with `default_endpoint_settings`), the Oregon Key Value (Starter), the S3 buckets with copied lifecycle rules, the GuardDuty plan, the R2 bucket and the IAM stage 1 changes (§2). Build and smoke-test the runner image (§3.1). Create `tmp/deploy/postcheck_emp.sh` (§3.2). Add the new prod hosts to the **staging** deny-lists (§2.3). Ask Cornerstone whether any outside party (bank, agency portal, client firewall) allowlists Render Singapore's outbound IPs; Oregon's are different. |
| D-7 | **Staging rehearsal** end to end (§9). Measure latency from the Cornerstone office. |
| D-3 | Create `region-move/pinned` at the production SHA and point the three Oregon services at it (§2.1 note). Bring up the runner. **First**, run the dry-run restore into the new project and verify it (§3.1–3.2), recording the timings. **Then** set the Oregon services' env (§2.3) and deploy NEW_WEB and NEW_EMP for the first time, with `WRITE_MAINTENANCE=true`. **Build the worker too**: set its start command to the hold command `echo "Payroll worker held on revision ${RENDER_GIT_COMMIT:-unknown}"; exec sleep infinity`, deploy it on the production SHA, and confirm it goes Live and logs that line. It runs no jobs. Then suspend it. Bulk-copy S3 and R2 (§3.3) and run `verify_copy.py`. Prove the NEW_EMP one-off-job check (§3.2 OOM warning) and record the open-writes code of the kiosk probe on NEW_EMP (C13). **Done Dec 12 (§10.7), with changes:** the dry-run copy, `FINGERPRINT_MATCH`, `isolated_runtime` and the NEW_EMP one-off job are done. No Oregon web or worker ran against the copy: NEW_EMP got a hold build and its env, and the copy was then wiped. Still open: NEW_WEB and NEW_WORKER env and hold builds (with pinning at D-1, §10.7), the S3 bulk copy (lead, CloudShell, §3.3), R2, and the kiosk probe code on NEW_EMP, which needs a running service and so moves to C13. |
| D-2 | Tell Cornerstone staff and live clients (MoSa's, JMC, AIRE) the window. Confirm no payday, deposit or filing deadline within 48 h after it. Pick a Saturday 18:00–20:00 ChST: after the business day and well before the 03:15–03:45 ChST nightly jobs. Tell the alert recipients (`ERROR_ALERT_RECIPIENTS` and the Route 53 SNS subscribers) that outage alerts will fire during the window, or plan to disable the CloudWatch alarm actions at C2 and re-enable them at C14 (`aws cloudwatch disable-alarm-actions` / `enable-alarm-actions --alarm-names …`, region `us-east-1`). |
| D-1 | **Pre-build both Netlify sites** with the script below. Record the current production deploy IDs for rollback: `npx -y netlify-cli@27.16.2 api getSite --data '{"site_id":"<id>"}' \| python3 -c 'import json,sys;print(json.load(sys.stdin)["published_deploy"]["id"])'`. |

D-1 pre-build script. Run it on Leon's Mac with **bash** (`bash prebuild.sh`). It writes **outside the repo**, to `/private/tmp/cornerstone-region-move` (mode 700). That way `netlify-cli` can't resolve the project root to the repo checkout and miss the site1 edge bundle. Each site gets its own directory, `$RM/site1` and `$RM/site2`, holding `web/dist`; site1 also holds `.netlify/` with the edge bundle and import map. The script follows `deploy.sh` with these differences:

- It **overrides `VITE_API_URL` explicitly**, so the site's current (Singapore) value can't leak in.
- It asserts that the new host appears in the JS, `_headers` and `_redirects`, and that the old host doesn't.
- It proves the edge function with a **draft** (non-production) deploy.
- It removes the employee site's env file on any exit.
- It is safe to re-run.

Don't reboot the Mac between D-1 and the window, because `/private/tmp` may be cleared. If it is, re-run the script (about 35 minutes).

```bash
#!/usr/bin/env bash
set -euo pipefail
R=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll; SHA=<production SHA>
NEW_WEB_HOST=cornerstone-payroll-usw.onrender.com; NEW_EMP_HOST=cornerstone-payroll-usw-employee-api.onrender.com
RM=/private/tmp/cornerstone-region-move; WT=/private/tmp/cornerstone-region-move-wt
umask 077; mkdir -p "$RM" && chmod 700 "$RM"; rm -rf "$RM/site1" "$RM/site2"; mkdir -p "$RM/site1" "$RM/site2" "$RM/secrets"; chmod 700 "$RM/secrets"
ENVF="$RM/secrets/site2.env"; ENV1="$RM/secrets/site1.env"; trap 'rm -f "$ENVF" "$ENV1"; git -C "$R" worktree remove --force "$WT" 2>/dev/null || true' EXIT
git -C "$R" worktree remove --force "$WT" 2>/dev/null || true; rm -rf "$WT"
git -C "$R" worktree add -q --detach "$WT" "$SHA"; (cd "$WT/web" && npm ci --silent)
# site1 (staff): the shell env overrides the site env during netlify build
(cd "$WT" && VITE_API_URL="https://$NEW_WEB_HOST/api/v1" NETLIFY_SITE_ID=1b8a6258-1c42-4257-aed5-84616b44b504 \
  npx -y netlify-cli@27.16.2 build --context production > "$RM/site1-build.log" 2>&1)
# netlify build lets the site's VITE_API_URL (all contexts) win over the shell, so it still bakes in the old host (Dec 12).
# Keep its edge bundle (host-independent), but rebuild dist with npm and the site's build-scoped vars, VITE_API_URL last.
npx -y netlify-cli@27.16.2 api getEnvVars --data '{"account_id":"<Netlify account ID>","site_id":"1b8a6258-1c42-4257-aed5-84616b44b504"}' \
  | python3 -c 'import json,sys,shlex
for v in json.load(sys.stdin):
    if v.get("is_secret") or "builds" not in (v.get("scopes") or []): continue
    vals={x.get("context"):x.get("value") for x in v.get("values",[])}
    val=vals.get("production", vals.get("all"))
    if val is not None: print("export "+v["key"]+"="+shlex.quote(str(val)))' > "$ENV1"
[ "$(grep -c ^export "$ENV1")" -ge 5 ] || { echo "site1 env list came back short; rerun"; exit 1; }
echo "export VITE_API_URL=https://$NEW_WEB_HOST/api/v1" >> "$ENV1"
rm -rf "$WT/web/dist"; (cd "$WT/web" && source "$ENV1" && npm run build > "$RM/site1-npm-build.log" 2>&1); rm -f "$ENV1"
mkdir -p "$RM/site1/web" "$RM/site1/.netlify"; cp -R "$WT/web/dist" "$RM/site1/web/"
cp -R "$WT/web/.netlify/edge-functions-dist" "$RM/site1/.netlify/"; cp "$WT/web/.netlify/edge-functions-import-map.json" "$RM/site1/.netlify/"
# site2 (employee): production env from Netlify, then VITE_API_URL overridden last
NETLIFY_SITE_ID=bb4a2a1d-92cd-41e4-a3ce-a79649e9b9b2 npx -y netlify-cli@27.16.2 env:list --context production --json \
  | python3 -c 'import json,sys,shlex;[print("export "+k+"="+shlex.quote(str(v))) for k,v in json.load(sys.stdin).items()]' > "$ENVF"
[ "$(grep -c ^export "$ENVF")" -ge 5 ] || { echo "site2 env list came back short; rerun"; exit 1; }
echo "export VITE_API_URL=https://$NEW_EMP_HOST/api/v1" >> "$ENVF"
rm -rf "$WT/web/dist"; (cd "$WT/web" && source "$ENVF" && npm run build > "$RM/site2-build.log" 2>&1); rm -f "$ENVF"
mkdir -p "$RM/site2/web"; cp -R "$WT/web/dist" "$RM/site2/web/"
# Assertions: each must print OK
chk(){ grep -rqs "$2" "$1" && echo "OK $3" || { echo "FAIL $3"; exit 1; }; }
nochk(){ ! grep -rqs "$2" "$1" && echo "OK $3" || { echo "FAIL $3"; exit 1; }; }
chk   "$RM/site1/web/dist/assets"     "$NEW_WEB_HOST" "site1 JS has new host"
chk   "$RM/site1/web/dist/_headers"   "$NEW_WEB_HOST" "site1 CSP has new host"
chk   "$RM/site1/web/dist/_redirects" "$NEW_WEB_HOST" "site1 assisted W-4 proxies use new host"
nochk "$RM/site1/web/dist/_redirects" "cornerstone-payroll.onrender.com" "site1 redirects have no old host"
chk   "$RM/site2/web/dist/assets"     "$NEW_EMP_HOST" "site2 JS has new host"
chk   "$RM/site2/web/dist/_headers"   "$NEW_EMP_HOST" "site2 CSP connect-src has new host"
chk   "$RM/site2/web/dist/_redirects" "$NEW_EMP_HOST" "site2 redirects use new host"
# Prove the edge function ships: a DRAFT deploy (no --prod) from the site1 directory
DRAFT=$(cd "$RM/site1" && NETLIFY_SITE_ID=1b8a6258-1c42-4257-aed5-84616b44b504 npx -y netlify-cli@27.16.2 deploy --no-build --dir web/dist --json \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["deploy_id"])')
(cd "$RM/site1" && npx -y netlify-cli@27.16.2 api getDeploy --data "{\"deploy_id\":\"$DRAFT\"}") \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);print("edge_functions_present="+str(d.get("edge_functions_present")));assert d.get("edge_functions_present") is True'
echo PREBUILD_OK
```

`netlify build` does **not** honor the shell override: on Dec 12 the site's `VITE_API_URL` (set for all contexts) won, and the JS, `_headers` and `_redirects` named the old host. The script therefore rebuilds site1's `dist` with `npm run build` and the site's build-scoped variables (from `getEnvVars`, secrets and function-only variables skipped), with `VITE_API_URL` last, the same way site2 is built. The edge bundle from `netlify build` is kept, since the edge function names no API host. Don't set `VITE_API_URL` on the staff site before C10 instead: any production deploy before the window would then publish a staff site pointing at Oregon. The draft deploy is never published. Its context is `draft`, so the edge function skips signing there (it requires `production`); the check only proves the bundle shipped.

### 4.2 The window (every step names its owner: **L** = Leon at the keyboard, **V** = an independent verifier, Benjo or Mark)

Set once in the operator shell:

```bash
D=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll/tmp/deploy
OLD_WEB=srv-d74hd8v5r7bs73ctg8a0 OLD_WORKER=srv-d75lj8muk2gs73dbg5og OLD_EMP=srv-dc39dufavr4c73eoiavg
NEW_WEB=srv-dce6fot6e07s73dkclig NEW_WORKER=srv-dce6fpo473hc73brjpeg NEW_EMP=srv-dce6fql6e07s73dkcs6g
NEW_WEB_HOST=cornerstone-payroll-usw.onrender.com NEW_EMP_HOST=cornerstone-payroll-usw-employee-api.onrender.com
SHA=<full production SHA, the one deployed on all three Oregon services at D-3>
EMP_SITE=<employee site's production address, for example https://mosas.shimizu-technology.com>
RAPI() { curl -sS -H "Authorization: Bearer $RENDER_API_KEY" -H 'Content-Type: application/json' "$@"; }
RENDER_OWNER_ID=$(RAPI https://api.render.com/v1/services/$OLD_WEB | python3 -c 'import json,sys;print(json.load(sys.stdin,strict=False)["ownerId"])')   # workspace ID for the logs API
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
for s in $OLD_WEB $OLD_EMP $OLD_WORKER; do RAPI -X PATCH https://api.render.com/v1/services/$s -d '{"branch":"region-move/pinned"}' >/dev/null; done   # so no deploy or R1 resume builds a newer main
RAPI -X POST https://api.render.com/v1/services/$OLD_WORKER/suspend
```

Pin the old web and employee API **before** the `WRITE_MAINTENANCE` deploy. An env-only deploy still builds a commit: in rehearsal 2 an API deploy POSTed without `commitId` built the branch head and ran a migration merged minutes earlier (§10.6). When deploying through the API, also pass `{"commitId":"$SHA"}`. Before saving, confirm `SOLID_QUEUE_IN_PUMA=false` on the old web and employee API (it is today), so suspending the worker stops every job runner. If the D-2 plan chose to pause alarms, disable the CloudWatch alarm actions now (`aws cloudwatch disable-alarm-actions --region us-east-1 --alarm-names …`).

The admin POST below returns 503 on both hosts, because the maintenance middleware runs before routing. Probe until every POST returns `503` with `"code":"write_maintenance"`. In the rehearsal, the env deploy took about 93 s to reach Live, and the old instance answered a few more requests for up to about 30 s after that, so expect mixed 401/503 at first:

```bash
for h in cornerstone-payroll.onrender.com cornerstone-payroll-employee-api.onrender.com; do
  for i in 1 2 3; do curl -s -o /dev/null -w "$h %{http_code}\n" -X POST -H 'Connection: close' -H 'Content-Type: application/json' -d '{}' https://$h/api/v1/admin/departments; done; done
```

**C3. Drain (L).** Re-run the deploy check until `jobs_running=0` and `jobs_ready` stops changing. Wait at least 60 s after the last replacement instance is live. Meanwhile, in the runner, build the §3.1 restore list (`$L`) from the frozen source. It took 118 s cross-region in rehearsal 2, and doing it here takes it out of the outage.

**C4. Full stop, T0 (L).** Reads also write metadata (sign-in activity, access logs; see WRITE_MAINTENANCE "Scope"), so the final copy needs a hard stop. Turn on Render's maintenance page for the old web and employee API. It takes effect at once and needs no deploy:

```bash
for s in $OLD_WEB $OLD_EMP; do RAPI -X PATCH https://api.render.com/v1/services/$s -d '{"serviceDetails":{"maintenanceMode":{"enabled":true}}}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["serviceDetails"]["maintenanceMode"])'; done
curl -s -o /dev/null -w "%{http_code}\n" https://cornerstone-payroll.onrender.com/up   # expect 503 maintenance page
```

Rehearsed on Oregon staging: the PATCH shape above works, `/up` returned 503 within 1 s, and turning it off (`"enabled":false`) restored 200 within 1 s. Every path, API included, gets Render's **HTML** "Under Maintenance" page with a 503, not JSON, so open tabs show their generic error.

**The full outage starts here.** Record T0 in UTC and ChST.

**C5. Lock the old database (L, in the runner).** This guards against split-brain writes from any surviving connection. Terminate only app and owner sessions: Neon's own `cloud_admin` monitoring sessions can't be ended by the owner, which is `neon_superuser`, not a true superuser.

```bash
psql "$SRC_DIRECT_URL" -c "ALTER DATABASE <PROD_DB_NAME> SET default_transaction_read_only = on" \
  -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and usename in (current_user, 'payroll_app')"
psql "$SRC_DIRECT_URL" -Atc "show default_transaction_read_only"   # on (new session)
psql "$SRC_DIRECT_URL" -Atc "select usename, count(*) from pg_stat_activity where datname = current_database() group by 1"   # only this session and Neon system users
```

**C6. Final database copy (L: operator shell, then runner).** Suspend NEW_WEB and NEW_EMP and wait for `BOTH_SUSPENDED` (operator shell). End their sessions and confirm a count of `0` (runner). Then recreate the target database (operator shell, Neon API). All three steps are in §3.1 ("Recreating the target before the final copy"). Then run §3.1 steps 1b and 2. The `pg_dump` session reads normally under `default_transaction_read_only`. Target time: 8–14 min, including the suspend.

**C7. Final object delta (L, runner).**

- Re-run the Tax documents `aws s3 sync` and the R2 `rclone copy` + `rclone check`.
- Re-run `copy_versions.py` for both backup buckets **with the same D-3 manifests**, so only versions not already copied are copied.
- Re-run `verify_copy.py` on all three S3 pairs.

Target time: 3–6 min.

**C8. Verify (L runs, V reads).**

1. Run the §3.2 fingerprint `diff`; it must print `FINGERPRINT_MATCH`.
2. Resume NEW_WEB and NEW_EMP (suspended at C6) so they start fresh against the restored database. A resume is a **new deploy from the pinned branch** (§2.1 note); rehearsed at 79–102 s to Live. Wait for both to be Live with `[WriteMaintenance] enabled=true` in the logs.
3. Run the §3.2 app checks on **both** services:

```bash
for s in $NEW_WEB $NEW_EMP; do RAPI -X POST https://api.render.com/v1/services/$s/resume; done
# after both are Live:
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'bash -s' < $D/postcheck.sh
# NEW_EMP checks: run the §3.2 one-off job block (never over its 512 MB SSH shell)
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'cd /opt/render/project/src/api && bundle exec rails runner "puts EncryptedDataReadiness.verify!" && bundle exec rails operations:tax_document_backup:readiness'
```

Gate, as defined in §3.2:

- `enforced_tables` = EXPECT_RLS and `not_enforced: []`.
- **`isolated_runtime` `"ready":true` with `"failures":[]`.**
- Integrity ok on both. On NEW_WEB only, where the owner-SQL block runs: `invalid_idx=0`, `open_switches=none`, and the same `latest_migrations` as the source.
- Readiness FAIL lines limited to the allowed set in §3.2 (2025 and 2027 tax tables, the two Clerk MFA sample-token checks) **plus the expected worker-heartbeat FAIL**. On NEW_WEB, `Tax hosting regions match compliance policy` must pass, which needs the §2.3 region vars (`TAX_DATABASE_REGION=aws-us-west-2`).
- `EncryptedDataReadiness` prints `true`.

V independently checks one committed pay period's item count and gross/net totals against the C1 pre-freeze values, through a read-only session on the new database. Any mismatch stops the window and triggers rollback R1.

**The new worker does not start here.** Solid Queue's recurring jobs would immediately send invoice and portal emails, dispatch AIRE calendar and acknowledgement calls, and run `PortalUploadCleanupJob` (which deletes from R2). All of that would happen before the point of no return and would be repeated if R1 resumed the old worker. The worker starts at C13.

**C9.** (Removed: the worker now starts as part of C13.)

**C10. Switch the frontends (L).** First set `VITE_API_URL` on both Netlify sites to the new hosts, so any later build matches. Then publish the D-1 pre-builds from `/private/tmp/cornerstone-region-move/site1` and `site2`, the same directories that passed the D-1 assertions:

```bash
RM=/private/tmp/cornerstone-region-move
(cd $RM/site1 && NETLIFY_SITE_ID=1b8a6258-1c42-4257-aed5-84616b44b504 npx -y netlify-cli@27.16.2 deploy --prod --no-build --dir web/dist --json) | python3 -c 'import json,sys;print("site1",json.load(sys.stdin).get("deploy_id"))'
(cd $RM/site2 && NETLIFY_SITE_ID=bb4a2a1d-92cd-41e4-a3ce-a79649e9b9b2 npx -y netlify-cli@27.16.2 deploy --prod --no-build --dir web/dist --json) | python3 -c 'import json,sys;print("site2",json.load(sys.stdin).get("deploy_id"))'
```

Verify **both** live sites. `EMP_SITE` is set in the setup block at the top of §4.2. The loop splits each line with `read -r`, so it behaves the same in zsh and bash:

```bash
while read -r site host; do
  [ -n "$site" ] && [ -n "$host" ] || { echo FAIL missing site/host; break; }
  js=$(curl -s "$site/" | grep -oE '/assets/index-[A-Za-z0-9_-]+\.js' | head -1)
  curl -s "$site$js" | grep -q "$host" && echo "OK $site bundle -> $host" || echo "FAIL $site bundle"
  curl -sI "$site/" | grep -iE '^content-security-policy(-report-only)?:' | grep -q "$host" && echo "OK $site CSP -> $host" || echo "FAIL $site CSP"
done <<PAIRS
https://payroll.shimizu-technology.com $NEW_WEB_HOST
$EMP_SITE $NEW_EMP_HOST
PAIRS
```

Any `FAIL` stops the window. The employee site's CSP is enforcing, so a missing host there blocks every employee API call. The staff site's CSP is report-only. Also run the `edge_functions_present/context` check from `deploy_and_record.sh` on the new site1 production deploy ID; it must show `True production`. If a rebuild is needed during the window, the site2 build can take 20–35 minutes, which is beyond the downtime estimate.

**C11. Integrations (L).** These can run in parallel with C10.

- `aire-services`: set `CORNERSTONE_PAYROLL_EVENTS_URL` to the new host, then Save and deploy. AIRE's outbox retries events rejected during the window (backoff capped at 1 h).
- `cornerstone-tax`: set `PAYROLL_API_BASE_URL` to the new host, then Save and deploy.
- Resend → Webhooks: change the endpoint URL to `https://$NEW_WEB_HOST/api/v1/integrations/email_events` and keep the signing secret. **Don't send the test event yet**: `WRITE_MAINTENANCE` makes it return 503 until C13. The test is C14 step 8.
- Clerk: no change expected. Confirm in the Clerk dashboard that no webhook or redirect URL names an `onrender.com` host.

**C12. Monitoring (L).**

```bash
aws route53 list-health-checks --query 'HealthChecks[].[Id,HealthCheckConfig.FullyQualifiedDomainName,HealthCheckConfig.ResourcePath]' --output text
aws route53 update-health-check --health-check-id <web check> --fully-qualified-domain-name $NEW_WEB_HOST
aws route53 update-health-check --health-check-id <employee check> --fully-qualified-domain-name $NEW_EMP_HOST
```

The production checks use `/up` (Dec 12), so they stay unhealthy only while the Oregon services are suspended and turn healthy as soon as C13 makes them Live. A check on `/health/dependencies` would also wait for the worker heartbeat. The CloudWatch alarms in `us-east-1` keep their SNS targets; if their actions were disabled at C2, re-enable them at C14.

**C13. Start the worker and reopen writes: POINT OF NO RETURN (L, with V's sign-off).** Proceed only if C8, C10, C11 and C12 all passed. In this order:

1. **Start the worker.** It was built at D-3 on the production SHA and has been suspended with the hold start command ever since. Set the real start command **while it is still suspended**, then resume. The resume is itself a deploy from the pinned branch, so this is one deploy, not two:

   ```bash
   RAPI -X PATCH https://api.render.com/v1/services/$NEW_WORKER -d '{"serviceDetails":{"envSpecificDetails":{"startCommand":"bundle exec ruby bin/jobs"}}}' \
     | python3 -c 'import json,sys;print(json.load(sys.stdin)["serviceDetails"]["envSpecificDetails"]["startCommand"])'   # bundle exec ruby bin/jobs
   RAPI -X POST https://api.render.com/v1/services/$NEW_WORKER/resume -o /dev/null -w 'resume %{http_code}\n'      # 202
   for i in $(seq 1 60); do   # strict=False: Render's JSON carries raw newlines inside commit messages
     L=$(RAPI "https://api.render.com/v1/services/$NEW_WORKER/deploys?limit=1" | python3 -c 'import json,sys;d=json.load(sys.stdin,strict=False)[0]["deploy"];print(d["status"],d["commit"]["id"])')
     echo "$L"; case "$L" in live*) break;; *failed*|canceled*) echo STOP; break;; esac; sleep 10; done
   # the commit printed must equal $SHA; then in the NEW_WEB shell:
   ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com "cd /opt/render/project/src/api && bundle exec rails runner 'puts SolidQueue::Process.where(kind: \"Worker\", last_heartbeat_at: 2.minutes.ago..).count'"   # ≥ 1
   ```

   The old worker stays suspended, because only one worker may ever run. If the worker logs `Payroll worker held on revision …`, the start command didn't change: fix it before going on.

   Why the first version changed: it resumed, then PATCHed the command and POSTed a deploy in a retry loop. The rehearsal showed three problems. The resume already starts a deploy. Render's deploy reply has a raw newline in the commit message, so `json.load` failed and the loop counted every **successful** POST as rejected. Each "retry" then created a new deploy that cancelled the one before, 5 deploys in all. It still reached Live in 113 s and a heartbeat in 119 s, but only by luck. One cached worker deploy takes **37 s**; the D-3 hold build took 102 s.
2. Remove `WRITE_MAINTENANCE` on NEW_WEB and NEW_EMP, then Save and deploy.
3. Probe both hosts:

```bash
curl -s -o /dev/null -w "web %{http_code}\n" -X POST -H 'Content-Type: application/json' -d '{}' https://$NEW_WEB_HOST/api/v1/admin/departments       # 401
curl -s -o /dev/null -w "emp %{http_code}\n" -X POST -H 'Content-Type: application/json' -d '{}' https://$NEW_EMP_HOST/api/v1/kiosk/sessions          # not 503
curl -s https://$NEW_WEB_HOST/health/dependencies   # 200 "status":"ok" once the worker heartbeats
```

The employee API doesn't mount admin routes (`APP_PROCESS_ROLE=employee_web`), so an admin POST would return 404 there. Probe an employee-surface POST and expect a non-503 4xx. On the staging staff web the kiosk POST returned `503 write_maintenance` while frozen and **`401 kiosk_device_unauthorized`** once open (rehearsed). Staging has no employee API service, so confirm the same code on NEW_EMP at D-3. Reopening writes (an env-only deploy) took **100 s** from the deploy call to the first 401.

4. Rerun `production:readiness` on NEW_WEB and NEW_EMP. The heartbeat FAIL must be gone, leaving only the 2027-table FAILs.

**The full outage ends here.**

**C14. Smoke tests (L does them; V watches and checks).** Target time: 10–15 min.

1. `curl https://$NEW_WEB_HOST/up` → 200. `/health/dependencies` on both new hosts → 200 `"status":"ok"`. Both Route 53 checks are healthy. Re-enable the CloudWatch alarm actions if they were disabled.
2. The `deploy_and_record.sh` checks against `https://payroll.shimizu-technology.com`: POST `/api/v1/assisted_w4/sessions/abort` and `/redeem` return the same codes as the last deploy record, and the `/employees` deep link → 200.
3. Leon signs in to staff Payroll. The dashboard loads. Open the C8 pay period and check its totals. Download one existing pay stub PDF, which proves R2 reads from the new bucket.
4. Make a harmless write in a **demo** company (for example, edit a demo department name and revert it). The audit log row appears.
5. Sign in as a test employee on the employee site. The pay stub list and one PDF open.
6. In the Tax Practice Demo org, run the [TAX_STORAGE runbook](TAX_STORAGE_AND_MALWARE_SCANNING.md) §6 step 4. EICAR → `infected`; a clean PDF → `tax_vault/`. This proves GuardDuty works in `us-west-2`.
7. On the new worker: `operations:storage_backup:run` and `operations:tax_document_backup:run` → `succeeded`, with copied ≈ 0 because the metadata was preserved. The queue probe (`operations:queue_probe:enqueue`/`status`/`cleanup`) passes. `operations:error_alert:test` sends an email to both recipients.
8. Resend → Webhooks → **send a test event** to the new endpoint; expect `2xx`, and it appears in the web logs. The AIRE outbox drains, so the window's 503s are now accepted.
9. Write a deploy-style record for the move in `tmp/plan-audit-20261130/rls/GO_NO_GO_CHECKLIST.md`.

**C15. Retire the old front door and repoint the deploy kit (L), T+30 after C14 passes.**

- Suspend the old web and employee API (`…/suspend`). Open tabs and kiosk tablets get errors and must be refreshed. Message the timekeeping kiosk sites (`TIMEKEEPING_PHONE_CLOCK.md`) to reload.
- The old database stays read-only, and nothing is deleted.
- **Update the local deploy kit now, not at D+14,** so the next deploy (for example the privacy-policy PR) targets Oregon:
  - Copy `deploy.sh`, `deploy_and_record.sh`, `deploycheck.sh` and `postcheck.sh` in `tmp/deploy/` to `*.bak-<date>-singapore`. Keep `postcheck_emp.sh` for future employee API checks.
  - Replace the three service IDs and `ssh.singapore.render.com` with the Oregon IDs and `ssh.oregon.render.com`.
  - Run Oregon deploys with `EXPECT_ISOLATED=1`, so the isolated-runtime check is always enforced.
  - Update `tmp/deploy/README.md`.
  - The `.bak` copies are what R2 uses.

**C16. Publish the Oregon privacy wording (L does it; V checks), after C15.** Skip this step if the window rolled back: until the move holds, the privacy texts must keep saying Singapore.

**Dec 12 note:** `main` also carries #1246 and #1255, which were held for the move. Deploying #1228 deploys them too. Decided: C16 runs in the first post-move deploy on the morning of Dec 13, after the verifier's checks, with the legal versions dated 2026-12-13.

1. Mark PR #1228 ready, merge it, and deploy it with `deploy_and_record.sh` (now pointed at Oregon by C15; set the Oregon services back to `main` first, per the §2.1 note). This ships the staff Privacy Policy and the employee site file `/legal/employee-privacy-2026-12-13.html`, and points `/privacy` at it. The `2026-12-11` files stay live at their own URLs.
2. Check the live employee legal pages against the merged repo. Each line must print `match`:

```bash
R=/Users/leonshimizu/Desktop/ShimizuTechnology/cornerstone-payroll; git -C "$R" fetch -q origin
for f in employee-privacy-2026-12-13.html employee-terms-2026-12-11.html; do
  live=$(curl -fsS "$EMP_SITE/legal/$f" | shasum -a 256 | cut -d' ' -f1)
  repo=$(git -C "$R" show "origin/main:web/deploy/employee/legal/$f" | shasum -a 256 | cut -d' ' -f1)
  [ "$live" = "$repo" ] && echo "$f match" || echo "$f MISMATCH"
done
curl -fsS "$EMP_SITE/privacy" | grep -q 'hosted in the United States (Oregon)' && echo "/privacy match" || echo "/privacy MISMATCH"
curl -fsS https://payroll.shimizu-technology.com/privacy -o /dev/null -w "staff privacy %{http_code}\n"   # 200; open it and read "Where it is stored"
```

3. Publish the new Employee App Terms version the same way `2026-12-11` was published. The Terms text didn't change, so `TERMS_URL` and `TERMS_FILE` stay on the `2026-12-11` Terms file. Only the version and `PRIVACY_URL` are new:

```bash
ssh -o BatchMode=yes $NEW_WEB@ssh.oregon.render.com 'cd /opt/render/project/src/api && \
  VERSION=2026-12-13 STATUS=approved \
  TERMS_URL=/legal/employee-terms-2026-12-11.html \
  PRIVACY_URL=/legal/employee-privacy-2026-12-13.html \
  TERMS_FILE=../web/deploy/employee/legal/employee-terms-2026-12-11.html \
  bundle exec rails employee_terms:publish && \
  bundle exec rails runner "v = EmployeeTermsVersion.current; puts [v.version, v.status, v.terms_url, v.privacy_url].join(%q( ))"'
```

   Expect `Recorded Employee App Terms 2026-12-13 (approved).`, then `2026-12-13 approved /legal/employee-terms-2026-12-11.html /legal/employee-privacy-2026-12-13.html`. (#1228 is re-dated from 2026-12-12 to 2026-12-13 before merging.)
4. **Every employee is asked to accept again.** A new row replaces the live one at once, so each signed-in employee sees the Terms prompt at their next sign-in. Sign in as the test employee: the prompt appears, Help → Privacy Notice opens the `2026-12-13` notice, and accepting it works.
5. Send the pilot client the `2026-12-13` pilot agreement (`docs/legal/final/pilot-carve-out-first-admin-2026-12-13.md`) and tell Cornerstone. Its §4.2 requires notice to the employer and pilot users when a new Privacy Notice version is published.

### 4.3 Downtime estimate

Re-estimated from the Dec 11 staging rehearsal (§10.1). "Measured" means timed on Oregon staging. The production copy runs Singapore → Oregon, which staging could not time without touching the production Neon project. Its row is an estimate until the D-3 dry run.

| Phase | Low | High | Basis |
|---|---|---|---|
| C2–C3 read-only (staff can still look things up) | 10 min | 15 min | env deploy to Live 93 s, then the drain wait |
| C4–C13 **full outage** | | | |
| C4 maintenance page + C5 lock | 1 | 3 | measured: PATCH takes effect in ≤ 1 s; lock and terminate are instant |
| C6 suspend new services, recreate target, dump/restore | 5 | 7 | measured: suspend ≤ 1 s, recreate 6–8 s, **Singapore → Oregon copy 272 s** (160 MB, Dec 12 evening; 207–213 s earlier). The list step (181 s) runs at C3 |
| C7 object delta + verify | 2 | 6 | R2 measured: 83 s job (copy 15 s, byte check 34 s). S3: bulk copy 1,965 s done; the delta re-runs the same scripts |
| C8 fingerprint, resume new services, checks on both, V's totals check | 8 | 12 | measured: fingerprint ≈ 10 s, resume deploy 79–102 s, readiness 6–10 s per run |
| C10–C12 frontends (pre-built), integrations, monitoring (in parallel) | 6 | 12 | measured: Netlify publish 70 s per site |
| C13 start worker, reopen (env deploys in parallel), probes, readiness rerun | 5 | 8 | measured: worker deploy 37 s, heartbeat +1 min, reopen 100 s |
| Margin for human handoffs between L and V | 5 | 8 | |
| **Full outage total** | **≈ 35 min** | **≈ 60 min** | was 45–75 |
| C14 smoke tests (system open) | 10 | 15 | |

Book 2 hours. Rehearsal 2 measured the cross-region copy at 213 s. The D-3 dry run repeats it from a production snapshot branch into the new project. If it exceeds 8 minutes, put the difference into the C6 row before Leon approves the date.


### 4.4 Tonight's window: who does what (Dec 12, from about 21:00 ChST)

Plain list for the first window. **L** = Leon at the keyboard (his logins or his go), **V** = the verifier, **A** = an agent working through the Render, Neon and Netlify APIs and Render one-off jobs, on L's go for every production change. The lead's AWS work is "A (lead, CloudShell)". Scripts are in `tmp/deploy/region-move/` on Leon's Mac (git-ignored): `c5_lock.sh`, `c6_copy.sh`, `r1_unlock.sh` and `r2_copy.sh` run on the runner `cornerstone-region-move-runner` (`srv-dced9349v7es73amd330`). `c8_web.sh`, `c8_emp.sh` and `c13_heartbeat.sh` run as one-off jobs on NEW_WEB and NEW_EMP.

**Changes from §4.2 for tonight:**
- **No Oregon service runs before C13.** All three Oregon services stay suspended on their hold builds of the pinned SHA. The C8 checks run as one-off jobs on those builds, the way the D-3 dry run did (§10.7). At C13, `WRITE_MAINTENANCE` is removed and the worker command is set while they are suspended, then all three resume together.
- **C6 needs no suspend and no recreate.** The Oregon database is empty and nothing can connect to it. The C6 job starts at C3: it builds the restore list during the drain, waits until it sees the C5 lock, then copies and fingerprints.
- **S3 copy and delta:** A (lead, CloudShell), with the manifests in `$HOME`. The bulk copy is done (below), so C7 copies about one night of new backup versions. **R2 delta:** A, with `r2_copy.sh` on the runner; the bulk copy is done.

**Bulk object copies, done Dec 12 before the window:**

| Pair | Who | Copied | Verify | Time |
|---|---|---|---|---|
| Tax documents `-sg1` → `-usw2` | A (lead, admin CloudShell) | 2 objects (`aws s3 sync`) | `verify_copy.py` `problems=0` | |
| Tax backups `-sg1` → `-usw2` | A (lead, admin CloudShell) | 2 versions (`copy_versions.py`) | `--versions --lock` `problems=0` | |
| Payroll backups → `-usw2` | A (lead, admin CloudShell) | 924 versions | `--versions --lock` `problems=0` | 1,500 s |
| S3 total | | | | **1,965 s**, done 05:41Z |
| R2 `cornerstone-payroll` → `cornerstone-payroll-wnam` | A (runner) | 924 objects, 143,480,130 bytes, server-side | `rclone check --download --one-way`: 0 differences, 924 matching | copy 56 s, check 45 s |

The manifests (`$HOME/m_tax_backups.json`, `$HOME/m_payroll_backups.json`) and both scripts stay in that CloudShell for C7. No copy-user access key was created.

| Step | What happens | Who | Leon at keyboard? | Expected time |
|---|---|---|---|---|
| C1 | Quiet gate (`deploycheck.sh` over SSH to the old web, read-only), plus `open_shifts` (§10.9); record `inflight_by_company` and one committed pay period's totals for V (the agent verifier tonight, §10.9) | A runs, **L decides go** | **yes**, go/no-go | 2 min |
| C2 | Old web, employee API and worker pointed at `region-move/pinned`. `WRITE_MAINTENANCE=true` + message on the old web and employee API, deployed with `commitId`. Old worker suspended. Probe until `503 write_maintenance`. Optional: CloudWatch alarm actions off (A, lead, CloudShell) | A | **yes**, go for the first production change | 3 min (deploy 93–100 s) |
| C3 | Drain until `jobs_running=0`. **Start the C6 job on the runner now** (builds the list, 117 s, then waits) | A | no | 3–5 min |
| C4 | Render maintenance mode on the old web and employee API. **Outage starts (T0)** | A | **yes**, go | under 1 min |
| C5 | `c5_lock.sh` on the runner: source database read-only, app sessions ended | A | no | under 1 min |
| C6 | The waiting C6 job sees the lock, copies, fingerprints: needs `FINGERPRINT_MATCH` | A | no | 5 min (copy 272 s, fingerprint 9 s) |
| C7 | S3: Tax documents sync, `copy_versions.py` with the same manifests, `verify_copy.py` × 3. R2: `r2_copy.sh` (copy + byte check). Runs in parallel with C6 | A (lead, CloudShell) for S3; A for R2 | no | S3 about 2 min, R2 about 2 min, in parallel |
| C8 | `c8_web.sh` job on NEW_WEB and `c8_emp.sh` job on NEW_EMP (suspended services, pinned build). Gate per §4.2 C8. V compares the C1 pay period totals with the copy | A runs, **V reads** | **yes**, with V: pass or R1 | 5–8 min |
| C10 | Set `VITE_API_URL` on both Netlify sites, publish the D-1 pre-builds, check bundle, CSP and edge function | A | **yes**, go | 3–4 min |
| C11 | `aire-services` and `cornerstone-tax` env + deploy (A). Resend webhook URL change and Clerk check (dashboards) | A + **L** | **yes**, Resend and Clerk dashboards | 3–5 min, parallel with C10 |
| C12 | Route 53 health checks → new hosts | A (lead, CloudShell) | no | 2 min |
| C13 | **Point of no return.** NEW_WORKER real start command; remove `WRITE_MAINTENANCE` on NEW_WEB and NEW_EMP; resume all three (one deploy each, pinned SHA); heartbeat job; probes (web `401`, employee kiosk `401 kiosk_device_unauthorized`, `/health/dependencies` ok on both); readiness rerun | A runs, **L and V sign off** | **yes**, go | 5–7 min. **Outage ends** |
| C14 | Staff sign-in, pay period totals, one pay stub PDF, demo write (L). Employee sign-in (L, test employee). Tax demo EICAR (L). Worker ops tasks as NEW_WORKER jobs and the deploy record (A). Resend test event (L) | **L**, V watches, A | **yes** | 10–15 min |
| C15 | T+30: suspend the old web and employee API (A). Message the kiosk sites (L). Repoint the deploy kit (A) | A + L | **yes**, kiosk messages | 10 min |
| C16 | Privacy wording and Terms publish (#1228), only if the window held | L or the lead (workers never merge) | **yes** | 15 min |

Expected outage, C4 to the end of C13: **about 30–40 minutes** (C4–C6 7 min; C8 5–8; C10–C12 5–8, parallel; C13 5–7; handoffs 5–8). The whole evening, C1 to C16, is about 1.5–2 hours.

**R1 before C13:** A runs `r1_unlock.sh` on the runner and the §5 R1 steps; L decides.
---

## 5. Rollback

**Point of no return: C13, when the new worker starts and writes reopen on Oregon.** Until then, the old database is a frozen, complete copy. No Oregon job has run or sent anything outward, and no writes were accepted. The Oregon database holds only readiness's check rows and any sign-in or access-log rows from page loads between C10 and C13, since `WRITE_MAINTENANCE` still serves GETs, and those can write that metadata. R1 abandons the Oregon database, so those rows don't matter, and the next attempt recreates it at C6.

**R1 — before C13 (any failed check):** about 15 minutes, no data loss.

1. Keep the new web and employee API in `WRITE_MAINTENANCE`, then suspend them. The new worker was never started.
2. If C10 ran: restore both Netlify sites to the recorded pre-cutover deploy IDs (`npx netlify-cli@27.16.2 api restoreSiteDeploy --data '{"site_id":"<id>","deploy_id":"<old>"}'`), then set `VITE_API_URL` back to the old hosts.
3. Revert the `aire-services` and `cornerstone-tax` env vars, the Resend webhook URL and the Route 53 hosts.
4. Unlock the old database, then end every session opened while it was locked. Those sessions, including idle PgBouncer server connections behind the `-pooler` endpoint, stay read-only otherwise:

   ```bash
   # The session must override the lock it is removing, or ALTER fails with
   # "cannot execute ALTER DATABASE in a read-only transaction" (rehearsal finding).
   PGOPTIONS='-c default_transaction_read_only=off' psql "$SRC_DIRECT_URL" -v ON_ERROR_STOP=1 \
     -c "ALTER DATABASE <PROD_DB_NAME> RESET default_transaction_read_only" \
     -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and usename in (current_user, 'payroll_app')"
   psql "$SRC_DIRECT_URL" -Atc "show default_transaction_read_only"   # off
   ```
5. Turn off maintenance mode on the old web and employee API (PATCH `enabled:false`), and remove `WRITE_MAINTENANCE` (Save and deploy). Resume the old worker. The resume is a deploy from `region-move/pinned`, set at C2, so it rebuilds the production SHA. Set its branch back to `main` after the window. then run `postcheck.sh` over the Singapore SSH address and the C1 probe. Re-enable the CloudWatch alarm actions if they were disabled.
6. Record why it failed. The Oregon resources stay up for the next attempt.

**R2 — after C13, first 72 hours:** emergency use only, and Leon decides. Prefer a forward fix: the Oregon stack has its own PITR and a Neon branch restore takes minutes. A true return to Singapore means rerunning §4.2 in reverse: freeze Oregon, then dump and restore into a **fresh** Singapore database, because the old one is missing every write since C13. It is not allowed once real tax-return data exists, because that would put the data back in Singapore.

**Hard point of no return: decommission at D+14** (next paragraph). After that, Singapore no longer holds a copy.

**Decommission at D+14** (Leon approves first): delete the old Render services and the Singapore Key Value. Delete Neon project `royal-haze-68941541` after a final Neon branch snapshot is no longer needed (see Q6). Delete the ap-southeast-1 GuardDuty plan and role. Empty and delete the four `ap-southeast-1` buckets; the Object Lock buckets need the retention to lapse, or an admin with `s3:BypassGovernanceRetention`. Delete the old R2 bucket. Run IAM stage 2 and delete the runner and the copy user. Remove the old hosts from the staging deny-lists and from the prep-PR host lists. Delete the `tmp/deploy/*.bak-<date>-singapore` copies; C15 already repointed the scripts. **Gate:** Live Tax Practice for Organization #1 must not activate until this decommission is done.

---

## 6. Cost delta

Prices are list prices as I understand them; verify each on the vendor's pricing page at execution time.

| Item | Today (Singapore) | After (Oregon) | Monthly delta | One-time |
|---|---|---|---|---|
| Render web Standard, worker Standard, employee API Starter | $25 + $25 + $7 | same plans, same prices | $0 | Overlap D-3 to C15: about 4 days × $57/mo ≈ **$8** |
| Render Key Value (rate limit) | Free | **Starter $10/mo** (one Free instance per workspace, and Singapore's stays until D+14) | **+$10** | – |
| Render staging pair (suspended when idle) | billed only while running | same | $0 | rehearsal hours ≈ $2 |
| Render runner (Starter, D-3 to D+1) | – | $7/mo prorated | $0 | ≈ $2 |
| Neon (same per-unit rates in every region; [neon.com/pricing](https://neon.com/pricing)) | 1 project | 1 project | $0 | Two projects for 14 days. Storage about 0.2 GB × $0.35 ≈ $0.10. After C15, confirm the old project's compute has autosuspend on, so it scales to zero during the hold. |
| S3 Standard storage (< 2 GB across 4 buckets) | ~$0.025/GB-mo | ~$0.023/GB-mo | ≈ −$0.01 | duplicate storage for 30 days of retention: cents |
| Inter-region transfer Singapore → Oregon (S3 + Neon dump, < 1 GB) | – | – | – | ≈ $0.10 |
| GuardDuty Malware Protection (per GB scanned + per object; Tax volume is near zero before go-live) | ~$0 | ~$0 | $0 | – |
| R2 (storage $0.015/GB-mo, no egress fees) | ~136 MiB | same | $0 | cents during overlap |
| Netlify, Clerk, Resend, PostHog, Route 53 | unchanged | unchanged | $0 | – |
| **Total** | | | **≈ +$10/month** | **< $25** |

After D+14, the Oregon Key Value could drop to Free to save the $10. I don't recommend it: Free has no persistence and tight connection limits, and switching means another URL change.

The real cost is people's time: about 1 day of preparation, half a day for the rehearsal and a 2-hour window for Leon plus a verifier.

---

## 7. Latency impact from Guam

**Measured Dec 11, 2026** from Leon's Mac in Hagåtña over Starlink (AS14593), 5–6 samples each, using `curl -w` against AWS regional endpoints:

| Path | Singapore (`ap-southeast-1`) | Oregon (`us-west-2`) |
|---|---|---|
| TCP connect, EC2 regional endpoint (≈ 1 round trip) | 74–99 ms | 193–326 ms |
| HTTPS time to first byte, S3 regional endpoint | 236–439 ms | 630–902 ms |
| Today's `cornerstone-payroll.onrender.com/up` TTFB (Cloudflare edge → Singapore origin) | 294–371 ms | – |
| Staging `/up` TTFB, new connection, median of 15 (Dec 11 rehearsal) | 274 ms | 408 ms |
| Staging request on a reused connection, `/up` (what a browser sees after the first call) | 121 ms | 251 ms |
| Staging Rails app → Neon `select 1`, same region | – | 2.1 ms median |

**Reasoned estimate for office fiber** (GTA, Docomo or IT&E), not measured:

- Light in fiber covers about 200 km per ms, so each 1,000 km of cable adds about 10 ms to the round trip.
- Guam to Singapore is about 4,700 km in a straight line and about 5,500–6,000 km by cable. Minimum RTT is about 55–60 ms; 70–110 ms is typical with routing.
- Guam to Oregon goes through Hawaii, about 6,100 + 4,100 km ≈ 10,200 km. Minimum RTT is about 100 ms; 110–150 ms is typical.
- Guam carriers often send Asian traffic through Japan or the US mainland, which shrinks the difference.

Starlink appears to leave Guam through an Asian gateway, which is why Oregon looks much worse from this Mac than it is likely to look on office fiber.

Per-page results from the rehearsal are in §10.3.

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
| Two workers run recurring jobs at once, or Oregon jobs send emails, AIRE calls or R2 deletes before the point of no return | The old worker is suspended at C2. The new worker starts only at C13, the point of no return. |
| Hard-coded hosts in code (`brand.rb`, CSP, finalize default) | Prep PR. |
| Old tabs, the installed staff PWA and kiosk tablets keep calling the old API | The staff service worker is network-first for navigation (`web/public/sw.js`), so a reload fixes it. C15 suspends the old hosts so stale clients fail visibly instead of reading stale data. Message the kiosk sites. |
| AIRE events rejected during the window | The AIRE outbox retries with backoff. C14 step 8 confirms it drained. |
| Render's maintenance-mode API field name differs from the PATCH shown | Proven on Oregon staging Dec 11 (§10.1). The fallback is the dashboard toggle. |
| A Render resume deploys a newer `main` than production (resume = new deploy from branch head) | All Oregon services and the old worker run from `region-move/pinned` at the production SHA (§2.1 note). C13 checks the deployed commit. |
| Rails checks over SSH OOM-kill a 512 MB Starter service (seen on staging) | NEW_EMP checks run as a Render one-off job, or NEW_EMP is raised to Standard for the window (§3.2). |
| R1 unlock fails because the unlocking session is itself read-only | R1 step 4 sets `PGOPTIONS='-c default_transaction_read_only=off'` (proven on staging). |
| A new service deploys against an empty database (`db:safe_prepare` loads the schema, `pg_restore` then fails, and the RLS boot check fails) | Services are reserved suspended with no database env at D-14. The first deploy comes after the D-3 dry-run restore. At C6 they are suspended before the target is recreated. |
| Fingerprint misses an RLS object in `rls_admin` (kill switch row or grant), so `payroll_app` cannot boot | The fingerprint covers `public` and `rls_admin`: schema ACLs, owners, function config and the owner's `rolbypassrls`. C8 also requires `isolated_runtime` ready. |
| Pooled connections (PgBouncer) and prepared statements | `DB_PREPARED_STATEMENTS=false` is checked by the env script. The rehearsal runs Solid Cache, Queue and Cable against the Oregon `-pooler` endpoint. |
| A Neon cold start on the first request after C13 | The copied `default_endpoint_settings` keep production's autosuspend. If production never suspends, the new endpoint is warm from the C6 restore onward. |
| An outside party allowlists Render Singapore's outbound IPs | Asked at D-10. Oregon IPs are different; get any allowlist updated before the window. |
| Alert storm during the window | Recipients are warned at D-2, or alarm actions are paused from C2 to C14. |
| Netlify publish with a stale env | C10 checks the live bundle and the edge-function `production` context. |
| R2 `wnam` is a location **hint**, not a guarantee | See Q2. |
| The new Neon project starts with empty PITR history | It fills over 7 days. The old project (frozen) stays as the recovery point until D+14. Update the RECOVERY_DRILL target project before the Jan 5–9 drill. |
| The Jan 5–9 recovery drill and the Feb tabletop reference Singapore | RECOVERY_DRILL.md and BACKUPS_AND_ALERTS.md now say Singapore until the Dec 19 move and Oregon after it. Point the drill at the new Neon project before Jan 5. |

### 8.2 Guam mirror code (48 USC 1421i)

Guam's income tax is a mirror of the US Internal Revenue Code. Under 48 USC 1421i(e), "United States" in the mirrored code can read as "Guam" when applied to Guam taxpayers and Guam returns. A strict reading could treat Guam-only return information under the Guam mirror of §7216 as allowed to stay "in Guam", not in "the United States". Counsel needs to answer this (`gate-p4-a1`). It does not block the move. Oregon hosting meets the federal rule for federal returns (Forms 941 and W-2 filed with the IRS/SSA, and federal individual returns), and is plainly better than Singapore under either reading. No major cloud provider offers a Guam region, so "keep it in Guam" is not a practical hosting option.

### 8.3 Needs Leon

| # | Question | Recommendation |
|---|---|---|
| Q1 | The legacy `cornerstone-tax` app keeps its database in Neon `ap-southeast-2` (Sydney), stores files in S3 bucket `cornerstone-accounting-documents` (`ap-southeast-2`) and runs on Render Singapore. Does it hold client tax documents or intake data? | **Database checked Dec 12: yes, it holds tax return records and document metadata** (§11.2). It needs its own move plan (separate repo) before Tax season. The bucket itself is still to be checked, without opening files. |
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
6. **Things to prove that the window relies on:**
   - the runner image tools;
   - the Render maintenance-mode PATCH, the suspend/resume calls and the `suspended` poll;
   - the worker flow from D-3 and C13: hold-command build, then resume, start-command PATCH, cached redeploy and heartbeat, with timings;
   - `copy_lifecycle.sh` against the real buckets;
   - `postcheck_emp.sh` on the staging employee service, if one exists, or on NEW_EMP at D-3;
   - the `pg_restore --exit-on-error` result on Neon (any `cloud_admin` object);
   - the exact code returned by the employee-surface POST probe (C13);
   - Solid Cache, Queue and Cable against the `-pooler` endpoint with `DB_PREPARED_STATEMENTS=false`;
   - `SHOW timezone` = `UTC`;
   - the D-1 pre-build assertions run against the staging site.
7. **Clean up:** suspend the rehearsal staging services. Delete the rehearsal Neon project after cutover, when staging moves to a branch of the new production project.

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

- The isolated runtime. A staging copy refreshed from production carries the RLS policies (rehearsal 2: `phase: enforced`, all tables enforced, policies and grants in the fingerprint), but staging's `payroll_app` is NOLOGIN and staging has no `RLS_DATABASE_URL`, so `isolated_runtime` never runs. Only the D-3 production dry run (§3.1–3.2) proves `isolated_runtime` against a copy.
- Production Clerk, because staging uses the development instance.
- The production Netlify edge function context.
- The Resend webhook, Route 53 checks and GuardDuty in `us-west-2` (C14 step 6 covers GuardDuty on the night).
- AIRE production delivery.
- The behavior of real staff tabs and kiosk tablets.

C14 covers these on the night, and R1 is the safety net.

---

## 10. Staging rehearsal results (Dec 11–12, 2026)

Run against the Oregon staging copy only: Neon `snowy-meadow-56858387` (`aws-us-west-2`, endpoint `ep-soft-dream-are1lh2g`), Render `cornerstone-payroll-staging-usw` (`srv-dcdnkua9lscs73fhs7u0`) and its worker (`srv-dcdnmgq9lscs73fi1e40`), and Netlify `cornerstone-payroll-staging-usw`. The database steps used that copy as the source and a scratch database, `rehearsal_target`, on the same endpoint as the target. The scratch database was deleted afterwards. No production service, bucket, DNS record or env var was read or written, and nothing connected to the production endpoint `ep-bold-lab`. The Singapore staging web was resumed twice, only for the speed measurements, then suspended again. Each resume ran its normal pre-deploy (`db:safe_prepare`, no pending migrations) against the Singapore staging branch (`ep-summer-bird`), which lives inside the production Neon project. No dump was taken from that branch, so the Singapore → Oregon copy time is still an estimate.

### 10.1 Measured steps

| Plan step | What ran | Time | Result |
|---|---|---|---|
| D-3 first deploy of current `main` on the Oregon copy | resume → deploy `919c53bc2`, pre-deploy migrations | 120 s (second try) | First try failed in pre-deploy: the copy needed `payroll_child_companies:backfill` before migration `20261126070000` (§10.4). |
| §3.1 step 0 / 1b | host, database, user and timezone checks; `pg_db_role_setting` | seconds | No per-database or per-role settings. Timezone `GMT`. |
| §3.1 recreate target | Neon `DELETE` + `POST` database, then poll operations | 2 s + 4 s | Works. Calls return before operations finish, so poll. |
| §3.1 step 2 copy | `pg_dump -Fc \| pg_restore --exit-on-error` from the Oregon Render shell, 109 MB | 37 s | Stops on 2 `cloud_admin` DEFAULT ACL entries. With the TOC list: exit 0. |
| §3.2 fingerprint | both sides, then `diff` | ≈ 5 s per side | 5 false ACL mismatches until `acldefault()` normalization; then `FINGERPRINT_MATCH` (2,217 lines, 344 tables). |
| C2 `WRITE_MAINTENANCE` on | env PUT + deploy | 93–95 s to Live | POSTs return `503 write_maintenance` once the old instance drains, within about 30 s after Live. |
| C4 Render maintenance mode | PATCH `maintenanceMode.enabled` true, then false | ≤ 1 s each | HTML 503 page on every path, API included. |
| C5 lock / R1 unlock | `ALTER DATABASE … default_transaction_read_only`, on the scratch database | instant | Lock works and `pg_dump` still reads. **Unlock as first written fails**; fixed with `PGOPTIONS` (§5 R1). |
| §3.1 suspend + poll | `/suspend`, poll `suspended` | ≤ 1 s | Works. |
| D-3 worker hold build | hold start command, resume | 102 s to Live | Logged `Payroll worker held on revision a903e4b45…`. |
| C13 worker start (as first written) | resume, PATCH command, deploy retry loop | 113 s to Live, 119 s to heartbeat | Worked, but created 5 deploys (§4.2 C13 explains). A single cached deploy is 37 s. |
| C13 reopen | delete `WRITE_MAINTENANCE`, deploy | 100 s to first 401 | `/health/dependencies` `{"status":"ok"}` with the worker up. |
| C10 frontend | `npm run build` with the new `VITE_API_URL`; D-1 assertions; Netlify publish; live bundle and CSP check | build 65 s, publish 70 s | All assertions `OK`. The staff build bakes the API host into JS, `_headers` and `_redirects`. |
| Resume of a suspended service | Singapore staging web | 79 s | A resume is a new deploy from the branch head (`service_resumed`), not a restart. |

### 10.2 Plan corrections (all applied above)

1. **Resume deploys the branch head.** Pin every Oregon service, and the old worker from C2, to `region-move/pinned` (§2.1 note, C2, R1). `main` moved during the rehearsal (#1202 merged), and the resumed worker built the newer commit.
2. **C13 worker start** rewritten: set the start command while suspended, then resume, for one deploy. Parse Render JSON with `strict=False`.
3. **R1 unlock** needs `PGOPTIONS='-c default_transaction_read_only=off'`.
4. **Restore** always uses the TOC list that drops Neon's two `cloud_admin` DEFAULT ACL entries. It is no longer a contingency.
5. **Fingerprint** compares effective ACLs through `acldefault()` and checks UTC equivalence (Neon reports `GMT`).
6. **Neon database API** calls need an operations poll before the next step.
7. **NEW_EMP checks** must not run Rails over the 512 MB SSH shell: it OOM-killed the staging web. Use a one-off job, or raise NEW_EMP to Standard for the window.
8. **Kiosk probe code** with writes open is `401 kiosk_device_unauthorized`, on the staff web. Confirm it on NEW_EMP at D-3.
9. **Render command fields** live under `serviceDetails.envSpecificDetails`.
10. **Render's runtime has pg 18.7 tools,** a fallback runner for the database copy; S3 and R2 still need the runner image.
11. **Staging uses `staging:readiness`,** not `production:readiness`. Staging has no RLS, so the staging rehearsal can't prove RLS (§9).

### 10.3 Perceived speed (Dec 12, from Leon's Mac)

Setup: Oregon staging ran current `main` (`cb9e3306d`, which includes the speed work #1201–#1205 and #1212) with a matching Netlify build. Singapore staging ran its `staging-v2` build (`515ad6236`, about 3,000 commits older). Both used the same data. Each figure is the median of 8 interleaved runs. One run times each request wave in parallel on reused connections, the way the browser loads the page. The figures cover the API critical path after sign-in; the Netlify static shell is the same CDN for both.

| Page | Singapore, old build (waves) | Oregon, `main` (waves) |
|---|---|---|
| Home `/app` | 2.0 s (3), of which the dashboard report is 1.6 s | 2.9 s (2), of which the dashboard report is 2.5 s |
| Pay periods | 0.66 s (3) | 0.90 s (2) |
| Pay run, committed | 1.9 s (5 + a JS chunk) | 1.4 s (3) |
| Employee overview | 0.51 s (3) | 0.87 s (2) |

What the numbers say:

- **Network cost of Oregon:** about **+130–170 ms per sequential round trip** from Leon's Mac (`/up` on a reused connection: 121 ms vs 251 ms). The app reaches its database in 2 ms in Oregon, so queries do not get slower.
- **#1212 cut a round trip from every page.** `main` now loads `/auth/me` and `/companies` together, then the page's own data. Home, Pay periods and the employee page pay the extra cost twice, about **+0.3 s**. The pay run pays it three times, about **+0.5 s**. Even so, the pay run on `main` from Oregon (1.4 s) is faster than the old build from Singapore (1.9 s).
- **Most of the remaining Oregon-vs-Singapore gap on staging is server time, not distance.** Sequential requests with no other load: `employees/:id` 145 ms vs 37 ms, `pay_periods/:id` 173 ms vs 85 ms, `reports/dashboard` 3.3 s vs 1.4 s. These come from `main`'s code against the older build, on a 0.5-CPU Starter instance. Production runs `main` on Standard, so measure those three endpoints on production after the move, or on staging at the same build, before blaming the region.
- **The biggest "feels slow" item is the Home dashboard report** (1.4–3.3 s of server time), whatever the region. Making it cheaper, or loading it after the rest of Home, would help more than the move costs.

How to repeat this: mint a short-lived session for the staging tester through the Clerk **development** instance's backend API (`POST /v1/sessions`, then `POST /v1/sessions/{id}/tokens`), keep the token in a private file, time the page waves in §10.3 against both hosts, and read server time from the Render logs (`Completed … in Nms`). Revoke the session afterwards. Never paste the token or a sign-in ticket into a browser URL or a chat.

### 10.4 Staging clone gaps found

The Oregon copy was cloned from the Singapore staging branch, which was last refreshed on Oct 25, 2026. Production has since run one-off tasks that staging never got:

- `payroll_child_companies:backfill`, needed before migration `20261126070000`. It ran on the Oregon copy during this rehearsal, as a temporary pre-deploy step that was then removed.
- `employees:encrypt_contractor_eins` (230 rows on staging). It was not run, so `staging:readiness` fails only on `persisted encrypted data can be decrypted`.

Refresh the staging clone from production (per `STAGING_ENVIRONMENT.md`) before the D-7 rehearsal, so staging runs the production SHA on production-shaped data. **Resolved Dec 12 by rehearsal 2 (§10.6):** the copy taken after the `673d53315` production deploy needed no backfill, and `EncryptedDataReadiness` printed `true`.

### 10.5 Go/no-go checklist for Leon

Answer each before approving a date. Any "no" moves the date.

| # | Check | Owner | Status Dec 12 |
|---|---|---|---|
| 1 | Speed work merged and deployed to production (#1201–#1205, #1212) | Lead | merged; measured on staging at `cb9e3306d` |
| 2 | Q2 decided (R2 `wnam` or S3 for Payroll PDFs) and Q1 checked (legacy `cornerstone-tax` data) | Leon | Q2 decided Dec 12: R2 `wnam`. Q1: database checked (§11.2), holds tax data; S3 bucket still to check |
| 3 | Prep PR merged: hosts, deny-lists, CSP, `region: oregon` (§4.1 D-14) | Lead | PR open Dec 12; staging deny-list env done |
| 4 | Staging clone refreshed from production, and §9 rehearsal re-run end to end with §10 fixes | Lead | **done Dec 12** (§10.6): refreshed from production at `673d53315`, `FINGERPRINT_MATCH` apart from the staging-only role line, clone tasks and `staging:readiness` pass, C2–C13 rehearsed with timings |
| 5 | Latency measured from the Cornerstone office and one phone (§7), with the per-page cost accepted (about +0.3–0.5 s per page from Leon's Mac) | Leon | Leon's Mac only |
| 6 | Home dashboard report cost understood: fix before the move, or accept it | Leon | measured, not fixed |
| 7 | D-3 dry run: production copy into Oregon, `FINGERPRINT_MATCH`, RLS `isolated_runtime` ready, cross-region copy time recorded (≤ 8 min, or §4.3 updated) | Lead | **done Dec 12** (§10.7): `FINGERPRINT_MATCH` with no exceptions; RLS 270 enforced, `isolated_runtime` ready (Tax 25, Website 6); copy 207 s + list 117 s, so C6 ≈ 4 min with the list at C3. §4.3 stands |
| 8 | NEW_EMP checks proven without SSH Rails (one-off job or Standard plan) | Lead | **done Dec 12** (§10.7): one-off job on NEW_EMP itself (Starter, `employee_web`, production env, `673d53315`) ran `rls:status`, `isolated_runtime`, `db:integrity` and the encrypted-data check against the Oregon copy in 61 s. Kiosk probe code moves to C13 |
| 9 | `region-move/pinned` branch on the production SHA; all Oregon services on it | Lead | **done Dec 12 06:05Z** (§10.8): `region-move/pinned` = `673d53315`, read from the live puma environ; all three Oregon services on it with hold builds. **Re-pinned 09:00Z** to `e180f7b64` after production's 19:00 ChST deploy: hold builds, Netlify pre-build and rollback IDs redone (§10.8). Re-pin if production deploys again before the window |
| 10 | Verifier (Benjo or Mark) booked; staff, MoSa's, JMC and AIRE told; no payday, deposit or filing deadline within 48 h | Leon | open |
| 11 | New paid resources approved: Oregon Key Value Starter (+$10/mo), four `us-west-2` buckets, GuardDuty plan, runner | Leon | approved Dec 12. Render services, Key Value and Neon project created (§11.1). AWS step 2 done Dec 12: GuardDuty `us-west-2` plan, bucket policies, IAM stage 1 and the copy user (§11.3). R2 `wnam` bucket is with the lead. Runner `cornerstone-region-move-runner` created Dec 12 (§10.8) |

### 10.6 Rehearsal 2 (refreshed copy, Dec 12)

Run on Dec 12, 2026, 03:21–03:50 UTC (13:21–13:50 ChST), after production deployed `673d53315`. The source was a **child branch of the production branch**, `rehearsal2-snapshot-20261212` in `royal-haze-68941541`, created at 03:22:41Z with an endpoint sized like `ep-bold-lab` (0.25–8 CU). Its reader role `rehearsal_reader` was created through the Neon API on that branch only. The branch, its endpoint and the role were deleted at 03:30:44Z, after the fingerprint. Nothing connected to `ep-bold-lab`, and no production service, env var, DNS record or bucket was touched. The target was the Oregon staging database (`snowy-meadow-56858387`, `ep-soft-dream-are1lh2g`). Every database and Rails step ran as a Render one-off job on the suspended staging worker (2 GB), never over an SSH shell. The source URL reached the job as a temporary staging env var, removed after the copy, because a job's start command is printed in its logs.

Before the refresh, the old staging copy was kept as Neon branch `pre-refresh-2026-12-12` (`br-royal-breeze-arq7m1nf`, no compute). Delete it by **Dec 26, 2026**, or after the D-7 rehearsal if that comes first.

| Plan step | What ran | Time | Result |
|---|---|---|---|
| D-3 worker hold build | hold start command set while suspended, resume | 44 s to Live | One deploy, on `673d53315`; logged `Payroll worker held on revision 673d533…`. Suspended again. |
| Snapshot | Neon child branch + endpoint, then branch-only role | 4 s + 2 s | Role has `bypassrls=true` and `pg_read_all_data`; production's own roles unchanged. |
| §3.1 suspend check, recreate target | both staging services `suspended`; Neon `DELETE` + `POST` database with operations poll | 8 s | `OPS_DONE` after each call. |
| §3.1 step 0 / 1 / 1b | hosts, users, timezone; `payroll_app` (staging: NOLOGIN); `pg_db_role_setting` | 4 s | Source 159 MB, PG 17.12, `GMT`; no per-database or per-role settings. |
| §3.1 restore list | `pg_dump \| pg_restore -l`, Singapore → Oregon | **118 s** | Exactly 2 `cloud_admin` lines; 7,889 entries. Now built at C3 (§4.2). |
| §3.1 step 2 copy | `pg_dump -Fc \| pg_restore --exit-on-error -L` | **213 s** | Exit 0 and 0. Target 138 MB. |
| §3.2 fingerprint | both sides, then `diff` | 8.6 s + 1.8 s | 2 differences, both explained: Neon's `cloud_admin` default ACL differs between projects (now skipped), and staging's `payroll_app` is NOLOGIN. Re-run after the fix: identical except that line. 371 tables, 580 migrations, max `20261212100100`, `invalid_idx=0`, `timezone_utc=true`. |
| Clone: quarantine dry run / APPLY | `staging:clone:quarantine` | 45 s / 34 s per job (task 7 s) | Quarantined 176 failed queue jobs, 10,487 recurring executions, 38 recurring tasks, 5 processes, 2 reminder configs, 1 bootstrap dispatch (held through the manifest), 2 cable tickets. |
| Clone: migrate | `db:safe_prepare` | 34 s per job (task 12 s) | Nothing pending at the production SHA. |
| Clone: configure dry run / APPLY, verify | `staging:clone:configure`, `staging:clone:verify` | 29 s / 34 s per job | `containment_complete=1`. |
| Clone: checks before the worker | `rls:status`, `db:integrity`, `EncryptedDataReadiness`, `staging:readiness` | 49 s per job | **RLS `phase: enforced`, 270 tables, `not_enforced: []`**, integrity ok, encrypted data `true`. Readiness failed only on the worker heartbeat, as expected. |
| C2 + C8 resume with `WRITE_MAINTENANCE` | env set while suspended, then one resume | **99 s** to Live (pre-deploy 38 s) | `[WriteMaintenance] enabled=true` on boot. Admin and kiosk POSTs return `503 write_maintenance` (two 502s right after Live). `/health/dependencies` `degraded` (no worker). |
| C4 Render maintenance mode | PATCH on, then off | 1.2 s / 0.9 s | HTML "Under Maintenance" 503 on every path. |
| C10 frontend | `npm ci` + staging build with the new snapshot time and SHA; assertions; Netlify publish to the staging site | npm 8 s, build 79 s, publish 49 s | All 8 assertions `OK`; live bundle, snapshot time and CSP point at the staging API. |
| C13 worker start (corrected) | real start command set while suspended, one resume | **41 s** to Live; Solid Queue started at +50 s; heartbeat at or before +88 s | One deploy, no cancelled deploys (rehearsal 1 created 5). 2 workers with a recent heartbeat. 48 jobs performed, no errors or blocked outbound calls. |
| C13 reopen | delete `WRITE_MAINTENANCE`, deploy | **100 s** to first 401 | Kiosk POST `401 kiosk_device_unauthorized`; `/health/dependencies` 200 `ok`. |
| C13 readiness rerun | `staging:readiness` | 77 s per job | All 9 checks `PASS`, including the worker heartbeat. |
| Clean up | suspend web and worker, poll | ≤ 5 s | Both `suspended`. Temporary env vars removed. Worker keeps its real start command. |

Not rehearsed this time: the C5 lock and the R1 unlock (the branch-only role can't `ALTER DATABASE`; rehearsal 1 proved both), §3.3 objects, the C14 sign-in smoke tests, and an employee API (staging has none).

**What changed in the plan (applied in place):**

1. **Fingerprint section 8** reads the database owner from `pg_database` instead of `current_user`, so a dump run as a reader role compares equal (§3.2).
2. **Fingerprint section 7** skips Neon's `cloud_admin` default ACLs, which differ between Neon projects. Same-project copies hid this in rehearsal 1, and the production target is a different project (§3.2).
3. **Build the restore list at C3,** not C6. Cross-region it took 118 s on top of the 213 s copy (§3.1, §4.2 C3, §4.3).
4. **Pin the old web and employee API at C2,** not just the old worker, and pass `commitId` on every API deploy. Main moved twice during this run: the resume built `ad56749a5` (#1238), and the reopen deploy built `27651a104` (#1081), whose pre-deploy ran a new migration on the staging copy (§4.2 C2).
5. **Take the D-3 dry-run source from a child branch** with a branch-only role, so the fingerprint compares a frozen snapshot and no owner password is needed (§3.1).
6. **The cross-region copy is measured:** §4.3's C6 row is now 4–7 min, from a 2–5 min estimate inside 4–9.

**State left behind:** the staging data is the production snapshot of 2026-12-12 03:22:41Z. The staging API is on `27651a104`, one migration ahead of production, because of correction 4. The worker and the staging frontend (`cornerstone-payroll-staging-usw.netlify.app`, deploy `6b1cc2228ae61e8187f9f687`) are on `ad56749a5`. Both Render services are suspended. Tester edits made on the old copy are gone; tell the testers before they next sign in.


### 10.7 D-3 dry run results (Dec 12)

Run on Dec 12, 2026, 04:23–04:40 UTC (14:23–14:40 ChST), approved by Leon ahead of the Dec 19 cutover. Production was live on `673d53315`.

**Source and safety.** The source was a child branch of the production branch, `d3-dryrun-snapshot-20261212` (`br-odd-hall-a1z1cqwj`, created 04:28:28Z at LSN `1/274BA268`), with an endpoint sized like `ep-bold-lab` and a reader role created through the Neon API on that branch only. The branch, endpoint and role were deleted at 04:35:53Z. Nothing locked or connected to `ep-bold-lab`, and no Singapore service, env var, DNS record or bucket changed. Reading the Singapore employee API's env (to copy it per §2.3) and the services' live commits were the only production reads besides the snapshot.

**No Oregon service served or ran jobs.** NEW_WEB and NEW_WORKER were not touched: still 0 env vars, no build, suspended. NEW_EMP was built with a hold start command: a few-line `python3` HTTP responder that answers `held` on every GET, with no Rails and no database. It never ran Rails as a server. Every database and Rails step was a one-off job on NEW_EMP. The source and target URLs and the `payroll_app` password reached those jobs as temporary env vars, removed after use; no secret appeared in a start command or a log.

| Plan step | What ran | Time | Result |
|---|---|---|---|
| NEW_EMP first build | hold start command set while suspended, resume (built `main`, `cb3fc7096`), then deploy `{"commitId":"673d53315…"}` | 123 s + 58 s | Live on the production SHA; `/up` returned `held`. Suspended again. A deploy to a suspended service returns `400 cannot deploy suspended service`, so the commit deploy needs the resume first. |
| Snapshot | child branch + endpoint, branch-only role | 5 s + 2 s | Role has `bypassrls=true` and `pg_read_all_data`. |
| C6 recreate target | Neon `DELETE` + `POST` `neondb` on `autumn-mouse-51694980`, operations poll | 7 s | Empty: `dst_tables_before=0`. |
| §3.1 step 0 / 1b | hosts, users, versions, timezone; `pg_db_role_setting` | 4 s | Source 160 MB, PG 17.12 both sides, `GMT`. No per-database or per-role settings. |
| §3.1 step 1 | `CREATE ROLE payroll_app LOGIN … NOBYPASSRLS`, then the password | seconds | The role was created, but setting the password from a SCRAM verifier failed: Neon accepts only plaintext passwords. A second job set it as plaintext over TLS through psql `\getenv`. It then logged in as `payroll_app`: `bypassrls=false`, `rls_admin` readable. §3.1 step 1 is corrected. |
| §3.1 restore list | `pg_dump \| pg_restore -l`, Singapore → Oregon | **117 s** | Exactly 2 `cloud_admin` lines; 7,889 entries. |
| §3.1 step 2 copy | `pg_dump -Fc \| pg_restore --exit-on-error -L` | **207 s** | Exit 0 and 0. Target 138 MB. |
| §3.2 fingerprint | both sides, then `diff` | 7.4 s + 1.4 s | **`FINGERPRINT_MATCH`**, no exceptions: 2,614 lines, 371 tables, 580 migrations (max `20261212100100`), `invalid_idx=0`, `timezone_utc=true`. |
| §2.3 env (NEW_EMP only) | GET the Singapore employee API's 52 vars, PUT 55 on NEW_EMP | seconds | Parity: 48 copied verbatim, all `match`, including `RAILS_MASTER_KEY` and `SECRET_KEY_BASE`. Overrides: `DATABASE_URL` (new pooled host, new owner password), `RLS_DATABASE_URL` (new direct host, new `payroll_app` password), `RACK_ATTACK_REDIS_URL` (Oregon Key Value), `R2_BUCKET_NAME` (`cornerstone-payroll-wnam`). New: `WRITE_MAINTENANCE=true`, `TAX_DATABASE_REGION=aws-us-west-2`, `RENDER_REGION=oregon`. `SOLID_QUEUE_IN_PUMA=false`, `DB_PREPARED_STATEMENTS=false`, `DB_POOL_MAX=3`, `RLS_CONTEXT_GUARD_MODE=raise`, no `TZ`, no Singapore host left. |
| §3.2 NEW_EMP checks (one-off job, Starter plan) | `rls:status`, `isolated_runtime`, `db:integrity`, `EncryptedDataReadiness`, Tax region settings | **61 s** | `commit=673d53315`, `role=employee_web`. RLS `phase: enforced`, **270** tables, `not_enforced: []`, guard `raise`, kill switch off. **`isolated_runtime` `ready:true`, `failures:[]`, Tax 25, Website 6.** Integrity verified. Encrypted data `true`. No `tax_practice_settings` rows. |
| Wipe | Neon `DELETE` + `POST` `neondb`, then a check job | 4 s | `tables=0`, `payroll_app` still LOGIN, NOBYPASSRLS. |

The count is 270, not 272, because the snapshot is the `673d53315` schema. #1081's tables arrive with the next production deploy, and the C8 gate compares against `EXPECT_RLS` at the pinned SHA.

**Copy time against §4.3.** With the list built at C3, C6 is suspend (≤ 1 s) + end sessions + recreate (7 s) + copy (207 s) + fingerprint (9 s) ≈ **4 min**. If the list can't move, add 2 min. Both fit the 8-minute bound, so §4.3's C6 row (4–7 min) stands. Two runs a few hours apart agree: 213 s and 207 s for the copy, 118 s and 117 s for the list.

**Decision on the copy: wiped.** C6 deletes and recreates the target database at the cutover, so nothing reuses this copy. With the Oregon services held off it, nothing needed it either. The database was emptied at 04:38:52Z. Neon keeps 7 days of history for the branch, so the copy stays restorable from history until about Dec 19 04:39 UTC. It is held under the same Neon organization and access as production. `payroll_app` and its password remain; the password exists only in NEW_EMP's `RLS_DATABASE_URL`.

**What this changes for D-1 and the window:**

1. **Oregon services start only after C6.** The database is empty, so NEW_WEB and NEW_EMP must not boot before the C6 copy, and NEW_WEB's pre-deploy `db:safe_prepare` must not run against the empty database.
2. **D-1 hold builds.** When `region-move/pinned` is set, give NEW_WEB and NEW_EMP a build on the pinned SHA the same way NEW_EMP got one here: the hold responder as start command, and NEW_WEB's pre-deploy command blanked. Resume, wait for Live, suspend, then restore `bundle exec puma` and `bundle exec rails db:safe_prepare`. Build NEW_WORKER with its hold command, as §4.1 already says. One-off jobs at C8 then have a build to run on.
3. **NEW_WEB and NEW_WORKER env.** Copy from their Singapore twins per §2.3, including the region vars. Take the `payroll_app` password from NEW_EMP's `RLS_DATABASE_URL`.
4. **Kiosk probe code on NEW_EMP** needs a running service, so it moves to C13 (expect `401 kiosk_device_unauthorized`, as on staging).


### 10.8 D-1 and D-0 prep (Dec 12)

Done Dec 12, 04:55–06:30 UTC, for a window the same evening. Nothing changed on the Singapore services, production env vars or DNS; production was read (env vars, live commit, the read-only deploy check) only.

| Item | What was done | Result |
|---|---|---|
| Pin | `region-move/pinned` created at `673d53315cfc1692c7bb528b614828fbf9cf1228`, the `RENDER_GIT_COMMIT` of the live puma processes on the old web (read over SSH). Production's 16:00 ChST deploy was refused by the quiet gate, so production stayed on that SHA. | NEW_WEB, NEW_WORKER and NEW_EMP point at the branch. If production deploys again before the window, re-pin and repeat the hold builds and the Netlify pre-build. |
| NEW_WEB and NEW_WORKER env | Copied from the old web (72 vars) and old worker (62) with every §2.3 override: database URLs to `autumn-mouse` (owner pooled and direct; `payroll_app` with the password NEW_EMP holds), Oregon Key Value (web), `EMPLOYEE_API_URL`, `R2_BUCKET_NAME=cornerstone-payroll-wnam`, the four `usw2` buckets with `*_REGION=us-west-2`, `TAX_DATABASE_REGION=aws-us-west-2`, `RENDER_REGION=oregon`, and `WRITE_MAINTENANCE=true` on the web. | Parity: web 58 and worker 50 vars copied verbatim, all `match`, `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` included. No value names a Singapore host, bucket or region. `SOLID_QUEUE_IN_PUMA=false` and `DB_PREPARED_STATEMENTS=false` where set; no `TZ`. |
| Hold builds | Web and employee API: the hold responder as start command; web pre-deploy set to a no-op `echo` (the API sets it at `serviceDetails.preDeployCommand`; an empty string is ignored). Worker: the plan's hold command. All three resumed together, then suspended. | Live on the pinned SHA: web 147 s, worker 119 s, employee API 38 s, each logging its `held on revision 673d53315…` line. No Rails process ran. Web and employee API start commands and the web pre-deploy restored. |
| Runner | `cornerstone-region-move-runner`, a Background Worker on the public `postgres:17-bookworm` image (no Dockerfile repo needed). Jobs install `awscli`, `rclone` and `boto3` in 50 s. An image service runs a job's command without a shell, so the job command uses `bash -c echo${IFS}<base64>\|base64${IFS}-d\|bash`. | `pg_dump` 17.12, `aws-cli` 2.43, `rclone` 1.60, `boto3` 1.26. |
| Window scripts | `c5_lock.sh`, `c6_copy.sh` (started at C3: builds the list, waits for the lock, copies, fingerprints), `r1_unlock.sh`, `r2_copy.sh`, `c8_web.sh`, `c8_emp.sh`, `c13_heartbeat.sh` in `tmp/deploy/region-move/`. | Rehearsed together on staging through the runner: list in 3 s, `LOCK_SEEN` within 1 s of the lock, copy exit 0/0, `FINGERPRINT_MATCH`, then the unlock `read_only=off`. |
| S3 bulk copy | A (lead, admin CloudShell); no copy-user keys exist. | See §4.4: all three pairs `problems=0`, 1,965 s. |
| R2 bulk copy | `rclone copy` + `rclone check --download --one-way` from the runner, with the existing R2 credentials. | 924 objects, 143,480,130 bytes, 0 differences. Copy 56 s, check 45 s. |
| `postcheck_emp.sh` | Created in `tmp/deploy/` from the first six lines of `postcheck.sh` (§3.2). | No `MIGRATION_DATABASE_URL` line. |
| Netlify D-1 pre-build | `tmp/deploy/region-move/prebuild.sh 673d53315…` (the §4.1 script) into `/private/tmp/cornerstone-region-move/site1` and `site2`. First run: `FAIL site1 JS has new host`, because `netlify build` kept the site's own `VITE_API_URL`. Fixed in §4.1 by rebuilding site1's `dist` with `npm run build` and the site's build-scoped vars. No Netlify setting changed and nothing was published. | Second run `PREBUILD_OK` in 550 s: all 7 assertions `OK`, draft deploy `edge_functions_present=True`. Neither build names a Singapore host. Don't reboot the Mac before the window. |
| Netlify rollback IDs | Published deploys before the window: staff site `6b1cbc8ec985247e1bfec348`, employee site `6b1cbd0a13be074690a53b47`. | Superseded by the re-pin below. |

**Re-pin to `e180f7b64` (Dec 12, 08:57–09:12 UTC).** Production deployed `e180f7b64fe93b97229d9df57df0e1cd55c0d4b7` at about 19:00 ChST, on all three Singapore services (Render deploy list, read only). It adds migration `20261211080000`: two timekeeping tables (`timekeeping_period_locks`, `timekeeping_shift_auto_closures`), their guard functions and triggers, and FORCE RLS on both. Production now has 581 migrations, still with max `20261212100100`. Everything that depends on the commit or the schema was redone:

| Item | What was done | Result |
|---|---|---|
| Pin | `region-move/pinned` fast-forwarded `673d53315` → `e180f7b64` (`--force-with-lease` on the old SHA). | The three Oregon services follow the branch; nothing else changed on them. |
| Hold builds | Web and employee API start command set to the hold responder while suspended (the API takes it at `serviceDetails.envSpecificDetails.startCommand`; a top-level `envSpecificDetails` is accepted with `200` and ignored). Web pre-deploy set to the no-op `echo`. Worker kept its hold command. All three resumed, which deployed the branch head, then suspended. | Live on `e180f7b64`: web `dep-dcegpcs9v7es73b1g7lg` 61 s, worker `dep-dcegpd49v7es73b1g9qg` 36 s, employee API `dep-dcegpdc9v7es73b1gbtg` 40 s (build cache warm). Each logged its `held on revision e180f7b64…` line. No Rails process ran. Web `bundle exec puma` + `bundle exec rails db:safe_prepare` and employee API `bundle exec puma` restored; worker keeps its hold command until C13. |
| Netlify pre-build | Old `site1` and `site2` folders deleted first: `prebuild.sh` copies `dist` into an existing folder, so stale `673d53315` assets would have stayed. Then `prebuild.sh e180f7b64…`. | `PREBUILD_OK` in 314 s: all 7 assertions `OK`, draft deploy `edge_functions_present=True`. Neither build names `cornerstone-payroll.onrender.com` or `cornerstone-payroll-employee-api.onrender.com`. Log: `tmp/deploy/region-move/prebuild-e180.log`. |
| Netlify rollback IDs | Read the published deploys after production's deploy. | **Staff site `6b1d0ac341bbdac8676556ad`, employee site `6b1d0b784036d59f304b0593`.** Use these for C10 rollback. |
| C8 gate | `EXPECT_RLS` recomputed from `api/lib/rls_tables.rb` at `e180f7b64`. | **272** (was 270 at `673d53315`). Expect 581 migrations, max `20261212100100`, at C6 and C8. |
| C6 restore | Checked the new migration for anything the C6 restore handles differently. | Nothing new: the check constraints use built-in functions only, and the triggers and policies restore after the data, like the existing guards. The C6 fingerprint covers them. No restore rehearsal was re-run. |
| Window scripts | `c5_lock.sh`, `c6_copy.sh`, `c8_*.sh`, `r1_unlock.sh`, `r2_copy.sh`, `c13_heartbeat.sh` checked for SHA or schema values. | None hard-coded; no change. |

Re-pin again, and repeat this table, if production deploys before C2.

### 10.9 Gaps closed before the window (Dec 12, 19:40–20:05 ChST)

Leon asked to close every open item before tonight's window rather than list them. Nothing in Singapore changed. Production was only read: Render deploy lists and env var names, two read-only SQL sessions over SSH (audit and kiosk activity), and a child branch as the copy source.

| Gap | What ran | Time | Result |
|---|---|---|---|
| R2 delta (C7) | `r2_copy.sh` on the runner, as at C7 | 83 s job: copy 15 s, byte check 34 s | 3 new objects copied. Both buckets 927 objects, 143,684,320 bytes; `rclone check`: 0 differences. |
| C3 → C5 → C6 → R1 at production size, Singapore → Oregon | Source: child branch `window-rehearsal-20261212` of production (snapshot 09:40:04Z, 0.25–8 CU endpoint). The runner ran the window scripts with the source host swapped to the branch and `EXPECT_SRC_EP` set to it, so a slip could not reach production. Target: the real, empty Oregon database, as at C6. | 512 s end to end (second run) | First run: **C6 aborted** (below). Second run, with the lock landing at 60 s, in the middle of the list: list 181 s, `LOCK_SEEN` 2 s after `LIST_READY`, copy **272 s** (exit 0 0), fingerprint 9 s, **`FINGERPRINT_MATCH`** (2,632 lines, 373 tables, 581 migrations, max `20261212100100`, `invalid_idx=0`). R1 unlock 18 s, `read_only=off`. |
| C8 at `e180f7b64` | `c8_web.sh` on NEW_WEB and `c8_emp.sh` on NEW_EMP, one-off jobs on the hold builds, against that copy | 44 s and 55 s | Both: RLS `enforced`, **272** tables, `not_enforced: []`, guard `raise`; `isolated_runtime` ready (Tax 25, Website 6, no failures); integrity verified. Web: same latest migrations as the source, `forced_tables=303`, `one_flag_tables=0`, `open_switches=none`, encrypted data `true`, tax storage, backup and GuardDuty scanner `configured`, `[WriteMaintenance] enabled=true`. Readiness: only the allowed set (§3.2) plus the heartbeat. |
| Clean up | Neon delete and create `neondb` on `autumn-mouse`; empty check on the runner; child branch deleted | 6 s + 11 s | `tables=0`, `payroll_app` login, no bypass, no database settings. `window-rehearsal-20261212` no longer listed. |

**Fixed: C5 killed C6's list.** C5 terminates every session of the owner role and `payroll_app`. The C6 job's list `pg_dump` runs as the owner and was still running at 150 s, so C5 killed it, and C6 stopped with `ABORT_CLOUD_ADMIN_NOT_2`. On staging the list took 3 s, so the two never overlapped; cross-region it takes 117–181 s. In the window this would have failed C6 after the outage started. Now `c6_copy.sh` sets `PGAPPNAME=region-move-c6`, and both C5's terminate and C6's `src_app_sessions` count skip that application name (the old scripts are kept as `*.bak-pre-appname`). The second run above proves the fix.

**Readiness allowed set (corrected in §3.2 and C8).** The plan allowed only the 2027 tax tables, but NEW_WEB and NEW_EMP also fail `2025 payroll tax tables are verified` and both Clerk MFA sample-token checks. Those come from the code and the date and from `CLERK_MFA_SAMPLE_TOKEN_FILE`, which is unset on the old web too, so they are not move regressions.

**Kiosk punches.** The production audit log had 45 rows in the 19:00 ChST hour: kiosk clock events up to 19:09, shift review decisions, and the 19:00 deploy's release notes. `open_shifts=0` at 19:36. In the last 14 days, kiosk punches also happened between 22:00 and 00:59. Any punch between C2 and C13 gets `503`. At C1, add `select count(*) from timekeeping_shifts where clocked_out_at is null` to the gate. If it isn't 0, note which companies; the verifier fixes those shifts the next day.

**Not rehearsable before the window:**
- **S3 delta (C7):** needs the admin AWS session (CloudShell, A lead). The bulk copy ran the same scripts at full size (1,965 s, `problems=0`). The delta can be timed now, because it writes only to `usw2` buckets nothing reads yet.
- **C13 kiosk probe and C14 sign-ins** need live Oregon services. Covered by the agent verifier below and Leon's own sign-ins.

**Sign-ins on Leon's Mac (checked read-only, 20:00 ChST):**

| Tool | Check | Result |
|---|---|---|
| Render | `render whoami`; API key in `~/.render/cli.yaml`; SSH to the old web (C1 gate) | OK |
| Neon | API key file; `GET` the Oregon project | OK (200). `neonctl` isn't installed and isn't needed. |
| Netlify | `netlify status`; D-1 draft deploy | OK |
| GitHub | `gh auth status` | OK |
| AWS | `aws sts get-caller-identity` | The Mac's default profile is the limited `rails-dentist-uploader` user, in the same account. Window AWS steps (C7 S3, C12 Route 53, alarm actions) run in the lead's admin CloudShell, which needs Leon's console sign-in to stay active. |
| Resend, Clerk | dashboards (C11) | Browser sign-ins only Leon can check: open both before C1. |

**Verifier without a live person (V steps tonight):** a second agent session, separate from the operator, with T3's preview tools.
- **C1:** record `inflight_by_company` and one committed pay period's item count and gross and net totals (read-only).
- **C8:** the same query on the new database through the C8 job; the agent compares line by line and reports match or mismatch to Leon. A mismatch means R1.
- **C10:** open both sites in a preview tab. API calls go to the Oregon hosts, there are no CSP errors, the edge function answers, and `/privacy` loads.
- **C13:** the probes and the readiness rerun.
- **C14:** Leon signs in himself, in the preview tab or his own browser: staff sign-in, pay period totals, one pay stub PDF, and the test employee's sign-in. The agent reads the pages and the console and records the results.

**What the verifier checks on Dec 13:**
1. Sign in to the staff site. The last committed pay period for two or three clients shows the totals you expect.
2. Open one pay stub PDF and one check PDF: both download.
3. Timekeeping: shift review shows Saturday's punches. Fix any shift opened or closed during the window (about 21:30–22:30). Ask one kiosk site to clock in once.
4. One export or report downloads.
5. An email arrives: an invitation or notification to yourself.
6. One employee signs in to the employee app and sees their stubs.
7. Anything that looks different from Friday: write it down and tell the lead. The agent checks the 03:30 backup into `cornerstone-payroll-backups-usw2` and the overnight jobs.

**S3 lifecycle rules (recommendation):** copy, don't author. Run `copy_lifecycle.sh` (§2.1) in the admin CloudShell **before C13**, so the rules exist before the app writes its first Oregon object, then run the posture check and diff the rules for each pair. If the scan bucket has no source rule, add the 1-day `scan/` expiry. Add nothing the source doesn't have. Copied versions start their 30-day Object Lock and the 90-day noncurrent clock at copy time, so old backups can live up to about 90 days longer in Oregon. That only lengthens retention, and the Singapore buckets keep their own rules until decommission. A Gemini second read agreed, and added two checks, now in §2.1: assert the 90-day rule on `cornerstone-payroll-backups-usw2`, and compare normalized `Rules` only.


### 10.10 The move (Dec 12, 2026, 20:13–21:06 ChST)

Run from one operator session with Leon's go at every L step, relayed by the lead. The lead read the C1, C3, C6 and C8 logs independently before relaying "pass" at C8. Operator scripts and logs: `tmp/deploy/region-move/window/` (`c1.sh` … `c15.sh`, `CLOUDSHELL.md`, `logs/`), git-ignored on Leon's Mac.

| Step | UTC | Measured | Result |
|---|---|---|---|
| C1 quiet gate | 10:13 | 41 s | `jobs_running=0`, `jobs_ready=0`, no open shifts, live `e180f7b64` on all three. The 2-hour rule failed only because of the agent-run Harbor Finch #14 demo audit (last row 19:17 ChST); quiet override recorded with Leon's approval. Verifier baseline: 109 committed periods, 1,489 items, gross 1,107,102.90, net 882,375.89. |
| C2 read-only | 10:19–10:22 | web deploy 94 s | Old services pinned to `region-move/pinned`, old worker suspended, `WRITE_MAINTENANCE` + message deployed with `commitId`. 12 consecutive probes `503 write_maintenance` on both hosts. |
| C3 drain, start C6 job | 10:22–10:23 | 1 min | `jobs_running=0` twice; frozen totals identical to C1. C6 job started. |
| C4 maintenance page, **T0** | 10:27:48 | < 1 s | `/up` 503 on both old hosts. |
| C5 lock | 10:28:05 | 18 s job | `read_only=on`, 5 app sessions ended; the C6 job's session kept (fix below). |
| C6 copy | 10:28–10:32:45 | list 182 s (at C3), copy **271 s**, fingerprint 7 s | **`FINGERPRINT_MATCH`**: 2,632 lines, 373 tables, 581 migrations. |
| C7 R2 / S3 | 10:29 / 10:37–11:13 | R2 44 s; S3 copies + two verifies a few minutes; payroll-backups content check 264 s | R2 0 differences (927 objects). S3: `copied_now=0` on both backup buckets, `problems=0` on Tax documents and Tax backups. Payroll backups: 924/924 content match, accepted as the close-out (lesson 3). |
| C8 checks | 10:33–10:35 | web 61 s, employee API 44 s, totals 35 s | RLS 272, `not_enforced: []`, `isolated_runtime` ready, integrity verified, readiness only the allowed set, **`V_TOTALS_MATCH`** (C3 vs Oregon byte-identical). |
| C10 frontends | 10:38–10:40 | about 2 min | Pre-builds published (staff `6b1d244263ad669f1ef9db02`, employee `6b1d244e0fc0805d7d0be296`), edge function `True production`, 6/6 bundle and CSP checks on the staff site, `mosas` and `harborfinch`. |
| C11 integrations | 10:38–10:41 | 55 s and 66 s | `aire-services` and `cornerstone-tax` env changed and redeployed on their own live commits. Resend webhook endpoint moved through the API (same events, signing-secret fingerprint unchanged). Clerk: no `onrender.com` URL anywhere. |
| C12 Route 53 | about 10:42 | | Both checks (`/up`) now name the Oregon hosts. |
| C13 reopen | 10:48:01–10:52:07 | worker 39 s, web 45 s to Live | Writes reopened at **10:48:46**. 2 workers with a heartbeat at +2 min; web `401`, kiosk `401 kiosk_device_unauthorized`, `/health/dependencies` ok on both; readiness only the allowed set. |
| C14 checks | 10:52–10:57 | ops job 39 s | Assisted W-4 `401` JSON, deep link 200; storage backup copied 3, skipped 924; Tax backup 0 copied; queue probe passed in 1 s; error alert sent, and its Resend events reached Oregon (`204` ×2). Staff `/app` 11 API calls all 2xx. Leon's sign-in checks: "It all seems good". |
| C15 retire | 11:06:32 | < 1 min | Singapore web and employee API suspended (worker since C2). Deploy kit repointed to Oregon (`*.bak-20261212-singapore` kept; isolated-runtime check on by default). |

**Full outage (T0 to writes reopened): 21 minutes.** Read-only before it: about 8 minutes. C1 to C15: 53 minutes. §4.3's estimate was 35–60 minutes.

**What we learned:**

1. **C5 would have killed C6 (found and fixed before the window, §10.9).** The lock ends every owner-role session, including C6's list dump when the list is still running. The window scripts now tag C6's sessions (`PGAPPNAME=region-move-c6`) and C5 skips them. Tonight the list finished first anyway.
2. **`netlify env:set` failed on the staff site** with `Missing required path variable 'account_id'`, while the employee site's call worked. The live bundle was right (the pre-build), but the site setting kept the old host. Fixed with `netlify api updateEnvVar` and the account ID. Check `getEnvVars` after any env change.
3. **CloudShell's idle timeout killed a long verify.** The payroll-backups `verify_copy.py --versions --lock` streams every version and ran past the session's idle limit; the session ended before it printed a result. Run long copies and verifies on the runner, not in CloudShell. That needs the copy user's access key on the runner, which tonight's keyless setup didn't have. As a substitute, a read-only current-version check ran as a one-off job on the Oregon worker with the backup writer's credentials: 924 of 924 matched by size and SHA-256, `extra_in_dst=3` (the C14 backup's new keys), `problems=0`. Each source key has one version, so that covers every version's content. The writer user can't list versions on the old bucket (`AccessDenied` on `s3:ListBucketVersions`), so the full rerun wasn't possible. **The lead accepted this as the C7 close-out:** 924 of 924 versions match in content, with one version per key; the afternoon bulk verify (`--versions --lock`, `problems=0`) covered the same versions and `copied_now=0` since; and GOVERNANCE retention can't be shortened without a bypass permission that no app user has.
4. **Resend can be moved through its API** with the app's own `RESEND_API_KEY`. The endpoint update keeps the events and signing secret. There is no test-event API; the `operations:error_alert:test` email's delivery events served as the C14 test.
5. **CloudShell ran as the account root user** (Leon's console session). It worked, but use an admin IAM user next time and sign the root session out afterwards.
6. **macOS `bash` is 3.2**: no associative arrays. Two operator scripts had to be rewritten before the window.
7. **Route 53 checks use `/up`**, not `/health/dependencies` as §4.2 C12 says, so they turn healthy as soon as the services are Live.

**Read-only walkthrough after C15 (about 21:25 ChST).** The agent walked the staff site in Leon's session: home, employees for three clients, an employee detail, a committed pay run, its register and register PDF, a pay stub PDF, the 941-GU preview, Reports, Client inbox, Users & access, Activity and What's new. 74 API calls, all to the Oregon web, none to an old host, no 5xx, no console or CSP errors; the slowest page call was 1.3 s and the register PDF 5.1 s. Expected non-2xx only: the pay-run receipt 404 for a run committed before receipts existed, and `/tax` 403 `tax_grant_required` because Leon's login has no Tax grant. Opening What's new marks release notes read, the only data the walk changed.

**Still open:**
- Dafne's checks on Dec 13 (§10.9 list), plus: confirm the MoSa's employee app is still off as intended, and fix any kiosk punches that failed between 20:20 and 20:49 ChST.
- The first Oregon run of the 03:15 and 03:30 ChST jobs, checked read-only in the morning.
- C16 (#1228, re-dated to 2026-12-13) in the first post-move deploy, after the lead sets the Oregon services back to `main`.
- Delete `cornerstone-region-move-runner` after Dafne's checks; it holds both owner URLs and the R2 keys. The copy user `cornerstone-region-move` stays keyless until decommission.
- The Singapore database stays read-only and nothing is deleted until D+14.

---

## 11. Resources created (Dec 12)

### 11.1 Created

Created Dec 12, 2026 (ChST) through the Render and Neon APIs. All are empty: no database URL, secret env var, data copy or connection. Nothing connected to the production Neon project `royal-haze-68941541`; its endpoint settings, role names and database name were read as API metadata only.

| Resource | ID | Region | Plan | State | Notes |
|---|---|---|---|---|---|
| Render web `cornerstone-payroll-usw` | `srv-dce6fot6e07s73dkclig` | oregon | Standard, 1 instance | **suspended** | `https://cornerstone-payroll-usw.onrender.com`. Branch `main` (moves to `region-move/pinned` at D-3), auto-deploy off, `rootDir: api`, `bundle install` / `bundle exec puma`, pre-deploy `bundle exec rails db:safe_prepare`, health `/up`. 0 env vars. First deploy `dep-dce6fp56e07s73dkcn1g` canceled before build. **Dec 12 (§10.8):** 75 env vars per §2.3 (incl. `WRITE_MAINTENANCE=true`); branch `region-move/pinned`; hold build `dep-dceecfnf3r2c73ceqee0` on `673d53315`, re-done as `dep-dcegpcs9v7es73b1g7lg` on `e180f7b64` (hold responder, pre-deploy no-op); start command `bundle exec puma` and pre-deploy `bundle exec rails db:safe_prepare` restored; suspended. |
| Render worker `cornerstone-payroll-usw-worker` | `srv-dce6fpo473hc73brjpeg` | oregon | Standard | **suspended** | `bundle exec ruby bin/jobs`, auto-deploy off. 0 env vars. First deploy `dep-dce6fq0473hc73brjq80` canceled. **Dec 12 (§10.8):** 64 env vars per §2.3; branch `region-move/pinned`; hold build `dep-dceecfqfngtc73cqm52g` on `673d53315`, re-done as `dep-dcegpd49v7es73b1g9qg` on `e180f7b64`; start command is the hold command until C13; suspended. |
| Render employee API `cornerstone-payroll-usw-employee-api` | `srv-dce6fql6e07s73dkcs6g` | oregon | Starter | **suspended** | `https://cornerstone-payroll-usw-employee-api.onrender.com`. No pre-deploy (same as Singapore), build filter `api/**`, auto-deploy off, health `/up`. First deploy `dep-dce6fr56e07s73dkctig` canceled. **Dec 12 (§10.7):** live build `dep-dcecq16k1f9s739rsjog` on `673d53315`, made with a hold responder start command, never ran Rails as a server. 55 env vars per §2.3, including `WRITE_MAINTENANCE=true`, so it holds production secrets. Start command restored to `bundle exec puma`. Suspended; resume only at C8. **Dec 12 (§10.8):** branch `region-move/pinned`; hold build `dep-dceecg49v7es73apt81g` on `673d53315`, re-done as `dep-dcegpdc9v7es73b1gbtg` on `e180f7b64`; start command `bundle exec puma`; suspended. |
| Render Key Value `cornerstone-payroll-usw-ratelimit` | not recorded here; see the Render dashboard | oregon | Starter ($10/mo) | available | `maxmemoryPolicy` `volatile_lru` (same as Singapore). External access off (empty IP allow list). Nothing points at it yet. Read its internal URL from Render at D-3 (§2.1 row 6); never commit it. |
| Neon project "Cornerstone Payroll (us-west-2)" | `autumn-mouse-51694980` | aws-us-west-2 | org `org-solitary-king-39142378` | empty | PG 17, 7-day history, logical replication off, maintenance window Fri 19:00–20:00 UTC (production's). Branch `production` `br-fragrant-dawn-bf2ii4c6`. Endpoint `ep-wandering-surf-bftjy256` (0.25–8 CU, `suspend_timeout_seconds` 0, same as `ep-bold-lab`). Owner `neondb_owner`, database `neondb`. **Dec 12 (§10.7):** `payroll_app` created (LOGIN, NOBYPASSRLS). The dry-run copy was wiped, so `neondb` is empty again, but the 7-day history keeps it restorable until about Dec 19 04:39 UTC. |
| Render runner `cornerstone-region-move-runner` | `srv-dced9349v7es73amd330` | oregon | Starter | running (`sleep infinity`) | Created Dec 12. Image `docker.io/library/postgres:17-bookworm`, no repo; jobs install `awscli`, `rclone` and `python3-boto3` in about 50 s. Env: `SRC_DIRECT_URL` (Singapore owner, from the old web), `DST_DIRECT_URL` (Oregon owner, from NEW_WEB), `EXPECT_SRC_EP`, `EXPECT_DST_EP`, `RCLONE_CONFIG_R2_*` (the existing R2 credentials), `SRC_REGION`, `DST_REGION`. No AWS keys. **Delete it after cutover** (§3.1); it holds production database credentials. |

Changed (staging only): `PRODUCTION_DATABASE_HOSTS` and `PRODUCTION_INTEGRATION_HOSTS` on `cornerstone-payroll-staging-usw` (`srv-dcdnkua9lscs73fhs7u0`), `cornerstone-payroll-staging-usw-worker` (`srv-dcdnmgq9lscs73fi1e40`), `cornerstone-payroll-staging` (`srv-dbemoodg1s2s7383eea0`) and `cornerstone-payroll-staging-worker` (`srv-dbemopdg1s2s7383egog`), all still suspended (§2.3). One-off jobs `job-dce6jpo473hc73bs3mhg`, `job-dce6nirncjis73b90djg` (log fetch failed on `date -v`, fixed) and `job-dce6o48u01pc73eb57g0` ran on `cornerstone-payroll-staging-usw` against the Oregon staging copy (`ep-soft-dream-are1lh2g`), not production (§3.2).

Before D-3, the services must stay suspended. Resuming one now would deploy `main` with no env, and the boot would fail.

### 11.2 Q1: legacy `cornerstone-tax` data (metadata only)

The Render service `srv-d5nle894tr6s73da0450` uses Neon project `summer-breeze-59661890` "Cornerstone Tax" (`aws-ap-southeast-2`, endpoint `ep-jolly-sky-a7fhpdom`) and S3 bucket `cornerstone-accounting-documents` in `ap-southeast-2` (from its env var names and the bucket name). A read-only transaction (`default_transaction_read_only=on`, `begin read only`) listed table names, row counts and column names only. No row contents were read.

| Table | Rows | What it means |
|---|---|---|
| `tax_returns` | 11 (created Jan 21 – Nov 28, 2026) | Return records: `tax_year`, `filing_status`, `irs_confirmation`, `drt_confirmation`, `tax_outcome_amount_cents`, fees and notes columns |
| `documents` | 8 (all uploaded May 6, 2026) | Document metadata: `filename`, `content_type`, `file_size`, `document_type`, **`s3_key`**, `tax_return_id`. The files themselves are in the Sydney bucket. |
| `clients` / `client_contacts` | 17 / 6 | Client records |
| `dependents` / `income_sources` | 6 / 27 | Intake-style tax data |
| `intake_submissions` | 0 | Table exists, empty |
| `time_entries`, `schedules`, `users`, `audit_logs` | 445, 74, 11, 660 | Staff operations data |

A second, older Neon project `aged-grass-61147453` "cornerstone-tax" (`aws-ap-southeast-1`, Singapore) was last active Apr 9, 2026, the day the Sydney project was created. It still holds an older copy: 5 `tax_returns`, 6 `dependents`, 8 `income_sources`, 5 `clients`, 0 `documents`. A third, `orange-smoke-24424899` "cornerstone-payroll" (`aws-us-east-1`), was last active Aug 23, 2026 and reports 0 bytes.

**Answer:** yes. The legacy app holds tax return records, tax intake data (dependents, income sources) and metadata for 8 tax documents stored in the Sydney bucket. These rows may be test entries; telling would mean reading row contents, which this check did not do. Either way, it needs its own move or deletion plan before Tax season, and so does the stale Singapore copy. **S3 bucket check (Dec 12, read-only, metadata only):** `cornerstone-accounting-documents` is in `ap-southeast-2` (Sydney) and holds 16 objects, 99,981,595 bytes, written Jan 20 – May 6, 2026. Versioning was never enabled. It was read with the legacy service's own IAM user (`cornerstone-s3-api`); no file was opened. **Decision: it stays tonight.** It belongs to the legacy `cornerstone-tax` app, isn't in Singapore, and isn't touched by the Payroll move. Move or delete it together with the legacy Neon data before the 2027 filing season opens, when the legacy app is retired.

### 11.3 AWS step 2 (Dec 12, CloudShell)

Done by the lead in AWS CloudShell on Dec 12, 2026. Nothing changed on the Singapore buckets or the production services, and no access key was created.

- **GuardDuty:** the `us-west-2` Malware Protection plan for `cornerstone-tax-upload-scan-prod-usw2` is `ACTIVE`, with the role `cornerstone-guardduty-malware-usw2`. The `ap-southeast-1` plan and its role stay until decommission (§2.2 stage 2).
- **Bucket policies:** the `DenyInsecureTransport` bucket policies were mirrored to the three tax `usw2` buckets (`cornerstone-tax-documents-prod-usw2`, `cornerstone-tax-backups-prod-usw2`, `cornerstone-tax-upload-scan-prod-usw2`).
- **IAM stage 1 (§2.2):** the `usw2` ARNs were added **alongside** the old ones on `cornerstone-tax-storage`, `cornerstone-tax-backup`, `cornerstone-tax-scanner` and the payroll backup writer. The IAM policy simulator allowed every new action on the new ARNs, and payroll backup `s3:DeleteObject` stays explicitly denied.
- **Copy user:** the temporary `cornerstone-region-move` user exists with the §2.2 read and write policy and **no access keys**. Create its keys at D-3, only when the runner needs them, and delete the user after cutover (§2.2 stage 2).
