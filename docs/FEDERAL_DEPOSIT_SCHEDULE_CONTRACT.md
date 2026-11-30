# C6 · Federal deposit schedule determination

The quarterly filing packet uses one `federal_deposit_schedule_determinations`
row per `company_id` and `tax_year`, with a unique index on that pair. The
table follows the company RLS policy. Use
`FederalDepositScheduleDetermination.for_company_year(company:, year:)` inside
the caller's authorized company context. A missing row returns `nil`.

| Column | Meaning |
| --- | --- |
| `company_id`, `tax_year` | Company and effective calendar year |
| `basis` | `filed_941`, `form_944`, or `new_employer` |
| `lookback_quarters` | JSON object keyed by `YYYY_qN`. Each entry has decimal-string `line12` and a `source` reference to filed evidence or documented pre-employer zero |
| `form_944_line9`, `basis_source`, `employer_started_on` | Optional decimal Form 944 amount for the second preceding calendar year, source reference for the selected special basis, and documented start/acquisition date for the new-employer basis |
| `schedule` | Calculated annual lookback schedule, `monthly` or `semiweekly`. Null with incomplete evidence |
| `next_day_trigger_on`, `next_day_trigger_source` | Optional earliest verified next-day trigger in this year and evidence reference |
| `prior_year_trigger_on`, `prior_year_no_trigger`, `prior_year_trigger_source` | A sourced earliest trigger date in the preceding year or an explicit sourced attestation of no next-day obligation |
| `prior_quarter_overrides` | JSON object keyed by the filed quarter `YYYY_qN`, with decimal-string `line12` and `source`. Includes preceding-year Q4 when needed |
| `reviewed_by_id`, `reviewed_at` | Reviewer and timestamp for the saved evidence as a unit, including each lookback entry and prior-quarter override |
| `last_edited_by_id`, `lock_version` | Editor of the current evidence and revision used to prevent stale confirmation |
| `confirmation_history` | Append-only snapshots of the evidence and reviewer at confirmation |
| `created_at`, `updated_at` | Rails timestamps |

Staff save evidence for a manager or admin who did not last edit it to confirm.
Confirmation requires complete lookback and prior-year trigger evidence. A
missing or unconfirmed determination leaves line 16 blank unless a single
payday independently hits $100,000. A retained federal filing event includes
the confirmation basis and quarter preparation reviewed for submission.
`schedule` is the lookback result. To determine the effective schedule for a
date, also account for next-day triggers in the current and preceding years.
Quarterly packet output provides `deposit_schedule.line16_box` (1, 2 or 3,
or null when the evidence cannot support a selection). Schedule B belongs to
box 3 only.

For 2026, the standard lookback is July 2024 through June 2025. For 2027 it
is July 2025 through June 2026.

Record the final line 12 on the quarter's federal task when it differs from
the calculation. Q4 also requires the signed worksheet reference, line 13
deposits, and confirmation that the applicable liabilities reconcile to
line 12. If the signed worksheet supports a manual Schedule B reconciliation,
retain the tied daily schedule with it.
