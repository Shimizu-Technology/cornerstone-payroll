# frozen_string_literal: true

# One service in the organization's Tax Practice catalog (#971), managed by
# Tax admins. On a demo organization (and, after the native timekeeping
# switchover, a live one) TaxServiceCatalogSync copies the catalog's names,
# never client data, into the primary company's timekeeping work categories.
class PracticeServiceType < ApplicationRecord
  include TaxPracticeRecord

  has_many :tasks, class_name: "PracticeServiceTask", dependent: :restrict_with_error
  has_many :client_service_types, class_name: "TaxClientServiceType", dependent: :restrict_with_error

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :name, uniqueness: { scope: :organization_id, case_sensitive: false }
  validates :description, length: { maximum: 2_000 }
  validates :color, format: { with: /\A#\h{6}\z/ }, allow_nil: true
  validates :position, numericality: { only_integer: true, in: 0..10_000 }

  scope :active, -> { where(is_active: true) }
  scope :ordered, -> { order(:position, Arel.sql("lower(practice_service_types.name)"), :id) }

  private

  def normalize_fields
    self.name = name.to_s.squish.presence
    self.description = description.to_s.strip.presence
    self.color = color.to_s.strip.presence
  end
end
