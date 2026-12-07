# frozen_string_literal: true

# A saved staff hours export (p2.05): the exact bytes a reviewer downloaded,
# their SHA-256, the period and scope, the totals it showed and the
# fingerprint of the time it was made from. Append-only (database trigger).
class TimekeepingHoursReportExport < ApplicationRecord
  KINDS = %w[payroll_hours_pdf timesheet_pdf detail_csv summary_csv].freeze
  KIND_LABELS = {
    "payroll_hours_pdf" => "Payroll-hours PDF",
    "timesheet_pdf" => "Timesheet PDF",
    "detail_csv" => "Detailed CSV",
    "summary_csv" => "Summary CSV"
  }.freeze

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"

  validates :export_kind, inclusion: { in: KINDS }
  validates :reference, :period_start, :period_end, :period_source, :readiness, :content_sha256, :source_fingerprint,
    :file_name, :content_type, :content, presence: true

  # Every column but the bytes, for lists that never send the file.
  scope :without_content, -> { select(column_names - [ "content" ]) }

  def readonly?
    persisted? || super
  end

  def kind_label
    KIND_LABELS.fetch(export_kind)
  end

  def covers?(date)
    date.between?(period_start, period_end)
  end
end
