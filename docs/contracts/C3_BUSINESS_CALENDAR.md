# Contract C3: `BusinessCalendar`

- **Version:** 1
- **Owner:** Track T5 (Compliance dates)
- **Consumers:** Track T9 (R4 tax deposit dates) and Track T5 (future I-9 legal-deadline display once counsel confirms the counting rule)
- **Implementation:** `api/app/services/business_calendar.rb` (plain Ruby service; no database table; no ActiveRecord dependency)
- **Contract spec:** `api/spec/contracts/business_calendar_contract_spec.rb`

## Purpose

Provide deterministic, source-cited legal holiday lookups and business-day arithmetic for 2026 and 2027 without silent guessing on unsupported years.

## Jurisdictions

`BusinessCalendar::JURISDICTIONS` is `[:federal, :guam, :irs_deposit]`:

| Jurisdiction | Scope | Primary legal sources |
|---|---|---|
| `:federal` | U.S. federal legal public holidays with weekend observance shifts (Saturday -> preceding Friday; Sunday -> following Monday) | 5 U.S.C. § 6103(a)–(b); OPM / Executive Order 11582 |
| `:guam` | Government of Guam legal holidays with weekend observance following federal practice (Saturday -> preceding Friday; Sunday -> following Monday) | 1 GCA § 1000(a)–(b) (as amended through P.L. 38-030, June 17, 2025; Compiler of Laws edition `01gc010.pdf`, 2026-04-23) |
| `:irs_deposit` | Legal holidays in the District of Columbia for federal employment tax deposit due dates under D.C. Code § 28-2701 (including its own weekend observance rule and D.C. holiday names such as Indigenous Peoples' Day and District of Columbia Emancipation Day; excludes Guam-only holidays) | D.C. Code § 28-2701; IRC § 7503; 26 CFR § 301.7503-1(b); 26 CFR § 31.6302-1(c); IRS Publication 15 (Circular E) |

### Consumer Guidance

| Consumer | Approved jurisdiction | Status / notes |
|---|---|---|
| R4 — Federal IRS deposits (Form 941 / EFTPS) | `:irs_deposit` | Approved. Governed by D.C. Code § 28-2701, IRC § 7503, 26 CFR § 301.7503-1(b), 26 CFR § 31.6302-1(c), and IRS Publication 15. Excludes Guam-only holidays so they never shift EFTPS due dates. |
| R4 — Guam DRT deposits (Form 500 / W-1) | Pending DRT confirmation | Candidate is `:guam`, but do not treat as approved until Guam DRT confirms holiday observance treatment (including Saturday-to-Friday observed shifts). |
| I-9 Section 2 (3-business-day verification) | None approved until counsel confirms | Do not map to `:guam` or `:federal` before counsel confirms employer-working-day rules (including 7-day employers and observed government holidays). |
| Guam 22 GCA § 3217(b) (5-day remittance) | None approved until counsel confirms | Confirm calendar vs. business days and whether Guam holidays extend the deadline. |
| CSED (child support withholding remittance) | None approved until counsel confirms | Confirm governing remittance counting rule before using `BusinessCalendar`. |

- **Forward-counting deadline hazard:** Treating a day as a holiday pushes forward-counted deadlines *later*, which causes a missed deadline if the governing rule treats that day as a normal working day. For example, for a hire on Thursday, July 2, 2026, adding 3 business days produces **Wednesday, July 8, 2026** under `:guam` or `:federal` (because observed Friday, July 3 is skipped), whereas if Friday, July 3 is a normal working day for that employer, the 3rd business day is **Tuesday, July 7, 2026** — one day earlier.
- **Guam observance vs. deadline extension and `observed?`:** 1 GCA § 1000(b) governs Government of Guam holiday observance (shifting Saturday holidays to the preceding Friday and Sunday holidays to the following Monday following federal practice), whereas 1 GCA § 1004 provides the "next business day" extension rule when the last day for performing an act falls on a holiday or weekend. Consumers whose legal rule must exclude observed-only weekdays (such as Saturday-to-Friday shifts) should check `Holiday#observed?` (via `holiday_on(date, jurisdiction:)&.observed?`) instead of treating every observed entry as a non-business day.
- **Ad hoc holidays are excluded (and missing holidays are only safe forward):** Ad hoc holidays cannot be hardcoded in advance — including D.C. presidentially appointed days of public feasting or thanksgiving under D.C. Code § 28-2701 and Guam Governor executive-order one-year holidays under 1 GCA § 1000(c) (for example, Guam Gubernatorial Inauguration Day on Monday, January 4, 2027 is not a statutory 1 GCA § 1000(a) holiday). A missing holiday is conservative/safe when counting **forward** (it yields a deadline on or before the true legal due date), but **not safe when counting backward** (stepping backward across an unrecorded holiday lands later than the true cutoff).
- **Quadrennial Inauguration Day:** Inauguration Day (January 20 every fourth year after 1965 under 5 U.S.C. § 6103(c) and D.C. Code § 28-2701) does not occur in 2026 or 2027; it must be included when 2029 is added.

## Supported Years and Fail-Closed Policy

- `BusinessCalendar::SUPPORTED_YEARS` is `[2026, 2027]`.
- Any call that inspects a year outside `SUPPORTED_YEARS` raises `BusinessCalendar::UnsupportedYearError`, including weekends, `n == 0` in `add_business_days`, and `add_business_days` stepping across a year boundary into an unsupported year.
- **Annual maintenance requirement:** 2028 holiday tables must be added during 2027 (well before December). Forward arithmetic near the end of 2027 — such as `add_business_days(Date.new(2027, 12, 30), 1, ...)` or multi-day offsets starting earlier in late December 2027 — crosses into 2028 and raises `UnsupportedYearError`.

## Value Object

`BusinessCalendar::Holiday = Data.define(:key, :name, :date, :actual_date, :observed, :source)`

- `key` (`Symbol`): stable snake_case identifier (for example `:independence_day`, `:liberation_day`, `:dc_emancipation_day`, `:indigenous_peoples_day`). Note: `key` alone is **not** unique within a single year's `holidays_for` list because a Saturday January 1 of `year + 1` is observed on December 31 of `year` (for example, 2027 contains `:new_years_day` twice: `date: 2027-01-01, actual_date: 2027-01-01` and `date: 2027-12-31, actual_date: 2028-01-01`). The unique pair within a year and jurisdiction is `[key, actual_date.year]` (and `date` is unique within a year and jurisdiction).
- `name` (`String`): official holiday name for the queried jurisdiction.
- `date` (`Date`): observed legal holiday date (falls in the queried `year`).
- `actual_date` (`Date`): statutory calendar date (may fall in `year + 1` when January 1 of the next year is a Saturday observed on December 31, such as `date: 2027-12-31`, `actual_date: 2028-01-01`).
- `observed` (`Boolean`, coerced to `true`/`false`, helper `#observed?`): `true` when `date != actual_date`, `false` otherwise.
- `source` (`String`): non-empty statutory/agency citation note.

## Public API

```ruby
BusinessCalendar.jurisdictions
# => [:federal, :guam, :irs_deposit]

BusinessCalendar.supported_years
# => [2026, 2027]

BusinessCalendar.holidays_for(year, jurisdiction:)
# => Array<BusinessCalendar::Holiday> sorted ascending by #date

BusinessCalendar.holiday_on(date, jurisdiction:)
# => BusinessCalendar::Holiday or nil

BusinessCalendar.holiday?(date, jurisdiction:)
# => Boolean

BusinessCalendar.business_day?(date, jurisdiction:)
# => Boolean

BusinessCalendar.add_business_days(date, n, jurisdiction:)
# => Date
```

### Semantics

- **Observed-date rule for `holiday?`:** `holiday?(date, jurisdiction:)` returns `true` if and only if `date` matches an observed holiday `entry.date` in `holidays_for(date.year, jurisdiction:)`. When a statutory holiday falls on Saturday or Sunday, `holiday?` is `true` on the observed weekday (preceding Friday or following Monday) and `false` on the unshifted weekend day (which is already non-business because `business_day?` returns `false` on Saturday and Sunday).
- **`business_day?`:** returns `true` when `date` is Monday–Friday and `!holiday?(date, jurisdiction:)`.
- **`add_business_days(date, n, jurisdiction:)`:**
  - `n == 0`: validates `date` and `jurisdiction` and returns `date`.
  - `n > 0`: steps forward one calendar day at a time, counting days where `business_day?` is `true`, until `n` business days are counted.
  - `n < 0`: steps backward one calendar day at a time, counting days where `business_day?` is `true`, until `n.abs` business days are counted.
  - Roll-forward pattern for a non-business due date (for example IRC § 7503): `BusinessCalendar.business_day?(due_on, jurisdiction: :irs_deposit) ? due_on : BusinessCalendar.add_business_days(due_on, 1, jurisdiction: :irs_deposit)`.

## Error Hierarchy and Input Validation

- `BusinessCalendar::Error < StandardError`
- `BusinessCalendar::UnsupportedYearError < BusinessCalendar::Error` — unknown year (including stepping into an unsupported year).
- `BusinessCalendar::UnknownJurisdictionError < BusinessCalendar::Error` — jurisdiction not in `JURISDICTIONS`.
- `ArgumentError` — `date` is not a plain `Date` (rejects `DateTime`, `Time`, `String`, `nil`; convert timestamps with `PayrollBusinessClock.date_for(time)` first), `year` is not an `Integer`, or `n` is not an `Integer`.
- **Consistent validation order across all methods:** input types (`ArgumentError`) are checked first, then `jurisdiction:` (`UnknownJurisdictionError`), then supported year (`UnsupportedYearError`). For example, passing both an unknown jurisdiction and an unsupported year raises `UnknownJurisdictionError` consistently across `holidays_for`, `holiday_on`, `holiday?`, `business_day?`, and `add_business_days`.

## Paydays: `BankingCalendar` and `PaydayRule` (not a C3 jurisdiction)

Paydays use bank closures, not the government calendars above, so they live in their own service and leave C3's jurisdictions and fail-closed years unchanged.

- **Implementation:** `api/app/services/banking_calendar.rb` (bank closure days) and `api/app/services/payday_rule.rb` (what happens to a payday on a closed day). Specs: `api/spec/services/banking_calendar_spec.rb`, `api/spec/services/payday_rule_spec.rb`.
- **Federal Reserve weekend rule:** a Saturday holiday leaves the Friday before **open**; a Sunday holiday closes the Monday after (frbservices.org holiday schedules). `:federal` (OPM) closes that Friday, so it is never used for paydays. Examples open for the Federal Reserve: Fri Jul 3, 2026; Fri Jun 18, 2027; Fri Dec 24, 2027; Fri Dec 31, 2027.
- **Calendars (company setting `payday.calendar`):** `fed_and_guam` (default) adds Guam legal holidays under 1 GCA § 1000(a)–(b), including Guam's observed Friday for a Saturday holiday and Good Friday (computed from Easter); `fed_only` uses Federal Reserve holidays alone. The `:guam` C3 table above does not list Good Friday; that table is unchanged here.
- **Years:** computed by rule for `BankingCalendar::SUPPORTED_YEARS` (2025–2045). Outside them, lookups raise `BusinessCalendar::UnsupportedYearError`, and `PaydayRule` reports `calendar_unavailable` instead of reading the day as open. The rule-based Guam list matches the hand-checked `:guam` tables for 2026–2027 (spec).
- **Not included:** ad hoc holidays (a Governor's proclamation under 1 GCA § 1000(c), such as Inauguration Day on Mon Jan 4, 2027). Staff check those by hand.
- **Rule (company setting `payday.non_business_day_rule`, firm-defaultable):** `keep_in_calendar_year` (platform default), `previous_business_day`, `next_business_day`, `no_shift`. Every company that existed when the rule shipped has `companies.payday_rule_baseline = 'no_shift'` and keeps scheduled dates, even on firm defaults, until staff choose a rule for it. Companies added later follow the firm default, else `keep_in_calendar_year`. Forward shifts stay within 7 days of the period end (22 GCA § 3201) or an approved payday exception; backward shifts stay after the period end, two days for AIRE and after a before-payday time lock. Anything else, and any change of calendar year, needs staff confirmation, which is audited (`pay_date_confirmed`).
