# C4 · Remittance estimate v1

`GET /api/v1/admin/payroll_liability_center/estimates` returns
`{ remittance_estimates: { schema_version, rows, coverage, uncovered_deductions, pagination } }`.
`schema_version` is `remittance_estimate.v1`. Each row is keyed by
`pay_period_id` and `authority`, with ISO date strings or null, dollar
amounts as JSON numbers, and stable `review_reasons` and `flags` codes.

The estimate applies to positive covered employee withholding.
`withheld_amount` also includes employee tax on tax rows, where the estimate
is null. `remittance` gives the evidence state, the date when dated
allocations first covered the withheld share, and the `settlement_id` from
the completing evidence when it identifies a single settlement on that date.
The ID is null when the evidence is unverified, supplies no ID, or multiple
settlements completed the amount on the same date. Consumers display the
basis and review context with the date. An estimate passing is informational
and leaves the existing Liability Center status intact.

The endpoint includes obligations with a positive unpaid balance or a pay
date at or after the Guam business date six calendar months ago. Request
`?page=1` (the default) and follow `pagination.next_page` until it is null.
Each page selects up to 50 obligations ordered by pay date descending, period
ID descending, then recipient name ascending. Coverage and uncovered
deductions summarize the same six-month window across pages. Coverage counts
reportable committed periods in mutually exclusive buckets. Uncovered
deductions are grouped by label and include a dollar amount and the number
of periods with a nonzero amount for that label. A canceled database read
returns HTTP 503 with code `remittance_estimates_timeout`.

See the [shared fixture](fixtures/remittance_estimate.v1.json) for the shape.

## Tax deposit dates

For an eligible live company with `payroll.remittance_tax_dates` on, a tax
obligation can include `tax_deposit_date` in the estimate panel and the firm
queue. The object includes `draft`, `activation_id` and `status`. Only
`deposit_due` has `due_on` and `rule`. The staff-entered date still comes
from `typed_due_on`. Federal proposals can include `firm_target_on` (prior
IRS business day) and `eftps_cutoff_chst` (the same instant as 8 p.m. Eastern
on the target date, in ISO 8601). That is the firm's advance scheduling
guidance. Guam W-1 / Form 500 proposals always have `draft: true`. A
`needs_lookback_review` proposal includes a plain-language `reason`.

To accept a proposal when the firm date is blank, POST the usual due-date
fields with `tax_date_activation_id` set to the proposal's `activation_id`.
Staff can choose the recomputed statutory date or, when available, the
prior-business-day firm target. The server rechecks the proposal under the
switch and period locks. A closed activation, changed date or conflicting
firm date returns 409. A recomputation timeout returns a retryable 503
before saving. The acceptance appears in the existing due-date audit entry.
Requests that supply only the manual fields keep the existing behavior.

`firm_date_from_draft_drt: true` identifies a saved firm date whose latest
due-date change accepted a draft DRT proposal, including after switch-off.
The firm queue excludes these dates from `confirmed_overdue`. If the queue
runs out of time calculating proposals, it returns its rows without
`tax_deposit_date` and sets `meta.tax_dates_timed_out` to true.

## Review reasons

The projection checks the scope reasons first, in this order. It returns the
first match and appends `recipient_terms_unreviewed` if the row includes a
default child-support or garnishment payee.

| Code | Meaning |
| --- | --- |
| `tax_deposits_out_of_scope` | The row contains tax liabilities. |
| `employer_only` | The row contains employer contributions only and has no positive covered withholding. |
| `no_positive_withholding` | The row has no positive covered withholding and is not employer-only. |

For remaining rows, the projection appends every applicable reason in order.
Any reason suppresses the estimate.

| Code | Meaning |
| --- | --- |
| `non_regular_run` | The run is supplemental, corrective, or has a purpose other than regular payroll. |
| `schedule_unconfirmed` | The period has no confirmed schedule that calculates an automatic payday. |
| `possible_final_wages` | A paid employee may have received final wages, based on termination and reactivation history or an undated legacy separation. |
| `recipient_terms_unreviewed` | Earlier terms have not been reviewed, or the recipient is a generic order payee whose deadline depends on the individual order. |
| `earlier_term_applies` | Staff recorded that an earlier term applies. Emitted in place of `recipient_terms_unreviewed` for eligible reviewed recipients. |

## Flags

Flags are appended in the order below. The wage delivery checks form an
exclusive branch. Payment date and recording flags apply to positive covered
withholding. The final four flags require an estimate, and the two dated
remittance comparisons are mutually exclusive.

| Code | Meaning |
| --- | --- |
| `pay_date_after_scheduled_payday` | The run's pay date follows its scheduled payday. |
| `wage_delivery_after_scheduled_payday` | Dated wage delivery evidence places delivery after the scheduled payday. |
| `wage_delivery_after_wage_due_on` | Dated wage delivery evidence places delivery after the wage-due date and on or before the scheduled payday. |
| `delivery_date_unverified` | Positive covered withholding has no dated wage delivery evidence. |
| `payment_date_unverified` | Dated remittance evidence does not cover the full withheld amount. |
| `no_payment_recorded` | Payroll has no active paid allocations for the withheld amount. |
| `estimate_passed_no_record` | The estimate passed and Payroll lacks a payment record for some or all of the withheld amount. |
| `typed_date_later` | The staff-entered due date follows the estimate. |
| `paid_after_estimate` | Dated wage and remittance evidence are present, and remittance completed after the estimate. |
| `paid_by_estimate` | Dated wage and remittance evidence are present, and remittance completed on or before the estimate. |
