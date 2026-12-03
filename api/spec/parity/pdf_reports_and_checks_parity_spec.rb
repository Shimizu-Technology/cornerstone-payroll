# frozen_string_literal: true

require_relative "parity_helper"

RSpec.describe "PDF reports, preview PDF, and 4-up check layout parity", type: :request do
  include Parity::ParityContext

  describe "First Hawaiian 4-Up check layout parity (FirstHawaiianFourUpCheckGenerator)" do
    let(:fixture_scenarios) { %i[hourly_overtime voided_check native_non_taxable] }

    before do
      fixture.company.update!(check_stock_type: "first_hawaiian_4up")
    end

    it "matches payee legal_name, net pay, pay date, check number, and voided status across 4-up single/batch PDFs, register stubs, staff API, and employee views" do
      batch_entries = four_up_check_pdf_extractor.extract(staff_api.checks_batch_pdf_bytes(fixture.period2.id))
      expect(batch_entries.size).to eq(3)

      [
        { employee_key: :hourly_overtime, item_key: :hourly_overtime_p2, voided: false },
        { employee_key: :voided_check, item_key: :voided_check_p2, voided: true },
        { employee_key: :native_non_taxable, item_key: :native_non_taxable_p2, voided: false }
      ].each do |entry|
        employee = fixture.employees.fetch(entry[:employee_key])
        item = fixture.items.fetch(entry[:item_key])
        doc = fixture.ensure_stub_posted!(entry[:item_key])

        single_response = staff_api.check_pdf_response(item.id)
        single_entry = four_up_check_pdf_extractor.extract(single_response.fetch(:bytes)).sole
        batch_entry = batch_entries.find { |row| row.dig(:payment, :check_number) == item.check_number.to_s }
        expect(batch_entry).to be_present, "Missing 4-up batch check entry for #{entry[:employee_key]} (check ##{item.check_number})"

        stf_run = staff_api.extract_pay_run_item(pay_period_id: fixture.period2.id, employee_id: employee.id)
        emp_api = employee_api(entry[:employee_key]).extract_paycheck(statement_id: doc.id)

        assert_parity_table!(
          fixture: :"#{entry[:employee_key]}_4up",
          views: {
            four_up_single_face: single_entry,
            four_up_single_register: {
              employee_name: single_entry.dig(:register, :employee_name),
              net_pay: single_entry.dig(:register, :net_pay),
              dates: { pay_date: single_entry.dig(:register, :pay_date) }
            },
            four_up_batch_face: batch_entry,
            four_up_batch_register: {
              employee_name: batch_entry.dig(:register, :employee_name),
              net_pay: batch_entry.dig(:register, :net_pay),
              dates: { pay_date: batch_entry.dig(:register, :pay_date) }
            }
          },
          figures: [ :employee_name, :net_pay, [ :dates, :pay_date ] ]
        )

        assert_parity_table!(
          fixture: :"#{entry[:employee_key]}_4up_vs_api",
          views: {
            four_up_single: single_entry,
            four_up_batch: batch_entry,
            staff_pay_period: stf_run,
            employee_api: emp_api
          },
          figures: [ :net_pay, [ :dates, :pay_date ], [ :payment, :check_number_last4 ] ]
        )

        assert_parity!(
          fixture: :"#{entry[:employee_key]}_4up_check_number",
          figure: [ :payment, :check_number ],
          values_by_view: {
            four_up_single: single_entry.dig(:payment, :check_number),
            four_up_batch: batch_entry.dig(:payment, :check_number),
            four_up_filename: full_check_number(single_response[:filename_check_number]),
            staff_pay_period: stf_run.dig(:payment, :check_number)
          }
        )

        assert_parity!(
          fixture: :"#{entry[:employee_key]}_4up_voided",
          figure: [ :status, :voided ],
          values_by_view: {
            four_up_single: single_entry.dig(:status, :voided),
            four_up_batch: batch_entry.dig(:status, :voided),
            staff_pay_period: stf_run.dig(:status, :voided)
          }
        )
        expect(single_entry.dig(:status, :voided)).to eq(entry[:voided])
        expect(single_entry[:employee_name]).to eq(employee.legal_name)
      end
    end
  end

  describe "Payroll preview PDF parity (PayrollPreviewPdf)" do
    let(:fixture_scenarios) { %i[hourly_overtime salaried_401k] }

    it "matches gross, net, taxes, deductions, hours, and dates across staff preview PDF, client preview PDF, and approved pay-period APIs" do
      fixture.company.update!(client_payroll_approval_required: true)
      preview_period = FactoryBot.create(
        :pay_period,
        company: fixture.company,
        start_date: Date.new(2026, 2, 16),
        end_date: Date.new(2026, 3, 1),
        pay_date: Date.new(2026, 3, 6),
        status: "approved"
      )

      hourly_emp = fixture.employees.fetch(:hourly_overtime)
      hourly_item = preview_period.payroll_items.build(
        company: fixture.company, employee: hourly_emp, employment_type: hourly_emp.employment_type,
        pay_rate: hourly_emp.pay_rate, payment_delivery_method: "paper_check",
        hours_worked: BigDecimal("80.00"), overtime_hours: BigDecimal("6.00")
      )
      PayrollCalculator.for(hourly_emp, hourly_item).calculate
      hourly_item.save!

      salaried_emp = fixture.employees.fetch(:salaried_401k)
      salaried_item = preview_period.payroll_items.build(
        company: fixture.company, employee: salaried_emp, employment_type: salaried_emp.employment_type,
        pay_rate: salaried_emp.pay_rate, payment_delivery_method: "direct_deposit"
      )
      PayrollCalculator.for(salaried_emp, salaried_item).calculate
      salaried_item.save!

      review_package = TenantScope.with_company(fixture.company.id) do
        PayrollReview::RevisionService.new(pay_period: preview_period, actor: fixture.staff_user).publish!
      end

      staff_combined = payroll_preview_pdf_extractor.extract(staff_api.checks_preview_pdf_bytes(preview_period.id))
      client_combined = payroll_preview_pdf_extractor.extract(
        client_api.pay_period_preview_pdf_bytes(preview_period.id, revision_id: review_package.id)
      )
      staff_all_stubs = payroll_preview_pdf_extractor.extract(
        staff_api.checks_preview_pdf_bytes(preview_period.id, part: "all_stubs")
      )

      expect(staff_combined[:all_pages_preview_watermarked]).to eq(true)
      expect(client_combined[:all_pages_preview_watermarked]).to eq(true)
      expect(staff_all_stubs[:all_pages_preview_watermarked]).to eq(true)

      # Combined preview emits a check page for paper_check (hourly_overtime) and a stub page for direct_deposit (salaried_401k).
      staff_hourly_chk = staff_combined[:checks].find { |c| c[:employee_name] == hourly_emp.legal_name }
      client_hourly_chk = client_combined[:checks].find { |c| c[:employee_name] == hourly_emp.legal_name }
      staff_hourly_stub = staff_all_stubs[:stubs].find { |s| s[:employee_name] == hourly_emp.legal_name }
      expect(staff_hourly_chk).to be_present
      expect(client_hourly_chk).to be_present
      expect(staff_hourly_stub).to be_present
      expect(staff_hourly_chk.dig(:payment, :check_number)).to be_nil

      stf_hourly_api = staff_api.extract_pay_run_item(pay_period_id: preview_period.id, employee_id: hourly_emp.id)
      assert_parity_table!(
        fixture: :hourly_overtime_preview,
        views: {
          staff_preview_check: staff_hourly_chk,
          client_preview_check: client_hourly_chk,
          staff_preview_stub: staff_hourly_stub,
          staff_pay_period: stf_hourly_api
        },
        figures: [
          :gross_pay, :net_pay,
          [ :taxes, :income_tax ], [ :taxes, :social_security ], [ :taxes, :medicare_total ], [ :taxes, :total_taxes ],
          [ :hours, :regular ], [ :hours, :overtime ], [ :hours, :combined ],
          [ :dates, :period_start ], [ :dates, :period_end ], [ :dates, :pay_date ]
        ]
      )

      staff_salaried_stub = staff_combined[:stubs].find { |s| s[:employee_name] == salaried_emp.legal_name }
      client_salaried_stub = client_combined[:stubs].find { |s| s[:employee_name] == salaried_emp.legal_name }
      expect(staff_salaried_stub).to be_present
      expect(client_salaried_stub).to be_present

      stf_salaried_api = staff_api.extract_pay_run_item(pay_period_id: preview_period.id, employee_id: salaried_emp.id)
      assert_parity_table!(
        fixture: :salaried_401k_preview,
        views: {
          staff_preview_stub: staff_salaried_stub,
          client_preview_stub: client_salaried_stub,
          staff_pay_period: stf_salaried_api
        },
        figures: [
          :gross_pay, :net_pay,
          [ :taxes, :income_tax ], [ :taxes, :social_security ], [ :taxes, :medicare_total ], [ :taxes, :total_taxes ],
          [ :deductions, :retirement_401k, :amount ],
          [ :dates, :period_start ], [ :dates, :period_end ], [ :dates, :pay_date ]
        ]
      )
    end
  end

  describe "Payroll summary by employee PDF parity (PayrollSummaryByEmployeePdfGenerator)" do
    let(:fixture_scenarios) { %i[hourly_overtime salaried_401k additional_withholding_med roth_401k native_non_taxable] }

    it "matches per-employee and company total gross, net, non-taxable pay, taxes, deductions, and hours across staff/client PDFs and APIs" do
      staff_pdf = payroll_summary_by_employee_pdf_extractor.extract(
        staff_api.payroll_summary_by_employee_pdf_bytes(fixture.period2.id)
      )
      client_pdf = payroll_summary_by_employee_pdf_extractor.extract(
        client_api.payroll_summary_by_employee_pdf_bytes(fixture.period2.id)
      )

      expect(staff_pdf[:dates]).to eq(
        period_start: Parity::FixtureBuilder::PERIOD2_START.iso8601,
        period_end: Parity::FixtureBuilder::PERIOD2_END.iso8601,
        pay_date: Parity::FixtureBuilder::PERIOD2_PAY.iso8601
      )
      expect(client_pdf[:dates]).to eq(staff_pdf[:dates])

      qb_name_for = lambda do |emp|
        first_middle = [ emp.first_name, emp.middle_name ].compact_blank.join(" ")
        "#{emp.last_name}, #{first_middle}"
      end

      expected_totals = Hash.new(0.to_d)

      fixture_scenarios.each do |key|
        employee = fixture.employees.fetch(key)
        item_key = :"#{key}_p2"
        qb_name = qb_name_for.call(employee)

        staff_row = staff_pdf[:employees][qb_name]
        client_row = client_pdf[:employees][qb_name]
        expect(staff_row).to be_present, "Missing #{qb_name} in staff summary PDF (found: #{staff_pdf[:employees].keys.inspect})"
        expect(client_row).to be_present, "Missing #{qb_name} in client summary PDF"

        # Printed Employee taxes total must foot to its printed tax rows.
        expect(staff_row.dig(:taxes, :total_taxes)).to eq(staff_row.dig(:taxes, :total_taxes_from_rows))
        expect(client_row.dig(:taxes, :total_taxes)).to eq(client_row.dig(:taxes, :total_taxes_from_rows))

        views = extract_all_paycheck_views(employee_key: key, item_key: item_key, period: fixture.period2)
        compared = {
          staff_summary_pdf: staff_row,
          client_summary_pdf: client_row,
          staff_pay_period: views.fetch(:staff_pay_period),
          client_pay_period: views.fetch(:client_pay_period),
          employee_api: views.fetch(:employee_api),
          employee_stub_pdf: views.fetch(:employee_stub_pdf)
        }

        assert_parity_table!(
          fixture: :"#{key}_summary_pdf",
          views: compared,
          figures: [
            :gross_pay,
            :net_pay,
            :non_taxable_pay,
            [ :taxes, :income_tax ],
            [ :taxes, :additional_withholding ],
            [ :taxes, :total_income_tax ],
            [ :taxes, :social_security ],
            [ :taxes, :medicare_total ],
            [ :taxes, :total_taxes ],
            [ :hours, :combined ]
          ]
        )

        if key == :salaried_401k
          assert_parity!(
            fixture: :"#{key}_summary_pdf_401k",
            figure: [ :deductions, :retirement_401k, :amount ],
            values_by_view: compared.transform_values { |v| dig_figure(v, [ :deductions, :retirement_401k, :amount ]) }
          )
        end
        if key == :roth_401k
          assert_parity!(
            fixture: :"#{key}_summary_pdf_roth",
            figure: [ :deductions, :roth_401k, :amount ],
            values_by_view: compared.transform_values { |v| dig_figure(v, [ :deductions, :roth_401k, :amount ]) }
          )
        end

        expected_totals[:gross_pay] += staff_row[:gross_pay]
        expected_totals[:net_pay] += staff_row[:net_pay]
        expected_totals[:non_taxable_pay] += staff_row[:non_taxable_pay]
        expected_totals[:total_taxes] += staff_row.dig(:taxes, :total_taxes)
        expected_totals[:combined_hours] += staff_row.dig(:hours, :combined)
      end

      expect(staff_pdf[:total].dig(:taxes, :total_taxes)).to eq(staff_pdf[:total].dig(:taxes, :total_taxes_from_rows))
      assert_parity_table!(
        fixture: :period2_summary_pdf_totals,
        views: {
          sum_of_employees: {
            gross_pay: expected_totals[:gross_pay].round(2),
            net_pay: expected_totals[:net_pay].round(2),
            non_taxable_pay: expected_totals[:non_taxable_pay].round(2),
            taxes: { total_taxes: expected_totals[:total_taxes].round(2) },
            hours: { combined: expected_totals[:combined_hours].round(2) }
          },
          staff_summary_pdf_total: staff_pdf[:total],
          client_summary_pdf_total: client_pdf[:total]
        },
        figures: [ :gross_pay, :net_pay, :non_taxable_pay, [ :taxes, :total_taxes ], [ :hours, :combined ] ]
      )
    end
  end

  describe "Tax summary PDF parity (TaxSummaryPdfGenerator)" do
    let(:fixture_scenarios) { %i[hourly_overtime salaried_401k additional_withholding_med true_contractor] }

    it "matches all tax summary totals across staff/client JSON, staff/client PDFs, and the sum of W-2 employees' YTDs" do
      year = Parity::FixtureBuilder::TAX_YEAR
      staff_json = staff_api.extract_tax_summary(year: year)
      client_json = client_api.extract_tax_summary(year: year)
      staff_pdf = tax_summary_pdf_extractor.extract(staff_api.tax_summary_pdf_bytes(year: year))
      client_pdf = tax_summary_pdf_extractor.extract(client_api.tax_summary_pdf_bytes(year: year))

      # Printed Total Employment Taxes must foot to its printed component rows.
      expect(staff_pdf.dig(:totals, :total_employment_taxes)).to eq(staff_pdf.dig(:totals, :total_employment_taxes_from_rows))
      expect(client_pdf.dig(:totals, :total_employment_taxes)).to eq(client_pdf.dig(:totals, :total_employment_taxes_from_rows))

      assert_parity_table!(
        fixture: :tax_summary_full_year,
        views: {
          staff_json: staff_json,
          client_json: client_json,
          staff_pdf: staff_pdf,
          client_pdf: client_pdf
        },
        figures: [
          :pay_periods_included,
          :employee_count,
          [ :period, :start_date ],
          [ :period, :end_date ],
          [ :totals, :gross_wages ],
          [ :totals, :base_withholding_tax ],
          [ :totals, :additional_withholding ],
          [ :totals, :withholding_tax ],
          [ :totals, :social_security_employee ],
          [ :totals, :social_security_employer ],
          [ :totals, :medicare_employee ],
          [ :totals, :medicare_employer ],
          [ :totals, :total_employment_taxes ]
        ]
      )

      # Cross-check against W-2 employees' YTD summaries (true_contractor must be excluded).
      w2_keys = %i[hourly_overtime salaried_401k additional_withholding_med]
      expect(staff_pdf[:employee_count]).to eq(w2_keys.size)
      ytd_rows = w2_keys.map { |k| staff_api.extract_ytd_summary_row(employee_id: fixture.employees.fetch(k).id, year: year) }
      w2_ytd_sum = {
        totals: {
          gross_wages: ytd_rows.sum(0.to_d) { |r| r.dig(:ytd, :gross) }.round(2),
          withholding_tax: ytd_rows.sum(0.to_d) { |r| r.dig(:ytd, :total_income_tax) }.round(2),
          social_security_employee: ytd_rows.sum(0.to_d) { |r| r.dig(:ytd, :social_security) }.round(2),
          medicare_employee: ytd_rows.sum(0.to_d) { |r| r.dig(:ytd, :medicare_total) }.round(2)
        }
      }
      assert_parity_table!(
        fixture: :tax_summary_vs_ytd_summary,
        views: {
          w2_ytd_summary_sum: w2_ytd_sum,
          staff_tax_summary_pdf: staff_pdf,
          client_tax_summary_pdf: client_pdf
        },
        figures: [
          [ :totals, :gross_wages ],
          [ :totals, :withholding_tax ],
          [ :totals, :social_security_employee ],
          [ :totals, :medicare_employee ]
        ]
      )
    end
  end
end
