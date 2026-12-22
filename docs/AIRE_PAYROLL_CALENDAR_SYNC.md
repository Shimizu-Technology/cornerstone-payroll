# Cornerstone–AIRE payroll calendar sync

**Contract versions:** `1.0` for the preserved pay-date-relative policy; `2.0` for an explicit cutoff rule and prior regular payday

**Business timezone:** `Pacific/Guam`

**Calendar owner:** Cornerstone Payroll
**Time-at-cutoff owner:** AIRE Services

## Implementation authority

- **Status:** Merged to `main`; production deployment and operator verification remain release gates.
- **Pull request:** [#190](https://github.com/Shimizu-Technology/cornerstone-payroll/pull/190)
- **Final merge commit:** `3ffb8f7475f0e34f73ed31980ed2007f33c20c33`
- **Code-complete scope:** Effective-dated cutoff settings, versioned calendar publication and retry, authenticated and idempotent finalization-event receipt, authoritative Batch v2 verification, durable evidence, role-aware UI state, and automated dispatchers.
- **Evidence still required:** Deployment migration evidence and a dated production operator test with Cornerstone and AIRE.
- **Changed risks:** The two applications now share versioned period identity, cutoff, and batch evidence. Clock skew, stale publications, tenant mismatch, payload drift, or an unavailable peer must fail visibly without changing payroll.
- **Next release gate:** Deploy both compatible sides, verify one synthetic future period end to end, then promote the Cornerstone AIRE payroll cockpit described in `AIRE_PAYROLL_COCKPIT.md`.

This contract lets Chels schedule AIRE payroll from Cornerstone without making either system depend on the other at the cutoff instant. Cornerstone publishes the approved pay-period dates. AIRE locks the eligible time autonomously, retains everything that was held, and sends Cornerstone an immutable finalization event.

## Policy enforced by the contract

- AIRE regular payroll is semimonthly: the 1st–15th and the 16th–last day of the month.
- AIRE's cutoff is seven calendar days after the adjacent previous regular scheduled payday in Guam. Adjustment runs and individual check-delivery dates do not reset it.
- The rule, day count, and local cutoff time are explicit effective-dated company settings. Other businesses may use the simple pay-date-relative rule without requiring an open-ended rules engine.
- A target run using the prior-payday rule must have exactly one adjacent previous regular run. Missing or ambiguous history blocks publication instead of guessing.
- Normal clock and kiosk entries are eligible without another approval. Manual or manually corrected time must be approved in AIRE before cutoff.
- Late, open, unapproved, denied, and otherwise ineligible time remains visible with its reason. It is not silently deleted or added to the locked batch.
- Publishing a calendar does not import time, calculate payroll, issue a check, or mark wages paid.
- Finalizing an AIRE batch does not mean Cornerstone processed or paid it. Cornerstone remains authoritative for payment status and sends processing events that AIRE retains as an acknowledgement mirror for entry-level visibility.
- Direct deposit is outside this implementation.

## State flow

1. A manager or admin confirms Cornerstone's effective-dated pay schedule, legal workweek, and cutoff time.
2. Cornerstone creates a versioned publication and sends it to AIRE with a stable external period ID and idempotency key.
3. AIRE validates the semimonthly dates and the published cutoff rule, prior regular payday, and resulting Guam timestamp; it retains the revision and owns autonomous finalization from that point forward.
4. At cutoff, AIRE creates one immutable Batch v2 and one durable `payroll_batch.finalized` outbox event in the same transaction.
5. Cornerstone receives the event idempotently, checks that it belongs to the latest delivered calendar revision, and fetches the authoritative Batch v2 from AIRE.
6. Cornerstone validates the full batch, checksum, totals, issues, period dates, and source identity before showing **Batch verified**.
7. Cornerstone's AIRE payroll cockpit shows the verified batch and payment history. Verification alone never changes payroll.

## Cornerstone endpoints

The pay-run UI uses these authenticated staff endpoints:

- `GET /api/v1/admin/pay_periods/:pay_period_id/aire_payroll_calendar`
- `GET /api/v1/admin/pay_periods/:pay_period_id/aire_payroll_cockpit/manual_review`
- `POST /api/v1/admin/pay_periods/:pay_period_id/aire_payroll_calendar/publish`
- `POST /api/v1/admin/pay_periods/:pay_period_id/aire_payroll_calendar/retry_delivery`

Accountants may read the state. Publishing, revising, and manually retrying delivery require the existing client-configuration permission.

The manual-review endpoint supplies the **Live AIRE readiness** view before cutoff. It reads AIRE's current payable regular, overtime, and carryover hours for the exact local period dates, decorates employees with their Cornerstone mappings, and never changes either system. The page labels it as a live, non-mutating preview that may reflect later AIRE activity. Once the immutable batch is verified, it is replaced by the locked batch action so current AIRE state cannot be mistaken for the payroll input.

The operator selects **Review and add AIRE hours**, reviews employee and earning mappings, and adds the verified batch before calculating payroll. Cornerstone then retains the exact AIRE entry links through calculation and commitment. Check preparation and delivery or settlement are reported to AIRE automatically as separate states; only delivery or settlement establishes paid status. There is no separate manual “mark paid” action in AIRE for a regular linked batch.

AIRE sends finalization events to this service endpoint:

- `POST /api/v1/integrations/aire/events`

The request must include the source's shared secret and an `Idempotency-Key` equal to the event UUID. The receiver accepts only contract version `1.0`, source `aire_services`, event type `payroll_batch.finalized`, the latest delivered publication, and Batch v2 metadata. Repeating the same event and contents is safe. Reusing an event ID for different contents, or sending a second event ID for the same batch, returns `409 Conflict`.

## Admin lock times

Each AIRE pay period locks at the policy cutoff unless an admin changes it. `aire_payroll_cutoff_overrides` is an append-only history on the pay period: effective `cutoff_at`, `reason`, who set it (`set_by` for Cornerstone users, `source_actor` for AIRE admins), when, the previous value, and the policy cutoff. The newest row is current; a `reset` row returns to the policy cutoff. Every change writes `aire_payroll_calendar#cutoff_changed` to the audit log and republishes the period to AIRE in the same transaction, as the next schedule version with `cutoff_source`, `policy_cutoff_at`, and `cutoff_override`. Policy publications carry `cutoff_source: "policy"`; earlier publications without it compare as policy, so they are not flagged for revision. `spec/fixtures/files/aire_cutoff_override_publication.json` pins the payload in both repositories.

Who can change it:

- In Cornerstone, `super_admin` and `org_admin` users with access to the company (`manage_time_tracking_lock`). Legacy `admin`, managers, accountants and other roles can see the lock time but cannot change it.
- In AIRE, owners and admins. AIRE calls `POST /api/v1/integrations/time_payroll/calendar_periods/:external_pay_period_id/cutoff_change`, authenticated with that period's source secret and an `Idempotency-Key`. The body names the AIRE actor; only `owner` and `admin` roles are accepted.

Actions and bounds (Pacific/Guam):

- **Lock now** sets the cutoff to the current second. It is available only after the period's last day. AIRE accepts it up to 30 minutes late and finalizes at once, unless a manual paycheck, late-hours payment or settlement change for the period's hours was recorded after that second; then AIRE refuses it and Lock now can be pressed again.
- **Change lock time** takes a time at least 15 minutes ahead, from 00:00 on the day after the period ends through 23:59 two days before payday. Seconds are dropped.
- **Reset to default** returns to the policy cutoff while that time is at least 15 minutes ahead.
- All three need a reason (500 characters at most) and apply only to scheduled locks that time tracking has not locked: no finalization event and no imported regular batch for the period and source. Hours clocked or approved after the lock go to the next period as late hours.

Delivery and recovery:

- The lock in effect is the latest publication AIRE confirmed (`applied_cutoff_at`). No change is taken once that lock is under 15 minutes away, so delivery has time to land before either time passes. "Already passed" is judged by that publication too.
- While a newer publication is still on its way, further changes get 409 "still being delivered". The pay-run strip shows "Waiting for AIRE to confirm …" under the lock in effect (`cutoff_delivery.state: "pending"`).
- If AIRE answers 409 or 422, the publication is refused (`cutoff_delivery.state: "rejected"`, with AIRE's message). A new change, Lock now or reset then supersedes it as the next schedule version. AIRE accepts any version above its current one, so a skipped version doesn't block later ones.
- A publication sent while AIRE could accept it keeps retrying after its cutoff, because AIRE may have applied it and lost the response; AIRE replays a known `publication_id` before any time check. Retrying stops once AIRE refuses it after the cutoff or confirms a newer version.
- If a publication's only attempt ran after its cutoff and the response was lost, AIRE could not have applied it and it is not retried (`cutoff_delivery.state: "expired"`). Like a refusal, a new change supersedes it.
- A superseding change stops delivery of every older undelivered version, and a refused version also stops once any newer version exists. A stale version can't reach AIRE while the newer one is delayed.
- AIRE answers 503 when a late Lock now meets a busy finalization lock. That isn't a refusal, so delivery retries.
- Lock order: pay period, then time tracking source, then publications. A change takes the source lock before reading what AIRE applied, and delivery holds it while it talks to AIRE.
- The pay-run note about an undelivered change disappears once time tracking locks the period or the lock in effect passes.
- The old cockpit "Lock time tracking cutoff" command stays for manual-lock periods. For scheduled periods it appears only when the lock is due or needs attention, as "Finish locking hours".

The pay-run page shows the lock time under the source checkpoint, with who changed it and why. The receiver and verifier compare against the published cutoff, so batches from an overridden lock verify normally.

Deploy AIRE first (it accepts old and new publications), then Cornerstone Payroll.

### Reopen lock

After time tracking locks a scheduled period, the same admins (`manage_time_tracking_lock`) can reopen it once managers need more time, with a reason (500 characters at most) and a new lock time. `POST /api/v1/admin/pay_periods/:pay_period_id/aire_payroll_calendar/reopen_lock` takes `cutoff_at`, `reason`, `request_id` and `expected_payroll_batch_id` (the locked batch the admin was shown); a repeated `request_id` replays the first answer. If the live batch is no longer the expected one (another admin's reopen replaced it), it answers 409 "This lock changed since you opened it" and nothing is reopened.

- It is allowed only while the pay run is still editable, the locked batch hasn't been added to a pay run, no accounting correction was recorded for it, no late-hours payment from the period is under way, Payroll has finished verifying the lock, and a new lock still fits: at least 15 minutes ahead, later than the lock in effect, and no later than 23:59 two days before payday. AIRE also refuses it if a manual paycheck, late-hours payment or settlement change was recorded after the lock.
- A period can be reopened at most 2 times. After that, use Pay late hours.
- The reopen is an `aire_payroll_cutoff_overrides` row with action `reopen`, the superseded event and batch id, the new cutoff and who set it. It writes `aire_payroll_calendar#lock_reopened` to the audit log and republishes the period in the same transaction, with `cutoff_override.supersedes_payroll_batch_id`.
- From that moment the old batch is treated as replaced: it can't be imported, corrected or reconciled, previews already made of it get a `batch_superseded` warning, and a newly received event for it is refused. Replays of the original event id stay idempotent. If AIRE refuses the reopen, the old batch stands again and is not retried.
- Payroll counts a reopen as refused only when AIRE refused it, or when it was never sent and its time passed. If it was sent and the answer was lost, it stays pending and keeps retrying until AIRE confirms or refuses it, and the old batch stays blocked meanwhile. A reopen is never sent again once AIRE refused it, or once the old batch was added to a pay run or its late hours are being paid; Retry answers 409 with the reason.
- A reopen that was sent and can never be sent again reads as `blocked` at once, even with a retry still scheduled: Retry sync isn't offered, a Retry request clears the schedule and answers 409, and delivery re-checks under the pay period and source locks right before the send. The old batch stays held until Cornerstone reconciles the period with AIRE.
- The pay run can't be committed while a reopen is pending or blocked (the commit answers 422 with the reason). It can once AIRE confirmed the reopen, or refused it.
- Each refused reopen in the history carries its own `refused_message`.
- `change_cutoff` accepts only `lock_now`, `change` and `reset`; a reopen goes through `reopen_lock`.
- At the new lock AIRE sends a new batch with a new id, which is received and verified normally.
- The pay-run card shows "Reopened by <name> on <date>: <reason>" and "New lock <time>", or why reopening isn't available.

AIRE must be deployed first. An older AIRE refuses the reopen, so the old batch stands.

## Durable evidence and retries

Calendar publications and inbound events are append-only. Source payloads, checksums, identities, and version links cannot be edited after creation. A delivered publication and a verified event are final.

Both directions retain failures and retry with bounded backoff. A recurring dispatcher reserves due rows before queueing them, releases the reservation if queue submission fails, and prevents concurrent dispatcher sweeps from enqueueing the same row twice. Operator-visible state distinguishes:

- not published;
- publishing or delivery failed;
- scheduled or cutoff due;
- batch verification in progress or retrying;
- permanent contract mismatch requiring review; and
- verified immutable batch.

Calendar delivery retries stop automatically at cutoff so a disconnected integration cannot create a late lock. The failed publication remains visible, and a manager can deliberately retry it after confirming AIRE's state. Verification transport failures continue retrying indefinitely at a capped six-hour delay because verification is read-only and critical evidence must self-heal after an extended AIRE outage. A deterministic contract mismatch is rejected immediately instead of retried.

A rejected batch is a terminal integrity result, not a transient retry state. It means AIRE's authoritative Batch v2 no longer matches the immutable event or published calendar. Cornerstone must not override that evidence or accept rewritten contents under the same batch identity. An operator should deactivate a compromised connection if appropriate, retain both systems' audit records, and create a correction or supplemental period with a new calendar publication and new AIRE batch identity. The pay-run card keeps the rejection and its bounded error visible until that recovery is completed.

Error text returned to the browser is bounded and never stores or displays an AIRE response body. A production source must use the existing secure destination policy; localhost is permitted only in local development and test.

## Change and correction rules

Before cutoff, a date change creates the next schedule revision. Repeating unchanged contents reuses the same publication. At or after cutoff, Cornerstone blocks changes to the published start date, end date, or pay date. Operators must use a correction or supplemental run so the original time and payroll evidence remains explainable.

Cornerstone also refuses to create a first publication after its cutoff. This avoids recording a local publication that AIRE must reject as undeliverable.

## Operational checks

Before deploying this phase:

- run the migration up, down, and up again on a disposable database;
- load `schema.rb` into an empty database and verify the calendar tables, unique batch index, cutoff defaults, and pre-existing employee-document append-only trigger;
- run the complete Rails and frontend suites, static analysis, dependency audits, and production builds;
- run both applications locally with the same synthetic shared secret;
- publish a future period from the Cornerstone pay-run page in Chrome;
- verify AIRE retained the exact revision;
- advance the synthetic workflow through AIRE finalization and event delivery; and
- verify Cornerstone shows the authoritative batch as verified without claiming it was imported, processed, or paid.

The AIRE-side authority is `docs/PAYROLL_CALENDAR_CONTRACT.md` in the `aire-services-Guam` repository. The immutable hours payload remains governed by [AIRE finalized payroll batch import](AIRE_FINALIZED_BATCH_IMPORT.md).
