# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSubmissions::ExtraHoursPaycheck do
  let(:company) { create(:company) }
  let(:pay_period) { create(:pay_period, company: company) }
  let(:employee) { create(:employee, company: company, first_name: "Avery", last_name: "Example", pay_rate: 20) }
  let(:item) { described_class.blank_item(employee, pay_period).tap(&:save!) }
  let(:submission) do
    period = PayrollSubmissionPeriod.create!(company: company, pay_period: pay_period, source: "pay_period",
      start_date: pay_period.start_date, end_date: pay_period.end_date)
    period.submissions.create!(company: company, revision: 1, submitted_at: Time.current,
      content_fingerprint: "content", request_fingerprint: "request")
  end

  def refusal(source_row = nil, saved_item: item)
    described_class.refusal(item: saved_item, employee: employee, pay_period: pay_period, source_row: source_row, submission: submission)
  end

  it "allows a missing or untouched paycheck, ignoring recalculated totals and timestamps" do
    expect(refusal(saved_item: nil)).to be_nil
    item.update_columns(gross_pay: 10, net_pay: 7, withholding_tax: 3, updated_at: Time.current)
    expect(refusal).to be_nil
  end

  it "keeps an explicit custom earnings override in the comparison even when it is empty" do
    item.mark_custom_earnings_overridden!
    item.save!
    expect(refusal).to include("saved entries")
  end

  it "keeps a legacy null custom columns value distinct from the blank paycheck defaults" do
    item.update_columns(custom_columns_data: nil)
    expect(described_class.inputs(item)["custom_columns_data"]).to be_nil
    expect(refusal).to include("saved entries")
  end

  {
    pay_rate: 21, holiday_hours: 1, pto_hours: 1, overtime_hours: 1, reported_tips: 42, tips_paid_out: 8, tips: 3,
    tip_pool: "Evening", loan_deduction: 17, loan_payment: 18, named_loan_payments: { "123" => 17 },
    bonus: 25, imported_bonus: 25, non_taxable_pay: 3, withholding_tax_override: 1, additional_withholding_override: 1,
    employer_retirement_match: 12, retirement_payment: 8, withholding_tax_adjustment: 4,
    custom_earnings: [ { "label" => "Uniform", "amount" => 3 } ], custom_deductions: [ { "label" => "Club", "amount" => 2 } ],
    custom_columns_data: { "notes" => "Staff entry" }, hours_source_key: "manual", check_memo: "Staff entry",
    qualified_overtime_compensation: 12
  }.each do |field, value|
    it "refuses a worker absent from the files with saved #{field}" do
      item.update_columns(field => value)
      expect(refusal).to include("Avery Example", "saved entries", "payroll worksheet")
    end
  end

  it "refuses a sole child earning even when every paycheck column matches" do
    item.payroll_item_earnings.create!(company_id: company.id, category: "other", label: "Uniform", amount: 3)
    expect(refusal).to include("saved entries")
  end

  it "recognizes real file rows with zero hours and treats setup rows as absent" do
    item.update_columns(reported_tips: 42)
    expect(refusal({ regular_hours: 0, reported_tips: 0, workbook_only: true })).to be_nil
    expect(refusal({ regular_hours: 0, overtime_hours: 0, workbook_only: false })).to be_nil
    expect(refusal({ payroll_setup_only: true, workbook_only: true })).to include("missing from the files")
  end

  it "classifies every paycheck column when comparing saved input" do
    expect(described_class::IGNORED_COLUMNS + described_class::COMPARED_COLUMNS).to match_array(PayrollItem.column_names)
  end

  it "requires the paycheck comparison to be reviewed when a child table changes" do
    # Presence alone refuses every child other than calculated hourly earnings.
    # Keep a key for each child table so a new column gets an explicit review.
    associations = PayrollItem.reflect_on_all_associations.reject(&:belongs_to?).map(&:klass)
    other_children = described_class::OTHER_PAYCHECK_CHILDREN.keys.map(&:constantize)
    checks = ((associations + other_children).uniq - [ PayrollItem ]).to_h do |child|
      [ child.name, Digest::SHA256.hexdigest(child.column_names.sort.join(","))[0, 16] ]
    end
    expect(checks).to eq(
      "AirePayrollEntryAcknowledgement" => "48b91c8f9917038e",
      "CheckEvent" => "474f23d2380d2852",
      "CheckNonClearingProof" => "fbd96081c8cdf86b",
      "CheckReconciliationEvent" => "51c008dfe29b0576",
      "DirectDepositPaymentConfirmation" => "3f4e3fa94170e08a",
      "EmployeeDocument" => "2e64280e7e3141c7",
      "EmployeeLoanScheduleEntry" => "626ae91b05ef7b40",
      "LoanTransaction" => "698dbf0d983e323b",
      "NonEmployeeCheckSupersession" => "5d03dbeeed726bcc",
      "PayrollBridgeOverlapDecision" => "b8ce41cbdcd7305d",
      "PayrollBridgeOverlapHead" => "4605cc901d49fdc3",
      "PayrollHistoryReviewItem" => "664b44ed2b63249d",
      "PayrollItemCertifiedLine" => "40733a589d0b9b0b",
      "PayrollItemDeduction" => "c726f781f77d9d2e",
      "PayrollItemEarning" => "9f1e4976feff8acb",
      "PayrollItemFicaBasisProof" => "0d8821177be93612",
      "PayrollItemFieldEntry" => "4e34213feda4ae01",
      "PayrollItemLegacyDisposition" => "a03644789feec09f",
      "PayrollItemLoanScheduleLine" => "38930fe8ef52767f",
      "PayrollLiabilityEntry" => "174acec5572f2796",
      "PayrollTimeAllocation" => "e4f6f2bc453c24f1",
      "TimeTrackingClassificationReconciliation" => "e287e4c374575daf",
      "TimeTrackingCorrectionDisposition" => "ac6b4d93e7a1a7b5",
      "TimeTrackingEntryAllocation" => "516638a708818999",
      "TimeTrackingFinancialCorrectionLink" => "9a76f7bbcb83179a",
      "TimeTrackingManualAllocation" => "0d7e9abbd9cbf0cc",
      "Timecard" => "921b54fa6499be38",
      "YearEndBox12Classification" => "0624f1c648a69c22"
    )
  end
end
