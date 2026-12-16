# p4.09 · Tax burn-in and legacy retirement

Picks up where [p4.08 Step 13](TAX_LIVE_CUTOVER_P4_08.md#step-13--forward-fix-burn-in-and-p409-handoff)
ends. The firm now works in Payroll Tax Practice, and `cornerstone-tax` is
locked and read-only (`TAX_WRITE_FENCE_STAGE=locked`). This runbook covers
the burn-in, the archive and key escrow that must exist before anything is
deleted, the shared-login retirement, the `gate-p4-a3` sign-off and the
decommission order.

The p4.08 rules still apply. One operator makes changes and one reviewer
verifies each target and result. Stop on a failed or unknown check. Keep the
private cutover log to **counts, IDs, booleans, fingerprints and timings**.
Never copy names, addresses, email, taxpayer data, tokens, keys, bucket or
host names, raw reports or console transcripts into logs, tickets, chat or
this repo. Replace every placeholder below privately:

| Placeholder | Meaning |
| --- | --- |
| `<organization-id>` | The firm's Payroll organization ID |
| `<practice-company-id>` | The firm's practice company (`ClientProfitabilitySetting#practice_company_id`) |
| `<firm-domain>` | The firm's own DNS zone |
| `<legacy-site>.netlify.app` | The legacy static site's provider hostname |
| `<legacy-host>` | Any hostname in `<firm-domain>` that served the legacy app or site |
| `<archive-bucket>` | The dedicated, private legacy archive bucket |
| `<legacy-bucket>` | The legacy app's document bucket |
| `<tax-backup-bucket>` | Payroll's `TAX_BACKUP_S3_BUCKET` |

## Entry conditions

Start only when all of these are true and recorded in the private log:

- [ ] The p4.08 Step 13 checks passed at opening and after the next scheduled
  refresh, and the `p4.08` owner handed over the log, release and snapshot
  IDs, results and open issue IDs.
- [ ] `TaxPracticeNativeMaster.enabled?(organization)` is true, and the firm's
  site and redirects are live.
- [ ] `cornerstone-tax` is at `TAX_WRITE_FENCE_STAGE=locked` on every writer.
- [ ] Every open issue from Step 13 has an owner and a recheck time.
- [ ] The burn-in length agreed at `gate-p4-a2` is in the log, with its start
  date.

## The readiness preflight

`operations:tax_cutover:preflight` reports readiness without changing
anything. It runs every read inside one `READ ONLY` database transaction
that it rolls back, asks no outside service (no Clerk, static host or
storage call), and prints only IDs, counts, booleans, revision strings and
status codes. Run it in the production Payroll shell:

```bash
ORGANIZATION_ID=<organization-id> PRACTICE_COMPANY_ID=<practice-company-id> \
  MODE=post_cutover_retirement bundle exec rails operations:tax_cutover:preflight
```

`MODE=pre_cutover` (the default) is the p4.08 Steps 1–8 and Step 11D check.
The task exits non-zero only when it can't check: a missing or non-numeric
ID, an organization that isn't found or active, a practice company outside
the organization, or a demo organization without `ALLOW_DEMO=1`. Otherwise
it exits zero and prints `ok`, `checks` and `blockers`. Copy `ok`, the
`blockers` list and the check statuses into the log, not the whole output.

`MODE=post_cutover_retirement` checks:

| Check | Passes when |
| --- | --- |
| `native_master_on` | The firm's native Tax master is on. |
| `legacy_feed_organizations` | No organization with a practice company still reads hours and choices from the legacy feed (it lists their IDs). |
| `tax_staff_shared_login_retired` | `org.tax_staff_shared_login` is closed and the organization flag is off. |
| `tax_staff_grants_kept` | The firm still has active Tax staff grants. |
| `legacy_env_retired` | None of `TAX_STAFF_AUTH_SHARED_SECRET`, `TAX_STAFF_ENTRANCE_URL`, `TAX_STAFF_ALLOWED_ORIGINS`, `CORNERSTONE_TAX_API_URL`, `PAYROLL_WORK_HOURS_SECRET` or `LEGACY_TAX_DATABASE_URL` is set. It reports each as a boolean. |

During burn-in, `tax_staff_shared_login_retired` and `legacy_env_retired` are
expected blockers until [Shared-login retirement](#shared-login-retirement).
`legacy_feed_organizations` is expected only while another organization still
reads the legacy feed; it must pass before the legacy settings are removed.
Any other blocker means stop and investigate.

## Daily burn-in verification

Each business day of the burn-in, the operator runs these checks and the
reviewer confirms them. Log the date, each result as pass or fail, and the
IDs of any new issue.

1. Run the preflight with `MODE=post_cutover_retirement`. Only the expected
   blockers above may appear.
2. Confirm the previous night's Tax backup completed:
   `bundle exec rails operations:tax_document_backup:readiness` reports
   `backup_ready: true`, and the latest `operations:tax_document_backup:run`
   pass copied every new clean vault object (compare counts, not names).
3. Confirm **zero accepted legacy writes**: `cornerstone-tax` reports the
   locked fence and its write counters and logs show no accepted write since
   the lock.
4. Confirm zero `5xx` on `/api/v1/public/legacy_tax_redirect` and rerun the
   p4.08 Step 11D redirect probes against `<legacy-host>`.
5. Repeat the J2 staff smoke and J3 portal smoke read-only, as in p4.08
   Step 11D.
6. Confirm no legacy hours refresh ran and profitability hours for the last
   closed period still match the approved baseline (parity booleans only).

A failure in steps 2–6 restarts the burn-in clock once it is fixed, unless
the reviewer records why it doesn't affect retirement.

## Archive and restore drills

Nothing legacy is deleted until both drills below pass and the archive keys
are in escrow.

### A. Rolling Tax backup

1. In `<tax-backup-bucket>`, confirm versioning and Object Lock are on and the
   default retention matches [Tax storage](TAX_STORAGE_AND_MALWARE_SCANNING.md).
2. Pick a sample of recent clean vault objects by count, restore them into an
   isolated scratch location, and compare SHA-256 digests with the vault
   copies. Log the sample size and match count.
3. Delete the scratch copies and log that they're gone.

### B. Six-year legacy archive

The legacy database and documents are kept for six years after the last
legacy write, encrypted, in `<archive-bucket>`. That bucket is private,
versioned, Object Locked for the retention period, in the approved region,
and separate from every Payroll, Tax and backup bucket.

1. Take a final logical dump of the locked legacy database. Encrypt it
   client-side with the archive key before upload, and record its SHA-256
   digest and size.
2. Copy every object in `<legacy-bucket>` to `<archive-bucket>` under a
   dated prefix, encrypted with the same archive key. Compare object counts
   and total bytes between source and archive.
3. Upload a manifest listing each archived object's SHA-256 digest. Store the
   manifest's own digest in the log.
4. **Restore drill.** In an isolated environment with no route to production,
   download the dump and a sample of documents, decrypt them with the
   escrowed key through the documented decryptor, restore the dump into a
   throwaway database, and check row counts for the 23 migrated tables
   against the p4.07 rehearsal report. Check sample document digests against
   the manifest.
5. Destroy the throwaway database and decrypted files, and log the drill's
   date, counts and pass or fail.

## Offline key escrow

1. Escrow the archive key (and any key the decryptor needs) offline in two
   separate secured locations held by different approved people.
2. Verify escrow by **SHA-256 fingerprint only**: each holder computes the
   fingerprint of their copy and the reviewer compares it with the
   fingerprint recorded when the archive was encrypted. Never read out,
   paste or photograph the key itself.
3. Log the two fingerprints matched (as a boolean), the date and the
   holders' user IDs.

## Shared-login retirement

Run this only after the burn-in has passed and the drills and escrow are
logged.

1. **Turn off shared login.** As an admin with
   `:manage_organization_modules`, read
   `GET /api/v1/admin/organizations/<organization-id>/module_switches` and
   note the open `org.tax_staff_shared_login` switch ID. PATCH that path plus
   `/org.tax_staff_shared_login` with
   `{"on":false,"expected_id":<open-switch-id>,"reason":"<non-sensitive reason>"}`.
   Turning off needs no MFA step-up. It also clears the organization's
   `tax_staff_shared_login_enabled` flag. Leave every Tax staff grant in
   place: staff keep working in Payroll's `/tax` workspace.
2. Confirm Tax-only staff now get no legacy entrance:
   `/api/v1/auth/me` omits `tax_staff_entrance_url`, and a new Tax-only
   invitation points at Payroll's own Tax workspace.
3. Rerun the preflight. `tax_staff_shared_login_retired` and
   `tax_staff_grants_kept` must pass.
4. **Remove legacy settings** from every Payroll service (API and workers):
   `TAX_STAFF_AUTH_SHARED_SECRET`, `TAX_STAFF_ENTRANCE_URL`,
   `TAX_STAFF_ALLOWED_ORIGINS`, `CORNERSTONE_TAX_API_URL`,
   `PAYROLL_WORK_HOURS_SECRET` and `LEGACY_TAX_DATABASE_URL`. Do this only
   when `legacy_feed_organizations` passes, because the work hours settings
   serve every organization on the deployment. Redeploy, then confirm the
   running processes see the change (a new shell can hold stale values).
5. Rerun the preflight. It must report `ok: true` with no blockers.
6. **Retire cloud credentials.** Deactivate (don't delete yet) every access
   key the legacy app used for `<legacy-bucket>` and its backups. Watch for
   access-denied errors for a full business week, then delete the keys and
   the IAM users or roles that held them. Keep the archive bucket's own
   credentials.

## `gate-p4-a3` sign-off

The operator, reviewer and firm leadership sign off only when every item is
logged:

- [ ] Burn-in ran its agreed length with every daily check passing (or each
  exception explained by the reviewer).
- [ ] The rolling backup drill and the six-year archive restore drill passed.
- [ ] Both escrow fingerprints match the archive fingerprint.
- [ ] Shared login is retired, Tax staff grants remain, and the preflight
  reports `ok: true` in `post_cutover_retirement` mode.
- [ ] Legacy cloud keys are deactivated and then deleted.
- [ ] Every open issue from p4.08 and burn-in is closed or has an owner
  unrelated to the legacy app.

Record the sign-off date and the approvers' user IDs.

## Decommission sequence

Only after `gate-p4-a3`. Work in this order, and stop if any step fails.

### `GATE-DECOM-DNS` · hard gate before deleting the legacy site

Deleting a Netlify site while a DNS record still points at
`<legacy-site>.netlify.app` lets anyone claim that name and serve content on
the firm's hostname (subdomain takeover). Clear DNS first:

1. Export the record list for `<firm-domain>` and any other zone the firm
   controls. List every record (CNAME, ALIAS, ANAME, or a flattened apex
   record) whose target is `<legacy-site>.netlify.app` or any other legacy
   provider hostname.
2. Repoint each one to its approved new target (the published site or the
   Payroll host from p4.08), or delete it if nothing should answer there.
   Change only those records. **Keep the rest of the active zone intact:** the
   new site's records, `MX`, `SPF`, `DKIM`, `DMARC`, verification `TXT` and
   anything else in use.
3. After the old TTL has passed, check each hostname from two public
   resolvers:

   ```bash
   dig +short CNAME <legacy-host> @1.1.1.1
   dig +short CNAME <legacy-host> @8.8.8.8
   dig +short <legacy-host> @1.1.1.1
   ```

   No answer may name `<legacy-site>.netlify.app` or another legacy target.
4. Confirm the published site still serves `<firm-domain>` over valid TLS and
   rerun the Step 11D redirect probes.
5. The reviewer signs `GATE-DECOM-DNS` in the log with the record count
   changed and the `dig` results as booleans. **The legacy site may not be
   deleted until this gate is signed.**

### After `GATE-DECOM-DNS`

1. Remove `<legacy-host>` and any custom domains from the legacy Netlify
   site, then delete the site. Deleting a site starts no deploy and spends
   no build credits.
2. Rerun the `dig` checks in step 3 above, so nothing points at the deleted
   site.
3. Stop the legacy app's web and worker services, then delete them.
4. Confirm the archive dump from drill B is the final legacy database state,
   then delete the legacy database and its provider snapshots.
5. Confirm the archived object count still matches, then empty and delete
   `<legacy-bucket>` and its legacy backup bucket.
6. Remove the legacy app's remaining secrets from the hosting provider. Keep
   the archive keys in escrow for the full retention period: without them the
   archive can't be read.
7. Log each deletion with its date and resource type (no names), and close
   p4.09.
