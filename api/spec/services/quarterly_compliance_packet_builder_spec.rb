# frozen_string_literal: true

require "rails_helper"

RSpec.describe QuarterlyCompliancePacketBuilder do
  describe "#generate" do
    let(:company) { create(:company) }
    let(:department) { create(:department, company: company) }
    let(:employee) { create(:employee, company: company, department: department) }

    def create_committed_period(start_date:, end_date:, pay_date:)
      create(:pay_period, :committed,
        company: company,
        start_date: start_date,
        end_date: end_date,
        pay_date: pay_date)
    end

    def create_item(pay_period:, gross_pay:, employee: nil)
      employee ||= self.employee

      create(:payroll_item,
        company: company,
        employee: employee,
        pay_period: pay_period,
        gross_pay: gross_pay,
        net_pay: 0,
        withholding_tax: 0,
        social_security_tax: 0,
        employer_social_security_tax: 0,
        medicare_tax: (gross_pay * 0.0145).round(2),
        employer_medicare_tax: (gross_pay * 0.0145).round(2))
    end

    it "warns only for employees actually included in the SW-2 wage rows" do
      current = create_committed_period(start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 17))
      previous = create_committed_period(start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 17))
      voided = create(:pay_period, :voided, company: company, pay_date: Date.new(2026, 4, 20))
      included = create_item(pay_period: current, gross_pay: 100)
      [ [ current, 0 ], [ previous, 100 ], [ voided, 100 ] ].each do |period, gross|
        worker = create(:employee, company: company, department: department)
        create_item(pay_period: period, gross_pay: gross, employee: worker)
        worker.update_columns(ssn_encrypted: nil, city: nil)
      end
      contractor = create(:employee, :contractor, company: company, department: department)
      create_item(pay_period: current, gross_pay: 100, employee: contractor).update!(employment_type: "contractor")
      contractor.update_columns(ssn_encrypted: nil, city: nil)
      included.employee.update_columns(ssn_encrypted: nil, city: nil)
      warnings = described_class.new(company, 2026, 2).generate.fetch(:employee_completeness)
      expect(warnings).to include(missing_ssn_count: 1, missing_address_count: 1)
      expect(warnings[:employees].map { |row| row[:employee_id] }).to eq([ included.employee_id ])
    end

    it "allocates Additional Medicare Tax into the pay-date 941 liability rows" do
      prior_period = create_committed_period(
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 15),
        pay_date: Date.new(2026, 3, 20)
      )
      first_q2_period = create_committed_period(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 16)
      )
      second_q2_period = create_committed_period(
        start_date: Date.new(2026, 4, 15),
        end_date: Date.new(2026, 4, 28),
        pay_date: Date.new(2026, 4, 30)
      )

      create_item(pay_period: prior_period, gross_pay: 199_000.00)
      create_item(pay_period: first_q2_period, gross_pay: 500.00)
      create_item(pay_period: second_q2_period, gross_pay: 1_000.00)

      report = described_class.new(company, 2026, 2).generate
      rows_by_pay_date = report[:pay_periods].index_by { |row| row[:pay_date] }
      employee_row = report.dig(:swica, :employees).find { |row| row[:employee_id] == employee.id }

      expect(rows_by_pay_date["2026-04-16"][:federal_941_liability]).to eq(14.5)
      expect(rows_by_pay_date["2026-04-30"][:federal_941_liability]).to eq(33.5)
      expect(employee_row[:federal_941_liability]).to eq(48.0)
      expect(report.dig(:federal_941, :report, :lines, :line5d_add_medicare_tax)).to eq(4.5)
    end

    it "moves weekend deadlines and allocates federal liability by actual wage-paid date" do
      period = create_committed_period(start_date: Date.new(2026, 9, 14),
        end_date: Date.new(2026, 9, 27), pay_date: Date.new(2026, 9, 30))
      create(:payroll_item, company: company, employee: employee, pay_period: period,
        check_date: Date.new(2026, 10, 1), gross_pay: 20_000, withholding_tax: 100,
        social_security_tax: 1240, employer_social_security_tax: 1240, medicare_tax: 290, employer_medicare_tax: 290)
      create(:federal_deposit_schedule_determination, :reviewed, company: company, filed_total: "50000.01")
      report = described_class.new(company, 2026, 4).generate
      expect(report.dig(:due_dates, :official_due_date)).to eq("2027-02-01")
      expect(report.dig(:federal_941, :report, :lines, :line12_total_after_credits)).to eq(3060)
      expect(report.dig(:federal_941, :report, :meta, :pay_periods_included)).to eq(1)
      expect(report.dig(:federal_941, :deposit_schedule)).to include(line16_box: 3, liability_ties_out: true,
        daily_liabilities: [ { pay_date: "2026-10-01", amount: 3060 } ])
      expect(report.dig(:w1, :total_guam_withholding)).to eq(100)
      expect(report.dig(:swica, :employees, 0, :pay_dates)).to eq([ "2026-10-01" ])
      expect(report.dig(:meta, :source_summary, :cornerstone, :payroll_item_count)).to eq(1)
      expect(report.dig(:form_500, :deposits)).to be_empty
      previous = described_class.new(company, 2026, 3).generate
      expect(previous.dig(:federal_941, :report, :lines, :line12_total_after_credits)).to eq(0)
      expect(previous.dig(:w1, :total_guam_withholding)).to eq(0)
      expect(previous.dig(:swica, :employees)).to be_empty
      expect(previous.dig(:form_500, :deposits, 0)).to include(pay_date: "2026-09-30", expected_amount: 100)
    end

    it "carries a negative liability forward without reporting a negative bucket" do
      range = Date.new(2026, 10, 1)..Date.new(2026, 12, 31)
      liabilities = Federal941FilingLiabilities.new(range: range, line12: 5000,
        raw: { Date.new(2026, 10, 1) => -200, Date.new(2026, 11, 1) => 5200 })
      expect(liabilities.monthly.pluck(:total_liability)).to eq([ 0, 5000, 0 ])
      expect(liabilities.ties_out?).to be(true)
    end

    it "applies a trailing negative balance backward and exposes a reduction that cannot be allocated" do
      range = Date.new(2026, 10, 1)..Date.new(2026, 12, 31)
      first = Date.new(2026, 10, 1)
      raw = { first => 5000, first + 1 => -1000, first + 2 => 500 }
      liabilities = Federal941FilingLiabilities.new(range: range, line12: 4500, raw: raw)
      expect(liabilities.daily.pluck(:amount)).to eq([ 4500, 0, 0 ])
      expect(liabilities.ties_out?).to be(true)

      liabilities = Federal941FilingLiabilities.new(range: range, line12: 0, raw: raw.merge(first + 1 => -6000))
      expect(liabilities.daily.pluck(:amount)).to eq([ 0, 0, 0 ])
      expect(liabilities.unallocated_reduction).to eq(500)
      expect(liabilities.ties_out?).to be(false)
    end

    it "requires the filed prior-quarter amount when in-app wages may qualify for box 1" do
      [ [ 1, 10_240 ], [ 4, 65_740 ] ].each do |month, gross|
        start = Date.new(2026, month, 1)
        period = create_committed_period(start_date: start, end_date: start + 13, pay_date: start + 15)
        create_item(pay_period: period, gross_pay: gross).update!(
          social_security_tax: (gross * 0.062).round(2), employer_social_security_tax: (gross * 0.062).round(2))
      end
      record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
      report = described_class.new(company, 2026, 2).generate
      expect(report.dig(:federal_941, :deposit_schedule)).to include(line16_box: nil, prior_quarter_line12_required: true)
      expect(report[:review_checks]).to include(a_hash_including(status: "needs_review", message: /enter the filed Q1 line 12/))

      record.update!(prior_quarter_overrides: { "2026_q1" => { "line12" => "1566.72", "source" => "Synthetic filed Q1" } })
      expect(described_class.new(company, 2026, 2).federal_filing_preparation).to include(line16_box: 1)
    end

    it "carries a prior-year in-app $105,000 payday into 2027 without a 2026 determination" do
      stub_const("Form941GuAggregator::SS_WAGE_BASE_BY_YEAR", Form941GuAggregator::SS_WAGE_BASE_BY_YEAR.merge(2027 => 200_000))
      period = create_committed_period(start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 16))
      create_item(pay_period: period, gross_pay: 20_000).update!(medicare_tax: 105_000, employer_medicare_tax: 0)
      period = create_committed_period(start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14), pay_date: Date.new(2027, 1, 16))
      create_item(pay_period: period, gross_pay: 20_000).update!(social_security_tax: 1240, employer_social_security_tax: 1240)
      create(:federal_deposit_schedule_determination, :reviewed, company: company, tax_year: 2027)
      expect(described_class.new(company, 2027, 1).federal_filing_preparation)
        .to include(confirmed: true, suggested_schedule: "semiweekly", line16_box: 3, prior_year_carry_forward_on: "2026-12-16")
    end

    it "ties representative Q1–Q3 monthly and semiweekly schedules to line 12 after employer rounding" do
      record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
      [ 1, 4, 7 ].each do |month|
        start = Date.new(2026, month, 1)
        period = create_committed_period(start_date: start, end_date: start + 13, pay_date: start + 15)
        3.times do
          worker = create(:employee, company: company, department: department)
          create_item(pay_period: period, gross_pay: 10_000.02, employee: worker).update!(
            social_security_tax: 620, employer_social_security_tax: 620)
        end
      end
      (1..3).each do |quarter|
        schedule = described_class.new(company, 2026, quarter).federal_filing_preparation
        expect(schedule).to include(line16_box: 2, liability_ties_out: true, employer_rounding_residual: 0.01)
        expect(schedule[:monthly_liabilities].sum { |row| row[:total_liability] }).to eq(4590.01)
      end
      record.lookback_quarters["2024_q3"]["line12"] = "50000.01"
      record.save!
      (1..3).each do |quarter|
        schedule = described_class.new(company, 2026, quarter).federal_filing_preparation
        expect(schedule).to include(line16_box: 3, liability_ties_out: true, employer_rounding_residual: 0.01)
        expect(schedule[:daily_liabilities].sum { |row| row[:amount] }).to eq(4590.01)
      end
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3)
      packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941").update!(data: { "final_line12" => "4590.00" })
      expect(described_class.new(company, 2026, 3).federal_filing_preparation)
        .to include(line16_box: 3, liability_ties_out: true, employer_rounding_residual: 0)
    end

    it "does not infer a deposit schedule from a partial in-app lookback" do
      lookback_period = create_committed_period(
        start_date: Date.new(2025, 6, 1),
        end_date: Date.new(2025, 6, 14),
        pay_date: Date.new(2025, 6, 20)
      )

      create(:payroll_item,
        company: company,
        employee: employee,
        pay_period: lookback_period,
        gross_pay: 1_700_000.00,
        net_pay: 0,
        withholding_tax: 0,
        social_security_tax: 0,
        employer_social_security_tax: 0,
        medicare_tax: 24_650.00,
        employer_medicare_tax: 24_650.00)

      report = described_class.new(company, 2026, 2).generate

      expect(report.dig(:federal_941, :deposit_schedule)).to include(
        suggested_schedule: nil, confirmed: false, line16_box: nil, schedule_b_required: false
      )
    end

    it "includes W-4 Step 4(c) extra withholding in Form 500 and W-1 reconciliation" do
      period = create_committed_period(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 17)
      )
      item = create_item(pay_period: period, gross_pay: 1_000)
      item.update!(withholding_tax: 100, additional_withholding: 25, net_pay: 850)

      report = described_class.new(company, 2026, 2).generate

      expect(report.dig(:form_500, :total_guam_withholding)).to eq(125.0)
      expect(report.dig(:w1, :total_guam_withholding)).to eq(125.0)
      expect(report.dig(:pay_periods, 0, :guam_withholding)).to eq(125.0)
      expect(described_class.new(company, 2026, 2).w1_total).to be_a(BigDecimal).and eq(BigDecimal("125"))
    end

    it "uses locked QuickBooks payroll in quarterly reports without recreating its payments" do
      imported = create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2026, 4, 10),
        gross_pay: 1_000,
        federal_income_tax: 80,
        social_security_tax: 62,
        medicare_tax: 14.50,
        employer_social_security_tax: 62,
        employer_medicare_tax: 14.50
      )
      live_period = create_committed_period(
        start_date: Date.new(2026, 4, 7),
        end_date: Date.new(2026, 4, 20),
        pay_date: Date.new(2026, 4, 24)
      )
      live_item = create_item(pay_period: live_period, gross_pay: 2_000)
      live_item.update!(withholding_tax: 100, net_pay: 1_871)

      report = described_class.new(company, 2026, 2).generate
      imported_period = report[:pay_periods].find { |row| row[:source] == "quickbooks" }

      expect(report.dig(:meta, :source_summary, :cornerstone, :pay_period_count)).to eq(1)
      expect(report.dig(:meta, :source_summary, :quickbooks, :pay_period_count)).to eq(1)
      expect(report.dig(:w1, :total_guam_withholding)).to eq(180.0)
      expect(report.dig(:swica, :totals, :total_wages)).to eq(3_000.0)
      expect(report.dig(:federal_941, :report, :meta, :source_summary, :quickbooks, :included)).to be(true)
      expect(imported_period).to include(
        id: "quickbooks:period:#{imported.fetch(:period).id}",
        source: "quickbooks",
        read_only: true,
        payment_status: "paid_before_cornerstone",
        gross_pay: 1_000.0
      )

      expect(report.dig(:form_500, :total_guam_withholding)).to eq(100.0)
      expect(report.dig(:form_500, :excluded_historical_withholding)).to eq(80.0)
      expect(report.dig(:form_500, :deposits).map { |row| row[:pay_period_id] }).to eq([ live_period.id ])
      employee.update_columns(ssn_encrypted: nil, city: nil)
      warnings = described_class.new(company, 2026, 2).generate.fetch(:employee_completeness)
      expect(warnings).to include(missing_ssn_count: 1, missing_address_count: 1)
      expect(warnings[:employees].map { |row| row[:employee_id] }).to eq([ employee.id ])
    end

    it "does not add Additional Medicare twice when a committed item already stores it" do
      prior_period = create_committed_period(
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 15),
        pay_date: Date.new(2026, 3, 20)
      )
      current_period = create_committed_period(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 17)
      )
      create_item(pay_period: prior_period, gross_pay: 199_000)
      current = create_item(pay_period: current_period, gross_pay: 2_000)
      current.update!(
        medicare_tax: 38,
        employer_medicare_tax: 29,
        medicare_taxable_wages: 2_000,
        additional_medicare_taxable_wages: 1_000
      )

      report = described_class.new(company, 2026, 2).generate

      expect(report.dig(:pay_periods, 0, :federal_941_liability)).to eq(67.0)
      expect(report.dig(:swica, :employees, 0, :federal_941_liability)).to eq(67.0)
    end

    it "flags contractor-tagged payroll that contains W-2 tax amounts" do
      period = create_committed_period(
        start_date: Date.new(2026, 6, 16),
        end_date: Date.new(2026, 6, 30),
        pay_date: Date.new(2026, 6, 30)
      )
      item = create(:payroll_item,
        company: company,
        employee: employee,
        pay_period: period,
        employment_type: "contractor",
        gross_pay: 72.52,
        net_pay: 66.97,
        withholding_tax: 0,
        social_security_tax: 4.50,
        employer_social_security_tax: 4.50,
        medicare_tax: 1.05,
        employer_medicare_tax: 1.05)

      report = described_class.new(company, 2026, 2).generate
      check = report[:review_checks].find { |row| row[:key] == "employment_tax_classification_consistent" }

      expect(report.dig(:swica, :excluded_contractor_summary)).to eq(
        employee_count: 1,
        item_count: 1,
        total_wages: 72.52
      )
      expect(check[:status]).to eq("needs_review")
      expect(check.dig(:details, :issue_count)).to eq(1)
      expect(check.dig(:details, :issues, 0)).to include(
        payroll_item_id: item.id,
        employee_id: employee.id,
        gross_pay: 72.52,
        employee_tax: 5.55,
        employer_tax: 5.55
      )
    end
  end
end
