# Fixed line order for pay stubs and checks (#1334)

Deduction and field-entry lines now read in id order. Before, they read in the database's physical row order, which changes when a row is rewritten. A paycheck whose rows sit out of id order prints its lines in a different order after this change, and so does every later paycheck for the same company, employee and calendar year whose YTD rows add it up. The amounts are the same.

Two saved records depend on line order, and the deploy changes neither:

- **Posted employee pay stubs.** The posting sweep compares each posted stub's stored fingerprint with a fresh one. A new line order changes the fingerprint, so the sweep would reissue the stub as a correction and send the employee a notice.
- **Check packages.** A package seals each check's render digest. An unprinted check in a package, or one marked prepared, would read as outdated, and `Mark delivered` would ask for a new package. A printed check is safe: `Mark delivered` accepts it on `check_printed_at` without re-checking the package.

There is no compatibility code for either. The gate below proves before the deploy that no such record exists.

## Gate: run immediately before the deploy that ships this change

The check is read-only. It opens its own `REPEATABLE READ READ ONLY` transaction, stops unless `transaction_read_only` is `on`, and rolls back. It prints counts and ids only, no names or amounts.

**On a server that already runs this change** (staging, or a later re-check):

```bash
cd /opt/render/project/src/api
PGOPTIONS='-c default_transaction_read_only=on' bin/rails payroll:line_order_rollout_check
```

**Before the deploy**, the server still runs the old code, which does not have the task. The check is plain SQL in one file, so pipe it from this branch into `rails runner` over the Render shell (Oregon service `srv-dce6fot6e07s73dkclig`):

```bash
{ cat api/lib/payroll_line_order_rollout_check.rb
  echo 'exit TenantScope.as_system(reason: PayrollLineOrderRolloutCheck::NAME) { PayrollLineOrderRolloutCheck.cli }'
} | ssh srv-dce6fot6e07s73dkclig@ssh.oregon.render.com \
  "cd /opt/render/project/src/api && PGOPTIONS='-c default_transaction_read_only=on' bin/rails runner -"
```

Before running it, print the target the same way (`bin/rails runner 'puts ActiveRecord::Base.connection.current_database'`, with the same `PGOPTIONS`) and confirm it is the production database you mean to check. The report's `database` field repeats it.

It reports:

| Field | Meaning |
|---|---|
| `ids.reordered` | Paychecks whose deductions or field entries in ctid order differ from id order |
| `ids.ytd_dependent` | Later paychecks (same company, employee and calendar year; same-day periods by period id) whose YTD rows add up a reordered paycheck. Wider than a statement's own filters, never narrower |
| `ids.posted_stub_payroll_item_ids` | Paychecks above with a posted employee stub that has a stored fingerprint (`items[].posted_stub_document_ids`) |
| `ids.undelivered_check_payroll_item_ids` | Paychecks above with a check not voided, not delivered under its current check number, and printed, marked prepared or in any check package |
| `ids.blocking` | A posted stub, or an unprinted check in a package or marked prepared |
| `items[].recommendation` | What to do for each id |

**The exit status must be 0 (`"clean": true`).** If it is 1, stop and do not deploy. Follow each blocking id's recommendation:

- **Posted stub:** the lead decides before the deploy. The sweep would send that employee a correction notice for a stub whose figures did not change.
- **Unprinted check in a package or marked prepared:** print and record it before the deploy, or plan to generate a new package for it after the deploy before marking it delivered. Then run the gate again.

A printed, undelivered check is listed with "No action". It does not block.

## Production result

2026-12-15, Oregon production (`neondb`, read-only, piped from this branch while production ran `b89794a3e`): exit 0, clean.

- 10 paychecks had rows out of id order (5 by deductions, 5 by field entries) across companies 4, 6, 7, 10 and 12.
- 32 later same-year paychecks add them up. The round-1 estimate of 12 counted committed company-6 paychecks only; the gate drops the committed and reportable filters on purpose, so it can over-list but never miss one.
- 0 posted employee stubs with a stored fingerprint among all 42.
- 1 undelivered check among all 42: company 6, printed, in confirmed package 16 (six older generated packages for the same period were superseded). Delivery short-circuits on `check_printed_at`, so it does not block.

Run it again right before the deploy; new stubs or packages may exist by then.
