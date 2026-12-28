# Checks & payments: rolling back past check-number drafts

Applies to the release of Checks & payments Phase B (PR #1411) and anything after it.

Time-record seals have their own rollback rule: [PAYROLL_SOURCE_SEALS_ROLLBACK.md](PAYROLL_SOURCE_SEALS_ROLLBACK.md).

## Why this matters

From this release on, saving a paper check with no number makes a **draft**: it has no check number and can't be previewed, printed or marked printed until someone confirms a number. FIT tax deposit checks also start as drafts.

The API before this release doesn't know about drafts. If production is rolled back past #1411 while drafts exist, the older API can:

- render a draft's check PDF with no check number,
- accept **Mark Printed** on it,
- list it in the older pay-run transmittal bootstrap, which has no draft filter.

Rolling forward again doesn't fix those records. Once a check is printed, the current API won't give it a number: a printed check's number is locked. The only way out then is to void the check and create a new one.

## Rule

**After #1411 is deployed, don't roll the API back past it while any unnumbered paper draft exists.** Before a rollback, give every draft a number or void it. If a rollback can't wait, follow "If a rollback already happened" below.

## Before rolling back: list the drafts

Use a read-only session on the **owner (migration) connection**, the same way the deploy kit reads production: `psql` with `PGOPTIONS="-c default_transaction_read_only=on"`. Don't use `rails runner` on production: errors from ad-hoc runners send alert email.

`non_employee_checks` has row-level security. The runtime `payroll_app` role either errors (`RLS context missing`) or, with one company's scope set, sees only that company, so the draft list could look like an all-clear. First prove the session bypasses RLS and sees every company's checks:

```sql
-- bypasses_rls must be true.
SELECT rolname, rolbypassrls OR rolsuper AS bypasses_rls FROM pg_roles WHERE rolname = current_user;
-- visible_companies must match the number of companies with checks.
SELECT count(*) AS visible_checks, count(DISTINCT company_id) AS visible_companies
FROM non_employee_checks;
```

If `bypasses_rls` is false, or the counts are 0 or cover only one company, stop: RLS is filtering this session. Reconnect with the owner connection and run both again.

```sql
-- Unpaid, active paper checks with no number: drafts.
SELECT c.company_id, c.id, c.payable_to, c.amount, c.pay_period_id, c.created_at
FROM non_employee_checks c
WHERE c.payment_method = 'check'
  AND NULLIF(BTRIM(c.check_number), '') IS NULL
  AND c.paid_at IS NULL
  AND c.voided = false
  AND NOT EXISTS (SELECT 1 FROM non_employee_check_supersessions s WHERE s.non_employee_check_id = c.id)
ORDER BY c.company_id, c.id;
```

For each row, staff either:

- **number it:** open it in Checks & payments (`/checks-payments?payment=<id>`), or on the pay run's Non-employee checks worksheet for a pay-run check, enter the number and save; or
- **void it**, if it won't be used.

Run the query again. Roll back only when it returns no rows.

Paid paper checks with no number that were never printed (history recorded without a number, or a catch-up record) don't need this. The current API refuses to print a check with no number. The older API's Mark Printed refuses only catch-up records, and its single-check PDF renders any check with no number, catch-up or not: tell staff not to print or Mark Printed any check without a number while the older API is live.

## If a rollback already happened

1. Run the visibility check and the query above while the older API is live. Tell staff not to print, Mark Printed or Confirm Paid any check without a number.
2. After rolling forward again, look for checks the older API printed without a number. This includes ones that were then confirmed paid: the older API lets a printed check be marked paid.

   ```sql
   SELECT company_id, id, payable_to, amount, printed_at, paid_at
   FROM non_employee_checks
   WHERE payment_method = 'check'
     AND NULLIF(BTRIM(check_number), '') IS NULL
     AND printed_at IS NOT NULL
     AND voided = false
   ORDER BY company_id, id;
   ```

3. For each unpaid one: destroy the paper if it was printed, void the check (Checks & payments → Void), and create a new one with a confirmed number.
4. For each one with `paid_at` set: the payment already went out on a check with no number on file. Don't void it. Find the issued check's number from the bank or the payee, and have the firm record it as a correction through the app's audited edit path. If the app refuses (a printed check's number is locked), log it in the release's follow-up issue for a reviewed data fix. Don't edit it with SQL.

## Rolling back the web app only

The web app can be rolled back on its own. An older page creates paper checks through the current API, which saves a blank number as a draft and never auto-numbers it. Older tabs get "Refresh the page and try again" once for Print, Preview, Voucher, Mark Printed, Confirm Paid, Edit and pay-run check-number saves.
