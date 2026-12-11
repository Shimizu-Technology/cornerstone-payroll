# frozen_string_literal: true

# The client, category and task a clock-in was recorded under. Append-only
# (database trigger) and self-contained: it stores the names and Tax ids used
# at the time, so a later rename, archive or merge in Tax never changes what
# this work was attributed to.
class TimekeepingWorkAttribution < ApplicationRecord
  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :punch, class_name: "TimekeepingPunch"
  belongs_to :client_choice, class_name: "TimekeepingPracticeChoice"
  belongs_to :category_choice, class_name: "TimekeepingPracticeChoice", optional: true
  belongs_to :task_choice, class_name: "TimekeepingPracticeChoice", optional: true

  validates :client_name_snapshot, :catalog_revision, :recorded_at, :work_date, presence: true
  validate :choices_match_kinds_and_tenant

  def readonly?
    persisted? || super
  end

  private

  def choices_match_kinds_and_tenant
    [ [ client_choice, "client" ], [ category_choice, "category" ], [ task_choice, "task" ] ].each do |choice, kind|
      next unless choice
      errors.add(:base, "#{kind} choice must be a #{kind}") if choice.kind != kind
      errors.add(:base, "#{kind} choice must belong to the same company") if choice.company_id != company_id
    end
  end
end
