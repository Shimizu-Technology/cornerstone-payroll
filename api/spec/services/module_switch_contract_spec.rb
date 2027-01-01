require "rails_helper"

RSpec.describe ModuleSwitch do
  it "publishes the v1 module keys" do
    expect(described_class::KEYS).to contain_exactly(
      "hr.checklists", "hr.checklists.client_view", "hr.i9_dates",
      "hr.new_hire_report", "hr.policies", "hr.credentials", "hr.final_pay_proof",
      "hr.w4_summary", "hr.w4_digital", "hr.w4_assisted_signing", "hr.w9_digital", "hr.signed_form_uploads", "hr.pto_handoff", "hr.form_requests", "payroll.remittance_estimates",
      "payroll.remittance_recording", "payroll.remittance_tax_dates",
      "payroll.remittance_client_view", "payroll.remittance_queue",
      "payroll.filing_corrections_and_notices",
      "payroll.register_import",
      "timekeeping.phone_clock",
      "payroll.firm_ops",
      "payroll.loan_deduction_schedules",
      "company.website.publishing",
      "payroll.certified_payroll",
      "timekeeping.cutoff_controls",
      "timekeeping.clock_rules",
      "timekeeping.final_pay_rehearsal",
      "payroll.certified_payroll.portal_exports",
      "payroll.accounting_entries"
    )
  end

  it "exposes display and transaction entry points and a recoverable off error" do
    expect(described_class.method(:on?).arity).to eq(2)
    expect(described_class.method(:with_open!).arity).to eq(2)
    expect(described_class.method(:with_open_or_skip).arity).to eq(2)
    expect(described_class.method(:with_open_locks).arity).to eq(-3)
    expect(described_class::Off).to be < StandardError
  end
end
