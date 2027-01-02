# Nightly database backup

**Related docs:** [Document backups and error alerts](BACKUPS_AND_ALERTS.md) · [Recovery drill](RECOVERY_DRILL.md)

Every night at **3:00 AM Guam** a small Render cron job copies the whole payroll database to the separate AWS backup bucket, so the business doesn't depend on the database company's own history alone. The owner approved it on January 2, 2027.

## What it does

`ops/database-backup/backup.sh`:

1. Runs `pg_dump` (custom format) over the direct database address, read-only.
2. Encrypts the dump while it is being made, to the public certificate `ops/database-backup/recipient-cert.pem`. No readable copy touches the disk.
3. Refuses a dump with too few tables or bytes.
4. Uploads it to `db-nightly/<year>/<month>/neondb-<UTC time>.dump.cms`, then downloads it again and compares SHA-256.
5. Prints one line of JSON. Any problem exits non-zero and names the reason, never an address or a secret.

The bucket keeps versions and locks each object for 30 days. The script never deletes. Nothing expires old copies yet; a copy is about 15 MB.

`DatabaseBackupFreshnessJob` looks at 6:00 AM Guam and sends the error alert email when there is no good copy from the last 24 hours, including when the cron job itself didn't run or the worker lost its backup settings.

## The key

Only the private key can open a copy, and **no server has it**. Someone who gets into Render or AWS can't read the backups. It also means that losing the key loses every backup.

- It lives in the operator Mac's Keychain: service `cornerstone-db-backup`, account `private-key` (base64 of the PEM).
- Keep a second copy in the owner's password manager or another offline place. Check both at every recovery drill.
- To replace it: make a new key and certificate, store both, commit the new certificate, and keep the old key for as long as copies made with it matter.

## Set it up (once)

Create the cron job from `ops/render/database-backup.render.yaml`. Set `MIGRATION_DATABASE_URL` (the direct address, never the pooled one) and the same four `BACKUP_S3_*` values the worker uses. It needs nothing else: don't add app secrets. Use **Trigger Run** once and read the JSON line.

It doesn't follow releases by itself. Redeploy it when `ops/database-backup/` changes.

## Open a copy

Do this on an encrypted disk, in an isolated place named in the recovery drill, never on a shared or production server.

```sh
umask 077
trap 'rm -f key.pem' EXIT
security find-generic-password -s cornerstone-db-backup -a private-key -w | base64 -d > key.pem
openssl cms -decrypt -binary -inform DER -in neondb-….dump.cms -inkey key.pem -out database.dump
rm key.pem
pg_restore --list database.dump | head     # use pg_restore 19 or newer
```

Needs OpenSSL 3 (macOS's own `openssl` can't open it). Restore into an empty PostgreSQL 17 database that only this drill uses, following [Recovery drill §4](RECOVERY_DRILL.md#4-isolation-and-safety-rules). Delete the readable dump and the restored database when you finish.
