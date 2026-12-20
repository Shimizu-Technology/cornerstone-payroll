# frozen_string_literal: true

class CompanyPayScheduleChangeService
  class ChangeError < StandardError; end
  # The rule that sets the time cutoff (W-D), while the company uses it: 403s.
  class CutoffRuleForbidden < ChangeError; end
  class CutoffRuleUnverified < ChangeError; end

  FIRM_DEADLINE_OFFSET_KEYS = %i[client_files_due_days_before_payday client_approval_due_days_before_payday].freeze
  FIRM_OPS_OFF_ERROR = "Turn on Run deadlines & cycle reminders for this company before changing Files due or Approve by."

  TIME_CUTOFF_RULE_FIELDS = %i[time_tracking_cutoff_rule time_tracking_cutoff_days payroll_cutoff_at_minutes].freeze
  TIME_CUTOFF_RULE_ERROR = "Only organization admins can change the time-tracking lock rule while this company uses the time cutoff. Keep its current rule, days and time, or ask an organization admin."
  TIME_CUTOFF_RULE_STEP_UP_ERROR = "Confirm it's you on the Pay schedule page before changing the time-tracking lock rule."

  # cutoff_rule_verified: the caller's own sign-in was freshly checked (and is
  # not an impersonated session). Only a cutoff rule change needs it.
  def self.call!(company:, actor:, effective_on:, schedule_attributes:, workweek_attributes:,
    payday_non_business_day_rule: nil, operating_profile_lock_version: nil, cutoff_rule_verified: false)
    new(
      company: company,
      actor: actor,
      effective_on: effective_on,
      schedule_attributes: schedule_attributes,
      workweek_attributes: workweek_attributes,
      payday_non_business_day_rule: payday_non_business_day_rule,
      operating_profile_lock_version: operating_profile_lock_version,
      cutoff_rule_verified: cutoff_rule_verified
    ).call!
  end

  def initialize(company:, actor:, effective_on:, schedule_attributes:, workweek_attributes:,
    payday_non_business_day_rule: nil, operating_profile_lock_version: nil, cutoff_rule_verified: false)
    @company = company
    @actor = actor
    @effective_on = effective_on
    @schedule_attributes = schedule_attributes
    @workweek_attributes = workweek_attributes
    @payday_non_business_day_rule = payday_non_business_day_rule.presence&.to_s
    @operating_profile_lock_version = operating_profile_lock_version
    @cutoff_rule_verified = cutoff_rule_verified
  end

  def call!
    raise ChangeError, "Effective date is required" if @effective_on.blank?

    # Acquire FOR SHARE up front when a holiday-rule update may delegate to
    # ClientOperatingProfiles::UpdateService, preventing OrganizationLock::NestedUpgradeError.
    org_lock = @payday_non_business_day_rule.present? ? "FOR SHARE" : "FOR KEY SHARE"
    ModuleSwitch.with_open_locks(
      @company,
      [ ModuleSwitch::FIRM_OPS_KEY ],
      organization_lock: org_lock,
      expected_organization_id: @company.organization_id,
      requires_new: true
    ) do |locked|
      @company = locked.fetch(:company)
      unless StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @company)
        raise ChangeError, "Client configuration access required"
      end
      next [ nil, confirm_workweek_only! ] if @schedule_attributes.nil?

      current_schedule = @company.company_pay_schedules.find_by(ends_on: nil)
      current_workweek = @company.company_workweeks.find_by(ends_on: nil)
      require_time_cutoff_rule_access!(current_schedule)
      workweek_attrs = resolved_workweek_attributes(current_workweek)
      requested_workweek = CompanyWorkweek.new(workweek_attrs)
      validate_no_queued_configuration!(current_schedule, current_workweek)
      validate_effective_date!(current_schedule, current_workweek)
      validate_nth_weekday_effective_on!(current_schedule, current_workweek)
      validate_overtime_threshold_boundary!(current_workweek, requested_workweek)
      validate_published_calendars!
      validate_workweek_periods!(ends_on: nil, requested: requested_workweek) if @effective_on < configuration_date

      validate_aire_cutoff!
      firm_ops_open = locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)
      firm_deadline_offsets = firm_deadline_offset_attributes!(current_schedule, firm_ops_open: firm_ops_open)
      close_record!(current_schedule)
      close_record!(current_workweek)

      schedule = @company.company_pay_schedules.create!(
        @schedule_attributes.except(:payday_exception_reason, :payday_exception_ends_on, *FIRM_DEADLINE_OFFSET_KEYS).merge(
          payday_exception_attributes,
          firm_deadline_offsets,
          effective_on: @effective_on,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: @actor,
          confirmed_at: Time.current
        )
      )
      workweek = @company.company_workweeks.create!(
        workweek_attrs.merge(
          effective_on: @effective_on,
          source: "operator_confirmed",
          confirmation_status: "confirmed",
          confirmed_by: @actor,
          confirmed_at: Time.current
        )
      )

      @company.update!(pay_frequency: schedule.frequency)
      AuditLog.record!(
        user: @actor,
        company_id: @company.id,
        action: "update_company_workweek",
        record_type: "CompanyWorkweek",
        record_id: workweek.id,
        metadata: workweek_audit_metadata(previous: current_workweek, workweek: workweek)
      )
      if schedule.payday_exception?
        AuditLog.record!(
          user: @actor, company_id: @company.id, action: "approve_payday_exception",
          record_type: "company_pay_schedules", record_id: schedule.id,
          metadata: { reason: schedule.payday_exception_reason, ends_on: schedule.payday_exception_ends_on,
                      offset_days: schedule.pay_date_offset_days, effective_on: schedule.effective_on }
        )
      end
      update_payday_non_business_day_rule!(schedule)
      [ schedule, workweek ]
    end
  end

  private

  # While the company uses the time cutoff, the rule that sets it is an
  # organization admin's, after a fresh sign-in check (W-D). Without a schedule
  # yet, the defaults are what the page shows as current. The Company row is locked here, so a mode change
  # in flight is seen or waits. Other schedule changes keep their own access.
  def require_time_cutoff_rule_access!(current_schedule)
    requested = CompanyPaySchedule.new(@schedule_attributes.slice(*TIME_CUTOFF_RULE_FIELDS))
    current = current_schedule || CompanyPaySchedule.new
    unchanged = TIME_CUTOFF_RULE_FIELDS.all? { |field| requested[field] == current[field] }
    return if unchanged || !Timekeeping::CutoffMode.on?(@company)
    unless Timekeeping::LockAuthority.can_administer?(user: @actor, company: @company)
      raise CutoffRuleForbidden, TIME_CUTOFF_RULE_ERROR
    end
    raise CutoffRuleUnverified, TIME_CUTOFF_RULE_STEP_UP_ERROR unless @cutoff_rule_verified
  end

  def update_payday_non_business_day_rule!(schedule)
    return if @payday_non_business_day_rule.blank?

    current_rule = PaydayRule.settings_for(@company, on: @effective_on).first
    return if current_rule == @payday_non_business_day_rule

    ClientOperatingProfiles::UpdateService.new(
      company: @company,
      actor: @actor,
      effective_on: @effective_on.iso8601,
      changes: { PaydayRule::RULE_SETTING => @payday_non_business_day_rule },
      reason: schedule.notes,
      lock_version: @operating_profile_lock_version
    ).call
  end

  def confirm_workweek_only!
    if @effective_on > configuration_date
      raise ChangeError, "Choose today or an earlier date to confirm the workweek only."
    end

    following = @company.company_workweeks.where(effective_on: @effective_on..).order(:effective_on).first
    if following&.effective_on == @effective_on
      raise ChangeError, "A workweek already starts on this date. Choose a different effective date."
    end

    previous = CompanyWorkweek.for_date(@company.id, @effective_on)
    ends_on = following&.effective_on&.prev_day
    workweek_attrs = resolved_workweek_attributes(previous)
    requested = CompanyWorkweek.new(workweek_attrs)
    validate_workweek_periods!(ends_on: ends_on, requested: requested)
    if previous && !requested.same_boundary_as?(previous)
      raise ChangeError, "Use the full schedule change to update the workweek weekday, start time, or timezone."
    end
    if (previous && !requested.same_overtime_thresholds_as?(previous)) ||
       (previous.nil? && requested.custom_overtime_thresholds?)
      raise ChangeError, "Use the full schedule change to update overtime thresholds on a workweek start date."
    end

    # Ending a version leaves its boundary and prior intake fingerprints intact.
    previous&.update_columns(ends_on: @effective_on.prev_day)
    workweek = @company.company_workweeks.create!(
      workweek_attrs.merge(
        effective_on: @effective_on,
        ends_on: ends_on,
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: @actor,
        confirmed_at: Time.current
      )
    )
    AuditLog.record!(
      user: @actor, company_id: @company.id, action: "confirm_company_workweek",
      record_type: "CompanyWorkweek", record_id: workweek.id,
      metadata: workweek_audit_metadata(previous: previous, workweek: workweek)
    )
    workweek
  end

  def resolved_workweek_attributes(previous_workweek)
    attrs = @workweek_attributes.dup
    if !attrs.key?(:weekly_overtime_threshold_hours) && previous_workweek
      attrs[:weekly_overtime_threshold_hours] = previous_workweek.weekly_overtime_threshold_hours
    end
    if !attrs.key?(:daily_overtime_threshold_hours) && previous_workweek
      attrs[:daily_overtime_threshold_hours] = previous_workweek.daily_overtime_threshold_hours
    elsif attrs.key?(:daily_overtime_threshold_hours) && attrs[:daily_overtime_threshold_hours] == ""
      attrs[:daily_overtime_threshold_hours] = nil
    end
    attrs
  end

  def validate_overtime_threshold_boundary!(current_workweek, requested_workweek)
    thresholds_changing = if current_workweek
      !requested_workweek.same_overtime_thresholds_as?(current_workweek)
    else
      requested_workweek.custom_overtime_thresholds?
    end
    return unless thresholds_changing
    return if @effective_on.wday == requested_workweek.starts_on_weekday

    raise ChangeError, "Overtime threshold changes must take effect on a workweek start date."
  end

  def workweek_audit_metadata(previous:, workweek:)
    {
      prior_company_workweek_id: previous&.id,
      effective_on: workweek.effective_on,
      ends_on: workweek.ends_on,
      starts_on_weekday: workweek.starts_on_weekday,
      starts_at_minutes: workweek.starts_at_minutes,
      timezone: workweek.timezone,
      previous_weekly_overtime_threshold_hours: previous&.effective_weekly_overtime_threshold_hours&.to_f,
      weekly_overtime_threshold_hours: workweek.effective_weekly_overtime_threshold_hours.to_f,
      previous_daily_overtime_threshold_hours: previous&.daily_overtime_threshold_hours&.to_f,
      daily_overtime_threshold_hours: workweek.daily_overtime_threshold_hours&.to_f,
      notes: workweek.notes
    }
  end

  def validate_workweek_periods!(ends_on:, requested: CompanyWorkweek.new(@workweek_attributes))
    periods = @company.pay_periods.where(end_date: @effective_on..)
    periods = periods.where(start_date: ..ends_on) if ends_on
    periods.includes(:company_workweek).order(:id).lock.each do |period|
      published = period.aire_payroll_calendar_period&.publications&.exists?
      if !period.draft? || period.training_baseline? || published
        raise ChangeError, "This effective date overlaps finalized or published payroll (#{period.period_description})."
      end
      if PayPeriodConfirmedWorkweekAdoptionService.source_evidence?(period)
        raise ChangeError, "This effective date overlaps a draft with an import preview or imported hours (#{period.period_description})."
      end
      unless period.company_workweek
        raise ChangeError, "This effective date overlaps a draft that has no pinned workweek (#{period.period_description})."
      end
      unless requested.same_boundary_as?(period.company_workweek)
        raise ChangeError, "This draft uses a different weekday, start time, or timezone. Choose a date after it ends (#{period.period_description})."
      end
      unless requested.same_overtime_thresholds_as?(period.company_workweek)
        raise ChangeError, "This draft uses different overtime thresholds. Choose a date after it ends (#{period.period_description})."
      end
      if period.start_date < @effective_on || (ends_on && period.end_date > ends_on)
        raise ChangeError, "Choose a date that gives the draft one workweek setting for the whole pay period (#{period.period_description})."
      end
    end
  end

  # Offsets carry forward to each new schedule version unless the request sets
  # them, and change only while payroll.firm_ops is on. nil (or "") means the
  # PayrollOperationalDeadlines default.
  def firm_deadline_offset_attributes!(current_schedule, firm_ops_open:)
    carried = FIRM_DEADLINE_OFFSET_KEYS.index_with { |key| current_schedule&.public_send(key) }
    requested = @schedule_attributes.slice(*FIRM_DEADLINE_OFFSET_KEYS).transform_values { |value| firm_deadline_offset!(value) }
    resolved = carried.merge(requested)
    if resolved != carried && !firm_ops_open
      raise ChangeError, FIRM_OPS_OFF_ERROR
    end

    resolved
  end

  def firm_deadline_offset!(value)
    return nil if value.nil? || value == ""
    return value if value.is_a?(Integer)
    return value.to_i if value.is_a?(String) && value.match?(/\A\d{1,2}\z/)

    raise ChangeError, "Enter Files due and Approve by as whole calendar days before payday."
  end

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
      raise ChangeError, CompanyPaySchedule::AIRE_PAY_DATE_OFFSET_ERROR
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

  def validate_nth_weekday_effective_on!(*records)
    return unless @schedule_attributes[:period_rule].to_s == "semimonthly_nth_weekdays"

    candidate = CompanyPaySchedule.new(
      @schedule_attributes.slice(
        :period_rule, :pay_date_rule, :pay_date_offset_days,
        :semimonthly_weekday, :semimonthly_first_ordinal, :semimonthly_second_ordinal
      )
    )
    return unless PaySchedule::NthWeekdayCalendar.configured?(candidate)

    period = PaySchedule::NthWeekdayCalendar.period_containing(candidate, @effective_on)
    return if period && period.first == @effective_on

    latest_effective_on = records.compact.map(&:effective_on).compact.max
    nearest = [ period&.first, period&.last&.next_day ].compact.select do |date|
      latest_effective_on.nil? || date > latest_effective_on
    end
    examples = nearest.map { |date| date.strftime("%a %b %-d, %Y") }.join(" or ")
    suffix = examples.present? ? " (for example #{examples})" : ""
    raise ChangeError, "Start this schedule on the first day of a pay period#{suffix}."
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
