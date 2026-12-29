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

    it "blocks a lump loan payment with no itemized deduction behind it (review P2)" do
      certified_entries!(run, worker, admin, covered_week)
      # The calculator rewrites loan_payment, so a lump amount appears only on
      # saved legacy rows; write one directly.
      item = certified_calculate!(run, worker)
      item.update_columns(loan_payment: 30)
      expect(item.payroll_item_deductions.count).to eq(0)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /Joaquin Cruz's paycheck has a loan payment that isn't a deduction type/)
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
      expect_blocked(/Joaquin Cruz: Uniforms is a deduction for items mainly for the employer's benefit .* with no DOL approval current on June 19, 2026.*\(29 CFR 3\.5, 3\.6\)/)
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

    # Review P1-3: a void writes an adjustment that raises the balance and
    # reverses the payroll payment (EmployeeLoan#reverse_payroll_payment!).
    # That puts back money already lent, so the 0% loan stays allowed.
    it "keeps a loan allowed after a payroll void puts its payment back" do
      loan = loan!
      calculate_and_approve!
      certified_commit!(run, admin)
      expect(loan.reload.current_balance.to_d).to eq(BigDecimal("450.00"))
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION), pay_period: run.reload,
        actor: admin, reason: "Synthetic void", acknowledge_later_runs: true)
      reversal = LoanTransaction.find_by!(employee_loan: loan, transaction_type: "adjustment")
      expect([ reversal.balance_before.to_d, reversal.balance_after.to_d, reversal.source ]).to eq([ BigDecimal("450"), BigDecimal("500"), "payroll" ])

      next_week = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(next_week, worker, admin, (15..19).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
      certified_calculate!(next_week, worker)
      certified_approve!(next_week, admin)
      expect(next_week.reload).to be_approved
    end

    it "still blocks a raise that only claims to reverse a payment of another amount" do
      loan = loan!
      payment = LoanTransaction.create!(employee_loan: loan, transaction_type: "payment", amount: 50, balance_before: 500, balance_after: 450,
        transaction_date: Date.new(2026, 6, 2), source: "manual")
      LoanTransaction.create!(employee_loan: loan, transaction_type: "adjustment", amount: 75, balance_before: 450, balance_after: 525,
        transaction_date: Date.new(2026, 6, 3), source: "payroll", reverses_transaction: payment, notes: "Not a payroll reversal")
      expect_blocked(/Pay advance's balance was raised by an adjustment/)
    end

    it "allows the original loan deduction after undoing a manual payoff" do
      loan = loan!
      loan.mark_paid_off!(date: Date.new(2026, 6, 2))
      loan.undo_paid_off!(status: "active", actor: admin, reason: "Wrong loan selected")
      item = calculate_and_approve!

      expect(item.payroll_item_deductions.find_by!(deduction_type: loan_type).amount.to_d).to eq(50.to_d)
      expect(run.reload).to be_approved
    end

    it "blocks a loan deduction with no tracked balance" do
      expect_blocked(/Pay advance is a loan repayment without a tracked balance.*\(29 CFR 3\.5\(b\)\)/)
    end
  end

  # CodeRabbit on #1493: a corrective paycheck pays its delta on its own pay
  # date, so a DOL approval must still be current then.
  #
  # End to end: 5% of the 800.00 original (June 19) is 40.00, under an
  # approval that runs to June 30. A 100.00 bonus on a July 10 correction
  # raises gross to 900.00, so the same 5% takes a further +5.00 that July 10.
  describe "a correction that raises a percentage deduction after its DOL approval ends" do
    let(:bond) do
      deduction_type!("Savings bond", copeland_category: "dol_approved_3_6", dol_approval_reference: "WHD-3.6-0001",
        dol_approval_expires_on: Date.new(2026, 6, 30))
    end
    let(:original) { PayrollItem.find_by!(pay_period: run, employee: worker) }

    before do
      deduct!(bond, 5, is_percentage: true)
      calculate_and_approve!
      certified_commit!(run, admin)
      expect(original.payroll_item_deductions.find_by!(deduction_type: bond).amount.to_d).to eq(BigDecimal("40.00"))
    end

    def issue_correction!
      IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 100 },
        pay_date: Date.new(2026, 7, 10), reason: "Add the missed bonus", actor: admin)
    end

    it "blocks the +5.00 delta on July 10" do
      expect { issue_correction! }.to raise_error(/Joaquin Cruz: Savings bond is DOL-approved but its DOL approval is missing or expired on July 10, 2026 \(29 CFR 3\.6\)/)
      expect(PayrollItem.where(correction_for_payroll_item_id: original.id)).to be_empty
    end

    it "issues it once the approval runs to July 10" do
      bond.update!(dol_approval_expires_on: Date.new(2026, 7, 10))
      issue_correction!
      supplemental = PayrollItem.find_by!(correction_for_payroll_item_id: original.id)
      expect(supplemental.payroll_item_deductions.find_by!(deduction_type: bond).amount.to_d).to eq(BigDecimal("5.00"))
    end
  end

  # The same rule at unit level: rows hand-attached to a July 10 supplemental
  # (original June 19 deducts 10.00; approval to June 30).
  describe "a correction paid after a DOL approval ends" do
    let(:bond) do
      deduction_type!("Savings bond", copeland_category: "dol_approved_3_6", dol_approval_reference: "WHD-3.6-0001",
        dol_approval_expires_on: Date.new(2026, 6, 30))
    end
    let(:original) { PayrollItem.find_by!(pay_period: run, employee: worker) }
    let(:supplemental) { PayrollItem.find_by!(correction_for_payroll_item_id: original.id) }

    before do
      deduct!(bond, 10)
      calculate_and_approve!
      certified_commit!(run, admin)
      IssueCorrectivePaycheckService.issue!(original_pay_period: run.reload, employee: worker, corrected_inputs: { bonus: 10 },
        pay_date: Date.new(2026, 7, 10), reason: "Add the missed bonus", actor: admin)
    end

    def check(chain)
      CertifiedPayroll::CopelandCheck.new(item: original, chain: chain, lines: PayrollItemCertifiedLine.where(payroll_item: original).to_a,
        pay_date: run.pay_date, name: worker.full_name)
    end

    def attach_delta!(amount)
      template = original.payroll_item_deductions.find_by!(deduction_type: bond)
      PayrollItemDeduction.insert_all!([ template.attributes.except("id", "created_at", "updated_at")
        .merge("payroll_item_id" => supplemental.id, "amount" => amount, "created_at" => Time.current, "updated_at" => Time.current) ])
    end

    it "tests the original's rows on its own pay date, June 19" do
      expect(supplemental.pay_period.pay_date).to eq(Date.new(2026, 7, 10))
      expect(check([ original, supplemental ]).problem).to be_nil
    end

    it "blocks a positive delta paid after the approval ended" do
      attach_delta!(15)
      expect(check([ original, supplemental ]).problem)
        .to match(/Joaquin Cruz: Savings bond is DOL-approved but its DOL approval is missing or expired on July 10, 2026 \(29 CFR 3\.6\)/)
    end

    it "lets the delta through while the approval still covers July 10" do
      attach_delta!(15)
      bond.update!(dol_approval_expires_on: Date.new(2026, 7, 10))
      expect(check([ original, supplemental ]).problem).to be_nil
    end

    it "fails closed without a pay date" do
      checker = CertifiedPayroll::CopelandCheck.new(item: original, chain: [ original ],
        lines: PayrollItemCertifiedLine.where(payroll_item: original).to_a, pay_date: nil, name: worker.full_name)
      expect { checker.problem }.to raise_error(ArgumentError, "pay_date is required")
    end

    it "doesn't test a negative delta's pay date: it gives money back" do
      attach_delta!(-4)
      expect(check([ original, supplemental ]).problem).to be_nil
    end
  end

  describe "room for restricted deductions (review P1-1, P1-2)" do
    let(:approved) { deduction_type!("Uniforms", copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002") }

    def check_for(item)
      CertifiedPayroll::CopelandCheck.new(item: item, chain: [ item ], lines: PayrollItemCertifiedLine.where(payroll_item: item).to_a,
        pay_date: run.pay_date, name: worker.full_name)
    end

    # J2 at 20.00 for 45 hours (9 a day, June 8-12): 40 regular, 5 overtime.
    # The room counts regular hours only (29 CFR 531.37): 1.27 x 40 = 50.80,
    # not 1.27 x 45 = 57.15.
    it "counts regular hours only, never overtime" do
      deduct!(approved, BigDecimal("50.81"))
      certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 9, j2.fetch(:project), j2.fetch(:carpenter) ] })
      item = certified_calculate!(run, worker)
      lines = PayrollItemCertifiedLine.where(payroll_item: item).to_a
      expect(lines.sum { |line| line.regular_hours.to_d }).to eq(40)
      expect(lines.sum { |line| line.overtime_hours.to_d }).to eq(5)
      expect(check_for(item).restricted_headroom).to eq(BigDecimal("50.80"))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /total 50\.81, more than the 50\.80/)
    end

    # Golden j1_layered_regimes layers: federal_dbra 16.00 + 2.00 (excess cash
    # offsets fringe) and govguam_5gca_5801 15.00 + 4.50 (it doesn't), no plan
    # credit. Required cash = max(16.00 + 4.50, 16.00 + 2.00) = 20.50 an hour.
    context "with the j1 layered regimes" do
      let(:project) do
        CertifiedPayrollProject.create!(company: company, code: "PROJ-J", name: "Project J", contractor_role: "prime", created_by: admin)
      end
      let(:carpenter) { certified_classification!(company, admin, "CARP-J", "Carpenter") }

      before do
        dbra = certified_layer!(project, admin, regime_key: "federal_dbra")
        certified_rate!(certified_wd!(dbra, admin, number: "GU20260098", modification: "0", effective_on: Date.new(2026, 1, 1)), carpenter, admin,
          basic: "16.00", fringe: "2.00")
        gca = certified_layer!(project, admin, regime_key: "govguam_5gca_5801")
        certified_rate!(certified_wd!(gca, admin, number: "GU20260001", modification: "0", effective_on: Date.new(2026, 1, 1)), carpenter, admin,
          basic: "15.00", fringe: "4.50")
        certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, project, carpenter ] })
      end

      context "at a 15.00 base" do
        let(:worker_rate) { 15 }

        # Paid 16.00 basic + 4.50 cash = 20.50, exactly the required 20.50: no room.
        it "has no room" do
          item = certified_calculate!(run, worker)
          line = PayrollItemCertifiedLine.where(payroll_item: item).first
          expect([ line.applied_basic_rate.to_d, line.applied_cash_fringe_rate.to_d ]).to eq([ BigDecimal("16"), BigDecimal("4.5") ])
          expect(check_for(item).restricted_headroom).to eq(BigDecimal("0.00"))
        end
      end

      context "at an 18.00 base" do
        let(:worker_rate) { 18 }

        # Paid 18.00 + 4.50 = 22.50; room (22.50 - 20.50) x 40 = 80.00.
        it "has 80.00 of room, so 80.00 passes and 80.01 blocks" do
          deduction = deduct!(approved, BigDecimal("80.01"))
          item = certified_calculate!(run, worker)
          expect(check_for(item).restricted_headroom).to eq(BigDecimal("80.00"))
          expect { certified_approve!(run, admin) }.to raise_error(gate_error, /total 80\.01, more than the 80\.00/)
          deduction.update!(amount: BigDecimal("80.00"))
          certified_calculate!(run, worker)
          certified_approve!(run, admin)
          expect(run.reload).to be_approved
        end
      end
    end

    # Plan credit can't be applied in the calculation yet (CP-3.1), so this
    # checks the formula on a line built by hand. Same layers, credit 3.00:
    # net fringe DBRA max(2.00 - 3.00, 0) = 0, 5801 max(4.50 - 3.00, 0) = 1.50.
    # Required = max(16.00 + 1.50, 16.00 + 0) = 17.50. The credit never
    # lowers the basic floor.
    it "counts a plan credit against each floor's fringe only up to that fringe" do
      floors = [
        { "regime_key" => "federal_dbra", "base" => "16.0000", "fringe" => "2.0000", "excess_cash_offsets_fringe_allowed" => true },
        { "regime_key" => "govguam_5gca_5801", "base" => "15.0000", "fringe" => "4.5000", "excess_cash_offsets_fringe_allowed" => false }
      ]
      line = ->(basic, cash) {
        PayrollItemCertifiedLine.new(regime_floors: floors, work_date: Date.new(2026, 6, 8), applied_basic_rate: basic,
          applied_cash_fringe_rate: cash, applied_wd_fringe_credit: "3.00", hours_worked: 40, regular_hours: 40, overtime_hours: 0)
      }
      check = ->(lines) { CertifiedPayroll::CopelandCheck.new(item: nil, chain: [], lines: lines, pay_date: run.pay_date, name: "Spec") }
      expect(check.call([ line.call("16.00", "1.50") ]).required_cash_rate(line.call("16.00", "1.50"))).to eq(BigDecimal("17.50"))
      expect(check.call([ line.call("16.00", "1.50") ]).restricted_headroom).to eq(BigDecimal("0.00"))
      # 18.00 + 1.50 = 19.50; (19.50 - 17.50) x 40 = 80.00.
      expect(check.call([ line.call("18.00", "1.50") ]).restricted_headroom).to eq(BigDecimal("80.00"))
    end

    it "never lets the required basic fall below the minimum wage" do
      floors = [ { "regime_key" => "federal_dbra", "base" => "5.0000", "fringe" => "0.0000", "excess_cash_offsets_fringe_allowed" => true } ]
      line = PayrollItemCertifiedLine.new(regime_floors: floors, work_date: Date.new(2026, 6, 8), applied_basic_rate: "10.00",
        applied_cash_fringe_rate: "0", applied_wd_fringe_credit: "0", hours_worked: 10, regular_hours: 10, overtime_hours: 0)
      minimum = PayrollWageWarnings.effective_floor_on(Date.new(2026, 6, 8))
      check = CertifiedPayroll::CopelandCheck.new(item: nil, chain: [], lines: [ line ], pay_date: run.pay_date, name: "Spec")
      expect(check.required_cash_rate(line)).to eq(minimum)
      expect(check.restricted_headroom).to eq(([ BigDecimal("10") - minimum, 0 ].max * 10).floor(2))
    end
  end

  describe DeductionType do
    it "refuses an expiry that isn't a real date instead of dropping it, and lets a blank one clear it (CodeRabbit)" do
      type = deduction_type!("Savings bond", copeland_category: "dol_approved_3_6", dol_approval_reference: "WHD-3.6-0001",
        dol_approval_expires_on: Date.new(2026, 6, 30))
      type.dol_approval_expires_on = "2026-02-30"
      expect(type).not_to be_valid
      expect(type.errors[:dol_approval_expires_on]).to include("isn't a valid date (use YYYY-MM-DD)")
      expect(type.reload.dol_approval_expires_on).to eq(Date.new(2026, 6, 30))
      [ 123, true ].each do |scalar|
        type.dol_approval_expires_on = scalar
        expect(type).not_to be_valid, "expected #{scalar.inspect} to be refused"
        expect(type.errors[:dol_approval_expires_on]).to include("isn't a valid date (use YYYY-MM-DD)")
      end
      type.update!(dol_approval_expires_on: "")
      expect(type.reload.dol_approval_expires_on).to be_nil
    end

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
