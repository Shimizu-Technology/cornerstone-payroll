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
        batch_entry = batch_entries.find { |row| row[:employee_name] == employee.legal_name }
        expect(batch_entry).to be_present, "Missing 4-up batch check entry for #{entry[:employee_key]} (#{employee.legal_name})"

        stf_run = staff_api.extract_pay_run_item(pay_period_id: fixture.period2.id, employee_id: employee.id)
        emp_api = employee_api(entry[:employee_key]).extract_paycheck(statement_id: doc.id)

        assert_parity_table!(
          fixture: :"#{entry[:employee_key]}_4up",
          views: {
            four_up_single_face: single_entry,
            four_up_single_register: {
              employee_name: single_entry.dig(:register, :employee_name),
              net_pay: single_entry.dig(:register, :net_pay),
              memo: single_entry.dig(:register, :memo),
              dates: { pay_date: single_entry.dig(:register, :pay_date) }
            },
            four_up_batch_face: batch_entry,
            four_up_batch_register: {
              employee_name: batch_entry.dig(:register, :employee_name),
              net_pay: batch_entry.dig(:register, :net_pay),
              memo: batch_entry.dig(:register, :memo),
              dates: { pay_date: batch_entry.dig(:register, :pay_date) }
            }
          },
          figures: [ :employee_name, :net_pay, :memo, [ :dates, :pay_date ] ]
        )

        assert_parity_table!(
          fixture: :"#{entry[:employee_key]}_4up_vs_api",
          views: {
            four_up_single_face: single_entry,
            four_up_single_register: {
              net_pay: single_entry.dig(:register, :net_pay),
              dates: { pay_date: single_entry.dig(:register, :pay_date) },
              payment: single_entry.dig(:register, :payment)
            },
            four_up_batch_face: batch_entry,
            four_up_batch_register: {
              net_pay: batch_entry.dig(:register, :net_pay),
              dates: { pay_date: batch_entry.dig(:register, :pay_date) },
              payment: batch_entry.dig(:register, :payment)
            },
            staff_pay_period: stf_run,
            employee_api: emp_api
          },
          figures: [ :net_pay, [ :dates, :pay_date ], [ :payment, :check_number_last4 ] ]
        )

        assert_parity!(
          fixture: :"#{entry[:employee_key]}_4up_check_number",
          figure: [ :payment, :check_number ],
          values_by_view: {
            four_up_single_face: single_entry.dig(:payment, :check_number),
            four_up_single_register: single_entry.dig(:register, :payment, :check_number),
            four_up_batch_face: batch_entry.dig(:payment, :check_number),
            four_up_batch_register: batch_entry.dig(:register, :payment, :check_number),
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
      staff_checks_only = payroll_preview_pdf_extractor.extract(
        staff_api.checks_preview_pdf_bytes(preview_period.id, part: "checks")
      )
      staff_stubs_only = payroll_preview_pdf_extractor.extract(
        staff_api.checks_preview_pdf_bytes(preview_period.id, part: "stubs")
      )
      staff_all_stubs = payroll_preview_pdf_extractor.extract(
        staff_api.checks_preview_pdf_bytes(preview_period.id, part: "all_stubs")
      )

      expected_sorted_names = [ hourly_emp, salaried_emp ]
        .sort_by { |e| [ e.last_name.downcase, e.first_name.downcase, e.id ] }
        .map(&:legal_name)

      # Assert exact page count, page types, and employee roster per variant so duplicate or missing pages fail.
      {
        staff_combined: {
          pdf: staff_combined, page_count: 2, page_types: [ :check, :stub ],
          checks: [ hourly_emp.legal_name ], stubs: [ salaried_emp.legal_name ]
        },
        client_combined: {
          pdf: client_combined, page_count: 2, page_types: [ :check, :stub ],
          checks: [ hourly_emp.legal_name ], stubs: [ salaried_emp.legal_name ]
        },
        staff_checks_only: {
          pdf: staff_checks_only, page_count: 1, page_types: [ :check ],
          checks: [ hourly_emp.legal_name ], stubs: []
        },
        staff_stubs_only: {
          pdf: staff_stubs_only, page_count: 1, page_types: [ :stub ],
          checks: [], stubs: [ salaried_emp.legal_name ]
        },
        staff_all_stubs: {
          pdf: staff_all_stubs, page_count: 2, page_types: [ :stub, :stub ],
          checks: [], stubs: expected_sorted_names
        }
      }.each do |variant, spec|
        pdf = spec.fetch(:pdf)
        expect(pdf[:all_pages_preview_watermarked]).to eq(true), "#{variant}: expected every page watermarked PREVIEW"
        expect(pdf[:page_count]).to eq(spec.fetch(:page_count)), "#{variant}: unexpected page count"
        expect(pdf[:page_types]).to eq(spec.fetch(:page_types)), "#{variant}: unexpected page types"
        expect(pdf[:checks].map { |c| c[:employee_name] }).to eq(spec.fetch(:checks)), "#{variant}: unexpected check roster"
        expect(pdf[:four_up_checks]).to be_empty, "#{variant}: unexpected 4-up check entries"
        expect(pdf[:stubs].map { |s| s[:employee_name] }).to eq(spec.fetch(:stubs)), "#{variant}: unexpected stub roster"
      end

      staff_hourly_chk = staff_combined[:checks].sole
      client_hourly_chk = client_combined[:checks].sole
      staff_checks_only_chk = staff_checks_only[:checks].sole
      staff_hourly_stub = staff_all_stubs[:stubs].select { |s| s[:employee_name] == hourly_emp.legal_name }.sole
      expect(staff_hourly_chk.dig(:payment, :check_number)).to be_nil

      stf_hourly_api = staff_api.extract_pay_run_item(pay_period_id: preview_period.id, employee_id: hourly_emp.id)
      assert_parity_table!(
        fixture: :hourly_overtime_preview,
        views: {
          staff_preview_check: staff_hourly_chk,
          client_preview_check: client_hourly_chk,
          staff_preview_checks_only: staff_checks_only_chk,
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

      # Standard check face amount, payee, and date must match independently of stub NET PAY.
      assert_parity!(
        fixture: :hourly_overtime_preview_check_face,
        figure: :net_pay,
        values_by_view: {
          staff_preview_check_face: staff_hourly_chk.dig(:check_face, :net_pay),
          staff_preview_check_stub: staff_hourly_chk[:net_pay],
          client_preview_check_face: client_hourly_chk.dig(:check_face, :net_pay),
          client_preview_check_stub: client_hourly_chk[:net_pay],
          staff_checks_only_face: staff_checks_only_chk.dig(:check_face, :net_pay),
          staff_preview_stub: staff_hourly_stub[:net_pay],
          staff_pay_period: stf_hourly_api[:net_pay]
        }
      )
      [ staff_hourly_chk, client_hourly_chk, staff_checks_only_chk ].each do |chk|
        expect(chk.dig(:check_face, :payee)).to eq(hourly_emp.legal_name)
        expect(chk.dig(:check_face, :pay_date)).to eq(stf_hourly_api.dig(:dates, :pay_date))
      end

      staff_salaried_stub = staff_combined[:stubs].sole
      client_salaried_stub = client_combined[:stubs].sole
      staff_stubs_only_stub = staff_stubs_only[:stubs].sole

      stf_salaried_api = staff_api.extract_pay_run_item(pay_period_id: preview_period.id, employee_id: salaried_emp.id)
      assert_parity_table!(
        fixture: :salaried_401k_preview,
        views: {
          staff_preview_stub: staff_salaried_stub,
          client_preview_stub: client_salaried_stub,
          staff_stubs_only: staff_stubs_only_stub,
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

      # QuickBooks-style summary prints employee taxes and pre/after-tax deductions as negative outflows.
      signed_outflow = ->(val) { val.nil? ? nil : (val.zero? ? money(0) : -val) }
      as_signed_outflow_view = lambda do |view|
        view.merge(
          taxes: view.fetch(:taxes).transform_values { |val| val.is_a?(BigDecimal) ? signed_outflow.call(val) : val },
          deductions: view.fetch(:deductions, {}).transform_values do |ded|
            ded.merge(amount: signed_outflow.call(ded[:amount]))
          end
        )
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

        # Printed Employee taxes total must foot to its printed (negative) tax rows.
        expect(staff_row.dig(:taxes, :total_taxes)).to eq(staff_row.dig(:taxes, :total_taxes_from_rows))
        expect(client_row.dig(:taxes, :total_taxes)).to eq(client_row.dig(:taxes, :total_taxes_from_rows))
        expect(staff_row.dig(:taxes, :total_taxes)).to be < 0

        views = extract_all_paycheck_views(employee_key: key, item_key: item_key, period: fixture.period2)
        compared = {
          staff_summary_pdf: staff_row,
          client_summary_pdf: client_row,
          staff_pay_period: as_signed_outflow_view.call(views.fetch(:staff_pay_period)),
          client_pay_period: as_signed_outflow_view.call(views.fetch(:client_pay_period)),
          employee_api: as_signed_outflow_view.call(views.fetch(:employee_api)),
          employee_stub_pdf: as_signed_outflow_view.call(views.fetch(:employee_stub_pdf))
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
          expect(staff_row.dig(:deductions, :retirement_401k, :amount)).to be < 0
          expect(staff_row[:pre_tax_deductions_total]).to eq(staff_row.dig(:deductions, :retirement_401k, :amount))
          expect(client_row[:pre_tax_deductions_total]).to eq(client_row.dig(:deductions, :retirement_401k, :amount))
        end
        if key == :roth_401k
          assert_parity!(
            fixture: :"#{key}_summary_pdf_roth",
            figure: [ :deductions, :roth_401k, :amount ],
            values_by_view: compared.transform_values { |v| dig_figure(v, [ :deductions, :roth_401k, :amount ]) }
          )
          expect(staff_row.dig(:deductions, :roth_401k, :amount)).to be < 0
          expect(staff_row[:after_tax_deductions_total]).to eq(staff_row.dig(:deductions, :roth_401k, :amount))
          expect(client_row[:after_tax_deductions_total]).to eq(client_row.dig(:deductions, :roth_401k, :amount))
        end

        expected_emp_tax_and_after_tax = (
          staff_row.dig(:taxes, :total_taxes) + (staff_row[:after_tax_deductions_total] || money(0))
        ).round(2)
        expect(staff_row[:employee_taxes_and_deductions_total]).to eq(expected_emp_tax_and_after_tax)
        expect(client_row[:employee_taxes_and_deductions_total]).to eq(expected_emp_tax_and_after_tax)

        expected_totals[:gross_pay] += staff_row[:gross_pay]
        expected_totals[:net_pay] += staff_row[:net_pay]
        expected_totals[:non_taxable_pay] += staff_row[:non_taxable_pay]
        expected_totals[:total_taxes] += staff_row.dig(:taxes, :total_taxes)
        expected_totals[:pre_tax_deductions] += (staff_row[:pre_tax_deductions_total] || money(0))
        expected_totals[:after_tax_deductions] += (staff_row[:after_tax_deductions_total] || money(0))
        expected_totals[:combined_hours] += staff_row.dig(:hours, :combined)
      end

      expected_totals[:employee_taxes_and_deductions] = (
        expected_totals[:total_taxes] + expected_totals[:after_tax_deductions]
      ).round(2)

      [ staff_pdf[:total], client_pdf[:total] ].each do |company_total|
        expect(company_total.dig(:taxes, :total_taxes)).to eq(company_total.dig(:taxes, :total_taxes_from_rows))
        expect(company_total.dig(:taxes, :total_taxes)).to be < 0
        expect(company_total[:pre_tax_deductions_total]).to be < 0
        expect(company_total[:after_tax_deductions_total]).to be < 0
        expect(company_total[:employee_taxes_and_deductions_total]).to be < 0
      end

      assert_parity_table!(
        fixture: :period2_summary_pdf_totals,
        views: {
          sum_of_employees: {
            gross_pay: expected_totals[:gross_pay].round(2),
            net_pay: expected_totals[:net_pay].round(2),
            non_taxable_pay: expected_totals[:non_taxable_pay].round(2),
            pre_tax_deductions_total: expected_totals[:pre_tax_deductions].round(2),
            after_tax_deductions_total: expected_totals[:after_tax_deductions].round(2),
            employee_taxes_and_deductions_total: expected_totals[:employee_taxes_and_deductions],
            taxes: { total_taxes: expected_totals[:total_taxes].round(2) },
            hours: { combined: expected_totals[:combined_hours].round(2) }
          },
          staff_summary_pdf_total: staff_pdf[:total],
          client_summary_pdf_total: client_pdf[:total]
        },
        figures: [
          :gross_pay,
          :net_pay,
          :non_taxable_pay,
          :pre_tax_deductions_total,
          :after_tax_deductions_total,
          :employee_taxes_and_deductions_total,
          [ :taxes, :total_taxes ],
          [ :hours, :combined ]
        ]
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
