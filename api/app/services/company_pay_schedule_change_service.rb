# frozen_string_literal: true

class CompanyPayScheduleChangeService
  class ChangeError < StandardError; end

  def self.call!(company:, actor:, effective_on:, schedule_attributes:, workweek_attributes:)
    new(
      company: company,
      actor: actor,
      effective_on: effective_on,
      schedule_attributes: schedule_attributes,
      workweek_attributes: workweek_attributes
    ).call!
  end

  def initialize(company:, actor:, effective_on:, schedule_attributes:, workweek_attributes:)
    @company = company
    @actor = actor
    @effective_on = effective_on
    @schedule_attributes = schedule_attributes
    @workweek_attributes = workweek_attributes
  end

  def call!
    raise ChangeError, "Effective date is required" if @effective_on.blank?

    Company.transaction do
      @company.lock!
      unless StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @company)
        raise ChangeError, "Client configuration access required"
      end
      current_schedule = @company.company_pay_schedules.find_by(ends_on: nil)
      current_workweek = @company.company_workweeks.find_by(ends_on: nil)
      validate_no_queued_configuration!(current_schedule, current_workweek)
      validate_effective_date!(current_schedule, current_workweek)
      validate_published_calendars!

      validate_aire_cutoff!
      close_record!(current_schedule)
      close_record!(current_workweek)

      schedule = @company.company_pay_schedules.create!(
        @schedule_attributes.except(:payday_exception_reason, :payday_exception_ends_on).merge(
          payday_exception_attributes,
          effective_on: @effective_on,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: @actor,
          confirmed_at: Time.current
        )
      )
      workweek = @company.company_workweeks.create!(
        @workweek_attributes.merge(
          effective_on: @effective_on,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: @actor,
          confirmed_at: Time.current
        )
      )

      @company.update!(pay_frequency: schedule.frequency)
      if schedule.payday_exception?
        AuditLog.record!(
          user: @actor, company_id: @company.id, action: "approve_payday_exception",
          record_type: "company_pay_schedules", record_id: schedule.id,
          metadata: { reason: schedule.payday_exception_reason, ends_on: schedule.payday_exception_ends_on,
                      offset_days: schedule.pay_date_offset_days, effective_on: schedule.effective_on }
        )
      end
      [ schedule, workweek ]
    end
  end

  private

  def payday_exception_attributes
    return {} unless @schedule_attributes[:pay_date_rule] == "days_after_period_end" &&
      @schedule_attributes[:pay_date_offset_days].to_i > CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS

    raw_end = @schedule_attributes[:payday_exception_ends_on].presence
    { payday_exception_reason: @schedule_attributes[:payday_exception_reason].to_s.strip,
      payday_exception_ends_on: raw_end && Date.iso8601(raw_end.to_s) }
  rescue Date::Error
    raise ChangeError, "Enter a valid payday exception end date."
  end

  def validate_aire_cutoff!
    return unless @schedule_attributes[:pay_date_rule] == "days_after_period_end"
    return unless @company.time_tracking_sources.active.exists?(source_type: "aire_services")

    offset = @schedule_attributes[:pay_date_offset_days].to_i
    if offset < CompanyPaySchedule::MIN_AIRE_PAY_DATE_OFFSET_DAYS
      raise ChangeError, "AIRE needs payday at least two days after period end to allow an overnight time-tracking lock before payday."
    end
    return if @schedule_attributes[:time_tracking_cutoff_rule] == "after_previous_regular_payday"
    return if @schedule_attributes.fetch(:time_tracking_cutoff_days, 7).to_i.between?(1, offset - 1)

    raise ChangeError, "Set the AIRE time-tracking lock after the period ends and before payday."
  end

  def validate_no_queued_configuration!(*records)
    queued_effective_on = records.compact.map(&:effective_on).compact.select { |date| date > configuration_date }.min
    return if queued_effective_on.blank?

    raise ChangeError,
          "A future configuration is already scheduled for #{queued_effective_on}. " \
          "Wait until it becomes effective before scheduling another change."
  end

  def configuration_date
    PayrollBusinessClock.today
  end

  def validate_effective_date!(*records)
    latest_effective_on = records.compact.map(&:effective_on).compact.max
    return if latest_effective_on.blank? || @effective_on > latest_effective_on

    raise ChangeError, "Effective date must be after the current configuration's effective date (#{latest_effective_on})"
  end

  def validate_published_calendars!
    # Publishers lock the payroll period before creating a publication.
    period_ids = @company.pay_periods.where(cycle: "regular", run_purpose: "regular", end_date: @effective_on..)
                         .order(:id).lock.pluck(:id)
    last_published_end = AirePayrollCalendarPublication.joins(aire_payroll_calendar_period: :pay_period)
      .where(pay_periods: { id: period_ids, company_id: @company.id }).maximum("pay_periods.end_date")
    return unless last_published_end

    raise ChangeError, "Choose an effective date after the last published payroll period ends (#{last_published_end})."
  end

  def close_record!(record)
    record&.update!(ends_on: @effective_on - 1.day)
  end
end
