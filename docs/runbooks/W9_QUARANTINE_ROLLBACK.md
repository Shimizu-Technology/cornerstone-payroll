# Quarantined W-9s: rolling back past onboarding slice 2

Applies to the release of onboarding slice 2 (PR #1448) and anything after it.

## Why this matters

From this release on, staff or a client manager can mark a signed W-9 as "reached the wrong person". The review becomes `quarantined`, and the form, its taxpayer ID and any scan are closed to everyone except staff opening the incident with a reason.

The API before this release doesn't know that status. The rows survive a rollback (the migration refuses to roll back while one exists), but an older API, running alone or beside the new one, opens the W-9 again in four places:

- staff and client W-9 reviews: the list with every status, one review, the masked copy and the full copy,
- the W-9 section on the contractor's page, for staff and clients,
- the contractor's signed form scans, list and download, for staff and clients,
- the contractor's own W-9 page in the employee app.

Turning `hr.form_requests` off doesn't close these. It also removes the reason and second sign-in step a client needs for a scan.

## Rule

**Count the quarantined W-9s before redeploying an older build. If there are any, either roll forward instead, or first turn off `hr.w9_digital` and `hr.signed_form_uploads` for every client listed.** No guard in the older API can enforce this, so it is a runbook step.

While `hr.w9_digital` is off, the first, second and fourth answer 404, W-9 scans are left out of the scan list, and their download answers 404. `hr.signed_form_uploads` closes the scans a second way. Both also stop new W-9 links, signing and paper uploads for that client, and `hr.signed_form_uploads` stops W-4 and I-9 scans too, so tell the client first.

If the query below returns no rows, the rollback needs nothing more for quarantined W-9s.

A deploy guard outside this repo also refuses to deploy a build without migration `20261220130000` while quarantined rows exist. It checks the target at the moment of the deploy. It doesn't stop a quarantine made later, or an older instance that is already running, so the rules here still apply.

## When this release first goes out

**Old instances can still serve reads after the first quarantine.** Only the new build can quarantine, and only for a client with `hr.form_requests` on. But that switch came out earlier, so a client may already have it on. The web API, the worker and the employee API are separate services on one database, and each deploys on its own. Once the first new web instance is up, a W-9 can be quarantined while an old web instance is draining, or while the employee API is still on the old build. That old instance then shows the W-9 in the places above. The employee API shows the masked taxpayer ID in the employee app, and it stays that way until it is deployed too, not just for a few minutes.

So keep quarantine out of reach until no old instance is left:

1. Before the deploy, list the clients with the switch on:

   ```sql
   SELECT s.company_id, c.name AS company
   FROM company_module_switches s
   JOIN companies c ON c.id = s.company_id
   WHERE s.key = 'hr.form_requests' AND s.turned_off_at IS NULL
   ORDER BY s.company_id;
   ```

   Use the owner connection and the `bypasses_rls` check below.
2. Turn `hr.form_requests` off for each one. While it's off, a client manager also loses the reason and second sign-in step for full scan copies, so do this right before the deploy.
3. Deploy the web API, the worker and the employee API. Check that each one is live on the new commit and its old instance has stopped.
4. Run the quarantine query below. It should return no rows.
5. Turn `hr.form_requests` back on for the clients from step 1. Don't turn it on for anyone else before this point.

If no client has the switch on, steps 2 and 5 drop out, and nothing can be quarantined during the deploy.

If a W-9 was quarantined while an old instance was still running, follow "If a rollback already happened".

## Before rolling back: list the clients

Use a read-only session on the **owner (migration) connection**: `psql` with `PGOPTIONS="-c default_transaction_read_only=on"`. Don't use `rails runner` on production.

`employee_w9_review_requests` has row-level security. First prove the session bypasses it, or the count can be a false zero:

```sql
-- bypasses_rls must be true.
SELECT rolname, rolbypassrls OR rolsuper AS bypasses_rls FROM pg_roles WHERE rolname = current_user;
```

If it is false, stop and reconnect with the owner connection.

```sql
SELECT r.company_id, c.name AS company, count(*) AS quarantined_w9s, max(r.quarantined_at) AS last_quarantined_at
FROM employee_w9_review_requests r
JOIN companies c ON c.id = r.company_id
WHERE r.status = 'quarantined'
GROUP BY r.company_id, c.name
ORDER BY r.company_id;
```

## Steps

1. Turn `hr.form_requests` off for every client that has it on, so no one can quarantine another W-9 during the rollback.
2. Run the query.
3. For each client listed, turn off `hr.w9_digital` and `hr.signed_form_uploads` in the current build, while it is still live.
4. Check one listed contractor: the W-9 section and the scan download both answer 404.
5. Redeploy the older build. Leave the migration in place.
6. Keep both switches off for those clients until the API is rolled forward again.

## If a rollback already happened

1. Run the query, and turn `hr.w9_digital` and `hr.signed_form_uploads` off for the listed clients at once. Turn `hr.form_requests` off too, for every client that has it on: if the new build is still running beside the older one, that stops anyone quarantining another W-9 the older build would show. On its own it closes nothing.
2. Check the audit log for reads while the older build was live: `employee_w9#masked_copy`, `employee_w9#agency_copy` and `signed_form_upload#download`, for the listed clients' quarantined submissions and scans. Opening a review or the W-9 section on screen isn't audited, so treat the masked details as possibly seen.

## Why there is no database guard

Row-level security could hide quarantined rows from a build that doesn't ask for them, the way `employee_tax_id_history` does. It wasn't added:

- Hiding only the review isn't enough. The older build reads the submission and the scan directly, and shows them even when their review is missing.
- Both are append-only tables with no quarantine column, so their policies would need a lookup on every read, through a new security-definer function, because a policy's own lookup is filtered by the review's policy too.
- The current build keeps quarantined W-9s out by looking them up. If any one of those reads forgot to ask for hidden rows, the lookup would come back empty and the W-9 would show. A missed setting would open the form instead of closing it.
- `rls:install` and `rls:enforce` compare policies with the build's own `db/rls_policies.sql`. The older build would report the policies as wrong, and running its `rls:install` would remove them.
