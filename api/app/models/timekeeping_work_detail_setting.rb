# frozen_string_literal: true

# A company's required-details rule for practice work lines (p2.03). From
# required_from on, completed lines need a client and a category, and a task
# when task_required is on and the category has active tasks. Nothing is
# required while required_from is blank.
class TimekeepingWorkDetailSetting < ApplicationRecord
  belongs_to :company
  belongs_to :updated_by_user, class_name: "User", optional: true

  validates :version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }

  def applies_to?(work_date)
    required_from.present? && work_date.present? && work_date >= required_from
  end
end
