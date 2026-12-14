# frozen_string_literal: true

require "rails_helper"

# Digital W-4 plan, sections 4.2 to 4.5. Every date a W-4 governs is a pay date.
RSpec.describe W4Timing do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:employee) { create(:employee, company: company, hire_date: Date.new(2026, 1, 5)) }

  def run!(start_date, end_date, pay_date, status: "draft", **attributes)
    create(:pay_period, company: company, start_date: Date.parse(start_date), end_date: Date.parse(end_date),
      pay_date: Date.parse(pay_date), status: status, **attributes)
  end

  def elect!(effective_on, signed_on: effective_on, **attributes)
    employee.employee_w4_elections.create!({ company: company, effective_on: effective_on, filing_status: "single", w4_form_version: 2026,
      w4_signed_on: signed_on, source: "staff", reason: "Synthetic W-4", created_by: actor }.merge(attributes))
  end

  def timing(received_on, signed_on: received_on, today: received_on, **options)
    described_class.new(employee: employee, received_on: Date.parse(received_on), signed_on: Date.parse(signed_on),
      today: Date.parse(today), **options)
  end

  describe ".due_on" do
    it "is 30 days after receipt for a replacement and the day of receipt for a first W-4" do
      expect(described_class.due_on(received_on: Date.new(2026, 12, 3), first_w4: false)).to eq(Date.new(2027, 1, 2))
      expect(described_class.due_on(received_on: Date.new(2026, 12, 3), first_w4: true)).to eq(Date.new(2026, 12, 3))
    end

    it "ends a timely exempt renewal's wait the day after the old exemption's deadline" do
      deadline = W4FormEdition.fetch(2026).exempt_renewal_deadline
      expect(described_class.due_on(received_on: Date.new(2027, 2, 1), first_w4: false, exempt_deadline: deadline)).to eq(Date.new(2027, 2, 17))
      expect(described_class.due_on(received_on: Date.new(2027, 1, 10), first_w4: false, exempt_deadline: deadline)).to eq(Date.new(2027, 2, 9))
      expect(described_class.due_on(received_on: Date.new(2027, 2, 20), first_w4: false, exempt_deadline: deadline)).to eq(Date.new(2027, 3, 22))
    end

    it "never falls before January 1 for next year's edition" do
      expect(described_class.due_on(received_on: Date.new(2026, 12, 1), first_w4: false, form_year: 2027)).to eq(Date.new(2027, 1, 1))
    end
  end

  context "with an existing election (replacement)" do
    before { elect!(Date.new(2026, 1, 5)) }

    it "isolates an arrears payroll: P1 paid Dec 19 keeps the old W-4 when P2 paid Jan 2 is the target" do
      p1 = run!("2026-12-01", "2026-12-14", "2026-12-19", status: "calculated")
      p2 = run!("2026-12-15", "2026-12-28", "2027-01-02")
      timing = timing("2026-12-10")

      expect(timing).not_to be_first_w4
      target = timing.default_target
      expect(target.pay_date).to eq(Date.new(2027, 1, 2))
      expect(target.effective_on).to eq(Date.new(2026, 12, 20))
      expect(timing.targets.map(&:pay_date)).to eq([ Date.new(2026, 12, 19), Date.new(2027, 1, 2) ])
      expect(timing.targets.first).to be_recalculation_needed

      new_election = elect!(timing.validate_effective_on!(target.effective_on), signed_on: Date.new(2026, 12, 10))
      employee.employee_w4_elections.reset
      expect(employee.w4_election_on(p1.pay_date)).not_to eq(new_election)
      expect(employee.w4_election_on(p2.pay_date)).to eq(new_election)
    end

    it "never targets a payroll paid before the form was received, even when it was signed earlier" do
      run!("2026-01-01", "2026-01-14", "2026-01-20")
      later = run!("2026-01-29", "2026-02-11", "2026-02-16")
      timing = timing("2026-02-01", signed_on: "2026-01-01")

      expect(timing.targets.map(&:pay_date)).to eq([ later.pay_date ])
      expect(timing.default_target.effective_on).to eq(Date.new(2026, 2, 1))
      expect { timing.validate_effective_on!(Date.new(2026, 1, 15)) }.to raise_error(described_class::TimingError, /received/)
    end

    it "moves every run paid on the same date together" do
      run!("2026-12-01", "2026-12-14", "2026-12-19")
      run!("2026-12-01", "2026-12-14", "2026-12-19", run_purpose: "bonus")
      run!("2026-12-15", "2026-12-28", "2027-01-02")
      timing = timing("2026-12-10")

      same_day = timing.targets.first
      expect(same_day.pay_date).to eq(Date.new(2026, 12, 19))
      expect(same_day.runs.map(&:run_purpose)).to contain_exactly("regular", "bonus")
      expect(timing.default_target).to eq(same_day)
    end

    it "shows a pay date with one calculated run as needing recalculation" do
      run!("2026-12-01", "2026-12-14", "2026-12-19", status: "calculated")
      run!("2026-12-01", "2026-12-14", "2026-12-19", run_purpose: "bonus")
      expect(timing("2026-12-10").targets.first).to have_attributes(pay_date: Date.new(2026, 12, 19), recalculation_needed?: true)
    end

    it "doesn't offer a pay date with an approved or committed run, or any date before it" do
      run!("2026-12-01", "2026-12-14", "2026-12-19")
      run!("2026-12-01", "2026-12-14", "2026-12-19", status: "approved", run_purpose: "bonus")
      run!("2026-12-15", "2026-12-28", "2027-01-02")
      timing = timing("2026-12-10")

      expect(timing.latest_closed_pay_date).to eq(Date.new(2026, 12, 19))
      expect(timing.targets.map(&:pay_date)).to eq([ Date.new(2027, 1, 2) ])
      expect { timing.validate_effective_on!(Date.new(2026, 12, 19)) }.to raise_error(described_class::TimingError, /approved or committed/)
    end

    context "with correction runs" do
      let(:context) { { "version" => 1, "employee" => { "filing_status" => "single" } } }
      let(:original) { run!("2026-11-01", "2026-11-14", "2026-11-19", status: "committed") }
      let(:original_item) do
        create(:payroll_item, company: company, employee: employee, pay_period: original, calculation_context_snapshot: context,
          tax_rule_snapshot: { "w4" => { "election_id" => employee.employee_w4_elections.first.id, "election_source" => "staff" } })
      end

      before { allow(PayrollReadinessPolicy).to receive(:verified_correction_paycheck?).and_return(true) }

      it "leaves out corrective paychecks that replay the original's W-4, and voided runs" do
        corrective = run!("2026-11-01", "2026-11-14", "2026-12-19", status: "committed", cycle: "supplemental", run_purpose: "correction",
          run_purpose_source: "system_correction", includes_base_salary: false, includes_recurring_items: false,
          corrects_pay_period_id: original.id)
        create(:payroll_item, company: company, employee: employee, pay_period: corrective, correction_for_payroll_item: original_item,
          calculation_context_snapshot: context, tax_rule_snapshot: { "w4" => { "election_id" => nil, "election_source" => nil } })
        run!("2026-12-01", "2026-12-14", "2026-12-18", status: "committed", correction_status: "voided")
        timing = timing("2026-12-10")

        expect(timing.runs).to be_empty
        expect(timing.latest_closed_pay_date).to be_nil
      end

      %w[approved committed].each do |status|
        it "counts a #{status} void-and-redo, which withholds under the live election" do
          voided = run!("2026-12-22", "2027-01-04", "2027-01-04", status: "committed", correction_status: "voided")
          redo_run = run!("2026-12-22", "2027-01-04", "2027-01-04", status: status, run_purpose: "correction",
            run_purpose_source: "system_correction", correction_status: "correction", source_pay_period_id: voided.id)
          create(:payroll_item, company: company, employee: employee, pay_period: redo_run, financial_correction_origin_item: original_item,
            tax_rule_snapshot: { "w4" => { "election_id" => employee.employee_w4_elections.first.id, "election_source" => "staff" } })
          timing = timing("2026-12-03")

          expect(timing.latest_closed_pay_date).to eq(Date.new(2027, 1, 4))
          expect { timing.validate_effective_on!(Date.new(2027, 1, 2)) }.to raise_error(described_class::TimingError, /already approved or committed/)
          expect(timing.targets).to be_empty
          expect(timing.conflict.closed_runs.map(&:pay_date)).to eq([ Date.new(2027, 1, 4) ])
        end
      end
    end

    it "refuses an effective date after the 30-day hard stop" do
      timing = timing("2026-12-03")
      expect(timing.due_on).to eq(Date.new(2027, 1, 2))
      expect(timing.validate_effective_on!(Date.new(2027, 1, 2))).to eq(Date.new(2027, 1, 2))
      expect { timing.validate_effective_on!(Date.new(2027, 1, 3)) }.to raise_error(described_class::TimingError, /no later than/)
    end

    it "names the apply-by payroll and lists closed runs that would make the form late" do
      run!("2026-12-15", "2026-12-28", "2027-01-02", status: "approved")
      run!("2026-12-29", "2027-01-11", "2027-01-16")
      timing = timing("2026-12-03")

      expect(timing.apply_by.pay_date).to eq(Date.new(2027, 1, 2))
      expect(timing.closed_runs_on_or_after_due.map(&:pay_date)).to eq([ Date.new(2027, 1, 2) ])
      expect(timing.targets).to be_empty
      expect(timing.default_target).to be_nil
      expect(timing.conflict).to have_attributes(due_on: Date.new(2027, 1, 2), closed_runs: [ have_attributes(pay_date: Date.new(2027, 1, 2)) ])
    end

    it "applies a next-year form signed in December and received in January from receipt, offering the calculated run" do
      run!("2026-12-29", "2027-01-03", "2027-01-08", status: "calculated")
      run!("2027-01-04", "2027-01-10", "2027-01-15")
      timing = timing("2027-01-02", signed_on: "2026-12-28", form_year: 2027)

      expect(timing).to be_next_year_edition
      expect(timing.targets).to contain_exactly(have_attributes(pay_date: Date.new(2027, 1, 8), effective_on: Date.new(2027, 1, 2),
        recalculation_needed?: true))
      expect(timing.default_target.effective_on).to eq(Date.new(2027, 1, 2))
      expect { timing.validate_effective_on!(Date.new(2027, 1, 9)) }.to raise_error(described_class::TimingError, /takes effect on 2027-01-02/)
    end

    it "reports a conflict instead of offering a December next-year date the hard stop refuses" do
      run!("2026-12-29", "2027-01-03", "2027-01-08", status: "approved")
      timing = timing("2026-12-01", form_year: 2027)

      expect(timing.due_on).to eq(Date.new(2027, 1, 1))
      expect(timing.targets).to be_empty
      expect(timing.default_target).to be_nil
      expect(timing.conflict.closed_runs.map(&:pay_date)).to eq([ Date.new(2027, 1, 8) ])
      expect { timing.validate_effective_on!(Date.new(2027, 1, 9)) }.to raise_error(described_class::TimingError, /no later than/)
    end

    it "offers only dates its own validation accepts" do
      run!("2026-12-01", "2026-12-14", "2026-12-19", status: "calculated")
      run!("2026-12-15", "2026-12-28", "2027-01-02")
      [ timing("2026-12-10"), timing("2026-12-10", form_year: 2027) ].each do |timing|
        timing.targets.each { |target| expect(timing.validate_effective_on!(target.effective_on)).to eq(target.effective_on) }
      end
    end

    it "lets a predicted scheduled pay date set the last pay date left on the old W-4" do
      create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 2,
        period_anchor_date: Date.new(2026, 12, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, confirmed_by: actor)
      saved = run!("2026-12-29", "2027-01-11", "2027-01-16")
      timing = timing("2026-12-10")

      expect(timing).to be_predictable
      predicted = timing.runs.select(&:predicted?).map(&:pay_date)
      # Predictions follow the payday rule a new company uses (keep_in_calendar_year):
      # Sat Dec 19 is paid Fri Dec 18, and Sat Jan 2 (Fri Jan 1 a holiday, Thu Dec 31
      # in the prior year) is paid Mon Jan 4, 7 days after the period ends.
      expect(predicted).to include(Date.new(2026, 12, 18), Date.new(2027, 1, 4))
      expect(predicted).not_to include(saved.pay_date)
      target = timing.targets.find { |candidate| candidate.pay_date == saved.pay_date }
      expect(target.effective_on).to eq(Date.new(2027, 1, 5))
      expect(timing.default_target.pay_date).to eq(Date.new(2026, 12, 18))
    end

    it "predicts a weekly apply-by payroll from the start weekday without an anchor" do
      create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly",
        period_start_weekday: 0, period_anchor_date: nil, confirmed_by: actor)
      result = timing("2026-12-10", first_w4: false)

      expect(result).to be_predictable
      expect(result.apply_by).to have_attributes(pay_date: Date.new(2027, 1, 14))
      expect(result.apply_by.runs).to contain_exactly(have_attributes(
        start_date: Date.new(2027, 1, 3), end_date: Date.new(2027, 1, 9), predicted?: true
      ))
    end

    it "predicts semimonthly apply-by payrolls across a February month end" do
      create(:company_pay_schedule, company: company, confirmed_by: actor)
      timing = timing("2027-01-25")

      expect(timing.due_on).to eq(Date.new(2027, 2, 24))
      expect(timing.apply_by).to have_attributes(pay_date: Date.new(2027, 3, 5))
      expect(timing.apply_by.runs).to contain_exactly(have_attributes(start_date: Date.new(2027, 2, 16), end_date: Date.new(2027, 2, 28)))
      expect(timing.apply_by.runs).to all(be_predicted)
      # Sat Feb 20 is paid on the previous business day under the payday rule.
      expect(timing("2027-01-20").apply_by.pay_date).to eq(Date.new(2027, 2, 19))
    end

    it "keeps predicting the scheduled pay date for a company that predates the payday rule" do
      company.update!(payday_rule_baseline: "no_shift")
      create(:company_pay_schedule, company: company, confirmed_by: actor)

      expect(timing("2027-01-20").apply_by.pay_date).to eq(Date.new(2027, 2, 20))
      expect(timing("2027-01-25").apply_by.pay_date).to eq(Date.new(2027, 3, 5))
    end

    it "predicts from a schedule version that starts after receipt" do
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2027, 2, 1))
      timing = timing("2027-01-20")

      expect(timing).to be_predictable
      # Sat Feb 20 moves to Fri Feb 19 under the payday rule.
      expect(timing.apply_by).to have_attributes(pay_date: Date.new(2027, 2, 19))
    end

    it "measures coverage from a saved run's moved pay date and offers the next payroll staff create" do
      automatic = create(:company_pay_schedule, company: company, confirmed_by: actor, ends_on: Date.new(2027, 1, 15))
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2027, 1, 16),
        period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)
      expect(automatic.scheduled_pay_date_for(Date.new(2027, 1, 15))).to eq(Date.new(2027, 1, 20))
      run!("2027-01-01", "2027-01-15", "2027-01-19", status: "approved")
      timing = timing("2026-12-21")

      expect(timing.due_on).to eq(Date.new(2027, 1, 20))
      expect(timing.validate_effective_on!(Date.new(2027, 1, 20))).to eq(Date.new(2027, 1, 20))
      expect(timing).not_to be_predictable
      expect(timing.runs.map(&:pay_date)).not_to include(Date.new(2027, 1, 20))
      expect(timing.conflict).to be_nil
      expect(timing.targets).to contain_exactly(have_attributes(pay_date: nil, effective_on: Date.new(2027, 1, 20)))
    end

    it "doesn't let a prediction after a manual schedule gap stand in for the next payroll" do
      create(:company_pay_schedule, company: company, confirmed_by: actor, ends_on: Date.new(2027, 2, 15),
        period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)
      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2027, 2, 16))
      timing = timing("2027-01-05")

      expect(timing.due_on).to eq(Date.new(2027, 2, 4))
      expect(timing.runs.map(&:pay_date)).not_to include(Date.new(2027, 3, 5))
      expect(timing).not_to be_predictable
      expect(timing.apply_by).to be_nil
      expect(timing.default_target).to have_attributes(pay_date: nil, effective_on: Date.new(2027, 1, 5))
      expect(timing.conflict).to be_nil

      manual = run!("2027-01-16", "2027-01-31", "2027-02-10")
      timing = timing("2027-01-05")
      expect(timing.apply_by).to have_attributes(pay_date: manual.pay_date)
      expect(timing.default_target).to have_attributes(pay_date: manual.pay_date)
    end

    it "keeps scanning past a short predictable schedule version with no complete period (issue #736)" do
      create(:company_pay_schedule, company: company, confirmed_by: actor,
        effective_on: Date.new(2027, 1, 10), ends_on: Date.new(2027, 1, 15))
      create(:company_pay_schedule, company: company, confirmed_by: actor,
        effective_on: Date.new(2027, 2, 1))
      timing = timing("2027-01-12")

      expect(timing.due_on).to eq(Date.new(2027, 2, 11))
      expect(timing).to be_predictable
      # Sat Feb 20 moves to Fri Feb 19 under the payday rule.
      expect(timing.apply_by).to have_attributes(pay_date: Date.new(2027, 2, 19))
      expect(timing.default_target).to have_attributes(pay_date: Date.new(2027, 2, 19), effective_on: Date.new(2027, 1, 12))
    end

    it "falls back to saved runs when the schedule can't be predicted" do
      run!("2026-11-01", "2026-11-30", "2026-12-05", status: "committed")
      timing = timing("2026-12-03", today: "2026-12-24")

      expect(timing).not_to be_predictable
      expect(timing.apply_by).to be_nil
      expect(timing.default_target).to have_attributes(pay_date: nil, effective_on: Date.new(2026, 12, 6))
      expect(timing.attention_on).to eq(Date.new(2026, 12, 24))
      expect(timing).to be_attention_needed

      run!("2026-12-01", "2026-12-31", "2027-01-05")
      expect(timing("2026-12-03", today: "2026-12-24")).not_to be_attention_needed
    end

    it "takes next year's edition from January 1, never before the day after a closed pay date" do
      expect(timing("2026-12-10", form_year: 2027).default_target.effective_on).to eq(Date.new(2027, 1, 1))

      run!("2026-12-15", "2026-12-28", "2027-01-02", status: "approved")
      next_year = timing("2026-12-10", form_year: 2027, exempt_deadline: W4FormEdition.fetch(2026).exempt_renewal_deadline)
      expect(next_year.default_target.effective_on).to eq(Date.new(2027, 1, 3))
      expect { next_year.validate_effective_on!(Date.new(2026, 12, 31)) }.to raise_error(described_class::TimingError)
    end
  end

  context "with no W-4 yet, or only default withholding (first W-4)" do
    let(:employee) { create(:employee, company: company, hire_date: Date.new(2026, 12, 1)) }

    it "applies a new hire's form from the day it was signed and received when that's after the hire date" do
      elect!(Date.new(2026, 12, 1), signed_on: nil, source: "default_withholding")
      run!("2026-12-01", "2026-12-14", "2026-12-19")
      timing = timing("2026-12-05")

      expect(timing).to be_first_w4
      expect(timing.due_on).to eq(Date.new(2026, 12, 5))
      expect(timing.targets).to contain_exactly(have_attributes(pay_date: Date.new(2026, 12, 19), effective_on: Date.new(2026, 12, 5)))
      expect(timing.apply_by.pay_date).to eq(Date.new(2026, 12, 19))
    end

    it "starts after a payroll committed since receipt, which keeps default withholding" do
      run!("2026-11-24", "2026-12-07", "2026-12-12", status: "committed")
      run!("2026-12-08", "2026-12-21", "2026-12-26")
      timing = timing("2026-12-05", today: "2026-12-14")

      expect(timing.default_target).to have_attributes(pay_date: Date.new(2026, 12, 26), effective_on: Date.new(2026, 12, 13))
      expect(timing.validate_effective_on!(Date.new(2026, 12, 13))).to eq(Date.new(2026, 12, 13))
    end

    it "accepts only its one effective date" do
      timing = timing("2027-04-01")
      expect(timing.default_target.effective_on).to eq(Date.new(2027, 4, 1))
      expect(timing.validate_effective_on!(Date.new(2027, 4, 1))).to eq(Date.new(2027, 4, 1))
      expect { timing.validate_effective_on!(Date.new(2027, 4, 8)) }.to raise_error(described_class::TimingError, /takes effect on 2027-04-01/)
    end

    it "applies a new hire's next-year first W-4 from the hire date when that's after January 1" do
      late_hire = create(:employee, company: company, hire_date: Date.new(2027, 1, 15))
      timing = described_class.new(employee: late_hire, received_on: Date.new(2026, 12, 22), form_year: 2027, today: Date.new(2026, 12, 22))

      expect(timing).to be_first_w4
      expect(timing).to be_next_year_edition
      expect(timing.default_target.effective_on).to eq(Date.new(2027, 1, 15))
      expect { timing.validate_effective_on!(Date.new(2027, 1, 1)) }.to raise_error(described_class::TimingError, /takes effect on 2027-01-15/)
    end

    it "never takes effect before the hire date" do
      timing = timing("2026-11-20", first_w4: true)
      expect(timing.default_target.effective_on).to eq(Date.new(2026, 12, 1))
    end
  end
end
