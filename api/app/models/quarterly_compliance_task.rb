# frozen_string_literal: true

class QuarterlyComplianceTask < ApplicationRecord
  PREPARATION_STATUSES = %w[not_started in_progress needs_review ready_to_file not_required exception].freeze
  STATUSES = %w[not_started in_progress needs_review ready_to_file filed paid filed_and_paid not_required exception].freeze
  TASK_TYPES = QuarterlyCompliancePacket::TASK_TYPES

  belongs_to :quarterly_compliance_packet
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true

  validates :task_type, inclusion: { in: TASK_TYPES }
  validates :status, inclusion: { in: STATUSES }
  validates :task_type, uniqueness: { scope: :quarterly_compliance_packet_id }
  validates :payment_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  before_validation :infer_status_from_dates

  def workflow_payload
    {
      id: id,
      task_type: task_type,
      title: title,
      status: status,
      due_date: displayed_due_date&.iso8601,
      internal_target_date: displayed_internal_target_date&.iso8601,
      assigned_to: assigned_to&.name,
      reviewed_by: reviewed_by&.name,
      reviewed_at: reviewed_at&.iso8601,
      filed_at: filed_at&.iso8601,
      paid_at: paid_at&.iso8601,
      payment_amount: payment_amount&.to_f,
      filing_confirmation_number: filing_confirmation_number,
      payment_confirmation_number: payment_confirmation_number,
      proof_attached: proof_attached,
      notes: notes,
      data: data
    }
  end

  def federal_preparation_error(preparation)
    return "Confirm the annual federal deposit schedule before marking this filing ready" unless preparation[:confirmed]
    return "Review the Form 941 line 12 amount before marking this filing ready" unless preparation[:line16_box]
    if task_type == "schedule_b" && preparation[:line16_box] != 3
      return "Schedule B is required only for Form 941 line 16 box 3"
    end
    if task_type == "federal_941" && quarterly_compliance_packet.quarter == 4
      return "Record the signed Form 941 reconciliation worksheet reference and notes" unless notes.present?
    elsif preparation[:line16_box] != 1 && !preparation[:liability_ties_out] &&
        quarterly_compliance_packet.quarter != 4
      return "Reconcile the wage-paid liabilities to Form 941 line 12"
    end
    nil
  end

  def title
    {
      "form_500" => "Form 500 deposits",
      "w1" => "Guam W-1 quarterly return",
      "swica" => "SWICA / SW-2 wage report",
      "federal_941" => "Federal Form 941",
      "schedule_b" => "Schedule B liability schedule"
    }.fetch(task_type, task_type.humanize)
  end

  private

  def displayed_due_date
    packet = quarterly_compliance_packet
    if due_date == QuarterlyFilingDeadline.nominal(packet.year, packet.quarter)
      QuarterlyFilingDeadline.weekday(due_date)
    else
      due_date
    end
  end

  def displayed_internal_target_date
    packet = quarterly_compliance_packet
    nominal = Date.new(packet.year, packet.quarter * 3, -1) + 7
    internal_target_date == nominal ? QuarterlyFilingDeadline.weekday(nominal) : internal_target_date
  end

  def infer_status_from_dates
    return unless will_save_change_to_filed_at? || will_save_change_to_paid_at?

    self.status = "filed_and_paid" if filed_at.present? && paid_at.present? && status.in?(%w[not_started in_progress needs_review ready_to_file filed paid])
    self.status = "filed" if filed_at.present? && paid_at.blank? && status.in?(%w[not_started in_progress needs_review ready_to_file filed_and_paid])
    self.status = "paid" if paid_at.present? && filed_at.blank? && status.in?(%w[not_started in_progress needs_review ready_to_file filed_and_paid])
    self.status = "ready_to_file" if filed_at.blank? && paid_at.blank? && status.in?(%w[filed paid filed_and_paid])
  end
end
