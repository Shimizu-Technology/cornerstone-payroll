# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.4b: the Copeland Act deduction
# guard (29 CFR Part 3), through the real calculator and lifecycle approve.
#
# Hand-checked fixture: J2 Carpenter on GU20260010 Mod 1 is 17.48 basic +
# 1.25 fringe (federal_dbra). The worker's base rate is 20.00, above the
# floor, and works 8 hours Monday-Friday (June 8-12, 2026) = 40 covered hours.
# federal_dbra lets excess cash offset the fringe (29 CFR 5.31): 20.00 - 17.48
# = 2.52 covers the 1.25 fringe, so cash fringe is 0.00 and gross is
# 40 x 20.00 = 800.00. The required wage is 17.48 + 1.25 = 18.73 an hour, so
# the pay above it is (20.00 - 18.73) x 40 = 1.27 x 40 = 50.80, which is all a
# DOL-approved restricted deduction may take.
RSpec.describe "Certified payroll Copeland Act guard (CP-1.4b)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker_rate) { 20 }
  let(:worker) { joaquin!(company, pay_rate: worker_rate).tap { |employee| employee.update!(phone: "671-555-0100", email: "worker@example.test") } }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }

  def covered_week = (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] }
  def private_week = (8..12).map { |day| [ format("2026-06-%02d", day), 8, nil, nil ] }

  def deduction_type!(name, copeland_category: "unclassified", sub_category: "other", **attributes)
    DeductionType.create!(company: company, name: name, category: "post_tax", sub_category: sub_category,
      copeland_category: copeland_category, **attributes)
  end

  def deduct!(type, amount, employee: worker, **attributes)
    EmployeeDeduction.create!(employee: employee, deduction_type: type, amount: amount, **attributes)
  end

  def calculate_and_approve!(entries = covered_week)
    certified_entries!(run, worker, admin, entries)
    item = certified_calculate!(run, worker)
    certified_approve!(run, admin)
    item
  end

  def expect_blocked(pattern, entries = covered_week)
    certified_entries!(run, worker, admin, entries)
    certified_calculate!(run, worker)
    expect { certified_approve!(run, admin) }.to raise_error(gate_error, pattern)
  end

  before { open_certified_switch!(company, admin) }

  it "pays the hand-checked fixture: 800.00 gross on 40 covered hours, 50.80 above the required wage" do
    item = calculate_and_approve!
    expect(item.gross_pay.to_d).to eq(BigDecimal("800.00"))
    check = CertifiedPayroll::CopelandCheck.new(item: item, chain: [ item ], lines: PayrollItemCertifiedLine.where(payroll_item: item).to_a,
      pay_date: run.pay_date, name: worker.full_name)
    expect(check).to be_covered
    expect(check.restricted_headroom).to eq(BigDecimal("50.80"))
    expect(run.reload).to be_approved
  end

  describe "fail closed" do
    it "blocks an unclassified tool deduction on a covered paycheck, naming the regulation" do
      deduct!(deduction_type!("Tool deduction"), 25)
      expect_blocked("Joaquin Cruz: the Tool deduction deduction isn't classified for the Copeland Act. Classify it on the " \
        "certified payroll Deductions page before approving pay for covered hours (29 CFR 3.5, 3.6).")
    end

    it "leaves a paycheck with only private certified hours alone" do
      deduct!(deduction_type!("Tool deduction"), 25)
      item = calculate_and_approve!(private_week)
      expect(item.payroll_item_deductions.sum(:amount).to_d).to eq(BigDecimal("25.00"))
      expect(run.reload).to be_approved
    end

    it "leaves an ordinary employee on the same run alone" do
      type = deduction_type!("Tool deduction")
      ordinary = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      deduct!(type, 25, employee: ordinary)
      certified_entries!(run, worker, admin, covered_week)
      certified_calculate!(run, worker)
      certified_calculate!(run, ordinary, hours_worked: 40)
      certified_approve!(run, admin)
      expect(run.reload).to be_approved
    end

    it "blocks a deduction amount that isn't a deduction type (built-in retirement)" do
      worker.update!(retirement_rate: 0.04)
      expect_blocked(/Joaquin Cruz's paycheck has a built-in retirement that isn't a deduction type.*\(29 CFR 3\.5\)/)
    end
  end

  describe "classes" do
    it "allows a statutory court-ordered garnishment" do
      deduct!(deduction_type!("Wage garnishment", copeland_category: "statutory", sub_category: "garnishment"), 40)
      calculate_and_approve!
      expect(run.reload).to be_approved
    end

    it "requires the worker's written authorization on file by the pay date when the type asks for one" do
      type = deduction_type!("Medical premium", copeland_category: "permitted_3_5", sub_category: "insurance",
        written_authorization_required: true)
      deduction = deduct!(type, 30)
      message = /Joaquin Cruz: Medical premium needs the worker's written authorization on file.*\(29 CFR 3\.5\)/
      expect_blocked(message)
      deduction.update!(written_authorization_on_file_on: Date.new(2026, 6, 20)) # after the June 19 pay date
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, message)
      deduction.update!(written_authorization_on_file_on: Date.new(2026, 6, 19))
      certified_approve!(run, admin)
      expect(run.reload).to be_approved
    end

    it "requires a DOL approval current on the pay date for a 29 CFR 3.6 deduction" do
      type = deduction_type!("Savings bond", copeland_category: "dol_approved_3_6", dol_approval_reference: "WHD-3.6-0001",
        dol_approval_expires_on: Date.new(2026, 6, 18))
      deduct!(type, 10)
      expect_blocked(/Savings bond is DOL-approved but its DOL approval is missing or expired on June 19, 2026 \(29 CFR 3\.6\)/)
      type.update!(dol_approval_expires_on: Date.new(2026, 6, 19))
      certified_approve!(run, admin)
      expect(run.reload).to be_approved
    end

    it "blocks a restricted uniform deduction without a DOL approval" do
      deduct!(deduction_type!("Uniforms", copeland_category: "restricted"), 20)
      expect_blocked(/Joaquin Cruz: Uniforms is a deduction for items mainly for the employer's benefit .* with no current DOL approval.*\(29 CFR 3\.5, 3\.6\)/)
    end

    it "lets an approved restricted deduction take only the 50.80 above the required wage" do
      type = deduction_type!("Uniforms", copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002")
      deduction = deduct!(type, BigDecimal("50.81"))
      expect_blocked("Joaquin Cruz: deductions for items mainly for the employer's benefit total 50.81, more than the 50.80 " \
        "of covered pay above the required wage, so they would take pay below the prevailing wage (29 CFR 3.5, 531.35). " \
        "Lower them on this paycheck.")
      deduction.update!(amount: BigDecimal("50.80"))
      certified_calculate!(run, worker)
      certified_approve!(run, admin)
      expect(run.reload).to be_approved
    end

    context "when the worker is paid at the floor" do
      # 15.00 is below 17.48, so the line pays 17.48 basic + 1.25 cash fringe = 18.73, exactly the required wage.
      let(:worker_rate) { 15 }

      it "has no room for a restricted deduction" do
        deduct!(deduction_type!("Uniforms", copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002"), 1)
        expect_blocked(/total 1\.00, more than the 0\.00 of covered pay above the required wage/)
      end
    end
  end

  describe "loans and advances (29 CFR 3.5(b))" do
    let(:loan_type) { deduction_type!("Pay advance", copeland_category: "permitted_3_5", sub_category: "loan") }

    def loan!(**attributes)
      EmployeeLoan.create!({ employee: worker, company: company, deduction_type: loan_type, name: "Pay advance",
        original_amount: 500, current_balance: 500, opening_balance: 500, balance_as_of: Date.new(2026, 6, 1),
        payment_amount: 50, first_deduction_date: Date.new(2026, 6, 1), status: "active" }.merge(attributes))
    end

    before { deduct!(loan_type, 50) }

    it "allows a tracked advance repaid at no more than was lent" do
      loan!
      item = calculate_and_approve!
      expect(item.payroll_item_deductions.find_by!(deduction_type: loan_type).amount.to_d).to eq(BigDecimal("50.00"))
      expect(run.reload).to be_approved
    end

    it "blocks a loan whose opening balance is more than was lent" do
      loan!(opening_balance: 520, current_balance: 520)
      expect_blocked(/Pay advance's opening balance 520\.00 is more than the 500\.00 lent.*\(29 CFR 3\.5\(b\)\)/)
    end

    it "blocks a loan whose balance an adjustment raised, until the adjustment is reversed" do
      loan = loan!
      raised = LoanTransaction.create!(employee_loan: loan, transaction_type: "adjustment", amount: 25, balance_before: 500,
        balance_after: 525, transaction_date: Date.new(2026, 6, 2), source: "manual", notes: "Fee")
      expect_blocked(/Pay advance's balance was raised by an adjustment.*\(29 CFR 3\.5\(b\)\)/)
      LoanTransaction.create!(employee_loan: loan, transaction_type: "adjustment", amount: 25, balance_before: 525,
        balance_after: 500, transaction_date: Date.new(2026, 6, 3), source: "manual", reverses_transaction: raised, notes: "Reverse fee")
      certified_approve!(run, admin)
      expect(run.reload).to be_approved
    end

    it "blocks a loan deduction with no tracked balance" do
      expect_blocked(/Pay advance is a loan repayment without a tracked balance.*\(29 CFR 3\.5\(b\)\)/)
    end
  end

  describe DeductionType do
    it "starts unclassified and refuses a statutory loan or a 3.6 class without a reference" do
      expect(deduction_type!("Plain").copeland_category).to eq("unclassified")
      loan = DeductionType.new(company: company, name: "Advance", category: "post_tax", sub_category: "loan", copeland_category: "statutory")
      expect(loan).not_to be_valid
      expect(loan.errors[:copeland_category]).to include("can't be statutory for a loan or advance repayment")
      approved = DeductionType.new(company: company, name: "Bond", category: "post_tax", copeland_category: "dol_approved_3_6",
        dol_approval_reference: "  ")
      expect(approved).not_to be_valid
      expect(approved.errors[:dol_approval_reference]).to be_present
      expect { approved.save!(validate: false) }.to raise_error(ActiveRecord::CheckViolation)
    end
  end
end
