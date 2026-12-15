# frozen_string_literal: true

# A Tax practice record a historical entry was linked to: the tax return it
# was logged against, or the operations task that linked it. Payroll never
# moves the practice record; it keeps the reference so it opens in Tax.
# Append-only.
class TimekeepingHistoryPracticeReference < ApplicationRecord
  KINDS = %w[tax_return operation_task].freeze

  belongs_to :company
  belongs_to :import, class_name: "TimekeepingHistoryImport"

  validates :kind, inclusion: { in: KINDS }

  def readonly?
    persisted? || super
  end
end
