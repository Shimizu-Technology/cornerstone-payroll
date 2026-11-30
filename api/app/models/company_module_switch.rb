# frozen_string_literal: true

class CompanyModuleSwitch < ApplicationRecord
  belongs_to :company
  belongs_to :turned_on_by, class_name: "User"
  belongs_to :turned_off_by, class_name: "User", optional: true

  validates :key, inclusion: { in: ModuleSwitch::KEYS }
  validates :turned_on_at, presence: true

  scope :open, -> { where(turned_off_at: nil) }

  def open?
    turned_off_at.nil?
  end
end
