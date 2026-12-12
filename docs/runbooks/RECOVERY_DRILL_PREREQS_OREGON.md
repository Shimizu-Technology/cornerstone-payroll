# Recovery drill prerequisites: what is in place on the Oregon stack

**Checked:** Dec 12, 2026, about 19:50 UTC (Dec 13, 05:50 ChST), read-only, against the Oregon production stack.
**For:** the technical recovery drill planned for Jan 5–9, 2027 ([RECOVERY_DRILL.md](RECOVERY_DRILL.md) §3, the gate before starting).
**Related:** [Region move plan](REGION_MOVE_US_WEST_PLAN.md) · [Backups and alerts](BACKUPS_AND_ALERTS.md) · [Key and credential procedure (G-3)](../security/G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md) · [Tax storage](TAX_STORAGE_AND_MALWARE_SCANNING.md)

Nothing was changed. No secret value was printed or read. For keys, the only question asked was "is this variable set?". Real Neon project and account IDs are left out on purpose (the drill runbook's privacy rule).

## Bottom line

| Prerequisite | State |
|---|---|
| Backups write to the Oregon buckets, and ran after the move | **Ready.** Both nightly jobs ran at 17:30 and 17:45 UTC on Dec 12 (after the move) on the Oregon worker and succeeded. |
| Keys are on the Oregon services | **Ready.** `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` are set on all three Oregon services. |
| Offline copy of those keys exists | **Not confirmed.** The docs require it. Nothing in the repo says it exists, where it is, or that it is current. Only Leon can confirm this. |
| Neon restore window is at least 7 days | **Not confirmed.** `neonctl` on this Mac is not signed in, so Neon could not be read. The plan says the Oregon project was created with 7 days. |
| Old Singapore Neon project is read-only and in its window | **Not confirmed**, for the same reason. |

Two things in the runbooks would also trip a real incident or the drill. See gaps 4 and 5.

## 1. Neon (not checked, blocked)

`neonctl` is installed (found in an npx cache, not on the PATH), but `~/.config/neonctl` is empty and the CLI reports "Not signed in". I asked for a Neon API key in the T3 thread and the request timed out. So **nothing below was read from Neon**:

- **Oregon project and production branch:** not read.
- **Restore window (history retention):** not read. The region move plan (§2.1, row 7) says the Oregon project was created on Dec 12 with `history_retention_seconds: 604800`, which is exactly 7 days. A project created on a plan that can't hold 7 days would normally refuse that value, but that's an inference. The value has not been read back.
- **Old Singapore project:** not read. Per the plan, its database was set read-only at the final copy (step C5), and the old Render services are suspended (confirmed below). Whether the Neon project still exists, is still read-only, and is still inside its 7-day window was not checked. The plan schedules deleting it at D+14, which is **Dec 26, 2026**, before the drill. It was never meant to be a drill fallback.
- **Worth knowing for the drill:** the Oregon database's history starts at its creation on Dec 12. A restore point earlier than that doesn't exist there. On Jan 5 a 7-day window reaches back to about Dec 29, which is fine for the drill.

**Read-only check Leon can do in a minute (Neon Console):** the Oregon project, Settings, Storage ("Restore window" / "History retention"). It should say 7 days or more. Then the project list: is the old Singapore project (region `aws-ap-southeast-1`) still there?

## 2. Keys and secrets the drill needs

"Offline key escrow" in the docs ([G-3 §2](../security/G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md), [RECOVERY_DRILL §3 and §7](RECOVERY_DRILL.md)) means two things: **`RAILS_MASTER_KEY` and `SECRET_KEY_BASE` stored in the MFA-protected password manager that is part of the restricted recovery binder, outside Render**, plus break-glass access instructions for the named backup operator. The drill's Phase 1 must boot Rails with those two values taken from the binder, never copied from Render, or it fails.

"Set" below was checked on the Oregon web over SSH (`[ -n "$VAR" ]`), and the other two services were checked through the Render API (names only). All three agree.

| Key | What it protects | Oregon web / worker / employee API | Docs say an offline copy exists? |
|---|---|---|---|
| `RAILS_MASTER_KEY` | Opens `api/config/credentials.yml.enc` (in Git), which holds every inner encryption key below. Without it, every encrypted SSN, bank number, contractor EIN and encrypted payload, including those inside Neon history, is unreadable. | set / set / set | The docs **require** a copy in the recovery binder. They do not say it exists, or where. |
| `SECRET_KEY_BASE` | Rails sessions, plus the HMAC keys behind `TaxIdDigest` and `FilingFileDigest`. | set / set / set | Same: required, existence not recorded. |
| Active Record encryption keys (`primary_key`, `deterministic_key`, `key_derivation_salt`). These cover SSNs, **bank routing and account numbers**, EINs. | The 13 encrypted columns on 10 models. | The `ACTIVE_RECORD_ENCRYPTION_*` variables are **not set** on any Oregon service. That is the intended state: G-3 says the keys live inside the credentials file and must not be duplicated in env. | Covered by the master-key copy. No separate escrow is needed, as long as the credentials file at the drill's Git SHA is the one used. |
| W-4 SSN, W-9 TIN and kiosk PIN lookup keys (`*_V1`) | Fingerprints for signed W-4/W-9 evidence and kiosk PIN lookup. | Not env vars; they live in the credentials file (G-3 §5.4). Not set in env, as expected. | Covered by the master-key copy. |
| Bank-data encryption | There is no separate bank key. Bank numbers use the Active Record keys above. | n/a | Covered by the master-key copy. |
| Backup encryption | Both backup buckets use the bucket's own default encryption (SSE-S3). There is no client-side backup key. | n/a | **Nothing to escrow.** |
| Backup and R2 access keys (`BACKUP_S3_*`, `TAX_BACKUP_S3_*`, `R2_*`) | Reading and writing the backup buckets and R2. | web and worker: set. Employee API: R2 only (as designed). | Not part of the escrow requirement. Recovery without Render would need an AWS admin login to mint new read access. The vendor contact sheet in §7 of the drill runbook should say where that login is. |

**Master-key parity across the move:** the plan (§2.3, §10) copied `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` verbatim and checked a hash match between the old and new services. So an escrow copy made for the Singapore services is still the right value for Oregon. I did not re-check this here.

## 3. Backups

**Where they write** (env var names and non-secret bucket names, from the Oregon web and worker; the employee API intentionally has none):

| Job | Schedule (Pacific/Guam) | Source | Writes to | Region |
|---|---|---|---|---|
| `StorageBackupJob` | 03:30 daily | R2 bucket `cornerstone-payroll-wnam` | `cornerstone-payroll-backups-usw2` (`BACKUP_S3_BUCKET`) | `us-west-2` |
| `TaxDocumentBackupJob` | 03:45 daily | `cornerstone-tax-documents-prod-usw2` | `cornerstone-tax-backups-prod-usw2` (`TAX_BACKUP_S3_BUCKET`) | `us-west-2` |

The access key pairs for both are set on the web and worker.

**Did they run in Oregon?** Yes. Read-only checks of run records and worker logs:

- Payroll documents: run #10 finished 2026-12-12 17:30 UTC, `succeeded`, 927 scanned, 0 copied, 0 failed, not truncated. (0 copied is correct: nothing changed since the 10:52 UTC run.) Run #9 (10:52 UTC, 3 copied) was the move's own check.
- Tax documents: worker log `tax_document_backup.completed`, 17:45 UTC, `succeeded`, 2 skipped, 0 failed.

**Newest objects** (this Mac's default AWS profile has list access; listing only, nothing downloaded):

| Bucket | Objects | Newest object | Oldest | Versioning | Default Object Lock |
|---|---|---|---|---|---|
| `cornerstone-payroll-backups-usw2` | 927 (927 versions, 0 delete markers) | 2026-12-12 10:52:50 UTC | 2026-12-12 05:10:03 UTC | Enabled | Governance, 30 days |
| `cornerstone-tax-backups-prod-usw2` | 2 (2 versions, 0 delete markers) | 2026-12-12 05:04:10 UTC | 2026-12-12 05:04:09 UTC | Enabled | Governance, 30 days |

The newest timestamp is the date a file was copied (the move's copy on Dec 12), not the last run. Later runs found nothing new, so they add no objects. That is why the run records above are the better evidence of "fresh".

## 4. Gaps and who closes them

| # | Gap | Suggested fix | Who |
|---|---|---|---|
| 1 | **Neon restore window and the Singapore project are unverified.** `neonctl` isn't signed in on this Mac. | In Neon Console, read the Oregon project's restore window (target ≥ 7 days; if shorter, raise the plan, which is a billing decision) and whether the old Singapore project is still there. Or run `neonctl auth` once on this Mac and ask for a re-check. | **Leon** (Neon login and any plan change) |
| 2 | **No record that the offline escrow copy exists.** The docs make it a gate but never say where it is or when it was last checked. I did not open anything. | Leon confirms, without pasting any value, that the password-manager vault outside Render holds two items, `RAILS_MASTER_KEY` and `SECRET_KEY_BASE` for production, each labelled with service, purpose and date. Then prove the copies match production by comparing hashes, not values. On the Oregon web: `printf %s "$RAILS_MASTER_KEY" \| shasum -a 256` (and the same for `SECRET_KEY_BASE`), and the same command on the vault value. Record only "match, date, who" in the binder. | **Leon** (only Leon has vault access). Tell me the vault name if you want the exact hash steps scripted. |
| 3 | **Backup operator break-glass access** is "named by Jan 9" in the drill runbook, but the Phase 1 gate needs the binder reachable by someone other than Leon at the Feb 2–6 tabletop. | Name Benjo or Mark, give them recorded break-glass access to the vault entries, and write down where the AWS admin login (for recovery without Render) is kept. | **Leon** with **Dafne** (names the operator) |
| 4 | **`RECOVERY_DRILL.md` §6 and `WRITE_MAINTENANCE.md` still name the old Singapore services** (`srv-d74hd8v5r7bs73ctg8a0`, `srv-d75lj8muk2gs73dbg5og`, `srv-dc39dufavr4c73eoiavg` and the old dashboard links). All three are suspended. Someone following them in a real incident would turn the maintenance switch on a service that serves nobody. | Replace with the Oregon IDs: web `srv-dce6fot6e07s73dkclig`, worker `srv-dce6fpo473hc73brjpeg`, employee API `srv-dce6fql6e07s73dkcs6g`. Also update the Phase 0 service-name list and the `ssh.singapore` references. Do this before Jan 5. | **Lead agent** (docs PR; no Leon input) |
| 5 | **All three Oregon services still deploy from branch `region-move/pinned`**, not `main` (the plan says to switch back before the first post-move deploy). The drill's "redeploy the last known-good SHA" step and its Phase 0 SHA record depend on this. | Set the three services' branch to `main` (the plan's "Still open" list in §10.10 and the deploy kit README both call for it), then deploy normally. | **Lead** (Render settings) |
| 6 | **Tax backup has no "last run" record.** The payroll backup writes a row per run (`storage_backup_runs`); the tax backup only logs. The drill gate "at least one fresh backup snapshot" can be shown for payroll but for tax only from logs (retention limited). | Add a small run-history table or status task for the tax backup, or record the log line in the drill binder on Jan 5. | **Lead agent** (small PR) |
| 7 | **Old Singapore data lifetime.** The plan deletes the Singapore Neon project at D+14 (Dec 26) after Leon approves, and the four `ap-southeast-1` buckets can only be emptied once their 30-day Object Lock lapses. | Leon's approval for the delete is needed, and it should happen before the drill so the drill cannot accidentally rely on the old stack. Nothing to restore from it. | **Leon** (approval) |
| 8 | **The temporary region-move runner service is still running** (`cornerstone-region-move-runner`, Oregon). The plan says it holds both database owner URLs and the R2 keys and is to be deleted after Dafne's checks. | Delete it once Dafne signs off. | **Lead**, after **Dafne's** go |
| 9 | **This Mac's default AWS profile can list the Cornerstone backup buckets, yet the profile is an IAM user from an unrelated project** (its name starts with `rails-` and has nothing to do with Cornerstone). That user is wider than it should be. It was used here read-only, only because the task allowed it. | Review that user's policies in IAM. Make a named, read-only Cornerstone profile for drills and remove the access from the unrelated user. | **Leon** (AWS admin) |

## 5. How the checks were done

- Repo docs on `main` at `6ff12258d`: the recovery drill, backups, region move plan, tax storage and G-3 key procedure.
- Oregon web over `ssh.oregon.render.com`: variable set-or-not for keys; the non-secret bucket and region names printed. One read-only SQL (`begin read only`, `rollback`) of the last four rows of `storage_backup_runs` (counts and times only).
- Render API, GET only: env var names for all three services, with values shown only for bucket, region and environment names; service region, suspended state and branch; the listing that shows the old Singapore services suspended. Render worker logs for the two backup events.
- AWS CLI, list and get-configuration calls only: versions, Object Lock default, newest object times.
- Neon: not checked (see §1).
