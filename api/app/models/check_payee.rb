# frozen_string_literal: true

# A company's saved "Payable to" name for standalone payments (Checks &
# payments Phase D). The create form copies the name into the payment's own
# payable_to, so renaming or deactivating a saved payee never changes a past
# payment. No address lines: nothing prints them.
class CheckPayee < ApplicationRecord
  belongs_to :company
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :updated_by_user, class_name: "User", optional: true
  # Templates are saved on their own, never through their payee.
  has_many :templates, class_name: "CheckPaymentTemplate", inverse_of: :check_payee, dependent: :restrict_with_error, validate: false

  # Case and runs of whitespace don't make a different payee.
  def self.name_key(name)
    name.to_s.squish.downcase
  end

  normalizes :name, with: ->(name) { name.to_s.squish }
  normalizes :default_check_type, with: ->(type) { type.to_s.strip.presence }

  validates :name, presence: true, length: { maximum: 255 }
  validates :default_check_type, inclusion: { in: NonEmployeeCheck::CHECK_TYPES }, allow_nil: true
  validate :name_unique_in_company

  scope :active, -> { where(active: true) }
  scope :named, ->(name) { where("lower(name) = ?", name_key(name)) }
  scope :ordered, -> { order(Arel.sql("lower(name)"), :id) }

  private

  def name_unique_in_company
    return if name.blank? || company_id.blank?

    others = self.class.where(company_id: company_id).named(name)
    others = others.where.not(id: id) if persisted?
    return unless (other = others.first)

    message = other.active? ? "is already a saved payee" : "belongs to a deactivated saved payee; reactivate it instead"
    errors.add(:name, message)
  end
end
