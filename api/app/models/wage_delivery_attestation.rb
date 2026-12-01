# frozen_string_literal: true

class WageDeliveryAttestation < ApplicationRecord
  BASES = %w[signed_receipts client_confirmation bank_statement other].freeze

  belongs_to :company
  belongs_to :pay_period
  belongs_to :attested_by, class_name: "User"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :superseded_by, class_name: "WageDeliveryAttestation", optional: true

  scope :current, -> { where(superseded_by_id: nil) }

  validates :delivered_on, presence: true
  validates :basis, inclusion: { in: BASES }
  validate :preserve_evidence, on: :update
  before_destroy { throw :abort }

  private

  def preserve_evidence
    return if changes_to_save.keys.without("updated_at") == [ "superseded_by_id" ] &&
      superseded_by_id_in_database.nil? && superseded_by_id.present?

    errors.add(:base, "Wage delivery evidence can only be superseded")
  end
end
