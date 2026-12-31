# frozen_string_literal: true

module PayrollImport
  # Revel supplies hours but no usable job. Never infer a split across jobs.
  #
  # An hourly worker with several active jobs gets the job used on the last
  # committed payroll, even when every job pays the same rate: reports show
  # earnings by job label. When history names no single job, equal rates fall
  # back to the primary job (pay is the same) with a notice; different rates
  # need a reviewed choice.
  #
  # Files only carry worked hours, so a job kept for time off (Vacation, Sick)
  # and a paycheck with only time off never decide the suggestion. Staff can
  # still pick any job.
  #
  # A row with no hours of its own (tips or a loan) starts from the job the
  # paycheck's saved hours are on. Hours split over several jobs stay as they
  # are, so there is no job to choose.
  class WageRateChoice
    WORKED_FIELDS = %w[regular_hours overtime_hours].freeze
    TIME_OFF_FIELDS = %w[holiday_hours pto_hours].freeze
    LEAVE_JOB = /\A\s*(?:(?:paid\s+)?(?:vacations?|sick|holidays?|pto)(?:\s+(?:pay|leave|time|time\s+off|hours?|days?))?|paid\s+(?:leave|time\s+off))\s*\z/i

    SAVED_HOURS_JOB = "The job their saved hours are on"

    # The whole name says time off: "Holiday" and "Holiday pay" do, "Holiday
    # Kitchen" and "Vacation Relief Cook" are jobs people work.
    def self.leave_job?(label)
      LEAVE_JOB.match?(label.to_s)
    end

    def initialize(employee:, pay_period:)
      @employee = employee
      @pay_period = pay_period
    end

    # Whether a row that brings no hours leaves the paycheck's jobs alone.
    def keeps_split?(paycheck)
      saved_jobs(paycheck).many?
    end

    # `paycheck` is the saved one, for a row that brings no hours.
    def preview(paycheck: nil)
      recorded = saved_jobs(paycheck)
      return {} if recorded.many?

      # Jobs and the profile rate as they stand on the pay period end date (M3-4).
      rates = @employee.wage_rates_on(@pay_period.end_date)
      return {} unless @employee.payroll_compensation_on(@pay_period.end_date).hourly_pay_basis? && rates.many?

      same_rate = rates.map(&:rate).uniq.one?
      # Without allocations, calculation pays the profile rate. A job choice
      # must not change pay, so a profile rate that differs keeps that path.
      return {} if same_rate && rates.first.rate != @employee.payroll_rate_on(@pay_period.end_date).to_d

      work_rates = rates.reject { |rate| self.class.leave_job?(rate.label) }
      # Every job is a time-off job: nothing to prefer, so none is skipped.
      @skip_leave = work_rates.any?
      work_rates = rates unless @skip_leave

      history = PayPeriod.committed
      if @pay_period.company.practice_copy?
        baselines = PayPeriod.where(status: "approved", test_workspace_role: "baseline")
          .where.not(test_workspace_source_pay_period_id: nil)
        history = history.or(baselines)
      end
      paychecks = @employee.payroll_items.financially_reportable
        .joins(:pay_period).merge(history)
        .where(company_id: @pay_period.company_id)
        .where("pay_periods.pay_date < ?", @pay_period.pay_date)
        .order("pay_periods.pay_date DESC, pay_periods.committed_at DESC, payroll_items.id DESC")
      latest = paychecks.first
      previous = latest.nil? || worked?(latest) ? latest : paychecks.offset(1).detect { |item| worked?(item) }
      entries = previous ? worked_entries(previous) : []
      jobs = entries.group_by { |entry| entry["employee_wage_rate_id"].presence || [ entry["label"], entry["rate"].to_d ] }
      selected = if jobs.one?
        entry = entries.first
        if previous.pay_period.training_baseline?
          # Copied immutable allocations retain source job IDs. Resolve only
          # one identical active label/rate in this employee's copied setup.
          matches = work_rates.select { |rate| rate.label == entry["label"] && rate.rate == entry["rate"].to_d }
          matches.first if matches.one?
        else
          work_rates.find do |rate|
            entry["employee_wage_rate_id"].present? ? rate.id.to_s == entry["employee_wage_rate_id"].to_s :
              rate.label == entry["label"] && rate.rate == entry["rate"].to_d
          end
        end
      end
      selected = recorded.first || selected
      # A legacy single-rate paycheck has an implicit allocation at pay_rate.
      if selected.nil? && previous && previous.wage_rate_hours.empty? && previous.hours_worked.to_d.positive?
        matches = work_rates.select { |rate| rate.rate == previous.pay_rate }
        selected = matches.first if matches.one?
      end
      history_label = previous&.pay_period&.training_baseline? ? "Copied locked payroll" : "Last committed payroll"
      history_label += " with worked hours" if previous && previous != latest
      fallback = same_rate && selected.nil? ? (work_rates.find(&:is_primary) || work_rates.min_by(&:id)) : nil
      default_source = if recorded.any?
        SAVED_HOURS_JOB
      elsif selected
        "#{history_label}, paid #{previous.pay_period.pay_date.iso8601}"
      elsif fallback
        reason = jobs.many? ? "split hours across jobs" : "doesn't show one job"
        "Primary job (#{fallback.label}). The last committed payroll #{reason}. Every job pays the same rate; change the job if these hours belong to another."
      else
        "Choose a job and rate — the last committed payroll does not identify one active job."
      end
      {
        wage_rate_options: rates.map { |rate| { id: rate.id, label: rate.label, rate: rate.rate.to_f } },
        selected_wage_rate_id: (selected || fallback)&.id,
        wage_rate_default_source: default_source,
        wage_rate_default_pay_period_id: selected && recorded.empty? ? previous.pay_period_id : nil,
        # Non-blocking: staff may want the department job instead.
        wage_rate_needs_review: fallback.present?
      }
    end

    # The jobs a paycheck's hours are recorded on. None when a job listed on it
    # (even with no hours) is no longer active, the person wasn't paid by the
    # hour then or isn't now, or some of the hours are the client's, which the
    # import takes off by itself.
    def saved_jobs(paycheck)
      now = @employee.payroll_compensation_on(@pay_period.end_date)
      return [] unless paycheck && now.hourly_pay_basis? &&
        PayrollCompensationImpact.saved_rate_unit(paycheck, fallback: now) == PayrollCompensationImpact.compensation_rate_unit(now)
      return [] if paycheck.custom_columns_data.to_h["client_change_evidence"].to_h["kind"] == "extra_hours"

      active = @employee.wage_rates_on(@pay_period.end_date)
      active_ids = active.map { |rate| rate.id.to_s }
      return [] unless paycheck.wage_rate_hours.all? { |job| job["employee_wage_rate_id"].to_s.in?(active_ids) }

      ids = PayrollIntake::ClientPaidLeave.without(paycheck).wage_rate_hours
        .select { |job| PayrollWageRateInput::HOUR_ATTRIBUTES.any? { |field| job[field].to_d.nonzero? } }
        .map { |job| job["employee_wage_rate_id"].to_s }.uniq
      active.select { |rate| rate.id.to_s.in?(ids) }
    end

    private

    def worked?(item)
      return true unless @skip_leave
      return worked_entries(item).any? if item.wage_rate_hours.any?

      item.hours_worked.to_d.positive? || item.overtime_hours.to_d.positive?
    end

    # The allocations that say which job somebody worked.
    def worked_entries(item)
      fields = @skip_leave ? WORKED_FIELDS : WORKED_FIELDS + TIME_OFF_FIELDS
      item.wage_rate_hours.select do |entry|
        fields.any? { |field| entry[field].to_d.nonzero? } && !(@skip_leave && self.class.leave_job?(entry["label"]))
      end
    end
  end
end
