# AIRE semimonthly shadow comparison

**Keep one active clock.** `aire-services` remains the sole clock. Leave `timekeeping.phone_clock` OFF on AIRE company 2. Never ask anyone to clock twice. Payroll continues on the existing authorized path. This drill has no apply, acknowledgement, receipt, issue or payment step.

The reviewer compares a complete locked Batch v2 with a committed regular run and the evidence of delivery. A clean synthetic rehearsal proves only that the harness works. It cannot establish that a real period reconciled.

## Prepare an isolated reader

1. Before live shadow, confirm Phase 2 acceptance and cohort observation, both organizations’ authorized signers, and dated approval of the cutoff, processing and payment deadlines. Get approval before involving staff or contacting anyone. Stop if the schedule cannot meet those deadlines.
2. Follow [Recovery drill §4](runbooks/RECOVERY_DRILL.md#4-isolation-and-safety-rules). Use an encrypted temporary Neon point-in-time restore (PITR) containing the committed run, its history and delivery evidence. Record the restore time and direct endpoint separately. Verify the endpoint belongs to that temporary branch and differs from production. Keep zero Solid Queue workers, schedulers, web processes and dispatchers on the branch. Never replay copied queues.
3. Use an isolated runner with network access restricted to that restore. Have the restore administrator supply a SELECT-only role with `default_transaction_read_only=on`, direct TLS with `sslmode=verify-full`, and the required trust root. Inject its URL privately as `TEST_DATABASE_URL`. Set `SHADOW_RESTORE_HOST` and `SHADOW_RESTORE_DATABASE` independently from the approved restore inventory. Never print the URL. Do not set these from a connection string you are trying to verify.
4. Use a clean environment with no production database variables, provider credentials, SMTP configuration, telemetry keys or writable storage. Keep source exports on the encrypted drill host, mounted read-only. No local PII dumps, raw payload logs, shell tracing, screenshots or reports in tickets. Run only these tasks on the restore. **Never run specs, database setup, migrations, seeds or imports there.**

From `api/` on that runner, use Rails' test mail adapter and pause connected payroll. This profile only selects the runtime and adapter. It does not prepare a test database.

```sh
unset DATABASE_URL RLS_DATABASE_URL PGHOSTADDR PGSERVICE RESEND_API_KEY CLERK_SECRET_KEY
unset OPENROUTER_API_KEY CLICKSEND_API_KEY TWILIO_AUTH_TOKEN SENTRY_DSN PORTAL_EMAIL_TRANSPORT
export RAILS_ENV=test DEPLOYMENT_ENV=test CONNECTED_PAYROLL_MODE=paused
export PORTAL_EMAIL_NOTIFICATIONS_ENABLED=false WRITE_ENABLED=false LIVE_MAIL_ENABLED=false
export SOLID_QUEUE_IN_PUMA=false
umask 077
bin/rails aire_shadow:rehearse_edge_cases
```

Check the printed host, port and database against the approved target before each run. The task prints them to stderr before checking `current_database()` and the remote read-only default. It rejects pooled endpoints, unexpected targets, live mail and write flags. For synthetic development only, the accepted local target is `cornerstone_payroll_test_p318_shadow` at `localhost:5432`. Never restore real data there.

Require all nine rehearsal results to be true. They cover pending and denied worked OT, weighted mixed rates with holiday and PTO preserved, a paid 29:59 meal, a fully relieved unpaid 30:00 meal, on-duty meals, paid rests, a shift crossing the Guam midnight period boundary, and the fallback from Other to Flight Hours.

## November 16–30, 2026 dry run

Verify the calendar, company 2, committed run 186, batch ID and checksum in the approved evidence. Use the restored [finalized import](AIRE_FINALIZED_BATCH_IMPORT.md) by default.

```sh
bin/rails aire_shadow:compare COMPANY_ID=2 PAY_PERIOD_ID=186 BATCH_ID=AIRE-PAY-20261213-26B5EF0DFD6D
```

Cross-check the paper register against **17 checks and $11,760.30 net**. Treat these as control totals to verify independently. Printed or prepared checks can still lack delivery proof. Resolve any count, amount, date or evidence gap before sign-off.

## December 1–15, 2026 live shadow

Immediately after **December 22 at 17:00 ChST (07:00 UTC)**, verify the [confirmed calendar revision](AIRE_PAYROLL_CALENDAR_SYNC.md), effective cutoff, finalized batch ID and SHA-256. Preserve the locked evidence on the isolated host. If a confirmed override changed the cutoff, stop and confirm the revised plan. Never force a lock or trigger an import for this drill.

The lock alone cannot establish pay. Wait for the normal run to commit, then take a fresh isolated restore and repeat preparation. Run the comparison with the confirmed December IDs. A missing delivery holds sign-off. Repeat from a later approved restore after the ordinary payment path records delivery. Keep the same locked batch and compare both report digests.

```sh
bin/rails aire_shadow:compare COMPANY_ID=2 PAY_PERIOD_ID="${DEC_RUN_ID:?}" BATCH_ID="${DEC_BATCH_ID:?}"
```

## Inputs and limits

- The stored adapter reads the applied `TimeTrackingImport.raw_payload`. For an independent read-only export, add `SNAPSHOT=/run/aire/batch.json` to either comparison. Supply the complete finalized Batch v2 object. Both adapters check the source, contract, exact dates, cutoff, totals, canonical checksum and applied import. A calendar requires its verified event. The export replaces only the AIRE input. The isolated Payroll database is still needed for the committed side. Never use a live preview or import an [external workforce history bundle](EXTERNAL_WORKFORCE_HISTORY_SNAPSHOT.md) as part of this drill.
- Batch v2 carries net hours. To audit raw breaks, supply `SHIFTS=/run/aire/shifts.json`, a verified read-only array of original intervals keyed by `source_time_entry_id`, `line_key` and integer `version`. Bind the export checksum to the reviewed batch in the evidence log. Include every non-correction adjustment, repeating the original interval under each applicable line key for overnight work. Supply ordered, nonoverlapping breaks. Example synthetic row below. Without intervals, the report verifies allocated hours only. Require separate interval evidence for actual paid-break cases.
- The comparator checks Sunday through Saturday at 40 hours, including earlier committed allocations in the same week. Confirm the restore includes all boundary work and revisions. Review signed corrections on their original dates. Missing context or unverified rates block acceptance. Worked OT held for authorization enters the shadow as payable and remains a finding. Other batch exclusions stay visible for separate review.
- Payroll supplies period-effective rates and saved leave, tax, deduction and calculation inputs. The replay uses an unsaved item inside a rolled-back read-only transaction. It never calls the live apply path. The weighted weekly premium check is separate from the historical calculator. A difference holds the run. Batch v2 has no dedicated double-time column. A `double_time` category must map to a rate twice the primary rate and carry its hours once in regular hours. A conflicting split fails.
- A current check delivery or a confirmed direct-deposit settlement must exist by payday. Count only the delivered successor of a replaced check. Voids, stale check numbers, print history and a payroll commitment alone cannot prove issue.

```json
[{"source_time_entry_id":"41","line_key":"L1","version":2,
  "in":"2026-11-16T08:00:00+10:00","out":"2026-11-16T16:30:00+10:00",
  "breaks":[{"type":"unpaid_meal","fully_relieved":true,
    "in":"2026-11-16T12:00:00+10:00","out":"2026-11-16T12:30:00+10:00"}]}]
```

## Review differences and sign off

The task writes canonical JSON to stdout and the target and Markdown summary to stderr. Keep both in restricted encrypted evidence storage. The report uses numeric IDs and batch-specific worker codes. Compare `shadow − committed` for each numeric delta. Counts refer to comparisons. Each worker takes the worst classification among their comparisons.

| Classification | Evidence | Decision |
| --- | --- | --- |
| `exact_match` | Equal identities, hours and amounts, with zero tolerance, or a satisfied evidence check | Confirm roster, line coverage and delivery controls. |
| `explained_diff` | `unmapped_worker` for a separately documented new contractor, `missing_category_mapping` for a documented configuration gap with an independently verified saved rate, or `salaried_non_clocked_worker` for a salaried worker paid without clocked time (no AIRE mapping, no allocation, no overtime) whose salary was independently verified | Both reviewers must verify the audit record, scope and payment resolution. |
| `unexplained_diff` | Any undeclared gap, changed rate or revision, missing or extra line, held worked OT, cent difference or missing or late delivery | Stop. Investigate through the ordinary authorized process. Never edit the restore or suppress a finding. |

Start without exceptions. For a reviewed structural finding only, add `EXCEPTIONS=/run/aire/exceptions.json` containing an array of objects with the report's `batch_sha256`, `worker`, exact `reason` and a positive integer `audit_id` referencing the restricted approval record. The tool checks the reference format and scope. The signers verify the external record and any separately owed wages. Duplicate, stale, unused and unsupported declarations fail. `salaried_non_clocked_worker` is reported only when every check holds. The committed payroll item, the employee, the compensation in force at period end and any recorded calculation snapshot all say salary (a snapshot that is present but lacks an employment type fails). There is no mapping on the AIRE source and no allocation in the period. The item's timekeeping source is blank or `schedule`. Overtime, holiday and PTO hours are all recorded as explicit zeros (a blank is not zero). There is no salary overtime pay and no wage-rate bucket. Every earning is a salary-type category (`salary`, `bonus`, `tips`, `service_charge`, `other`, `non_taxable`) without hours, and at least one exists. Nominal `hours_worked` (for example 88.0 on a schedule item) is not checked, because the salary calculator never bills it. Hourly pay would show up in one of the other checks. Any other unmatched payroll worker stays `payroll_only_worker`, which cannot be excepted. Delivery evidence is still checked for the salaried worker. A structural explanation cannot excuse a separate hours, money or delivery finding.

Require a zero exit, **`counts.unexplained_diff == 0`**, all rehearsals passing, balanced check and transfer totals, complete source and timely delivery evidence, and both signers' dated approval. A refusal or missing report is a hold. Verify `report_sha256` by removing that field, sorting object keys recursively, preserving array order and hashing the compact UTF-8 JSON without a trailing newline. Record the code revision, batch and report digests, control totals, audit IDs and decision. Delete the temporary branch and revoke drill access under the recovery procedure. Sign-off does not enable a second clock or authorize cutover.
