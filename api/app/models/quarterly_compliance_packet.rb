# frozen_string_literal: true

class QuarterlyCompliancePacket < ApplicationRecord
  STATUSES = %w[not_started in_progress needs_review ready_to_file filed paid filed_and_paid not_required exception].freeze
  MONTHS_BY_QUARTER = QuarterlyCompliancePacketBuilder::MONTHS_BY_QUARTER
  TASK_TYPES = %w[form_500 w1 swica federal_941 schedule_b].freeze
  TASK_FILING_TYPES = {
    "form_500" => "form_500_payment",
    "w1" => "w1",
    "swica" => "swica",
    "federal_941" => "federal_941"
  }.freeze

  belongs_to :company
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :quarterly_compliance_tasks, dependent: :destroy

  validates :year, numericality: { only_integer: true, greater_than: 2000 }
  validates :quarter, inclusion: { in: 1..4 }
  validates :status, inclusion: { in: STATUSES }
  validates :company_id, uniqueness: { scope: [ :year, :quarter ] }

  before_validation :set_due_dates, on: :create

  def self.find_or_create_for!(company:, year:, quarter:, user: nil)
    normalized_year = year.to_i
    normalized_quarter = quarter.to_i
    packet = create_with(assigned_to: user&.staff_member? ? user : nil)
      .find_or_create_by!(company: company, year: normalized_year, quarter: normalized_quarter)
    packet.ensure_default_tasks!
    packet
  rescue ActiveRecord::RecordNotUnique
    packet = find_by!(company: company, year: normalized_year, quarter: normalized_quarter)
    packet.ensure_default_tasks!
    packet
  end

  def ensure_default_tasks!
    TASK_TYPES.each do |task_type|
      create_default_task!(task_type)
    end
  end

  def create_default_task!(task_type)
    quarterly_compliance_tasks.create_with(
      status: "not_started",
      due_date: QuarterlyFilingDeadline.weekday(official_due_date),
      internal_target_date: internal_target_date,
      assigned_to: assigned_to
    ).find_or_create_by!(task_type: task_type)
  rescue ActiveRecord::RecordNotUnique
    quarterly_compliance_tasks.find_by!(task_type: task_type)
  end

  def workflow_payload
    filings_by_type = PayrollFilingRecord.preferred_originals_by(
      PayrollFilingRecord.where(
        company_id: company_id,
        tax_year: year,
        quarter: quarter,
        filing_type: TASK_FILING_TYPES.values
      ).originals.to_a,
      &:filing_type
    )
    {
      id: id,
      status: status,
      assigned_to: assigned_to&.name,
      reviewed_by: reviewed_by&.name,
      reviewed_at: reviewed_at&.iso8601,
      notes: notes,
      tasks: quarterly_compliance_tasks.order(:id).map do |task|
        filing_type = TASK_FILING_TYPES[task.task_type]
        filing = filing_type ? filings_by_type[filing_type] : nil
        task.workflow_payload.merge(filing_status: filing&.status)
      end
    }
  end

  private

  def set_due_dates
    months = MONTHS_BY_QUARTER.fetch(quarter)
    quarter_end = Date.new(year, months.last, -1)
    self.official_due_date ||= QuarterlyFilingDeadline.weekday(QuarterlyFilingDeadline.nominal(year, quarter))
    self.internal_target_date ||= QuarterlyFilingDeadline.weekday(quarter_end + 7.days)
  end
end
