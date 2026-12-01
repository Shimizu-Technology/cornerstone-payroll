# frozen_string_literal: true

class CompanyHrTaskOption < ApplicationRecord
  belongs_to :company

  validates :task_key, inclusion: { in: HrTaskCatalog::ENTRIES.keys }
  validates :owner_party, inclusion: { in: HrTaskCatalog::OWNER_PARTIES }, allow_nil: true
  validate :valid_items

  private

  def valid_items
    return if items.is_a?(Array) && items.size <= 20 &&
      items.all? { |item| item.is_a?(String) && item.strip.present? && item.length <= 120 }

    errors.add(:items, "must contain up to 20 items of 1 to 120 characters each")
  end
end
