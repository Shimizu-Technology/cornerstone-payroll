# frozen_string_literal: true

# A person a company designates to sign its weekly certified payrolls'
# Statement of Compliance (docs/certified-payroll/BUILD_PLAN.md CP-1.7, SPEC.md
# §2 item 2 and §6 item 2). The title, phone and email print on the WH-347.
# Written only through CertifiedPayroll::CertifyingOfficials; a designation is
# revoked, never deleted or edited (CertifiedPayrollSignatureGuards).
class CertifiedPayrollCertifyingOfficial < ApplicationRecord
  EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  PHONE = /\A[0-9()+\-. ]{7,40}\z/

  belongs_to :company
  belongs_to :user
  belongs_to :designated_by, class_name: "User", foreign_key: :designated_by_user_id
  belongs_to :revoked_by, class_name: "User", foreign_key: :revoked_by_user_id, optional: true

  # Contact details print on signed forms; keep them out of logs and inspect output.
  self.filter_attributes += [ :phone, :email ]

  validates :title, presence: true, length: { maximum: 120 }
  validates :phone, presence: true, length: { maximum: 40 }, format: { with: PHONE, allow_blank: true }
  validates :email, presence: true, length: { maximum: 255 }, format: { with: EMAIL, allow_blank: true }
  validate :phone_has_ten_digits

  before_destroy { throw :abort }

  scope :active, -> { where(revoked_at: nil) }

  def active?
    revoked_at.nil?
  end

  def name
    user&.name
  end

  private

  def phone_has_ten_digits
    return if phone.blank?

    errors.add(:phone, "must have at least 10 digits") if phone.gsub(/\D/, "").length < 10
  end
end
