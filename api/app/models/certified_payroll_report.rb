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
  # The Statement of Compliance signature (CP-1.7): one per report, given while it is ready for signature.
  has_one :signature, class_name: "CertifiedPayrollSignature", foreign_key: :certified_payroll_report_id, inverse_of: :report

  validates :status, inclusion: { in: STATUSES }
  validates :payroll_sequence_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :revision_number, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :frozen_once_signed

  before_destroy { throw :abort }

  scope :live, -> { where.not(status: "superseded") }
  scope :in_number_order, -> { order(:payroll_sequence_number, :revision_number) }

  # Mirrors CertifiedPayrollReportGuards::CONTENT_COLUMNS and IDENTITY_COLUMNS.
  FROZEN_COLUMNS = %w[
    company_id project_id payroll_sequence_number revision_number revision_reason supersedes_report_id late_after_report_id
    week_starting_on week_ending_on created_by_user_id pay_period_id source_pay_period_ids no_work_performed final_report
    wd_references_snapshot calculation_snapshot snapshot_sha256 built_at built_by_user_id ready_at ready_by_user_id
  ].freeze
  SIGNED_STATUSES = %w[signed submitted].freeze

  def signed?
    SIGNED_STATUSES.include?(status)
  end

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

  private

  # A signed report (and anything after it) never changes what it says: a
  # change is a new revision (CP-1.7). The database guard refuses it too.
  def frozen_once_signed
    return if new_record?
    return unless %w[signed submitted superseded].include?(status_in_database)
    return unless (changed & FROZEN_COLUMNS).any?

    errors.add(:base, "A signed report can't be changed. Build a revision instead.")
  end
end
