# frozen_string_literal: true

class EmployeeDeduction < ApplicationRecord
  include CompanyFromParent
  belongs_to :employee
  inherit_company_from :employee
  belongs_to :deduction_type

  validates :amount, presence: true, numericality: { greater_than_or_equal_to: 0 }
  validates :deduction_type_id, uniqueness: { scope: :employee_id }

  validate :supported_pretax_assignment

  scope :active, -> { where(active: true) }

  delegate :name, :category, :pre_tax?, :post_tax?, to: :deduction_type

  # Calculate the actual deduction amount for a given gross pay
  def calculate_amount(gross_pay)
    if is_percentage?
      (gross_pay * (amount / 100.0)).round(2)
    else
      amount
    end
  end

  private

  def supported_pretax_assignment
    return unless active? && deduction_type&.section_125?
    return unless new_record? || will_save_change_to_active? || will_save_change_to_deduction_type_id?

    errors.add(:base, Section125Configuration::MESSAGE)
  end
end
