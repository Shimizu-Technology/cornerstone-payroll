# frozen_string_literal: true

require "rails_helper"

RSpec.describe Form941GuAggregator do
  let!(:company)    { create(:company, name: "Guam Biz Inc", ein: "91-1234567") }
  let!(:department) { create(:department, company: company) }
  let!(:employee1)  { create(:employee, company: company, department: department) }
  let!(:employee2)  { create(:employee, company: company, department: department) }

  # Q2 2025: April–June
  let(:q2_start) { Date.new(2025, 4, 1) }
  let(:q2_end)   { Date.new(2025, 6, 30) }

  let!(:pp_april) do
    create(:pay_period, :committed,
      company:    company,
      start_date: Date.new(2025, 4,  1),
      end_date:   Date.new(2025, 4, 14),
      pay_date:   Date.new(2025, 4, 18))
  end

  let!(:pp_may) do
    create(:pay_period, :committed,
      company:    company,
      start_date: Date.new(2025, 5,  1),
      end_date:   Date.new(2025, 5, 14),
      pay_date:   Date.new(2025, 5, 16))
  end

  # April payroll items
  let!(:item_apr_e1) do
    create(:payroll_item,
      pay_period:                  pp_april,
      employee:                    employee1,
      gross_pay:                   2000.00,
      withholding_tax:             100.00,
      social_security_tax:         124.00,
      employer_social_security_tax: 124.00,
      medicare_tax:                 29.00,
      employer_medicare_tax:        29.00,
      reported_tips:               50.00)
  end

  let!(:item_apr_e2) do
    create(:payroll_item,
      pay_period:                  pp_april,
      employee:                    employee2,
      gross_pay:                   1500.00,
      withholding_tax:             75.00,
      social_security_tax:         93.00,
      employer_social_security_tax: 93.00,
      medicare_tax:                21.75,
      employer_medicare_tax:       21.75,
      reported_tips:               0.00)
  end

  # May payroll items (only employee1 this period)
  let!(:item_may_e1) do
    create(:payroll_item,
      pay_period:                  pp_may,
      employee:                    employee1,
      gross_pay:                   2000.00,
      withholding_tax:             100.00,
      social_security_tax:         124.00,
      employer_social_security_tax: 124.00,
      medicare_tax:                 29.00,
      employer_medicare_tax:        29.00,
      reported_tips:               25.00)
  end

  subject(:aggregator) { described_class.new(company, 2025, 2) }

  describe "#initialize" do
    it "accepts valid quarter values" do
      expect { described_class.new(company, 2025, 1) }.not_to raise_error
      expect { described_class.new(company, 2025, 4) }.not_to raise_error
    end

    it "raises ArgumentError for invalid quarter" do
      expect { described_class.new(company, 2025, 0) }.to raise_error(ArgumentError, /quarter must be 1–4/)
      expect { described_class.new(company, 2025, 5) }.to raise_error(ArgumentError, /quarter must be 1–4/)
    end
  end

  describe "#generate" do
    subject(:report) { aggregator.generate }

    describe "meta section" do
      it "includes correct report metadata" do
        expect(report[:meta][:report_type]).to eq("federal_form_941")
        expect(report[:meta][:year]).to eq(2025)
        expect(report[:meta][:quarter]).to eq(2)
        expect(report[:meta][:quarter_label]).to eq("Q2 2025")
        expect(report[:meta][:pay_periods_included]).to eq(2)
        expect(report[:meta][:company_id]).to eq(company.id)
        expect(report[:meta][:company_name]).to eq("Guam Biz Inc")
        expect(report[:meta][:ein]).to eq("91-1234567")
      end

      it "explains required manual entries without placeholder terminology" do
        expect(report[:meta][:caveats]).to be_an(Array)
        expect(report[:meta][:caveats]).not_to be_empty
        expect(report[:meta][:caveats]).to include(
          "Lines 8–9 (adjustments) require manual entry before filing.",
          "Lines 11–14 (credits/deposits/balance) require manual review against federal deposit records.",
          "Guam wage withholding is tracked through Form 500/W-1 and shown separately in the tax detail."
        )
        expect(report[:meta][:caveats].join(" ")).not_to match(/PLACEHOLDER|tax_detail\.|gross_pay|pay_date/)
      end
    end

    describe "employer_info section" do
      it "includes company identity fields" do
        expect(report[:employer_info][:name]).to eq("Guam Biz Inc")
        expect(report[:employer_info][:ein]).to eq("91-1234567")
      end
    end

    describe "filing readiness" do
      it "identifies the generated form as a draft with explicit blockers" do
        readiness = report[:filing_readiness]

        expect(readiness[:status]).to eq("draft")
        expect(readiness[:ready_to_file]).to eq(false)
        expect(readiness[:blockers]).to include(a_string_matching(/deposits/i))
        expect(readiness[:blockers]).to include(a_string_matching(/signer/i))
      end
    end

    describe "lines section" do
      let(:lines) { report[:lines] }

      it "line1: counts distinct employees" do
        # Q2 line 1 uses employees paid during the pay period containing June 12.
        expect(lines[:line1_employee_count]).to eq(0)
      end

      it "line2: is skipped for Guam employers by default" do
        expect(lines[:line2_wages_tips_other]).to be_nil
      end

      it "line3: is skipped for Guam employers by default" do
        expect(lines[:line3_fit_withheld]).to be_nil
      end

      it "line5a: combined SS tax (employee + employer)" do
        # SS wages exclude the reported_tips portion from gross_pay.
        expect(lines[:line5a_ss_combined_tax]).to eq(672.7)
      end

      it "line5b: SS tips" do
        # 50 + 25 = 75 reported_tips
        expect(lines[:line5b_ss_tips]).to eq(75.0)
        expect(lines[:line5b_ss_tips_combined_tax]).to eq((75.0 * 0.124).round(2))
      end

      it "line5c: combined Medicare tax (employee + employer)" do
        # (29 + 29) + (21.75 + 21.75) + (29 + 29) = 159.5
        expect(lines[:line5c_medicare_combined_tax]).to eq(159.5)
      end

      it "line5d: additional Medicare tax is 0 when wages under threshold" do
        # All wages well under $200K threshold
        expect(lines[:line5d_add_medicare_wages]).to eq(0.0)
        expect(lines[:line5d_add_medicare_tax]).to eq(0.0)
      end

      it "line5e: total SS + Medicare taxes" do
        ss_tips_combined  = (75.0 * 0.124).round(2)
        expected_5e = (672.7 + ss_tips_combined + 159.5 + 0.0).round(2)
        expect(lines[:line5e_total_ss_medicare]).to eq(expected_5e)
      end

      it "line6: total taxes before adjustments (line3 + line5e)" do
        expect(lines[:line6_total_taxes_before_adj]).to eq(lines[:line5e_total_ss_medicare])
      end

      it "excludes financially reversed payroll items from quarterly totals" do
        create(:payroll_item, :voided, **payroll_reversal_fixture,
          pay_period: pp_may,
          employee: employee2,
          gross_pay: 10_000.00,
          withholding_tax: 1_000.00,
          social_security_tax: 620.00,
          employer_social_security_tax: 620.00,
          medicare_tax: 145.00,
          employer_medicare_tax: 145.00,
          reported_tips: 500.00)
        create(:payroll_item, :voided, pay_period: create(:pay_period, :committed, company: company, pay_date: pp_may.pay_date), employee: employee2,
          gross_pay: 500, withholding_tax: 25, social_security_tax: 31, employer_social_security_tax: 31,
          medicare_tax: 7.25, employer_medicare_tax: 7.25, reported_tips: 0)

        expect(lines[:line2_wages_tips_other]).to be_nil
        expect(lines[:line3_fit_withheld]).to be_nil
        expect(lines[:line5a_ss_wages]).to eq(5925.0)
        expect(lines[:line5c_medicare_combined_tax]).to eq(174.0)
        expect(report[:tax_detail][:guam_withholding_for_w1]).to eq(300.0)
        expect(report[:tax_detail][:total_employee_taxes]).to eq(459.0)
      end

      it "placeholder lines are nil" do
        expect(lines[:line7_adj_fractions_cents]).to be_nil
        expect(lines[:line8_adj_sick_pay]).to be_nil
        expect(lines[:line9_adj_tips_group_life]).to be_nil
        expect(lines[:line11_nonrefundable_credits]).to be_nil
        expect(lines[:line13_total_deposits]).to be_nil
        expect(lines[:line14_balance_due_or_overpayment]).to be_nil
      end

      it "line10 equals line6 when adjustments are nil" do
        expect(lines[:line10_total_taxes_after_adj]).to eq(lines[:line6_total_taxes_before_adj])
      end
    end

    describe "tax_detail section" do
      let(:detail) { report[:tax_detail] }

      it "separates employee and employer SS taxes" do
        # employee SS: 124 + 93 + 124 = 341
        expect(detail[:ss_employee]).to eq(341.0)
        expect(detail[:ss_employer]).to eq(341.0)
        expect(detail[:ss_wages_combined]).to eq(report[:lines][:line5a_ss_combined_tax])
        expect(detail[:ss_tips_combined]).to eq(report[:lines][:line5b_ss_tips_combined_tax])
        expect(detail[:ss_combined]).to eq(682.0)
      end

      it "separates employee and employer Medicare taxes" do
        # employee Medicare: 29 + 21.75 + 29 = 79.75
        expect(detail[:medicare_employee]).to eq(79.75)
        expect(detail[:medicare_employer]).to eq(79.75)
        expect(detail[:medicare_combined]).to eq(159.5)
      end

      it "totals employee-side taxes" do
        expect(detail[:guam_withholding_for_w1]).to eq(275.0)
        expect(detail[:total_employee_taxes]).to eq(420.75)
      end

      it "includes W-4 Step 4(c) extra withholding in the Guam W-1 detail" do
        item_apr_e1.update!(additional_withholding: 25)

        expect(report[:tax_detail][:guam_withholding_for_w1]).to eq(300.0)
        april = report[:monthly_liability].find { |month| month[:month] == "April 2025" }
        expect(april[:guam_withholding_for_w1]).to eq(200.0)
      end

      it "totals employer-side taxes" do
        # SS er: 341 + Medicare er: 79.75 = 420.75
        expect(detail[:total_employer_taxes]).to eq(420.75)
      end
    end

    it "documents that tax_detail SS totals include tips" do
      expect(report[:meta][:caveats].any? { |c| c.include?("The combined Social Security amount in the tax detail includes tax on both SS wages and SS-taxable tips") }).to be(true)
    end

    it "documents that tax detail SS totals can drift from form lines by rounding" do
      expect(report[:meta][:caveats].any? { |c| c.include?("The combined Social Security amount in the tax detail is based on recorded SS taxes") }).to be(true)
    end

    it "documents the Additional Medicare transition-year caveat" do
      expect(report[:meta][:caveats].any? { |c| c.include?("verify transition-year Additional Medicare carry-forward manually") }).to be(true)
    end

    it "documents line 7 sign semantics for operator review" do
      expect(report[:meta][:caveats].any? { |c| c.include?("Line 7 compares recorded employee SS and Medicare withholding") }).to be(true)
    end

    it "uses committed taxable bases instead of reconstructing them from gross pay" do
      baseline = described_class.new(company, 2025, 2).generate
      stored_base_employee = create(:employee, company: company, department: department)
      create(:payroll_item,
        pay_period: pp_may,
        employee: stored_base_employee,
        gross_pay: 10_000.00,
        reported_tips: 500.00,
        social_security_taxable_wages: 100.00,
        social_security_taxable_tips: 50.00,
        medicare_taxable_wages: 200.00,
        additional_medicare_taxable_wages: 100.00,
        social_security_tax: 9.30,
        employer_social_security_tax: 9.30,
        medicare_tax: 3.80,
        employer_medicare_tax: 2.90,
        additional_medicare_tax: 0.90)

      report = described_class.new(company, 2025, 2).generate

      expect(report[:lines][:line5a_ss_wages] - baseline[:lines][:line5a_ss_wages]).to eq(100.00)
      expect(report[:lines][:line5b_ss_tips] - baseline[:lines][:line5b_ss_tips]).to eq(50.00)
      expect(report[:lines][:line5c_medicare_wages] - baseline[:lines][:line5c_medicare_wages]).to eq(200.00)
      expect(report[:lines][:line5d_add_medicare_wages] - baseline[:lines][:line5d_add_medicare_wages]).to eq(100.00)
    end

    describe "monthly_liability section" do
      let(:breakdown) { report[:monthly_liability] }

      it "returns 3 months for the quarter" do
        expect(breakdown.length).to eq(3)
      end

      it "labels months correctly for Q2" do
        expect(breakdown[0][:month]).to eq("April 2025")
        expect(breakdown[1][:month]).to eq("May 2025")
        expect(breakdown[2][:month]).to eq("June 2025")
      end

      it "calculates April liability" do
        april = breakdown[0]
        # Guam W-1 withholding: 175, SS wages: (2000-50)+1500, SS tips: 50, Medicare base: 3500
        expect(april[:fit_withheld]).to be_nil
        expect(april[:guam_withholding_for_w1].to_f).to eq(175.0)
        expect(april[:ss_combined].to_f).to eq(427.8)
        expect(april[:ss_tips_combined].to_f).to eq(6.2)
        expect(april[:medicare_combined].to_f).to eq(101.5)
        expect(april[:add_medicare_tax].to_f).to eq(0.0)
        expect(april[:total_liability].to_f).to eq(535.5)
      end

      it "calculates May liability" do
        may = breakdown[1]
        # Guam W-1 withholding: 100, SS wages: 2000-25, SS tips: 25, Medicare base: 2000
        expect(may[:fit_withheld]).to be_nil
        expect(may[:guam_withholding_for_w1].to_f).to eq(100.0)
        expect(may[:ss_combined].to_f).to eq(244.9)
        expect(may[:ss_tips_combined].to_f).to eq(3.1)
        expect(may[:medicare_combined].to_f).to eq(58.0)
        expect(may[:add_medicare_tax].to_f).to eq(0.0)
        expect(may[:total_liability].to_f).to eq(306.0)
      end

      it "June has zero liability (no committed pay periods)" do
        june = breakdown[2]
        expect(june[:total_liability].to_f).to eq(0.0)
      end

      it "reconciles monthly liabilities to line6 total" do
        monthly_total = breakdown.sum { |m| m[:total_liability].to_f }.round(2)
        expect(monthly_total).to eq(report[:lines][:line10_total_taxes_after_adj].to_f)
      end

      it "keeps each month total aligned with the published rounded fields" do
        breakdown.each do |month|
          published_total = (
            month[:ss_combined].to_f +
            month[:ss_tips_combined].to_f +
            month[:medicare_combined].to_f +
            month[:add_medicare_tax].to_f
          ).round(2)

          expect(month[:total_liability].to_f).to eq(published_total)
        end
      end
    end

    it "aggregates prior-quarter taxable bases in the database" do
      prior_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 3, 1),
        end_date: Date.new(2025, 3, 14),
        pay_date: Date.new(2025, 3, 18))
      create(:payroll_item,
        pay_period: prior_period,
        employee: employee1,
        gross_pay: 1_200.0,
        social_security_taxable_wages: 900.0,
        social_security_taxable_tips: 100.0,
        medicare_taxable_wages: 1_200.0)
      create(:payroll_item,
        pay_period: prior_period,
        employee: employee2,
        gross_pay: 1_000.0,
        social_security_tax: 62.0,
        employer_social_security_tax: 62.0)

      expect(aggregator.send(:prior_ss_taxable_wages_by_employee)).to eq(
        employee1.id => 1_000.0,
        employee2.id => 1_000.0
      )
      expect(aggregator.send(:prior_medicare_wages_by_employee)).to eq(
        employee1.id => 1_200.0,
        employee2.id => 1_000.0
      )
    end

    it "reports lines 5a and 5b per employee from the same wage-base allocation" do
      report = aggregator.generate
      by_employee = aggregator.ss_taxable_by_employee

      expect(by_employee.keys).to contain_exactly(employee1.id, employee2.id)
      expect(by_employee.values.sum(0.to_d) { |values| values[:wages] }).to eq(report[:lines][:line5a_ss_wages].to_d)
      expect(by_employee.values.sum(0.to_d) { |values| values[:tips] }).to eq(report[:lines][:line5b_ss_tips].to_d)
    end

    describe "excludes non-committed pay periods" do
      let!(:draft_pp) do
        create(:pay_period,
          company:    company,
          start_date: Date.new(2025, 6,  1),
          end_date:   Date.new(2025, 6, 14),
          pay_date:   Date.new(2025, 6, 18),
          status:     "draft")
      end

      let!(:draft_item) do
        create(:payroll_item,
          pay_period:  draft_pp,
          employee:    employee1,
          gross_pay:   9999.00,
          withholding_tax: 999.00)
      end

      it "does not include draft pay period wages in line2" do
        expect(report[:tax_detail][:gross_wages]).to eq(5500.0)
        expect(report[:lines][:line2_wages_tips_other]).to be_nil
      end
    end

    describe "excludes pay periods outside the quarter" do
      let!(:q1_pp) do
        create(:pay_period, :committed,
          company:    company,
          start_date: Date.new(2025, 1,  1),
          end_date:   Date.new(2025, 1, 14),
          pay_date:   Date.new(2025, 3, 31))  # Q1
      end

      let!(:q1_item) do
        create(:payroll_item,
          pay_period:  q1_pp,
          employee:    employee2,
          gross_pay:   8888.00,
          withholding_tax: 888.00)
      end

      it "does not include Q1 wages in Q2 report" do
        expect(report[:tax_detail][:gross_wages]).to eq(5500.0)
        expect(report[:lines][:line2_wages_tips_other]).to be_nil
      end
    end
  end

  # A correction asks what the form already counts for one person, so the
  # answer has to be the form's own math, rebuilt older paychecks included.
  describe "#wages_for_employee" do
    it "adds up to the form's lines for everyone, and rebuilds a paycheck saved without its tips figure as the form does" do
      item_apr_e2.update_columns(gross_pay: 1_000, social_security_taxable_wages: -2_500, social_security_taxable_tips: nil)
      lines = described_class.new(company, 2025, 2).generate[:lines]
      first, second = [ employee1, employee2 ].map { |employee| described_class.new(company, 2025, 2).wages_for_employee(employee.id) }

      expect(first).to eq(fit_taxable_wages: 4_000.to_d, social_security_taxable_wages: 3_925.to_d, social_security_taxable_tips: 75.to_d,
        medicare_taxable_wages: 4_000.to_d, additional_medicare_taxable_wages: 0.to_d)
      expect(second).to include(social_security_taxable_wages: 1_000.to_d, medicare_taxable_wages: 1_000.to_d)
      { social_security_taxable_wages: :line5a_ss_wages, social_security_taxable_tips: :line5b_ss_tips,
        medicare_taxable_wages: :line5c_medicare_wages, additional_medicare_taxable_wages: :line5d_add_medicare_wages }.each do |figure, line|
        expect(first.fetch(figure) + second.fetch(figure)).to eq(lines.fetch(line).to_d), line.to_s
      end
    end

    it "is zero for someone with no pay in the quarter" do
      expect(described_class.new(company, 2025, 3).wages_for_employee(employee1.id).values.uniq).to eq([ 0.to_d ])
    end
  end

  describe "Additional Medicare Tax estimation" do
    it "computes excess wages above $200K threshold" do
      high_earner = create(:employee, company: company, department: department)
      pp = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 4,  1),
        end_date:   Date.new(2025, 4, 14),
        pay_date:   Date.new(2025, 4, 18))

      # This one employee earned $210K in the quarter (unrealistic but tests the math)
      create(:payroll_item,
        pay_period:                  pp,
        employee:                    high_earner,
        gross_pay:                   210_000.00,
        withholding_tax:             50_000.00,
        social_security_tax:         0.00,      # already capped
        employer_social_security_tax: 0.00,
        medicare_tax:                3045.00,
        employer_medicare_tax:       3045.00)

      report = described_class.new(company, 2025, 2).generate
      # Only the high-earner pushes above $200K
      # Excess: 210_000 - 200_000 = 10_000 (plus any other employees well under threshold)
      expect(report[:lines][:line5d_add_medicare_wages]).to be >= 10_000.0
      expect(report[:lines][:line5d_add_medicare_tax]).to be >= 90.0  # 10_000 * 0.009
    end
  end

  describe "SS tips wage-base cap" do
    it "caps taxable ss tips when employee wages already exceed SS wage base" do
      baseline = described_class.new(company, 2025, 2).generate

      high_wage = create(:employee, company: company, department: department)
      pp = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 4, 1),
        end_date:   Date.new(2025, 4, 14),
        pay_date:   Date.new(2025, 4, 18))

      create(:payroll_item,
        pay_period:                   pp,
        employee:                     high_wage,
        gross_pay:                    200_000.00,
        reported_tips:                10_000.00,
        withholding_tax:              0.0,
        social_security_tax:          0.0,
        employer_social_security_tax: 0.0,
        medicare_tax:                 0.0,
        employer_medicare_tax:        0.0)

      report = described_class.new(company, 2025, 2).generate
      # Added employee has no SS headroom left for tips, so line5b should not increase.
      expect(report[:lines][:line5b_ss_tips]).to eq(baseline[:lines][:line5b_ss_tips])
    end
  end

  describe "Additional Medicare tips inclusion" do
    it "counts reported tips toward the $200K threshold" do
      high_earner = create(:employee, company: company, department: department)
      pp = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 4, 1),
        end_date:   Date.new(2025, 4, 14),
        pay_date:   Date.new(2025, 4, 18))

      create(:payroll_item,
        pay_period:                   pp,
        employee:                     high_earner,
        gross_pay:                    203_000.00,
        reported_tips:                5_000.00,
        withholding_tax:              0.0,
        social_security_tax:          0.0,
        employer_social_security_tax: 0.0,
        medicare_tax:                 0.0,
        employer_medicare_tax:        0.0)

      report = described_class.new(company, 2025, 2).generate
      expect(report[:lines][:line5d_add_medicare_wages]).to be >= 3_000.0
      expect(report[:lines][:line5d_add_medicare_tax]).to be >= 27.0
    end
  end

  describe "cross-quarter SS wage base headroom" do
    it "does not over-count Q2 taxable tips when SS cap was consumed in Q1" do
      tipped_employee = create(:employee, company: company, department: department)

      q1_pp = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 1, 1),
        end_date:   Date.new(2025, 1, 14),
        pay_date:   Date.new(2025, 3, 31))

      # Simulate SS wage base already consumed in Q1 via combined SS tax postings.
      create(:payroll_item,
        pay_period:                   q1_pp,
        employee:                     tipped_employee,
        gross_pay:                    176_100.00,
        reported_tips:                0.0,
        withholding_tax:              0.0,
        social_security_tax:          10_918.2,
        employer_social_security_tax: 10_918.2,
        medicare_tax:                 0.0,
        employer_medicare_tax:        0.0)

      q2_pp = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 4, 1),
        end_date:   Date.new(2025, 4, 14),
        pay_date:   Date.new(2025, 4, 18))

      create(:payroll_item,
        pay_period:                   q2_pp,
        employee:                     tipped_employee,
        gross_pay:                    1_000.00,
        reported_tips:                5_000.00,
        withholding_tax:              0.0,
        social_security_tax:          0.0,
        employer_social_security_tax: 0.0,
        medicare_tax:                 0.0,
        employer_medicare_tax:        0.0)

      report = described_class.new(company, 2025, 2).generate
      expect(report[:lines][:line5b_ss_tips]).to eq(75.0)
    end
  end

  describe "line 1 quarter-boundary pay dates" do
    it "counts employees whose pay period spans the 12th even if pay_date falls in the next quarter" do
      boundary_employee = create(:employee, company: company, department: department)
      next_quarter_pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 6, 1),
        end_date: Date.new(2025, 6, 15),
        pay_date: Date.new(2025, 7, 1))

      create(:payroll_item,
        pay_period: next_quarter_pay_period,
        employee: boundary_employee,
        gross_pay: 1500.0,
        withholding_tax: 100.0,
        social_security_tax: 93.0,
        employer_social_security_tax: 93.0,
        medicare_tax: 21.75,
        employer_medicare_tax: 21.75)

      report = described_class.new(company, 2025, 2).generate
      expect(report[:lines][:line1_employee_count]).to eq(1)
    end
  end

  describe "fractions-of-cents adjustment" do
    it "uses employee withholding, rather than monthly combined multiplication, for line 7" do
      company = create(:company, name: "Rounding Test Co")
      department = create(:department, company: company)
      employee = create(:employee, company: company, department: department)

      q1_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 3, 1),
        end_date: Date.new(2025, 3, 14),
        pay_date: Date.new(2025, 3, 15))

      create(:payroll_item,
        pay_period: q1_period,
        employee: employee,
        gross_pay: 176_100.0,
        withholding_tax: 0.0,
        social_security_tax: 10_918.2,
        employer_social_security_tax: 10_918.2,
        medicare_tax: 0.0,
        employer_medicare_tax: 0.0,
        reported_tips: 0.0)

      [
        Date.new(2025, 4, 15),
        Date.new(2025, 5, 15),
        Date.new(2025, 6, 15)
      ].zip([ 333.33, 333.33, 333.34 ]).each do |pay_date, gross_pay|
        period = create(:pay_period, :committed,
          company: company,
          start_date: pay_date - 14.days,
          end_date: pay_date - 1.day,
          pay_date: pay_date)

        create(:payroll_item,
          pay_period: period,
          employee: employee,
          gross_pay: gross_pay,
          withholding_tax: 0.0,
          social_security_tax: 0.0,
          employer_social_security_tax: 0.0,
          medicare_tax: (gross_pay * 0.0145).round(2),
          employer_medicare_tax: (gross_pay * 0.0145).round(2),
          reported_tips: 0.0)
      end

      report = described_class.new(company, 2025, 2).generate
      monthly_total = report[:monthly_liability].sum { |month| month[:total_liability].to_f }.round(2)
      line6 = report[:lines][:line6_total_taxes_before_adj]

      expect(report[:lines][:line5c_medicare_combined_tax]).to eq(29.0)
      expect(line6).to eq(29.0)
      expect(monthly_total).to eq(29.01)
      expect(report[:lines][:line7_adj_fractions_cents]).to eq(-0.01)
      expect(report[:lines][:line10_total_taxes_after_adj]).to eq(28.99)
      expect(report[:withholding_reconciliation][:recorded_liability_residual]).to eq(-0.01)
      expect(report[:lines][:line10_total_taxes_after_adj]).to eq((line6 + report[:lines][:line7_adj_fractions_cents]).round(2))
    end
  end

  describe "SS tip allocation anomalies" do
    it "logs a warning when reported tips exceed gross pay" do
      company = create(:company, name: "Tip Warning Co")
      department = create(:department, company: company)
      employee = create(:employee, company: company, department: department)
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 4, 1),
        end_date: Date.new(2025, 4, 14),
        pay_date: Date.new(2025, 4, 15))

      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 50.0,
        withholding_tax: 0.0,
        social_security_tax: 3.1,
        employer_social_security_tax: 3.1,
        medicare_tax: 0.73,
        employer_medicare_tax: 0.73,
        reported_tips: 100.0)

      allow(Rails.logger).to receive(:warn)

      described_class.new(company, 2025, 2).generate

      expect(Rails.logger).to have_received(:warn).with(include("reported_tips exceed gross_pay"))
    end
  end

  describe "employee cents rounding oracles" do
    def rounding_report(amount:, count:)
      company = create(:company)
      employee = create(:employee, company: company, department: create(:department, company: company))
      period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 15))
      count.times do |index|
        wage = amount.to_d
        worker = index.zero? ? employee : create(:employee, company: company, department: employee.department)
        create(:payroll_item, company: company, employee: worker, pay_period: period,
          gross_pay: wage, reported_tips: 0, withholding_tax: 0,
          social_security_taxable_wages: wage, social_security_taxable_tips: 0,
          medicare_taxable_wages: wage, additional_medicare_taxable_wages: 0,
          social_security_tax: (wage * "0.062".to_d).round(2), employer_social_security_tax: (wage * "0.062".to_d).round(2),
          medicare_tax: (wage * "0.0145".to_d).round(2), employer_medicare_tax: (wage * "0.0145".to_d).round(2))
      end
      described_class.new(company, 2026, 2).generate
    end

    it "uses only the employee +1 cent for two $50 checks in the same month" do
      report = rounding_report(amount: 50, count: 2)
      expect(report[:lines]).to include(line6_total_taxes_before_adj: 15.30, line7_adj_fractions_cents: 0.01, line10_total_taxes_after_adj: 15.31)
      expect(report[:withholding_reconciliation]).to include(recorded_employee_total: 7.66, expected_employee_total: 7.65, recorded_total_liability: 15.32, recorded_liability_residual: 0.01, requires_review: true)
    end

    it "supports a negative employee adjustment without forcing the employer ledger to match" do
      report = rounding_report(amount: 5, count: 4)
      expect(report[:lines]).to include(line6_total_taxes_before_adj: 3.06, line7_adj_fractions_cents: -0.01, line10_total_taxes_after_adj: 3.05)
      expect(report[:withholding_reconciliation][:recorded_liability_residual]).to eq(-0.01)
    end

    it "does not classify a materially missing employee tax as rounding" do
      report = aggregator.send(:withholding_reconciliation, records: [], ss_base: 1000, medicare_base: 1000, additional_base: 0, line6: 153)
      expect(report).to include(line7_suggestion: nil, employee_difference: -76.50, requires_review: true)
    end

    it "counts modern stored Additional Medicare once" do
      item = build(:payroll_item, social_security_tax: 0, employer_social_security_tax: 0,
        medicare_tax: 23.50, employer_medicare_tax: 14.50, additional_medicare_tax: 9)
      result = aggregator.send(:withholding_reconciliation, records: [ item ], ss_base: 0, medicare_base: 1000, additional_base: 1000, line6: 38)
      expect(result).to include(expected_employee_total: 23.50, recorded_employee_total: 23.50, line7_suggestion: nil, recorded_total_liability: 38.0, requires_review: false)
    end
  end

  describe "historical transition-year aggregation" do
    let(:historical_company) { create(:company, name: "Historical Guam Co", ein: "91-7654321") }
    let(:historical_department) { create(:department, company: historical_company) }
    let(:historical_employee) { create(:employee, company: historical_company, department: historical_department) }

    it "includes dated imported records but excludes a same-quarter opening summary" do
      create_historical_filing_source(
        company: historical_company,
        employee: historical_employee,
        pay_date: Date.new(2025, 6, 18),
        gross_pay: 1_000,
        federal_income_tax: 100,
        social_security_tax: 62,
        medicare_tax: 14.50,
        employer_social_security_tax: 62,
        employer_medicare_tax: 14.50,
        reported_tips: 100,
        social_security_taxable_wages: 900,
        social_security_taxable_tips: 100,
        medicare_taxable_wages: 1_000
      )
      create_historical_filing_source(
        company: historical_company,
        employee: historical_employee,
        pay_date: Date.new(2025, 6, 20),
        gross_pay: 2_000,
        federal_income_tax: 200,
        social_security_tax: 124,
        medicare_tax: 29,
        employer_social_security_tax: 124,
        employer_medicare_tax: 29,
        period_type: "opening_summary",
        period_start: Date.new(2025, 1, 1),
        period_end: Date.new(2025, 6, 16)
      )

      expect(described_class.new(historical_company, 2025, 2, include_historical: false).generate[:tax_detail][:gross_wages]).to eq(0.0)

      report = described_class.new(historical_company, 2025, 2).generate

      expect(report[:lines]).to include(
        line1_employee_count: 1,
        line5a_ss_wages: 900.0,
        line5a_ss_combined_tax: 111.6,
        line5b_ss_tips: 100.0,
        line5b_ss_tips_combined_tax: 12.4,
        line5c_medicare_wages: 1_000.0,
        line5c_medicare_combined_tax: 29.0,
        line5e_total_ss_medicare: 153.0
      )
      expect(report[:tax_detail]).to include(
        gross_wages: 1_000.0,
        guam_withholding_for_w1: 100.0,
        ss_employee: 62.0,
        ss_employer: 62.0,
        medicare_employee: 14.5,
        medicare_employer: 14.5
      )
      expect(report.dig(:meta, :source_summary, :quickbooks)).to include(
        included: true,
        dated_record_count: 1,
        pay_period_count: 1,
        opening_summary_count_excluded: 1
      )
      expect(report[:meta][:caveats]).to include(a_string_matching(/opening summaries.*excluded/i))
    end

    it "adds imported and committed payroll exactly once in a mixed quarter" do
      create_historical_filing_source(
        company: historical_company,
        employee: historical_employee,
        pay_date: Date.new(2025, 4, 18),
        gross_pay: 1_000,
        federal_income_tax: 100,
        social_security_tax: 62,
        medicare_tax: 14.50,
        employer_social_security_tax: 62,
        employer_medicare_tax: 14.50,
        reported_tips: 100,
        social_security_taxable_wages: 900,
        social_security_taxable_tips: 100,
        medicare_taxable_wages: 1_000
      )
      live_period = create(
        :pay_period,
        :committed,
        company: historical_company,
        start_date: Date.new(2025, 5, 1),
        end_date: Date.new(2025, 5, 14),
        pay_date: Date.new(2025, 5, 18)
      )
      create(
        :payroll_item,
        company: historical_company,
        employee: historical_employee,
        pay_period: live_period,
        gross_pay: 500,
        withholding_tax: 50,
        social_security_tax: 31,
        employer_social_security_tax: 31,
        medicare_tax: 7.25,
        employer_medicare_tax: 7.25,
        social_security_taxable_wages: 500,
        social_security_taxable_tips: 0,
        medicare_taxable_wages: 500,
        additional_medicare_taxable_wages: 0
      )

      report = described_class.new(historical_company, 2025, 2, include_historical: true).generate

      expect(report[:lines]).to include(
        line5a_ss_wages: 1_400.0,
        line5a_ss_combined_tax: 173.6,
        line5b_ss_tips: 100.0,
        line5b_ss_tips_combined_tax: 12.4,
        line5c_medicare_wages: 1_500.0,
        line5c_medicare_combined_tax: 43.5,
        line5e_total_ss_medicare: 229.5
      )
      expect(report[:tax_detail]).to include(gross_wages: 1_500.0, guam_withholding_for_w1: 150.0)
      expect(report.dig(:meta, :source_summary)).to include(mode: "locked_quickbooks_plus_committed_cornerstone")
      expect(report.dig(:meta, :source_summary, :cornerstone)).to include(payroll_item_count: 1, pay_period_count: 1)
      expect(report.dig(:meta, :source_summary, :quickbooks)).to include(dated_record_count: 1, pay_period_count: 1)
      expect(report.dig(:meta, :pay_periods_included)).to eq(2)
    end
  end

  describe "2027 Social Security wage base and lookup precedence" do
    it "resolves 2027 to $192,300 without an AnnualTaxConfig row, prefers DB overrides, and raises for unknown years" do
      pay_period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 18)
      )
      create(
        :payroll_item,
        company: company,
        employee: employee1,
        pay_period: pay_period,
        gross_pay: 200_000.00,
        social_security_taxable_wages: nil,
        social_security_taxable_tips: nil,
        medicare_taxable_wages: 200_000.00,
        social_security_tax: 11_922.60,
        employer_social_security_tax: 11_922.60,
        medicare_tax: 2_900.00,
        employer_medicare_tax: 2_900.00
      )

      report = described_class.new(company, 2027, 1).generate
      expect(report.dig(:lines, :line5a_ss_wages)).to eq(192_300.0)

      create(:annual_tax_config, tax_year: 2027, ss_wage_base: 195_000.0, verification_status: "draft")
      overridden = described_class.new(company, 2027, 1).generate
      expect(overridden.dig(:lines, :line5a_ss_wages)).to eq(195_000.0)

      expect { described_class.new(company, 2099, 1).generate }
        .to raise_error(Form941GuAggregator::MissingWageBase, /SS wage base not configured for 2099/)
    end
  end
end
