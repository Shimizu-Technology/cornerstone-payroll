# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §10 groups A (delegation and
# calculation) and B (marker and Reset). Golden figures refer to §7.
RSpec.describe "Certified payroll calculation (CP-1.3a §10 A, B)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:carpenter_week) { (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] } }

  def open_switch! = open_certified_switch!(company, admin)

  def unentitle!
    PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Spec plan without the add-on")
      .assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])
  end

  def gate_error
    PayPeriodLifecycleService::InvalidTransitionError
  end

  # Pay rates change only through EmployeeCompensationChangeService.
  def change_rates!(employee, effective_on: "2026-06-01", **options)
    EmployeeCompensationChangeService.new(employee: employee, actor: admin, source: "staff", reason: "Spec pay rate change",
      effective_on: effective_on, **options).call!
    employee.reload
  end

  describe "A1: switch off or no entries" do
    it "pays today's ordinary hours with the switch off, leaving no lines or marker" do
      j2
      certified_entries!(run, worker, admin, carpenter_week)
      item = certified_calculate!(run, worker, hours_worked: 40)
      expect([ item.gross_pay.to_d, item.certified_lines.count, item.certified_calculated_at ]).to eq([ BigDecimal("600"), 0, nil ])
      expect(earning_rows(item)).to eq([ [ "regular", "Regular Pay", "40.0", "15.0", "600.00" ] ])
      expect(item.calculation_context_snapshot).not_to have_key("certified_payroll")
    end

    it "pays today's ordinary hours with the switch open and no entries" do
      open_switch!
      item = certified_calculate!(run, worker, hours_worked: 40)
      expect([ item.gross_pay.to_d, item.certified_lines.count, item.certified_calculated_at ]).to eq([ BigDecimal("600"), 0, nil ])
    end
  end

  describe "A2, A3, A4: delegation, historical recalculation and evidence checks" do
    before do
      open_switch!
      certified_entries!(run, worker, admin, carpenter_week)
    end

    def historical(item, context: item.calculation_context_snapshot)
      temp = item.dup
      temp.id = item.id
      temp.pay_period = item.pay_period
      temp.employee = item.employee
      PayrollCalculator.for(worker, temp, employment_type: item.employment_type, calculation_context: context).calculate
      temp
    end

    it "delegates 7.2, saves five lines, sets the marker and records the digest" do
      item = certified_calculate!(run, worker)
      expect(item.gross_pay.to_d).to eq(BigDecimal("749.20"))
      expect(item.certified_calculated_at).to be_present
      expect(item.certified_calculated_switch_id).to eq(CompanyModuleSwitch.open.find_by(company: company).id)
      record = item.calculation_context_snapshot.fetch("certified_payroll")
      expect(record).to include("version" => 1, "line_count" => 5, "hours_worked" => "40.00", "overtime_hours" => "0.00")
      expect(record.fetch("lines_sha256")).to eq(CertifiedPayroll::Line.digest(CertifiedPayroll::Lines.saved(item)))
    end

    it "rebuilds the same rows from frozen lines on a historical recalculation, without the resolver or touching lines" do
      item = certified_calculate!(run, worker)
      certified_commit!(run, admin)
      lines_before = item.certified_lines.order(:id).map(&:attributes)
      expect(CertifiedPayroll::RateResolver).not_to receive(:resolve)
      expect(CertifiedPayroll::WeeklyCalculation).not_to receive(:new)

      temp = historical(item.reload)
      expect(temp.gross_pay.to_d).to eq(BigDecimal("749.20"))
      expect(temp.payroll_item_earnings.map { |row| [ row.category, row.label, row.amount.to_d ] }).to eq([
        [ "regular", "PROJ-A Carpenter (Form Work Only)", BigDecimal("699.20") ],
        [ "prevailing_wage_cash_fringe", "PROJ-A Carpenter (Form Work Only) cash fringe", BigDecimal("50.00") ]
      ])
      expect(item.reload.certified_lines.order(:id).map(&:attributes)).to eq(lines_before)
      expect(item.certified_calculated_at).to be_present
    end

    it "raises on lines without the record key, a key without lines, or a tampered line" do
      item = certified_calculate!(run, worker)
      context = item.calculation_context_snapshot
      message = "This paycheck's certified evidence doesn't match its calculation record."
      expect { historical(item, context: context.except("certified_payroll")) }.to raise_error(CertifiedPayroll::CalculationError, message)
      tampered = context.deep_merge("certified_payroll" => { "lines_sha256" => "0" * 64 })
      expect { historical(item, context: tampered) }.to raise_error(CertifiedPayroll::CalculationError, message)

      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      ordinary = certified_calculate!(weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26"), other, hours_worked: 8)
      ordinary_context = ordinary.calculation_context_snapshot.merge("certified_payroll" => context.fetch("certified_payroll"))
      temp = ordinary.dup.tap { |copy| copy.id = ordinary.id; copy.pay_period = ordinary.pay_period; copy.employee = other }
      expect { PayrollCalculator.for(other, temp, employment_type: "hourly", calculation_context: ordinary_context).calculate }
        .to raise_error(CertifiedPayroll::CalculationError, message)
    end

    it "keeps a pre-module paycheck's historical recalculation on today's code" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      ordinary = certified_calculate!(weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26"), other, hours_worked: 8)
      temp = ordinary.dup.tap { |copy| copy.id = ordinary.id; copy.pay_period = ordinary.pay_period; copy.employee = other }
      PayrollCalculator.for(other, temp, employment_type: "hourly", calculation_context: ordinary.calculation_context_snapshot).calculate
      expect(temp.gross_pay.to_d).to eq(ordinary.gross_pay.to_d)
      expect(temp.payroll_item_earnings.map(&:category)).to eq(%w[regular])
    end

    it "writes identical lines once when an unchanged paycheck is recalculated, and resolves each line once" do
      first = certified_calculate!(run, worker)
      canonical = CertifiedPayroll::Lines.saved(first).map(&:canonical)
      expect(CertifiedPayroll::RateResolver).to receive(:resolve).exactly(5).times.and_call_original
      second = certified_calculate!(run, worker)
      expect(CertifiedPayroll::Lines.saved(second).map(&:canonical)).to eq(canonical)
      expect(second.certified_lines.count).to eq(5)
    end
  end

  describe "A5: entitlement removed with the switch open" do
    before do
      open_switch!
      certified_entries!(run, worker, admin, carpenter_week)
    end

    it "refuses the calculation, blocks approval with certified pay, and lets an ordinary run approve" do
      certified_calculate!(run, worker)
      unentitle!
      expect { certified_calculate!(run, worker) }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /isn't part of this company's plan/)

      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      ordinary = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_calculate!(ordinary, other, hours_worked: 8)
      expect { certified_approve!(ordinary, admin) }.not_to raise_error
    end

    it "blocks commit the same way once the add-on is removed after approval" do
      certified_calculate!(run, worker)
      certified_approve!(run, admin)
      unentitle!
      expect { PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).commit! }.to raise_error(gate_error, /isn't part of this company's plan/)
    end
  end

  describe "A6, A7, A8: refusals at calculation" do
    before do
      open_switch!
      j2
    end

    it "A6 refuses imported time-tracking hours on the same paycheck" do
      certified_entries!(run, worker, admin, carpenter_week)
      expect { certified_calculate!(run, worker, import_source: "time_tracking:aire") }
        .to raise_error(CertifiedPayroll::CalculationError, "Certified hours can't be combined with imported source hours on one paycheck.")
    end

    it "A7 names the employee, date and classification when a rate is missing" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project),
        certified_classification!(company, admin, "ELEC", "Electrician") ] ])
      expect { certified_calculate!(run, worker) }
        .to raise_error(CertifiedPayroll::RateResolver::MissingRate, /\AJoaquin Cruz, June 8, 2026, Electrician: Missing rate for ELEC/)
    end

    it "A8 accepts worksheet hours of 0 or equal to the certified total and refuses a different total" do
      certified_entries!(run, worker, admin, carpenter_week)
      expect(certified_calculate!(run, worker, hours_worked: 40).gross_pay.to_d).to eq(BigDecimal("749.20"))

      other_run = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(other_run, worker, admin, [ [ "2026-06-15", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      expect { certified_calculate!(other_run, worker, hours_worked: BigDecimal("7.5")) }
        .to raise_error(CertifiedPayroll::CalculationError,
          "Certified hours (8.00) don't match the worksheet hours (7.50) for Joaquin Cruz. Fix the certified hours grid or the worksheet, then calculate again.")
      expect(certified_calculate!(other_run, worker, hours_worked: 0).hours_worked.to_d).to eq(8)
    end

    it "A8 counts a pending in-memory bucket edit, and compares at two decimals" do
      certified_entries!(run, worker, admin, [ [ "2026-06-08", "7.1234", j2.fetch(:project), j2.fetch(:carpenter) ] ])
      item = certified_calculate!(run, worker, hours_worked: BigDecimal("7.12"))
      expect(item.hours_worked.to_d).to eq(BigDecimal("7.12"))
      expect(item.certified_lines.first.hours_worked.to_d).to eq(BigDecimal("7.1234"))
      expect(item.certified_lines.first.st_basic_amount.to_d).to eq(BigDecimal("124.52")) # 7.1234 x 17.48 = 124.517032
    end
  end

  describe "A9, A10, A11, A12: pay basis and base rate" do
    before do
      open_switch!
      j2
    end

    it "A9 blocks a salaried paycheck with entries at approval with the pay-type message, before any line message" do
      salaried = create(:employee, :salary, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, salaried, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      certified_calculate!(run, salaried)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Certified hours are entered for Ana Reyes, who is paid salary. Certified payroll pays hourly workers only for now; " \
        "remove these hours or change the pay type.")
    end

    it "A10 refuses an entry on a date the worker was salaried instead of pricing it at the salary" do
      employee = create(:employee, :salary, company: company, first_name: "Joaquin", last_name: "Cruz", pay_rate: 52_000)
      change_rates!(employee, effective_on: "2026-06-10", basis: { employment_type: "hourly" }, pay_rate: 15)
      certified_entries!(run, employee.reload, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      expect { certified_calculate!(run, employee) }.to raise_error(CertifiedPayroll::CalculationError,
        "Joaquin Cruz was paid salary on June 8, 2026. Certified hours can only be paid on dates the worker is paid hourly.")
    end

    it "A11 uses a recorded rate and a single active rate, and refuses ambiguous, inactive, undated, zero and foreign rates" do
      field = worker.employee_wage_rates.create!(label: "Field", rate: 22, is_primary: false, active: true)
      line = ->(rate = nil) { [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter), { wage_rate: rate } ] ] }

      certified_entries!(run, worker, admin, line.call)
      single = certified_calculate!(run, worker)
      expect(single.certified_lines.first).to have_attributes(employee_base_rate: 22, employee_wage_rate_id: field.id)
      expect(single.certified_lines.first.trace.dig("base_rate", "source")).to eq("single_active_wage_rate")

      worker.employee_wage_rates.create!(label: "Shop", rate: 15, is_primary: true, active: true)
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError,
        "Choose which pay rate applies to Joaquin Cruz's certified hours on June 8, 2026 (Shop 15.00, Field 22.00).")

      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      certified_entries!(run, worker, admin, line.call(field))
      expect(certified_calculate!(run, worker).certified_lines.first.trace.dig("base_rate", "source")).to eq("entry_wage_rate")

      change_rates!(worker, wage_rate_edits: [ { id: field.id, active: false } ])
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError, /pay rate Field isn't in effect on June 8, 2026/)
      change_rates!(worker, effective_on: "2026-06-02", wage_rate_edits: [ { id: field.id, active: true, rate: 0 } ])
      expect { certified_calculate!(run, worker) }.to raise_error(CertifiedPayroll::CalculationError,
        "Joaquin Cruz's pay rate on June 8, 2026 is missing or zero. Set the rate before calculating certified hours.")

      stranger = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      foreign = stranger.employee_wage_rates.create!(label: "Other", rate: 30, is_primary: true, active: true)
      expect do
        CertifiedPayrollTimeEntry.where(pay_period: run).update_all(employee_wage_rate_id: foreign.id)
      end.to raise_error(ActiveRecord::InvalidForeignKey)
    end

    it "A11 refuses an undated rate, a zero sole rate and a zero hourly rate, never replacing them with the WD base" do
      change_rates!(worker, effective_on: "2026-07-01", wage_rate_edits: [ { label: "Field", rate: 22, is_primary: false, active: true } ])
      dated = worker.employee_wage_rates.find_by!(label: "Field")
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter), { wage_rate: dated } ] ])
      expect { certified_calculate!(run, worker.reload) }.to raise_error(CertifiedPayroll::CalculationError, /isn't in effect on June 8, 2026/)

      zero_worker = create(:employee, company: company, first_name: "Rosa", last_name: "Diaz", pay_rate: 0)
      certified_entries!(run, zero_worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      expect { certified_calculate!(run, zero_worker) }.to raise_error(CertifiedPayroll::CalculationError, /Rosa Diaz's pay rate on June 8, 2026 is missing or zero/)

      zero_worker.employee_wage_rates.create!(label: "Only", rate: 0, is_primary: true, active: true)
      expect { certified_calculate!(run, zero_worker.reload) }.to raise_error(CertifiedPayroll::CalculationError, /missing or zero/)
    end

    it "A12 pays a chosen field rate of 22.00 above a 17.48 + 1.25 WD with no cash fringe" do
      worker.employee_wage_rates.create!(label: "Shop", rate: 15, is_primary: true, active: true)
      field = worker.employee_wage_rates.create!(label: "Field", rate: 22, is_primary: false, active: true)
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter), { wage_rate: field } ] ])
      line = certified_calculate!(run, worker).certified_lines.first
      expect([ line.applied_basic_rate, line.applied_cash_fringe_rate, line.st_basic_amount, line.cash_fringe_amount ])
        .to eq([ BigDecimal("22"), BigDecimal("0"), BigDecimal("176"), BigDecimal("0") ])
    end
  end

  describe "A13: minimum wage on resolved lines (7.21)" do
    let(:helper) { worker.employee_wage_rates.create!(label: "Helper", rate: 8, is_primary: false, active: true) }

    before do
      open_switch!
      worker.employee_wage_rates.create!(label: "Primary", rate: 15, is_primary: true, active: true)
      certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, nil, nil, { wage_rate: helper } ] })
    end

    it "warns on each line by work date before approval and blocks approval" do
      certified_calculate!(run, worker)
      warnings = PayrollWageWarnings.new(run.reload).send(:minimum_wage_warnings)
      expect(warnings.map { |warning| warning.fetch(:message) }.uniq.size).to eq(5)
      expect(warnings.first.fetch(:message)).to include("certified hours on 2026-06-08", "$8.00/hr is below the $9.25/hr minimum wage")
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /pay rate 8.00 on June 8, 2026 is below the 9.25 minimum wage/)
    end

    it "checks again at commit: a minimum raised after approval blocks commit, and a pay rate edited after approval is stale" do
      change_rates!(worker, wage_rate_edits: [ { id: helper.id, rate: 15 } ])
      certified_calculate!(run, worker)
      certified_approve!(run, admin)
      allow(PayrollWageWarnings).to receive(:effective_floor_on).and_return(BigDecimal("16"))
      expect { PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).commit! }
        .to raise_error(gate_error, /pay rate 15.00 on June 8, 2026 is below the 16.00 minimum wage/)
      allow(PayrollWageWarnings).to receive(:effective_floor_on).and_call_original
      change_rates!(worker, historical_correction: true, wage_rate_edits: [ { id: helper.id, rate: 8 } ])
      expect { PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).commit! }
        .to raise_error(gate_error, /Certified hours, rates or settings changed after this payroll was calculated/)
    end

    it "fails closed on an unknown federal or Guam minimum" do
      certified_calculate!(run, worker)
      stub_const("PayrollWageWarnings::FEDERAL_MINIMUM_WAGES", [].freeze)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /minimum wage on June 8, 2026 isn't on file/)
    end

    it "passes the covered variant, where the Laborer WD rate 11.45 sets the basic rate" do
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:laborer), { wage_rate: helper } ] ])
      expect(certified_calculate!(run, worker).certified_lines.first.applied_basic_rate).to eq(BigDecimal("11.45"))
      expect { certified_approve!(run, admin) }.not_to raise_error
    end
  end

  # The calculation refusal on a paycheck with native allocations or native
  # lineage runs through real native pay in native_lineage_spec.rb.
  describe "A14: native clock time" do
    before do
      open_switch!
      certified_entries!(run, worker, admin, carpenter_week)
    end

    it "refuses native apply for a marked paycheck and for entries with no paycheck" do
      apply = Timekeeping::NativePayApply.allocate
      apply.instance_variable_set(:@pay_period, run)
      row = { "employee_name" => "Joaquin Cruz", "compensable_hours" => {}, "pay_preview" => {} }
      expect(apply.send(:row_problem, row, worker, nil)).to eq([ "certified_hours",
        "Joaquin Cruz has certified hours on this payroll. Native and certified hours can't be combined yet." ])
      item = certified_calculate!(run, worker)
      CertifiedPayrollTimeEntry.where(pay_period: run).delete_all
      expect(apply.send(:row_problem, row, worker, item.reload).first).to eq("certified_hours")
    end
  end
end
