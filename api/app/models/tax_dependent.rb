# frozen_string_literal: true

# A tax client's dependent (#971). Date of birth is Active Record encrypted
# and masked in staff API responses like the client's own.
class TaxDependent < ApplicationRecord
  include TaxPracticeRecord

  encrypts :date_of_birth

  belongs_to :tax_client

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 200 }
  validates :relationship, length: { maximum: 100 }
  validates :months_lived_with_client, numericality: { only_integer: true, in: 0..12 }, allow_nil: true
  validate { birth_date_valid(:date_of_birth) }
  validate { parent_in_same_organization(:tax_client) }

  scope :ordered, -> { order(:id) }

  private

  def normalize_fields
    self.name = name.to_s.strip.presence
    self.relationship = relationship.to_s.strip.presence
    self.date_of_birth = normalized_birth_date(date_of_birth)
  end
end
