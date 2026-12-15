# frozen_string_literal: true

module AirePayrollCalendar
  class Contract
    SCHEMA_VERSION = "1.0"
    TIME_ZONE = "Pacific/Guam"
    CUTOFF_DAYS_BEFORE = CompanyPaySchedule::PAYROLL_CUTOFF_DAYS_BEFORE
    OVERTIME_POLICY = {
      "schema_version" => "2.0",
      "calculation" => "weekly_only",
      "weekly_threshold_hours" => 40.0,
      "workweek_start" => "sunday",
      "time_zone" => TIME_ZONE
    }.freeze

    class Error < StandardError
      attr_reader :code

      def initialize(message, code:)
        @code = code
        super(message)
      end
    end

    attr_reader :pay_period

    # previous_pay_date: an estimate's previous regular payday, used instead
    # of looking up the adjacent run (PayPeriodReadiness, before that run is
    # usable). Never pass it when publishing.
    def initialize(pay_period, source: nil, previous_pay_date: nil)
      @pay_period = pay_period
      @source = source
      @assumed_previous_pay_date = previous_pay_date
    end

    # Publications made before admin lock times existed carry no cutoff_source;
    # they used the policy cutoff. Compare payloads through this view so those
    # publications are not reported as needing an update.
    def self.comparable(payload)
      payload.key?("cutoff_source") ? payload : payload.merge("cutoff_source" => "policy")
    end

    # Earliest admin lock time: the start of the day after the period ends (Guam).
    def self.earliest_override_at(pay_period)
      day = pay_period.end_date + 1
      Time.find_zone!(TIME_ZONE).local(day.year, day.month, day.day)
    end

    # Latest admin lock time: 11:59 PM two days before payday (Guam).
    def self.latest_override_at(pay_period)
      day = pay_period.pay_date - 2
      Time.find_zone!(TIME_ZONE).local(day.year, day.month, day.day, 23, 59)
    end

    def payload
      validate!
      schedule = pay_schedule
      previous_pay_date = previous_regular_pay_date if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
      legacy_policy = schedule.time_tracking_cutoff_rule == "before_pay_date" && schedule.time_tracking_cutoff_days == CUTOFF_DAYS_BEFORE
      override = cutoff_override
      fields = {
        "schema_version" => legacy_policy ? SCHEMA_VERSION : "2.0",
        "start_date" => pay_period.start_date.iso8601,
        "end_date" => pay_period.end_date.iso8601,
        "pay_date" => pay_period.pay_date.iso8601,
        "cutoff_at" => (override&.cutoff_at&.in_time_zone(TIME_ZONE) || policy_cutoff_at).iso8601,
        "time_zone" => TIME_ZONE,
        "overtime_policy" => OVERTIME_POLICY.dup,
        "cutoff_source" => override ? "override" : "policy"
      }
      if override
        fields["policy_cutoff_at"] = policy_cutoff_at.iso8601
        fields["cutoff_override"] = override.contract_json
      end
      unless retained_legacy_scheduled_calendar?
        fields["lock_mode"] = lock_mode
        fields["cutoff_enforcement_starts_on"] = rollout_source.cutoff_enforcement_starts_on.iso8601
      end
      if legacy_policy
        fields["cutoff_days_before"] = CUTOFF_DAYS_BEFORE
      else
        fields["cutoff_rule"] = schedule.time_tracking_cutoff_rule
        fields["cutoff_days"] = schedule.time_tracking_cutoff_days
        fields["previous_regular_pay_date"] = previous_pay_date.iso8601 if previous_pay_date
      end
      fields
    end

    def validate!
      fail_contract!("Only regular payroll runs can publish a time-tracking calendar.", "unsupported_run") unless pay_period.regular_cycle? && pay_period.regular_run?
      unless confirmed_semimonthly_schedule?
        future_schedule = next_confirmed_semimonthly_schedule
        if future_schedule
          fail_contract!(
            "This pay period begins before the confirmed payroll setup takes effect on #{format_date(future_schedule.effective_on)}. " \
            "AIRE scheduling starts with a regular semimonthly period on or after that date.",
            "pay_schedule_not_effective"
          )
        end
        fail_contract!("Confirm a semimonthly pay schedule before publishing this period to AIRE.", "pay_schedule_confirmation_required")
      end
      unless supported_pay_date_rule?
        fail_contract!("Confirm AIRE’s scheduled paydays before publishing.", "cutoff_rule_invalid")
      end
      if legacy_fixed_paydays? && !(pay_schedule.time_tracking_cutoff_rule == "after_previous_regular_payday" &&
         pay_schedule.time_tracking_cutoff_days == 7 && pay_schedule.payroll_cutoff_at_minutes == 1_020)
        fail_contract!("Confirm AIRE's fixed 15th/month-end paydays and seven days after the previous regular payday at 17:00 Guam", "cutoff_rule_invalid")
      end
      fail_contract!("AIRE payroll periods must be the 1st–15th or 16th–month end", "period_dates_invalid") unless semimonthly_dates?
      unless PaydayRule.pay_date_follows_schedule?(pay_schedule, pay_period.end_date, pay_period.pay_date, pay_period: pay_period)
        message = if legacy_fixed_paydays?
          "Use the fixed regular scheduled payday before publishing to AIRE."
        else
          "Use the regular payday from the effective schedule before publishing to AIRE."
        end
        fail_contract!(message, "pay_date_invalid")
      end
      unless rollout_source&.cutoff_enforcement_starts_on
        fail_contract!("Configure the AIRE payroll lock rollout boundary before publishing.", "lock_rollout_required")
      end
      if policy_cutoff_at < self.class.earliest_override_at(pay_period)
        fail_contract!("The time-tracking lock must start after the payroll period ends.", "cutoff_before_period_end")
      end
      if policy_cutoff_at.to_date >= pay_period.pay_date
        fail_contract!("The time-tracking lock must fall before this payroll's pay date.", "cutoff_after_payday")
      end
      workweek = pay_period.resolved_company_workweek
      fail_contract!("Confirm the legal overtime workweek before publishing this period", "workweek_confirmation_required") unless workweek&.confirmed?
      unless workweek.starts_on_weekday.zero? && workweek.starts_at_minutes.zero? && workweek.timezone == TIME_ZONE
        fail_contract!("AIRE currently supports a Sunday midnight Guam overtime workweek; resolve the workweek before publishing", "workweek_unsupported")
      end
      fail_contract!("The pay date must be after the period end", "pay_date_invalid") unless pay_period.pay_date > pay_period.end_date

      true
    end

    # The cutoff Cornerstone's pay schedule produces before any admin change.
    def policy_cutoff_at
      @policy_cutoff_at ||= begin
        schedule = pay_schedule
        previous_pay_date = previous_regular_pay_date if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
        cutoff_date = if previous_pay_date
                        previous_pay_date + schedule.time_tracking_cutoff_days
        else
                        pay_period.pay_date - schedule.time_tracking_cutoff_days
        end
        cutoff_hour, cutoff_minute = schedule.payroll_cutoff_at_minutes.divmod(60)
        Time.find_zone!(TIME_ZONE).local(cutoff_date.year, cutoff_date.month, cutoff_date.day, cutoff_hour, cutoff_minute)
      end
    end

    def cutoff_override
      return @cutoff_override if defined?(@cutoff_override)

      @cutoff_override = pay_period.persisted? ? AirePayrollCutoffOverride.current_for(pay_period) : nil
    end

    private

    def rollout_source
      @source ||= pay_period.company.time_tracking_sources.active.find_by(source_type: "aire_services")
    end

    def lock_mode
      pay_period.start_date < rollout_source.cutoff_enforcement_starts_on ? "manual" : "scheduled"
    end

    # Retained scheduled calendars keep their original wire contract. AIRE
    # preserves their null per-period activation even on legitimate revisions.
    def retained_legacy_scheduled_calendar?
      return false unless lock_mode == "scheduled"

      calendar = AirePayrollCalendarPeriod.find_by(pay_period_id: pay_period.id, time_tracking_source_id: rollout_source.id)
      publication = calendar&.latest_publication
      publication && !publication.payload.key?("lock_mode") && !publication.payload.key?("cutoff_enforcement_starts_on")
    end

    def previous_regular_pay_date
      return @previous_regular_pay_date if defined?(@previous_regular_pay_date)
      return @previous_regular_pay_date = @assumed_previous_pay_date if @assumed_previous_pay_date

      candidates = PayPeriod.where(
        company_id: pay_period.company_id,
        end_date: pay_period.start_date - 1.day,
        cycle: "regular",
        run_purpose: "regular",
        correction_status: nil,
        parallel_run: false
      ).where.not(id: pay_period.id).includes(:company_pay_schedule).limit(2).to_a
      if candidates.length != 1
        fail_contract!("Enter the adjacent previous regular payroll period before publishing this calendar.", "previous_regular_payday_required")
      end
      previous = candidates.first
      date = previous.pay_date
      unless date && date < pay_period.pay_date
        fail_contract!("The previous regular payday must precede this payroll's pay date.", "previous_regular_payday_invalid")
      end
      previous_schedule = if legacy_fixed_paydays?
        pay_schedule
      else
        previous.company_pay_schedule || CompanyPaySchedule.for_date(previous.company_id, previous.start_date)
      end
      unless PaydayRule.pay_date_follows_schedule?(previous_schedule, previous.end_date, date, pay_period: previous)
        message = if legacy_fixed_paydays?
          "The previous regular payday must use the fixed scheduled date."
        else
          "The previous regular payday must match its effective schedule."
        end
        fail_contract!(message, "previous_regular_payday_invalid")
      end
      @previous_regular_pay_date = date
    end

    def legacy_fixed_paydays?
      pay_schedule.pay_date_rule == "semimonthly_15th_and_month_end"
    end

    def supported_pay_date_rule?
      legacy_fixed_paydays? || (
        pay_schedule.pay_date_rule == "days_after_period_end" &&
        pay_schedule.pay_date_offset_days.to_i >= CompanyPaySchedule::MIN_AIRE_PAY_DATE_OFFSET_DAYS &&
        (!pay_schedule.payday_exception? || pay_schedule.payday_exception_reason.present?) &&
        !pay_schedule.payday_exception_expired_for?(pay_period.end_date)
      )
    end

    def confirmed_semimonthly_schedule?
      schedule = pay_schedule
      schedule&.confirmed? &&
        schedule.frequency == "semimonthly" &&
        schedule.period_rule == "semimonthly" &&
        schedule.timezone == TIME_ZONE &&
        schedule.effective_on <= pay_period.start_date &&
        (schedule.ends_on.nil? || schedule.ends_on >= pay_period.end_date)
    end

    def pay_schedule
      @pay_schedule ||= pay_period.company_pay_schedule || CompanyPaySchedule.for_date(pay_period.company_id, pay_period.start_date)
    end

    def next_confirmed_semimonthly_schedule
      pay_period.company.company_pay_schedules
                .where(confirmation_status: "confirmed", frequency: "semimonthly", period_rule: "semimonthly", timezone: TIME_ZONE)
                .where("effective_on > ?", pay_period.start_date)
                .order(:effective_on, :id)
                .first
    end

    def fail_contract!(message, code)
      raise Error.new(message, code: code)
    end

    def format_date(date)
      date.strftime("%B %-d, %Y")
    end

    def semimonthly_dates?
      first_half = pay_period.start_date.day == 1 && pay_period.end_date == Date.new(pay_period.start_date.year, pay_period.start_date.month, 15)
      second_half = pay_period.start_date.day == 16 && pay_period.end_date == pay_period.start_date.end_of_month
      first_half || second_half
    end
  end
end
