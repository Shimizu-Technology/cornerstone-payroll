# frozen_string_literal: true

# One duration-only line of a work log revision: minutes, the client,
# category and task it went to (names and Tax ids kept as recorded), an
# optional month, quarter or year service period and comments. Append-only.
class TimekeepingWorkLine < ApplicationRecord
  PERIOD_TYPES = %w[month quarter year].freeze

  belongs_to :company
  belongs_to :work_log, class_name: "TimekeepingWorkLog"
  belongs_to :revision, class_name: "TimekeepingWorkLogRevision"
  belongs_to :client_choice, class_name: "TimekeepingPracticeChoice", optional: true
  belongs_to :category_choice, class_name: "TimekeepingPracticeChoice", optional: true
  belongs_to :task_choice, class_name: "TimekeepingPracticeChoice", optional: true

  validates :minutes, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 1440 }
  validates :period_type, inclusion: { in: PERIOD_TYPES }, allow_nil: true

  def readonly?
    persisted? || super
  end
end
