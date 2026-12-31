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
  # Twelve hours on every day of the period is far past full time (84 a week),
  # but people do work it. More than that asks for a confirmation, never refuses.
  HIGH_HOURS_PER_DAY = 12
  # The hours a worksheet row sends, and each job's, in the order a
  # confirmation names them.
  TYPED_FIELDS = %w[regular overtime holiday pto].freeze
  JOB_FIELDS = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze
  CONFIRMED_FIELDS = %w[regular overtime holiday].freeze
  CONFIRMED_JOB_FIELDS = %w[regular_hours overtime_hours holiday_hours].freeze

  class ConfirmationRequired < StandardError
    attr_reader :question

    def initialize(employee, message, hours)
      @question = { employee_id: employee.id, name: employee.full_name, message: message, hours: hours }
      super("#{employee.full_name}: #{message} Reload this page, then check the hours. Nothing was saved.")
    end
  end

  module_function

  # Single-paycheck writes use the same confirmation shape as Recalculate.
  # also: another reason to ask, that these hours are paid beside the client's
  # paid time off, shown with the first and confirmed with that time off.
  def require_confirmation!(hours, already, period:, employee:, confirmation:, wage_rates: nil, also: nil)
    prompt = [ question(hours, already, period.start_date, period.end_date), also ].compact.join(" ").presence
    return unless prompt

    paid = { regular: number(hours["hours_worked"]).to_s("F"), overtime: number(hours["overtime_hours"]).to_s("F"),
             holiday: number(hours["holiday_hours"]).to_s("F") }
    if wage_rates.present?
      paid[:wage_rates] = wage_rates.map do |entry|
        row = plain(entry)
        row.slice("employee_wage_rate_id", "label").merge(
          CONFIRMED_JOB_FIELDS.index_with { |field| number(row[field]).to_s("F") }
        )
      end
    end
    time_off = number(hours["pto_hours"]) if also
    return if confirmed?(confirmation, paid, time_off: time_off)

    paid[:time_off] = time_off.to_s("F") if time_off
    raise ConfirmationRequired.new(employee, prompt, paid)
  end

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

  # High but possible hours the person must confirm, or nil: more than 24
  # hours for each day of the period (only the 336-hour floor lets them
  # through, for missed hours from before), or more than 12 a day. Hours no
  # higher than the paycheck already has never ask again, and hours too many
  # to pay get the refusal from message instead. The same rule as
  # highHoursMessage in web/src/lib/periodHours.ts.
  def question(hours, already, start_date, end_date)
    days = period_days(start_date, end_date)
    return nil if days.nil? || message(hours, already, start_date, end_date)

    worked = total(hours, WORKED_FIELDS)
    return nil if worked <= total(already, WORKED_FIELDS)

    if worked > days * 24
      "#{shown(worked)} hours is more than the #{shown(BigDecimal(days * 24))} hours in #{days_words(days)}. " \
        "Only continue if this pays missed hours from before."
    elsif worked > days * HIGH_HOURS_PER_DAY
      "#{shown(worked)} hours in #{days == 1 ? "one day" : "#{days} days"} is more than #{HIGH_HOURS_PER_DAY} hours a day."
    end
  end

  # Typed hours that aren't a number ("400 hours"), which the limit would read
  # as 0 and the calculator as 400. hours_data is a worksheet row (regular,
  # overtime, holiday, pto and wage_rates); blank boxes are 0, as before.
  def not_a_number_message(hours_data)
    data = plain(hours_data)
    values = TYPED_FIELDS.map { |field| data[field] } +
      Array(data["wage_rates"]).flat_map { |entry| plain(entry).values_at(*JOB_FIELDS) }
    index = values.index { |value| !number?(value) }
    index && text_message(values[index])
  end

  def unlabeled_rate_hours?(entries)
    Array(entries).any? do |entry|
      row = plain(entry)
      row["label"].blank? && JOB_FIELDS.any? { |field| number(row[field]).nonzero? }
    end
  end

  def text_message(value)
    "\u201C#{value.to_s.strip.truncate(40)}\u201D isn't a number of hours. Type only the number, like 40."
  end

  # Blank, a number, or text that reads as one.
  def number?(value)
    case value
    when nil then true
    when true, false then false
    when Numeric then value.finite?
    else
      text = value.to_s.strip
      text.empty? || text.match?(NUMBER)
    end
  end

  # The exact hours a confirmation covers, to the hundredth as they are paid:
  # regular, overtime and holiday, and each job's, so 200 + 6 confirmed never
  # covers 199 + 7. Jobs are compared by job, in any order. The same key as
  # worksheetHoursKey in web/src/lib/captured-source-worksheet.ts.
  def confirmation_key(hours_data)
    data = plain(hours_data)
    jobs = Array(data["wage_rates"]).map do |entry|
      row = plain(entry)
      [ (row["employee_wage_rate_id"].presence || row["label"]).to_s, *CONFIRMED_JOB_FIELDS.map { |field| number(row[field]).round(2) } ]
    end
    [ *CONFIRMED_FIELDS.map { |field| number(data[field]).round(2) }, jobs.sort ]
  end

  # time_off: the paid time off these hours sit beside, when that was asked
  # about. Confirming the worked hours alone never answers it.
  def confirmed?(confirmation, hours_data, time_off: nil)
    confirmation.present? && confirmation_key(confirmation) == confirmation_key(hours_data) &&
      (time_off.nil? || number(plain(confirmation)["time_off"]).round(2) == time_off.round(2))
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
    days = period_days(start_date, end_date)
    days ? [ LEAST_LIMIT, days * 24 ].max : LEAST_LIMIT
  end

  # Days in the pay period, counting both ends; nil when the dates are missing or backwards.
  def period_days(start_date, end_date)
    from = day(start_date)
    to = day(end_date)
    return nil unless from && to

    days = (to - from).to_i + 1
    days.positive? ? days : nil
  end

  def days_words(days)
    days == 1 ? "this one day" : "these #{days} days"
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
