# frozen_string_literal: true

# One revision of a weekly certified payroll report (docs/certified-payroll/
# BUILD_PLAN.md CP-1.5, SPEC.md §4.4 item 12): a project's workweek, numbered
# with the project's payroll sequence number. Its rows and All Work figures
# live in calculation_snapshot, built by CertifiedPayroll::ReportBuilder from
# committed frozen certified lines. Written only through
# CertifiedPayroll::Reports; CertifiedPayrollReportGuards keeps identity fixed,
# lets figures change only on drafts and refuses every delete.
class CertifiedPayrollReport < ApplicationRecord
  STATUSES = %w[draft ready_for_signature signed submitted superseded].freeze
  LIVE_STATUSES = (STATUSES - %w[superseded]).freeze

  belongs_to :company
  belongs_to :project, class_name: "CertifiedPayrollProject"
  belongs_to :pay_period, optional: true
  belongs_to :supersedes_report, class_name: "CertifiedPayrollReport", optional: true
  # Set on a late report: the later week's report it was numbered after (CertifiedPayroll::Reports.weeks).
  belongs_to :late_after_report, class_name: "CertifiedPayrollReport", optional: true
  belongs_to :built_by, class_name: "User", foreign_key: :built_by_user_id
  belongs_to :ready_by, class_name: "User", foreign_key: :ready_by_user_id, optional: true
  belongs_to :created_by, class_name: "User", foreign_key: :created_by_user_id

  validates :status, inclusion: { in: STATUSES }
  validates :payroll_sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :revision_number, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  before_destroy { throw :abort }

  scope :live, -> { where.not(status: "superseded") }
  scope :in_number_order, -> { order(:payroll_sequence_number, :revision_number) }

  def live?
    status != "superseded"
  end

  def draft?
    status == "draft"
  end

  def label
    base = "##{payroll_sequence_number}"
    revision_number.positive? ? "#{base} (Revision #{revision_number})" : base
  end

  # Changes with every write: a digest of the fields an action can change and
  # the microsecond updated_at, so two writes in one clock tick still differ.
  # The page sends it back with an action so the server acts only on the
  # report the operator saw.
  def version
    Digest::SHA256.hexdigest([ status, final_report, snapshot_sha256, built_at&.utc&.iso8601(6), ready_at&.utc&.iso8601(6),
      updated_at&.utc&.iso8601(6) ].join("|"))[0, 32]
  end
end
