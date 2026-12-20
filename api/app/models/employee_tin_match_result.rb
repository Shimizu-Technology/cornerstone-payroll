# frozen_string_literal: true

# One IRS TIN Matching result that staff recorded for a worker's name and
# taxpayer ID (onboarding spec v5 §8.1). Never holds a TIN or a name: only the
# keyed TIN fingerprint and its key version and a keyed hash of the name. Rows
# are append-only (EmployeeTinMatchResultGuards); TinMatchStatus reads the
# newest one for the worker's current name and TIN.
class EmployeeTinMatchResult < ApplicationRecord
  RESULTS = %w[match mismatch].freeze
  SOURCES = %w[irs_interactive irs_bulk irs_notice].freeze
  TIN_TYPES = %w[ssn itin ein].freeze
  HEX64 = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :employee
  belongs_to :recorded_by_user, class_name: "User"

  validates :result, inclusion: { in: RESULTS }
  validates :source, inclusion: { in: SOURCES }
  validates :tin_type, inclusion: { in: TIN_TYPES }
  validates :tin_fingerprint, :name_hash, format: { with: HEX64 }
  validates :tin_fingerprint_key_version, numericality: { only_integer: true, greater_than: 0 }
  validates :checked_on, presence: true
  validate :employee_in_company

  def readonly?
    persisted? || super
  end

  private

  def employee_in_company
    errors.add(:employee, "must belong to the same company") if employee && employee.company_id != company_id
  end
end
