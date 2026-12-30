# Line-order threshold for pay stubs and checks (#1334)

Deduction and field-entry rows load with no `ORDER BY`, so PostgreSQL can return them in a different order after a row is rewritten. A paycheck's lines read in id order only when the paycheck's id is at least `PAYROLL_LINE_ORDER_FROM_ID`. Every older paycheck reads its lines in the order they load, exactly as before, so its posted stub fingerprint and sealed check-package digest stay valid.

| `PAYROLL_LINE_ORDER_FROM_ID` | Behavior |
|---|---|
| Unset | **Every** paycheck reads in id order, existing ones included. Right for development and test. In production this is the risk the threshold exists to avoid: a posted stub whose rows were rewritten gets a new fingerprint and a correction notice, and a prepared check package reads as outdated. Production logs a WARN at boot. |
| A positive integer, for example `48213` | Paychecks with `id >= 48213` read in id order. Older ones keep their loaded order. |
| Anything else (`0`, `-1`, `12x`, blank, spaces) | Fails closed: every paycheck keeps its loaded order, and the app logs a WARN once. |

## Set it immediately before the deploy that ships #1334

1. **Read the current maximum id, read-only.** Over the Render shell on the Oregon production service (`srv-dce6fot6e07s73dkclig`), print the target first and confirm it is production:

   ```bash
   ssh srv-dce6fot6e07s73dkclig@ssh.oregon.render.com
   cd /opt/render/project/src/api
   PGOPTIONS='-c default_transaction_read_only=on' bin/rails runner '
     c = ActiveRecord::Base.connection
     c.transaction do
       c.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
       abort "not read-only" unless c.select_value("SHOW transaction_read_only") == "on"
       puts c.current_database
       puts "next id: #{c.select_value("SELECT COALESCE(MAX(id), 0) + 1 FROM payroll_items")}"
       raise ActiveRecord::Rollback
     end'
   ```

2. **Set the env var** to that `next id` on every production service that runs the API code, the web service and the background worker alike (the worker runs the pay stub posting sweep). Use *Save only* (no deploy) in the Render dashboard or API. Do it in the same sitting as the deploy.

   A paycheck saved between step 1 and the deploy has an id at or above the threshold, so the new code prints its lines in id order. That is safe unless its stub is posted or its check packaged on the old code before the deploy finishes. Do not post stubs or prepare check packages between step 1 and the end of the deploy.

3. **Deploy.**

## Verify after the deploy

1. The boot log has no `PAYROLL_LINE_ORDER_FROM_ID is unset` and no `is not a positive integer` WARN.
2. In a read-only shell on the new release:

   ```bash
   PGOPTIONS='-c default_transaction_read_only=on' bin/rails runner '
     puts PayrollItem.line_order_from_id.inspect
     puts PayrollItem.new(id: PayrollItem.line_order_from_id - 1).deterministic_line_order?  # false
     puts PayrollItem.new(id: PayrollItem.line_order_from_id).deterministic_line_order?      # true'
   ```

   `line_order_from_id` prints the value you set, not `0` and not `nil`.

## Deploy checklist line

- [ ] `PAYROLL_LINE_ORDER_FROM_ID` is set on the production API web and worker services to `MAX(payroll_items.id) + 1`, read right before this deploy, and the boot log shows no WARN for it.

Leave the variable set afterwards. Removing it makes every existing paycheck read in id order.

## Known limit

The decision follows the paycheck that owns the lines. A new paycheck's YTD-only rows, carried from older paychecks in the same calendar year that no longer appear on the current check, add up those older paychecks' lines in their loaded order. That residual ends when the calendar year rolls over.
