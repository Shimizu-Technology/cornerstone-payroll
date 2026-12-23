# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §10 groups C (freshness), D
# (period rules), E (overtime and split weeks), F (corrections, lineage and
# reversal) and G (switch-off cleanup), through the real lifecycle,
# correction and reversal services.
RSpec.describe "Certified payroll FinalGate (CP-1.3a §10 C-G)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:stale) { "Joaquin Cruz: Certified hours, rates or settings changed after this payroll was calculated. Recalculate it, then approve." }

  def week(days, hours, project: j2.fetch(:project), classification: j2.fetch(:carpenter), month: "06")
    days.map { |day| [ format("2026-#{month}-%02d", day), hours, project, classification ] }
  end

  def private_week(days, hours) = week(days, hours, project: nil, classification: nil)

  def void!(target)
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: target.reload, actor: admin, reason: "Synthetic void",
      acknowledge_later_runs: true)
  end

  def correction!(target, **dates)
    PayPeriodCorrectionService.create_correction_run!(source_pay_period: target.reload, actor: admin, reason: "Redo the week", **dates)
  end

  # A two-day off-cycle run inside the week of June 7.
  def off_cycle_run!(start_date, end_date = (Date.iso8601(start_date) + 1).iso8601)
    weekly_run!(company, start_date, end_date, "2026-06-19", run_purpose: "bonus")
  end

  def unentitle!
    PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Spec plan without the add-on")
      .assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])
  end

  before { open_certified_switch!(company, admin) }

  describe "C: freshness and completeness (F1)" do
    before { certified_entries!(run, worker, admin, week(8..12, 8)) }

    it "C1 blocks after a rate, entry, setup or base-rate change until recalculated" do
      certified_calculate!(run, worker)
      rate = CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter))
      rate.update!(fringe_hourly_rate: "1.50")
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, stale)
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.not_to raise_error

      PayPeriodLifecycleService.new(pay_period: run.reload, actor: admin).unapprove!(reason: "Change the hours after approval")
      CertifiedPayrollTimeEntry.where(pay_period: run).first.update!(hours_worked: 7)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, stale)
      certified_calculate!(run, worker)

      # A layer added with no wage determination is a missing rate (CP-1.4).
      certified_layer!(j2.fetch(:project), admin, regime_key: "govguam_ch55", effective_on: Date.new(2026, 6, 1))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        /\AJoaquin Cruz, June 8, 2026, Carpenter \(Form Work Only\): Missing WD for govguam_ch55 layer \d+ on 2026-06-08\. Fix the rate on the project's wage determination, then recalculate this payroll\.\z/)
    end

    it "C1 blocks a pay-basis change with the pay-type message" do
      certified_calculate!(run, worker)
      EmployeeCompensationChangeService.new(employee: worker, actor: admin, source: "staff", reason: "Moved to salary",
        effective_on: "2026-06-01", basis: { employment_type: "salary" }, pay_rate: 52_000).call!
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /Joaquin Cruz, who is paid salary/)
    end

    it "C2 blocks a stray ordinary row and a deleted cash fringe row with gross and net reduced to match" do
      item = certified_calculate!(run, worker)
      item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", hours: 0, rate: 15, amount: 0)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, stale)

      item = certified_calculate!(run, worker)
      fringe = item.payroll_item_earnings.find_by!(category: "prevailing_wage_cash_fringe")
      fringe.destroy!
      item.update_columns(gross_pay: item.gross_pay - 50, net_pay: item.net_pay - 50)
      expect { PayrollEarningsRounding.validate!(item.reload) }.not_to raise_error
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, stale)
    end

    it "C3 blocks a marked paycheck once the switch is off, with the way out" do
      certified_calculate!(run, worker)
      close_certified_switch!(company, admin)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, "Turn certified payroll back on, or reset certified pay for Joaquin Cruz.")
    end

    it "C4 blocks entries with no paycheck, and the default roster includes certified employees" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, other, admin, week([ 8 ], 8))
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Ana Reyes has certified hours on this payroll but no paycheck. Add Ana Reyes to the payroll and calculate it.")
      expect(PayPeriodDefaultRoster.new(run.reload).employee_ids).to include(worker.id, other.id)
      run.pay_period_excluded_employees.create!(employee: other, excluded_by: admin)
      expect(PayPeriodDefaultRoster.new(run.reload).employee_ids).not_to include(other.id)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /Ana Reyes has certified hours on this payroll but no paycheck/)
    end
  end

  describe "D: period rules (F2)" do
    it "D1 and D2 block entries stranded by new dates and a 14-day run on a DBRA project (7.18)" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_calculate!(run, worker)
      run.update_columns(start_date: Date.new(2026, 6, 9), end_date: Date.new(2026, 6, 15))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /Certified hours on June 8, 2026 fall outside/)
      run.update_columns(start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /requires weekly pay, but this pay period runs 14 days/)
    end

    context "with a biweekly 5801 project" do
      let(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-G", name: "Project G", contractor_role: "prime", created_by: admin) }
      let(:biweekly) { weekly_run!(company, "2026-06-07", "2026-06-20", "2026-06-26") }
      let(:tech) { certified_classification!(company, admin, "TECH", "Technician") }

      before do
        layer = certified_layer!(project, admin, regime_key: "govguam_5gca_5801")
        certified_rate!(certified_wd!(layer, admin, number: "GU20260001", modification: "0", effective_on: Date.new(2026, 1, 1)), tech, admin,
          basic: "15.3333", fringe: "1.1111")
        certified_entries!(biweekly, worker, admin, [ [ "2026-06-08", "2.5", project, tech ], [ "2026-06-15", "2.5", project, tech ] ])
      end

      it "D3 blocks once a Ch. 55 layer is added after calculation" do
        certified_calculate!(biweekly, worker)
        CertifiedPayroll::Setup.add_regime!(project: project, actor: admin, attrs: { regime_key: "govguam_ch55", effective_on: "2026-06-01" })
        expect { certified_approve!(biweekly, admin) }.to raise_error(gate_error, /Ch\. 55|requires weekly pay/)
      end

      it "D4 doesn't block weekly pay for an H-2B layer, at entry or at the gate" do
        certified_layer!(project, admin, regime_key: "guam_h2b_ccpwr")
        batch = CertifiedPayroll::TimeEntries::Batch.new(pay_period: biweekly, lines: [
          CertifiedPayroll::TimeEntries::Line.new(line: 1, employee_id: worker.id, work_date: "2026-06-09", hours_worked: "1",
            project_id: project.id, classification_id: tech.id, errors: [], warnings: [])
        ])
        expect(batch.line_errors).to eq([])
        expect(CertifiedPayroll::TimeEntries.weekly_pay_problems(start_date: biweekly.start_date, end_date: biweekly.end_date,
          project: project, work_date: Date.new(2026, 6, 9))).to eq([])
      end
    end

    it "D5 refuses a correction run whose new dates strand an entry or break weekly pay, before the run exists" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
      void!(run)
      expect { correction!(run, new_start_date: Date.new(2026, 6, 9), new_end_date: Date.new(2026, 6, 13)) }
        .to raise_error(PayPeriodCorrectionService::InvalidStateError,
          "Certified hours on June 8, 2026 fall outside the new dates. Keep the original dates or move those hours first.")
      expect { correction!(run, new_start_date: Date.new(2026, 6, 7), new_end_date: Date.new(2026, 6, 18)) }
        .to raise_error(PayPeriodCorrectionService::InvalidStateError, /requires weekly pay, but this pay period runs 12 days/)
      expect(PayPeriod.where(source_pay_period_id: run.id)).to be_empty
    end
  end

  describe "E: overtime and split weeks (F3)" do
    # CP-1.3b: a week over 40 on one certified paycheck pays overtime and
    # passes; the same hours split across two payrolls still block (G5).
    it "E1 passes 40 h, pays overtime on 40.25 h on one paycheck, and blocks 40.25 h split across two payrolls" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_calculate!(run, worker)
      expect { certified_approve!(run, admin) }.not_to raise_error

      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes", pay_rate: 15)
      second = weekly_run!(company, "2026-06-14", "2026-06-20", "2026-06-26")
      certified_entries!(second, other, admin, week(15..19, 8) + [ [ "2026-06-20", "0.25", nil, nil ] ])
      item = certified_calculate!(second, other)
      # RR = (40 x 17.48 + 0.25 x 15.00) / 40.25 = 702.95 / 40.25; premium 0.25 x 0.5 x RR = 2.1830... -> 2.18.
      expect([ item.hours_worked, item.overtime_hours ]).to eq([ 40, BigDecimal("0.25") ])
      expect(item.certified_lines.sum(:ot_premium_amount)).to eq(BigDecimal("2.18"))
      expect { certified_approve!(second, admin) }.not_to raise_error

      third = weekly_run!(company, "2026-06-21", "2026-06-27", "2026-07-03")
      certified_entries!(third, other, admin, week(22..26, 8))
      certified_calculate!(third, other)
      extra = weekly_run!(company, "2026-06-26", "2026-06-27", "2026-07-03", run_purpose: "bonus")
      certified_entries!(extra, other, admin, [ [ "2026-06-27", "0.25", nil, nil ] ])
      certified_calculate!(extra, other)
      message = "Ana Reyes worked 40.25 hours in the week of June 21, 2026. Overtime on certified payroll is paid only when all of " \
        "the week's hours are certified hours on one payroll, so this payroll can't be approved."
      expect { certified_approve!(third, admin) }.to raise_error(gate_error, message)
      expect { certified_approve!(extra, admin) }.to raise_error(gate_error, message)
    end

    it "E2 blocks a certified run and an ordinary run in one week in both approval orders, and a run created after commit" do
      certified_entries!(run, worker, admin, week(8..12, 7))
      certified_calculate!(run, worker)
      ordinary = off_cycle_run!("2026-06-12")
      certified_calculate!(ordinary, worker, hours_worked: 10)
      expect { certified_approve!(ordinary, admin) }.to raise_error(gate_error, /worked 45.00 hours in the week of June 7, 2026/)
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /worked 45.00 hours/)

      PayrollItem.find_by!(pay_period: ordinary, employee: worker).destroy!
      certified_commit!(run, admin)
      later = off_cycle_run!("2026-06-12")
      certified_calculate!(later, worker, hours_worked: 2)
      expect { certified_approve!(later, admin) }.to raise_error(gate_error, /week of June 7, 2026 is on two payrolls: June 7–13 \(regular\) and June 12–13 \(off-cycle\)/)
    end

    it "E3 counts a switch-off paycheck by its ordinary hours, before and after the switch comes back" do
      certified_entries!(run, worker, admin, private_week(8..12, 7))
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
      ordinary = off_cycle_run!("2026-06-12")
      certified_entries!(ordinary, worker, admin, private_week([ 13 ], 2))
      close_certified_switch!(company, admin)
      certified_calculate!(ordinary, worker, hours_worked: 10)
      expect { certified_approve!(ordinary, admin) }.to raise_error(gate_error, /worked 45.00 hours/)
      expect { certified_commit!(ordinary, admin) }.to raise_error(gate_error, /worked 45.00 hours/)

      week_problem = lambda do |switch_on|
        CertifiedPayroll::OvertimeWeek.new(company: company, employee_id: worker.id, week_start: Date.new(2026, 6, 7), switch_on: switch_on).problem
      end
      ordinary.update_columns(status: "committed", committed_at: Time.current) # As if it had been committed with fewer hours elsewhere.
      open_certified_switch!(company, admin)
      expect(week_problem.call(true)).to include("worked 45.00 hours")
    end

    it "E4 blocks the regular run while an uncalculated sibling holds a covered entry (7.10)" do
      certified_entries!(run, worker, admin, week([ 8 ], 8))
      certified_calculate!(run, worker)
      sibling = off_cycle_run!("2026-06-09")
      certified_entries!(sibling, worker, admin, week([ 9 ], 8))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /is on two payrolls/)
    end

    it "E6 doesn't count a paycheck with no hours, and E8 ignores voided, reversed, retired and parallel runs" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_calculate!(run, worker)
      bonus = off_cycle_run!("2026-06-12")
      certified_calculate!(bonus, worker, bonus: 100)
      expect { certified_approve!(run, admin) }.not_to raise_error

      # A retired_history run needs a historical import batch (pay_periods_history_retirement), so the scope is checked directly.
      expect(CertifiedPayroll::FinalGate.included_runs(company.id).to_sql).to include("\"pay_periods\".\"status\" != 'retired_history'")
      [ { correction_status: "voided" }, { parallel_run: true } ].each do |excluded|
        extra = off_cycle_run!("2026-06-12")
        item = certified_calculate!(extra, worker, hours_worked: 8)
        extra.update_columns(excluded)
        check = CertifiedPayroll::OvertimeWeek.new(company: company, employee_id: worker.id, week_start: Date.new(2026, 6, 7), switch_on: true)
        expect(check.problem).to be_nil, excluded.inspect
        item.destroy! if excluded[:correction_status].nil?
      end
      reversed = off_cycle_run!("2026-06-12")
      certified_calculate!(reversed, worker, hours_worked: 8)
        .update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Paid in error")
      expect(CertifiedPayroll::OvertimeWeek.new(company: company, employee_id: worker.id, week_start: Date.new(2026, 6, 7), switch_on: true).problem).to be_nil
    end

    it "E9 fixes a split covered week by moving the entry; B needs Reset (7.10)" do
      certified_entries!(run, worker, admin, week([ 8 ], 8))
      certified_calculate!(run, worker)
      sibling = off_cycle_run!("2026-06-09")
      certified_entries!(sibling, worker, admin, week([ 9 ], 8))
      sibling_item = certified_calculate!(sibling, worker)
      expect(sibling_item.gross_pay.to_d).to eq(BigDecimal("149.84"))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /is on two payrolls/)
      expect { certified_approve!(sibling, admin) }.to raise_error(gate_error, /is on two payrolls/)

      CertifiedPayrollTimeEntry.where(pay_period: sibling).delete_all
      certified_entries!(run.tap { |target| target.update!(status: "draft") }, worker, admin, week([ 9 ], 8))
      expect(certified_calculate!(run, worker).gross_pay.to_d).to eq(BigDecimal("299.68"))
      expect { certified_approve!(run, admin) }.not_to raise_error
      # B's paycheck is still marked, so F1(c) blocks B until Reset.
      expect { certified_approve!(sibling, admin) }.to raise_error(gate_error, /certified hours were removed after this paycheck was calculated/)
      CertifiedPayroll::ResetPay.call!(payroll_item: sibling_item, actor: admin, reason: "Tuesday moved to the regular run")
      certified_calculate!(sibling, worker, bonus: 50)
      expect { certified_approve!(sibling, admin) }.not_to raise_error
    end

    it "E10 warns about offset weekly and semimonthly schedules, not aligned weekly ones" do
      schedule = create(:company_pay_schedule, company: company, confirmed_by: admin, effective_on: Date.new(2026, 1, 1), frequency: "weekly",
        period_rule: "weekly", period_start_weekday: 0, period_anchor_date: Date.new(2026, 6, 7), pay_date_offset_days: 6)
      expect(CertifiedPayroll::ScheduleAlignment.warning(company, from: Date.new(2026, 6, 7))).to be_nil
      schedule.update_columns(period_start_weekday: 1, period_anchor_date: Date.new(2026, 6, 8))
      expect(CertifiedPayroll::ScheduleAlignment.warning(company, from: Date.new(2026, 6, 8))).to start_with(CertifiedPayroll::ScheduleAlignment::WARNING)
      schedule.update_columns(frequency: "semimonthly", period_rule: "semimonthly", period_start_weekday: nil)
      expect(CertifiedPayroll::ScheduleAlignment.warning(company, from: Date.new(2026, 6, 1))).to include("Jun 1–Jun 15")
    end

    it "E10 projects twice-a-month-on-set-weekdays schedules from their own calendar (review round 1)" do
      schedule = create(:company_pay_schedule, company: company, confirmed_by: admin, effective_on: Date.new(2026, 1, 1), frequency: "weekly",
        period_rule: "weekly", period_start_weekday: 0, period_anchor_date: Date.new(2026, 6, 7), pay_date_offset_days: 6)
      # 2nd and 4th Wednesday paydays, four days after the period ends: every period ends on a Saturday.
      schedule.update_columns(frequency: "semimonthly", period_rule: "semimonthly_nth_weekdays", period_start_weekday: nil, period_anchor_date: nil,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 4, semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4)
      expect(CertifiedPayroll::ScheduleAlignment.project(schedule.reload, Date.new(2026, 6, 1)).first).to eq([ Date.new(2026, 5, 24), Date.new(2026, 6, 6) ])
      expect(CertifiedPayroll::ScheduleAlignment.warning(company, from: Date.new(2026, 6, 1))).to be_nil

      schedule.update_columns(pay_date_offset_days: 0)
      expect(CertifiedPayroll::ScheduleAlignment.warning(company, from: Date.new(2026, 6, 1))).to start_with(CertifiedPayroll::ScheduleAlignment::WARNING)
    end
  end

  describe "F: corrections, lineage and reversal" do
    def commit_certified_week!
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_calculate!(run, worker)
      certified_commit!(run, admin)
    end

    it "F1 voids and replaces with the switch on (7.11): entries copied, 749.20 again, approves" do
      commit_certified_week!
      void!(run)
      replacement = correction!(run)
      item = certified_calculate!(replacement, worker)
      expect([ item.gross_pay.to_d, item.hours_worked.to_d, item.certified_lines.count ]).to eq([ BigDecimal("749.20"), 40, 5 ])
      expect { certified_approve!(replacement, admin) }.not_to raise_error
    end

    it "F2 refuses void, correction-run creation, reopen and the override path with the switch off or unentitled" do
      commit_certified_week!
      close_certified_switch!(company, admin)
      message = PayPeriodCorrectionService::CERTIFIED_SWITCH_MESSAGE
      expect { void!(run) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, message)
      expect { PayPeriodCorrectionService.reopen_unpaid!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Reopen") }
        .to raise_error(PayPeriodCorrectionService::InvalidStateError, message)
      open_certified_switch!(company, admin)
      void!(run)
      unentitle!
      expect { correction!(run) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, message)
    end

    it "F3, F4 and F5 apply lineage to deleted, removed and ordinary-paid lineage employees" do
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(run, worker, admin, week(8..12, 8))
      certified_entries!(run, other, admin, week(8..9, 8))
      certified_calculate!(run, worker)
      certified_calculate!(run, other)
      certified_commit!(run, admin)
      void!(run)
      replacement = correction!(run)

      PayrollItem.find_by!(pay_period: replacement, employee: other).destroy!
      CertifiedPayrollTimeEntry.where(pay_period: replacement, employee: other).delete_all
      certified_calculate!(replacement, worker)
      expect { certified_approve!(replacement, admin) }.not_to raise_error # F4: Ana was removed, so she doesn't block the crew.
      PayPeriodLifecycleService.new(pay_period: replacement.reload, actor: admin).unapprove!(reason: "Pay Ana ordinary hours")

      certified_calculate!(replacement, other, hours_worked: 16)
      expect { certified_approve!(replacement, admin) }.to raise_error(gate_error,
        "Ana Reyes's pay on this correction replaces certified pay. Turn certified payroll back on and recalculate Ana Reyes.")

      close_certified_switch!(company, admin)
      PayrollItem.find_by!(pay_period: replacement, employee: worker).then { |item| CertifiedPayroll::ResetPay.call!(payroll_item: item, actor: admin, reason: "Re-add") }
      PayrollItem.find_by!(pay_period: replacement, employee: worker).destroy!
      expect { certified_calculate!(replacement, worker, hours_worked: 40) }.to raise_error(CertifiedPayroll::CalculationError,
        "This correction replaces a certified paycheck. Turn certified payroll back on to calculate it.")
    end

    it "F7 refuses an individual reversal of certified pay with the switch off, and allows it with the switch on" do
      commit_certified_week!
      item = PayrollItem.find_by!(pay_period: run, employee: worker)
      close_certified_switch!(company, admin)
      expect { ReversePaycheckService.call(payroll_item: item, actor: admin, reason: "Paid to the wrong person") }
        .to raise_error(ArgumentError, /Turn certified payroll back on to reverse this paycheck/)
      open_certified_switch!(company, admin)
      expect { ReversePaycheckService.call(payroll_item: item.reload, actor: admin, reason: "Paid to the wrong person") }.not_to raise_error
      expect(item.reload.payroll_reversed_at).to be_present
    end

    describe "F8, F9 and E7: correction services on a certified paycheck" do
      before { commit_certified_week! }

      let(:item) { PayrollItem.find_by!(pay_period: run, employee: worker) }

      it "F9 ReplaceCheckService passes withholding-only and an echo, and refuses changed hours" do
        expect { ReplaceCheckService.preview(payroll_item: item, corrected_inputs: { additional_withholding: 5 }) }.not_to raise_error
        expect { ReplaceCheckService.preview(payroll_item: item, corrected_inputs: { hours_worked: 40, overtime_hours: 0, additional_withholding: 5 }) }
          .not_to raise_error
        expect { ReplaceCheckService.preview(payroll_item: item, corrected_inputs: { hours_worked: 38 }) }
          .to raise_error(ReplaceCheckService::InvalidInputError, CertifiedPayroll::CorrectionInputs::MESSAGE)
      end

      it "F8 IssueCorrectivePaycheckService passes withholding-only and an unchanged echo, and refuses changed hours" do
        preview = ->(inputs) { IssueCorrectivePaycheckService.preview(original_pay_period: run, employee: worker, corrected_inputs: inputs) }
        expect { preview.call({ additional_withholding: 5 }) }.not_to raise_error
        expect { preview.call({ hours_worked: 40, additional_withholding: 5 }) }.not_to raise_error
        expect { preview.call({ hours_worked: 45 }) }
          .to raise_error(IssueCorrectivePaycheckService::UnsupportedEmployeeError, CertifiedPayroll::CorrectionInputs::MESSAGE)
        supplemental, = IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker,
          corrected_inputs: { bonus: 25 }, pay_date: Date.new(2026, 6, 26), reason: "Add the missed safety bonus", actor: admin)
        expect(supplemental.reload).to be_committed
      end

      it "E7 refuses corrections that push an ordinary paycheck in a certified week over 40" do
        ordinary = off_cycle_run!("2026-06-12")
        ordinary_item = certified_calculate!(ordinary, worker, hours_worked: 0, bonus: 50)
        certified_commit!(ordinary, admin)
        expect {
          IssueCorrectivePaycheckService.issue!(original_pay_period: ordinary, employee: worker, corrected_inputs: { hours_worked: 5 },
            pay_date: Date.new(2026, 6, 26), reason: "Add five worked hours", actor: admin)
        }.to raise_error(IssueCorrectivePaycheckService::InvalidStateError, /worked 45.00 hours in the week of June 7, 2026/)
        expect(ordinary_item.reload.correction_payroll_items).to be_empty
      end
    end
  end

  describe "G: switch-off cleanup" do
    it "G1 and G3 treat switch-off draft entries on an unmarked paycheck as no certified evidence" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      close_certified_switch!(company, admin)
      item = certified_calculate!(run, worker, hours_worked: 40)
      expect([ item.gross_pay.to_d, item.certified_calculated_at ]).to eq([ BigDecimal("600"), nil ])
      expect { certified_approve!(run, admin) }.not_to raise_error

      fresh = off_cycle_run!("2026-06-12")
      other = create(:employee, company: company, first_name: "Ana", last_name: "Reyes")
      certified_entries!(fresh.tap { nil }, other, admin, []) # Nothing certified for Ana.
      certified_calculate!(fresh, other, hours_worked: 8)
      expect { certified_approve!(fresh, admin) }.not_to raise_error
    end

    it "G2 discards entries with the switch off, audited, so the run can be deleted" do
      certified_entries!(run, worker, admin, week(8..12, 8))
      close_certified_switch!(company, admin)
      expect { run.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
      removed = CertifiedPayroll::TimeEntries.discard!(pay_period: run.reload, employee_ids: [ worker.id ], actor: admin, reason: "Switch is off")
      expect(removed).to eq(5)
      audit = AuditLog.find_by!(action: "certified_payroll_time_entries#discard", record_id: run.id)
      expect(audit.metadata.dig("before_values", "entries").size).to eq(5)
      expect(audit.metadata["reason"]).to eq("Switch is off")
      expect { run.reload.destroy! }.not_to raise_error
    end
  end
end
