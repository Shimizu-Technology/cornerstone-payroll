# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8 (R2-B4, R3-S1): a practice copy
# can never turn the switch on, so a scheduled loan is copied as every payday
# with a visible note; a read-only backup snapshot keeps the loan exactly.
RSpec.describe TestWorkspace::SetupCloner do
  include ActiveSupport::Testing::TimeHelpers

  let!(:tax_table) { create(:tax_table) }
  let(:organization) { create(:organization) }
  let(:source_company) { create(:company, organization: organization, name: "Schedule Source Co") }
  let(:actor) { create(:user, company: source_company, organization: organization, role: "admin") }
  let!(:employee) { create(:employee, company: source_company, department: nil, first_name: "Ana", last_name: "Copy") }
  let!(:scheduled) { scheduled_loan!(employee, actor: actor, notes: "Signed agreement on file") }
  let!(:every_payday) do
    EmployeeLoan.create!(employee: employee, company: source_company, name: "Advance", original_amount: 200,
      current_balance: 200, opening_balance: 200, balance_as_of: Date.new(2024, 1, 1), payment_amount: 20,
      first_deduction_date: Date.new(2024, 1, 1), notes: "Plain loan", created_by: actor)
  end

  def target(purpose)
    create(:company, organization: organization, name: "Schedule #{purpose} copy", payroll_environment: "migration_rehearsal",
      test_workspace_purpose: purpose, migration_rehearsal_status: "ready", migration_source_company: source_company)
  end

  def clone_into(company, loan_balance_on: nil)
    described_class.new(source_company: source_company, target_company: company, actor: actor, loan_balance_on: loan_balance_on).call.fetch(:loans)
  end

  it "copies a scheduled loan into a practice copy as every payday with the note, and leaves others alone" do
    loans = clone_into(target("sandbox"))

    copy = loans.fetch(scheduled.id).reload
    expect(copy.deduction_schedule).to eq("every_payday")
    expect(copy.notes).to eq("Signed agreement on file\n\n#{described_class::PRACTICE_SCHEDULE_NOTE}")
    expect(loans.fetch(every_payday.id).reload).to have_attributes(deduction_schedule: "every_payday", notes: "Plain loan")
    expect(scheduled.reload).to have_attributes(deduction_schedule: "second_payday_of_month", notes: "Signed agreement on file")
    expect(EmployeeLoanScheduleEntry.where(employee_loan_id: copy.id)).to be_empty
  end

  it "uses only the note when the scheduled loan had none" do
    scheduled.update!(notes: nil)
    expect(clone_into(target("sandbox")).fetch(scheduled.id).reload.notes)
      .to eq(described_class::PRACTICE_SCHEDULE_NOTE)
  end

  it "keeps the schedule and notes in a read-only backup snapshot (R3-S1)" do
    copy = clone_into(target("backup_snapshot")).fetch(scheduled.id).reload
    expect(copy).to have_attributes(deduction_schedule: "second_payday_of_month", notes: "Signed agreement on file")
  end

  it "copies the payoff at a cutoff before the undo and the restored balance at a later cutoff" do
    payoff_date = PayrollBusinessClock.today - 2
    every_payday.mark_paid_off!(date: payoff_date)
    every_payday.undo_paid_off!(status: "active", actor: actor, reason: "Wrong loan selected")

    between = clone_into(target("sandbox"), loan_balance_on: payoff_date + 1).fetch(every_payday.id)
    after = clone_into(target("backup_snapshot"), loan_balance_on: PayrollBusinessClock.today + 1).fetch(every_payday.id)
    expect(between).to have_attributes(status: "paid_off", current_balance: 0.to_d, paid_off_date: payoff_date)
    expect(after).to have_attributes(status: "active", current_balance: 200.to_d, paid_off_date: nil,
      balance_as_of: PayrollBusinessClock.today, first_deduction_date: PayrollBusinessClock.today)
    expect(between.loan_transactions).to be_empty
    expect(after.loan_transactions).to be_empty
  end

  it "uses the earlier closing payment when the cutoff is between payoff cycles" do
    first_payoff = Date.new(2026, 11, 10)
    travel_to(Time.utc(2026, 11, 15, 1)) do
      every_payday.mark_paid_off!(date: first_payoff)
      every_payday.undo_paid_off!(status: "active", actor: actor, reason: "Wrong loan selected")
    end
    every_payday.mark_paid_off!(date: Date.new(2026, 11, 20))

    copy = clone_into(target("sandbox"), loan_balance_on: Date.new(2026, 11, 13)).fetch(every_payday.id)
    expect(copy).to have_attributes(status: "paid_off", current_balance: 0.to_d, paid_off_date: first_payoff)
  end

  # Every payroll in a practice copy is a comparison run that can't be
  # committed (PayPeriod marks it parallel_run), so the practice flow ends at
  # approval.
  it "lets the practice copy calculate and approve a payroll with the copied loan on every payday" do
    practice = target("sandbox")
    copy = clone_into(practice).fetch(scheduled.id)
    copied_employee = copy.employee
    type = DeductionType.create!(company: practice, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    copy.update!(deduction_type: type)
    EmployeeDeduction.create!(employee: copied_employee, deduction_type: type, amount: 100, is_percentage: false, active: true)
    period = create(:pay_period, company: practice)
    item = create(:payroll_item, company: practice, employee: copied_employee, pay_period: period, hours_worked: 80, pay_rate: 25)

    PayrollCalculator.for(copied_employee, item).calculate
    item.save!
    expect(item.payroll_item_deductions.find_by(employee_loan_id: copy.id)&.amount).to eq(100)
    period.update!(status: "calculated")
    PayPeriodLifecycleService.new(pay_period: period, actor: actor).approve!

    expect(period.reload).to be_approved
    expect(period).to be_parallel_run
  end
end
