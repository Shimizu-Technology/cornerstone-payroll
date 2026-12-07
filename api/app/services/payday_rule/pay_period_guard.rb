# frozen_string_literal: true

module PaydayRule
  # Applied when staff create a regular pay period or change its dates.
  #
  # Records the scheduled payday and, when the pay date is the one the rule
  # chose, why it moved. A pay date in a different calendar year than the
  # scheduled payday, or any pay date for a period the rule couldn't settle
  # (needs_decision), is refused until staff confirm it; the confirmation is
  # audited after save.
  # Other pay dates are staff's own entries and keep today's behavior.
  class PayPeriodGuard
    class ConfirmationRequired < StandardError
      attr_reader :decision

      def initialize(message, decision)
        super(message)
        @decision = decision
      end
    end

    def self.prepare!(pay_period, confirmed:)
      new(pay_period, confirmed: confirmed).tap(&:prepare!)
    end

    attr_reader :pay_period, :decision

    def initialize(pay_period, confirmed:)
      @pay_period = pay_period
      @confirmed = ActiveModel::Type::Boolean.new.cast(confirmed) == true
    end

    def applies?
      pay_period.regular_cycle? && pay_period.regular_run? && pay_period.end_date && pay_period.pay_date &&
        schedule && schedule.scheduled_pay_date_for(pay_period.end_date).present?
    end

    # Call after assigning the new attributes and before saving.
    def prepare!
      return unless dates_changing?

      unless applies?
        pay_period.scheduled_pay_date = nil
        pay_period.pay_date_shift_reason = nil
        return
      end

      @decision = PaydayRule.decide_for(schedule, pay_period.end_date)
      pay_period.scheduled_pay_date = decision.scheduled_on
      chose_rule_date = decision.moved? && pay_period.pay_date == decision.pay_on
      raise ConfirmationRequired.new(confirmation_message, decision) if confirmation_needed? && !@confirmed

      pay_period.pay_date_shift_reason = if chose_rule_date
        [ decision.reason, (confirmation_needed? ? "Confirmed by staff." : nil) ].compact.join(" ")
      elsif confirmation_needed?
        year_note = pay_period.pay_date.year == decision.scheduled_on.year ? "" : ", a different calendar year"
        "Staff confirmed #{pay_period.pay_date.iso8601} (scheduled #{decision.scheduled_on.iso8601}#{year_note}). #{decision.reason}".strip
      end
    end

    def confirmation_needed?
      return false unless decision

      pay_period.pay_date.year != decision.scheduled_on.year || decision.needs_decision?
    end

    # The audit entry for a confirmed year change or proposed date.
    # The request's own change audit (pay_periods#create/update with before and
    # after values) still runs: record! would otherwise mark the request as
    # already audited.
    def record_confirmation!(actor:)
      return unless decision && confirmation_needed? && @confirmed

      previous_domain_audit = Current.domain_audit_recorded
      AuditLog.record!(
        user: actor, company_id: pay_period.company_id, action: "pay_date_confirmed",
        record_type: "PayPeriod", record_id: pay_period.id,
        metadata: {
          scheduled_pay_date: decision.scheduled_on.iso8601, proposed_pay_date: decision.pay_on.iso8601,
          chosen_pay_date: pay_period.pay_date.iso8601, year_change: pay_period.pay_date.year != decision.scheduled_on.year,
          rule: decision.rule, calendar: decision.calendar, rule_status: decision.status, reason: decision.reason,
          projected_pay_counts: pay_counts
        }
      )
    ensure
      Current.domain_audit_recorded = previous_domain_audit if decision && confirmation_needed? && @confirmed
    end

    private

    # PayPeriod assigns its schedule before validation; resolve the same one
    # here when the start date is new or changing.
    def schedule
      return @schedule if defined?(@schedule)

      @schedule = if (pay_period.new_record? || pay_period.will_save_change_to_start_date?) && pay_period.start_date
        CompanyPaySchedule.for_date(pay_period.company_id, pay_period.start_date)
      else
        pay_period.company_pay_schedule
      end
    end

    def dates_changing?
      pay_period.new_record? || pay_period.will_save_change_to_pay_date? || pay_period.will_save_change_to_end_date? ||
        pay_period.will_save_change_to_start_date? || pay_period.will_save_change_to_run_purpose? ||
        pay_period.will_save_change_to_cycle?
    end

    def confirmation_message
      if pay_period.pay_date.year != decision.scheduled_on.year
        "Confirm the year change: the scheduled payday is #{decision.scheduled_on.iso8601}, and paying on " \
          "#{pay_period.pay_date.iso8601} makes these #{pay_period.pay_date.year} wages. #{decision.reason}".strip
      else
        "Confirm this pay date. #{decision.reason}"
      end
    end

    # Pay dates per calendar year on this schedule after the change, so the
    # audit shows the year-count effect.
    def pay_counts
      years = [ decision.scheduled_on.year, pay_period.pay_date.year ].uniq
      years.index_with do |year|
        PaydayRule.year_calendar(schedule, year, rule: decision.rule, calendar: decision.calendar).fetch(:count)
      rescue BusinessCalendar::UnsupportedYearError
        nil
      end.transform_keys(&:to_s)
    end
  end
end
