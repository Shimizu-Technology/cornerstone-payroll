# Cornerstone Payroll on one Linux server (practice install)

This folder runs the full Cornerstone Payroll stack in containers on a single Linux host: PostgreSQL 17 with separate owner and row-level-security runtime roles, Redis, the staff API, the employee API, the Solid Queue background worker, and Nginx serving both web builds over HTTPS and proxying `/api` and `/cable`.

## What this is and what it isn't ready for

**What it is:** a repeatable practice install using made-up company data. It proves the containerized topology, enforced row-level security (`payroll_app` without `BYPASSRLS`), encrypted backups, empty-database restores, and rehearsed updates on one Linux machine (tested on Ubuntu with Podman 4.9 and `podman-compose`, and compatible with Docker Compose).

**What it isn't ready for:** real client payroll or production office use.

- It runs under `DEPLOYMENT_ENV=local` so files stay on local disk, mail is captured to files instead of sent, and external services stay off. `DEPLOYMENT_ENV=local` restricts tenant domains to `*.localhost`, requires Clerk development keys (`sk_test_` / `pk_test_`), and requires loopback database and Redis endpoints.
- A real office install still needs: a production self-hosted deployment mode supporting a real domain, local disk storage, and SMTP (or Resend); live Clerk production sign-in or an on-premise identity provider; trusted TLS certificates from an internal CA or ACME; off-site backup transfer and monitoring; and optional LibreOffice if staff need in-app PDF previews for `.doc`/`.docx`/`.xls`/`.txt` uploads.

## Hardware

- **Runtime footprint (measured):** ~1.2–1.5 GB RAM across all 6 containers (idle ~1.24–1.36 GB; payday peak ~1.50 GB), ~1.15 GB runtime container images, ~160 MB PostgreSQL data on a freshly bootstrapped install, and ~5–6 MB per encrypted backup.
- **Minimum when building from source on the server:** 4 CPU cores, 8 GB RAM, 20 GB free disk. Building the web app runs `tsc -b` inside Node 22 with `NODE_OPTIONS=--max-old-space-size=4096` (the default 2 GB V8 heap runs out of memory). Shipping pre-built container images instead of compiling on the server removes that build-time RAM spike.
- **Recommended for an office server:** 4–6 CPU cores, 8+ GB RAM, 50+ GB SSD with full-disk encryption and separate off-server backup storage.
- **Software:** Linux with Docker + Docker Compose v2 (or Podman 4.9+ with `podman-compose`), `bash`, `openssl` 3+, `curl`, and `python3`.

## Quick start

1. **Generate the offline backup keypair on a separate admin machine** (not on this server):

   ```bash
   umask 077
   openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 1825 \
     -subj "/CN=Cornerstone Payroll Backup Recipient" \
     -keyout backup-private-key.pem \
     -out backup-recipient.pem
   ```

   Store `backup-private-key.pem` offline (password manager / encrypted USB). Copy **only** `backup-recipient.pem` to the server (for example `~/.local/share/cornerstone-self-host/certs/backup-recipient.pem`).

2. **Sign-in configuration:**
   - **Real Clerk mode (default):** supply a Clerk development instance's keys **and** the first admin's identity (`SH_ADMIN_EMAIL` + `SH_ADMIN_CLERK_ID`, matching `user_...`) so `bootstrap.rb` binds the first `super_admin` login directly:

     ```bash
     CLERK_SECRET_KEY=sk_test_... \
     CLERK_PUBLISHABLE_KEY=pk_test_... \
     CLERK_ISSUER=https://<instance>.clerk.accounts.dev \
     SH_ADMIN_EMAIL=admin@example.com \
     SH_ADMIN_CLERK_ID=user_... \
       ops/self-host/install.sh
     ```

     To rebind the first admin on an existing install, re-run with `--skip-build --rebind-admin`. Note: under `DEPLOYMENT_ENV=local`, the first bound admin can sign in once MFA is enrolled, but sending new Clerk invitations from inside the containerized API is still blocked by `LocalDeployment::ClerkTarget` (which requires `ops/local-prod/clerk-instance.pin` outside `api/Dockerfile`).

   - **Test stub mode (local proof only, no internet sign-in):** reuses `ops/local-prod`'s test stub issuer (requires `SELF_HOST_ROOT_DOMAIN=cornerstone.localhost` or a subdomain of it, and is refused by the API outside `DEPLOYMENT_ENV=local` + `LOCAL_CLERK_MODE=stub`):

     ```bash
     SELF_HOST_CLERK_MODE=stub ops/self-host/install.sh
     ```

3. **Check health and RLS status:**

   ```bash
   ops/self-host/status.sh
   ```

`install.sh` is safe to run twice. Secrets are generated once into `$SELF_HOST_STATE_DIR/secrets.env` (mode `0600`) and never printed. Only Nginx publishes a port, bound strictly to `127.0.0.1:${SELF_HOST_HTTPS_PORT:-58400}`; PostgreSQL, Redis, and the Rails processes share Nginx's loopback network namespace and expose no host ports.

## TLS certificates

By default, `install.sh` creates a local CA (`certs/local-ca.pem`) and a wildcard certificate (`certs/site.pem`, `certs/site-key.pem`) covering `*.cornerstone.localhost`. On reruns, `install.sh` checks SAN hostname coverage, matching key, and remaining validity (>=24h), renews expired or wrong-domain self-generated leaf certs using the existing local CA, and reloads Nginx in place without recreating it. To use your own certificates, pass `TLS_CERT_FILE`, `TLS_KEY_FILE`, and optionally `TLS_CA_FILE` to `install.sh` (invalid, expired, mismatched, or wrong-domain certs are refused).

For browser access from another workstation, install your CA certificate on client machines (or use a real internal domain with ACME once self-hosted production mode exists).

## Backups and encryption keys

```bash
ops/self-host/backup.sh --cert /path/to/backup-recipient.pem
```

- **Point-in-time consistency:** `backup.sh` briefly pauses running app containers (`worker`, `employee-api`, `staff-api`) for a few seconds while capturing manifest row counts (in a single `REPEATABLE READ READ ONLY` transaction), `pg_dump`, and stored files so all three match the same state. `nginx`, `postgres`, and `redis` stay up, and an `EXIT` trap restarts **only** the app services that were running even if backup fails partway.
- `backup.sh` streams `pg_dump` (read-only transaction) and a `tar.gz` archive of stored files directly into `openssl cms -encrypt -aes-256-gcm` (DER). No readable copy touches disk, and database passwords are never passed in process arguments.
- `manifest.json` records SHA-256 checksums, schema migration version, and table row counts.
- **Who holds the keys:** the server holds **only** the public certificate (`backup-recipient.pem`). It cannot decrypt its own backups. The business owner / administrator holds `backup-private-key.pem` offline (plus a second offline copy of `$SELF_HOST_STATE_DIR/secrets.env` for Active Record encryption keys and `SECRET_KEY_BASE`).
- **What losing the keys means:** losing `backup-private-key.pem` makes every encrypted backup permanently unreadable. Losing `ACTIVE_RECORD_ENCRYPTION_*` keys makes encrypted database columns (SSNs, EINs, bank account numbers) unreadable even after restoring the database.

## Restore

`restore.sh` verifies SHA-256 checksums and checks that **both** the target database and target storage volume are empty before modifying either one. It ensures the `payroll_app` role exists before `pg_restore`, decrypts directly into `pg_restore`, restores stored files into the empty volume, and fails if any table row count differs from `manifest.json`. If a restore fails partway, it prints the exact cleanup commands to drop the partial database and recreate the empty storage volume before retrying.

```bash
ops/self-host/restore.sh \
  --backup ~/.local/share/cornerstone-self-host/backups/backup-YYYYMMDDTHHMMSSZ \
  --key /path/to/backup-private-key.pem \
  --database cornerstone_payroll_restore \
  --create-database \
  --skip-storage
```

## Updates and rollback

```bash
ops/self-host/update.sh --cert /path/to/backup-recipient.pem
```

`update.sh` automatically reuses the installed domain, port, Clerk mode, and offline setting saved in `install.env` (refusing conflicting overrides) and refuses to run over an unfinished `update-in-progress` marker:

1. Takes a fresh point-in-time encrypted backup first (`backup.sh`).
2. Builds the new API image and web bundles without touching live containers.
3. Restores a temporary copy of the database, runs `db:safe_prepare`, `rls:install`, `rls:enforce`, `rls:status`, and `EncryptedDataReadiness.verify!` on the rehearsal copy, and drops the rehearsal database. If rehearsal fails, live containers are untouched.
4. Snapshots the known-good image as `:previous` and web bundles as `*.prev`, runs live migrations with the candidate image before retagging `:current`, swaps web assets, reloads Nginx, and restarts the app containers. If a failure happens before live migrations, original services restart automatically; if it happens during or after live migrations, `:previous`, `*.prev`, and `update-in-progress` are preserved and executable rollback commands are printed immediately.

On completion or live-phase failure, `update.sh` prints executable rollback commands (stopping only the 3 app containers while leaving Postgres/Redis/Nginx running, checking out the previous commit, resetting empty DB and storage targets, restoring the backup, and restarting with the original install settings).

## Outside services and offline behavior

External services are off by default:

- **Email:** captured as JSON files inside the container storage volume (`/rails/storage/mail`); Resend is unused.
- **Files:** stored on local container volume (`/rails/storage/files`); R2/S3 is unused.
- **Analytics & error reporting:** PostHog and Sentry are disabled.
- **AI extraction & external time-tracking:** OpenRouter and AIRE are disabled.
- **Containers offline mode:** set `SELF_HOST_OFFLINE=true` (adds `compose.offline.yml`, setting `internal: true` on the container network) to cut all outbound container internet access while keeping `127.0.0.1:${SELF_HOST_HTTPS_PORT}` reachable.

### Outbound addresses the app or browser pages still reference

| Address | Where | Behavior without internet |
| --- | --- | --- |
| `https://fonts.googleapis.com`, `https://fonts.gstatic.com` | `web/index.html`, `web/src/index.css`, `web/src/employee/employee.css` | Browser falls back to system sans-serif fonts; pages remain usable. |
| `https://tile.openstreetmap.org/{z}/{x}/{y}.png` | `web/src/components/timekeeping/SitePinMap.tsx` | Geofence map tiles stay blank; manual latitude/longitude entry still works. |
| `https://nominatim.openstreetmap.org/search`, `https://places.googleapis.com/v1/places:searchText` | `api/app/services/timekeeping/place_search.rb` | Off by default (`TIMEKEEPING_PLACE_SEARCH_PROVIDER` unset) and blocked by `LocalDeployment`; coordinates are entered directly. |
| `https://<instance>.clerk.accounts.dev`, `https://api.clerk.com`, `https://img.clerk.com`, `https://challenges.cloudflare.com`, `https://*.protect.clerk.com`, `https://clerk-telemetry.com` | Clerk auth SDK (`web/` + `api/`) | Required for real Clerk sign-in; fails offline (sign-in cannot complete). In test stub mode, browser points at `clerk-stub.<root>` and API blocks all external hosts. |
| External documentation/agency links (`irs.gov`, `guamtax.com`, `govguamdocs.com`, `openstreetmap.org`) | Help links clicked by a user | Not fetched automatically; clicking a link fails if the workstation is offline. |

### Document previews without LibreOffice or ImageMagick

The standard `api/Dockerfile` includes `libvips` but neither LibreOffice nor ImageMagick:

- **Works without LibreOffice or ImageMagick:** uploading and downloading any allowed file; inline browser previews for PDF and images (`pdf`, `png`, `jpg`, `jpeg`, `webp`); table previews for spreadsheets (`csv`, `xlsx`, via `SpreadsheetPreview`); check and pay-stub PDF generation (Prawn + `combine_pdf`); tenant logo resizing (`libvips`).
- **Needs LibreOffice (`soffice`):** generating PDF previews for `.doc`, `.docx`, `.xls`, and `.txt` client documents (`ClientDocumentPreviewGenerator`). Without it, upload and original download succeed while `preview_status` transitions to `failed` with `"LibreOffice is not installed on this server"`.
- **Needs ImageMagick (`mini_magick`):** paper timecard OCR image segmentation (`TimecardOcr::CardSegmentationService` / `OcrService`), which is already off when AI extraction (`OPENROUTER_API_KEY`) is off.

## Tests and CI coverage

Run container-free script tests locally:

```bash
bash ops/self-host/test/run.sh
```

- **What CI covers (no containers):** `bash -n` and `shellcheck` on all scripts, static checks on `compose.yml` / `compose.offline.yml` (pinned image digests, non-root users, read-only filesystems, no published DB/Redis ports, loopback-only Nginx port, log rotation, healthchecks), Nginx header/redirect translation and injection refusal, refusal paths in `install.sh`, `backup.sh`, `restore.sh`, and `update.sh`, and an OpenSSL CMS encrypt/decrypt round-trip test.
- **What CI does not cover:** building the Rails/Node images, booting PostgreSQL 17 + Redis + Nginx + Rails in containers, live payday/PDF/WebSocket journeys, live RLS cross-company queries, and real-commit migration updates (verified manually on a Linux server).
