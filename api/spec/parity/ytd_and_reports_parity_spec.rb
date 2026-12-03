# frozen_string_literal: true

require_relative "parity_helper"

module Parity
  module YtdScenarios
    AS_OF_CHECK = [
      { employee_key: :hourly_overtime, item_key: :hourly_overtime_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :salaried_401k, item_key: :salaried_401k_p2, period_reader: :period2, has_check_pdf: false },
      { employee_key: :additional_withholding_med, item_key: :additional_withholding_med_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :prior_provider_ytd, item_key: :prior_provider_ytd_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :corrective_paycheck, item_key: :corrective_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :terminated_employee, item_key: :terminated_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :roth_401k, item_key: :roth_401k_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :native_non_taxable, item_key: :native_non_taxable_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :true_contractor, item_key: :true_contractor_p2, period_reader: :period2, has_check_pdf: true },
      { employee_key: :same_period_bonus, item_key: :same_period_bonus_p2, period_reader: :period2, has_check_pdf: true }
    ].freeze

    # Ordinary employees (no prior-provider QuickBooks non-taxable reimbursement)
    # whose latest employee statement YTD must match client & staff ytd_summary
    # and the staff pay run ytd_gross / ytd_net snapshot today.
    ORDINARY_YEAR_END = [
      { employee_key: :hourly_overtime, latest_item_key: :hourly_overtime_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :salaried_401k, latest_item_key: :salaried_401k_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :additional_withholding_med, latest_item_key: :additional_withholding_med_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :corrective_paycheck, latest_item_key: :corrective_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :terminated_employee, latest_item_key: :terminated_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :roth_401k, latest_item_key: :roth_401k_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :native_non_taxable, latest_item_key: :native_non_taxable_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :same_period_bonus, latest_item_key: :same_period_bonus_p2, period_reader: :period2, w2_eligible: true },
      { employee_key: :reversed_paycheck, latest_item_key: :reversed_paycheck_p1, period_reader: :period1, w2_eligible: true },
      { employee_key: :true_contractor, latest_item_key: :true_contractor_p2, period_reader: :period2, w2_eligible: false }
    ].freeze
  end
end

RSpec.describe "YTD, historical QuickBooks, reports, and W-2GU parity", type: :request do
  include Parity::ParityContext

  describe "as-of-check YTD parity across employee API, pay stub PDFs, and check stub PDF" do
    Parity::YtdScenarios::AS_OF_CHECK.each do |scenario|
      context "for #{scenario[:employee_key]}" do
        let(:fixture_scenarios) { [ scenario[:employee_key] ] }

        it "matches as-of-check YTD totals across employee API, employee PDF, client PDF, and check stub PDF" do
          views = extract_all_paycheck_views(
            employee_key: scenario[:employee_key],
            item_key: scenario[:item_key],
            period: fixture.public_send(scenario[:period_reader])
          )
          statement_views = views.slice(:employee_api, :employee_stub_pdf, :client_stub_pdf, :check_stub_pdf)
          expected_keys = %i[employee_api employee_stub_pdf client_stub_pdf]
          expected_keys << :check_stub_pdf if scenario[:has_check_pdf]
          expect(statement_views.keys).to match_array(expected_keys)

          assert_parity_table!(
            fixture: scenario[:employee_key],
            views: statement_views,
            figures: [
              [ :ytd, :gross ],
              [ :ytd, :income_tax ],
              [ :ytd, :additional_withholding ],
              [ :ytd, :total_income_tax ],
              [ :ytd, :social_security ],
              [ :ytd, :medicare_total ],
              [ :ytd, :retirement_401k ],
              [ :ytd, :roth_401k ]
            ]
          )

          # Net YTD appears on employee API, employee PDF, and client PDF (check stub SUMMARY omits YTD net).
          net_views = views.slice(:employee_api, :employee_stub_pdf, :client_stub_pdf)
          assert_parity!(
            fixture: scenario[:employee_key],
            figure: [ :ytd, :net ],
            values_by_view: net_views.transform_values { |v| dig_figure(v, [ :ytd, :net ]) }
          )
        end
      end
    end

    context "CheckGenerator YTD source and earning attribution guards" do
      let(:fixture_scenarios) { [ :hourly_overtime ] }

      it "prints the same as-of-check YTD on the check stub as the earnings statement, to the cent (L3)" do
        item = fixture.items.fetch(:hourly_overtime_p2)
        prior = fixture.items.fetch(:hourly_overtime_p1)
        # Independent of the code under test: the two committed paychecks' saved amounts.
        expected = ->(field) { (prior.public_send(field).to_d + item.public_send(field).to_d).round(2) }
        check_pdf = check_stub_pdf_extractor.extract(CheckGenerator.new(item).generate)
        stub_pdf = pay_stub_pdf_extractor.extract(PayStubGenerator.new(item, employee_copy: true).generate)

        assert_parity_table!(
          fixture: :hourly_overtime,
          views: {
            saved_paychecks: {
              ytd: {
                gross: expected.call(:gross_pay),
                income_tax: expected.call(:withholding_tax),
                social_security: expected.call(:social_security_tax),
                medicare_total: expected.call(:medicare_tax),
                taxes_printed_total: %i[withholding_tax social_security_tax medicare_tax additional_withholding].sum(0.to_d) { |f| expected.call(f) }
              }
            },
            check_stub_pdf: check_pdf,
            employee_stub_pdf: stub_pdf.merge(ytd: stub_pdf[:ytd].merge(
              taxes_printed_total: %i[income_tax social_security medicare_total].sum(0.to_d) { |f| stub_pdf.dig(:ytd, f) }
            ))
          },
          figures: [ [ :ytd, :gross ], [ :ytd, :income_tax ], [ :ytd, :social_security ], [ :ytd, :medicare_total ], [ :ytd, :taxes_printed_total ] ]
        )
        expect(check_pdf.dig(:ytd, :gross)).to be > item.gross_pay.to_d
      end

      it "gates unattributable per-earning YTD rows identically on check stub PDF and pay stub PDF" do
        # L8: Create a payroll item with an unattributable prior earning discrepancy
        # (stored earning omits a custom earning on a prior item) so PayStubGenerator
        # suppresses per-earning YTD with '—' while CheckGenerator prints it unchecked.
        item = fixture.items.fetch(:hourly_overtime_p2)
        prior = fixture.items.fetch(:hourly_overtime_p1)
        prior.update_columns(custom_earnings: [ { "label" => "Unstored Stipend", "amount" => "25.00" } ])

        stub_pdf = pay_stub_pdf_extractor.extract(PayStubGenerator.new(item, employee_copy: true).generate)
        check_pdf = check_stub_pdf_extractor.extract(CheckGenerator.new(item).generate)

        # Both PDFs still list every current earning row (so a parsing failure
        # cannot pass as "no YTD") and both total the year in GROSS/TOTAL.
        expect(stub_pdf.fetch(:earnings)).not_to be_empty
        expect(check_pdf.fetch(:earnings).map { |row| row[:amount] }).to eq(stub_pdf.fetch(:earnings).map { |row| row[:amount] })
        expect(stub_pdf.fetch(:earnings)).to all(include(amount: be_present))
        assert_parity!(
          fixture: :hourly_overtime,
          figure: [ :ytd, :gross ],
          values_by_view: { employee_stub_pdf: stub_pdf.dig(:ytd, :gross), check_stub_pdf: check_pdf.dig(:ytd, :gross) }
        )
        # Neither prints a per-earning YTD the year cannot attribute.
        expect(stub_pdf.fetch(:earnings).map { |row| row[:ytd] }).to all(be_nil)
        expect(check_pdf.fetch(:earnings).map { |row| row[:ytd] }).to all(be_nil)
      end
    end
  end

  describe "YTD summary reports vs employee statement YTD parity" do
    it "matches employee latest-statement YTD against client ytd_summary, staff ytd_summary, staff pay run snapshot, and W-2GU Box 2 for all ordinary employees" do
      year = Parity::FixtureBuilder::TAX_YEAR
      Parity::YtdScenarios::ORDINARY_YEAR_END.each do |entry|
        key = entry[:employee_key]
        employee = fixture.employees.fetch(key)
        period = fixture.public_send(entry[:period_reader])
        doc = fixture.ensure_stub_posted!(entry[:latest_item_key])
        expect(doc).to be_present, "Expected posted latest pay stub for #{key}"

        emp_stmt = employee_api(key).extract_paycheck(statement_id: doc.id)
        cli_ytd = client_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
        stf_ytd = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
        stf_run = staff_api.extract_pay_run_item(pay_period_id: period.id, employee_id: employee.id)

        expect(cli_ytd).to be_present, "Missing client_ytd_summary row for #{key}"
        expect(stf_ytd).to be_present, "Missing staff_ytd_summary row for #{key}"
        expect(stf_run.dig(:status, :visible)).to eq(true), "Missing staff_pay_period item for #{key}"

        report_views = {
          employee_api: emp_stmt,
          client_ytd_summary: cli_ytd,
          staff_ytd_summary: stf_ytd
        }
        assert_parity_table!(
          fixture: key,
          views: report_views,
          figures: [
            [ :ytd, :gross ],
            [ :ytd, :total_income_tax ],
            [ :ytd, :social_security ],
            [ :ytd, :medicare_total ],
            [ :ytd, :retirement_401k ],
            [ :ytd, :roth_401k ],
            [ :ytd, :net ]
          ]
        )

        # Staff pay run YTD snapshot (ytd_gross / ytd_net) also matches employee statement YTD.
        assert_parity_table!(
          fixture: :"#{key}_run_snapshot",
          views: {
            employee_api: emp_stmt,
            staff_pay_period: stf_run,
            staff_ytd_summary: stf_ytd
          },
          figures: [ [ :ytd, :gross ], [ :ytd, :net ] ]
        )

        # Cross-check W-2GU Box 2/4/6/12 directly against the employee's last-stub YTD.
        w2_row = staff_api.extract_w2_employee_row(employee_id: employee.id, year: year)
        if entry[:w2_eligible]
          expect(w2_row).to be_present, "Missing W-2GU row for #{key}"
          assert_parity!(
            fixture: key,
            figure: :w2_box2_vs_employee_ytd_income_tax,
            values_by_view: {
              employee_api: emp_stmt.dig(:ytd, :total_income_tax),
              staff_w2_gu: w2_row[:box2_income_tax]
            }
          )
          assert_parity!(
            fixture: key,
            figure: :w2_box4_vs_employee_ytd_ss_tax,
            values_by_view: {
              employee_api: emp_stmt.dig(:ytd, :social_security),
              staff_w2_gu: w2_row[:box4_ss_tax]
            }
          )
          assert_parity!(
            fixture: key,
            figure: :w2_box6_vs_employee_ytd_medicare_tax,
            values_by_view: {
              employee_api: emp_stmt.dig(:ytd, :medicare_total),
              staff_w2_gu: w2_row[:box6_medicare_tax]
            }
          )
          assert_parity!(
            fixture: key,
            figure: :w2_box12_d_vs_employee_ytd_401k,
            values_by_view: {
              employee_api: emp_stmt.dig(:ytd, :retirement_401k),
              staff_w2_gu: w2_row[:box12_code_d]
            }
          )
          assert_parity!(
            fixture: key,
            figure: :w2_box12_aa_vs_employee_ytd_roth_401k,
            values_by_view: {
              employee_api: emp_stmt.dig(:ytd, :roth_401k),
              staff_w2_gu: w2_row[:box12_code_aa]
            }
          )
        else
          # True 1099 contractors must not appear on W-2GU.
          expect(w2_row).to be_nil
        end
      end
    end

    it "matches YTD summary reports between client and staff APIs for every employee" do
      year = Parity::FixtureBuilder::TAX_YEAR
      fixture.employees.each do |key, employee|
        cli = client_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
        stf = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
        expect(cli).to be_present, "Missing client_ytd_summary row for #{key}"
        expect(stf).to be_present, "Missing staff_ytd_summary row for #{key}"

        assert_parity_table!(
          fixture: key,
          views: { client_ytd_summary: cli, staff_ytd_summary: stf },
          figures: [
            [ :ytd, :gross ],
            [ :ytd, :total_income_tax ],
            [ :ytd, :social_security ],
            [ :ytd, :medicare_total ],
            [ :ytd, :retirement_401k ],
            [ :ytd, :roth_401k ],
            [ :ytd, :total_deductions ],
            [ :ytd, :net ],
            [ :ytd, :non_taxable_additions_total ],
            [ :hours, :regular ],
            [ :hours, :total_hours_field ],
            [ :hours, :overtime ],
            [ :hours, :combined ]
          ]
        )
      end
    end

    context "YTD summary PDF parity (ytd_summary_pdf)" do
      let(:fixture_scenarios) { %i[hourly_overtime salaried_401k additional_withholding_med roth_401k native_non_taxable] }

      it "matches printed per-employee figures and company totals across staff/client YTD summary PDFs and JSON" do
        year = Parity::FixtureBuilder::TAX_YEAR
        staff_json = staff_api.ytd_summary(year: year)
        client_json = client_api.ytd_summary(year: year)
        staff_pdf = ytd_summary_pdf_extractor.extract(staff_api.ytd_summary_pdf_bytes(year: year))
        client_pdf = ytd_summary_pdf_extractor.extract(client_api.ytd_summary_pdf_bytes(year: year))

        expect(staff_pdf[:employees].keys).to match_array(staff_json.fetch("employees").map { |e| e["name"] })
        expect(client_pdf[:employees].keys).to match_array(client_json.fetch("employees").map { |e| e["name"] })

        fixture_scenarios.each do |key|
          employee = fixture.employees.fetch(key)
          stf_row = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
          cli_row = client_api.extract_ytd_summary_row(employee_id: employee.id, year: year)
          pdf_stf_row = staff_pdf[:employees][stf_row[:employee_name]]
          pdf_cli_row = client_pdf[:employees][cli_row[:employee_name]]
          expect(pdf_stf_row).to be_present, "Missing #{stf_row[:employee_name]} in staff ytd_summary_pdf"
          expect(pdf_cli_row).to be_present, "Missing #{cli_row[:employee_name]} in client ytd_summary_pdf"

          assert_parity_table!(
            fixture: :"#{key}_ytd_pdf",
            views: {
              staff_ytd_json: stf_row,
              client_ytd_json: cli_row,
              staff_ytd_pdf: pdf_stf_row,
              client_ytd_pdf: pdf_cli_row
            },
            figures: [
              [ :ytd, :gross ],
              [ :ytd, :total_income_tax ],
              [ :ytd, :social_security ],
              [ :ytd, :medicare_total ],
              [ :ytd, :retirement_401k ],
              [ :ytd, :roth_401k ],
              [ :ytd, :total_deductions ],
              [ :ytd, :net ],
              [ :ytd, :non_taxable_additions_total ],
              [ :hours, :regular ],
              [ :hours, :overtime ],
              [ :hours, :combined ]
            ]
          )
        end

        json_company_totals = lambda do |report|
          totals = report.fetch("company_totals")
          {
            gross_pay: money(totals["gross_pay"]),
            base_withholding_tax: money(totals["base_withholding_tax"]),
            additional_withholding: money(totals["additional_withholding"]),
            withholding_tax: money(totals["withholding_tax"]),
            social_security_tax: money(totals["social_security_tax"]),
            medicare_tax: money(totals["medicare_tax"]),
            retirement: money(totals["retirement"]),
            roth_retirement: money(totals["roth_retirement"]),
            total_deductions: money(totals["total_deductions"]),
            net_pay: money(totals["net_pay"]),
            non_taxable_additions_total: money(totals["non_taxable_additions_total"]),
            worked_hours: hours(totals["worked_hours"]),
            total_overtime_hours: hours(totals["total_overtime_hours"]),
            combined_hours: hours(totals["combined_hours"])
          }
        end

        assert_parity_table!(
          fixture: :ytd_pdf_company_totals,
          views: {
            staff_ytd_json: json_company_totals.call(staff_json),
            client_ytd_json: json_company_totals.call(client_json),
            staff_ytd_pdf: staff_pdf[:company_totals],
            client_ytd_pdf: client_pdf[:company_totals]
          },
          figures: %i[
            gross_pay base_withholding_tax additional_withholding withholding_tax
            social_security_tax medicare_tax retirement roth_retirement
            total_deductions net_pay non_taxable_additions_total
            worked_hours total_overtime_hours combined_hours
          ]
        )
        expect(staff_pdf.dig(:company_totals, :gross_pay)).to be > 0
        expect(staff_pdf.dig(:company_totals, :net_pay)).to be > 0
      end
    end

    context "prior-provider QuickBooks and bridge scenarios" do
      let(:fixture_scenarios) { [ :prior_provider_ytd ] }

      it "reconciles prior-provider YTD gross across employee stub, client/staff YTD summary reports, and staff pay run snapshot (L2)" do
        employee = fixture.employees.fetch(:prior_provider_ytd)
        doc = fixture.ensure_stub_posted!(:prior_provider_ytd_p2)
        emp_stmt = employee_api(:prior_provider_ytd).extract_paycheck(statement_id: doc.id)
        staff_ytd = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR)
        client_ytd = client_api.extract_ytd_summary_row(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR)
        staff_run = staff_api.extract_pay_run_item(pay_period_id: fixture.period2.id, employee_id: employee.id)

        expect(staff_ytd).to be_present
        expect(client_ytd).to be_present
        # Independent fixture precondition: bridge carries $150.00 non-taxable QB reimbursement.
        expect(fixture.qb_records.fetch(:ytd_balance).non_taxable_pay).to eq(BigDecimal("150.00"))
        # Every view counts the $150.00 QB non-taxable Reimbursement outside gross,
        # as the stub does: $1,810.00 taxable opening wages + $1,925.00 native.
        assert_parity!(
          fixture: :prior_provider_ytd,
          figure: [ :ytd, :gross ],
          values_by_view: {
            employee_api: emp_stmt.dig(:ytd, :gross),
            client_ytd_summary: client_ytd.dig(:ytd, :gross),
            staff_ytd_summary: staff_ytd.dig(:ytd, :gross),
            staff_pay_period: staff_run.dig(:ytd, :gross)
          }
        )
        expect(emp_stmt.dig(:ytd, :gross)).to eq(BigDecimal("3735.00"))
        report = staff_api.ytd_summary(year: Parity::FixtureBuilder::TAX_YEAR)
        row = report.fetch("employees").find { |entry| entry["employee_id"] == employee.id }
        expect(money(row["non_taxable_additions_total"])).to eq(BigDecimal("150.00"))
        expect(row["imported_basis"]).to eq(UnifiedPayrollReporting::BRIDGED)
        expect(report.dig("source_summary", "historical_ytd_bridge", "totals_basis")).to eq(UnifiedPayrollReporting::BRIDGED)
      end

      it "uses the applied YTD bridge cutoff in YTD summary reports rather than summing raw imported paychecks without cutoff" do
        # L1: Simulate a bridge balance reconciled to a different FIT figure than raw locked QB check.
        employee = fixture.employees.fetch(:prior_provider_ytd)
        balance = fixture.qb_records.fetch(:ytd_balance)
        balance.update_columns(federal_income_tax: balance.federal_income_tax + BigDecimal("12.34"))

        doc = fixture.ensure_stub_posted!(:prior_provider_ytd_p2)
        emp_stmt = employee_api(:prior_provider_ytd).extract_paycheck(statement_id: doc.id)
        staff_ytd = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR)
        expect(staff_ytd).to be_present

        assert_parity!(
          fixture: :prior_provider_ytd,
          figure: [ :ytd, :total_income_tax ],
          values_by_view: {
            employee_api: emp_stmt.dig(:ytd, :total_income_tax),
            staff_ytd_summary: staff_ytd.dig(:ytd, :total_income_tax)
          }
        )
      end

      it "labels imported figures as imported when a date range covers only part of the bridge window" do
        employee = fixture.employees.fetch(:prior_provider_ytd)
        balance = fixture.qb_records.fetch(:ytd_balance)
        balance.update_columns(federal_income_tax: balance.federal_income_tax + BigDecimal("12.34"))
        row_for = lambda do |params|
          report = staff_api.ytd_summary_for(params)
          [ report.fetch("employees").find { |entry| entry["employee_id"] == employee.id }, report ]
        end

        # Full year: the bridge balance, as the stub and W-2GU read it.
        full_row, full_report = row_for.call(year: Parity::FixtureBuilder::TAX_YEAR)
        expect(full_row["imported_basis"]).to eq(UnifiedPayrollReporting::BRIDGED)
        expect(money(full_row["withholding_tax"])).to eq((balance.federal_income_tax + fixture.items.fetch(:prior_provider_ytd_p2).total_income_tax_withheld).round(2))
        expect(full_report.dig("source_summary", "historical_ytd_bridge", "totals_basis")).to eq(UnifiedPayrollReporting::BRIDGED)
        full_pdf = ytd_summary_pdf_extractor.extract(staff_api.ytd_summary_pdf_bytes(year: Parity::FixtureBuilder::TAX_YEAR))
        expect(full_pdf.dig(:company_totals, :imported_figures_note))
          .to eq("Gross, non-taxable pay, income tax, Social Security, Medicare, deductions and net pay from the applied opening YTD balance; other figures as imported")
        pdf_emp = full_pdf[:employees][full_row["name"]]
        expect(pdf_emp).to be_present, "Missing #{full_row['name']} in staff ytd_summary_pdf"
        assert_parity_table!(
          fixture: :prior_provider_ytd_pdf_full_year,
          views: {
            staff_ytd_json: {
              gross_pay: money(full_row["gross_pay"]),
              withholding_tax: money(full_row["withholding_tax"]),
              social_security_tax: money(full_row["social_security_tax"]),
              medicare_tax: money(full_row["medicare_tax"]),
              total_deductions: money(full_row["total_deductions"]),
              net_pay: money(full_row["net_pay"]),
              non_taxable_additions_total: money(full_row["non_taxable_additions_total"]),
              worked_hours: hours(full_row["worked_hours"])
            },
            staff_ytd_pdf_employee: {
              gross_pay: pdf_emp.dig(:ytd, :gross),
              withholding_tax: pdf_emp.dig(:ytd, :total_income_tax),
              social_security_tax: pdf_emp.dig(:ytd, :social_security),
              medicare_tax: pdf_emp.dig(:ytd, :medicare_total),
              total_deductions: pdf_emp.dig(:ytd, :total_deductions),
              net_pay: pdf_emp.dig(:ytd, :net),
              non_taxable_additions_total: pdf_emp.dig(:ytd, :non_taxable_additions_total),
              worked_hours: pdf_emp.dig(:hours, :regular)
            },
            staff_ytd_pdf_company_totals: full_pdf[:company_totals]
          },
          figures: %i[gross_pay withholding_tax social_security_tax medicare_tax total_deductions net_pay non_taxable_additions_total worked_hours]
        )
        expect(full_pdf.dig(:company_totals, :gross_pay)).to eq(BigDecimal("3735.00"))

        # A range that starts after January 1 cannot use a year-to-date balance.
        part_row, part_report = row_for.call(start_date: "2026-01-10", end_date: "2026-12-31")
        qb_check = fixture.qb_records.fetch(:paycheck)
        qb_adjustment = fixture.qb_records.fetch(:adjustment)
        expect(part_row["imported_basis"]).to eq(UnifiedPayrollReporting::AS_IMPORTED)
        expect(part_report.dig("source_summary", "historical_ytd_bridge", "totals_basis")).to eq(UnifiedPayrollReporting::AS_IMPORTED)
        expect(money(part_row["withholding_tax"])).to eq(
          (qb_check.federal_income_tax + qb_adjustment.federal_income_tax + fixture.items.fetch(:prior_provider_ytd_p2).total_income_tax_withheld).round(2)
        )
        # Either way the imported reimbursement sits outside gross.
        expect(money(part_row["gross_pay"])).to eq(money(full_row["gross_pay"]))
        expect(money(part_row["non_taxable_additions_total"])).to eq(BigDecimal("150.00"))
      end

      it "represents adjusted QuickBooks paychecks consistently and clearly marks unadjusted as-imported rows in pay history" do
        employee = fixture.employees.fetch(:prior_provider_ytd)
        qb_check = fixture.qb_records.fetch(:paycheck)

        emp_qb = employee_api(:prior_provider_ytd).extract_paycheck(statement_id: "qb-#{qb_check.id}")
        client_stubs = client_api.pay_stubs_index(employee.id).fetch("quickbooks_paychecks")
        client_qb = client_stubs.find { |row| row["id"].to_i == qb_check.id }
        staff_history = staff_api.employee_pay_history(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR).fetch("history")
        staff_qb_row = staff_history.find { |row| row["key"] == "imported:#{qb_check.id}" }
        staff_adj_rows = staff_history.select { |row| row["record_type"] == "adjustment" && row["historical_paycheck_id"].to_i == qb_check.id }

        expect(client_qb).to be_present
        expect(staff_qb_row).to be_present
        expect(staff_adj_rows).not_to be_empty

        # Employee API and Client Pay Stubs agree on the adjusted QB total ($1,960.00),
        # and staff pay history's imported row ($1,910.00) + adjustment row ($50.00) sum to $1,960.00.
        staff_combined_gross = money(staff_qb_row["gross_pay"]) + staff_adj_rows.sum(0.to_d) { |r| money(r["gross_pay"]) }
        assert_parity!(
          fixture: :prior_provider_ytd_qb,
          figure: :qb_adjusted_gross,
          values_by_view: {
            employee_api: emp_qb[:gross_pay],
            client_pay_stubs: money(client_qb["gross_pay"]),
            staff_pay_history_sum: staff_combined_gross.round(2)
          }
        )

        # PLAN.md §13 L15: staff/client pay history keeps the raw imported row + separate adjustment
        # row, so the imported row must clearly label that its original amount is as-imported / before adjustments.
        qb_label_text = [
          staff_qb_row.dig("source", "label"),
          staff_qb_row["period_description"],
          staff_qb_row["adjustment_note"],
          staff_qb_row["basis_label"]
        ].compact.join(" ")
        labeled_as_imported = qb_label_text.match?(/as imported|unadjusted|before adjustment|original.*adjust/i) ||
          staff_qb_row["as_imported"] == true ||
          money(staff_qb_row["gross_pay"]) == emp_qb[:gross_pay]
        expect(labeled_as_imported).to eq(true),
          "Expected staff pay history QB row (gross #{staff_qb_row['gross_pay']}) to label its original amount as imported/unadjusted or match adjusted gross (#{emp_qb[:gross_pay]}); got source=#{staff_qb_row['source'].inspect}, period_description=#{staff_qb_row['period_description'].inspect}"
      end
    end

    context "hours and unused helper checks" do
      let(:fixture_scenarios) { %i[hourly_overtime additional_withholding_med] }

      it "uses the same total_hours definition (combined hours) in YTD summary reports as in pay stubs and pay history rows" do
        employee = fixture.employees.fetch(:hourly_overtime)
        staff_ytd = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR)
        expect(staff_ytd).to be_present

        # Period 1 (80 reg + 4 OT + 8 Holiday) + Period 2 (80 reg + 10 OT + 8 PTO + 8 Holiday) = 198 combined.
        expect(staff_ytd.dig(:hours, :combined)).to eq(BigDecimal("198.00"))
        assert_parity!(
          fixture: :hourly_overtime,
          figure: [ :hours, :total_hours_vs_combined ],
          values_by_view: {
            ytd_summary_total_hours: staff_ytd.dig(:hours, :total_hours_field),
            ytd_summary_combined_hours: staff_ytd.dig(:hours, :combined)
          }
        )
      end

      it "has no separate YTD helpers that could drop W-4 4c or the opening balance (L18)" do
        controller = Api::V1::Admin::ReportsController.new
        %i[employee_ytd_summary employee_ytd_row employee_ytd_summary_rows ytd_custom_totals_by_employee employee_reportable_ytd_items].each do |helper|
          expect(controller.respond_to?(helper, true)).to eq(false), "#{helper} should be removed; ytd_summary is the one YTD report"
        end

        employee = fixture.employees.fetch(:additional_withholding_med)
        real_ytd = staff_api.extract_ytd_summary_row(employee_id: employee.id, year: Parity::FixtureBuilder::TAX_YEAR)
        item = fixture.items.fetch(:additional_withholding_med_p2)
        expect(real_ytd.dig(:ytd, :total_income_tax)).to eq(
          (fixture.items.fetch(:additional_withholding_med_p1).total_income_tax_withheld + item.total_income_tax_withheld).round(2)
        )
      end
    end
  end

  describe "W-2GU and employee tax forms parity" do
    let(:include_w2_copies) { true }
    let(:fixture_scenarios) { %i[hourly_overtime salaried_401k roth_401k] }

    it "lists the posted 2026 W-2GU tax form and reconciles every official W-2GU PDF box (Copy B & Copy C) against the employee's last-stub YTD and Staff W-2GU JSON" do
      year = Parity::FixtureBuilder::TAX_YEAR
      [
        { key: :hourly_overtime, latest_item_key: :hourly_overtime_p2, expected_suffix: "JR" },
        { key: :salaried_401k, latest_item_key: :salaried_401k_p2, expected_suffix: "" },
        { key: :roth_401k, latest_item_key: :roth_401k_p2, expected_suffix: "" }
      ].each do |entry|
        key = entry[:key]
        employee = fixture.employees.fetch(key)
        forms = employee_api(key).tax_forms_list.fetch("tax_forms")
        form_2026 = forms.find { |f| f["tax_year"] == year }
        expect(form_2026).to be_present, "Expected 2026 W-2GU form listed for #{key}"
        expect(form_2026["pdf_available"]).to eq(true)

        w2_doc = fixture.w2_documents.fetch(key)
        w2_pdf = w2_gu_pdf_extractor.extract(employee_api(key).tax_form_pdf_bytes(w2_doc.id))
        w2_row = staff_api.extract_w2_employee_row(employee_id: employee.id, year: year)
        expect(w2_row).to be_present

        # Compare W-2GU PDF Copy B & Copy C coordinate boxes against Staff W-2GU JSON
        # AND directly against the employee's last posted pay stub YTD.
        stub_doc = fixture.ensure_stub_posted!(entry[:latest_item_key])
        emp_last_stub = employee_api(key).extract_paycheck(statement_id: stub_doc.id)
        emp_ytd_gross = emp_last_stub.dig(:ytd, :gross)
        emp_ytd_401k = emp_last_stub.dig(:ytd, :retirement_401k)
        emp_ytd_roth = emp_last_stub.dig(:ytd, :roth_401k)
        # Pre-tax 401(k) reduces Box 1 federal/Guam wages; Roth 401(k) does not.
        expected_from_stub = {
          box1_wages: (emp_ytd_gross - emp_ytd_401k).round(2),
          box2_income_tax: emp_last_stub.dig(:ytd, :total_income_tax),
          box3_ss_wages: [ emp_ytd_gross, BigDecimal("184500.00") ].min.round(2),
          box4_ss_tax: emp_last_stub.dig(:ytd, :social_security),
          box5_medicare_wages: emp_ytd_gross,
          box6_medicare_tax: emp_last_stub.dig(:ytd, :medicare_total),
          box12_code_d: emp_ytd_401k,
          box12_code_aa: emp_ytd_roth
        }

        assert_parity_table!(
          fixture: :"#{key}_w2_gu",
          views: {
            employee_last_stub_ytd: expected_from_stub,
            employee_w2_pdf_copy_b: w2_pdf.fetch(:copy_b),
            employee_w2_pdf_copy_c: w2_pdf.fetch(:copy_c),
            staff_w2_gu_json: w2_row
          },
          figures: %i[
            box1_wages box2_income_tax box3_ss_wages box4_ss_tax
            box5_medicare_wages box6_medicare_tax box12_code_d box12_code_aa
          ]
        )

        # W-2GU official form prints coded name suffix in its dedicated Box e Suff. box.
        expect(w2_pdf.dig(:copy_b, :suffix)).to eq(entry[:expected_suffix])
        expect(w2_pdf.dig(:copy_c, :suffix)).to eq(entry[:expected_suffix])
      end
    end

    context "native payroll on or before bridge cutoff (L16)" do
      include EnforcedRlsHelpers

      def connection = ActiveRecord::Base.connection

      let(:include_w2_copies) { false }
      let(:fixture_scenarios) { [ :prior_provider_ytd ] }
      let(:employee) { fixture.employees.fetch(:prior_provider_ytd) }
      let(:balance) { fixture.qb_records.fetch(:ytd_balance) }
      let(:later_item) { fixture.items.fetch(:prior_provider_ytd_p2) }
      let(:year) { Parity::FixtureBuilder::TAX_YEAR }

      # A native run paid inside the bridge window. Current guards refuse to
      # create or commit one (the first bridge needs a client with no pay
      # periods, and every period must follow the boundary), so this is older
      # data: the period skips only that check, then commits through the real
      # lifecycle. amounts: saved figures that repeat an imported paycheck.
      def overlap_run!(pay_date:, hours: BigDecimal("40.00"), amounts: nil, check_date: nil, employment_type: "hourly")
        allow_any_instance_of(PayPeriod).to receive(:starts_after_historical_ytd_boundary)
        period = PayPeriod.create!(company: fixture.company, status: "approved",
          start_date: pay_date - 15, end_date: pay_date - 2, pay_date: pay_date)
        item = period.payroll_items.build(company: fixture.company, employee: employee, employment_type: "hourly",
          pay_rate: BigDecimal("22.00"), hours_worked: hours, payment_delivery_method: "direct_deposit")
        PayrollCalculator.for(employee, item).calculate
        item.save!
        TenantScope.with_company(fixture.company.id) do
          PayPeriodLifecycleService.new(pay_period: period, actor: fixture.staff_user).commit!
        end
        expect(period.reload).to be_committed
        # Older data whose saved figures differ from what a fresh calculation gives.
        updates = { **(amounts || {}), **(check_date ? { check_date: check_date } : {}), employment_type: employment_type }
        item.update_columns(**updates)
        item.reload
      end

      def w2_boxes
        row = staff_api.extract_w2_employee_row(employee_id: employee.id, year: year)
        row.slice(:box1_wages, :box2_income_tax, :box3_ss_wages, :box4_ss_tax, :box5_medicare_wages, :box6_medicare_tax)
      end

      def statement_ytd
        doc = fixture.ensure_stub_posted!(:prior_provider_ytd_p2)
        employee_api(:prior_provider_ytd).extract_paycheck(statement_id: doc.id)
      end

      def preflight_codes
        W2GuPreflightValidator.new(company: fixture.company, year: year).run.fetch(:findings).map { |finding| finding[:code] }
      end

      def overlaps
        PayrollBridgeOverlap.new(company_id: fixture.company.id, year: year).call
      end

      it "keeps counting as before, flags the run, and blocks W-2GU preflight, mark-ready and final files" do
        TenantScope.with_company(fixture.company.id) do
          FactoryBot.create(:payroll_filing_responsibility, :annual, company: fixture.company, tax_year: year,
            filing_type: "w2_gu", responsible_party: "cornerstone", imported_payroll_inclusion: "included", reviewed_by: fixture.staff_user)
        end
        before_boxes = w2_boxes
        before_statement = statement_ytd
        # Marked ready on today's inputs, as the fixture's own W-2GU posting does.
        ready_before = TenantScope.with_company(fixture.company.id) do
          snapshot = W2GuOfficialCopies.snapshot(fixture.company, year)
          W2FilingReadiness.find_or_initialize_by(company: fixture.company, year: year).update!(
            status: "filing_ready", preflight_fingerprint: snapshot.fetch(:fingerprint), ready_fingerprint: snapshot.fetch(:fingerprint),
            marked_ready_at: Parity::FixtureBuilder::POSTING_NOW, marked_ready_by: fixture.staff_user, notes: "Parity L16"
          )
          W2GuOfficialCopies.snapshot(fixture.company, year)
        end
        expect(ready_before[:final]).to eq(true)

        overlap_item = overlap_run!(pay_date: Date.new(2026, 1, 9))
        overlap = overlaps.sole
        expect([ overlap.payroll_item.id, overlap.proposal ]).to eq([ overlap_item.id, :distinct ])
        expect(overlap.evidence["suggestion"]).to eq("distinct")

        # Counting is exactly as before this change: the statement leaves the
        # run out, W-2GU counts it on top of the bridge.
        stmt = statement_ytd
        expect(stmt.dig(:ytd, :gross)).to eq(before_statement.dig(:ytd, :gross))
        expect(stmt.dig(:ytd, :gross)).to eq((balance.statement_gross_pay + later_item.gross_pay.to_d).round(2))
        after_boxes = w2_boxes
        expect(after_boxes[:box2_income_tax] - before_boxes[:box2_income_tax]).to eq(overlap_item.withholding_tax.to_d)

        # The statement says so, and filing is blocked everywhere.
        expect(employee_api(:prior_provider_ytd).statement_detail(fixture.ensure_stub_posted!(:prior_provider_ytd_p2).id)["ytd_note"])
          .to eq(PayrollBridgeOverlap::EMPLOYEE_NOTE)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        expect(staff_api.post("/api/v1/admin/reports/w2_gu_preflight", year: year).first).to eq(200)
        status, body = staff_api.post("/api/v1/admin/reports/w2_gu_mark_ready", year: year)
        expect([ status, body["error"] ]).to eq([ 422, "Cannot mark filing ready with blocking findings" ])
        expect(body.dig("revalidation", "findings")).to include(a_hash_including("code" => "BRIDGE_OVERLAP_NEEDS_DISPOSITION"))
        snapshot = TenantScope.with_company(fixture.company.id) { W2GuOfficialCopies.snapshot(fixture.company, year) }
        expect(snapshot[:fingerprint]).not_to eq(ready_before[:fingerprint])
        expect(snapshot[:final]).to eq(false)
        expect(W2GuOfficialCopies.final?(company: fixture.company, year: year, readiness: snapshot[:readiness],
          fingerprint: ready_before[:fingerprint])).to eq(false)
        # Not even watermarked drafts of the official copies.
        %w[w2_gu_employee_copies w2_gu_copy_1_drt].each do |endpoint|
          expect(staff_api.get("/api/v1/admin/reports/#{endpoint}", year: year))
            .to eq([ 422, { "error" => PayrollBridgeOverlap::FILING_BLOCKED } ]), endpoint
        end
      end

      it "suggests a duplicate for a run repeating an imported paycheck, for review only" do
        qb_check = fixture.qb_records.fetch(:paycheck)
        before_boxes = w2_boxes
        duplicate = overlap_run!(pay_date: qb_check.pay_date, hours: BigDecimal("80.00"), amounts: {
          gross_pay: qb_check.gross_pay, net_pay: qb_check.net_pay, withholding_tax: qb_check.federal_income_tax,
          social_security_tax: qb_check.social_security_tax, medicare_tax: qb_check.medicare_tax
        })
        overlap = overlaps.sole
        expect([ overlap.proposal, overlap.matched_paycheck_id ]).to eq([ :duplicate, qb_check.id ])
        expect(overlap.evidence.dig("imported_paychecks", 0)).to include("same_pay_date" => true, "same_amounts" => true)

        # Nothing is applied from the suggestion: W-2GU still counts it and filing stays blocked.
        expect(w2_boxes[:box2_income_tax] - before_boxes[:box2_income_tax]).to eq(duplicate.withholding_tax.to_d)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
      end

      it "calls a run sharing the pay date but not the amounts ambiguous" do
        overlap_run!(pay_date: fixture.qb_records.fetch(:paycheck).pay_date)
        expect(overlaps.sole.proposal).to eq(:ambiguous)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
      end

      def decision_input(overlap, disposition, **extra)
        {
          tax_year: year, payroll_item_id: overlap.payroll_item.id, historical_import_batch_id: overlap.batch_id,
          historical_ytd_bridge_id: overlap.bridge.id, bridge_revision: overlap.bridge.revision,
          evidence_digest: overlap.decision_digest, supersedes_id: overlap.latest_decision&.id,
          disposition: disposition, reason: "Compared synthetic payment records.",
          reviewed_paycheck_ids: disposition == "distinct" ? overlap.reviewed_paycheck_ids : [],
          **extra
        }
      end

      def save_review(input)
        staff_api.post("/api/v1/admin/year_end/bridge_overlap_decisions", decision: input)
      end

      def checklist
        status, body = staff_api.get("/api/v1/admin/year_end/checklist", year: year)
        expect(status).to eq(200)
        body.fetch("data")
      end

      it "returns a validation error for a decision that is a string" do
        status, body = save_review("pending")

        expect(status).to eq(422)
        expect(body.fetch("error")).to include("decision")
      end

      it "rejects invalid predecessors and fractional IDs, and accepts decimal integer strings" do
        check = fixture.qb_records.fetch(:paycheck)
        overlap_run!(pay_date: check.pay_date)
        overlap = overlaps.sole
        duplicate = decision_input(overlap, "duplicate", historical_paycheck_id: check.id)
        %i[payroll_item_id historical_import_batch_id historical_ytd_bridge_id bridge_revision].each do |field|
          expect(save_review(duplicate.merge(field => duplicate.fetch(field) + 0.5)).first).to eq(409), field.to_s
        end
        expect(save_review(duplicate.merge(supersedes_id: "not-an-id")).first).to eq(409)
        expect(save_review(duplicate.merge(supersedes_id: [ "not-an-id" ])).first).to eq(422)
        expect(save_review(duplicate.merge(historical_paycheck_id: check.id + 0.5)).first).to eq(422)
        distinct = decision_input(overlap, "distinct")
        expect(save_review(distinct.merge(reviewed_paycheck_ids: [ check.id + 0.5 ])).first).to eq(422)
        expect(overlaps.sole.latest_decision).to be_nil

        strings = duplicate.transform_values { |value| value.is_a?(Integer) ? "0#{value}" : value }.merge(tax_year: year)
        status, body = save_review(strings)
        expect(status).to eq(201), body.inspect
        successor = decision_input(overlaps.sole, "pending")
        expect(save_review(successor.merge(supersedes_id: successor.fetch(:supersedes_id) + 0.5)).first).to eq(409)
        expect(save_review(successor.merge(supersedes_id: nil)).first).to eq(409)
        expect(save_review(successor.merge(supersedes_id: successor.fetch(:supersedes_id).to_s)).first).to eq(201)
      end

      it "keeps an exact imported match after the cutoff visible without suggesting it as a target" do
        check = fixture.qb_records.fetch(:paycheck)
        outside_date = balance.through_pay_date + 7
        outside = HistoricalPaycheck.insert_all!([ check.attributes.except("id").merge(
          "pay_date" => outside_date, "gross_pay" => 25, "net_pay" => 20, "external_key" => "synthetic-after-cutoff"
        ) ]).rows.sole.sole
        overlap_run!(pay_date: balance.through_pay_date, check_date: outside_date, amounts: { gross_pay: 25, net_pay: 20 })

        overlap = overlaps.sole
        expect(overlap).to have_attributes(proposal: :ambiguous, matched_paycheck_id: nil, duplicate_candidate_ids: [ check.id ])
        expect(overlap.evidence.fetch("imported_paychecks")).to include(
          a_hash_including("id" => outside, "same_pay_date" => true, "same_amounts" => true))
      end

      def fingerprint
        W2FilingInputsFingerprint.new(company: fixture.company, year: year).call
      end

      def replace_bridge!(through_pay_date: balance.through_pay_date)
        old_bridge = fixture.qb_records.fetch(:bridge)
        bridge = old_bridge.dup
        bridge.update!(revision: old_bridge.revision + 1, supersedes_historical_ytd_bridge: old_bridge, applied_at: old_bridge.applied_at + 1.day,
          preview_summary: old_bridge.preview_summary.merge("through_pay_date" => through_pay_date.iso8601))
        balance.dup.update!(historical_ytd_bridge: bridge, through_pay_date: through_pay_date)
        bridge
      end

      it "keeps an ambiguous paycheck pending after staff request more evidence, then counts a distinct paycheck once" do
        check = fixture.qb_records.fetch(:paycheck)
        item = overlap_run!(pay_date: check.pay_date)
        pending_boxes = w2_boxes
        pending_statement = statement_ytd
        pending_fingerprint = fingerprint
        input = decision_input(overlaps.sole, "pending")
        post "/api/v1/admin/year_end/bridge_overlap_decisions", params: { decision: input }, headers: client_headers, as: :json
        expect(response).to have_http_status(:forbidden)
        expect(save_review(input.merge(reason: " ")).first).to eq(422)
        expect(save_review(input).first).to eq(201)
        expect(w2_boxes).to eq(pending_boxes)
        expect(statement_ytd).to eq(pending_statement)
        expect(fingerprint).to eq(pending_fingerprint)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")

        expect(save_review(input).first).to eq(409)
        distinct = decision_input(overlaps.sole, "distinct")
        expect(save_review(distinct.merge(reviewed_paycheck_ids: [])).first).to eq(422)
        status, body = save_review(distinct)
        expect(status).to eq(201), body.inspect
        expect(body.fetch("data")).to include("supersedes_id" => distinct[:supersedes_id], "reviewed_paycheck_ids" => [ check.id ])
        expect(w2_boxes).to eq(pending_boxes)
        expect(fingerprint).not_to eq(pending_fingerprint)
        expect(preflight_codes).not_to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        expect(statement_ytd.dig(:ytd, :gross) - pending_statement.dig(:ytd, :gross)).to eq(item.gross_pay.to_d)
        expect(StatementYtdFigures.new.call(later_item.reload).gross).to eq(statement_ytd.dig(:ytd, :gross))
        expect(employee_api(:prior_provider_ytd).statement_detail(fixture.ensure_stub_posted!(:prior_provider_ytd_p2).id)["ytd_note"]).to be_nil
      end

      it "omits a duplicate from every W-2 box, then reopens it when the bridge revision changes" do
        check = fixture.qb_records.fetch(:paycheck)
        baseline_boxes = w2_boxes
        overlap_run!(pay_date: check.pay_date, hours: BigDecimal("80.00"), amounts: { gross_pay: check.gross_pay, net_pay: check.net_pay })
        pending_boxes = w2_boxes
        pending_ytd = statement_ytd
        pending_digest = fingerprint
        input = decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)
        status, body = save_review(input)
        expect(status).to eq(201), body.inspect
        expect(w2_boxes).to eq(baseline_boxes)
        expect(statement_ytd.dig(:ytd)).to eq(pending_ytd.dig(:ytd))
        expect(fingerprint).not_to eq(pending_digest)
        expect(preflight_codes).not_to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")

        bridge = replace_bridge!
        expect(overlaps.sole.bridge.id).to eq(bridge.id)
        expect(overlaps.sole.active_decision).to be_nil
        expect(w2_boxes).to eq(pending_boxes)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        expect(save_review(input.merge(supersedes_id: body.dig("data", "id"))).first).to eq(409)
        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        expect(w2_boxes).to eq(baseline_boxes)
      end

      {
        PayrollStatementYtdSources => ->(item) { PayrollStatementYtdSources.new(item).totals.fetch(:gross) },
        StatementYtdFigures => ->(item) { StatementYtdFigures.new.call(item).gross }
      }.each do |reader, gross_for|
        it "binds #{reader} overlap decisions to the opening balance used by each stub" do
          check = fixture.qb_records.fetch(:paycheck)
          item = overlap_run!(pay_date: balance.through_pay_date)
          stub_gross = -> { [ item, later_item ].map(&gross_for) }
          # The staff reader prints imported non-taxable reimbursements as other pay.
          opening_gross = reader == StatementYtdFigures ? balance.statement_gross_pay : balance.gross_pay
          pending = [ opening_gross, opening_gross + later_item.gross_pay ]
          expect(stub_gross.call).to eq(pending)

          expect(save_review(decision_input(overlaps.sole, "distinct")).first).to eq(201)
          expect(stub_gross.call).to eq(pending.map { |gross| gross + item.gross_pay })

          bridge = replace_bridge!(through_pay_date: balance.through_pay_date + 1.day)
          expect(overlaps.sole.bridge).to eq(bridge)
          expect(stub_gross.call).to eq(pending)

          # Only the later stub can use the new opening balance.
          expect(save_review(decision_input(overlaps.sole, "distinct")).first).to eq(201)
          expect(stub_gross.call).to eq([ pending.first, pending.last + item.gross_pay ])

          expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
          expect(stub_gross.call).to eq(pending)
        end
      end

      context "when staff match an earlier paycheck to an imported payment" do
        let(:earlier_item) { overlap_run!(pay_date: Date.new(2026, 1, 9)) }

        before do
          earlier_item
          imported = fixture.qb_records.fetch(:paycheck)
          expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: imported.id)).first).to eq(201)
        end

        it "keeps the paycheck in its own stub YTD before the opening balance applies" do
          expect(PayrollStatementYtdSources.new(earlier_item).totals[:gross]).to eq(880.to_d)
        end

        it "keeps the paycheck in its own staff statement figures before the opening balance applies" do
          expect(StatementYtdFigures.new.call(earlier_item).gross).to eq(880.to_d)
        end

        it "counts the imported payment once on a later stub that uses the opening balance" do
          expected = balance.statement_gross_pay + later_item.gross_pay
          expect(statement_ytd.dig(:ytd, :gross)).to eq(expected)
          expect(StatementYtdFigures.new.call(later_item).gross).to eq(expected)
        end

        it "leaves the duplicate out of W-2GU when the full-year opening balance is included" do
          expect(YearEnd::W2PayrollItems.scope(fixture.company.id, year).where(id: earlier_item.id)).not_to exist
          expect(YearEnd::W2PayrollItems.scope(fixture.company.id, year, include_historical: false).where(id: earlier_item.id)).to exist
        end
      end

      it "blocks checklist sign-off and distinguishes eligible, ineligible, and claimed imported checks" do
        create(:payroll_filing_responsibility, :annual, company: fixture.company, tax_year: year,
          filing_type: "w2_gu", responsible_party: "cornerstone", imported_payroll_inclusion: "included", reviewed_by: fixture.staff_user)
        check = fixture.qb_records.fetch(:paycheck)
        outside_id = HistoricalPaycheck.insert_all!([ check.attributes.except("id").merge(
          "pay_date" => balance.through_pay_date + 1, "external_key" => "synthetic-after-balance"
        ) ]).rows.sole.sole
        first = overlap_run!(pay_date: Date.new(2026, 1, 9))
        second = overlap_run!(pay_date: check.pay_date)
        first_overlap = overlaps.find { |overlap| overlap.payroll_item.id == first.id }
        expect(save_review(decision_input(first_overlap, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)

        # Clear unrelated checks in this fixture so the pending overlap alone blocks sign-off.
        allow_any_instance_of(YearEnd::Checklist).to receive(:w2_steps_before_ready).and_return([])
        ready = checklist.fetch("steps").find { |step| step["key"] == "mark_ready" }
        expect(ready.fetch("issues")).to include(a_hash_including("code" => "BRIDGE_OVERLAP_NEEDS_DISPOSITION"))
        expect(ready.fetch("data")).to include("can_mark_ready" => false, "pending_bridge_overlaps" => 1, "remaining_before_ready" => 0)
        cards = ready.dig("data", "bridge_overlaps").index_by { |card| card.dig("payroll_item", "id") }
        expect(cards.fetch(first.id).fetch("imported_paychecks")).to include(
          a_hash_including("id" => check.id, "eligible_target" => true, "already_claimed" => false))
        expect(cards.fetch(second.id).fetch("imported_paychecks")).to contain_exactly(
          a_hash_including("id" => check.id, "eligible_target" => true, "already_claimed" => true),
          a_hash_including("id" => outside_id, "eligible_target" => false, "already_claimed" => false))
      end

      it "returns a top-level review card when the client files its own W-2GU" do
        create(:payroll_filing_responsibility, :annual, company: fixture.company, tax_year: year,
          filing_type: "w2_gu", responsible_party: "client", imported_payroll_inclusion: "included", reviewed_by: fixture.staff_user)
        item = overlap_run!(pay_date: Date.new(2026, 1, 9))

        result = checklist
        expect(result).to include("files_w2" => false)
        expect(result).to include("pending_bridge_overlaps" => 1)
        expect(result.fetch("bridge_overlaps")).to contain_exactly(a_hash_including("payroll_item" => a_hash_including("id" => item.id)))
        expect(result.fetch("steps").find { |step| step["key"] == "mark_ready" }).to include("status" => "not_needed")
      end

      it "rejects mark-ready at the checklist gate while an overlap is pending" do
        create(:payroll_filing_responsibility, :annual, company: fixture.company, tax_year: year,
          filing_type: "w2_gu", responsible_party: "cornerstone", imported_payroll_inclusion: "included", reviewed_by: fixture.staff_user)
        overlap_run!(pay_date: Date.new(2026, 1, 9))
        # Exercise the checklist gate independently of the earlier preflight gate.
        allow_any_instance_of(YearEnd::Checklist).to receive(:w2_steps_before_ready).and_return([])
        allow_any_instance_of(W2GuPreflightValidator).to receive(:run).and_wrap_original do |run|
          run.call.merge(blocking_count: 0, findings: [])
        end
        expect(staff_api.post("/api/v1/admin/reports/w2_gu_preflight", year: year).first).to eq(200)

        status, body = staff_api.post("/api/v1/admin/reports/w2_gu_mark_ready", year: year)

        expect(status).to eq(422), body.inspect
        expect(body.fetch("year_end_blockers")).to contain_exactly(a_hash_including("code" => "BRIDGE_OVERLAP_NEEDS_DISPOSITION"))
        expect(W2FilingReadiness.find_by!(company: fixture.company, year: year).marked_ready_at).to be_nil
      end

      it "reuses the W-2GU duplicate lookup within a checklist request and runs it again on the next request" do
        create(:payroll_filing_responsibility, :annual, company: fixture.company, tax_year: year,
          filing_type: "w2_gu", responsible_party: "cornerstone", imported_payroll_inclusion: "included", reviewed_by: fixture.staff_user)
        lookups = 0
        allow_any_instance_of(PayrollBridgeOverlap).to receive(:resolved).and_wrap_original do |resolve|
          lookups += 1
          resolve.call
        end

        2.times do |request_index|
          checklist
          expect(lookups).to eq(request_index + 1)
        end
      end

      it "writes the separate paycheck's wages into EFW2 and excludes them when the same payment is already imported" do
        company = fixture.company
        # The parity fixture's EIN is deliberately invalid (00- prefix); EFW2 requires a valid one.
        company.update!(filing_contact_name: "Synthetic Employer", email: "payroll@example.com", ein: "66-1234567")
        employee.update!(ssn_encrypted: "123-45-6789")
        later_item.update_columns(qualified_overtime_compensation: 55)
        submitter = FilingSubmitter.create!(organization: company.organization, ein: "98-7654321",
          name: "Synthetic Practice", address_line1: "1 Main St", city: "Hagatna", state: "GU", zip: "96910",
          contact_name: "Synthetic Reviewer", contact_phone: "6715550100", contact_email: "filing@example.com", bso_user_id: "ABCDEFGH")
        generate = -> { Efw2W2GuGenerator.new(company: company, year: year, submitter: submitter).generate }
        box1_cents = ->(file) { file.split("\r\n").find { |record| record.start_with?("RO") }.byteslice(362, 11).to_i }
        baseline = generate.call

        check = fixture.qb_records.fetch(:paycheck)
        item = overlap_run!(pay_date: Date.new(2026, 1, 9))
        expect(save_review(decision_input(overlaps.sole, "distinct")).first).to eq(201)
        expect(box1_cents.call(generate.call)).to eq(box1_cents.call(baseline) + (item.fit_taxable_wages * 100).to_i)

        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        expect(generate.call).to eq(baseline)
      end

      it "allows two identical deposits to claim the imported check only once and releases the claim when evidence changes" do
        check = fixture.qb_records.fetch(:paycheck)
        amounts = { gross_pay: check.gross_pay, net_pay: check.net_pay }
        first = overlap_run!(pay_date: check.pay_date, amounts: amounts)
        second = overlap_run!(pay_date: check.pay_date, amounts: amounts)
        first_overlap, second_overlap = overlaps
        expect([ first_overlap.payroll_item.id, second_overlap.payroll_item.id ]).to eq([ first.id, second.id ])
        expect(overlaps.map(&:proposal)).to eq([ :duplicate, :duplicate ])
        expect(save_review(decision_input(first_overlap, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        input = decision_input(second_overlap, "duplicate", historical_paycheck_id: check.id)
        expect(save_review(input)).to eq([ 409, { "error" => "That imported paycheck is already linked to another Cornerstone paycheck.", "code" => "imported_paycheck_claimed" } ])

        first.update_columns(net_pay: check.net_pay + 1)
        expect(overlaps.first.active_decision).to be_nil
        expect(save_review(input).first).to eq(201)
        first.update_columns(net_pay: check.net_pay)
        expect(overlaps.map { |overlap| overlap.active_decision&.payroll_item_id }).to eq([ nil, second.id ])
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
      end

      it "keeps the overlap pending when the evidence changes and returns before anyone reads it" do
        check = fixture.qb_records.fetch(:paycheck)
        item = overlap_run!(pay_date: check.pay_date, amounts: { gross_pay: check.gross_pay, net_pay: check.net_pay })
        original_digest = overlaps.sole.decision_digest
        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        decision = overlaps.sole.active_decision

        item.update_columns(net_pay: check.net_pay)
        expect(overlaps.sole.active_decision).to eq(decision)
        item.update_columns(net_pay: check.net_pay + 1)
        item.update_columns(net_pay: check.net_pay)

        overlap = overlaps.sole
        expect(overlap.decision_digest).to eq(original_digest)
        expect(overlap).to be_pending
        expect(overlap.latest_decision).to eq(decision)
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        expect(save_review(decision_input(overlap, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        expect(overlaps.sole.active_decision.supersedes_id).to eq(decision.id)
      end

      it "retires a distinct decision when imported review evidence is edited and restored" do
        check = fixture.qb_records.fetch(:paycheck)
        overlap_run!(pay_date: check.pay_date)
        expect(save_review(decision_input(overlaps.sole, "distinct")).first).to eq(201)
        decision = overlaps.sole.active_decision

        check.update_columns(check_number: "SYNTHETIC-RESTORED")
        check.update_columns(check_number: decision.evidence.dig("imported_paychecks", 0, "check_number"))

        overlap = overlaps.sole
        expect(overlap.decision_digest).to eq(decision.evidence_digest)
        expect(overlap).to be_pending
        expect(overlap.latest_decision).to eq(decision)
      end

      it "rejects SQL that clears a duplicate head target" do
        check = fixture.qb_records.fetch(:paycheck)
        overlap_run!(pay_date: check.pay_date)
        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        decision = overlaps.sole.active_decision

        expect do
          PayrollBridgeOverlapHead.transaction(requires_new: true) do
            connection.execute("UPDATE payroll_bridge_overlap_heads SET historical_paycheck_id = NULL WHERE decision_id = #{decision.id}")
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_bridge_overlap_head_target/)
      end

      it "rejects SQL that changes a pending head's native item while its target is null" do
        item = overlap_run!(pay_date: Date.new(2026, 1, 9))
        expect(save_review(decision_input(overlaps.sole, "pending")).first).to eq(201)
        decision = overlaps.sole.active_decision
        expect(decision.head).to have_attributes(payroll_item_id: item.id, historical_paycheck_id: nil)

        expect do
          PayrollBridgeOverlapHead.transaction(requires_new: true) do
            connection.execute("DELETE FROM payroll_bridge_overlap_heads WHERE decision_id = #{decision.id}")
            connection.execute(<<~SQL)
              INSERT INTO payroll_bridge_overlap_heads (decision_id, company_id, payroll_item_id, historical_paycheck_id)
              VALUES (#{decision.id}, #{decision.company_id}, #{later_item.id}, NULL)
            SQL
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_bridge_overlap_head_target/)
      end

      it "omits a resolved duplicate whose run date follows the balance but whose check date is inside it" do
        imported = fixture.qb_records.fetch(:paycheck)
        native = overlap_run!(pay_date: imported.pay_date + 7, check_date: imported.pay_date,
          amounts: { gross_pay: imported.gross_pay, net_pay: imported.net_pay })
        pending_ytd = statement_ytd
        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: imported.id)).first).to eq(201)
        expect(pending_ytd.dig(:ytd, :gross) - statement_ytd.dig(:ytd, :gross)).to eq(native.gross_pay.to_d)
        expect(StatementYtdFigures.new.call(later_item.reload).gross).to eq(statement_ytd.dig(:ytd, :gross))
      end

      it "rejects incorrect reviewed paychecks and multiple successors in PostgreSQL" do
        overlap_run!(pay_date: Date.new(2026, 1, 9))
        expect(save_review(decision_input(overlaps.sole, "pending")).first).to eq(201)
        root = overlaps.sole.latest_decision
        successor = root.attributes.except("id").merge("supersedes_id" => root.id)
        unrelated_id = HistoricalPaycheck.maximum(:id) + 1

        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.insert_all!([ successor.merge("disposition" => "distinct", "reviewed_paycheck_ids" => [ unrelated_id ]) ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Distinct decisions must identify the reviewed imported paychecks/) { |error|
          expect(error.cause).to be_a(PG::CheckViolation)
        }
        successor_id = PayrollBridgeOverlapDecision.insert_all!([ successor ]).rows.sole.sole
        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.insert_all!([ successor ])
          end
        end.to raise_error(ActiveRecord::RecordNotUnique, /index_payroll_bridge_overlap_decisions_on_supersedes_id/)
        expect(PayrollBridgeOverlapHead.ids).to eq([ successor_id ])
      end

      it "rejects a different company even when the other paycheck identity fields match" do
        check = fixture.qb_records.fetch(:paycheck)
        item = overlap_run!(pay_date: check.pay_date)
        expect(save_review(decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)).first).to eq(201)
        decision = overlaps.sole.active_decision
        other_company = create(:company)
        wrong_check_id = HistoricalPaycheck.insert_all!([ check.attributes.except("id").merge(
          "company_id" => other_company.id, "external_key" => "synthetic-other-company"
        ) ]).rows.sole.sole
        wrong_period = create(:pay_period, :committed, company: other_company,
          start_date: item.pay_period.start_date, end_date: item.pay_period.end_date, pay_date: item.pay_period.pay_date)
        wrong_item_id = PayrollItem.insert_all!([ item.attributes.except("id").merge(
          "company_id" => other_company.id, "pay_period_id" => wrong_period.id
        ) ]).rows.sole.sole
        attrs = decision.attributes.except("id").merge("supersedes_id" => decision.id)

        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.insert_all!([ attrs.merge("historical_paycheck_id" => wrong_check_id) ])
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_bridge_overlap_import_identity/)
        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.insert_all!([ attrs.merge(
              "payroll_item_id" => wrong_item_id, "supersedes_id" => nil, "disposition" => "pending", "historical_paycheck_id" => nil
            ) ])
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_bridge_overlap_native_identity/)
      end

      it "returns a 422 if PostgreSQL rejects stale evidence during the save" do
        check = fixture.qb_records.fetch(:paycheck)
        wrong_worker = create(:employee, company: fixture.company)
        wrong_check_id = HistoricalPaycheck.insert_all!([ check.attributes.except("id").merge(
          "employee_id" => wrong_worker.id, "external_key" => "synthetic-unrelated-worker"
        ) ]).rows.sole.sole
        overlap_run!(pay_date: check.pay_date)
        distinct = decision_input(overlaps.sole, "distinct")
        duplicate = decision_input(overlaps.sole, "duplicate", historical_paycheck_id: check.id)

        # Simulate a change between validation and the insert while exercising
        # the actual PostgreSQL checks and the recorder's transaction.
        allow(PayrollBridgeOverlapDecision).to receive(:create!).and_wrap_original do |insert, **attrs|
          if attrs[:disposition] == "distinct"
            insert.call(**attrs.merge(reviewed_paycheck_ids: []))
          else
            insert.call(**attrs.merge(historical_paycheck_id: wrong_check_id))
          end
        end

        [ distinct, duplicate ].each do |input|
          expect(save_review(input)).to eq([ 422, { "error" => PayrollBridgeOverlapRecorder::INVALID_MESSAGE } ])
        end
        expect(PayrollBridgeOverlapDecision.count).to eq(0)
        expect(PayrollBridgeOverlapHead.count).to eq(0)
      end

      it "enforces tenant and employee identity and protects append-only history in PostgreSQL" do
        check = fixture.qb_records.fetch(:paycheck)
        overlap_run!(pay_date: check.pay_date)
        overlap = overlaps.sole
        actor = fixture.staff_user
        other_company = create(:company)
        another_employee = create(:employee, company: fixture.company)
        wrong_worker_id = HistoricalPaycheck.insert_all!([ check.attributes.except("id").merge(
          "employee_id" => another_employee.id, "external_key" => "synthetic-other-worker"
        ) ]).rows.sole.sole
        input = decision_input(overlap, "duplicate", historical_paycheck_id: check.id)
        expect(save_review(input.merge(historical_paycheck_id: wrong_worker_id)).first).to eq(422)
        expect(save_review(input).first).to eq(201)
        decision = PayrollBridgeOverlapDecision.find(overlaps.sole.active_decision.id)
        attrs = decision.attributes.except("id").merge("supersedes_id" => decision.id)

        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.insert_all!([ attrs.merge("historical_paycheck_id" => wrong_worker_id) ])
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_bridge_overlap_import_identity/)

        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.where(id: decision.id).update_all(reason: "Changed in place")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        expect do
          PayrollBridgeOverlapDecision.transaction(requires_new: true) do
            PayrollBridgeOverlapDecision.where(id: decision.id).delete_all
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

        expect(decision.recorded_by).to eq(actor)
        enforce_as_runtime_role!
        RlsSpecContext.strict do
          TenantScope.with_company(fixture.company.id) do
            expect(PayrollBridgeOverlapDecision.ids).to eq([ decision.id ])
            expect(PayrollBridgeOverlapHead.ids).to eq([ decision.id ])
          end
          TenantScope.with_company(other_company.id) do
            expect(PayrollBridgeOverlapDecision.ids).to be_empty
            expect(PayrollBridgeOverlapHead.ids).to be_empty
            expect do
              PayrollBridgeOverlapHead.transaction(requires_new: true) do
                PayrollBridgeOverlapHead.insert_all!([ { decision_id: decision.id, company_id: fixture.company.id, payroll_item_id: decision.payroll_item_id } ])
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
          end
        end
      end

      it "flags a run by its check date, and keeps a contractor's run out of the W-2GU block" do
        # The run is paid after the bridge, but its check is dated inside it.
        by_check_date = overlap_run!(pay_date: Date.new(2026, 1, 23), check_date: Date.new(2026, 1, 15))
        expect(overlaps.map { |row| row.payroll_item.id }).to eq([ by_check_date.id ])
        expect(overlaps.sole.evidence.dig("payroll_item", "paid_on")).to eq("2026-01-15")
        expect(preflight_codes).to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        finding = W2GuPreflightValidator.new(company: fixture.company, year: year).run.fetch(:findings)
          .find { |row| row[:code] == "BRIDGE_OVERLAP_NEEDS_DISPOSITION" }
        expect(finding[:message]).to include("paid 01/15/2026")
        # Combined reports flag it with the same detector, though its run pays after the bridge.
        expect(staff_api.ytd_summary(year: year).dig("source_summary", "source_overlap"))
          .to include("bridge_window_paycheck_count" => 1, "bridge_window_w2_blocking_count" => 1)
        expect(staff_api.get("/api/v1/admin/pay_periods/#{by_check_date.pay_period_id}/payroll_items/#{by_check_date.id}").last.dig("payroll_item", "ytd_review", "message"))
          .to eq("A Cornerstone paycheck is dated inside the imported opening balance, so year-to-date may leave it out or " \
            "W-2GU may count it twice. W-2GU filing is blocked until it is resolved.")

        by_check_date.update_columns(employment_type: "contractor")
        expect(overlaps.sole.blocks_w2?).to eq(false)
        expect(preflight_codes).not_to include("BRIDGE_OVERLAP_NEEDS_DISPOSITION")
        expect(staff_api.get("/api/v1/admin/pay_periods/#{by_check_date.pay_period_id}/payroll_items/#{by_check_date.id}").last.dig("payroll_item", "ytd_review", "message"))
          .to eq(PayrollBridgeOverlap::CONTRACTOR_STAFF_NOTE)
        # The report still warns about it, without claiming W-2GU is blocked.
        expect(staff_api.ytd_summary(year: year).dig("source_summary", "source_overlap"))
          .to include("bridge_window_paycheck_count" => 1, "bridge_window_w2_blocking_count" => 0)
        # Its statement note still shows: contractor YTD leaves the run out too.
        expect(PayrollBridgeOverlap.for_employee(employee: employee, year: year, through: later_item.pay_period.pay_date)).to be_present
      end
    end
  end
end
