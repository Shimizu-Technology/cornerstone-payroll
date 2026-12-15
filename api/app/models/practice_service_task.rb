# frozen_string_literal: true

# A task within a practice service type (#971).
class PracticeServiceTask < ApplicationRecord
  include TaxPracticeRecord

  belongs_to :practice_service_type

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :name, uniqueness: { scope: :practice_service_type_id, case_sensitive: false }
  validates :description, length: { maximum: 2_000 }
  validates :position, numericality: { only_integer: true, in: 0..10_000 }
  validate { parent_in_same_organization(:practice_service_type) }

  scope :active, -> { where(is_active: true) }
  scope :ordered, -> { order(:position, Arel.sql("lower(practice_service_tasks.name)"), :id) }

  private

  def normalize_fields
    self.name = name.to_s.squish.presence
    self.description = description.to_s.strip.presence
  end
end
