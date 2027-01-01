# frozen_string_literal: true

# Confirms an existing work profile where it stands, keeping its start date:
# for a profile that still needs confirmation or an overtime review and
# can't be fixed by a later replacement, such as a profile copied at go-live
# that starts on the cutover day.
#
# Only the overtime decision and the fields it needs change: overtime
# status, the exemption category and basis, or a nonexempt salary's covered
# hours and their basis, or how overtime uses two hourly rates. Pay type, hours, schedule and timekeeping method
# stay as they are; changing those takes a replacement profile.
#
# Why in place rather than a same-date replacement: a worker can have only
# one profile per start date (idx_employee_work_profiles_effective), so a
# replacement on the same date would need a migration. Rewriting in place is
# refused once committed payroll or an approved shift review relied on the
# profile (WorkProfileUsage); those dates need a replacement instead.
#
# Against payroll commit: commit holds the organization (FOR SHARE) and the
# company row (FOR UPDATE) until its status change commits
# (PayPeriodLifecycleService#with_financial_pay_period_lock). Confirmation
# takes the same organization lock and a share lock on the company row, in
# that order and before any employee row, so the usage read waits for an
# in-flight commit and a commit can't start once the read has run.
#
# The audit keeps note text out: accountants read audit history but not
# restricted lifecycle notes, so the audit only says whether notes changed.
class EmployeeWorkProfileConfirmation
  Error = EmployeeWorkProfileChangeService::Error
  StaleProfile = EmployeeWorkProfileChangeService::StaleProfile

  PERMITTED_ATTRIBUTES = %i[
    overtime_status mixed_rate_pay_basis exemption_category exemption_reason salary_covers_weekly_hours salary_coverage_reason notes
  ].freeze
  AUDITED_FIELDS = %w[
    confirmation_status confirmed_by_id confirmed_at overtime_status mixed_rate_pay_basis exemption_category exemption_reason
    salary_covers_weekly_hours salary_coverage_reason
  ].freeze

  Result = Data.define(:profile, :before, :after, :notes_changed) do
    def changed_fields
      fields = after.keys.reject { |key| before[key] == after[key] }
      (notes_changed ? fields + [ "notes" ] : fields).sort
    end
  end

  # The payroll commit lock order, held to the end of the caller's
  # transaction. Call it before locking any employee row.
  def self.lock_against_payroll_commit!(company)
    OrganizationLock.lock_all!([ company.organization_id ], mode: "FOR SHARE", return_records: false) if company.organization_id
    Company.lock("FOR SHARE").find(company.id)
  end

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
      self.class.lock_against_payroll_commit!(@employee.company)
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
      if (use = usage.use_of(profile))
        raise Error, WorkProfileUsage.refusal(use)
      end

      EmployeeWorkProfileChangeService.check_mixed_rate_pay_basis!(@attributes[:mixed_rate_pay_basis], pay_basis: profile.pay_basis,
        overtime_status: @attributes[:overtime_status])

      before = profile.attributes.slice(*AUDITED_FIELDS)
      notes_before = profile.notes
      apply!(profile)
      profile.save!(context: profile.ends_on ? EmployeeWorkProfile::CONFIRM_ENDED : nil)
      Result.new(profile: profile, before: before, after: profile.attributes.slice(*AUDITED_FIELDS),
        notes_changed: profile.notes != notes_before)
    end
  end

  private

  def apply!(profile)
    status = @attributes[:overtime_status].to_s
    salary = profile.pay_basis == "salary"
    profile.overtime_status = status
    profile.mixed_rate_pay_basis = @attributes[:mixed_rate_pay_basis] if @attributes.key?(:mixed_rate_pay_basis)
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
