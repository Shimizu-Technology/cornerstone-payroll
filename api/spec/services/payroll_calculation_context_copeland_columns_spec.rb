# frozen_string_literal: true

require "rails_helper"

# CP-1.4b added Copeland columns to deduction_types and employee_deductions.
# Payroll items store an intake setup fingerprint and a paycheck input
# fingerprint and compare them later as staleness gates, so the columns must
# not move either digest: a payroll calculated before the deploy would read as
# changed and be blocked until recalculated.
RSpec.describe PayrollCalculationContext do
  # The employee_deductions columns both fingerprints hashed on main, before
  # CP-1.4b: every column less created_at, updated_at and company_id. Pinned
  # exactly, so a column dropped by mistake fails as surely as one added.
  let(:main_deduction_assignment_keys) { %w[active amount deduction_type_id employee_id id is_percentage] }

  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, pay_rate: 15, hire_date: Date.new(2026, 1, 1)) }
  let(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
  end

  before do
    type = DeductionType.create!(company: company, name: "Uniforms", category: "post_tax", sub_category: "other")
    EmployeeDeduction.create!(employee: employee, deduction_type: type, amount: 25, written_authorization_on_file_on: Date.new(2026, 6, 1))
  end

  def fingerprints
    fresh = Employee.find(employee.id)
    [ described_class.intake_setup_fingerprint(employee: fresh, rates_on: pay_period.end_date),
      described_class.paycheck_input_fingerprint(employee: fresh, pay_period: pay_period) ]
  end

  # The intake payload is built inside intake_setup_fingerprint; read it as
  # it goes to the digest.
  def intake_setup_payload
    payloads = []
    allow(described_class).to receive(:canonicalize).and_wrap_original do |original, value|
      payloads << value if payloads.empty?
      original.call(value)
    end
    described_class.intake_setup_fingerprint(employee: Employee.find(employee.id), rates_on: pay_period.end_date)
    payloads.first
  end

  it "hashes exactly main's employee deduction columns in both fingerprints" do
    paycheck_rows = described_class.paycheck_input_payload(employee: Employee.find(employee.id), pay_period: pay_period)["deduction_assignments"]
    intake_rows = intake_setup_payload["deduction_assignments"]
    expect([ paycheck_rows.size, intake_rows.size ]).to eq([ 1, 1 ])
    expect(paycheck_rows.sole.keys).to match_array(main_deduction_assignment_keys)
    expect(intake_rows.sole.keys).to match_array(main_deduction_assignment_keys)
    expect(described_class.paycheck_input_payload(employee: Employee.find(employee.id), pay_period: pay_period)["deductions"].sole["deduction_type"].keys)
      .not_to include("copeland_category", "written_authorization_required", "dol_approval_reference", "dol_approval_expires_on")
  end

  it "keeps both fingerprints when the Copeland class, the DOL approval or a worker's authorization date changes" do
    before = fingerprints
    EmployeeDeduction.where(employee: employee).update_all(written_authorization_on_file_on: Date.new(2026, 6, 5))
    DeductionType.where(company: company).update_all(copeland_category: "restricted", written_authorization_required: true,
      dol_approval_reference: "WHD-3.6-0002", dol_approval_expires_on: Date.new(2026, 12, 31))
    expect(fingerprints).to eq(before)
  end

  it "still moves both when the deduction amount changes" do
    before = fingerprints
    EmployeeDeduction.where(employee: employee).update_all(amount: 26)
    expect(fingerprints.zip(before).map { |now, was| now == was }).to eq([ false, false ])
  end
end
