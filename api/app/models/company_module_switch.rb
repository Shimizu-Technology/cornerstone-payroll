# frozen_string_literal: true

class CompanyModuleSwitch < ApplicationRecord
  belongs_to :company
  belongs_to :turned_on_by, class_name: "User"
  belongs_to :turned_off_by, class_name: "User", optional: true

  validates :key, inclusion: { in: ModuleSwitch::KEYS }
  validates :turned_on_at, presence: true

  after_create_commit :enqueue_hr_catch_up, if: -> { catch_up_from? && ([ HrTaskSources::KEY ] + HrComplianceTasks::KEYS).include?(key) }

  scope :open, -> { where(turned_off_at: nil) }

  def open?
    turned_off_at.nil?
  end

  private

  def enqueue_hr_catch_up
    HrTaskSources.enqueue_catch_up(self)
  end
end
