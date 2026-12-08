# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.6 (committed pay-date
# corrections) and §3.5, §8 (copied paychecks never carry hidden overrides
# for a scheduled loan).
RSpec.describe "Scheduled loans: pay-date corrections and copies" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Uma") }
  let!(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

  before { turn_on_loan_schedules!(company, actor) }

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def correct_pay_date(run, date)
    PayPeriodPayDateCorrectionService.call(pay_period: run.reload, new_pay_date: date, reason: "Synthetic clerical fix", actor: actor)
  end

  describe "committed pay-date corrections (§4.6)" do
    it "refuses to move a run that recorded scheduled loan deductions" do
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect { correct_pay_date(nov30, "2026-12-01") }.to raise_error(PayPeriodPayDateCorrectionService::Error,
        "This payroll recorded scheduled loan deductions. Void and redo it to change its pay date.")
      expect(nov30.reload.pay_date).to eq(Date.new(2026, 11, 30))
    end

    it "refuses a move that would change a month's scheduled payday, and allows one that doesn't" do
      nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect { correct_pay_date(nov15, "2026-11-30") }.to raise_error(PayPeriodPayDateCorrectionService::Error,
        "Moving this payroll from Nov 15 to Nov 30 would change which payday is scheduled for loan deductions in November.")
      expect(correct_pay_date(nov15, "2026-11-16").noop).to be(false)
      expect(nov15.reload.pay_date).to eq(Date.new(2026, 11, 16))
    end
  end

  describe "correction copies (S2, R2-S4)" do
    it "drops a scheduled loan's worksheet amount and resets its linked field entry, keeping every-payday overrides" do
      field = create(:payroll_field_definition, company: company, name: "Payroll loan", kind: "deduction", category: "loan",
        tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100, show_in_payroll_grid: true)
      every = legacy_scheduled_loan!(employee, actor: actor, name: "Tool loan", amount: 25, schedule: LoanSchedules::EVERY_PAYDAY)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 40, every => 10 } }), actor)
      item = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id)
      item.payroll_item_field_entries.create!(payroll_field_definition: field, label: "Payroll loan", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan", amount: 30, source: "manual", active: true,
        metadata: { "employee_loan_id" => loan.id, "loan_requested_amount" => "30", "uncapped_amount" => 30.0 })

      void_run!(nov30, actor)
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: nov30, actor: actor, reason: "Synthetic redo")
      copied = correction.payroll_items.find_by!(employee_id: employee.id)
      expect(copied.named_loan_payments).to eq(every.id.to_s => "10.0")
      entry = copied.payroll_item_field_entries.find_by!(payroll_field_definition: field)
      expect(entry.source).to eq("employee_default")
      expect(entry.metadata).to eq("employee_loan_id" => loan.id)
    end
  end
end
