# frozen_string_literal: true

module PayrollIntake
  # Hours on a job kept for time off ("Vacation", "Sick"). Staff often pay
  # vacation this way, as worked hours on that job instead of PTO hours, so
  # they are paid time off already on the paycheck: adding the client's on top
  # would pay it twice.
  #
  # Someone whose only jobs are for time off works under them, so their hours
  # there can't be told apart from work. Those never refuse anything; staff
  # are told to check.
  module TimeOffJobs
    WORKED = %w[regular_hours overtime_hours holiday_hours].freeze

    module_function

    def time_off?(label)
      PayrollImport::WageRateChoice.leave_job?(label)
    end

    # Every job they have, and every job on this paycheck, is for time off.
    def only_kind?(employee, date, entries = [])
      labels = employee.wage_rates_on(date).map(&:label)
      labels.any? && (labels + rows(entries).map { |row| row["label"] }).all? { |label| time_off?(label) }
    end

    # Time off already on this paycheck as worked hours, by job label.
    def on_paycheck(item)
      return {} if item.nil? || only_kind?(item.employee, item.pay_period.end_date, item.wage_rate_hours)

      hours(item.employee, item.pay_period.end_date, item.wage_rate_hours)
    end

    # Worked hours on time-off jobs, by job label.
    def hours(employee, date, entries)
      labels = employee.wage_rates_on(date).to_h { |rate| [ rate.id.to_s, rate.label ] }
      rows(entries).each_with_object(Hash.new(0.to_d)) do |row, found|
        label = labels[row["employee_wage_rate_id"].to_s] || row["label"].to_s
        found[label] += WORKED.sum(0.to_d) { |field| PayrollHoursLimit.number(row[field]) } if time_off?(label)
      end.select { |_label, total| total.positive? }
    end

    # What to ask before saving hours on a time-off job of a paycheck that has
    # the client's approved paid time off, or nil. A question, not a refusal:
    # holiday pay on a Holiday job can be owed beside the client's vacation.
    #
    # item: the paycheck as saved. entries: each job's new hours, or nil when
    # none were sent. worked and pto: the new totals for the paycheck.
    def question(item, entries:, worked:, pto:)
      client = item&.persisted? && ClientPaidLeave.on(item)
      return unless client && PayrollHoursLimit.number(pto).positive?

      before = with_only_job(item, item.wage_rate_hours, item.hours_worked.to_d + item.overtime_hours.to_d + item.holiday_hours.to_d)
      after = with_only_job(item, entries.presence || rescaled(item, worked), worked)
      more = after.select { |label, total| total > before.fetch(label, 0) }
      return if more.empty?

      "This paycheck already has #{ExtraHoursPolicy.format_hours(client["hours"])} hours of paid time off from the client. " \
        "#{named(more)} would be paid too. Only continue if both are owed."
    end

    # What the worksheet needs to ask the same question before it calculates.
    def for_worksheet(item)
      client = ClientPaidLeave.on(item)
      return unless client

      date = item.pay_period.end_date
      saved = rows(item.wage_rate_hours).map { |row| row.slice("employee_wage_rate_id", "label") }
      rates = item.employee.wage_rates_on(date)
      jobs = rates.map { |rate| { "employee_wage_rate_id" => rate.id, "label" => rate.label } }
      { hours: ExtraHoursPolicy.format_hours(client["hours"]),
        jobs: (jobs + saved.reject { |row| rates.any? { |rate| rate.id.to_s == row["employee_wage_rate_id"].to_s } }).select { |row| time_off?(row["label"]) }.uniq,
        only_kind: only_kind?(item.employee, date, item.wage_rate_hours) }
    end

    # "30 hours on the Vacation job"
    def named(jobs)
      jobs.map { |label, total| "#{ExtraHoursPolicy.format_hours(total)} hours on the #{label} job" }.to_sentence
    end

    class << self
      private

      def rows(entries)
        Array(entries).map { |entry| PayrollHoursLimit.plain(entry) }
      end

      # Hours saved without a job belong to somebody's only job.
      def with_only_job(item, entries, worked)
        date = item.pay_period.end_date
        return hours(item.employee, date, entries) if entries.present?
        return {} unless only_kind?(item.employee, date)

        { item.employee.wage_rates_on(date).first.label => PayrollHoursLimit.number(worked) }
      end

      # Totals typed on a paycheck with one job are saved on that job.
      def rescaled(item, worked)
        saved = item.wage_rate_hours
        saved.one? ? [ saved.first.merge("regular_hours" => worked, "overtime_hours" => 0, "holiday_hours" => 0) ] : saved
      end
    end
  end
end
