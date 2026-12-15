# Fixed line order for pay stubs and checks (#1334)

Deduction and field-entry lines now read in id order. Before, they read in the database's physical row order, which changes when a row is rewritten. A paycheck whose rows sit out of id order prints its lines in a different order after this change. The amounts are the same.

Two saved records depend on line order:

- **Posted employee pay stubs.** The posting sweep recognizes a stub whose stored fingerprint matches today's facts with only rows reordered. It reissues the stub in the fixed order as an ordinary revision (`money_changed` and `ytd_changed` false), sends no correction notice, and writes an `employee_documents#pay_stub_lines_reordered` audit log entry.
- **Prepared check packages.** The sealed render digest is unchanged. A prepared package for an affected paycheck would read as outdated, and `Mark delivered` would ask for a new package. The change ships with no package code because production has none of these packages (check below).

## Before deploying

Run this read-only check against the target database (Render shell, `PGOPTIONS='-c default_transaction_read_only=on' psql "$DATABASE_URL"`). Confirm `transaction_read_only` is `on`.

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT current_database(), current_setting('transaction_read_only');
WITH affected AS (
  SELECT payroll_item_id FROM payroll_item_deductions GROUP BY 1
  HAVING array_agg(id ORDER BY ctid) <> array_agg(id ORDER BY id)
  UNION
  SELECT payroll_item_id FROM payroll_item_field_entries GROUP BY 1
  HAVING array_agg(id ORDER BY ctid) <> array_agg(id ORDER BY id)
)
SELECT count(*) AS prepared_undelivered_affected
FROM affected a JOIN payroll_items pi ON pi.id = a.payroll_item_id
WHERE pi.check_printed_at IS NULL AND pi.check_prepared_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM check_events ce WHERE ce.payroll_item_id = pi.id AND ce.event_type = 'delivered')
  AND EXISTS (SELECT 1 FROM check_print_runs r, jsonb_array_elements(r.manifest) e
              WHERE r.status IN ('prepared', 'generated') AND e->>'key' = 'payroll_item:' || pi.id);
ROLLBACK;
```

Expect `0`. If it is not zero, generate a new check package for each listed paycheck after the deploy, before marking it delivered. Printed checks are not affected: `Mark delivered` accepts a printed check without re-checking the package.

On 2026-12-15 production (Oregon) returned 0. Ten paychecks across five companies had rows out of id order. None had a posted employee stub or a prepared, undelivered check package. One was a printed, undelivered check in a confirmed package.
