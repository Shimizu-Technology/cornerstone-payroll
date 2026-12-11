# frozen_string_literal: true

# A snapshot of one of Tax's saved exports (payroll-hours PDF, timesheet,
# CSVs) with Tax's checksum and the entries it covered. Append-only: when
# Tax later marks it stale, that arrives as a new snapshot and the original
# stays.
class TimekeepingHistoryExport < ApplicationRecord
  belongs_to :company
  belongs_to :import, class_name: "TimekeepingHistoryImport"

  def readonly?
    persisted? || super
  end
end
