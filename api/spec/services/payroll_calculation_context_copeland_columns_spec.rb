# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261221130000_add_copeland_classification_to_deduction_types")

# CP-1.4b added Copeland columns to deduction_types and employee_deductions.
# Payroll items store an intake setup fingerprint and a paycheck input
# fingerprint and compare them later as staleness gates, so the columns must
# not move either digest: a payroll calculated before the deploy would read as
# changed and be blocked until recalculated.
RSpec.describe PayrollCalculationContext do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, pay_rate: 15, hire_date: Date.new(2026, 1, 1)) }
  let(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
  end
  let(:migration) { AddCopelandClassificationToDeductionTypes.new }

  before do
    type = DeductionType.create!(company: company, name: "Uniforms", category: "post_tax", sub_category: "other")
    EmployeeDeduction.create!(employee: employee, deduction_type: type, amount: 25)
  end

  def fingerprints
    fresh = Employee.find(employee.id)
    [ described_class.intake_setup_fingerprint(employee: fresh, rates_on: pay_period.end_date),
      described_class.paycheck_input_fingerprint(employee: fresh, pay_period: pay_period) ]
  end

  def reset_columns!
    [ DeductionType, EmployeeDeduction ].each(&:reset_column_information)
  end

  it "gives the same fingerprints as the schema before the migration (its defaults change neither)" do
    with_columns = fingerprints
    expect(with_columns).to all(match(/\A\h{64}\z/))
    begin
      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
      reset_columns!
      expect(EmployeeDeduction.column_names).not_to include("written_authorization_on_file_on")
      expect(DeductionType.column_names).not_to include("copeland_category")
      expect(fingerprints).to eq(with_columns)
    ensure
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      reset_columns!
    end
  end

  it "keeps both fingerprints when the Copeland class or a worker's authorization date is recorded" do
    before = fingerprints
    EmployeeDeduction.where(employee: employee).update_all(written_authorization_on_file_on: Date.new(2026, 6, 1))
    DeductionType.where(company: company).update_all(copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002",
      dol_approval_expires_on: Date.new(2026, 12, 31))
    expect(fingerprints).to eq(before)
  end

  it "still moves them when the deduction amount changes" do
    before = fingerprints
    EmployeeDeduction.where(employee: employee).update_all(amount: 26)
    expect(fingerprints.zip(before).map { |now, was| now == was }).to eq([ false, false ])
  end
end
