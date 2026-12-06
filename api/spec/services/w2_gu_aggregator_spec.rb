require "rails_helper"

RSpec.describe W2GuAggregator do
  let(:company) { create(:company, name: "Guam Biz Inc", ein: "91-1234567") }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department, ssn_encrypted: "123-45-6789") }

  describe "#generate" do
    it "keeps filing caveats readable while retaining structured compliance issues" do
      report = described_class.new(company, 2026).generate
      expect(report[:meta][:caveats]).to include(
        "Employees missing an SSN are flagged in the compliance issues.",
        "If payroll items were committed before tips were included in gross pay, Box 1/Box 5 may understate total compensation for those periods. Verify transition-year rows manually."
      )
      expect(report[:meta][:caveats].join(" ")).not_to match(/compliance_issues|gross_pay/)
      expect(report[:compliance_issues]).to eq([])
    end

    it "uses historical payroll-item classification after the worker becomes a contractor" do
      historical_employee = create(:employee, :contractor,
        company: company,
        department: department,
        first_name: "Historical",
        last_name: "Employee",
        ssn_encrypted: "123-45-6789")
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 1, 1),
        end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 18))
      create(:payroll_item,
        pay_period: pay_period,
        employee: historical_employee,
        company: company,
        employment_type: "hourly",
        gross_pay: 500.0,
        withholding_tax: 25.0,
        social_security_tax: 31.0,
        medicare_tax: 7.25)
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        employment_type: "contractor",
        gross_pay: 250.0,
        net_pay: 250.0)

      report = described_class.new(company, 2026).generate
      row = report[:employees].find { |candidate| candidate[:employee_id] == historical_employee.id }

      expect(row[:box1_wages_tips_other_comp]).to eq(500.0)
      expect(report[:employees].map { |candidate| candidate[:employee_id] }).not_to include(employee.id)
    end

    it "logs a warning when reported tips exceed gross pay" do
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))

      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 50.0,
        reported_tips: 100.0,
        withholding_tax: 0.0,
        social_security_tax: 3.1,
        medicare_tax: 0.73)

      allow(Rails.logger).to receive(:warn)

      described_class.new(company, 2025).generate

      expect(Rails.logger).to have_received(:warn).with(include("reported_tips=100.0 exceed gross_pay=50.0"))
    end

    it "excludes financially reversed payroll items from W-2GU boxes and totals" do
      live_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 2, 1),
        end_date: Date.new(2025, 2, 14),
        pay_date: Date.new(2025, 2, 18))
      voided_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 2, 15),
        end_date: Date.new(2025, 2, 28),
        pay_date: Date.new(2025, 3, 4))

      create(:payroll_item,
        pay_period: live_period,
        employee: employee,
        gross_pay: 1_000.0,
        withholding_tax: 100.0,
        social_security_tax: 62.0,
        medicare_tax: 14.5,
        retirement_payment: 50.0,
        reported_tips: 25.0)
      create(:payroll_item, :voided, **payroll_reversal_fixture,
        pay_period: voided_period,
        employee: employee,
        gross_pay: 500.0,
        withholding_tax: 50.0,
        social_security_tax: 31.0,
        medicare_tax: 7.25,
        retirement_payment: 10.0,
        reported_tips: 10.0)

      create(:payroll_item, :voided, pay_period: create(:pay_period, :committed, company: company, pay_date: live_period.pay_date), employee: employee,
        gross_pay: 200, withholding_tax: 20, social_security_tax: 12.4, medicare_tax: 2.9,
        retirement_payment: 10, reported_tips: 5)
      report = described_class.new(company, 2025).generate
      row = report[:employees].find { |employee_row| employee_row[:employee_id] == employee.id }

      expect(row[:box1_wages_tips_other_comp]).to eq(1140.0)
      expect(row[:box2_federal_income_tax_withheld]).to eq(120.0)
      expect(row[:box3_social_security_wages]).to eq(1170.0)
      expect(row[:box4_social_security_tax_withheld]).to eq(74.4)
      expect(row[:box5_medicare_wages_tips]).to eq(1200.0)
      expect(row[:box6_medicare_tax_withheld]).to eq(17.4)
      expect(row[:reported_tips_total]).to eq(30.0)
      expect(report[:totals][:box1_wages_tips_other_comp]).to eq(1140.0)
    end

    it "includes W-4 Step 4(c) extra withholding in W-2GU Box 2" do
      period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 14),
        pay_date: Date.new(2026, 3, 18))
      create(:payroll_item,
        pay_period: period,
        employee: employee,
        gross_pay: 1_000,
        withholding_tax: 100,
        additional_withholding: 25)

      row = described_class.new(company, 2026).generate[:employees].sole

      expect(row[:box2_federal_income_tax_withheld]).to eq(125.0)
    end


    it "uses committed 2026 tax bases and emits TP, TT, and Box 14b data" do
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 1, 1),
        end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 18))
      create(:employee_tipped_occupation,
        employee: employee,
        occupation_code: "101",
        effective_from: Date.new(2026, 1, 1))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 1_200.0,
        reported_tips: 200.0,
        cash_tips_reported: 200.0,
        social_security_taxable_wages: 1_000.0,
        social_security_taxable_tips: 200.0,
        medicare_taxable_wages: 1_200.0,
        qualified_overtime_compensation: 50.0,
        withholding_tax: 100.0,
        social_security_tax: 74.4,
        medicare_tax: 17.4)

      report = described_class.new(company, 2026).generate
      row = report[:employees].sole

      expect(row[:box3_social_security_wages]).to eq(1_000.0)
      expect(row[:box7_social_security_tips]).to eq(200.0)
      expect(row[:box5_medicare_wages_tips]).to eq(1_200.0)
      expect(row[:box12]).to include(
        include(code: "TP", amount: 200.0),
        include(code: "TT", amount: 50.0)
      )
      expect(row[:box14b_tipped_occupation_codes]).to eq([ "101" ])
      expect(report[:totals][:box12_code_tp_total]).to eq(200.0)
      expect(report[:totals][:box12_code_tt_total]).to eq(50.0)
    end

    it "blocks negative annual TP and TT amounts from Box 12" do
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 2, 1),
        end_date: Date.new(2026, 2, 14),
        pay_date: Date.new(2026, 2, 18))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: -100.0,
        reported_tips: -25.0,
        cash_tips_reported: -25.0,
        qualified_overtime_compensation: -10.0,
        social_security_taxable_wages: -75.0,
        social_security_taxable_tips: 0.0,
        medicare_taxable_wages: -100.0)

      report = described_class.new(company, 2026).generate
      row = report[:employees].sole

      expect(row[:box12]).not_to include(include(code: "TP"), include(code: "TT"))
      expect(report[:totals][:box12_code_tp_total]).to eq(0.0)
      expect(report[:totals][:box12_code_tt_total]).to eq(0.0)
      expect(report[:compliance_issues]).to include(
        "1 employee(s) have negative annual cash tips; Box 12 TP is blocked pending correction review",
        "1 employee(s) have negative annual qualified overtime; Box 12 TT is blocked pending correction review"
      )
    end

    it "prints two codes when tips came from more than two occupations, as the IRS allows, and asks staff to confirm them" do
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 14),
        pay_date: Date.new(2026, 3, 18))
      %w[101 202 303].each do |occupation_code|
        create(:employee_tipped_occupation,
          employee: employee,
          occupation_code: occupation_code,
          effective_from: Date.new(2026, 1, 1))
      end
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 500.0,
        reported_tips: 100.0,
        cash_tips_reported: 100.0,
        social_security_taxable_wages: 400.0,
        social_security_taxable_tips: 100.0,
        medicare_taxable_wages: 500.0,
        qualified_overtime_compensation: 0.0)

      report = described_class.new(company, 2026).generate

      expect(report[:employees].sole[:box14b_tipped_occupation_codes]).to eq(%w[101 202])
      expect(report[:employees].sole[:excess_box14b_tipped_occupation_codes]).to be(true)
      expect(report[:compliance_issues]).to include(
        "1 employee(s) received tips in more than two occupations; Box 14b shows two codes, as the IRS allows. Confirm them before filing"
      )
    end

    it "keeps the nonqualifying code 000 in Box 14b even when it was added last" do
      march_period = create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 18))
      june_period = create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 18))
      %w[303 202].each { |code| create(:employee_tipped_occupation, employee: employee, occupation_code: code, effective_from: Date.new(2026, 1, 1)) }
      create(:employee_tipped_occupation, employee: employee, occupation_code: "000", effective_from: Date.new(2026, 6, 1))
      [ march_period, june_period ].each do |pay_period|
        create(:payroll_item, pay_period: pay_period, employee: employee, gross_pay: 500.0, reported_tips: 100.0, cash_tips_reported: 100.0,
          social_security_taxable_wages: 400.0, social_security_taxable_tips: 100.0, medicare_taxable_wages: 500.0, qualified_overtime_compensation: 0.0)
      end

      codes = described_class.new(company, 2026).generate[:employees].sole[:box14b_tipped_occupation_codes]

      expect(codes.length).to eq(2)
      expect(codes).to include("000")
    end

    it "resolves 2027 to $192,300 without an AnnualTaxConfig row and prefers DB overrides" do
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 18))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 200_000.0,
        social_security_taxable_wages: 200_000.0,
        social_security_taxable_tips: 0.0,
        medicare_taxable_wages: 200_000.0)

      report = described_class.new(company, 2027).generate
      expect(report.dig(:meta, :ss_wage_base)).to eq(192_300.0)
      expect(report[:employees].sole[:box3_social_security_wages]).to eq(192_300.0)

      create(:annual_tax_config, tax_year: 2027, ss_wage_base: 195_000.0, verification_status: "draft")
      overridden = described_class.new(company, 2027).generate
      expect(overridden.dig(:meta, :ss_wage_base)).to eq(195_000.0)
      expect(overridden[:employees].sole[:box3_social_security_wages]).to eq(195_000.0)
    end

    it "resolves years present in AnnualTaxConfig::HISTORICAL_SS_WAGE_BASES and raises for unknown years" do
      report = described_class.new(company, 2019).generate
      expect(report.dig(:meta, :ss_wage_base)).to eq(132_900.0)

      expect { described_class.new(company, 2099).generate }
        .to raise_error(W2GuAggregator::MissingWageBase, /SS wage base not configured for 2099/)
    end

    it "uses the filing-year AnnualTaxConfig wage base before the compatibility constant" do
      create(:annual_tax_config, tax_year: 2024, ss_wage_base: 1_000.0)
      pay_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2024, 1, 1),
        end_date: Date.new(2024, 1, 14),
        pay_date: Date.new(2024, 1, 18))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 1_200.0,
        social_security_taxable_wages: 1_200.0,
        social_security_taxable_tips: 0.0,
        medicare_taxable_wages: 1_200.0)

      row = described_class.new(company, 2024).generate[:employees].sole

      expect(row[:box3_social_security_wages]).to eq(1_000.0)
    end

    it "includes an imported-only year from the applied bridge exactly once when explicitly enabled" do
      create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2025, 6, 18),
        gross_pay: 1_000,
        federal_income_tax: 100,
        social_security_tax: 62,
        medicare_tax: 14.50,
        employer_social_security_tax: 62,
        employer_medicare_tax: 14.50,
        reported_tips: 100,
        retirement: 50,
        social_security_taxable_wages: 900,
        social_security_taxable_tips: 100,
        medicare_taxable_wages: 1_000
      )

      expect(described_class.new(company, 2025, include_historical: false).generate[:employees]).to be_empty

      report = described_class.new(company, 2025).generate
      row = report[:employees].sole

      expect(row).to include(
        box1_wages_tips_other_comp: 950.0,
        box2_federal_income_tax_withheld: 100.0,
        box3_social_security_wages: 900.0,
        box4_social_security_tax_withheld: 62.0,
        box5_medicare_wages_tips: 1_000.0,
        box6_medicare_tax_withheld: 14.5,
        box7_social_security_tips: 100.0,
        source_summary: {
          cornerstone_payroll_item_count: 0,
          quickbooks_bridge_balance_count: 1
        }
      )
      expect(report.dig(:meta, :source_summary, :mode)).to eq("locked_quickbooks_plus_committed_cornerstone")
      expect(report.dig(:meta, :source_summary, :quickbooks, :bridge_balance_count)).to eq(1)
      expect(report[:meta][:caveats]).to include(a_string_matching(/raw historical paychecks are not added again/i))
    end

    it "looks up the current imported balance for every employee in one query" do
      history = lambda do |worker|
        create_historical_filing_source(
          company: company, employee: worker, pay_date: Date.new(2025, 6, 18),
          gross_pay: 1_000, federal_income_tax: 100, social_security_tax: 62, medicare_tax: 14.50,
          employer_social_security_tax: 62, employer_medicare_tax: 14.50, retirement: 50
        )
      end
      balance_lookups = lambda do
        lookups = 0
        callback = lambda do |*, payload|
          lookups += 1 if payload[:sql].match?(/FROM "historical_employee_ytd_balances".*ORDER BY.*through_pay_date/m)
        end
        report = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { described_class.new(company, 2025).generate }
        [ lookups, report ]
      end
      history.call(employee)
      baseline, = balance_lookups.call
      workers = Array.new(4) { create(:employee, company: company, department: department, ssn_encrypted: "123-45-6789") }
      workers.each(&history)

      lookups, report = balance_lookups.call

      expect(baseline).to eq(1)
      expect(lookups).to eq(baseline)
      expect(report[:employees].length).to eq(5)
      expect(report[:employees]).to all(include(box3_social_security_wages: 1_000.0, box12: [ a_hash_including(code: "D", amount: 50.0) ]))
    end

    it "includes reportable native items before the imported balance's through date" do
      period = create(:pay_period, :committed, company: company,
        start_date: Date.new(2025, 5, 1), end_date: Date.new(2025, 5, 14), pay_date: Date.new(2025, 5, 18))
      item = create(:payroll_item, company: company, employee: employee, pay_period: period)
      create_historical_filing_source(company: company, employee: employee, pay_date: Date.new(2025, 6, 18),
        gross_pay: 1_000, federal_income_tax: 100, social_security_tax: 62, medicare_tax: 14.50,
        employer_social_security_tax: 62, employer_medicare_tax: 14.50)

      expect(YearEnd::W2PayrollItems.scope(company.id, 2025)).to contain_exactly(item)
    end

    it "adds imported bridge balances and committed payroll once in a mixed transition year" do
      create_historical_filing_source(
        company: company,
        employee: employee,
        pay_date: Date.new(2025, 6, 18),
        gross_pay: 1_000,
        federal_income_tax: 100,
        social_security_tax: 62,
        medicare_tax: 14.50,
        employer_social_security_tax: 62,
        employer_medicare_tax: 14.50,
        reported_tips: 100,
        retirement: 50,
        social_security_taxable_wages: 900,
        social_security_taxable_tips: 100,
        medicare_taxable_wages: 1_000
      )
      live_period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2025, 7, 1),
        end_date: Date.new(2025, 7, 14),
        pay_date: Date.new(2025, 7, 18)
      )
      create(
        :payroll_item,
        company: company,
        employee: employee,
        pay_period: live_period,
        gross_pay: 500,
        withholding_tax: 50,
        social_security_tax: 31,
        medicare_tax: 7.25,
        social_security_taxable_wages: 500,
        social_security_taxable_tips: 0,
        medicare_taxable_wages: 500
      )

      row = described_class.new(company, 2025, include_historical: true).generate[:employees].sole

      expect(row).to include(
        box1_wages_tips_other_comp: 1_450.0,
        box2_federal_income_tax_withheld: 150.0,
        box3_social_security_wages: 1_400.0,
        box4_social_security_tax_withheld: 93.0,
        box5_medicare_wages_tips: 1_500.0,
        box6_medicare_tax_withheld: 21.75,
        box7_social_security_tips: 100.0,
        source_summary: {
          cornerstone_payroll_item_count: 1,
          quickbooks_bridge_balance_count: 1
        }
      )
    end
  end

  describe ".box14b_codes" do
    it "keeps 000 among three codes when it comes last" do
      expect(described_class.box14b_codes(%w[101 202 000])).to eq(%w[000 101])
    end

    it "keeps any two of three codes without 000" do
      expect(described_class.box14b_codes(%w[101 202 303])).to eq(%w[101 202])
    end

    it "keeps exactly two codes as they are, with or without 000" do
      expect(described_class.box14b_codes(%w[101 202])).to eq(%w[101 202])
      expect(described_class.box14b_codes(%w[202 000])).to eq(%w[202 000])
    end

    it "keeps 000 among four codes" do
      expect(described_class.box14b_codes(%w[404 303 000 101])).to eq(%w[000 404])
    end
  end
end
