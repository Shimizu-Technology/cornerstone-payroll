# frozen_string_literal: true

# Append-only evidence that an approval or commit saw an exact payable
# revision and the native time across the spanning workweek. Commit and
# payment release compare the current evidence with the latest seal. A
# release confirmation (W-F) is an Organization Admin's statement, after
# commit, of which native time was already paid and which is still owed. It is
# never proof of what commit saw.
class PayrollSourceSeal < ApplicationRecord
  CONFIRMATION_STAGE = "release_confirmation"
  STAGES = (%w[staff_approval client_approval commit] + [ CONFIRMATION_STAGE ]).freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  IDEMPOTENCY_KEY_PATTERN = /\A[A-Za-z0-9_:\-]{8,128}\z/

  belongs_to :company
  belongs_to :pay_period
  belongs_to :payroll_review_package, optional: true
  belongs_to :sealed_by, class_name: "User", optional: true
  has_many :late_correction_dispositions, class_name: "PayrollLateCorrectionDisposition", dependent: :restrict_with_error

  scope :pre_v4_commit, -> { where(stage: "commit").where("evidence ->> 'version' IN (?)", %w[1 2 3]) }

  validates :stage, inclusion: { in: STAGES }
  validates :payable_revision_digest, :source_digest, format: { with: DIGEST_PATTERN }
  validates :native_manifest_digest, format: { with: DIGEST_PATTERN }, allow_nil: true
  validates :spanning_started_on, :spanning_ended_on, :material_ended_on, :sealed_at, presence: true
  validate :review_package_matches_stage
  validate :confirmation_fields_match_stage
  validate :tenant_relations_match

  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Payroll source seals are append-only" }

  def readonly?
    persisted?
  end

  def entries
    Array(evidence["entries"])
  end

  def release_confirmation?
    stage == CONFIRMATION_STAGE
  end

  private

  def review_package_matches_stage
    return if (stage == "client_approval") == payroll_review_package_id.present?

    errors.add(:payroll_review_package, "is required for client approval only")
  end

  def confirmation_fields_match_stage
    fields = [ confirmation_reason, idempotency_key, request_fingerprint ]
    unless release_confirmation?
      errors.add(:stage, "has no confirmation fields") if fields.any?(&:present?)
      return
    end

    errors.add(:confirmation_reason, "must be 10 to 1,000 characters") unless confirmation_reason.to_s.strip.length.between?(10, 1000)
    errors.add(:idempotency_key, "is invalid") unless IDEMPOTENCY_KEY_PATTERN.match?(idempotency_key.to_s)
    errors.add(:request_fingerprint, "is invalid") unless DIGEST_PATTERN.match?(request_fingerprint.to_s)
  end

  def tenant_relations_match
    errors.add(:pay_period, "must belong to the same company") if pay_period && pay_period.company_id != company_id
    return unless payroll_review_package

    unless payroll_review_package.company_id == company_id && payroll_review_package.pay_period_id == pay_period_id
      errors.add(:payroll_review_package, "must belong to the same pay period")
    end
  end
end
