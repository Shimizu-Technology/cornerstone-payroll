# C2 · Remittance evidence reader v1

A reader is initialized with `company:` and implements two batched, read-only
methods. Both return hashes keyed by integer IDs. Missing entries mean unverified.

- `wage_delivery(pay_period_ids)` returns `{ state:, date:, basis: }` per period.
  The date is the date all wages for that run were available.
- `remittance_dates(allocation_ids)` returns `{ state:, date:, settlement_id: }`
  per allocation. The date must be supported by an active application and
  current, dated settlement evidence.

Result keys are symbols, dates are Ruby Dates, and states are strings
`verified`, `attested` or `unverified`. Unverified results have a nil date
even when the ledger has a payment date or a reference. Authorize neither
writes nor timing flags from a reference-only settlement or a paper-check event.
Scope every query to the reader's company.

R1 defaults to `RemittanceEvidenceReader`. R2 can set
`Rails.configuration.x.remittance_evidence_reader = "YourReaderClassName"`
in its initializer. Store the fully qualified class name as a string. The
projection resolves it with `constantize` for each new projection so Rails
can reload the reader in development. Readers may reuse the direct-deposit
implementation for periods without wage attestations.
