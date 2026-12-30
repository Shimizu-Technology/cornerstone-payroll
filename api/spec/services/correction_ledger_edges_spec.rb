# frozen_string_literal: true

require "rails_helper"

# p2.33: corrective paychecks must never leave year-to-date Social Security,
# Medicare or the corrected paycheck itself wrong.
RSpec.describe "Corrective paycheck ledger edges", :check_write_guard do
  include FicaHistoryHelpers

  let!(:tax_table) { create(:tax_table, tax_year: 2026, ss_wage_base: 184_500) }
  let(:company) { create(:company, auto_create_fit_check: false) }
  let(:employee) { create(:employee, company: company, department: create(:department, company: company), pay_rate: 15) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:authorization) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

  def period(date)
    day = Date.parse(date)
    create(:pay_period, :committed, company: company, start_date: day - 18, end_date: day - 5, pay_date: day)
  end

  def commit_item(period, gross, **attributes)
    item = period.payroll_items.build(employee: employee, company: company, employment_type: "hourly", pay_rate: 15,
      hours_worked: 0, bonus: gross, **attributes)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    employee.ytd_totals_for(2026).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(item)
    item.reload
  end

  def correct!(original, inputs, pay_date)
    IssueCorrectivePaycheckService.issue!(original_pay_period: original.pay_period, employee: employee,
      corrected_inputs: inputs, pay_date: pay_date, reason: "Verified corrected amount", actor: actor)
  end

  # New pay cuts for someone over the Social Security limit are refused; the
  # ledger still has to handle ones already on record from before.
  def cuts_on_record_from_before!
    allow_any_instance_of(IssueCorrectivePaycheckService).to receive(:validate_pay_cut_quarter!)
  end

  def void!(pay_period)
    PayPeriodCorrectionService.void!(authorization: authorization, pay_period: pay_period, actor: actor,
      reason: "Reverse this correction", acknowledge_later_runs: true)
  end

  def year_ledger
    EmployeeYearFicaContext.reportable_items(employee: employee, year: 2026)
  end

  def void_preview(pay_period)
    PayrollRevisionPaymentPreflight.new(pay_period: pay_period.reload).call
  end

  def ss_wages
    year_ledger.sum(:social_security_taxable_wages) + year_ledger.sum(:social_security_taxable_tips)
  end

  def refused_with(*fragments)
    raise_error(PayPeriodCorrectionService::InvalidStateError) { |error| expect(error.message).to include(*fragments) }
  end

  FIGURES = %i[gross_pay net_pay bonus reported_tips social_security_taxable_wages social_security_taxable_tips medicare_taxable_wages
    additional_medicare_taxable_wages social_security_tax employer_social_security_tax medicare_tax additional_medicare_tax
    retirement_payment employer_retirement_match].freeze

  # Every box the year adds up, from the ledger and the year-to-date row,
  # and what each payee is still owed for this person.
  def figures
    ytd = employee.ytd_totals_for(2026).reload.attributes.except("id", "created_at", "updated_at", "lock_version")
    owed = PayrollLiabilityEntry.joins(:payroll_item).where(company_id: company.id, payroll_items: { employee_id: employee.id })
      .group(:category, :authority).sum(:amount).reject { |_, amount| amount.zero? }
    [ FIGURES.to_h { |field| [ field, year_ledger.sum(field).to_d ] }, ytd, owed ]
  end

  def run(pay_period, date)
    "run ##{pay_period.id} paid #{Date.parse(date).strftime('%b %-d, %Y')}"
  end

  # The preview and the void always give the same answer.
  def expect_refused(pay_period, *fragments)
    before = figures
    preview = void_preview(pay_period)
    expect(preview[:eligible]).to be(false)
    expect(preview[:blockers].join).to include(employee.full_name, *fragments)
    expect { void!(pay_period) }.to refused_with(*fragments)
    expect(pay_period.reload).not_to be_voided
    expect(figures).to eq(before)
  end

  def expect_voids(pay_period)
    expect(void_preview(pay_period)).to include(eligible: true, blockers: [])
    void!(pay_period)
  end

  let(:later_pay) { "This correction can't be voided because later pay already counted it. To change it, issue a new correction." }
  let(:changed_after) { "after this correction was issued, so voiding this correction wouldn't put the year back. To change it, issue a new correction." }
  let(:cut_note) do
    "An earlier correction lowered this person's recorded pay. If they never gave that money back, don't hand them this check, " \
      "or they're paid twice. Ask your firm's admin first."
  end

  def cut_note_for(original, bonus)
    IssueCorrectivePaycheckService.preview(original_pay_period: original.pay_period, employee: employee,
      corrected_inputs: { bonus: bonus }, pay_date: "2026-06-26")[:meta][:earlier_pay_cut_note]
  end

  # A correction can't move pay into another year, so the year-end message
  # depends on today's Guam date.
  before { allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 30)) }

  # p2.33 round 3: a correction is voided only while it is the last change
  # to the person's year, so voiding it puts back exactly what was there.
  describe "voiding a correction while later pay counted it" do
    it "refuses a cut that a later paycheck counted, and notes the cut when pay is put back (review cases 1 and 2)" do
      cuts_on_record_from_before!
      big = commit_item(period("2026-05-22"), 186_000)
      cut_period, = correct!(big, { bonus: 182_000 }, "2026-05-29")
      later = commit_item(period("2026-06-05"), 2_000)
      expect_refused(cut_period, "the payroll #{run(later.pay_period, '2026-06-05')} came after this correction. #{later_pay}")

      expect(cut_note_for(big, 186_000)).to eq(cut_note)
      expect(cut_note_for(big, 181_000)).to be_nil
    end

    # p2.33 round 4: any live cut this year, on any paycheck, without netting
    # corrections against each other.
    it "notes an earlier cut on any of their paychecks, even when a raise since makes up for it" do
      first = commit_item(period("2026-05-22"), 1_000)
      second = commit_item(period("2026-05-29"), 1_000)
      expect(cut_note_for(second, 1_200)).to be_nil
      cut_period, = correct!(first, { bonus: 800 }, "2026-06-05")
      raise_period, = correct!(first, { bonus: 1_000 }, "2026-06-12")
      expect(cut_note_for(first, 1_200)).to eq(cut_note)
      expect(cut_note_for(second, 1_200)).to eq(cut_note)
      expect(cut_note_for(second, 900)).to be_nil
      expect_voids(raise_period)
      expect_voids(cut_period)
      expect(cut_note_for(second, 1_200)).to be_nil
    end

    it "names the later correction to void first; voiding B then A puts back the year a wage-base gap hid (review case 3)" do
      cuts_on_record_from_before!
      original = commit_item(period("2026-06-05"), 180_000)
      raise_period, = correct!(original, { bonus: 186_000 }, "2026-06-12")
      cut_period, = correct!(original, { bonus: 182_000 }, "2026-06-19")
      original.update_columns(social_security_taxable_wages: original.social_security_taxable_wages - 1_000)
      expect_refused(raise_period, "the corrective paycheck #{run(cut_period, '2026-06-19')} was issued after this one. " \
        "Void that one first, then preview again. If it can't be voided, the app will say why.")
      expected = [ FIGURES.to_h { |field| [ field, original.reload.public_send(field).to_d ] } ]
      expect_voids(cut_period)
      expect_voids(raise_period)
      expect(figures.first).to eq(expected.first)
    end

    it "never leaves a negative paycheck: the raise waits for the cut to $0 (review case 4)" do
      original = commit_item(period("2026-06-05"), 100)
      before = figures
      raise_period, = correct!(original, { bonus: 200 }, "2026-06-12")
      zero_period, = correct!(original, { bonus: 0 }, "2026-06-19")
      expect_refused(raise_period, "Void that one first")
      expect_voids(zero_period)
      expect_voids(raise_period)
      expect(figures).to eq(before)
      expect(year_ledger.sum(:gross_pay)).to eq(100)
    end

    it "keeps Social Security wages and tips apart: tips moved to wages are undone in order (review case 5)" do
      cuts_on_record_from_before!
      original = commit_item(period("2026-06-05"), 180_000)
      before = figures
      tips_period, = correct!(original, { reported_tips: 6_000 }, "2026-06-12")
      moved_period, = correct!(original, { bonus: 183_000, reported_tips: 3_000 }, "2026-06-19")
      expect_refused(tips_period, "Void that one first")
      expect_voids(moved_period)
      expect_voids(tips_period)
      expect(figures).to eq(before)
    end

    it "says to issue a new correction when the later correction can't be voided" do
      original = commit_item(period("2026-06-05"), 1_000)
      first_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      second_period, second = correct!(original, { bonus: 1_300 }, "2026-06-19")
      second.check_events.create!(user: actor, event_type: "delivered", check_number: second.check_number,
        effective_on: Date.new(2026, 6, 19), evidence_type: "hand_delivery")
      expect_refused(first_period, "the corrective paycheck #{run(second_period, '2026-06-19')} was issued after this one and has to be " \
        "voided first, but it can't be voided right now: ", "has issued or clearing evidence",
        "To change it, issue a new correction.")
      expect(void_preview(first_period)[:blockers].join).not_to include("Void that one first")
    end

    # p2.33 round 4: unknown order fails closed, except for pay created and
    # paid before the correction was created.
    it "refuses both ways when two commits share a moment, and after the one proved later is voided" do
      original = commit_item(period("2026-06-05"), 1_000)
      first_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 1_300 }, "2026-06-19")
      second_period.update_columns(committed_at: first_period.committed_at)
      expect_refused(first_period, "it can't be shown whether the corrective paycheck #{run(second_period, '2026-06-19')} came before " \
        "or after this correction, so voiding this correction might not put the year back.")
      expect_voids(second_period)
      expect_refused(first_period, "the corrective paycheck #{run(second_period, '2026-06-19')} was voided or reversed #{changed_after}")
    end

    it "refuses for a run with no commit time unless it was created and paid before the correction" do
      original = commit_item(period("2026-06-05"), 1_000)
      older = commit_item(period("2026-05-29"), 500)
      unknown = commit_item(period("2026-06-19"), 500)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      PayPeriod.where(id: [ older.pay_period_id, unknown.pay_period_id ]).update_all(committed_at: nil)
      unknown.pay_period.update_columns(created_at: correction_period.created_at + 1.second)
      expect_refused(correction_period, "it can't be shown whether the payroll #{run(unknown.pay_period, '2026-06-19')} came before or after")
      unknown.pay_period.update_columns(created_at: correction_period.created_at - 1.second)
      expect_voids(correction_period)
    end

    it "refuses when something before it was voided at the same moment it was committed" do
      original = commit_item(period("2026-06-05"), 1_000)
      earlier = commit_item(period("2026-05-29"), 500)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      void!(earlier.pay_period)
      earlier.pay_period.update_columns(voided_at: correction_period.committed_at)
      expect_refused(correction_period, "the payroll #{run(earlier.pay_period, '2026-05-29')} was voided or reversed #{changed_after}")
    end

    # p2.33 round 4: a check replaced since changed the year, whatever run it
    # is in and even at the same amount.
    { "$1,000" => { bonus: 1_000 }, "$500 of hours" => { bonus: 200, hours_worked: 20 } }.each do |label, inputs|
      it "refuses after a $500 check was replaced by #{label} near the Social Security limit" do
        small = commit_item(period("2026-05-29"), 500, check_number: company.next_check_number!)
        original = commit_item(period("2026-06-05"), 180_000)
        correction_period, = correct!(original, { bonus: 184_000 }, "2026-06-12")
        ReplaceCheckService.replace!(payroll_item: small.reload, corrected_inputs: inputs, reason: "Check returned uncashed",
          actor: actor)
        expect(small.reload.gross_pay).to eq(inputs[:bonus] + (inputs[:hours_worked].to_i * 15))
        expect(small.check_events.where(event_type: "replaced")).to exist
        expect_refused(correction_period, "the check on the payroll #{run(small.pay_period, '2026-05-29')} was replaced #{changed_after}")
      end
    end

    it "refuses after outside retirement savings for the year were entered" do
      original = commit_item(period("2026-06-05"), 1_000)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      EmployeeRetirementYearInput.create!(company: company, employee: employee, tax_year: 2026, prior_year_wage_status: "unknown",
        external_traditional_deferrals: 200, source_reference: "Other employer statement", reason: "Outside deferrals", created_by: actor)
      expect_refused(correction_period, "their 2026 outside retirement savings or verified limits were saved #{changed_after}")
    end

    it "doesn't count pay for another person or at another company" do
      original = commit_item(period("2026-06-05"), 1_000)
      before = figures
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      coworker = create(:employee, company: company, department: employee.department, pay_rate: 15)
      other_company = create(:company, auto_create_fit_check: false)
      elsewhere = create(:employee, company: other_company, department: create(:department, company: other_company), pay_rate: 15)
      [ [ company, coworker ], [ other_company, elsewhere ] ].each do |owner, person|
        pay_period = create(:pay_period, :committed, company: owner, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
          pay_date: Date.new(2026, 6, 19))
        item = pay_period.payroll_items.build(employee: person, company: owner, employment_type: "hourly", pay_rate: 15, hours_worked: 0, bonus: 500)
        PayrollCalculator.for(person, item).calculate
        item.save!
      end
      expect_voids(correction_period)
      expect(figures).to eq(before)
    end

    it "refuses after something committed before it was voided" do
      original = commit_item(period("2026-06-05"), 1_000)
      earlier = commit_item(period("2026-05-29"), 500)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      void!(earlier.pay_period)
      expect_refused(correction_period, "the payroll #{run(earlier.pay_period, '2026-05-29')} was voided or reversed #{changed_after}")
    end

    it "refuses after the year's opening balance changed" do
      original = commit_item(period("2026-06-05"), 1_000)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      opening(gross: 1_000)
      expect_refused(correction_period, "their 2026 opening balance changed after this correction was issued")
    end

    it "sends staff to the firm's admin once the tax year is over" do
      original = commit_item(period("2026-06-05"), 1_000)
      correction_period, = correct!(original, { bonus: 1_200 }, "2026-06-12")
      commit_item(period("2026-06-19"), 1_000)
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2027, 1, 4))
      expect_refused(correction_period, "later pay already counted it. To change it, ask your firm's admin, because the 2026 tax year has ended.")
    end
  end

  describe "reopening a payroll with a reversed paycheck" do
    it "doesn't let the reversed paycheck's later pay hold up the rest (review should-fix 2)" do
      payroll = period("2026-06-05")
      reversed = commit_item(payroll, 1_000)
      coworker = create(:employee, company: company, department: employee.department, pay_rate: 15)
      item = payroll.payroll_items.build(employee: coworker, company: company, employment_type: "hourly", pay_rate: 15, hours_worked: 0, bonus: 600)
      PayrollCalculator.for(coworker, item).calculate
      item.save!
      later = commit_item(period("2026-06-19"), 1_000)
      reopen = -> { PayrollRevisionPaymentPreflight.new(pay_period: payroll.reload).call(reopen: true) }
      expect(reopen.call[:later_committed_run_ids]).to eq([ later.pay_period_id ])
      reversed.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: actor.id, payroll_reversal_reason: "Reversed earlier")
      expect(reopen.call).to include(later_committed_run_ids: [])
      expect(reopen.call[:blockers].join).not_to include("later payroll")
    end
  end

  describe "a corrected paycheck that would pay less than zero" do
    def preview(inputs, item = original)
      IssueCorrectivePaycheckService.preview(original_pay_period: item.pay_period, employee: employee, corrected_inputs: inputs)
    end

    def below_zero(*fragments)
      raise_error(IssueCorrectivePaycheckService::InvalidInputError) { |error| expect(error.message).to include(*fragments) }
    end

    let(:admin_review) do
      [ "Nothing on this form can cover that, so the correction needs a review by your firm's admin before it can be issued." ]
    end

    context "with a custom deduction the form can't change" do
      let!(:original) do
        commit_item(period("2026-03-06"), 2_000, withholding_tax_override: 0,
          custom_deductions: [ { "label" => "Uniform repayment", "amount" => 1_800 } ])
      end

      before { commit_item(period("2026-03-20"), 190_000) }

      it "refuses with the shortfall, sends it to the firm's admin, and saves nothing" do
        expect(original).to have_attributes(gross_pay: 2_000, social_security_tax: 124, medicare_tax: 29, net_pay: 47)
        expect { preview({ bonus: 1_000 }) }.to below_zero("would come out $62.00 below zero", *admin_review)
        expect { correct!(original, { bonus: 1_000 }, "2026-03-27") }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /\$62\.00/)
        expect(original.pay_period.supplemental_pay_periods).to be_empty
      end

      it "allows a corrected paycheck of exactly zero" do
        cuts_on_record_from_before!
        inputs = { bonus: 1_000, custom_deductions: [ { "label" => "Uniform repayment", "amount" => 861.5 } ] }
        expect(preview(inputs)[:corrected][:net_pay].to_d).to eq(0)
        _, correction = correct!(original, inputs, "2026-03-27")
        expect(correction.net_pay).to eq(-47)
      end

      it "allows the same cut once the deduction leaves room, and negative differences still work" do
        cuts_on_record_from_before!
        inputs = { bonus: 1_000, custom_deductions: [ { "label" => "Uniform repayment", "amount" => 850 } ] }
        result = preview(inputs)
        expect(result[:corrected][:net_pay].to_d).to eq(11.5)
        expect(result[:deltas][:net_pay].to_d).to eq(-35.5)
        _, correction = correct!(original, inputs, "2026-03-27")
        expect(correction.gross_pay).to eq(-1_000)
        expect(correction.social_security_tax).to eq(0)
      end
    end

    context "with a court order and a loan" do
      let!(:court_order) do
        DeductionType.create!(company: company, name: "Synthetic court order", category: "post_tax", sub_category: "garnishment").tap do |type|
          employee.employee_deductions.create!(deduction_type: type, amount: 1_000, active: true)
        end
      end
      let!(:loan_type) do
        DeductionType.create!(company: company, name: "Synthetic tracked loan", category: "post_tax", sub_category: "loan").tap do |type|
          employee.employee_deductions.create!(deduction_type: type, amount: 50, active: true)
          EmployeeLoan.create!(employee: employee, company: company, deduction_type: type, name: "Synthetic tracked loan",
            original_amount: 1000, current_balance: 1000, opening_balance: 1000, balance_as_of: Date.new(2026, 1, 1),
            balance_source: "other_verified", payment_amount: 50, first_deduction_date: Date.new(2026, 1, 1),
            start_date: Date.new(2026, 1, 1), status: "active")
        end
      end
      let!(:original) { commit_item(period("2026-03-06"), 2_000, withholding_tax_override: 0) }

      before { commit_item(period("2026-03-20"), 190_000) }

      it "sends it to the firm's admin" do
        deductions = original.payroll_item_deductions.to_h { |row| [ row.label, row.amount.to_d ] }
        expect(deductions).to eq("Synthetic court order" => 1_000, "Synthetic tracked loan" => 50)
        expect { preview({ bonus: 1_000 }) }.to below_zero("$62.00 below zero", *admin_review)
      end
    end
  end
end
