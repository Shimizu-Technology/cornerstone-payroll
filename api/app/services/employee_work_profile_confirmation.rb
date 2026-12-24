# frozen_string_literal: true

# Confirms an existing work profile where it stands, keeping its start date:
# for a profile that still needs confirmation or an overtime review and
# can't be fixed by a later replacement, such as a profile copied at go-live
# that starts on the cutover day.
#
# Only the overtime decision and the fields it needs change: overtime
# status, the exemption category and basis, or a nonexempt salary's covered
# hours and their basis. Pay type, hours, schedule and timekeeping method
# stay as they are; changing those takes a replacement profile.
#
# Why in place rather than a same-date replacement: a worker can have only
# one profile per start date (idx_employee_work_profiles_effective), so a
# replacement on the same date would need a migration. Rewriting in place is
# refused once committed payroll or an approved shift review relied on the
# profile (WorkProfileUsage); those dates need a replacement instead.
class EmployeeWorkProfileConfirmation
  Error = EmployeeWorkProfileChangeService::Error
  StaleProfile = EmployeeWorkProfileChangeService::StaleProfile

  PERMITTED_ATTRIBUTES = %i[
    overtime_status exemption_category exemption_reason salary_covers_weekly_hours salary_coverage_reason notes
  ].freeze
  AUDITED_FIELDS = %w[
    confirmation_status confirmed_by_id confirmed_at overtime_status exemption_category exemption_reason
    salary_covers_weekly_hours salary_coverage_reason notes
  ].freeze

  Result = Data.define(:profile, :before, :after)

  # usage: a WorkProfileUsage covering this employee, so a bulk confirm reads
  # usage once for every worker it locked. Built for this one when omitted.
  def self.call!(employee:, actor:, profile_id:, attributes:, expected_latest_profile_id: EmployeeWorkProfileChangeService::UNCHECKED,
    usage: nil)
    new(employee:, actor:, profile_id:, attributes:, expected_latest_profile_id:, usage:).call!
  end

  def initialize(employee:, actor:, profile_id:, attributes:, expected_latest_profile_id:, usage: nil)
    @usage = usage
    @employee = employee
    @actor = actor
    @profile_id = profile_id
    @attributes = attributes.to_h.symbolize_keys.slice(*PERMITTED_ATTRIBUTES)
    @expected_latest_profile_id = expected_latest_profile_id
  end

  def call!
    EmployeeWorkProfileChangeService.check_classification!(@attributes)

    ApplicationRecord.transaction do
      @employee.lock!
      raise Error, "Client configuration access required" unless StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @employee.company)
      EmployeeWorkProfileChangeService.check_expected_latest_profile!(@employee, @expected_latest_profile_id)

      profile = @employee.employee_work_profiles.lock.find_by(id: @profile_id.to_s.match?(/\A[1-9]\d*\z/) ? @profile_id.to_i : nil)
      raise Error, "This work profile could not be found" unless profile
      if profile.confirmed? && profile.overtime_status != "needs_review"
        raise Error, "This work profile is already confirmed"
      end
      if profile.ends_on.nil? && profile.pay_basis != @employee.employment_type
        raise Error, "The employee record now says #{@employee.employment_type}, so add a new profile instead"
      end
      usage = @usage || WorkProfileUsage.new(company: @employee.company, employee_ids: [ @employee.id ])
      if usage.used?(profile)
        raise Error, "Committed payroll or approved time already used this profile. Add a new profile instead"
      end

      before = profile.attributes.slice(*AUDITED_FIELDS)
      apply!(profile)
      profile.save!(context: profile.ends_on ? EmployeeWorkProfile::CONFIRM_ENDED : nil)
      Result.new(profile: profile, before: before, after: profile.attributes.slice(*AUDITED_FIELDS))
    end
  end

  private

  def apply!(profile)
    status = @attributes[:overtime_status].to_s
    salary = profile.pay_basis == "salary"
    profile.overtime_status = status
    profile.exemption_category = (@attributes[:exemption_category].presence if status == "exempt")
    profile.exemption_reason = (@attributes[:exemption_reason].presence if status == "exempt")
    profile.salary_covers_weekly_hours = (@attributes[:salary_covers_weekly_hours].presence if salary && status == "nonexempt")
    profile.salary_coverage_reason = (@attributes[:salary_coverage_reason].presence if salary && status == "nonexempt")
    profile.notes = @attributes[:notes] if @attributes.key?(:notes)
    profile.confirmation_status = "confirmed"
    profile.confirmed_by = @actor
    profile.confirmed_at = Time.current
  end
end
