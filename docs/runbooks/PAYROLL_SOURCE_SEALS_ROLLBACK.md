# Time-record seals: rolling back, and converting history

Applies to the release that includes PR #1500 (evidence version 4) and anything after it.

## Why this matters

Approving or committing a payroll whose employees use the time clock saves a **seal**: a record of the time that payroll was based on. From #1500 on, new seals are version 4, even while `PAYROLL_SOURCE_HOLD_RULE` is `off`. A payroll already approved with a version 3 seal is committed with a version 3 seal.

The API before #1500 can't read version 4. It treats every version 4 seal as changed time:

- an approved payroll won't commit until someone withdraws the approval and approves it again,
- a committed payroll won't print or download checks or confirm bank payment, and shows "Time changed after commit", usually with no changes listed (after a history conversion, the converted time can be listed as added),
- Last Legacy Close and First Native Close fail.

Payrolls with no time clock employees have no seals and aren't affected.

## Rule

**Don't roll the API back past #1500 once a version 4 seal exists. Fix forward.**

Check in a read-only session on the owner connection. `CHECKS_PAYMENTS_ROLLBACK.md` explains how, and how to prove the session sees every company first.

```sql
SELECT company_id, stage, evidence->>'version' AS version, count(*)
FROM payroll_source_seals
GROUP BY 1, 2, 3
ORDER BY 1, 2, 3;
```

No version 4 rows: rolling back is safe for this reason. On December 29, 2026, before the release, production had no seals of any version.

If a rollback already happened, roll forward again. Version 4 seals read correctly as soon as the newer API is back. Don't edit or delete seals, and don't make a late-correction plan just to clear the message.

## Before converting a company's history

Run the same query for that company. If it has any seal older than version 4, stop and bring it back to engineering before converting:

- the conversion refuses dates covered by an older commit seal, including the seal of a payroll that was later voided and replaced,
- it doesn't check payrolls that are approved but not committed. Converting under an older approval seal would show that history as added time.

Both cases need version 3 or older seals, so a company that starts using the time clock after this release can't reach them.

One rule holds for every version: **convert history before approving the company's first payroll paid from the clock.** That payroll counts converted shifts in its first workweek, because they decide overtime. Converted later, they show as time added after approval.

## Turning the payment hold rule on, or back off

`PAYROLL_SOURCE_HOLD_RULE` is a server setting for every company at once: `off` (the default), `shadow` (behaves like `off`) or `on`. Changing it needs no migration and doesn't touch seals.

With it `on`, a committed payroll that is on hold:

- can't print, download, reissue or hand out a check, and can't confirm a bank payment. Pay stubs still open, because they pay nobody.
- can't have a tax or other payment printed, or recorded as printed or paid: not one at a time, not in a batch, not with a receipt in Taxes owed, and not through **Catch up past payments**. If the payment already went out, record it once the hold is cleared. It can still be voided.
- can still have a check's amount fixed with **Replace check**. The new check waits for the same hold.
- says so on the pay run, the print window, the paychecks list, the check register, Lost check, Reissue, Replace check, and tax and other payments, with a link to the pay run's time check, where it is cleared.

Who clears it:

| Hold | Who | How |
|---|---|---|
| `payroll_source_unconfirmed` | Organization Admin | **Review time for this payroll** |
| `payroll_source_changed` | Someone who can approve late corrections | Approve the late-correction plan and link it to a later payroll |
| `payroll_source_missing_seal` | Engineering | Find out why the seal is missing. Don't write one by hand. |

Going back to `off` keeps every confirmation, and a confirmed payroll still prints. Payrolls committed without a seal that only the `on` rule let through are held again, and nobody can confirm time while it is `off`. Run the shadow report first to list them (`docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md`, section 5.2).
