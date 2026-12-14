# frozen_string_literal: true

# A W-2, 1099 or other income source (payer) on a Tax return (#972).
class TaxReturnIncomeSource < ApplicationRecord
  include TaxPracticeRecord

  SOURCE_TYPES = %w[
    w2 1099 1099_misc 1099_int 1099_div 1099_nec 1099_r 1099_ssa business rental investment retirement social_security other
  ].freeze

  belongs_to :tax_return

  before_validation :normalize_fields

  validates :payer_name, presence: true, length: { maximum: 200 }
  validates :source_type, inclusion: { in: SOURCE_TYPES }, allow_nil: true
  validates :notes, length: { maximum: 2_000 }
  validate { parent_in_same_organization(:tax_return) }

  scope :ordered, -> { order(:id) }

  private

  def normalize_fields
    self.payer_name = payer_name.to_s.squish.presence
    self.source_type = source_type.to_s.strip.downcase.presence
    self.notes = notes.to_s.strip.presence
  end
end
