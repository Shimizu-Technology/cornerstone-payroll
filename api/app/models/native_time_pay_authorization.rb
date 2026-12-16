# frozen_string_literal: true

# Dated ownership that lets a company pay reviewed native time through a
# payable run (p2.11). Kept as evidence: an authorization is revoked, never
# changed or deleted. No row means Payroll time stays preview-only.
class NativeTimePayAuthorization < ApplicationRecord
  belongs_to :company
  belongs_to :authorized_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true
  has_many :native_time_pay_applications, dependent: :restrict_with_error

  validates :starts_on, :authorized_at, presence: true
  validates :reason, length: { minimum: 10, maximum: 1000 }
  validate :ends_on_not_before_starts_on
  validate :company_eligible_for_native_pay, on: :create

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Payroll time pay authorizations are kept as evidence" }

  scope :active, -> { where(revoked_at: nil) }

  # The active authorization that covers every date in the range, if any.
  def self.covering(company_id, starts_on, ends_on, lock: nil)
    scope = active.where(company_id: company_id)
      .where("starts_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", starts_on, ends_on)
      .order(:id)
    scope = scope.lock(lock) if lock
    scope.first
  end

  def covers?(starts_on, ends_on)
    revoked_at.nil? && self.starts_on <= starts_on && (self.ends_on.nil? || self.ends_on >= ends_on)
  end

  private

  # Demo companies (live demo, non-practice-copy) stay eligible for rehearsal;
  # real companies must be active, operating on live payroll, non-practice-copy,
  # opted into Phone clock + Cutoff notices (Timekeeping::RealCompanyRollout),
  # and—when a TimekeepingPeriodOwnershipFence is deployed—on native_active.
  def company_eligible_for_native_pay
    return if company.nil?

    if company.practice_copy? || !company.active? || !company.operating? ||
        company.payroll_environment != "live" || company.test_workspace_archived_at.present?
      errors.add(:company, "must be an active operating company running live payroll")
      return
    end

    unless company.demo?
      unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
        errors.add(:company, "must have the phone clock turned on")
        return
      end

      unless Timekeeping::RealCompanyRollout.opted_in?(company)
        errors.add(:company, "must have cutoff notices turned on before Payroll time can pay workers")
        return
      end
    end

    if (problem = Timekeeping::NativePayApply.fence_problem(company, starts_on: starts_on))
      errors.add(:company, problem.last)
    end
  end

  def ends_on_not_before_starts_on
    return if ends_on.blank? || starts_on.blank? || ends_on >= starts_on

    errors.add(:ends_on, "must be on or after the start date")
  end
end
