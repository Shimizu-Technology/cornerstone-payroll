# Sentry Error Tracking Runbook

**Related docs:** [Backups and Error Alerts](BACKUPS_AND_ALERTS.md) · [Staging Environment](../STAGING_ENVIRONMENT.md)

Sentry error tracking is **off by default (no-op)** until a DSN is set. Nothing initializes or leaves our servers in development, test, local production copies (`DEPLOYMENT_ENV=local` / `VITE_DEPLOYMENT_ENV=local`), or any deployment where `SENTRY_DSN` / `VITE_SENTRY_DSN` is unset.

On the frontend, Sentry is also disabled during **support sessions** (`supportToken`, mirroring how `web/src/lib/analytics.ts` disables PostHog during support sessions) and on **`/assisted-w4`** routes (checked both at startup and dynamically inside `beforeSend` and `beforeBreadcrumb` so SPA navigations into assisted W-4 cannot emit events or breadcrumbs).

> **Privacy rule:** Never place real DSNs, auth tokens, SSNs, EINs, bank/routing numbers, wages, or employee/customer data in Git, PRs, or chat.

---

## 1. Create the Sentry Org and Projects (US Region)

1. Sign up for the **Sentry Developer (free)** plan and create the organization in the **US region**.
2. Create two projects:
   - **`cornerstone-api`** (platform: Rails)
   - **`cornerstone-web`** (platform: React)
3. Copy each project's Client Key (DSN):
   - Backend DSN → `SENTRY_DSN`
   - Frontend DSN → `VITE_SENTRY_DSN`
4. Create a Sentry Internal Integration or Organization Auth Token with `project:releases` and `org:read` scope for source map uploads (`SENTRY_AUTH_TOKEN`).

---

## 2. Enable Server-Side Privacy Settings in the Sentry Dashboard

Before enabling alerts or setting DSNs on production services, configure **Organization Settings → Security & Privacy** (and verify both projects inherit these settings):

1. Turn ON **Data Scrubber**.
2. Turn ON **Use Default Scrubbers**.
3. Turn ON **Prevent Storing of IP Addresses**.
4. Add the following to **Global Safe / Additional Sensitive Fields**:
   ```text
   ssn
   tin
   ein
   routing_number
   account_number
   bank_account
   gross_pay
   net_pay
   wages
   hourly_rate
   salary
   authorization
   cookie
   ```
5. Route alert notifications to **`leon@shimizu-technology.com`**.

---

## 3. Set Environment Variables on Render (Backend)

Set the `cornerstone-api` DSN on **all three Render services**:
- `cornerstone-payroll-usw` (`APP_PROCESS_ROLE=payroll_web` / `all`)
- `cornerstone-payroll-usw-worker`
- `cornerstone-payroll-usw-employee-api` (`APP_PROCESS_ROLE=employee_web`)

| Variable | Value | Notes |
|---|---|---|
| `SENTRY_DSN` | `<cornerstone-api DSN>` | Secret / not synced in blueprints. Unsetting disables Sentry immediately. |

`RENDER_GIT_COMMIT` is provided automatically by Render and sets the Sentry `release`. `APP_PROCESS_ROLE` tags every event with `process_role`.

---

## 4. Set Environment Variables on Netlify (Frontend)

Set the `cornerstone-web` variables on **both Netlify sites** (staff Payroll site and Employee app site):

| Variable | Value | Notes |
|---|---|---|
| `VITE_SENTRY_DSN` | `<cornerstone-web DSN>` | Enables browser error capture and adds the exact Sentry ingest origin to CSP `connect-src`. Unsetting disables Sentry immediately. |
| `SENTRY_AUTH_TOKEN` | `<Sentry auth token>` | Build-time only. Enables hidden source maps, uploads them via `@sentry/vite-plugin`, and deletes `.map` files from `dist/`. |
| `SENTRY_ORG` | `<Sentry org slug>` | Build-time only, used with `SENTRY_AUTH_TOKEN`. |
| `SENTRY_PROJECT` | `cornerstone-web` | Build-time only, used with `SENTRY_AUTH_TOKEN`. |

Trigger a new deploy on each Netlify site after setting the variables (Vite bakes `VITE_SENTRY_DSN` and runs source map upload at build time).

---

## 5. Rollback

- **Immediate off switch:** Remove `SENTRY_DSN` from Render services and/or `VITE_SENTRY_DSN` (and `SENTRY_AUTH_TOKEN`) from Netlify sites and redeploy. Both SDKs return immediately without initializing.
- **Full rollback:** Revert the PR. No database migrations or schema changes are involved.
