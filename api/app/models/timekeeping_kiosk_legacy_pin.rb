# frozen_string_literal: true

# One worker's AIRE kiosk PIN, waiting to move to Payroll (see
# Timekeeping::KioskLegacyPins). The digest and lookup hash are never shown,
# logged or serialized: inspect and as_json leave them out.
class TimekeepingKioskLegacyPin < ApplicationRecord
  SOURCES = %w[aire_services].freeze
  # bcrypt with a cost of 4 to 15 (AIRE uses Rails' default, 12).
  DIGEST_PATTERN = %r{\A\$2[aby]\$(?:0[4-9]|1[0-5])\$[./A-Za-z0-9]{53}\z}
  LOOKUP_PATTERN = /\A[0-9a-f]{64}\z/
  SECRET_ATTRIBUTES = %w[pin_digest lookup_hash].freeze

  self.filter_attributes += SECRET_ATTRIBUTES.map(&:to_sym)

  belongs_to :company
  belongs_to :employee
  belongs_to :imported_by_user, class_name: "User"

  scope :unexpired, ->(now = Time.current) { where(arel_table[:expires_at].gt(now)) }

  validates :source, inclusion: { in: SOURCES }
  validates :source_user_id, presence: true, length: { maximum: 64 }
  validates :pin_digest, format: { with: DIGEST_PATTERN }
  validates :lookup_hash, format: { with: LOOKUP_PATTERN }
  validates :expires_at, presence: true
  validate :employee_in_company

  def serializable_hash(options = nil)
    options = (options || {}).dup
    options[:except] = Array(options[:except]).map(&:to_s) | SECRET_ATTRIBUTES
    super
  end

  private

  def employee_in_company
    return unless employee && company_id && employee.company_id != company_id

    errors.add(:employee, "must belong to the same company")
  end
end
