# frozen_string_literal: true

require "csv"

# The Payments list export: one row per payment the filters match.
class NonEmployeeCheckCsv
  STATUS_LABELS = {
    "draft" => "Draft", "prepared" => "Prepared", "printed" => "Printed", "paid" => "Paid",
    "cleared" => "Cleared", "replacement_needed" => "Replacement needed",
    "superseded" => "Superseded", "voided" => "Voided"
  }.freeze
  METHOD_LABELS = {
    "check" => "Paper check", "ach" => "ACH", "eftps" => "EFTPS", "wire" => "Wire",
    "card" => "Card", "cash" => "Cash", "other" => "Other"
  }.freeze
  HEADERS = [
    "Payee", "Amount", "Type", "Status", "Issued Outside The App", "Payment Method", "Check Number",
    "Payment Date", "Paid At", "Recorded By", "Payer", "Printed At", "Printed By",
    "Payroll Liability Allocated", "Pay Run Period End", "Pay Run Payday", "Due Date", "Tax Period",
    "Tax Year", "Tax Quarter", "Tax Month", "Confirmation Number", "Reference Number", "Memo",
    "Description", "Created By", "Created At"
  ].freeze

  def initialize(checks:, details:)
    @checks = checks
    @details = details
  end

  def generate
    CSV.generate do |csv|
      csv << HEADERS
      @checks.each { |check| csv << sanitize(row(check)) }
    end
  end

  private

  def row(check)
    payer = @details.payer(check)
    [
      check.payable_to,
      format("%.2f", check.amount),
      NonEmployeeCheckListQuery::TYPE_LABELS.fetch(check.check_type, check.check_type),
      STATUS_LABELS.fetch(@details.status(check)),
      check.issued_outside_app? ? "Yes" : "",
      METHOD_LABELS.fetch(check.payment_method, check.payment_method),
      check.check_number,
      check.payment_date&.iso8601,
      check.paid_at&.iso8601,
      check.paid_by&.name,
      payer && "#{payer[:label]}: #{payer[:name]}",
      check.printed_at&.iso8601,
      check.printed_at && (@details.printed_by(check) || "Not recorded"),
      check.payroll_liability_check_allocations.any? ? format("%.2f", check.payroll_liability_check_allocations.sum(&:amount)) : nil,
      check.pay_period&.end_date&.iso8601,
      check.pay_period&.pay_date&.iso8601,
      check.due_date&.iso8601,
      CheckNumberConflict.period_label(check) || check.payment_period_type,
      check.tax_year,
      check.tax_quarter,
      check.tax_month,
      check.confirmation_number,
      check.reference_number,
      check.memo,
      check.description,
      check.created_by&.name,
      check.created_at.iso8601
    ]
  end

  # A cell starting with =, +, -, @ or a control character is prefixed so a
  # spreadsheet never runs it as a formula.
  def sanitize(row)
    row.map { |value| value.is_a?(String) && value.match?(/\A[=+\-@\t\r]/) ? "'#{value}" : value }
  end
end
