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
| `:irs_deposit` | Legal holidays in the District of Columbia for federal employment tax deposit due dates (`:federal` plus District of Columbia Emancipation Day; excludes Guam-only holidays) | IRC § 7503; 26 CFR § 301.7503-1(b); IRS Publication 15 (Circular E); 5 U.S.C. § 6103; D.C. Code § 28-2701 |

### Guidance for R4 (Tax Deposit Dates)

- Use `jurisdiction: :irs_deposit` for federal Form 941 / EFTPS deposit deadlines. Guam-only holidays are excluded so they never move EFTPS dates, while District of Columbia Emancipation Day (April 16) is included per IRS Publication 15 and IRC § 7503.
- Use `jurisdiction: :guam` for Guam DRT / Form 500 deposit deadlines once DRT's holiday treatment is confirmed.
- Inauguration Day (January 20 every fourth year after 1965 under 5 U.S.C. § 6103(c) and D.C. Code § 28-2701) does not occur in 2026 or 2027; it must be included when 2029 is added.
- Governor executive-order ad hoc one-year Guam holidays under 1 GCA § 1000(c) are not hardcoded in advance.

## Supported Years and Fail-Closed Policy

- `BusinessCalendar::SUPPORTED_YEARS` is `[2026, 2027]`.
- Any call that inspects a year outside `SUPPORTED_YEARS` raises `BusinessCalendar::UnsupportedYearError`, including weekends, `n == 0` in `add_business_days`, and `add_business_days` stepping across a year boundary into an unsupported year.

## Value Object

`BusinessCalendar::Holiday = Data.define(:key, :name, :date, :actual_date, :observed, :source)`

- `key` (`Symbol`): stable snake_case identifier (for example `:independence_day`, `:liberation_day`, `:dc_emancipation_day`).
- `name` (`String`): official holiday name.
- `date` (`Date`): observed legal holiday date (falls in the queried `year`).
- `actual_date` (`Date`): statutory calendar date (may fall in `year + 1` when January 1 of the next year is a Saturday observed on December 31, such as `date: 2027-12-31`, `actual_date: 2028-01-01`).
- `observed` (`Boolean`, helper `#observed?`): `true` when `date != actual_date`, `false` otherwise.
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
