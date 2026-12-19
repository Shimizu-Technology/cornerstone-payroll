# IRS TIN Matching: rolling back past onboarding slice 3

Applies to the release of onboarding slice 3 (PR #1445) and anything after it.

## Why this matters

From this release on, staff can record IRS TIN Matching results (`employee_tin_match_results`). A recorded **mismatch** for a contractor's current name and TIN blocks the 1099 sign-off (`PAYEE_TIN_MISMATCH` on Year End) and is part of the 1099 inputs fingerprint, so it expires an earlier "Mark 1099s ready" sign-off.

The API before this release doesn't read that table. The rows survive a rollback (the table is append-only and its migration refuses to roll back while any result exists), but an older API running alone or beside the new one:

- doesn't list `PAYEE_TIN_MISMATCH` on Year End, so staff can mark the 1099s ready,
- leaves the mismatch out of the 1099 inputs fingerprint, so a sign-off made before the mismatch was recorded counts as current again,
- can then produce final official 1099 copies and the final 1099 e-file for a payee the IRS said doesn't match.

Rolling forward again brings the blocker back, but it can't recall copies or files already issued.

## Rule

**After #1445 is deployed, a code-only rollback past it must pause final 1099 work for every client with a recorded mismatch, until the API is rolled forward again.** No guard in the older API can enforce this, so it is a runbook step.

If the query below returns no rows, the rollback needs nothing more for TIN Matching.

## Before rolling back: list the clients with a recorded mismatch

Use a read-only session on the **owner (migration) connection**, the same way the deploy kit reads production: `psql` with `PGOPTIONS="-c default_transaction_read_only=on"`. Don't use `rails runner` on production.

`employee_tin_match_results` has row-level security. First prove the session bypasses RLS:

```sql
-- bypasses_rls must be true.
SELECT rolname, rolbypassrls OR rolsuper AS bypasses_rls FROM pg_roles WHERE rolname = current_user;
```

If it is false, stop and reconnect with the owner connection.

```sql
-- Clients and contractors with any recorded mismatch. Without the
-- fingerprint key SQL can't tell whether a mismatch is for the current name
-- and TIN, so count every one.
SELECT r.company_id, c.name AS company, count(DISTINCT r.employee_id) AS contractors_with_mismatch,
       max(r.created_at) AS last_recorded_at
FROM employee_tin_match_results r
JOIN companies c ON c.id = r.company_id
WHERE r.result = 'mismatch'
GROUP BY r.company_id, c.name
ORDER BY r.company_id;
```

## While the older API is live

For every client in that list, tell staff:

1. Don't use **Mark 1099s ready** on Year End.
2. Don't download the final 1099 e-file or official 1099 copies in **Print and file**.
3. Check each listed contractor's W-9 and TIN by hand before any 1099 work resumes.

Drafts and previews are fine; they aren't filed.

## If a rollback already happened

1. Run the query above, and pause final 1099 work for the listed clients as described.
2. After rolling forward, open Year End for each listed client. If the 1099s were marked ready or final files were downloaded while the older API was live, treat them as not filed: the current API lists the mismatch again, and the sign-off expires.

## Other slice 3 items on rollback

- **TIN replacement notices.** The release emails a contractor when an applied W-9 replaced their TIN. The address is the contractor's email at Apply time, kept in the Apply's audit row (`tin_replaced_notice_to`). A job sends it and retries once; the recurring sweep (`retry_w9_tin_replaced_notices`) runs every 15 minutes and tries again once 10 minutes have passed since the last failure, up to 8 attempts in all, for 30 days after the Apply. The older API has neither. To see which notices are still owed after a rollback, list applied replacements that were never delivered, with their age and failure count:

  ```sql
  SELECT a.company_id,
         a.record_id AS w9_review_id,
         a.created_at AS applied_at,
         date_trunc('minute', now() - a.created_at) AS age,
         count(o.id) FILTER (WHERE o.metadata ->> 'outcome' = 'failed') AS failed_attempts,
         max(o.metadata ->> 'skip_reason') AS skip_reason,
         CASE
           WHEN count(o.id) FILTER (WHERE o.metadata ->> 'outcome' = 'skipped') > 0 THEN 'manual outreach (skipped)'
           WHEN a.created_at <= now() - interval '30 days' THEN 'manual outreach (past 30 days)'
           WHEN count(o.id) FILTER (WHERE o.metadata ->> 'outcome' = 'failed') >= 8 THEN 'manual outreach (out of attempts)'
           ELSE 'roll-forward sends it'
         END AS next_step
  FROM audit_logs a
  LEFT JOIN audit_logs o
    ON o.action = 'employee_w9#tin_replaced_notice'
   AND o.record_type = 'EmployeeW9ReviewRequest'
   AND o.record_id = a.record_id
   AND o.company_id = a.company_id
  WHERE a.action = 'employee_w9#applied'
    AND a.record_type = 'EmployeeW9ReviewRequest'
    AND a.metadata ->> 'tin_replaced' = 'true'
  GROUP BY a.id, a.company_id, a.record_id, a.created_at
  HAVING count(o.id) FILTER (WHERE o.metadata ->> 'outcome' IN ('sent', 'captured')) = 0
  ORDER BY next_step, a.company_id, a.created_at;
  ```

  Read `next_step`:
  - **roll-forward sends it**: under 30 days old and fewer than 8 failed attempts. Once the current API is back, the sweep sends it within about 15 minutes, to the address recorded at Apply. Nothing to do unless the rollback will outlast the 30 days.
  - **manual outreach**: the app won't send it. Contact the contractor directly and tell them a W-9 replaced their taxpayer ID on file (never include the TIN). That covers notices past 30 days, ones that failed 8 times, and skipped ones: `no_email` or `invalid_email` (no usable address at Apply), `email_not_sent` (email delivery was off), or `recipient_not_recorded` (an Apply from before the address was kept; the email on file now may not be the contractor's).

- **Client manager reviews.** Both release gates (`hr.form_requests` and `client_portal.manager_app_access`) are off by default. Turn them off before a rollback if they were turned on.
