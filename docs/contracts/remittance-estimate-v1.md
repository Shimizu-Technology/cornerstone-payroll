# C4 · Remittance estimate v1

`GET /api/v1/admin/payroll_liability_center/estimates` returns
`{ remittance_estimates: { schema_version, rows, coverage, uncovered_deductions } }`.
`schema_version` is `remittance_estimate.v1`. Each row is keyed by
`pay_period_id` and `authority`, with ISO date strings or null, dollar amounts
as JSON numbers, and stable `review_reasons` and `flags` codes. The estimate
applies to the positive employee-withheld amount only. `remittance` describes
the evidence for allocations that cover that share, with the date the full
share was first covered. Consumers display the basis and review context along
with the date. An estimate passing is informational and does not change the
existing Liability Center status.

See the [shared fixture](fixtures/remittance_estimate.v1.json) for the shape.
Coverage counts use reportable committed periods and mutually exclusive
buckets. The uncovered deduction list aggregates by label.
