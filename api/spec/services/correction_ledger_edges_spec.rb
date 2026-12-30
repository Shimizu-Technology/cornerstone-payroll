# frozen_string_literal: true

require "rails_helper"

# p2.33: corrective paychecks must never leave year-to-date Social Security,
# Medicare or the corrected paycheck itself wrong.
RSpec.describe "Corrective paycheck ledger edges", :check_write_guard do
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

  # p2.33 round 2: a correction may be voided only when Social Security and
  # Additional Medicare, each on its own, come out exactly right after it.
  describe "voiding a correction when the yearly limits are involved" do
    let!(:original) { commit_item(period("2026-06-05"), 180_000) }

    it "refuses too much Social Security, names the later correction it can void first, and works in that order" do
      first_period, first = correct!(original, { bonus: 186_000 }, "2026-06-12")
      second_period, second = correct!(original, { bonus: 182_000 }, "2026-06-19")
      expect(first.social_security_taxable_wages).to eq(4_500)
      expect(second.social_security_taxable_wages).to eq(-2_500)
      ytd = employee.ytd_totals_for(2026).reload.attributes
      message = "Social Security would be $93.00 too high for the employee and the employer"
      next_step = "Void the corrective paycheck run ##{second_period.id} paid Jun 19, 2026 first, then void this one."

      preview = void_preview(first_period)
      expect(preview[:eligible]).to be(false)
      expect(preview[:blockers].join).to include(employee.full_name, message, next_step)
      expect { void!(first_period) }.to refused_with(message, next_step)
      expect(first_period.reload).not_to be_voided
      expect(employee.ytd_totals_for(2026).reload.attributes).to eq(ytd)

      expect(void_preview(second_period)[:eligible]).to be(true)
      void!(second_period)
      void!(first_period)
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(180_000)
      expect(ss_wages).to eq(180_000)
      expect(year_ledger.sum(:social_security_tax)).to eq(11_160)
      expect(year_ledger.sum(:employer_social_security_tax)).to eq(11_160)
      expect(employee.ytd_totals_for(2026).reload.social_security_tax).to eq(11_160)
    end

    it "refuses too little Social Security too, even when no later paycheck could collect it" do
      commit_item(period("2026-05-22"), 6_000)
      first_period, = correct!(original, { bonus: 178_000 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 177_000 }, "2026-06-19")
      expect(ss_wages).to eq(183_000)
      # Voiding the first would leave $185,000 of wages with $183,500 taxed.
      expect { void!(first_period) }.to refused_with("Social Security would be $62.00 too low for the employee and the employer",
        "Void the corrective paycheck run ##{second_period.id} paid Jun 19, 2026 first")
      void!(second_period)
      void!(first_period)
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(186_000)
      expect(ss_wages).to eq(184_500)
    end

    it "says to put the pay back when the newest later correction was already paid" do
      first_period, = correct!(original, { bonus: 178_000 }, "2026-06-12")
      second_period, second = correct!(original, { bonus: 186_000 }, "2026-06-19")
      expect(second.check_number).to be_present
      expect(void_preview(first_period)[:blockers].join).to include("Void the corrective paycheck run ##{second_period.id}")
      second.check_events.create!(user: actor, event_type: "delivered", check_number: second.check_number,
        effective_on: Date.new(2026, 6, 19), evidence_type: "hand_delivery")
      expect(void_preview(second_period)[:eligible]).to be(false)
      expect { void!(first_period) }.to refused_with("Social Security would be $124.00 too high",
        "Leave this correction in place and issue a new correction that puts the pay back.")
    end

    it "still voids corrections away from the yearly limits, in any order" do
      first_period, = correct!(original, { bonus: 181_000 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 180_500 }, "2026-06-19")
      expect { void!(first_period) }.not_to raise_error
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(179_500)
      expect(ss_wages).to eq(179_500)
      expect { void!(second_period) }.not_to raise_error
      expect(ss_wages).to eq(180_000)
    end
  end

  describe "voiding a correction near the Additional Medicare threshold" do
    let!(:original) { commit_item(period("2026-06-05"), 198_000) }

    it "refuses a void that leaves a -$3,000 Additional Medicare base" do
      raise_period, = correct!(original, { bonus: 204_000 }, "2026-06-12")
      cut_period, cut = correct!(original, { bonus: 201_000 }, "2026-06-19")
      expect(cut.additional_medicare_taxable_wages).to eq(-3_000)
      expect { void!(raise_period) }.to refused_with("Additional Medicare would be $27.00 too low for the employee",
        "Void the corrective paycheck run ##{cut_period.id} paid Jun 19, 2026 first")
      void!(cut_period)
      void!(raise_period)
      expect(year_ledger.sum(:additional_medicare_taxable_wages)).to eq(0)
    end
  end

  describe "a gap in one tax never switches off the check of the other" do
    let!(:original) { commit_item(period("2026-06-05"), 180_000) }

    it "names both taxes when a void breaks both" do
      first_period, = correct!(original, { bonus: 198_000 }, "2026-06-12")
      correct!(original, { bonus: 204_000 }, "2026-06-19")
      correct!(original, { bonus: 201_000 }, "2026-06-26")
      # Voiding the +$18,000 leaves $183,000 with $180,000 taxed for Social
      # Security and a $1,000 Additional Medicare base under the threshold.
      expect { void!(first_period) }.to refused_with("Social Security would be $186.00 too low for the employee and the employer",
        "Additional Medicare would be $9.00 too high for the employee")
    end

    it "refuses a new Additional Medicare gap while an older Social Security gap stays the same" do
      correct!(original, { bonus: 198_000 }, "2026-06-12")
      raise_period, = correct!(original, { bonus: 204_000 }, "2026-06-19")
      correct!(original, { bonus: 201_000 }, "2026-06-26")
      original.update_columns(social_security_taxable_wages: original.social_security_taxable_wages - 100)
      expect { void!(raise_period) }.to refused_with("Additional Medicare would be $27.00 too low for the employee")
      expect(raise_period.reload).not_to be_voided
    end

    it "allows a void that leaves an older gap the same, and refuses one that makes it larger" do
      first_period, = correct!(original, { bonus: 186_000 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 182_000 }, "2026-06-19")
      original.update_columns(social_security_taxable_wages: original.social_security_taxable_wages - 100)
      expect(ss_wages).to eq(181_900)
      expect { void!(first_period) }.to refused_with("Social Security would be $86.80 too high")
      expect { void!(second_period) }.not_to raise_error
      expect { void!(first_period) }.not_to raise_error
      expect(ss_wages).to eq(179_900)
    end

    it "allows a void that makes an older gap smaller" do
      first_period, = correct!(original, { bonus: 186_000 }, "2026-06-12")
      second_period, = correct!(original, { bonus: 182_000 }, "2026-06-19")
      # The state an earlier void in the wrong order left behind.
      first_period.update_columns(correction_status: "voided", voided_at: Time.current, void_reason: "Voided before p2.33")
      expect(ss_wages).to eq(177_500)
      expect { void!(second_period) }.not_to raise_error
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(180_000)
      expect(ss_wages).to eq(180_000)
    end
  end

  describe "putting the pay back instead of voiding" do
    it "works in the $186,000 / -$4,000 / +$4,000 case" do
      big = commit_item(period("2026-05-22"), 186_000)
      cut_period, = correct!(big, { bonus: 182_000 }, "2026-05-29")
      later = commit_item(period("2026-06-05"), 2_000)
      expect(later.social_security_taxable_wages).to eq(2_000)
      expect { void!(cut_period) }.to refused_with("Social Security would be $124.00 too high for the employee and the employer",
        "Leave this correction in place and issue a new correction that puts the pay back.")

      _, back = correct!(big, { bonus: 186_000 }, "2026-06-12")
      expect(back).to have_attributes(gross_pay: 4_000, social_security_taxable_wages: 500, social_security_tax: 31)
      expect(year_ledger.sum(:medicare_taxable_wages)).to eq(188_000)
      expect(ss_wages).to eq(184_500)
      expect(year_ledger.sum(:social_security_tax)).to eq(11_439)
    end
  end

  describe "a corrected paycheck that would pay less than zero" do
    def preview(inputs, item = original)
      IssueCorrectivePaycheckService.preview(original_pay_period: item.pay_period, employee: employee, corrected_inputs: inputs)
    end

    def below_zero(*fragments)
      raise_error(IssueCorrectivePaycheckService::InvalidInputError) { |error| expect(error.message).to include(*fragments) }
    end

    context "with a deduction staff can change on the correction" do
      let!(:original) do
        commit_item(period("2026-03-06"), 2_000, withholding_tax_override: 0,
          custom_deductions: [ { "label" => "Uniform repayment", "amount" => 1_800 } ])
      end

      before { commit_item(period("2026-03-20"), 190_000) }

      it "refuses with the shortfall and names that deduction, and saves nothing" do
        expect(original).to have_attributes(gross_pay: 2_000, social_security_tax: 124, medicare_tax: 29, net_pay: 47)
        expect { preview({ bonus: 1_000 }) }.to below_zero("would come out $62.00 below zero",
          "Lower Uniform repayment on this correction by at least $62.00, then preview again.")
        expect { correct!(original, { bonus: 1_000 }, "2026-03-27") }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError, /\$62\.00/)
        expect(original.pay_period.supplemental_pay_periods).to be_empty
      end

      it "allows a corrected paycheck of exactly zero" do
        inputs = { bonus: 1_000, custom_deductions: [ { "label" => "Uniform repayment", "amount" => 861.5 } ] }
        expect(preview(inputs)[:corrected][:net_pay].to_d).to eq(0)
        _, correction = correct!(original, inputs, "2026-03-27")
        expect(correction.net_pay).to eq(-47)
      end

      it "allows the same cut once the deduction leaves room, and negative differences still work" do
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

      it "says those are fixed and the correction needs a review by the firm's admin" do
        deductions = original.payroll_item_deductions.to_h { |row| [ row.label, row.amount.to_d ] }
        expect(deductions).to eq("Synthetic court order" => 1_000, "Synthetic tracked loan" => 50)
        expect { preview({ bonus: 1_000 }) }.to raise_error(IssueCorrectivePaycheckService::InvalidInputError) { |error|
          expect(error.message).to include("$62.00 below zero", "Synthetic court order is a fixed amount",
            "garnishments, child support and loans can't be lowered", "needs a review by your firm's admin")
          expect(error.message).not_to include("Lower ")
        }
      end
    end
  end
end
