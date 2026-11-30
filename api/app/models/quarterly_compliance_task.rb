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

  FEDERAL_WORKSHEET_FIELDS = %w[worksheet_reference final_line12 line13_deposits reconciles_to_line12].freeze
  MONEY_AMOUNT = /\A\d{1,10}(?:\.\d{1,2})?\z/

  validate :validate_federal_worksheet, if: -> { task_type == "federal_941" }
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

  def self.reconciled_worksheet?(data)
    data["worksheet_reference"].is_a?(String) && data["worksheet_reference"].strip.present? &&
      %w[final_line12 line13_deposits].all? { |key| MONEY_AMOUNT.match?(data[key].to_s) } &&
      data["reconciles_to_line12"] == true
  end

  def federal_preparation_error(preparation)
    return "Confirm the annual federal deposit schedule before marking this filing ready" unless preparation[:confirmed]
    if preparation[:prior_quarter_line12_required]
      return "Prior quarter may qualify for box 1 — enter the filed prior-quarter line 12"
    end
    if preparation[:negative_deposit_period_needs_review] || preparation[:prior_year_trigger_needs_review]
      return "Review the recorded liabilities and prior-year evidence for a $100,000 next-day obligation"
    end
    return "Review the Form 941 line 12 amount before marking this filing ready" unless preparation[:line16_box]
    if preparation[:unallocated_reduction].to_d.positive? && !preparation[:worksheet_reconciled]
      return "Review the unallocated federal liability reduction with the signed worksheet"
    end
    if task_type == "schedule_b" && preparation[:line16_box] != 3
      return "Schedule B is required only for Form 941 line 16 box 3"
    end
    if task_type == "federal_941" && quarterly_compliance_packet.quarter == 4 && !preparation[:worksheet_reconciled]
      return "Enter the signed worksheet reference, final line 12, line 13 deposits and line 12 reconciliation confirmation"
    end
    if preparation[:line16_box] != 1 && !preparation[:liability_ties_out] && !preparation[:worksheet_reconciled]
      return "Reconcile the wage-paid liabilities to Form 941 line 12"
    end
    nil
  end

  def federal_preparation_current?(preparation)
    data["reviewed_preparation"] == federal_review_snapshot(preparation)
  end

  def federal_review_snapshot(preparation)
    preparation.slice(:line16_box, :final_line12, :worksheet_reconciled, :worksheet_fingerprint, :determination_version,
      :next_day_trigger_on, :prior_year_carry_forward_on, :suggested_schedule, :liability_ties_out,
      :daily_liabilities, :monthly_liabilities, :unallocated_reduction).as_json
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

  def validate_federal_worksheet
    %w[final_line12 line13_deposits].each do |key|
      next if data[key].blank? || MONEY_AMOUNT.match?(data[key].to_s)

      errors.add(:data, "#{key.humanize} must be a nonnegative dollar amount with at most two decimal places")
    end
    if data["worksheet_reference"].present? &&
        (!data["worksheet_reference"].is_a?(String) || data["worksheet_reference"].length > 500)
      errors.add(:data, "Worksheet reference must be at most 500 characters")
    end
  end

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
