# frozen_string_literal: true

require "bigdecimal"

# Catches a slip of the finger, like 80 typed as 9080: more hours than one
# paycheck could hold. The same rule as tooManyHoursMessage in
# web/src/lib/periodHours.ts; both run docs/contracts/fixtures/period_hours_limit.v1.json.
#
# Worked hours (regular, overtime and holiday) may not pass 24 hours for every
# day of the pay period, and never less than two weeks of them; PTO may not
# pass a year of full-time work. Hours no higher than the paycheck already has
# are never refused, so its other amounts can still be corrected.
module PayrollHoursLimit
  # Two weeks around the clock. A short final or correction payroll can still pay an earlier period's hours.
  LEAST_LIMIT = 14 * 24
  # A year of full-time work: unused PTO can be paid out in one check.
  PTO_LIMIT = 2080
  WORKED_FIELDS = %w[hours_worked overtime_hours holiday_hours].freeze
  FIELDS = (WORKED_FIELDS + %w[pto_hours]).freeze
  ENTRY_FIELDS = { "hours_worked" => "regular_hours", "overtime_hours" => "overtime_hours",
                   "holiday_hours" => "holiday_hours", "pto_hours" => "pto_hours" }.freeze
  NUMBER = /\A[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?\z/

  module_function

  # The message to show, or nil. hours and already are hashes of FIELDS (string
  # or symbol keys); already may be nil for a new paycheck.
  def message(hours, already, start_date, end_date)
    worked = total(hours, WORKED_FIELDS)
    if worked > period_limit(start_date, end_date) && worked > total(already, WORKED_FIELDS)
      return "#{shown(worked)} hours is too many for one paycheck. Check the regular, overtime and holiday hours."
    end

    pto = total(hours, %w[pto_hours])
    return "#{shown(pto)} PTO hours is too many for one paycheck. Check the PTO hours." if pto > PTO_LIMIT && pto > total(already, %w[pto_hours])

    nil
  end

  # A paycheck's hours added up across its rate entries.
  def across_entries(entries)
    rows = Array(entries).map { |entry| plain(entry) }
    ENTRY_FIELDS.to_h { |field, key| [ field, rows.sum(BigDecimal("0")) { |row| number(row[key]) } ] }
  end

  # The hours a paycheck has saved, from its record or a hash.
  def hours_of(record)
    source = record.respond_to?(:attributes) ? record.attributes : plain(record)
    FIELDS.index_with { |field| source[field] }
  end

  def period_limit(start_date, end_date)
    from = day(start_date)
    to = day(end_date)
    return LEAST_LIMIT unless from && to

    [ LEAST_LIMIT, ((to - from).to_i + 1) * 24 ].max
  end

  # Rounded, so 335.8 + 0.1 + 0.1 is 336, not a hair more.
  def total(hours, fields)
    source = plain(hours)
    fields.sum(BigDecimal("0")) { |field| number(source[field]) }.round(4)
  end

  # 9080 reads "9,080", 9080.5 reads "9,080.5": as the page's toLocaleString, at most two decimals.
  def shown(value)
    whole, fraction = value.round(2).abs.to_s("F").split(".")
    fraction = fraction.to_s.sub(/0+\z/, "")
    text = whole.reverse.scan(/\d{1,3}/).join(",").reverse
    text = "#{text}.#{fraction}" unless fraction.empty?
    value.negative? ? "-#{text}" : text
  end

  # Number(value) || 0, as the page reads a box: blank, missing or not a number is 0.
  def number(value)
    case value
    when nil then BigDecimal("0")
    when BigDecimal then value
    when Integer then BigDecimal(value)
    when Numeric then value.finite? ? BigDecimal(value.to_s) : BigDecimal("0")
    else
      text = value.to_s.strip
      text.match?(NUMBER) ? BigDecimal(text) : BigDecimal("0")
    end
  end

  def day(value)
    return value.to_date if value.respond_to?(:to_date) && !value.is_a?(String)

    Date.iso8601(value.to_s[0, 10])
  rescue ArgumentError, Date::Error
    nil
  end

  def plain(value)
    return {} if value.nil?

    hash = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value.to_h
    hash.stringify_keys
  end
end
