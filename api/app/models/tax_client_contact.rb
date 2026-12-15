# frozen_string_literal: true

# A person to reach about a tax client (#971). A client has at most one
# primary contact; idx_tax_client_contacts_one_primary enforces it in SQL.
class TaxClientContact < ApplicationRecord
  include TaxPracticeRecord

  belongs_to :tax_client

  before_validation :normalize_fields

  validates :first_name, :last_name, presence: true, length: { maximum: 100 }
  validates :email, length: { maximum: 320 }, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_nil: true
  validates :phone, length: { maximum: 200 }
  validates :role, length: { maximum: 100 }
  validate { parent_in_same_organization(:tax_client) }

  scope :ordered, -> { order(is_primary: :desc, id: :asc) }

  private

  def normalize_fields
    %i[first_name last_name phone role].each { |field| self[field] = self[field].to_s.strip.presence }
    self.email = email.to_s.strip.downcase.presence
  end
end
