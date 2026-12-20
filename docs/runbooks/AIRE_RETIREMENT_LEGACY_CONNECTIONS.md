# Rehearse retirement of AIRE connections

Phase 5, p5.05 (#902). The payroll reviewer and integration operator use this check on a disposable copy. **Keep the live December 1–15 and December 16–31 closes connected.** This release changes no schedules, source flags, ownership fences or permissions. A pass authorizes no production detachment.

The guard follows the original source ID. An active source uses normal processing even behind a native ownership fence. That fence still controls individual periods. A different active connection never inherits the retired connection's messages.

## Drain before any approved retirement

1. Keep the original connection available. Finish both legacy closes, reconcile the [last legacy close](AIRE_CUTOVER_LAST_LEGACY_CLOSE.md) and confirm the [first native close](AIRE_CUTOVER_FIRST_NATIVE_CLOSE.md). Agree a final intake time with the producer. Stop creating new legacy work for this company at that boundary. Leave the shared scheduler running for other companies.
2. Match the producer's final event, batch and publication receipts to Payroll. Resolve holds, payment options, payment attestations and any ambiguous response with the authorized payroll reviewer. Use the original command and event IDs for retries. Never infer delivery from an enqueue time, an empty queue, a timeout or a local refusal.
3. Let both dispatchers run. Review scheduled, ready, claimed and failed Solid Queue jobs for the classes below. Account for every in-flight operation on both sides. A reservation lasts five minutes for calendars and events. An undelivered acknowledgement or receipt can wait 30 minutes before redispatch. Wait for the actual terminal receipt, even when a retry is scheduled later.
4. Inspect the company across **all** its source IDs on a fresh, isolated copy. The following read-only inventory can run before detachment. Set `COMPANY_ID` to the approved numeric ID in that shell. First confirm the effective database and server against the isolated target.

```bash
cd api
bin/rails runner 'c = ActiveRecord::Base.connection_db_config.configuration_hash; puts [Rails.env, c[:database], c[:host] || ENV["PGHOST"] || "local socket", c[:port] || ENV["PGPORT"]].compact.join(" ")'
bin/rails runner 'id = Integer(ENV.fetch("COMPANY_ID"), 10); TenantScope.with_company(id) { ActiveRecord::Base.while_preventing_writes { puts JSON.generate(Timekeeping::Retirement::PendingWork.counts(Company.find(id))) } }'
```

Every count must reach zero. Reconcile nonzero counts through the authorized workflow on the original system. Refresh the copy and repeat. Do not clear timers, delete jobs, mark rows delivered by hand or bypass quarantine.

| Inventory | What blocks retirement |
| --- | --- |
| Batch and entry acknowledgements, accounting correction receipts | Any missing delivery timestamp, including dependent payment and cancellation receipts |
| Calendar publications | Pending versions, failed versions with retries and the latest failed revision even without a retry timer |
| Finalized events | Pending or failed verification, including events without a timer |
| Late hours | Unapplied runs that have neither been rejected nor cancelled. Reconcile ambiguous outcomes with the producer |
| Manual allocations | Pending commits, committed work awaiting settlement, cancellation intents, unresolved payment reports, or outstanding issue intents and sync errors on non-voided allocations |
| History | Queued preview or approval. Preserve the original actor, request key and evidence |

5. Reconcile any terminal refusals with the producer and record the disposition in the restricted retirement log. Confirm the latest AIRE workforce snapshot is complete and verified. Historical inspection uses local immutable records. New approvals, holds, financial corrections and worker statement support still need their own authorized workflows. See [continuity](AIRE_CUTOVER_CONTINUITY.md).

## Scheduler and queue inventory

Both production entries in `api/config/recurring.yml` run on the default queue. Keep them enabled for active connections.

| Trigger | Jobs and responsibility |
| --- | --- |
| `dispatch_aire_payroll_calendar_sync`, every minute | `AirePayrollCalendarDispatchJob` reserves due publications and events for `AirePayrollCalendarDeliveryJob` and `AirePayrollEventVerificationJob` |
| `dispatch_aire_payroll_acknowledgements`, every five minutes | `AirePayrollAcknowledgementDispatchJob` retries undelivered outboxes through `AirePayrollStatusSyncJob`, `AirePayrollEntryStatusSyncJob` and `TimeTrackingCorrectionReceiptJob` |
| Calendar publish and inbound finalization | Direct delivery and verification use the same guards. Accepted events also request `AirePayrollCalendarSourceRefreshJob` |
| Payment transitions and historical review | `AireManualAllocationSyncJob` and `AireHistoryOperationJob` are one-shot jobs. Reconcile them explicitly |
| Inbound AIRE endpoints | Events authenticate against the original calendar. Cutoff changes and worker statements already require active credentials. Their separate controls stay in place |

An inactive source stops before the remote call. A late authenticated event receives the existing generic 401 and creates no event or follow-up job. Unknown credentials never create audit entries. Stop retries at the producer and reconcile the refusal with the original event ID.

Look in the company's append-only audit log for `timekeeping_retirement#legacy_job_retired` and `timekeeping_retirement#legacy_inbound_refused`. A job disposition of `pending_work_preserved` **blocks retirement** until the underlying record is resolved. `retired` stops obsolete work. Inbound `refused` records the SHA-256 of the lowercase event UUID. A replay shares its existing disposition. Keep payloads, credentials, employee data and error text out of the log.

## Run the detached rehearsal

Follow [recovery drill isolation](RECOVERY_DRILL.md#4-isolation-and-safety-rules). Use a non-production Rails environment or a production build on a validated `DEPLOYMENT_ENV=rehearsal` deployment. A production build labelled staging or local cannot run this task. Keep outbound networking disabled, copied queues quarantined, and workers and schedulers stopped. Never relabel a live deployment.

Use a detached copy with no active connection for the selected company, an inactive AIRE source with a delivered calendar and usable rehearsal credentials, an employee payroll item, and a nonempty verified archive with a verifying operator. The task never changes the active flag. From `api/`, confirm the target again as above. Enable connected processing only for this command so the job bodies run under the outbound guards.

```bash
env CONNECTED_PAYROLL_MODE=enabled COMPANY_ID="$COMPANY_ID" bin/rails timekeeping_retirement:verify_legacy_connections
```

Save stdout and its `digest_sha256` with the restricted record of the target, release SHA and run time. The digest covers compact JSON with recursively sorted keys, excluding the digest itself. Only exit zero, `passed: true`, `incomplete: false` and all five checks passing are acceptable.

| Check | Evidence required |
| --- | --- |
| `pending_work_and_acknowledgements` | All eight company counts are zero before synthetic work starts |
| `scheduled_jobs_detached_safety` | Both dispatchers and queued AIRE jobs run twice without changing the work. Each record has one disposition. A real open correction receipt is exercised if present and blocks the drain |
| `late_inbound_and_queued_message_disposition` | Two refusals, one audit entry, no new event and no duplicate processing of the queued verification |
| `historical_operations_without_legacy_service` | Read-only verification of stored bytes, manifest, bundle checksum and counts for the latest archive |
| `rollback_isolation` | No persisted row changes and zero HTTP, mail, transport and enqueue attempts, even if a caller rescued an error |

## Rollback and recovery

The rehearsal rolls back its savepoint on success and failure. Sequence gaps can remain. If any check fails or lacks evidence, hold retirement. Keep the copy isolated, retain the sanitized report and rebuild the copy if isolation is uncertain. Never play its queue against a live service.

If a source was disabled prematurely, pause that company's handoff and get the release owner and payroll reviewer to reconcile in-flight IDs against producer receipts. Restore only the authorized original connection under the [ownership procedure](AIRE_CUTOVER_CONTINUITY.md#operator-procedure-period-ownership-fence-1116). Let eligible outboxes redispatch. Explicitly resume approved one-shot work with its original IDs and reconcile refused inbound messages before requesting any replay. Recheck the counts and receipts. A code revert needs no schema rollback. Keep detached workers isolated during a revert because the previous code can try the retired service again. Preserve audit history.
