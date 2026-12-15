# Verify the last AIRE payroll after the clock switch

The payroll reviewer runs this check after the switch and before approving the first native payroll. It reads stored evidence for one company. It cannot lock a batch, change ownership, send a receipt, issue a check or move money. It has no scheduled job or UI. Use an authorized, isolated copy of the records. Do not point this procedure at production.

## Choose the period

Use the approved calendar and the **first native work date in Guam**. The AIRE lock can occur later. These are examples, not payment deadlines.

| Last AIRE work dates | First native work date | Example AIRE lock |
| --- | --- | --- |
| Dec 16–31, 2026 | Jan 1, 2027 | Jan 7, 2027 |
| Jan 1–15, 2027 | Jan 16, 2027 | Jan 22, 2027 |

1. Confirm the company ID and last regular payroll ID against the signed cutover record. If the ownership fence is installed, check that it shows native time active for this date and source.
2. Obtain the frozen, applied AIRE batch, its checksum, the approved calculation, approval and commit history, and the latest verified AIRE workforce snapshot covering all claimed entries. Include carryovers, manual allocations and any correction receipts. A shift ending exactly at midnight owns no time on the new day. A shift continuing past midnight needs review.
3. Collect delivery evidence for each current instrument, including voids and replacements. For every open line, use the approved obligation register to confirm one owner, one payment route and the earliest applicable statutory or policy deadline. Include any obligations missing from the local archive. Never infer a deadline from a batch lock date.

## Run the check

From the repository root, substitute the two numeric IDs and the approved date. This example uses synthetic IDs.

```sh
cd api
bin/rails timekeeping_cutover:verify_last_legacy_close \
  COMPANY_ID=14 PAY_PERIOD_ID=201 NATIVE_EFFECTIVE_ON=2027-01-01
```

The task prints the configured database, host and port to standard error before looking up the company. Standard output contains one JSON report. Exit 0 means the check passed. Any nonzero exit or missing report stops the close.

### Supply the open lines

For open lines, add `REMAINING_OBLIGATIONS_JSON` to the same command. Enter only IDs, the owner code, a date and an integer path count. Keep employee details, bank references, documents and explanations out of shell history and the report.

```sh
bin/rails timekeeping_cutover:verify_last_legacy_close \
  COMPANY_ID=14 PAY_PERIOD_ID=201 NATIVE_EFFECTIVE_ON=2027-01-01 \
  REMAINING_OBLIGATIONS_JSON='[{"source_time_entry_id":"202","owner_system":"native_payroll","due_on":"2027-01-08","paying_path_count":1}]'
```

Use exactly one identifier per row. Supply each row once.

| Identifier | Record |
| --- | --- |
| `payroll_item_id` | Unpaid item on this run, including a void with no delivered replacement |
| `source_time_entry_id` | Held or excluded AIRE entry in the frozen batch |
| `excluded_employee_id` | ID of the payroll exclusion row, distinct from the worker ID |
| `disposition_id` | Open late-correction plan, including a linked payroll still awaiting payment |
| `external_obligation_id` | Open converted payroll obligation, when the conversion model is available |
| `obligation_id` | Additional ID from the approved register. It cannot cover a missing row above. |

Use `legacy_last_payroll`, `native_payroll` or `correction_run`. A next-regular plan belongs to native payroll and a corrective paycheck belongs to the correction run. The verifier checks the supplied date against today in Guam and any earlier recorded deadline. The operator must substantiate the deadline and count against the register. The verifier cannot see another system's live queue.

## Read the result

- **Boundary or ownership blocker** — Stop if the selected period includes a native date, a native application exists, or a claimed shift crosses the boundary. Compare the calendar, entry dates and allocations. Keep both systems from paying the disputed hours.
- **Batch, history, audit or seal blocker** — Compare the frozen export and verified archive with the exact approved revision. Payroll skips seals when no native clock subjects exist. In that case this check requires the approved client review snapshot. A missing seal on a partially sealed run still blocks. Escalate changed evidence for payroll review.
- **Payment blocker** — Compare each payroll item ID and state with delivery or settlement evidence. Prepared and printed checks do not count. A void retires the old instrument. A delivered replacement counts once. An unconfirmed deposit or a replacement hold remains unpaid. The committed net less delivered net must be `0.00`. Recording a future path cannot cure an unpaid committed amount.
- **Obligation blocker** — Resolve missing, duplicate, conflicting or overdue routes with the payroll owner. A linked commit alone cannot establish delivery. Never extend a recorded deadline to pass this check.

Rerun after the authorized workflow has corrected the evidence and refreshed the isolated copy. Retain the JSON, including the as-of date, batch and history hashes, totals, obligation count and `report_sha256`, with the restricted cutover record. The digest covers compact JSON with recursively sorted keys and the digest field omitted. Compare the batch hash with the frozen export. A passing report leaves open routes under follow-up until delivery. It grants no permission to release payroll or change clocks.
