# frozen_string_literal: true

class EmployeeWorkProfileChangeService
  class Error < StandardError; end
  # The worker's latest profile is not the one the caller reviewed: someone
  # else changed it after the caller loaded the page.
  class StaleProfile < Error; end

  # The duties tests a person may record for an overtime exemption. Checked
  # here, not in the model, so older rows keep loading and closing as before.
  EXEMPTION_CATEGORIES = %w[executive administrative professional computer outside_sales highly_compensated other].freeze
  UNCHECKED = Object.new.freeze

  # The fields a person may set when confirming a profile, for both the
  # single-profile and the bulk confirmation endpoints.
  PERMITTED_ATTRIBUTES = [
    :effective_on,
    :pay_basis,
    :overtime_status,
    :mixed_rate_pay_basis,
    :exemption_category,
    :exemption_reason,
    :standard_weekly_hours,
    :salary_covers_weekly_hours,
    :salary_coverage_reason,
    :timekeeping_mode,
    :source,
    :notes,
    { daily_schedule: EmployeeWorkProfile::WEEKDAY_KEYS }
  ].freeze

  def self.call!(employee:, actor:, attributes:, allow_needs_review: false, expected_latest_profile_id: UNCHECKED, confirm: true)
    new(employee:, actor:, attributes:, allow_needs_review:, expected_latest_profile_id:, confirm:).call!
  end

  # A person's overtime decision, shared with EmployeeWorkProfileConfirmation.
  def self.check_classification!(attributes, allow_needs_review: false)
    status = attributes[:overtime_status].to_s
    if status == "needs_review" && !allow_needs_review
      raise Error, "Choose whether the worker is exempt from overtime or eligible for it"
    end
    return unless status == "exempt"

    category = attributes[:exemption_category].to_s
    raise Error, "Choose the exemption category for an exempt worker" if category.blank?
    raise Error, "Choose a listed exemption category" unless EXEMPTION_CATEGORIES.include?(category)
  end

  def self.check_mixed_rate_pay_basis!(choice, pay_basis:, overtime_status:)
    return if choice.nil?

    unless pay_basis == "hourly" && overtime_status == "nonexempt"
      raise Error, "Averaging two pay rates is only available for hourly employees eligible for overtime"
    end
    return if EmployeeWorkProfile::MIXED_RATE_PAY_BASES.include?(choice)

    raise Error, "Choose whether to use the average for overtime at two pay rates"
  end

  # Raises StaleProfile unless the worker's latest profile is still the one
  # the caller reviewed. Call it under the employee lock.
  def self.check_expected_latest_profile!(employee, expected_latest_profile_id)
    return if expected_latest_profile_id.equal?(UNCHECKED)

    latest_id = employee.employee_work_profiles.order(effective_on: :desc, id: :desc).pick(:id)
    return if latest_id == expected_latest_profile_id&.to_i

    raise StaleProfile, "Someone else changed this worker's work profile. Refresh the page and review it again"
  end

  # allow_needs_review: only for callers that record an existing
  # classification rather than a person's new choice (the AIRE salary
  # backfill, and go-live copying a predecessor client's profile). A person
  # confirming a profile must choose exempt or eligible for overtime.
  #
  # expected_latest_profile_id: the id of the worker's latest profile (open
  # or ended) when the caller loaded it, or nil for none. Checked under the
  # employee lock; leave it out to skip the check.
  #
  # confirm: false saves the profile as needs_confirmation, for a caller that
  # copies a classification nobody has confirmed yet (go-live copying an
  # unconfirmed or needs-review predecessor profile). It then shows on the
  # Work profiles page for a person to confirm.
  def initialize(employee:, actor:, attributes:, allow_needs_review: false, expected_latest_profile_id: UNCHECKED, confirm: true)
    @employee = employee
    @actor = actor
    @attributes = attributes.to_h.symbolize_keys
    @allow_needs_review = allow_needs_review
    @expected_latest_profile_id = expected_latest_profile_id
    @confirm = confirm
  end

  def call!
    effective_on = parse_date!(@attributes.fetch(:effective_on), "effective date")
    self.class.check_mixed_rate_pay_basis!(@attributes[:mixed_rate_pay_basis], pay_basis: @attributes[:pay_basis],
      overtime_status: @attributes[:overtime_status])
    check_classification!

    ApplicationRecord.transaction do
      @employee.lock!
      raise Error, "Client configuration access required" unless StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @employee.company)
      check_expected_latest_profile!
      current = @employee.employee_work_profiles.find_by(ends_on: nil)
      if current && effective_on <= current.effective_on
        raise Error, "The new work profile must begin after the current profile's effective date"
      end

      mixed_rate_pay_basis = @attributes.fetch(:mixed_rate_pay_basis) { inherited_mixed_rate_pay_basis(current) }

      close_for_replacement!(current, effective_on) if current

      @employee.employee_work_profiles.create!(
        @attributes.except(:effective_on).merge(
          company: @employee.company,
          effective_on: effective_on,
          mixed_rate_pay_basis: mixed_rate_pay_basis,
          confirmed_by: (@actor if @confirm),
          confirmed_at: (Time.current if @confirm),
          confirmation_status: @confirm ? "confirmed" : "needs_confirmation"
        )
      )
    end
  rescue KeyError
    raise Error, "Effective date is required"
  end

  private

  def check_classification!
    self.class.check_classification!(@attributes, allow_needs_review: @allow_needs_review)
  end

  def check_expected_latest_profile!
    self.class.check_expected_latest_profile!(@employee, @expected_latest_profile_id)
  end

  # Omission keeps an existing choice. An explicit null leaves it unset.
  def inherited_mixed_rate_pay_basis(current)
    return unless @attributes[:pay_basis] == "hourly" && @attributes[:overtime_status] == "nonexempt"

    previous = current || @employee.employee_work_profiles.order(effective_on: :desc).first
    EmployeeWorkProfile::WEIGHTED_AVERAGE_PAY_BASIS if previous&.verified_weighted_mixed_rate?
  end

  # Ending the old profile only sets its end date. The pay-type match is
  # skipped for that save: the old profile records the pay type it had, and
  # the new one is what must match the employee record now.
  def close_for_replacement!(current, effective_on)
    current.ends_on = effective_on - 1.day
    current.save!(context: EmployeeWorkProfile::CLOSE_FOR_REPLACEMENT)
  end

  def parse_date!(value, label)
    Date.parse(value.to_s)
  rescue Date::Error
    raise Error, "A valid #{label} is required"
  end
end
