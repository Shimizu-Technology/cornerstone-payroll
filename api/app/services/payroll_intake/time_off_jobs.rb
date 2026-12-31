# frozen_string_literal: true

module PayrollIntake
  # Hours on a job kept for time off ("Vacation", "Sick"). Staff often pay
  # vacation this way, as worked hours on that job instead of PTO hours, so
  # they are paid time off already on the paycheck: adding the client's on top
  # would pay it twice.
  #
  # Someone whose only jobs are for time off works under them, so their hours
  # there can't be told apart from work. Those never refuse anything; staff
  # are told to check (PaidLeaveReview).
  module TimeOffJobs
    WORKED = %w[regular_hours overtime_hours holiday_hours].freeze

    module_function

    # Worked hours on time-off jobs, by job label.
    def hours(employee, date, entries)
      labels = employee.wage_rates_on(date).to_h { |rate| [ rate.id.to_s, rate.label ] }
      return {} if only_kind?(employee, date)

      Array(entries).each_with_object(Hash.new(0.to_d)) do |entry, found|
        row = PayrollHoursLimit.plain(entry)
        label = labels[row["employee_wage_rate_id"].to_s] || row["label"].to_s
        found[label] += WORKED.sum(0.to_d) { |field| PayrollHoursLimit.number(row[field]) } if PayrollImport::WageRateChoice.leave_job?(label)
      end.select { |_label, total| total.positive? }
    end

    def on_paycheck(item)
      item ? hours(item.employee, item.pay_period.end_date, item.wage_rate_hours) : {}
    end

    def only_kind?(employee, date)
      rates = employee.wage_rates_on(date)
      rates.any? && rates.all? { |rate| PayrollImport::WageRateChoice.leave_job?(rate.label) }
    end

    # What to ask before saving more hours on a time-off job of a paycheck that
    # has the client's approved paid time off, or nil. A question, not a
    # refusal: holiday pay on a Holiday job can be owed beside the client's
    # vacation.
    #
    # item: the paycheck as saved. entries: each job's new hours, or nil when
    # only totals were typed. worked and pto: the new totals.
    def question(item, entries:, worked:, pto:)
      client = item&.persisted? && ClientPaidLeave.on(item)
      return unless client && PayrollHoursLimit.number(pto).positive?

      before = on_paycheck(item)
      saved = item.wage_rate_hours
      # Totals typed on a paycheck with one job are saved on that job.
      entries = entries.presence || (saved.one? ? [ saved.first.merge("regular_hours" => worked, "overtime_hours" => 0, "holiday_hours" => 0) ] : saved)
      more = hours(item.employee, item.pay_period.end_date, entries).select { |label, total| total > before.fetch(label, 0) }
      return if more.empty?

      "This paycheck already has #{ExtraHoursPolicy.format_hours(client["hours"])} hours of paid time off from the client. " \
        "#{named(more)} would be paid too. Only continue if both are owed."
    end

    # What the worksheet needs to ask the same question before it calculates.
    def for_worksheet(item)
      client = ClientPaidLeave.on(item)
      return unless client

      date = item.pay_period.end_date
      rates = only_kind?(item.employee, date) ? [] : item.employee.wage_rates_on(date)
      { hours: ExtraHoursPolicy.format_hours(client["hours"]),
        jobs: rates.select { |rate| PayrollImport::WageRateChoice.leave_job?(rate.label) }.map { |rate| { employee_wage_rate_id: rate.id, label: rate.label } } }
    end

    # "30 hours on the Vacation job"
    def named(jobs)
      jobs.map { |label, total| "#{ExtraHoursPolicy.format_hours(total)} hours on the #{label} job" }.to_sentence
    end
  end
end
