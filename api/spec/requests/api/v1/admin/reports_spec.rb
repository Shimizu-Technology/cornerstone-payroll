# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"
require "roo"

RSpec.describe "Api::V1::Admin::Reports", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company) }
  let!(:department) { create(:department, company: company) }
  let!(:employee) { create(:employee, company: company, department: department) }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "admin-reports-#{company.id}@example.com",
      name: "Reports Admin",
      role: "admin",
      active: true
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(admin_user)
  end

  it "logs an unexpected print-package error without returning the exception text" do
    period = create(:pay_period, :committed, company: company)
    error = ArgumentError.new("Internal PDF assembly detail")
    allow(CombinePDF).to receive(:new).and_raise(error)
    expect(Rails.error).to receive(:report).with(error, handled: true, context: {
      company_id: company.id, report: "full_print_package_pdf"
    }).and_call_original

    get "/api/v1/admin/reports/full_print_package_pdf", params: { pay_period_id: period.id }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to eq("error" => "Could not generate the full print package.")
  end

  it "keeps date validation actionable and masks ambiguous tax-summary history" do
    get "/api/v1/admin/reports/tax_summary", params: { start_date: "2026-01-01" }
    expect(response.parsed_body).to eq("error" => "start_date and end_date are both required")

    error = PayrollComponentMirrors::AmbiguousHistoryError.new("Staff-only reconciliation instructions")
    allow(PayrollFieldDisclosure).to receive(:new).and_raise(error)
    expect(Rails.error).to receive(:report).with(error, handled: true, context: {
      company_id: company.id, report: "tax_summary"
    }).and_call_original

    get "/api/v1/admin/reports/tax_summary", params: { year: 2026 }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to eq("error" => "This report is unavailable until the payroll details are reviewed.")
  end

  %w[draft calculated approved].each do |status|
    it "marks every #{status} workbook sheet and the signoff sheet as preview" do
      run = create(:pay_period, company: company, status: status)
      create(:payroll_item, company: company, employee: employee, pay_period: run)
      get "/api/v1/admin/reports/payroll_summary_by_employee_xlsx", params: { pay_period_id: run.id }
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      workbook.sheets.each { |sheet| expect(workbook.sheet(sheet).cell(1, 1)).to eq(PayrollReportPreview::LABEL) }
      post "/api/v1/admin/reports/check_signoff_sheet", params: { pay_period_id: run.id }
      expect(response).to have_http_status(:ok)
      expect(Roo::Excelx.new(StringIO.new(response.body)).cell(1, 1)).to eq(PayrollReportPreview::LABEL)
    end
  end

  def create_locked_historical_paycheck(employee:, suffix:, pay_date:, period_type: "regular", gross_pay: 500, net_pay: 300,
                                       hours_breakdown: [], pretax_deduction_breakdown: nil, after_tax_deduction_breakdown: nil, payment_method: nil, source_system: "quickbooks_online")
    batch = HistoricalImportBatch.create!(
      company: company,
      source_label: "QuickBooks #{suffix}",
      source_system: source_system,
      bundle_digest: "reports-#{company.id}-#{suffix}",
      importer_version: "quickbooks-online-payroll-v5",
      status: "locked",
      locked_at: Time.zone.parse("2026-06-01 09:00"),
      locked_by: admin_user
    )
    start_date = period_type == "opening_summary" ? pay_date - 119.days : pay_date - 13.days
    period = HistoricalPayPeriod.create!(
      historical_import_batch: batch,
      company: company,
      external_key: "period-#{suffix}",
      source_label: "Payroll #{suffix}",
      start_date: start_date,
      end_date: pay_date - 5.days,
      pay_date: pay_date,
      period_type: period_type,
      paycheck_count: 1,
      totals: { "gross_pay" => gross_pay.to_s, "net_pay" => net_pay.to_s }
    )
    worker = HistoricalWorker.create!(
      historical_import_batch: batch,
      company: company,
      employee: employee,
      external_key: "worker-#{suffix}",
      source_name: employee&.full_name || "Unlinked Worker",
      normalized_name: employee&.full_name&.downcase || "unlinked worker",
      source_status: "active",
      mapping_status: employee ? "exact_match" : "archive_only"
    )
    paycheck = HistoricalPaycheck.create!(
      historical_import_batch: batch,
      historical_pay_period: period,
      historical_worker: worker,
      company: company,
      employee: employee,
      external_key: "check-#{suffix}",
      source_employee_name: employee&.full_name || "Unlinked Worker",
      source_row_number: 1,
      source_status: period_type == "opening_summary" ? "historical_summary" : "paid",
      reconciliation_status: employee ? (period_type == "opening_summary" ? "opening_summary" : "matched") : "unmatched",
      period_start: period.start_date,
      period_end: period.end_date,
      pay_date: period.pay_date,
      hours_total: period_type == "regular" ? 40 : 0,
      gross_pay: gross_pay,
      adjusted_gross: gross_pay,
      pretax_deductions: 20,
      employee_taxes: 150,
      federal_income_tax: 90,
      social_security_tax: 50,
      medicare_tax: 10,
      after_tax_deductions: 30,
      net_pay: net_pay,
      payment_method: payment_method,
      hours_breakdown: hours_breakdown,
      earnings_breakdown: [ { "label" => "Reported Tips", "amount" => "25.00" } ],
      pretax_deduction_breakdown: pretax_deduction_breakdown || [ { "label" => "401(k) pre-tax", "amount" => "20.00" } ],
      after_tax_deduction_breakdown: after_tax_deduction_breakdown || [ { "label" => "Roth 401(k)", "amount" => "10.00" } ]
    )
    [ batch, period, paycheck ]
  end

  describe "GET /api/v1/admin/reports/dashboard" do
    let!(:native_period) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 9, 1),
        end_date: Date.new(2026, 9, 14),
        pay_date: Date.new(2026, 9, 18))
    end

    before do
      create(:payroll_item,
        pay_period: native_period,
        employee: employee,
        company: company,
        gross_pay: 1000,
        withholding_tax: 70,
        social_security_tax: 62,
        medicare_tax: 14.50,
        total_deductions: 200,
        net_pay: 800)
      _batch, @dashboard_imported_period, _paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "dashboard",
        pay_date: Date.new(2026, 8, 21)
      )
    end

    describe "query count" do
      # The year-to-date totals use the current payroll year; these runs are in 2026.
      around { |example| travel_to(Date.new(2026, 9, 20)) { example.run } }

      let(:earlier_period) do
        create(:pay_period, :committed, company: company,
          start_date: Date.new(2026, 8, 18), end_date: Date.new(2026, 8, 31), pay_date: Date.new(2026, 9, 4))
      end
      let(:uniform_deduction) { DeductionType.create!(company: company, category: "post_tax", name: "Uniform", active: true) }

      # Each paycheck carries an earnings line, an active payroll field and a
      # deduction line, alternating between two runs: the records the
      # year-to-date totals once read one paycheck at a time.
      def add_dashboard_paychecks(count)
        Array.new(count) do |index|
          worker = create(:employee, company: company, department: department)
          item = create(:payroll_item, pay_period: index.even? ? native_period : earlier_period, employee: worker, company: company,
            gross_pay: 1000, net_pay: 800, total_deductions: 200)
          PayrollItemEarning.create!(payroll_item: item, category: "regular", label: "Regular Pay", amount: 1000, hours: 80)
          create(:payroll_item_field_entry, payroll_item: item, label: "Spot bonus", amount: 25)
          PayrollItemDeduction.create!(payroll_item: item, deduction_type: uniform_deduction, category: "post_tax", label: "Uniform", amount: 15)
          item
        end
      end

      def dashboard_queries
        queries = []
        callback = lambda do |_name, _start, _finish, _id, payload|
          next if payload[:cached] || payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE|SET|RESET)/)

          queries << payload[:sql]
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/api/v1/admin/reports/dashboard" }
        expect(response).to have_http_status(:ok)
        queries
      end

      it "reads the year-to-date totals with the same number of queries however many paychecks the year holds" do
        add_dashboard_paychecks(2)
        get "/api/v1/admin/reports/dashboard"
        small = dashboard_queries.size
        add_dashboard_paychecks(10)
        large = dashboard_queries.size

        expect(large).to eq(small)
        expect(response.parsed_body.dig("stats", "ytd_totals", "employee_count")).to eq(13)
      end

      it "loads the year's paychecks and their lines in separate queries, not one joined eager load" do
        add_dashboard_paychecks(3)
        queries = dashboard_queries

        # A joined eager load repeats each paycheck once per earning, field and
        # deduction row and selects every column: 2.8 s for a 100-person year.
        expect(queries.grep(/FROM "payroll_items"/).grep(/LEFT OUTER JOIN/)).to be_empty
        %w[payroll_item_earnings payroll_item_field_entries payroll_item_deductions].each do |table|
          expect(queries.grep(/FROM "#{table}" WHERE "#{table}"\."payroll_item_id" IN/).size).to eq(1), table
        end
      end

      it "counts only active payroll-field bonuses in the year-to-date bonus" do
        paychecks = add_dashboard_paychecks(2)
        create(:payroll_item_field_entry, payroll_item: paychecks.first, label: "Retention bonus", amount: 500, active: false)

        get "/api/v1/admin/reports/dashboard"

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("stats", "ytd_totals", "bonus").to_d).to eq(50)
      end

      # The year-to-date block sums every paycheck of the year in Ruby (1.2 s for
      # 2,400 paychecks), so it is cached under a digest of the rows it reads.
      context "with the year-to-date cache" do
        # What a repeat visit may still ask the database: the headline counts, the
        # current run, the recent and last payrolls, and the digest. It must stay
        # flat however large the year is.
        let(:warm_query_budget) { 20 }

        before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

        def ytd
          response.parsed_body.dig("stats", "ytd_totals")
        end

        # A separate request commits in its own transaction, which is what moves
        # a row's xmin. The spec's one outer transaction would otherwise leave a
        # write made right after the insert with the same xmin.
        def committed_separately(&block)
          ActiveRecord::Base.transaction(requires_new: true, &block)
        end

        def read_dashboard
          get "/api/v1/admin/reports/dashboard"
          expect(response).to have_http_status(:ok)
          ytd
        end

        it "answers a repeat visit with the same body and without re-reading the year's paychecks" do
          add_dashboard_paychecks(3)
          cold = dashboard_queries
          cold_body = response.body
          warm = dashboard_queries

          expect(response.body).to eq(cold_body)
          year_loads = [ /FROM "payroll_items" INNER JOIN "pay_periods"/, /FROM "payroll_item_earnings"/, /FROM "payroll_item_field_entries"/,
                         /FROM "payroll_item_deductions"/, /FROM "payroll_field_definitions"/, /FROM "deduction_types"/ ]
          year_loads.each do |load|
            expect(cold.grep(load)).not_to be_empty, load.inspect
            expect(warm.grep(load)).to be_empty, load.inspect
          end
          expect(warm.size).to be < cold.size
          expect(warm.size).to be <= warm_query_budget
        end

        it "keeps the repeat-visit query count the same however many paychecks the year holds" do
          add_dashboard_paychecks(2)
          dashboard_queries
          small = dashboard_queries.size
          add_dashboard_paychecks(10)
          dashboard_queries
          large = dashboard_queries.size

          expect(large).to eq(small)
        end

        it "returns exactly what an uncached read returns" do
          add_dashboard_paychecks(3)
          create(:payroll_item_field_entry, payroll_item: PayrollItem.last, label: "Retention bonus", amount: 500, active: false)
          cached = nil
          2.times { get "/api/v1/admin/reports/dashboard"; cached = response.body }
          allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::NullStore.new)
          get "/api/v1/admin/reports/dashboard"

          expect(response.body).to eq(cached)
        end

        it "reads again after a paycheck's amounts change by a direct update" do
          item = add_dashboard_paychecks(2).first
          before_gross = read_dashboard.fetch("gross_pay")
          read_dashboard

          committed_separately { item.update_columns(gross_pay: item.gross_pay + 125) }

          expect(read_dashboard.fetch("gross_pay")).to eq(before_gross + 125)
        end

        it "reads again after a paycheck is added or removed" do
          add_dashboard_paychecks(2)
          base = read_dashboard.fetch("gross_pay")
          read_dashboard

          added = committed_separately do
            create(:payroll_item, pay_period: native_period, employee: create(:employee, company: company, department: department),
              company: company, gross_pay: 1000, net_pay: 800)
          end
          expect(read_dashboard.fetch("gross_pay")).to eq(base + 1000)
          expect(ytd.fetch("employee_count")).to eq(4)

          committed_separately { PayrollItem.where(id: added.id).delete_all }
          expect(read_dashboard.fetch("gross_pay")).to eq(base)
        end

        it "reads again after a run leaves the reportable set" do
          add_dashboard_paychecks(2)
          base = read_dashboard
          read_dashboard

          committed_separately { earlier_period.update_columns(status: "draft") }

          after = read_dashboard
          expect(after.fetch("gross_pay")).to be < base.fetch("gross_pay")
          expect(after.fetch("payroll_count")).to eq(base.fetch("payroll_count") - 1)
        end

        it "reads again after a line on a paycheck changes" do
          item = add_dashboard_paychecks(2).first
          read_dashboard
          read_dashboard
          expect(ytd.fetch("bonus").to_d).to eq(50)

          committed_separately { item.payroll_item_field_entries.update_all(active: false) }

          expect(read_dashboard.fetch("bonus").to_d).to eq(25)
        end

        it "reads again after imported QuickBooks history changes" do
          before_gross = read_dashboard.fetch("gross_pay")
          read_dashboard

          committed_separately { HistoricalPaycheck.where(company_id: company.id).update_all(gross_pay: 900, adjusted_gross: 900) }

          expect(read_dashboard.fetch("gross_pay")).to eq(before_gross + 400)
        end

        # A saved employer field and deduction pair counts as one benefit only while
        # the run has no liability posting; a posting turns the same rows ambiguous.
        # That branch reads payroll_liability_postings, so a posting must end the
        # cached answer too.
        it "reads again when a liability posting changes how a saved employer benefit is read" do
          worker = create(:employee, company: company, department: department)
          legacy = create(:payroll_item, pay_period: earlier_period, employee: worker, company: company, gross_pay: 1000, net_pay: 800)
          benefit = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "other", name: "Employer benefit", active: true)
          PayrollItemDeduction.create!(payroll_item: legacy, deduction_type: benefit, category: "employer_contribution", label: "Employer benefit", amount: 50)
          legacy.payroll_item_field_entries.create!(label: "Employer benefit", kind: "employer_contribution", tax_treatment: "employer_contribution",
            category: "other", source: "manual", employee_paid: false, employer_paid: true, amount: 50)
          get "/api/v1/admin/reports/dashboard"
          expect(response).to have_http_status(:ok)
          cached = response.body
          get "/api/v1/admin/reports/dashboard"
          expect(response.body).to eq(cached)

          committed_separately do
            PayrollLiabilityPosting.create!(company: company, pay_period: earlier_period, posting_type: "commit",
              liability_date: earlier_period.pay_date, posted_at: Time.current, idempotency_key: "dashboard-cache:#{company.id}")
          end
          get "/api/v1/admin/reports/dashboard"
          after_posting = [ response.status, response.body ]
          allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::NullStore.new)
          get "/api/v1/admin/reports/dashboard"

          expect(after_posting).to eq([ response.status, response.body ])
          expect(after_posting).not_to eq([ 200, cached ])
        end

        it "never shows one company the figures cached for another" do
          add_dashboard_paychecks(2)
          own = read_dashboard
          read_dashboard

          other = create(:company)
          other_employee = create(:employee, company: other, department: create(:department, company: other))
          other_period = create(:pay_period, :committed, company: other,
            start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 14), pay_date: Date.new(2026, 9, 18))
          create(:payroll_item, pay_period: other_period, employee: other_employee, company: other, gross_pay: 77, net_pay: 70)
          other_admin = User.create!(company: other, email: "admin-other-#{other.id}@example.com", name: "Other Admin", role: "admin", active: true)
          allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(other.id)
          allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(other_admin)

          others = read_dashboard
          expect(others.fetch("gross_pay")).to eq(77)
          expect(others.fetch("employee_count")).to eq(1)

          allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)
          allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(admin_user)
          expect(read_dashboard).to eq(own)
        end

        it "fingerprints every table the year-to-date totals read" do
          add_dashboard_paychecks(2)
          read = []
          allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:compute_ytd_company_totals).and_wrap_original do |original, *args|
            callback = lambda do |_name, _start, _finish, _id, payload|
              read.concat(payload[:sql].scan(/(?:FROM|JOIN)\s+"(\w+)"/).flatten)
            end
            ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { original.call(*args) }
          end

          get "/api/v1/admin/reports/dashboard"

          expect(read.uniq).to include("payroll_items", "payroll_item_earnings", "historical_paychecks")
          expect(read.uniq - PayrollTotalsFingerprint::TABLES - %w[companies]).to be_empty
        end
      end
    end

    it "selects the current regular workflow before a later empty draft or adjustment" do
      current = create(:pay_period, company: company, start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-31")
      create(:pay_period, company: company, start_date: "2026-11-01", end_date: "2026-11-15", pay_date: "2026-11-30")
      create(:pay_period, company: company, start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-11-01", run_purpose: "adjustment")
      get "/api/v1/admin/reports/dashboard"
      expect(response.parsed_body.dig("stats", "current_pay_period")).to include(
        "id" => current.id, "run_purpose" => "regular", "next_action" => "Enter hours and pay"
      )
    end

    # Firm tools retest: after the client asked for a change, the overview
    # still said "Next: Commit approved payroll" while Commit was blocked.
    describe "next step for an approved run follows the client's answer" do
      include UnreadablePayLineFixture

      let(:client) { create(:user, company: company, role: "client", email: "approver-#{company.id}@example.com") }
      let(:period) do
        create(:pay_period, company: company, status: "approved", start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-31")
      end

      def review!(status: "pending", published: true, changes_requested: false,
        checksum: PayrollReview::CalculationSnapshot.new(pay_period: period).call.fetch(:checksum))
        attributes = { company: company, pay_period: period, revision: 1, schema_version: "v1", calculation_checksum: checksum,
          generated_at: 1.day.ago, status: status, published_at: (published ? 1.day.ago : nil) }
        attributes.merge!(changes_requested_at: 1.hour.ago, changes_requested_by: client, change_request_note: "Add an hour") if changes_requested
        if status == "approved"
          attributes.merge!(approved_at: 1.hour.ago, approved_by: client, approval_recorded_by: client, approval_method: "client_portal",
            approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
        end
        PayrollReviewPackage.create!(attributes)
      end

      def next_action
        get "/api/v1/admin/reports/dashboard"
        expect(response).to have_http_status(:ok)
        response.parsed_body.dig("stats", "current_pay_period", "next_action")
      end

      before { company.update!(client_payroll_approval_required: true) }

      it "asks staff to unapprove when the client asked for a change, as the run page does" do
        review!(changes_requested: true)
        expect(next_action).to eq("Unapprove to make changes")
      end

      it "waits on the client while the payroll is with them" do
        review!
        expect(next_action).to eq("Waiting on client approval")
      end

      it "asks staff to recalculate when the payroll changed after it was shared" do
        review!(checksum: "0" * 64)
        expect(next_action).to eq("Unapprove and recalculate before the client approves")
      end

      it "asks staff to recheck the time when it changed after staff approved" do
        review!
        allow_any_instance_of(PayrollSourceFreshness).to receive(:client_approval_problem)
          .and_return(PayrollSourceFreshness::StaleError.new("payroll_source_changed", "Time changed"))
        expect(next_action).to eq("Recheck the changed time before the client approves")
      end

      it "asks staff to fix the pay lines the client can't see" do
        unreadable_pay_line!(period)
        review!
        expect(next_action).to eq("Fix the pay lines the client can't see before they approve")
      end

      it "asks for the client's approval when it was never shared" do
        review!(published: false)
        expect(next_action).to eq("Get client approval before commit")
      end

      it "offers commit once the client approved" do
        review!(status: "approved")
        expect(next_action).to eq("Commit approved payroll")
      end

      it "offers commit when the client doesn't approve payroll" do
        company.update!(client_payroll_approval_required: false)
        period
        expect(next_action).to eq("Commit approved payroll")
      end

      it "names the same stage the firm run board shows" do
        package = review!(changes_requested: true)
        expect(PayrollReview::ClientDecisionStage.call(period, package)).to eq(%w[changes_requested cornerstone])
        expect(next_action).to eq("Unapprove to make changes")
      end
    end

    %w[calculated approved].each do |status|
      it "uses current-state coverage copy for an acknowledged manual #{status} run" do
        period = create(:pay_period, company: company, status: status,
          start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-31")
        allow(AirePayrollCalendar::Presenter).to receive(:call).with(period).and_return(enabled: true, cutoff_at: "2026-10-22T07:00:00Z")
        get "/api/v1/admin/reports/dashboard"
        current = response.parsed_body.dig("stats", "current_pay_period")
        expect(current.fetch("blocker")).to eq("No time tracking hours were imported for this run. Review the selected employees and manual hours.")
        expect(current.fetch("blocker")).not_to include("before calculating")
      end
    end

    it "labels the latest regular and adjustment distinctly even after many adjustments" do
      6.times do |index|
        create(:pay_period, :committed, company: company, start_date: "2026-09-01", end_date: "2026-09-14",
          pay_date: Date.new(2026, 9, 19) + index, run_purpose: "adjustment")
      end
      get "/api/v1/admin/reports/dashboard"
      stats = response.parsed_body.fetch("stats")
      expect(stats.fetch("last_regular_payroll")).to include("id" => native_period.id, "run_purpose" => "regular", "pay_date" => "2026-09-18")
      expect(stats.fetch("last_adjustment_payroll")).to include("run_purpose" => "adjustment", "pay_date" => "2026-09-24")
      expect(stats.fetch("recent_payrolls").first).to include("run_purpose" => "adjustment")
    end

    it "includes additional withholding once in the company summary" do
      item = native_period.payroll_items.first
      item.update_columns(withholding_tax: 0, additional_withholding: 5)
      travel_to Date.new(2026, 9, 20) do
        get "/api/v1/admin/reports/dashboard"
      end
      # Imported withholding is 90; modern base 0 plus extra 5 is 95 total.
      expect(response.parsed_body.dig("stats", "ytd_totals", "withholding_tax")).to eq(95.0)
      expect(item.reload.withholding_tax.to_f).to eq(0)
      expect(item.additional_withholding.to_f).to eq(5)
    end

    it "combines committed Cornerstone and locked QuickBooks payroll in YTD and recent payrolls" do
      travel_to Date.new(2026, 9, 20) do
        get "/api/v1/admin/reports/dashboard"
      end

      expect(response).to have_http_status(:ok)
      ytd = response.parsed_body.dig("stats", "ytd_totals")
      expect(ytd).to include(
        "gross_pay" => 1500.0,
        "net_pay" => 1100.0,
        "payroll_count" => 2,
        "imported_payroll_count" => 1,
        "imported_opening_summary_count" => 0
      )

      recent = response.parsed_body.dig("stats", "recent_payrolls")
      expect(recent.pluck("record_type")).to eq(%w[native imported])
      expect(recent.pluck("key")).to eq([ "native:#{native_period.id}", "imported:#{@dashboard_imported_period.id}" ])
      expect(recent.second.dig("source", "locked")).to be(true)
      expect(recent.first).to include("start_date" => native_period.start_date.iso8601, "end_date" => native_period.end_date.iso8601)
      expect(recent.second).to include("start_date" => @dashboard_imported_period.start_date.iso8601,
        "end_date" => @dashboard_imported_period.end_date.iso8601)
    end
  end

  describe "GET /api/v1/admin/reports/transmittal_preview" do
    let!(:pay_period) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 1, 1),
        end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 16))
    end

    before do
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        check_number: "1007",
        gross_pay: 1200.00,
        net_pay: 968.20,
        withholding_tax: 100.00,
        social_security_tax: 74.40,
        employer_social_security_tax: 74.40,
        medicare_tax: 17.40,
        employer_medicare_tax: 17.40)
    end

    it "reports non-contiguous check numbers as exact ranges" do
      create(:payroll_item,
        pay_period: pay_period,
        employee: create(:employee, company: company),
        company: company,
        check_number: "1010",
        gross_pay: 100.00)
      create(:payroll_item,
        pay_period: pay_period,
        employee: create(:employee, company: company),
        company: company,
        check_number: "1011",
        gross_pay: 100.00)

      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      payroll_checks = response.parsed_body["payroll_checks"]
      expect(payroll_checks["numbers"]).to eq(%w[1007 1010 1011])
      expect(payroll_checks["ranges"]).to eq("1007, 1010-1011")
    end

    it "reports total DRT deposit as FIT only" do
      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      tax_totals = response.parsed_body["tax_totals"]
      expect(tax_totals["fit"].to_f).to eq(100.0)
      expect(tax_totals["total_fica"].to_f).to eq(183.6)
      expect(tax_totals["total_drt_deposit"].to_f).to eq(100.0)
    end

    it "falls back to live payroll checks for saved transmittals without an initialized check list" do
      Transmittal.create!(pay_period: pay_period, company: company)

      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      payroll_checks = response.parsed_body["payroll_checks"]
      expect(payroll_checks["numbers"]).to eq(%w[1007])
      expect(payroll_checks["count"]).to eq(1)
    end

    it "previews an explicitly empty saved payroll check list as empty" do
      Transmittal.create!(pay_period: pay_period, company: company, payroll_check_numbers: [])

      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      payroll_checks = response.parsed_body["payroll_checks"]
      expect(payroll_checks["numbers"]).to eq([])
      expect(payroll_checks["count"]).to eq(0)
    end

    it "offers the same non-employee checks the transmittal PDF lists, leaving out a FIT draft with no number" do
      create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Treasurer of Guam",
        check_type: "tax_deposit", auto_generated_type: "fit_deposit", payment_method: "check", check_number: nil, amount: 100)
      numbered = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Island Supply",
        check_type: "vendor", payment_method: "check", check_number: "4100", amount: 25)
      electronic = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "EFTPS Deposit",
        check_type: "tax_deposit", payment_method: "eftps", check_number: nil, amount: 30)

      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      previewed = response.parsed_body["non_employee_checks"]
      expect(previewed.map { |check| check["id"] }).to eq([ numbered.id, electronic.id ])

      pdf_text = PDF::Reader.new(StringIO.new(TransmittalLogPdfGenerator.new(pay_period).generate)).pages.map(&:text).join(" ")
      expect(pdf_text).to include("Island Supply").and include("EFTPS Deposit")
      expect(pdf_text).not_to include("Check for Treasurer of Guam")
    end

    it "keeps a paid paper check with no number in both the preview and the PDF, while an unpaid draft stays out of both" do
      draft = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Draft Vendor",
        check_type: "vendor", payment_method: "check", check_number: nil, amount: 12)
      paid = create(:non_employee_check, company: company, pay_period: pay_period, payable_to: "Paid Vendor",
        check_type: "vendor", payment_method: "check", check_number: nil, amount: 14.25, payment_date: pay_period.pay_date)
      # Paid before this release, when a number could still be cleared.
      paid.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago,
      paid_by_id: create(:user, company:, organization: company.organization, role: "admin").id)

      get "/api/v1/admin/reports/transmittal_preview", params: { pay_period_id: pay_period.id }

      previewed = response.parsed_body["non_employee_checks"]
      expect(previewed.map { |check| check["id"] }).to include(paid.id)
      expect(previewed.map { |check| check["id"] }).not_to include(draft.id)
      expect(previewed.find { |check| check["id"] == paid.id }).to include("check_number" => nil, "amount" => 14.25,
        "paid_without_number" => true)

      # A cover override can't give the paid check a number no check carries.
      post "/api/v1/admin/reports/transmittal_log_pdf",
        params: { pay_period_id: pay_period.id, non_employee_check_numbers: { paid.id.to_s => "8888" } }
      expect(response).to have_http_status(:ok)
      overridden = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")
      expect(overridden).not_to include("8888")
      expect(overridden).to match(/Check #:\s+____\s+Payable to:\s+Paid Vendor/)

      # A number override sent for the unpaid draft has nothing to label: the draft isn't on the PDF either.
      pdf = TransmittalLogPdfGenerator.new(pay_period, non_employee_check_numbers: { draft.id => "9999" }).generate
      pdf_text = PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join(" ")
      expect(pdf_text).to include("Check for Paid Vendor")
      expect(pdf_text).not_to include("Draft Vendor")
      expect(pdf_text).not_to include("9999")
    end

    it "saves editable payroll check numbers for generated transmittals" do
      post "/api/v1/admin/reports/transmittal_log_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_check_numbers: %w[3001 3005 3006]
      }

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.payroll_check_numbers).to eq(%w[3001 3005 3006])
    end

    it "honors an explicitly empty payroll check number list" do
      Transmittal.create!(
        pay_period: pay_period,
        company: company,
        payroll_check_numbers: %w[3001 3005]
      )

      post "/api/v1/admin/reports/transmittal_log_pdf", params: {
        pay_period_id: pay_period.id,
        payroll_check_numbers: []
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.payroll_check_numbers).to eq([])
    end

    it "preserves a saved transmittal date when a later generation omits the date param" do
      Transmittal.create!(
        pay_period: pay_period,
        company: company,
        transmittal_date: Date.new(2026, 1, 20)
      )

      post "/api/v1/admin/reports/transmittal_log_pdf", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(pay_period.transmittal.reload.transmittal_date).to eq(Date.new(2026, 1, 20))
    end
  end

  describe "GET /api/v1/admin/reports/form_941_gu" do
    let!(:pay_period_q1) do
      create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 1,  1),
        end_date:   Date.new(2025, 1, 14),
        pay_date:   Date.new(2025, 1, 18))
    end

    before do
      create(:payroll_item,
        pay_period:                   pay_period_q1,
        employee:                     employee,
        gross_pay:                    3000.00,
        withholding_tax:              200.00,
        social_security_tax:          186.00,
        employer_social_security_tax: 186.00,
        medicare_tax:                  43.50,
        employer_medicare_tax:         43.50,
        reported_tips:                 0.00)
    end

    it "returns 200 with correct structure for a valid quarter" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 1 }

      expect(response).to have_http_status(:ok)
      body = response.parsed_body["report"]

      expect(body["meta"]["report_type"]).to eq("federal_form_941")
      expect(body["meta"]["year"]).to eq(2025)
      expect(body["meta"]["quarter"]).to eq(1)
      expect(body["meta"]["quarter_label"]).to eq("Q1 2025")
      expect(body["meta"]["pay_periods_included"]).to eq(1)
      expect(body["meta"]["caveats"]).to be_an(Array)
    end

    it "returns correct line values" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 1 }

      lines = response.parsed_body.dig("report", "lines")
      expect(lines["line1_employee_count"]).to eq(0)
      expect(lines["line2_wages_tips_other"]).to be_nil
      expect(lines["line3_fit_withheld"]).to be_nil
      expect(lines["line5a_ss_combined_tax"].to_f).to eq(372.0)  # 186 + 186
      expect(lines["line5c_medicare_combined_tax"].to_f).to eq(87.0) # 43.5 + 43.5
    end

    it "keeps Guam employers' Form 941 line 2 skipped even when tips exist" do
      create(:payroll_item,
        pay_period:                   pay_period_q1,
        employee:                     create(:employee, company: company, department: department),
        gross_pay:                    1000.00,
        withholding_tax:              75.00,
        social_security_tax:          62.00,
        employer_social_security_tax: 62.00,
        medicare_tax:                 14.50,
        employer_medicare_tax:        14.50,
        reported_tips:                100.00)

      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 1 }

      lines = response.parsed_body.dig("report", "lines")
      expect(lines["line2_wages_tips_other"]).to be_nil
      expect(response.parsed_body.dig("report", "tax_detail", "gross_wages").to_f).to eq(4000.0)
    end

    it "includes tax_detail and monthly_liability" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 1 }

      body = response.parsed_body["report"]
      expect(body["tax_detail"]).to be_a(Hash)
      expect(body["monthly_liability"]).to be_an(Array)
      expect(body["monthly_liability"].length).to eq(3)
    end

    it "defaults to and bounds the year by Guam's date, already the new year while UTC is still Dec 31" do
      travel_to(Time.utc(2025, 12, 31, 14, 30)) do
        get "/api/v1/admin/reports/form_941_gu", params: { quarter: 1 }
        expect(response.parsed_body.dig("report", "meta", "year")).to eq(2026)

        get "/api/v1/admin/reports/form_941_gu", params: { year: 2027, quarter: 1 }
        expect(response.parsed_body["error"]).not_to eq("year must be a valid 4-digit tax year")
      end
    end

    it "returns 422 when year is non-numeric" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: "abc", quarter: 1 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/year/)
    end

    it "returns 422 when SS wage base is not configured for the requested year" do
      travel_to(Time.utc(2098, 6, 1, 12)) do
        get "/api/v1/admin/reports/form_941_gu", params: { year: 2099, quarter: 1 }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/SS wage base not configured/)
      end
    end

    it "returns 422 when quarter param is missing" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/quarter/)
    end

    it "returns 422 when quarter is out of range" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 5 }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns empty data (not error) for a quarter with no payroll" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 3 }
      expect(response).to have_http_status(:ok)
      lines = response.parsed_body.dig("report", "lines")
      expect(lines["line2_wages_tips_other"]).to be_nil
      expect(lines["line1_employee_count"]).to eq(0)
    end

    it "nil placeholder lines are present in response" do
      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 1 }
      lines = response.parsed_body.dig("report", "lines")
      expect(lines).to have_key("line7_adj_fractions_cents")
      expect(lines["line7_adj_fractions_cents"]).to be_nil
      expect(lines).to have_key("line13_total_deposits")
      expect(lines["line13_total_deposits"]).to be_nil
    end

    it "counts employees whose Q2 pay period spans June 12" do
      q2_period = create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 6, 1),
        end_date: Date.new(2025, 6, 15),
        pay_date: Date.new(2025, 6, 20))

      create(:payroll_item,
        pay_period: q2_period,
        employee: employee,
        gross_pay: 1200.0,
        withholding_tax: 100.0,
        social_security_tax: 74.4,
        employer_social_security_tax: 74.4,
        medicare_tax: 17.4,
        employer_medicare_tax: 17.4,
        reported_tips: 0.0)

      get "/api/v1/admin/reports/form_941_gu", params: { year: 2025, quarter: 2 }

      lines = response.parsed_body.dig("report", "lines")
      expect(lines["line1_employee_count"]).to eq(1)
    end
  end

  describe "federal deposit schedule evidence" do
    let(:endpoint) { "/api/v1/admin/reports/federal_deposit_schedule_determination" }

    let(:evidence) do
      {
        basis: "filed_941",
        lookback_quarters: build(:federal_deposit_schedule_determination, company: company).lookback_quarters,
        prior_year_no_trigger: true, prior_year_trigger_source: "Synthetic deposit register",
        prior_quarter_overrides: { "2026_q3" => { "line12" => "2499.99", "source" => "Synthetic filed Q3 return" } }
      }
    end

    def act_as(user)
      allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(user)
    end

    it "separates editing and confirmation and retains each confirmed snapshot" do
      put endpoint, params: { year: 2026, confirm: true, determination: evidence }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("determination", "confirmed")).to be(false)
      version = response.parsed_body.dig("determination", "lock_version")
      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("different staff member")

      reviewer = create(:user, company: company, organization: company.organization, role: "manager")
      act_as(reviewer)
      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version + 1 }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("determination")).to include(
        "confirmed" => true, "schedule" => "monthly", "reviewed_by" => reviewer.name
      )

      act_as(admin_user)
      put endpoint, params: { year: 2026, determination: evidence.merge(prior_year_trigger_source: "Revised deposit register") }, as: :json
      version = response.parsed_body.dig("determination", "lock_version")
      act_as(reviewer)
      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version }, as: :json
      expect(response).to have_http_status(:ok)
      record = FederalDepositScheduleDetermination.find_by!(company: company, tax_year: 2026)
      expect(record.confirmation_history.pluck("prior_year_trigger_source")).to eq([ "Synthetic deposit register", "Revised deposit register" ])
      expect(record.confirmation_history.pluck("reviewed_by_id")).to eq([ reviewer.id, reviewer.id ])
    end

    it "denies even a delegated accountant confirmation" do
      put endpoint, params: { year: 2026, determination: evidence }, as: :json
      version = response.parsed_body.dig("determination", "lock_version")
      accountant = create(:user, company: company, organization: company.organization, role: "accountant")
      create(:company_assignment, user: accountant, company: company, client_management: true, granted_by: admin_user)
      act_as(accountant)

      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(FederalDepositScheduleDetermination.find_by!(company: company, tax_year: 2026)).not_to be_confirmed
    end

    it "requires prior-year trigger evidence and preserves the draft on failure" do
      put endpoint, params: { year: 2026, determination: evidence.except(:prior_year_no_trigger, :prior_year_trigger_source) }, as: :json
      expect(response).to have_http_status(:ok)
      version = response.parsed_body.dig("determination", "lock_version")
      act_as(create(:user, company: company, organization: company.organization, role: "manager"))

      post "#{endpoint}/confirm", params: { year: 2026, lock_version: version }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("prior-year trigger date")
      get endpoint, params: { year: 2026 }
      expect(response.parsed_body.fetch("determination")).to include("confirmed" => false, "schedule" => "monthly")
    end

    it "rejects Form 944 line 9 precision beyond cents" do
      put endpoint, params: { year: 2026, determination: evidence.merge(
        basis: "form_944", form_944_line9: "49999.999", basis_source: "Synthetic 944", lookback_quarters: {}
      ) }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("at most two decimal places")
    end
  end

  describe "GET /api/v1/admin/reports/quarterly_compliance_packet" do
    let!(:pay_period_q1) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 3, 16),
        end_date: Date.new(2026, 3, 29),
        pay_date: Date.new(2026, 4, 2))
    end

    let!(:pay_period_q2) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 16))
    end

    before do
      create(:payroll_item,
        pay_period: pay_period_q1,
        employee: employee,
        company: company,
        gross_pay: 1000.00,
        withholding_tax: 80.00,
        social_security_tax: 62.00,
        employer_social_security_tax: 62.00,
        medicare_tax: 14.50,
        employer_medicare_tax: 14.50)

      item = create(:payroll_item,
        pay_period: pay_period_q2,
        employee: employee,
        company: company,
        gross_pay: 1200.00,
        withholding_tax: 90.00,
        social_security_tax: 74.40,
        employer_social_security_tax: 74.40,
        medicare_tax: 17.40,
        employer_medicare_tax: 17.40,
        reported_tips: 100.00,
        non_taxable_pay: 25.00)
      item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", amount: 1100.00)
      item.payroll_item_earnings.create!(category: "tips", label: "Tips", amount: 100.00)
      item.payroll_item_earnings.create!(category: "non_taxable", label: "Non-Taxable Pay", amount: 25.00)
    end

    it "warns for included employees once, without SSNs, and permits a draft" do
      employee.update_columns(ssn_encrypted: nil, address_line1: nil, city: nil, state: nil, zip: nil)
      create(:employee, company: company, department: department, first_name: "Unpaid").update_columns(ssn_encrypted: nil)
      get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 2 }
      expect(response).to have_http_status(:ok)
      warnings = response.parsed_body.dig("report", "employee_completeness")
      expect(warnings).to include("missing_ssn_count" => 1, "missing_address_count" => 1)
      expect(warnings.fetch("employees")).to eq([
        { "employee_id" => employee.id, "name" => employee.full_name, "missing_fields" => %w[ssn address], "edit_path" => "/companies/#{company.id}/employees/#{employee.id}/edit" }
      ])
      expect(warnings.to_json).not_to include("ssn_last", "ssn_encrypted", "Unpaid")
      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_preview", params: { year: 2026, quarter: 2, form_type: "swica", fields: {} }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
    end

    it "builds a Q2 packet by pay date, not period end date" do
      get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body["report"]

      expect(report.dig("meta", "period_basis")).to eq("wage_paid_date")
      expect(report.dig("meta", "pay_periods_included")).to eq(2)
      expect(report.dig("w1", "total_guam_withholding").to_f).to eq(170.0)
      expect(report.dig("swica", "totals", "employee_count")).to eq(1)
      expect(report.dig("swica", "totals", "total_wages").to_f).to eq(2200.0)
      expect(report.dig("federal_941", "report", "lines", "line2_wages_tips_other")).to be_nil
      expect(report.dig("federal_941", "deposit_schedule", "firm_payment_policy")).to eq("pay_each_pay_period")
    end

    it "keeps report viewing read-only until a workflow is explicitly started" do
      expect {
        get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 2 }
      }.not_to change(QuarterlyCompliancePacket, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("report", "workflow")).to be_nil

      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:created)
      workflow = response.parsed_body.dig("report", "workflow")
      expect(workflow["tasks"].map { |task| task["task_type"] }).to contain_exactly("form_500", "w1", "swica", "federal_941", "schedule_b")

      task = workflow["tasks"].find { |row| row["task_type"] == "w1" }
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task["id"]}", params: {
        task: {
          status: "in_progress",
          notes: "Preparing the Guam W-1"
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("task", "status")).to eq("in_progress")
      expect(response.parsed_body.dig("task", "notes")).to eq("Preparing the Guam W-1")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task["id"]}", params: {
        task: { status: "not_started" }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("task", "status")).to eq("not_started")
    end

    it "rejects typed filing and payment outcomes without retained evidence" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      task = response.parsed_body.dig("report", "workflow", "tasks").find { |row| row["task_type"] == "form_500" }
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task["id"]}", params: {
        task: {
          status: "filed_and_paid",
          filed_at: "2026-04-30T10:00:00Z",
          paid_at: "2026-04-30T10:05:00Z"
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/retained agency evidence/)
      expect(QuarterlyComplianceTask.find(task.fetch("id"))).to have_attributes(
        status: "not_started",
        filed_at: nil,
        paid_at: nil
      )
    end

    it "rejects outcome evidence fields even when no terminal status is supplied" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      task = response.parsed_body.dig("report", "workflow", "tasks").find { |row| row["task_type"] == "w1" }
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task["id"]}", params: {
        task: { filing_confirmation_number: "W1-ABC-123", proof_attached: true }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/retained agency evidence/)
      expect(QuarterlyComplianceTask.find(task.fetch("id"))).to have_attributes(
        status: "not_started",
        filing_confirmation_number: nil,
        proof_attached: false
      )
    end

    it "returns a status-specific error for an unsupported preparation status" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      task = response.parsed_body.dig("report", "workflow", "tasks").find { |row| row["task_type"] == "w1" }
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task['id']}", params: {
        task: { status: "sent_to_space" }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Unsupported quarterly task status: sent_to_space")
      expect(QuarterlyComplianceTask.find(task.fetch("id")).status).to eq("not_started")
    end

    it "does not let a direct API request overwrite a retained legacy filing outcome" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      task = response.parsed_body.dig("report", "workflow", "tasks").find { |row| row["task_type"] == "w1" }
      QuarterlyComplianceTask.find(task.fetch("id")).update_column(:status, "filed")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task['id']}", params: {
        task: { status: "in_progress" }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/retained read-only/)
      expect(QuarterlyComplianceTask.find(task.fetch("id")).status).to eq("filed")
    end

    it "blocks status downgrades and worksheet overwrites on accepted quarterly filings until correction_needed is recorded" do
      create(:federal_deposit_schedule_determination, :reviewed, company: company, filed_total: "60000")
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3)
      w1_task = packet.quarterly_compliance_tasks.find_by!(task_type: "w1")
      form_500_task = packet.quarterly_compliance_tasks.find_by!(task_type: "form_500")
      federal_task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
      schedule_b_task = packet.quarterly_compliance_tasks.find_by!(task_type: "schedule_b")
      w1_task.update!(status: "ready_to_file")
      form_500_task.update!(status: "ready_to_file")
      federal_task.update!(status: "ready_to_file", data: { "final_line12" => "1500.00", "worksheet_reference" => "Signed Q3" })
      schedule_b_task.update!(status: "ready_to_file")

      PayrollFilingRecord.create!(
        company: company, filing_type: "w1", tax_year: 2026, quarter: 3, agency: "",
        status: "accepted", submitted_at: Time.utc(2026, 10, 20, 2, 0, 0), resolved_at: Time.utc(2026, 10, 21, 2, 0, 0),
        confirmation_number: "W1-ACC-1", source_fingerprint: "a" * 64
      )
      PayrollFilingRecord.create!(
        company: company, filing_type: "form_500_payment", tax_year: 2026, quarter: 3, agency: "",
        status: "accepted", submitted_at: Time.utc(2026, 10, 20, 2, 0, 0), resolved_at: Time.utc(2026, 10, 21, 2, 0, 0),
        confirmation_number: "F500-ACC-1", source_fingerprint: "d" * 64
      )
      federal_filing = PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3, agency: "",
        status: "accepted", submitted_at: Time.utc(2026, 10, 20, 2, 0, 0), resolved_at: Time.utc(2026, 10, 21, 2, 0, 0),
        confirmation_number: "941-ACC-1", source_fingerprint: "b" * 64
      )

      # W-1 and Form 500 (form_500_payment) status downgrades blocked with 409
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{w1_task.id}", params: { task: { status: "needs_review" } }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(response.parsed_body.fetch("error")).to include("record a correction-needed filing event")
      expect(w1_task.reload.status).to eq("ready_to_file")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{form_500_task.id}", params: { task: { status: "needs_review" } }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(form_500_task.reload.status).to eq("ready_to_file")

      # Federal 941 status downgrade and worksheet data-only overwrite blocked with 409
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal_task.id}",
        params: { task: { status: "in_progress", data: { final_line12: "9999.00", worksheet_reference: "Tampered" } } },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(federal_task.reload.status).to eq("ready_to_file")
      expect(federal_task.data["final_line12"]).to eq("1500.00")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal_task.id}",
        params: { task: { data: { final_line12: "8888.00" } } },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(federal_task.reload.data["final_line12"]).to eq("1500.00")

      # Schedule B locked while governing Form 941 original is accepted
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{schedule_b_task.id}", params: { task: { status: "needs_review" } }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(schedule_b_task.reload.status).to eq("ready_to_file")

      # Accepted-with-errors stays editable for resubmission preparation
      federal_filing.update!(status: "accepted_with_errors")
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal_task.id}",
        params: { task: { status: "needs_review" } },
        as: :json
      expect(response).to have_http_status(:ok), response.body

      # Transitioning an accepted original to needs_correction unlocks both Federal 941 and Schedule B
      federal_filing.update!(status: "needs_correction")
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal_task.id}",
        params: { task: { status: "needs_review", data: { final_line12: "1600.00" } } },
        as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(federal_task.reload.status).to eq("needs_review")
      expect(federal_task.data["final_line12"]).to eq("1600.00")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{schedule_b_task.id}", params: { task: { status: "needs_review" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(schedule_b_task.reload.status).to eq("needs_review")

      # Once re-accepted with an amendment on record, the 409 message points to the amendment path
      federal_filing.update!(status: "accepted")
      PayrollFilingRecord.create!(
        company: company, filing_type: "federal_941", tax_year: 2026, quarter: 3, agency: "",
        filing_kind: "amendment", amendment_track: "adjustment", sequence_number: 1,
        supersedes_filing_record: federal_filing, effective_baseline_filing_record: federal_filing,
        lineage_preserved: true, status: "submitted", submitted_at: Time.utc(2026, 11, 2, 2, 0, 0),
        confirmation_number: "941X-SUB-1", source_fingerprint: "c" * 64
      )
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal_task.id}",
        params: { task: { status: "in_progress" } },
        as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "accepted_filing_locked")
      expect(response.parsed_body.fetch("error")).to include("make further changes through an amendment")
    end

    it "blocks Q4 sign-off without confirmed evidence and records the signed worksheet and adjusted deadline" do
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 4)
      task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
      expect(task.due_date).to eq(Date.new(2027, 2, 1))
      endpoint = "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task.id}"
      patch endpoint, params: { task: { status: "ready_to_file" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Confirm the annual federal deposit schedule")

      create(:federal_deposit_schedule_determination, :reviewed, company: company)
      patch endpoint, params: { task: { status: "ready_to_file" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("signed worksheet reference")

      task.update!(notes: "Pre-existing signed worksheet note")
      patch endpoint, params: { task: { status: "ready_to_file" } }
      expect(response).to have_http_status(:unprocessable_content)

      patch endpoint, params: { task: {
        status: "ready_to_file", due_date: "2027-02-02", notes: "Verified holiday adjustment",
        data: { worksheet_reference: "Synthetic signed worksheet", final_line12: "0.00", line13_deposits: "0.00", reconciles_to_line12: true }
      } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("task")).to include("status" => "ready_to_file", "due_date" => "2027-02-02", "reviewed_by" => admin_user.name)

      patch endpoint, params: { task: { notes: "Synthetic revised worksheet reference" } }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("task")).to include("status" => "needs_review", "reviewed_by" => nil, "reviewed_at" => nil)
    end

    it "requires a tie-out or a reconciled signed Q4 worksheet before Schedule B is ready" do
      create(:federal_deposit_schedule_determination, :reviewed, company: company, filed_total: "60000")
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 4)
      federal = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
      schedule_b = packet.quarterly_compliance_tasks.find_by!(task_type: "schedule_b")
      federal.update!(notes: "Legacy note", data: { "final_line12" => "3000.00" })
      endpoint = "/api/v1/admin/reports/quarterly_compliance_packet_task/#{schedule_b.id}"
      patch endpoint, params: { task: { status: "ready_to_file" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Reconcile the wage-paid liabilities")

      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{federal.id}", params: { task: { data: {
        worksheet_reference: "Signed worksheet and reconciled daily schedule", final_line12: "3000.00",
        line13_deposits: "3000.00", reconciles_to_line12: true
      } } }, as: :json
      expect(response).to have_http_status(:ok)
      patch endpoint, params: { task: { status: "ready_to_file" } }
      expect(response).to have_http_status(:ok)
    end

    it "keeps Schedule B in the preparation workflow instead of treating it as a separate filing" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      task = response.parsed_body.dig("report", "workflow", "tasks").find { |row| row["task_type"] == "schedule_b" }
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task["id"]}", params: {
        task: { status: "not_required", notes: "Monthly depositor; Schedule B is not required." }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("task", "status")).to eq("not_required")
      expect(response.parsed_body.dig("task", "notes")).to match(/Schedule B is not required/)
    end

    it "recovers from a concurrent packet provisioning uniqueness race" do
      packet = QuarterlyCompliancePacket.create!(company: company, year: 2026, quarter: 2)
      allow(QuarterlyCompliancePacket).to receive(:create_with).and_raise(ActiveRecord::RecordNotUnique.new("duplicate packet"))

      post "/api/v1/admin/reports/quarterly_compliance_packet_workflow", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("report", "workflow", "id")).to eq(packet.id)
    end

    it "does not count Form 500 payment-date-only rows as reconciled payments" do
      pay_period_q1.create_form500_filing!(
        company: company,
        created_by: admin_user,
        updated_by: admin_user,
        fields: Form500Generator.default_fields(company: company, pay_period: pay_period_q1),
        status: "paid",
        payment_date: Date.new(2026, 4, 3),
        payment_amount: nil
      )
      pay_period_q2.create_form500_filing!(
        company: company,
        created_by: admin_user,
        updated_by: admin_user,
        fields: Form500Generator.default_fields(company: company, pay_period: pay_period_q2),
        status: "paid",
        payment_date: Date.new(2026, 4, 17),
        payment_amount: nil
      )

      get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:ok)
      form500 = response.parsed_body.dig("report", "form_500")
      check = response.parsed_body.dig("report", "review_checks").find { |row| row["key"] == "form_500_payments_reconciled" }
      expect(form500["total_confirmed_payments"].to_f).to eq(0.0)
      expect(form500["unconfirmed_amount_count"]).to eq(2)
      expect(form500["unreconciled_balance"].to_f).to eq(170.0)
      expect(check["status"]).to eq("needs_review")
    end

    it "returns 422 for invalid quarter" do
      get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 5 }

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns structured YTD bridge recovery details when historical adjustments make the applied bridge stale" do
      batch, period, paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "stale-quarterly-bridge",
        pay_date: Date.new(2026, 5, 15)
      )
      bootstrap = create(:historical_client_bootstrap, company: company, historical_import_batch: batch, status: "applied")
      bridge = HistoricalYtdBridge.create!(
        company: company,
        historical_import_batch: batch,
        historical_client_bootstrap: bootstrap,
        status: "applied",
        plan_digest: Digest::SHA256.hexdigest("stale-quarterly-bridge"),
        preview_summary: {
          "through_period_end" => period.end_date.iso8601,
          "through_pay_date" => paycheck.pay_date.iso8601,
          "adjustment_digest" => "digest-before-adjustment"
        },
        reconciliation_summary: { "passed" => true },
        applied_at: Time.current,
        applied_by: admin_user,
        apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT
      )

      get "/api/v1/admin/reports/quarterly_compliance_packet", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include(
        "error_code" => "historical_ytd_bridge_stale",
        "historical_import_batch_ids" => [ batch.id ],
        "recovery_path" => "/historical-payroll"
      )
      expect(response.parsed_body.fetch("error")).to match(/not represented by the latest historical YTD bridge/)
      expect(bridge.reload).to be_applied
    end
  end

  describe "GET /api/v1/admin/reports/quarterly_compliance_packet official PDFs" do
    let!(:pay_period_q2) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 16))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(ssn_encrypted: "123-45-6789")
      item = create(:payroll_item,
        pay_period: pay_period_q2,
        employee: employee,
        company: company,
        gross_pay: 1200.00,
        withholding_tax: 90.00,
        social_security_tax: 74.40,
        employer_social_security_tax: 74.40,
        medicare_tax: 17.40,
        employer_medicare_tax: 17.40,
        reported_tips: 100.00)
      item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", amount: 1100.00)
      item.payroll_item_earnings.create!(category: "tips", label: "Tips", amount: 100.00)
    end

    {
      "quarterly_compliance_packet_form_941_pdf" => "federal_form_941_draft_2026_q2.pdf",
      "quarterly_compliance_packet_schedule_b_pdf" => "federal_form_941_schedule_b_draft_2026_q2.pdf",
      "quarterly_compliance_packet_w1_pdf" => "guam_w1_draft_2026_q2.pdf",
      "quarterly_compliance_packet_swica_pdf" => "guam_sw2_draft_2026_q2.pdf"
    }.each do |endpoint, filename|
      it "returns a prefilled official PDF from #{endpoint}" do
        create(:federal_deposit_schedule_determination, :reviewed, company: company,
          next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic reviewed trigger") if endpoint.include?("schedule_b")
        get "/api/v1/admin/reports/#{endpoint}", params: { year: 2026, quarter: 2 }

        expect(response).to have_http_status(:ok)
        expect(response.content_type).to include("application/pdf")
        expect(response.headers["Content-Disposition"]).to include("attachment")
        expect(response.headers["Content-Disposition"]).to include(filename)
        expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
        pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.first.text.gsub(/\s+/, " ")
        expect(pdf_text).to include("DRAFT")
        expect(pdf_text).to include("NOT FILED")
      end
    end

    it "combines a visibly not-filed review cover and draft forms into one PDF packet" do
      expect {
        get "/api/v1/admin/reports/quarterly_compliance_packet_pdf", params: { year: 2026, quarter: 2 }
      }.not_to change(QuarterlyCompliancePacket, :count)

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["Content-Disposition"]).to include("quarterly_compliance_review_packet_draft_2026_q2.pdf")
      expect(response.body).to start_with("%PDF")

      reader = PDF::Reader.new(StringIO.new(response.body))
      cover_text = reader.pages.first.text.gsub(/\s+/, " ")
      expect(reader.page_count).to be >= 5
      expect(cover_text).to include("Quarterly Compliance Packet")
      expect(cover_text).to include("DRAFT")
      expect(cover_text).to include("NOT FILED")
      expect(cover_text).to include(company.name)
      expect(cover_text).to include("SWICA wages")
      expect(cover_text).to include("$1200.00")
    end

    it "exports the standalone Form 941 draft PDF from the report card" do
      get "/api/v1/admin/reports/form_941_gu_pdf", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers["Content-Disposition"]).to include("federal_form_941_draft_2026_q2.pdf")
      expect(response.body).to start_with("%PDF")
    end

    it "exports a validated SWICA Code W wage-record draft" do
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Marine Dr",
        city: "Tamuning",
        state: "GU",
        zip: "96913"
      )

      get "/api/v1/admin/reports/quarterly_compliance_packet_swica_ascii", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("swica_wage_records_draft_2026_q2.txt")
      first_record = response.body.lines.first.chomp
      expect(first_record.length).to eq(275)
      expect(first_record[0]).to eq("W")
      expect(first_record[1, 9]).to eq("123456789")
      expect(first_record[133]).to eq("2")
      expect(first_record[274]).to eq("S")

      audit = AuditLog.where(action: "reports#quarterly_compliance_packet_swica_ascii").last
      expect(audit).to have_attributes(event_category: "document_access", record_type: "reports")
      expect(audit.metadata).to include(
        "changed_fields" => [],
        "report_key" => "quarterly_compliance_packet_swica",
        "report_format" => "TXT",
        "access_type" => "download"
      )
      expect(AuditLogPresenter.new(audit).headline).to eq("Reports Admin downloaded the SWICA wage record")
    end

    it "returns 422 instead of 500 when SWICA export encounters stale employee rows" do
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Marine Dr",
        city: "Tamuning",
        state: "GU",
        zip: "96913"
      )
      exporter = instance_double(SwicaAsciiExporter)
      allow(SwicaAsciiExporter).to receive(:new).and_return(exporter)
      allow(exporter).to receive(:filename).and_return("swica_wage_records_draft_2026_q2.txt")
      error = KeyError.new("key not found: 123")
      allow(exporter).to receive(:generate).and_raise(error)
      expect(Rails.error).to receive(:report).with(error, handled: true, context: {
        company_id: company.id, report: "quarterly_compliance_packet_swica_ascii"
      }).and_call_original

      get "/api/v1/admin/reports/quarterly_compliance_packet_swica_ascii", params: { year: 2026, quarter: 2 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Could not prepare the wage record file.")
    end

    it "attaches Schedule B only for line 16 box 3" do
      record = create(:federal_deposit_schedule_determination, :reviewed, company: company, filed_total: "50000.01")
      endpoint = "/api/v1/admin/reports/quarterly_compliance_packet_pdf"
      get endpoint, params: { year: 2026, quarter: 2 }
      expect(response).to have_http_status(:ok)
      without_schedule = PDF::Reader.new(StringIO.new(response.body)).page_count
      get "/api/v1/admin/reports/quarterly_compliance_packet_schedule_b_pdf", params: { year: 2026, quarter: 2 }
      expect(response).to have_http_status(:unprocessable_content)

      record.update!(next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic reviewed trigger")
      get endpoint, params: { year: 2026, quarter: 2 }
      expect(response).to have_http_status(:ok)
      expect(PDF::Reader.new(StringIO.new(response.body)).page_count).to eq(without_schedule + 1)
    end

    it "returns editable official form defaults with split employer address fields" do
      company.update!(
        address_line1: "1780 Admiral Sherman Boulevard",
        city: "Tiyan",
        state: "GU",
        zip: "96913"
      )

      get "/api/v1/admin/reports/quarterly_compliance_packet_official_form_defaults",
        params: { year: 2026, quarter: 2, form_type: "form_941" }

      expect(response).to have_http_status(:ok)
      data = response.parsed_body["data"]
      expect(data["ein"]).to eq("12-3456789")
      expect(data["company_address_line1"]).to eq("1780 Admiral Sherman Boulevard")
      expect(data["company_city"]).to eq("Tiyan")
      expect(data["company_state"]).to eq("GU")
      expect(data["company_zip"]).to eq("96913")
    end

    it "requires a valid line 12 when an edited Form 941 supplies the field" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_preview",
        params: { year: 2026, quarter: 2, form_type: "form_941", fields: { lines: { line12_total_after_credits: "" } } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("line 12 must be a nonnegative dollar amount")
    end

    it "previews official PDFs using reviewed field overrides" do
      create(:federal_deposit_schedule_determination, :reviewed, company: company,
        next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic reviewed trigger")

      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_preview",
        params: {
          year: 2026,
          quarter: 2,
          form_type: "schedule_b",
          fields: {
            company_name: "Reviewed Company Name",
            ein: "98-7654321",
            daily_liabilities: [
              { pay_date: "2026-04-16", amount: 125.25 }
            ]
          }
        }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers["Content-Disposition"]).to include("inline")
      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
    end

    it "uses stored final line 12 everywhere and rejects conflicting downloads" do
      determination = create(:federal_deposit_schedule_determination, :reviewed, company: company)
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2)
      task = packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941")
      expect(QuarterlyCompliancePacketBuilder.new(company, 2026, 2).federal_filing_preparation[:line16_box]).to eq(1)
      patch "/api/v1/admin/reports/quarterly_compliance_packet_task/#{task.id}",
        params: { task: { data: { final_line12: "3000.00" } } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(task.reload.data["final_line16_box"]).to eq(2)
      get "/api/v1/admin/reports/quarterly_compliance_packet_official_form_defaults",
        params: { year: 2026, quarter: 2, form_type: "form_941" }
      expect(response.parsed_body.dig("data", "lines", "line12_total_after_credits")).to eq(3000)

      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_download",
        params: { year: 2026, quarter: 2, form_type: "form_941", fields: { lines: { line12_total_after_credits: "2000.00" } } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Save the final line 12")

      determination.update!(next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic trigger evidence")
      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_download",
        params: { year: 2026, quarter: 2, form_type: "schedule_b", fields: {} }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Line 16 differs from the stored box")
    end

    it "downloads an edited Schedule B that ties out even when the computed rows do not" do
      create(:federal_deposit_schedule_determination, :reviewed, company: company,
        next_day_trigger_on: Date.new(2026, 4, 16), next_day_trigger_source: "Synthetic reviewed trigger")
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2)
      packet.quarterly_compliance_tasks.find_by!(task_type: "federal_941").update!(data: { "final_line12" => "183.61", "final_line16_box" => 3 })
      expect(QuarterlyCompliancePacketBuilder.new(company, 2026, 2).federal_filing_preparation[:liability_ties_out]).to be(false)
      endpoint = "/api/v1/admin/reports/quarterly_compliance_packet_official_form_download"
      payload = { year: 2026, quarter: 2, form_type: "schedule_b" }
      post endpoint, params: payload.merge(fields: { daily_liabilities: [ { pay_date: "2026-03-31", amount: 183.61 } ] })
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("within the selected quarter")

      post endpoint, params: payload.merge(fields: { daily_liabilities: [ { pay_date: "2026-04-16", amount: 183.61 } ] })
      expect(response).to have_http_status(:ok)
      expect(PDF::Reader.new(StringIO.new(response.body)).pages.first.text).to include("FOR REVIEW ONLY")
    end

    it "rejects oversized official form field overrides" do
      post "/api/v1/admin/reports/quarterly_compliance_packet_official_form_preview",
        params: {
          year: 2026,
          quarter: 2,
          form_type: "w1",
          fields: {
            company_name: "A" * 251,
            daily_liabilities: [
              { pay_date: "2026-04-16", amount: 125.25 }
            ]
          }
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("longer than")
    end
  end

  describe "GET /api/v1/admin/reports/w2_gu" do
    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
    end

    it "returns 200 with W-2GU structure" do
      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body["report"]
      expect(report.dig("meta", "report_type")).to eq("w2_gu")
      expect(report.dig("meta", "year")).to eq(2025)
      expect(report["employees"]).to be_an(Array)
      expect(report["totals"]).to be_a(Hash)
    end

    it "returns expected employee totals" do
      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      employee_row = response.parsed_body.dig("report", "employees", 0)
      totals = response.parsed_body.dig("report", "totals")

      expect(employee_row["box1_wages_tips_other_comp"].to_f).to eq(3000.0)
      expect(employee_row["box2_federal_income_tax_withheld"].to_f).to eq(250.0)
      expect(employee_row["box3_social_security_wages"].to_f).to eq(2900.0)
      expect(employee_row["box4_social_security_tax_withheld"].to_f).to eq(186.0)
      expect(employee_row["box5_medicare_wages_tips"].to_f).to eq(3000.0)
      expect(employee_row["box6_medicare_tax_withheld"].to_f).to eq(43.5)
      expect(employee_row["box7_social_security_tips"].to_f).to eq(100.0)

      expect(totals["box1_wages_tips_other_comp"].to_f).to eq(3000.0)
      expect(totals["box2_federal_income_tax_withheld"].to_f).to eq(250.0)
      expect(totals["box3_social_security_wages"].to_f).to eq(2900.0)
      expect(totals["box4_social_security_tax_withheld"].to_f).to eq(186.0)
      expect(totals["box5_medicare_wages_tips"].to_f).to eq(3000.0)
      expect(totals["box6_medicare_tax_withheld"].to_f).to eq(43.5)
      expect(totals["box7_social_security_tips"].to_f).to eq(100.0)
      expect(totals["reported_tips_total"].to_f).to eq(100.0)
    end

    it "flags missing SSN as compliance issue" do
      employee.update_columns(ssn_encrypted: nil)

      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      issues = response.parsed_body.dig("report", "compliance_issues")
      expect(issues.join(" ")).to match(/missing SSN/)
    end

    it "flags missing employer and employee addresses as compliance issues" do
      company.update!(address_line1: nil, city: nil, state: nil, zip: nil)
      employee.update_columns(address_line1: nil, city: nil, state: nil, zip: nil)

      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      issues = response.parsed_body.dig("report", "compliance_issues")
      expect(issues.join(" ")).to match(/Employer address is missing/)
      expect(issues.join(" ")).to match(/employee\(s\) missing address/)
    end

    it "counts only employees with committed payroll in the year" do
      create(:employee, company: company, department: department, ssn_encrypted: "987-65-4321")

      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      meta = response.parsed_body.dig("report", "meta")
      expect(meta["employee_count"]).to eq(1)
      expect(response.parsed_body.dig("report", "employees").length).to eq(1)
    end

    it "does not back-calculate box5 from medicare tax when additional medicare applies" do
      high_earner = create(:employee, company: company, department: department, ssn_encrypted: "555-55-5555")
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: high_earner,
        gross_pay: 250_000.00,
        reported_tips: 0.00,
        withholding_tax: 20_000.00,
        social_security_tax: 10_918.20,
        medicare_tax: 4_075.00)

      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      row = response.parsed_body.dig("report", "employees").find { |r| r["employee_id"] == high_earner.id }
      expect(row["box5_medicare_wages_tips"].to_f).to eq(250_000.0)
      expect(row["box3_social_security_wages"].to_f).to be < 250_000.0
      expect(row["box3_social_security_wages"].to_f).to eq(176_100.0)
    end

    it "caps box7 at SS wage base and reduces box3 remaining base" do
      tipped_high_earner = create(:employee, company: company, department: department, ssn_encrypted: "444-44-4444")
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: tipped_high_earner,
        gross_pay: 250_000.00,
        reported_tips: 200_000.00,
        withholding_tax: 10_000.00,
        social_security_tax: 10_918.20,
        medicare_tax: 3_625.00)

      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }

      row = response.parsed_body.dig("report", "employees").find { |r| r["employee_id"] == tipped_high_earner.id }
      expect(row["box3_social_security_wages"].to_f).to eq(50_000.0)
      expect(row["box5_medicare_wages_tips"].to_f).to eq(250_000.0)
      expect(row["box7_social_security_tips"].to_f).to eq(126_100.0)
      expect(row["reported_tips_total"].to_f).to eq(200_000.0)
      expect(row["box7_limited_by_wage_base"]).to eq(true)
    end

    it "defaults to current year when year param is omitted" do
      travel_to(Time.utc(2025, 6, 1, 12))

      get "/api/v1/admin/reports/w2_gu"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("report", "meta", "year")).to eq(2025)
    end

    it "returns 422 for invalid year" do
      get "/api/v1/admin/reports/w2_gu", params: { year: "abc" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/year/)
    end

    it "returns 200 for configured current-year wage base" do
      get "/api/v1/admin/reports/w2_gu", params: { year: 2026 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("report", "meta", "year")).to eq(2026)
    end

    it "returns 422 when SS wage base is not configured for year" do
      travel_to(Time.utc(2098, 6, 1, 12)) do
        get "/api/v1/admin/reports/w2_gu", params: { year: 2099 }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/SS wage base not configured/)
      end
    end
  end

  # ─── W-2GU CSV Export ───────────────────────────────────────────────────────

  describe "GET /api/v1/admin/reports/w2_gu_csv" do
    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
    end

    it "returns 200 with CSV content-type" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/csv")
    end

    it "includes a Content-Disposition attachment header" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2025 }

      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["Content-Disposition"]).to include(".csv")
    end

    it "includes CSV header row" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2025 }

      csv_body = response.body
      expect(csv_body.lines.first).to include("Employee Name")
      expect(csv_body.lines.first).to include("Box 1")
    end

    it "includes employee data row" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2025 }

      csv_body = response.body
      expect(csv_body).to include(employee.full_name)
      expect(csv_body).to include("3000.00")
    end

    it "includes TOTALS row" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2025 }

      expect(response.body).to include("TOTALS")
    end

    it "returns 422 for invalid year" do
      get "/api/v1/admin/reports/w2_gu_csv", params: { year: "abc" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/year/)
    end

    it "returns 422 when SS wage base is not configured" do
      travel_to(Time.utc(2098, 6, 1, 12)) do
        get "/api/v1/admin/reports/w2_gu_csv", params: { year: 2099 }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/SS wage base not configured/)
      end
    end

    it "defaults to current year when year param is omitted" do
      travel_to(Time.utc(2025, 6, 1, 12)) do
        get "/api/v1/admin/reports/w2_gu_csv"

        expect(response).to have_http_status(:ok)
      end
    end
  end

  # ─── W-2GU PDF Export ───────────────────────────────────────────────────────

  describe "GET /api/v1/admin/reports/w2_gu_pdf" do
    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
    end

    it "returns 200 with PDF content-type" do
      get "/api/v1/admin/reports/w2_gu_pdf", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end

    it "includes a Content-Disposition attachment header" do
      get "/api/v1/admin/reports/w2_gu_pdf", params: { year: 2025 }

      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["Content-Disposition"]).to include(".pdf")
    end

    it "returns binary data starting with PDF magic bytes" do
      get "/api/v1/admin/reports/w2_gu_pdf", params: { year: 2025 }

      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ]) # %PDF
    end

    it "returns 422 for invalid year" do
      get "/api/v1/admin/reports/w2_gu_pdf", params: { year: "abc" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/year/)
    end

    it "returns 422 when SS wage base is not configured" do
      travel_to(Time.utc(2098, 6, 1, 12)) do
        get "/api/v1/admin/reports/w2_gu_pdf", params: { year: 2099 }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to match(/SS wage base not configured/)
      end
    end

    it "defaults to current year when year param is omitted" do
      travel_to(Time.utc(2025, 6, 1, 12)) do
        get "/api/v1/admin/reports/w2_gu_pdf"

        expect(response).to have_http_status(:ok)
      end
    end

    it "generates PDF for a year with no committed payroll (empty employees list)" do
      get "/api/v1/admin/reports/w2_gu_pdf", params: { year: 2024 }

      expect(response).to have_http_status(:ok)
      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
    end
  end

  describe "POST /api/v1/admin/reports/w2_gu_preflight" do
    let(:year_without_committed_payroll) { Date.current.year + 1 }

    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
    end

    it "returns preflight structure" do
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      preflight = response.parsed_body["preflight"]
      expect(preflight["year"]).to eq(2025)
      expect(preflight["company_id"]).to eq(company.id)
      expect(preflight["findings"]).to be_an(Array)
      expect(preflight).to have_key("blocking_count")
      expect(preflight).to have_key("warning_count")
      expect(preflight["blocking_count"]).to eq(0)

      filing = response.parsed_body["filing"]
      expect(filing).to be_a(Hash)
      expect(filing["status"]).to eq("preflight_passed")
      expect(filing["blocking_count"]).to eq(0)
      expect(filing["preflight_run_at"]).to be_present
    end

    it "flags missing SSN as blocking finding" do
      employee.update_columns(ssn_encrypted: nil)

      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }

      preflight = response.parsed_body["preflight"]
      ssn_finding = preflight["findings"].find { |f| f["code"] == "EMPLOYEE_SSN_MISSING" }
      expect(ssn_finding).to be_present
      expect(ssn_finding["severity"]).to eq("blocking")
      expect(preflight["blocking_count"]).to eq(1)
    end

    it "returns blocking finding when selected year has no committed payroll" do
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: year_without_committed_payroll }

      expect(response).to have_http_status(:ok)
      preflight = response.parsed_body["preflight"]
      finding = preflight["findings"].find { |f| f["code"] == "NO_COMMITTED_PAYROLL" }
      expect(finding).to be_present
      expect(finding["severity"]).to eq("blocking")
      expect(preflight["blocking_count"]).to be >= 1
    end

    it "flags missing employer EIN as blocking finding" do
      company.update!(ein: nil)

      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      preflight = response.parsed_body["preflight"]
      finding = preflight["findings"].find { |f| f["code"] == "EMPLOYER_EIN_MISSING" }
      expect(finding).to be_present
      expect(finding["severity"]).to eq("blocking")
    end

    it "flags incomplete employer address as blocking finding" do
      company.update!(address_line1: nil)

      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      preflight = response.parsed_body["preflight"]
      finding = preflight["findings"].find { |f| f["code"] == "EMPLOYER_ADDRESS_INCOMPLETE" }
      expect(finding).to be_present
      expect(finding["severity"]).to eq("blocking")
    end

    it "returns 422 for invalid year" do
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: "bad" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/year/i)
    end
  end

  describe "GET /api/v1/admin/reports/w2_gu_filing_readiness" do
    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
    end

    it "returns live missing-detail warnings before preflight and clears them after profile completion" do
      employee.update_columns(ssn_encrypted: "12345678", city: nil)
      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response).to have_http_status(:ok)
      warnings = response.parsed_body.fetch("employee_completeness")
      expect(warnings).to include("missing_ssn_count" => 1, "missing_address_count" => 1)
      expect(warnings.fetch("employees").first).to include("employee_id" => employee.id, "missing_fields" => %w[ssn address], "edit_path" => "/companies/#{company.id}/employees/#{employee.id}/edit")
      expect(warnings.to_json).not_to include("12345678", "123-45-6789", "ssn_last")
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response.parsed_body.dig("preflight", "employee_completeness")).to eq(warnings)
      get "/api/v1/admin/reports/w2_gu", params: { year: 2025 }
      expect(response.parsed_body.dig("report", "employee_completeness")).to eq(warnings)
      employee.update_columns(ssn_encrypted: "123-45-6789", city: "Tamuning")
      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response.parsed_body.fetch("employee_completeness")).to include("employees" => [], "missing_ssn_count" => 0, "missing_address_count" => 0)
    end

    it "loads employee details without running preflight or validating historical ledgers" do
      expect(W2GuPreflightValidator).not_to receive(:new)
      expect_any_instance_of(HistoricalPayrollFilingSource).not_to receive(:validate!)
      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("employee_completeness").fetch("employees")).to be_empty
    end

    it "returns nil when no readiness row exists for year" do
      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["filing"]).to be_nil
    end

    it "returns persisted readiness for year" do
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response).to have_http_status(:ok)

      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response).to have_http_status(:ok)
      filing = response.parsed_body["filing"]
      expect(filing["status"]).to eq("preflight_passed")
      expect(filing["blocking_count"]).to eq(0)
      expect(filing["findings_source"]).to eq("persisted")
    end
  end

  describe "POST /api/v1/admin/reports/w2_gu_mark_ready" do
    let(:year_without_committed_payroll) { Date.current.year + 1 }

    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2025, 1, 1),
        end_date: Date.new(2025, 1, 14),
        pay_date: Date.new(2025, 1, 18))
    end

    before do
      company.update!(ein: "12-3456789")
      employee.update!(
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Main St",
        city: "Hagåtña",
        state: "GU",
        zip: "96910"
      )
      create(:payroll_item,
        pay_period: pay_period_2025,
        employee: employee,
        gross_pay: 3000.00,
        reported_tips: 100.00,
        withholding_tax: 250.00,
        social_security_tax: 186.00,
        medicare_tax: 43.50)
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response).to have_http_status(:ok)
    end

    it "requires a fresh explicit review when clean reportable payroll changes after readiness" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "First review" }
      expect(response).to have_http_status(:ok)
      original = W2FilingReadiness.find_by!(company: company, year: 2025)
      original_fingerprint = original.ready_fingerprint
      late_period = create(:pay_period, :committed, company: company, start_date: Date.new(2025, 2, 1), end_date: Date.new(2025, 2, 14), pay_date: Date.new(2025, 2, 18))
      create(:payroll_item, company: company, employee: employee, pay_period: late_period, gross_pay: 100, reported_tips: 0)

      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response.parsed_body.dig("filing", "status")).to eq("stale")
      expect(original.reload.status).to eq("filing_ready") # GET preserves the previous review.
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:conflict)
      expect(original.reload.ready_fingerprint).to eq(original_fingerprint)

      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response.parsed_body.dig("filing", "status")).to eq("preflight_passed")
      expect(original.reload.attestation_history.length).to eq(1)
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Reviewed late payroll" }
      expect(response).to have_http_status(:ok)
      expect(original.reload.attestation_history.map { |review| review["notes"] }).to eq([ "First review", "Reviewed late payroll" ])
      expect(original.ready_fingerprint).not_to eq(original_fingerprint)
    end

    it "detects full SSN changes while ignoring unrelated employee contact metadata" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      fingerprint = W2FilingReadiness.find_by!(company: company, year: 2025).ready_fingerprint
      employee.update!(email: "updated-contact@example.test")
      expect(W2FilingInputsFingerprint.new(company: company.reload, year: 2025).call).to eq(fingerprint)
      employee.update!(ssn_encrypted: "987-65-6789") # Displayed last four remain unchanged.
      get "/api/v1/admin/reports/w2_gu_filing_readiness", params: { year: 2025 }
      expect(response.parsed_body.dig("filing", "status")).to eq("stale")
    end

    it "does not accept an older browser's preflight after another operator refreshes it" do
      old_fingerprint = W2FilingReadiness.find_by!(company: company, year: 2025).preflight_fingerprint
      employee.update!(address_line1: "Updated filing address")
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, preflight_fingerprint: old_fingerprint }
      expect(response).to have_http_status(:conflict)
      expect(W2FilingReadiness.find_by!(company: company, year: 2025).marked_ready_at).to be_nil
    end

    it "lets an explicitly delegated accountant mark this client ready with attributed evidence" do
      accountant = create(:user, company: company, role: "accountant")
      create(:company_assignment, user: accountant, company: company, client_management: true, granted_by: admin_user)
      allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(accountant)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Delegated client review" }

      expect(response).to have_http_status(:ok), response.body
      expect(W2FilingReadiness.find_by!(company: company, year: 2025)).to have_attributes(
        status: "filing_ready", marked_ready_by_id: accountant.id)
      expect(accountant.reload.role).to eq("accountant")
    end

    it "denies a revoked accountant grant before marking this client ready" do
      accountant = create(:user, company: company, role: "accountant")
      assignment = create(:company_assignment, user: accountant, company: company, client_management: true, granted_by: admin_user)
      allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(accountant)
      assignment.update!(client_management: false)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }

      expect(response).to have_http_status(:forbidden)
      expect(W2FilingReadiness.find_by!(company: company, year: 2025).marked_ready_at).to be_nil
    end

    it "lets managers mark this client ready with attributed evidence" do
      manager_user = User.create!(
        company: company,
        email: "manager-reports-#{company.id}@example.com",
        name: "Reports Manager",
        role: "manager",
        active: true
      )
      allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(manager_user)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:ok), response.body
      expect(W2FilingReadiness.find_by!(company: company, year: 2025)).to have_attributes(
        status: "filing_ready", marked_ready_by_id: manager_user.id)
    end

    it "returns 403 for accountants without Client management" do
      accountant = create(:user, company: company, role: "accountant")
      allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(accountant)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to match(/Manager or admin access required/i)
      expect(W2FilingReadiness.find_by!(company: company, year: 2025).marked_ready_at).to be_nil
    end

    it "returns 422 when preflight has not been run" do
      W2FilingReadiness.where(company_id: company.id, year: 2025).delete_all

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/Run W-2 preflight/i)
    end

    it "returns 422 when selected year has no committed payroll" do
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: year_without_committed_payroll }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("preflight", "findings").any? { |f| f["code"] == "NO_COMMITTED_PAYROLL" }).to eq(true)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: year_without_committed_payroll }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/blocking findings/i)
    end

    it "marks filing ready when no blocking findings" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Reviewed by ops" }
      expect(response).to have_http_status(:ok)
      filing = response.parsed_body["filing"]
      expect(filing["status"]).to eq("filing_ready")
      expect(PortalNotificationEvent.where(company: company, event_type: "w2_ready_to_post")).to be_empty
      expect(filing["notes"]).to eq("Reviewed by ops")
      expect(filing["marked_ready_at"]).to be_present
      expect(filing["marked_ready_by_id"]).to eq(admin_user.id)
      expect(filing["findings_source"]).to eq("persisted")
      expect(response.parsed_body.dig("revalidation", "year")).to eq(2025)
      expect(response.parsed_body.dig("revalidation", "company_id")).to eq(company.id)
      expect(response.parsed_body.dig("revalidation", "company_name")).to eq(company.name)
      expect(response.parsed_body.dig("revalidation", "findings_source")).to eq("revalidation")
      expect(response.parsed_body.dig("revalidation", "warning_count")).to be_a(Integer)
    end

    it "returns 422 when blocking findings exist" do
      employee.update_columns(ssn_encrypted: nil)
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/blocking findings/i)
    end

    it "revalidates preflight at mark_ready time to prevent stale blocking_count" do
      # Initial preflight is clean in before block. Introduce a new blocking issue after that.
      employee.update_columns(ssn_encrypted: nil)

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/blocking findings/i)
      expect(response.parsed_body.dig("filing", "findings_source")).to eq("persisted")
      expect(response.parsed_body.dig("revalidation", "findings_source")).to eq("revalidation")
      expect(response.parsed_body.dig("revalidation", "findings")).to be_an(Array)
      expect(response.parsed_body.dig("revalidation", "findings").any? { |f| f["code"] == "EMPLOYEE_SSN_MISSING" }).to eq(true)

      filing = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      expect(filing.status).to eq("draft")
      expect(filing.blocking_count).to be > 0
    end

    it "does not overwrite preflight_run_at when mark_ready performs revalidation" do
      filing = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      preflight_run_at = filing.preflight_run_at
      expect(preflight_run_at).to be_present

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Reviewed by ops" }
      expect(response).to have_http_status(:ok)

      updated = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      expect(updated.preflight_run_at).to eq(preflight_run_at)
      expect(updated.status).to eq("filing_ready")
    end

    it "does not overwrite persisted findings/warnings during mark_ready revalidation" do
      filing = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      persisted_findings = filing.findings
      persisted_warning_count = filing.warning_count

      employee.update_columns(ssn_encrypted: nil)
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025 }
      expect(response).to have_http_status(:unprocessable_entity)

      updated = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      expect(updated.findings).to eq(persisted_findings)
      expect(updated.warning_count).to eq(persisted_warning_count)
      expect(updated.status).to eq("draft")
    end

    it "preserves filing_ready status and audit fields on clean preflight re-run" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Reviewed by ops" }
      expect(response).to have_http_status(:ok)

      filing_ready = response.parsed_body["filing"]
      expect(filing_ready["status"]).to eq("filing_ready")
      expect(filing_ready["marked_ready_at"]).to be_present
      expect(filing_ready["marked_ready_by_id"]).to be_present

      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response).to have_http_status(:ok)

      filing_after_rerun = response.parsed_body["filing"]
      expect(filing_after_rerun["status"]).to eq("filing_ready")
      expect(filing_after_rerun["marked_ready_at"]).to eq(filing_ready["marked_ready_at"])
      expect(filing_after_rerun["marked_ready_by_id"]).to eq(filing_ready["marked_ready_by_id"])
      expect(filing_after_rerun["findings"]).to be_an(Array)
    end

    it "does not overwrite approval audit fields on repeated mark_ready calls" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Initial signoff" }
      expect(response).to have_http_status(:ok)
      first = response.parsed_body["filing"]

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Attempted overwrite" }
      expect(response).to have_http_status(:ok)
      second = response.parsed_body["filing"]

      expect(second["status"]).to eq("filing_ready")
      expect(second["marked_ready_at"]).to eq(first["marked_ready_at"])
      expect(second["marked_ready_by_id"]).to eq(first["marked_ready_by_id"])
      expect(second["notes"]).to eq(first["notes"])
    end

    it "clears approval notes when filing is downgraded back to draft" do
      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "Reviewed and approved by ops" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("filing", "notes")).to eq("Reviewed and approved by ops")

      employee.update_columns(ssn_encrypted: nil)
      post "/api/v1/admin/reports/w2_gu_preflight", params: { year: 2025 }
      expect(response).to have_http_status(:ok)

      filing = response.parsed_body["filing"]
      expect(filing["status"]).to eq("draft")
      expect(filing["notes"]).to be_nil
      expect(filing["marked_ready_at"]).to be_nil
      expect(filing["marked_ready_by_id"]).to be_nil
    end

    it "allows explicit note clearing when marking filing ready" do
      filing = W2FilingReadiness.find_by!(company_id: company.id, year: 2025)
      filing.update!(status: "preflight_passed", notes: "stale note")

      post "/api/v1/admin/reports/w2_gu_mark_ready", params: { year: 2025, notes: "" }
      expect(response).to have_http_status(:ok)

      updated = response.parsed_body["filing"]
      expect(updated["status"]).to eq("filing_ready")
      expect(updated["notes"]).to be_nil
    end
  end

  describe "GET /api/v1/admin/reports/tax_summary" do
    it "includes Step 4(c) in income tax and discloses its Cornerstone-only scope" do
      run = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 5, 16))
      create(:payroll_item, company: company, employee: employee, pay_period: run,
        gross_pay: 1000, withholding_tax: 120.11, additional_withholding: 50.22,
        social_security_tax: 62, employer_social_security_tax: 62, medicare_tax: 14.5, employer_medicare_tax: 14.5)
      create_locked_historical_paycheck(employee: employee, suffix: "tax-scope", pay_date: Date.new(2026, 2, 13))

      params = { year: 2026 }
      get "/api/v1/admin/reports/tax_summary", params: params
      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      totals = report.fetch("totals")
      expect(totals).to include(
        "gross_wages" => 1000.0, "withholding_tax" => 170.33, "total_employment_taxes" => 323.33,
        "base_withholding_tax" => 120.11, "additional_withholding" => 50.22
      )
      scope = report.dig("source", "statement")
      expect(scope).to eq("Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax and $500.00 in gross wages.")

      get "/api/v1/admin/reports/tax_summary_csv", params: params
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body)
      expect(csv.map(&:first)).to eq([
        "Tax Summary Report", "Client", "Description", "Reporting Basis", "Period", "Period Start", "Period End",
        "Pay Periods Included", "Employee Count", nil, "Category", "Gross Wages", "Guam income tax",
        "Social Security (Employee)", "Social Security (Employer)", "Medicare (Employee)", "Medicare (Employer)",
        "Total Employment Taxes", nil, "Payroll Field Reconciliation", "Field",
        "Payroll Source", "Base Guam income tax", "Additional Guam income tax (W-4 4c)"
      ])
      expect(csv[10]).to eq([ "Category", "Amount" ])
      expect(csv[20]).to eq([ "Field", "Tax Treatment", "Category", "Paid By", "Employees", "Amount" ])
      expect(csv[12]).to eq([ "Guam income tax", "170.33" ])
      expect(csv.last(3)).to eq([ [ "Payroll Source", scope ], [ "Base Guam income tax", "120.11" ], [ "Additional Guam income tax (W-4 4c)", "50.22" ] ])

      get "/api/v1/admin/reports/tax_summary_pdf", params: params
      expect(response).to have_http_status(:ok)
      pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
      expect(pdf).to match(/Guam income tax \$170\.33.*Total Employment Taxes.*Payroll Source — #{Regexp.escape(scope)}.*Base Guam income tax \$120\.11.*Additional Guam income tax \(W-4 4c\) \$50\.22/)

      get "/api/v1/admin/reports/tax_summary_xlsx", params: params
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      rows = workbook.sheet("Summary").to_a
      expect(rows.map(&:first)).to eq([
        "Category", "Gross wages", "Guam income tax", "Social security employee", "Social security employer",
        "Medicare employee", "Medicare employer", "Total employment taxes", "Payroll Source",
        "Base Guam income tax", "Additional Guam income tax (W-4 4c)"
      ])
      expect(rows[2]).to eq([ "Guam income tax", 170.33 ])
      expect(rows.last(3)).to eq([ [ "Payroll Source", scope ], [ "Base Guam income tax", 120.11 ], [ "Additional Guam income tax (W-4 4c)", 50.22 ] ])

      get "/api/v1/admin/reports/tax_summary", params: { year: 2026, quarter: 1 }
      expect(response.parsed_body.dig("report", "totals", "withholding_tax")).to eq(0)
      expect(response.parsed_body.dig("report", "source", "statement")).to eq(report.dig("source", "statement"))

      get "/api/v1/admin/reports/tax_summary", params: { year: 2026, quarter: 2 }
      expect(response.parsed_body.dig("report", "source", "statement")).to be_nil
    end

    it "uses dedicated employer tax fields in totals" do
      pay_period = create(:pay_period, company: company, status: "committed", pay_date: Date.new(2026, 2, 13))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 1000.00,
        withholding_tax: 100.00,
        social_security_tax: 62.00,
        employer_social_security_tax: 62.00,
        medicare_tax: 23.00,
        employer_medicare_tax: 14.50
      )

      get "/api/v1/admin/reports/tax_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok)
      totals = response.parsed_body.dig("report", "totals")
      expect(totals["social_security_employer"].to_f).to eq(62.0)
      expect(totals["medicare_employer"].to_f).to eq(14.5)
      expect(totals["total_employment_taxes"].to_f).to eq(261.5)
    end

    it "serves dedicated employer-liability preview and export files" do
      pay_period = create(:pay_period, company: company, status: "committed", pay_date: Date.new(2026, 2, 13))
      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        gross_pay: 1000.00,
        withholding_tax: 120.11,
        additional_withholding: 50.22,
        social_security_tax: 62.00,
        employer_social_security_tax: 62.00,
        medicare_tax: 14.50,
        employer_medicare_tax: 14.50
      )

      create_locked_historical_paycheck(employee: nil, suffix: "prior-tax-scope",
        pay_date: Date.new(2026, 2, 13), source_system: "prior_provider", gross_pay: 350)

      get "/api/v1/admin/reports/employer_liability", params: { year: 2026, quarter: 1 }
      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      expect(report.fetch("type")).to eq("employer_liability")
      scope = report.dig("source", "statement")
      expect(scope).to eq("Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax and $350.00 in gross wages.")
      totals = report.fetch("totals")
      expect(totals.fetch("withholding_tax")).to eq(170.33)
      employer_total = totals.fetch("social_security_employer").to_d + totals.fetch("medicare_employer").to_d

      {
        "employer_liability_csv" => [ "text/csv", ".csv" ],
        "employer_liability_pdf" => [ "application/pdf", ".pdf" ],
        "employer_liability_xlsx" => [ "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", ".xlsx" ]
      }.each do |action, (content_type, extension)|
        get "/api/v1/admin/reports/#{action}", params: { year: 2026, quarter: 1 }

        expect(response).to have_http_status(:ok)
        expect(response.content_type).to include(content_type)
        expect(response.headers["Content-Disposition"]).to include("employer_tax_liability_2026_q1#{extension}")
        case extension
        when ".csv"
          expect(CSV.parse(response.body)).to eq([
            [ "Category", "Amount" ],
            [ "Gross Wages", "1000.0" ],
            [ "Employer Social Security", "62.0" ],
            [ "Employer Medicare", "14.5" ],
            [ "Total Employer Tax Liability", employer_total.to_s ],
            [ scope, nil ]
          ])
        when ".pdf"
          pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
          expect(pdf).to include(scope, "Total Employer Tax Liability #{format('%.2f', employer_total)}")
        when ".xlsx"
          rows = Roo::Excelx.new(StringIO.new(response.body)).sheet("Employer Liability").to_a
          expect(rows.fetch(4)).to eq([ "Total Employer Tax Liability", employer_total.to_f ])
          expect(rows.last).to eq([ scope, nil ])
        end
      end
    end
  end

  describe "custom earning and deduction report visibility" do
    let!(:pay_period) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 14),
        pay_date: Date.new(2026, 4, 18))
    end

    before do
      EmployeeYtdTotal.create!(
        employee: employee,
        year: 2026,
        gross_pay: 1_250.00,
        withholding_tax: 100.00,
        social_security_tax: 77.50,
        medicare_tax: 18.13,
        retirement: 40.00,
        net_pay: 974.37)

      create(:payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        hours_worked: 70,
        overtime_hours: 4,
        bonus: 100,
        gross_pay: 1_250.00,
        net_pay: 974.37,
        withholding_tax: 100.00,
        social_security_tax: 77.50,
        medicare_tax: 18.13,
        retirement_payment: 40.00,
        employer_social_security_tax: 77.50,
        employer_medicare_tax: 18.13,
        employer_retirement_match: 40.00,
        employer_roth_retirement_match: 10.00,
        loan_deduction: 25.00,
        loan_payment: 75.00,
        total_deductions: 275.63,
        custom_earnings: [ { "label" => "Certification Pay", "amount" => 50.00 } ],
        custom_deductions: [ { "label" => "Cash Advance", "amount" => 40.00 } ])
    end

    it "surfaces custom totals in YTD summary reports" do
      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      employee_row = report.fetch("employees").find { |row| row.fetch("employee_id") == employee.id }

      expect(employee_row.fetch("custom_earnings_total").to_f).to eq(50.00)
      expect(employee_row).to include(
        "total_hours" => 74.0,
        "worked_hours" => 70.0,
        "combined_hours" => 74.0,
        "total_overtime_hours" => 4.0,
        "bonus" => 100.0,
        "straight_loan_deductions" => 25.0,
        "installment_loan_payments" => 50.0,
        "employer_social_security_tax" => 77.5,
        "employer_medicare_tax" => 18.13,
        "other_employer_taxes" => 0.0,
        "employer_taxes_total" => 95.63,
        "employer_traditional_401k_match" => 40.0,
        "employer_roth_401k_match" => 10.0,
        "other_employer_contributions" => 0.0,
        "employer_contributions" => 50.0,
        "employer_taxes_and_contributions_total" => 145.63,
        "employer_payroll_cost" => 1_395.63
      )
      expect(employee_row.fetch("custom_deductions_total").to_f).to eq(40.00)
      expect(employee_row.fetch("total_deductions").to_f).to eq(275.63)
      expect(report.dig("company_totals", "custom_earnings_total").to_f).to eq(50.00)
      expect(report.dig("company_totals", "custom_deductions_total").to_f).to eq(40.00)
      expect(report.fetch("company_totals")).to include(
        "total_hours" => 74.0,
        "worked_hours" => 70.0,
        "combined_hours" => 74.0,
        "total_overtime_hours" => 4.0,
        "bonus" => 100.0,
        "straight_loan_deductions" => 25.0,
        "installment_loan_payments" => 50.0,
        "employer_social_security_tax" => 77.5,
        "employer_medicare_tax" => 18.13,
        "employer_taxes_total" => 95.63,
        "employer_traditional_401k_match" => 40.0,
        "employer_roth_401k_match" => 10.0,
        "other_employer_contributions" => 0.0,
        "employer_contributions" => 50.0,
        "employer_taxes_and_contributions_total" => 145.63,
        "employer_payroll_cost" => 1_395.63
      )
    end

    it "includes an explicitly labeled installment payroll adjustment in the loan subtotal once" do
      employee.payroll_items.first.update!(
        payroll_adjustments: [ { "label" => "Loan - Installment", "treatment" => "post_tax_deduction", "amount" => "250.00" } ]
      )

      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      row = report.fetch("employees").find { |entry| entry.fetch("employee_id") == employee.id }
      expect(row.fetch("straight_loan_deductions").to_f).to eq(25.0)
      expect(row.fetch("installment_loan_payments").to_f).to eq(300.0)
      expect(report.dig("company_totals", "installment_loan_payments").to_f).to eq(300.0)
    end

    it "includes saved bonus and 401(k) fields in their YTD categories without adding deduction mirrors twice" do
      item = employee.payroll_items.first
      bonus_field = PayrollFieldDefinition.create!(
        company: company, name: "Shift Bonus", kind: "addition", tax_treatment: "taxable_addition", category: "other"
      )
      retirement_field = PayrollFieldDefinition.create!(
        company: company, name: "401(k) Pre-Tax", kind: "deduction", tax_treatment: "pre_tax_deduction",
        category: "retirement", reporting_group: "401k_pre_tax"
      )
      item.payroll_item_field_entries.create!(
        payroll_field_definition: bonus_field, label: bonus_field.name, kind: bonus_field.kind,
        tax_treatment: bonus_field.tax_treatment, category: bonus_field.category, amount: 12.50, source: "manual"
      )
      item.payroll_item_field_entries.create!(
        payroll_field_definition: retirement_field, label: retirement_field.name, kind: retirement_field.kind,
        tax_treatment: retirement_field.tax_treatment, category: retirement_field.category,
        reporting_group: retirement_field.reporting_group, amount: 25.00, source: "manual", employee_paid: true
      )
      retirement_type = DeductionType.create!(
        company: company, name: "Payroll Field: #{retirement_field.name}", category: "pre_tax", sub_category: "retirement",
        reporting_group: "401k_pre_tax"
      )
      item.payroll_item_deductions.create!(
        deduction_type: retirement_type, label: retirement_field.name, category: "pre_tax",
        reporting_group: "401k_pre_tax", amount: 25.00
      )

      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      [ report.fetch("employees").find { |row| row.fetch("employee_id") == employee.id }, report.fetch("company_totals") ].each do |totals|
        expect(totals.fetch("bonus").to_d).to eq(BigDecimal("112.50"))
        expect(totals.fetch("retirement").to_d).to eq(BigDecimal("65.00"))
      end
      expect(report.dig("payroll_fields", "treatment_totals", "taxable_addition").to_d).to eq(BigDecimal("12.50"))
      expect(report.dig("payroll_fields", "treatment_totals", "pre_tax_deduction").to_d).to eq(BigDecimal("25.00"))
    end

    it "surfaces custom totals in employee pay history reports" do
      get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, year: 2026 }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")

      expect(report.dig("history", 0, "payroll_item_id")).to eq(employee.payroll_items.first.id)
      expect(report.dig("history", 0, "custom_earnings_total").to_f).to eq(50.00)
      expect(report.dig("history", 0, "custom_deductions_total").to_f).to eq(40.00)
      expect(report.dig("ytd", "custom_earnings_total").to_f).to eq(50.00)
      expect(report.dig("ytd", "custom_deductions_total").to_f).to eq(40.00)
      expect(report.dig("ytd", "total_deductions").to_f).to eq(275.63)
    end

    it "returns saved hours and distinguishes printed checks from delivery evidence" do
      item = employee.payroll_items.first
      item.update!(hours_worked: 40.5, overtime_hours: 0, holiday_hours: 2, pto_hours: 4,
        check_number: "HOURS-100", check_printed_at: Time.current)
      get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, year: 2026 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("report", "history", 0)).to include(
        "hours_worked" => 40.5, "overtime_hours" => 0.0, "holiday_hours" => 2.0,
        "pto_hours" => 4.0, "total_hours" => 46.5, "hours_basis" => "saved_payroll_item",
        "payment_evidence" => include("status" => "printed")
      )
    end

    it "reports the recorded payment method for a direct-deposit paycheck" do
      employee.payroll_items.first.update!(payment_delivery_method: "direct_deposit", check_number: nil)

      get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, year: 2026 }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("report", "history", 0)).to include(
        "payment_delivery_method" => "direct_deposit",
        "check_number" => nil
      )
    end
  end

  describe "locked QuickBooks payroll visibility" do
    let!(:native_period) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 5, 1),
        end_date: Date.new(2026, 5, 14),
        pay_date: Date.new(2026, 5, 16))
    end
    let!(:native_item) do
      create(:payroll_item,
        pay_period: native_period,
        employee: employee,
        company: company,
        gross_pay: 1_000,
        withholding_tax: 100,
        social_security_tax: 62,
        medicare_tax: 14.5,
        total_deductions: 176.5,
        net_pay: 823.5)
    end

    it "lists pay history by the date each row shows, the check's own date when it has one" do
      later_run = create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 5, 15), end_date: Date.new(2026, 5, 28), pay_date: Date.new(2026, 5, 30))
      # Paid by a check dated before the earlier run's pay date.
      early_check = create(:payroll_item, pay_period: later_run, employee: employee, company: company,
        gross_pay: 500, net_pay: 400, check_date: Date.new(2026, 5, 12))

      get "/api/v1/admin/reports/employee_pay_history", params: { year: 2026, employee_id: employee.id }
      history = response.parsed_body.dig("report", "history").select { |row| row["record_type"] == "native" }
      expect(history.map { |row| [ row["payroll_item_id"], row["pay_date"] ] })
        .to eq([ [ native_item.id, "2026-05-16" ], [ early_check.id, "2026-05-12" ] ])
    end

    it "reconciles withholding and combined hours across native and imported pay history and exports" do
      native_item.update!(withholding_tax: 120.11, additional_withholding: 50.22,
        hours_worked: 30.11, overtime_hours: 5.22, holiday_hours: 1.33, pto_hours: 2.44)
      _batch, _period, paycheck = create_locked_historical_paycheck(
        employee: employee, suffix: "history-fit", pay_date: Date.new(2026, 4, 18),
        hours_breakdown: [ { "label" => "Hourly", "amount" => "30" }, { "label" => "Overtime (1.5x)", "amount" => "10" } ]
      )
      HistoricalPaycheckAdjustment.create!(
        company: company, historical_paycheck: paycheck, created_by: admin_user,
        kind: "correction", effective_pay_date: paycheck.pay_date,
        filing_year: 2026, filing_quarter: 2, reason: "Reverse duplicate hours and withholding",
        idempotency_key: "test-pay-history-correction-#{company.id}",
        hours_total: -1, federal_income_tax: -10, employee_taxes: -10, net_pay: 10,
        employee_tax_breakdown: [ { "label" => "Federal Income Tax", "amount" => "-10" } ]
      )

      params = { year: 2026, employee_id: employee.id }
      get "/api/v1/admin/reports/employee_pay_history", params: params
      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      history = report.fetch("history")
      # Each row splits income tax and W-4 4c as the pay stub does.
      withholding = history.pluck("total_income_tax_withheld")
      hours = history.pluck("total_hours")
      expect(history.pluck("withholding_tax")).to eq([ 120.11, 90.0, -10.0 ])
      expect(history.pluck("additional_withholding")).to eq([ 50.22, 0.0, 0.0 ])
      expect(withholding).to eq([ 170.33, 90.0, -10.0 ])
      expect(hours).to eq([ 39.1, 40.0, -1.0 ])
      expect(history.pluck("hours_worked")).to eq([ 30.11, 30.0, nil ])
      expect(report.dig("summary", "withholding_tax").to_d).to eq(withholding.sum(&:to_d))
      expect(report.dig("summary", "base_withholding_tax").to_d).to eq(200.11.to_d)
      expect(report.dig("summary", "additional_withholding").to_d).to eq(50.22.to_d)
      expect(history.pluck("overtime_hours")).to eq([ 5.22, 10.0, nil ])
      expect(report.dig("summary", "worked_hours")).to eq(60.11)
      expect(report.dig("summary", "total_hours")).to eq(report.dig("summary", "combined_hours"))
      expect(report.dig("summary", "combined_hours").to_d).to eq(hours.sum(&:to_d))

      get "/api/v1/admin/reports/employee_pay_history_csv", params: params
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body, headers: true)
      expect(csv.headers).to eq([
        "Source", "Record Type", "Pay Date", "Period", "Regular Hours", "Overtime Hours", "Holiday Hours", "PTO Hours",
        "Reported Tips", "Tips Paid Out", "Bonus", "Custom Earnings", "Custom Deductions", "Gross Pay",
        "Guam income tax", "Additional Guam income tax (W-4 4c)", "Guam income tax withheld", "SS Tax", "Medicare Tax",
        "Total Deductions", "Net Pay", "Check Number", "Payment method", "Combined Hours", "Basis"
      ])
      expect(csv["Guam income tax"].map(&:to_d)).to eq([ 120.11, 90, -10 ].map(&:to_d))
      expect(csv["Regular Hours"]).to eq([ "30.11", "30.0", nil ])
      expect(csv["Basis"]).to eq([ nil, "As imported, before 1 recorded adjustment", nil ])
      expect(csv["Guam income tax withheld"].map(&:to_d)).to eq(withholding.map(&:to_d))
      expect(csv["Combined Hours"].map(&:to_d)).to eq(hours.map(&:to_d))

      get "/api/v1/admin/reports/employee_pay_history_pdf", params: params
      expect(response).to have_http_status(:ok)
      pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
      expect(pdf).to include("Guam income tax withheld 250.33", "Guam income tax 200.11", "Combined Hours 78.1", "170.33", "39.1")

      get "/api/v1/admin/reports/employee_pay_history_xlsx", params: params
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      rows = workbook.sheet("Pay History").to_a
      expect(rows.drop(1).map { |row| row.fetch(rows.first.index("Guam income tax withheld")) }).to eq(withholding)
      expect(rows.drop(1).map { |row| row.fetch(rows.first.index("Combined Hours")) }).to eq(hours)
      summary_rows = workbook.sheet("Period Summary").to_a
      expect(summary_rows.map(&:first)).to eq([
        "Metric", "Basis", "Start Date", "End Date", "Payroll Count", "Gross Pay", "Custom Earnings",
        "Payroll Field Taxable Additions", "Payroll Field Non-Taxable Additions", "Payroll Field Pre-Tax Deductions",
        "Payroll Field Post-Tax Deductions", "Payroll Field Employer Contributions", "Guam income tax",
        "Additional Guam income tax (W-4 4c)", "Guam income tax withheld", "SS Tax", "Medicare Tax",
        "401(k)", "Roth 401(k)", "Tips", "Tips Paid Out", "Bonus", "Total Deductions", "Custom Deductions", "Net Pay", "Combined Hours"
      ])
      expect(summary_rows.to_h).to include("Guam income tax" => 200.11, "Additional Guam income tax (W-4 4c)" => 50.22,
        "Guam income tax withheld" => 250.33, "Combined Hours" => 78.1)
      expect(rows.first).to eq(csv.headers)
    end

    it "counts combined hours consistently across native and imported payroll in summary exports" do
      native_item.update!(hours_worked: 30.11, overtime_hours: 5.22, holiday_hours: 1.33, pto_hours: 2.44)
      create_locked_historical_paycheck(
        employee: employee, suffix: "combined-hours", pay_date: Date.new(2026, 4, 18),
        hours_breakdown: [ { "label" => "Hourly", "amount" => "30" }, { "label" => "Overtime (1.5x)", "amount" => "10" } ]
      )

      params = { year: 2026 }
      get "/api/v1/admin/reports/ytd_summary", params: params
      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      expect(report.fetch("company_totals")).to include("total_hours" => 79.1, "worked_hours" => 60.11, "combined_hours" => 79.1)
      expect(report.fetch("employees").sole).to include("total_hours" => 79.1, "worked_hours" => 60.11, "total_overtime_hours" => 15.22, "combined_hours" => 79.1)

      get "/api/v1/admin/reports/ytd_summary_csv", params: params
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body, headers: true)
      breakdown_headers = report.fetch("component_columns").map { |column| "Breakdown Already Included - #{column.fetch('label')}" }
      expect(csv.headers).to eq([
        "Last Name", "First Name", "Employee Name", "Type", "Status", "Regular Hours", "Total OT Hours", "Gross Pay",
        "Custom Earnings", "Payroll Field Taxable Additions", "Payroll Field Non-Taxable Additions",
        "Payroll Field Pre-Tax Deductions", "Payroll Field Post-Tax Deductions", "Payroll Field Employer Contributions",
        "Tips", "Tips Paid Out", "Bonus (Included in Gross)", "Straight Loan (One-Time)", "Other Native Loans (Named/Recurring)",
        "Loan repayments (imported)", "Health Insurance (Native Fields + Historical Source)",
        "401(k) after-tax (imported as pre-tax)", "Employer Social Security", "Employer Medicare",
        "Other Employer Taxes", "Employer Taxes Total", "Employer Traditional 401(k) Match", "Employer Roth 401(k) Match",
        "Other Employer Contributions", "Employer Contributions", "Employer Taxes and Contributions Total", "Employer Payroll Cost",
        "Guam income tax withheld", "SS Tax", "Medicare Tax", "401(k)", "Roth 401(k)", "Total Deductions", "Custom Deductions", "Net Pay",
        "Non-Taxable Additions (Total)", *breakdown_headers, "Combined Hours"
      ])
      expect(csv["Regular Hours"]).to eq([ "60.11" ])
      expect(csv["Combined Hours"]).to eq([ "79.1" ])

      get "/api/v1/admin/reports/ytd_summary_pdf", params: params
      expect(response).to have_http_status(:ok)
      pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
      expect(pdf).to include("Regular hours 60.11", "Combined hours 79.10")
      expect(pdf).not_to include("Total hours")

      get "/api/v1/admin/reports/ytd_summary_xlsx", params: params
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      expect(workbook.sheet("Company Totals").to_a.to_h).to include("Regular hours" => 60.11, "Combined hours" => 79.1)
      expect(workbook.sheet("Company Totals").to_a.to_h.keys).not_to include("Total hours", "Worked hours")
      expect(workbook.sheet("Payroll Summary").row(1)).to eq(csv.headers)
    end

    it "flags an employee and pay date present in both sources without silently dropping either paycheck" do
      create_locked_historical_paycheck(
        employee: employee, suffix: "overlap", pay_date: native_period.pay_date,
        gross_pay: 250, net_pay: 200
      )

      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      expect(report.dig("source_summary", "source_overlap", "employee_pay_date_count")).to eq(1)
      expect(report.dig("company_totals", "gross_pay")).to eq(1_250.0)
    end

    it "keeps a selected payroll run isolated when another source has the same pay date" do
      _batch, historical_period, = create_locked_historical_paycheck(
        employee: employee, suffix: "same-date-selection", pay_date: native_period.pay_date,
        gross_pay: 250, net_pay: 200
      )

      get "/api/v1/admin/reports/ytd_summary", params: {
        start_date: native_period.pay_date.to_s, end_date: native_period.pay_date.to_s,
        pay_run_key: "native:#{native_period.id}"
      }

      expect(response).to have_http_status(:ok), response.body
      native_report = response.parsed_body.fetch("report")
      expect(native_report.dig("company_totals", "gross_pay")).to eq(1_000.0)
      expect(native_report.fetch("included_payroll_runs").pluck("key")).to eq([ "native:#{native_period.id}" ])

      imported_params = {
        start_date: native_period.pay_date.to_s, end_date: native_period.pay_date.to_s,
        pay_run_key: "imported:#{historical_period.id}"
      }
      get "/api/v1/admin/reports/ytd_summary", params: imported_params

      expect(response).to have_http_status(:ok), response.body
      imported_report = response.parsed_body.fetch("report")
      expect(imported_report.dig("company_totals", "gross_pay")).to eq(250.0)
      expect(imported_report.fetch("included_payroll_runs").pluck("key")).to eq([ "imported:#{historical_period.id}" ])

      get "/api/v1/admin/reports/ytd_summary_csv", params: imported_params
      expect(response).to have_http_status(:ok), response.body
      expect(CSV.parse(response.body, headers: true).first.fetch("Gross Pay").to_f).to eq(250.0)
    end

    it "rejects a summary pay-run key outside the selected company" do
      other_period = create(:pay_period, :committed, company: create(:company), pay_date: native_period.pay_date)

      get "/api/v1/admin/reports/ytd_summary", params: {
        start_date: native_period.pay_date.to_s, end_date: native_period.pay_date.to_s,
        pay_run_key: "native:#{other_period.id}"
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Pay run not found")
    end

    it "reconciles source overtime and labeled deductions without guessing their classification" do
      native_item.update!(overtime_hours: 2.3)
      PayrollItemFieldEntry.create!(
        payroll_item: native_item, label: "Health Insurance", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "insurance", source: "manual",
        employee_paid: true, employer_paid: false, amount: 18.12
      )
      _batch, _period, historical_paycheck = create_locked_historical_paycheck(
        employee: employee, suffix: "components", pay_date: Date.new(2026, 4, 18),
        hours_breakdown: [ { "label" => "Regular", "amount" => "40" }, { "label" => "OT", "amount" => "10.10" } ],
        pretax_deduction_breakdown: [ { "label" => "401(k) After Tax", "amount" => "15.45" } ],
        after_tax_deduction_breakdown: [
          { "label" => "Health Insurance", "amount" => "29.99" },
          { "label" => "Loan (Worker)", "amount" => "60.06" }
        ]
      )
      HistoricalPaycheckAdjustment.create!(
        company: company, historical_paycheck: historical_paycheck, created_by: admin_user,
        kind: "correction", effective_pay_date: historical_paycheck.pay_date,
        filing_year: 2026, filing_quarter: 2, reason: "Correct health deduction",
        idempotency_key: "reports-component-adjustment-#{company.id}",
        after_tax_deductions: 5, net_pay: -5,
        after_tax_deduction_breakdown: [ { "label" => "Health Insurance", "amount" => "5.00" } ]
      )
      create_locked_historical_paycheck(
        employee: nil, suffix: "unlinked-components", pay_date: Date.new(2026, 4, 18),
        hours_breakdown: [ { "label" => "OT", "amount" => "99" } ],
        after_tax_deduction_breakdown: [ { "label" => "Loan", "amount" => "999" } ]
      )

      get "/api/v1/admin/reports/ytd_summary", params: { start_date: "2026-01-01", end_date: "2026-05-31" }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      row = report.fetch("employees").find { |entry| entry.fetch("employee_id") == employee.id }
      [ row, report.fetch("company_totals") ].each do |totals|
        expect(totals.fetch("total_overtime_hours")).to eq(12.4)
        expect(totals.fetch("historical_loan_deductions_unclassified").to_f).to eq(60.06)
        expect(totals.fetch("health_insurance_deductions").to_f).to eq(53.11)
        expect(totals.fetch("source_labeled_after_tax_401k_in_pretax_bucket").to_f).to eq(15.45)
        expect(totals.fetch("straight_loan_deductions").to_f).to eq(0)
        expect(totals.fetch("installment_loan_payments").to_f).to eq(0)
      end
      expect(report.dig("historical_deductions", "classification_note")).to include("pre-tax bucket")
      columns = report.fetch("component_columns")
      expect(columns.map { |column| column.fetch("label") }).to include(
        "QuickBooks source - Health Insurance (Post tax deduction; QuickBooks source)",
        "QuickBooks source - 401(k) After Tax (Pre tax deduction; QuickBooks source)"
      )
      expect(columns.find { |column| column.fetch("key") == "historical:quickbooks:post_tax_deduction:Health Insurance" }.fetch("source_group")).to eq("quickbooks_history")
      expect(columns.find { |column| column.fetch("key") == "historical:historical_adjustment:post_tax_deduction:Health Insurance" }.fetch("source_group")).to eq("historical_adjustment")
      expect(row.fetch("component_values").fetch("historical:quickbooks:post_tax_deduction:Health Insurance").to_f).to eq(29.99)
      expect(row.fetch("component_values").fetch("historical:historical_adjustment:post_tax_deduction:Health Insurance").to_f).to eq(5)
      expect(report.dig("source_summary", "quickbooks", "excluded_unlinked_paycheck_count")).to eq(1)

      get "/api/v1/admin/reports/ytd_summary_csv", params: { start_date: "2026-01-01", end_date: "2026-05-31" }
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body, headers: true)
      expect(csv.headers).to include("Loan repayments (imported)", "Health Insurance (Native Fields + Historical Source)", "401(k) after-tax (imported as pre-tax)")
      expect(csv.first.fetch("Total OT Hours").to_f).to eq(12.4)
      expect(csv.first.fetch("Loan repayments (imported)").to_f).to eq(60.06)
    end

    it "combines linked snapshots with committed payroll and discloses excluded rows" do
      _batch, historical_period, historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "linked",
        pay_date: Date.new(2026, 4, 18)
      )
      create_locked_historical_paycheck(
        employee: nil,
        suffix: "unlinked",
        pay_date: Date.new(2026, 4, 18),
        gross_pay: 250,
        net_pay: 180
      )
      _opening_batch, _opening_period, opening_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "opening",
        pay_date: Date.new(2026, 4, 1),
        period_type: "opening_summary",
        gross_pay: 200,
        net_pay: 120
      )
      adjustment = HistoricalPaycheckAdjustment.create!(
        company: company,
        historical_paycheck: historical_paycheck,
        created_by: admin_user,
        kind: "correction",
        effective_pay_date: historical_paycheck.pay_date,
        filing_year: historical_paycheck.pay_date.year,
        filing_quarter: ((historical_paycheck.pay_date.month - 1) / 3) + 1,
        reason: "Correct retained source evidence",
        idempotency_key: "reports-adjustment-#{company.id}",
        gross_pay: 100,
        adjusted_gross: 100,
        employee_taxes: 10,
        federal_income_tax: 10,
        employee_tax_breakdown: [ { "label" => "Historical correction", "amount" => "10.0" } ],
        net_pay: 90,
        total_payroll_cost: 100
      )

      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      employee_row = report.fetch("employees").find { |row| row.fetch("employee_id") == employee.id }
      expect(employee_row).to include(
        "payroll_count" => 2,
        "imported_payroll_count" => 1,
        "imported_opening_summary_count" => 1
      )
      expect(employee_row.fetch("gross_pay").to_f).to eq(1_800)
      expect(employee_row.fetch("net_pay").to_f).to eq(1_333.5)
      expect(employee_row.fetch("retirement").to_f).to eq(40)
      expect(employee_row.fetch("roth_retirement").to_f).to eq(20)
      expect(employee_row.fetch("tips").to_f).to eq(50)
      expect(employee_row.fetch("tips_paid_out").to_f).to eq(0)
      expect(report.dig("company_totals", "gross_pay").to_f).to eq(1_800)
      expect(report.dig("company_totals", "employee_count")).to eq(1)
      expect(report.dig("source_summary", "cornerstone")).to include("payroll_count" => 1, "paycheck_count" => 1)
      expect(report.dig("source_summary", "quickbooks")).to include(
        "payroll_count" => 1,
        "paycheck_count" => 1,
        "record_count" => 2,
        "opening_summary_count" => 1,
        "excluded_unlinked_paycheck_count" => 1,
        "excluded_unlinked_gross_pay" => 250.0,
        "excluded_unlinked_net_pay" => 180.0
      )
      expect(report.fetch("source_summary").fetch("adjustments")).to include(
        "count" => 1,
        "gross_pay_delta" => 100.0,
        "net_pay_delta" => 90.0
      )
      expect(report.dig("source_summary", "source_statement")).to include("not recalculated")

      get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, year: 2026 }

      expect(response).to have_http_status(:ok), response.body
      history_report = response.parsed_body.fetch("report")
      expect(history_report.fetch("history").map { |row| row.fetch("key") }).to eq([
        "native:#{native_item.id}",
        "imported:#{historical_paycheck.id}",
        "historical_adjustment:#{adjustment.id}",
        "imported:#{opening_paycheck.id}"
      ])
      adjustment_row = history_report.fetch("history").find { |row| row.fetch("historical_adjustment_id", nil) == adjustment.id }
      expect(adjustment_row).to include(
        "record_type" => "adjustment",
        "gross_pay" => 100.0,
        "net_pay" => 90.0,
        "reason" => "Correct retained source evidence",
        "capabilities" => { "view" => true, "edit" => false }
      )
      expect(adjustment_row.dig("source", "label")).to eq("Historical adjustment")
      imported_row = history_report.fetch("history").find { |row| row.fetch("historical_pay_period_id") == historical_period.id }
      expect(imported_row).to include(
        "record_type" => "imported",
        "payroll_item_id" => nil,
        "pay_period_id" => nil,
        "gross_pay" => 500.0,
        "capabilities" => { "view" => true, "edit" => false }
      )
      expect(imported_row.dig("source", "label")).to eq("QuickBooks import")
      expect(history_report.dig("summary", "gross_pay").to_f).to eq(1_800)
    end

    it "applies the history limit across both sources" do
      _batch, _historical_period, historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "latest",
        pay_date: Date.new(2026, 6, 1)
      )
      create_locked_historical_paycheck(
        employee: nil,
        suffix: "limit-unlinked",
        pay_date: Date.new(2026, 6, 2)
      )

      travel_to Time.zone.local(2026, 6, 15) do
        get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, limit: 1 }
      end

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      expect(report.fetch("history").map { |row| row.fetch("key") }).to eq([ "imported:#{historical_paycheck.id}" ])
      expect(report.dig("summary", "gross_pay").to_f).to eq(500)
      expect(report.dig("source_summary", "cornerstone", "paycheck_count")).to eq(0)
      expect(report.dig("source_summary", "quickbooks", "paycheck_count")).to eq(1)
      expect(report.dig("source_summary", "quickbooks", "excluded_unlinked_paycheck_count")).to eq(0)
    end

    it "returns older linked payroll when the employee workspace requests all history" do
      _batch, _historical_period, historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "older-workspace-history",
        pay_date: Date.new(2025, 12, 19)
      )

      travel_to Time.zone.local(2026, 9, 9) do
        get "/api/v1/admin/reports/employee_pay_history", params: { employee_id: employee.id, all_time: true }
      end

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      expect(report.fetch("history").map { |row| row.fetch("key") }).to include("imported:#{historical_paycheck.id}")
      expect(report.fetch("period")).to include(
        "all_time" => true,
        "custom" => false,
        "year" => nil,
        "label" => "All pay history"
      )
    end
  end

  describe "GET /api/v1/admin/reports/annual_payroll_summary" do
    before do
      period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 7, 3))
      create(:payroll_item, pay_period: period, employee: employee, company: company, gross_pay: 1_000, net_pay: 800)
      create_locked_historical_paycheck(
        employee: employee,
        suffix: "annual-2025",
        pay_date: Date.new(2025, 12, 19),
        gross_pay: 500,
        net_pay: 300
      )
    end

    it "returns a normal report with one row per available payroll year" do
      get "/api/v1/admin/reports/annual_payroll_summary"

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      expect(report.fetch("years").pluck("year")).to eq([ 2026, 2025 ])
      expect(report.dig("years", 0, "cornerstone_payroll_count")).to eq(1)
      expect(report.dig("years", 1, "quickbooks_payroll_count")).to eq(1)
      expect(report.dig("totals", "gross_pay").to_f).to eq(1_500.0)
      expect(report.fetch("source_statement")).to include("not recalculated")
    end

    it "exports the same year rows and overall total as CSV, PDF, and Excel" do
      get "/api/v1/admin/reports/annual_payroll_summary_csv"
      expect(response).to have_http_status(:ok)
      csv = CSV.parse(response.body)
      expect(csv.first).to include(
        "Year", "Gross pay", "Total payroll cost", "Excluded unlinked gross pay", "Excluded unlinked net pay"
      )
      expect(csv.map(&:first)).to include("2026", "2025", "All years")

      get "/api/v1/admin/reports/annual_payroll_summary_xlsx"
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      expect(workbook.sheets).to eq([ "Annual Totals", "Report Information" ])
      expect(workbook.sheet("Annual Totals").column(1)).to include(2026, 2025, "All years")

      get "/api/v1/admin/reports/annual_payroll_summary_pdf"
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("Annual Payroll Totals", "2026", "2025")
      expect(text).to include("Annual Pay Totals", "Employer Cost and Payroll Sources", "Report Information")
      expect(text).to include("All", "years")
    end

    it "says once in each file, in staff words, when a paycheck's employer amounts couldn't be confirmed" do
      unclear = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 7, 17))
      item = create(:payroll_item, pay_period: unclear, employee: employee, company: company, gross_pay: 1_000, net_pay: 800,
        employer_retirement_match: 25)
      match = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "retirement",
        name: "401(k) Employer Match", active: true)
      PayrollItemDeduction.create!(payroll_item: item, deduction_type: match, category: "employer_contribution",
        label: "401(k) Employer Match", amount: 25)
      note = "1 legacy paycheck has ambiguous employer contribution history: each possible copy is counted once. " \
        "Reconcile its components before relying on these totals."

      get "/api/v1/admin/reports/annual_payroll_summary_csv"
      expect(response).to have_http_status(:ok)
      expect(CSV.parse(response.body).flatten.count(note)).to eq(1)

      get "/api/v1/admin/reports/annual_payroll_summary_xlsx"
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      expect(workbook.sheets.flat_map { |sheet| workbook.sheet(sheet).to_a.flatten }.count(note)).to eq(1)

      get "/api/v1/admin/reports/annual_payroll_summary_pdf"
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
      expect(text.scan("ambiguous employer contribution history").length).to eq(1)
    end
  end

  describe "custom pay-date reporting periods and payroll field disclosure" do
    let!(:inside_period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 1), end_date: Date.new(2026, 5, 14), pay_date: Date.new(2026, 5, 16))
    end
    let!(:outside_period) do
      create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 16))
    end
    let!(:inside_item) do
      create(:payroll_item, pay_period: inside_period, employee: employee, company: company, gross_pay: 525, net_pay: 450, withholding_tax: 20)
    end

    before do
      create(:payroll_item, pay_period: outside_period, employee: employee, company: company, gross_pay: 9_999, net_pay: 9_000)
      PayrollItemFieldEntry.create!(
        payroll_item: inside_item,
        label: "Archived Shift Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        source: "manual",
        employee_paid: true,
        employer_paid: false,
        amount: 25
      )
    end

    it "summarizes only committed payrolls whose pay dates are in the exact range" do
      get "/api/v1/admin/reports/ytd_summary", params: { start_date: "2026-05-01", end_date: "2026-05-31" }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      expect(report.dig("period", "basis")).to eq("pay_date")
      expect(report.dig("period", "custom")).to be(true)
      expect(report.dig("company_totals", "gross_pay").to_f).to eq(525.0)
      expect(report.fetch("included_payroll_runs")).to contain_exactly(
        include(
          "key" => "native:#{inside_period.id}",
          "work_period_start" => "2026-05-01",
          "work_period_end" => "2026-05-14",
          "pay_date" => "2026-05-16"
        )
      )
      expect(report.dig("payroll_fields", "totals", 0, "label")).to eq("Archived Shift Bonus")
      expect(report.dig("payroll_fields", "totals", 0, "amount").to_f).to eq(25.0)
      expect(report.dig("payroll_fields", "entries", 0, "employee_name")).to eq(employee.full_name)
    end

    it "uses the same exact range and field snapshots for employee pay history" do
      get "/api/v1/admin/reports/employee_pay_history", params: {
        employee_id: employee.id,
        start_date: "2026-05-01",
        end_date: "2026-05-31"
      }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      expect(report.fetch("history").size).to eq(1)
      expect(report.dig("summary", "gross_pay").to_f).to eq(525.0)
      expect(report.dig("payroll_fields", "totals", 0, "label")).to eq("Archived Shift Bonus")
    end

    it "includes field reconciliation in a custom-range tax summary" do
      get "/api/v1/admin/reports/tax_summary", params: { start_date: "2026-05-01", end_date: "2026-05-31" }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      expect(report.dig("totals", "gross_wages").to_f).to eq(525.0)
      expect(report.dig("payroll_fields", "treatment_totals", "taxable_addition").to_f).to eq(25.0)
    end

    it "rejects incomplete or reversed custom ranges" do
      get "/api/v1/admin/reports/ytd_summary", params: { start_date: "2026-05-01" }
      expect(response).to have_http_status(:unprocessable_entity)

      get "/api/v1/admin/reports/ytd_summary", params: { start_date: "2026-06-01", end_date: "2026-05-01" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "returns 422 for malformed custom ranges across every tax summary format" do
      %w[tax_summary tax_summary_csv tax_summary_pdf tax_summary_xlsx].each do |action|
        get "/api/v1/admin/reports/#{action}", params: { start_date: "2026-05-01" }

        expect(response).to have_http_status(:unprocessable_entity), "expected #{action} to reject an incomplete range"
        expect(response.parsed_body.fetch("error")).to match(/start_date and end_date/)
      end
    end
  end

  describe "payroll summary $0-pay employee visibility" do
    let!(:summary_period) do
      create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 14), pay_date: Date.new(2026, 9, 18))
    end
    let!(:unpaid_employee) { create(:employee, company: company, department: department, first_name: "Unpaid", last_name: "Active") }
    let!(:zero_item_employee) { create(:employee, company: company, department: department, first_name: "Zero", last_name: "Item") }
    let!(:zero_net_employee) { create(:employee, company: company, department: department, first_name: "Zero", last_name: "Net") }
    let!(:inactive_employee) { create(:employee, company: company, department: department, first_name: "Unpaid", last_name: "Inactive", status: "inactive") }

    before do
      create(:payroll_item, company: company, employee: employee, pay_period: summary_period, gross_pay: BigDecimal("100.00"), net_pay: BigDecimal("80.00"))
      zero_item = create(:payroll_item, company: company, employee: zero_item_employee, pay_period: summary_period, hours_worked: 0, gross_pay: BigDecimal("0.00"), net_pay: BigDecimal("0.00"))
      zero_item.payroll_item_field_entries.create!(
        label: "Employer-only benefit", kind: "employer_contribution", tax_treatment: "employer_contribution",
        category: "benefit", source: "manual", employee_paid: false, employer_paid: true,
        amount: BigDecimal("15.00")
      )
      create(:payroll_item, company: company, employee: zero_net_employee, pay_period: summary_period, gross_pay: BigDecimal("50.00"), total_deductions: BigDecimal("50.00"), net_pay: BigDecimal("0.00"))
    end

    it "defaults to all employees and excludes only active $0-pay rows when requested" do
      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026 }
      expect(response).to have_http_status(:ok)
      default_report = response.parsed_body.fetch("report")
      expect(default_report.fetch("employees").map { |row| row.fetch("employee_id") }).to contain_exactly(
        employee.id, unpaid_employee.id, zero_item_employee.id, zero_net_employee.id, inactive_employee.id
      )
      expect(default_report.dig("employee_visibility", "active_zero_pay_count")).to eq(2)
      zero_item_row = default_report.fetch("employees").find { |row| row.fetch("employee_id") == zero_item_employee.id }
      expect(zero_item_row).to include(
        "other_employer_contributions" => 15.0,
        "employer_contributions" => 15.0,
        "employer_taxes_and_contributions_total" => 15.0,
        "employer_payroll_cost" => 15.0
      )

      get "/api/v1/admin/reports/ytd_summary", params: { year: 2026, include_zero_pay: false }
      expect(response).to have_http_status(:ok)
      filtered_report = response.parsed_body.fetch("report")
      expect(filtered_report.fetch("employees").map { |row| row.fetch("employee_id") }).to contain_exactly(
        employee.id, zero_net_employee.id, inactive_employee.id
      )
      expect(filtered_report.fetch("employee_visibility")).to include(
        "include_zero_pay" => false, "active_zero_pay_count" => 2, "displayed_count" => 3
      )
      expect(filtered_report.dig("company_totals", "gross_pay")).to eq(default_report.dig("company_totals", "gross_pay"))
      expect(filtered_report.dig("company_totals", "net_pay")).to eq(default_report.dig("company_totals", "net_pay"))
      expect(filtered_report.dig("payroll_fields", "totals", 0, "amount").to_d).to eq(BigDecimal("15.00"))
      expect(filtered_report.dig("payroll_fields", "entries")).to be_empty
    end

    it "applies the selection to CSV, Excel, and PDF exports" do
      params = { year: 2026, include_zero_pay: false }

      get "/api/v1/admin/reports/ytd_summary_csv", params: params
      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Content-Disposition")).to include("_exclude_zero_pay.csv")
      csv = CSV.parse(response.body, headers: true)
      expect(csv.headers).to include(
        "Employer Social Security",
        "Employer Medicare",
        "Employer Traditional 401(k) Match",
        "Employer Roth 401(k) Match",
        "Employer Contributions",
        "Employer Payroll Cost"
      )
      csv_names = csv.map { |row| row.fetch("Employee Name") }
      expect(csv_names).to include(employee.full_name, zero_net_employee.full_name, inactive_employee.full_name)
      expect(csv_names).not_to include(unpaid_employee.full_name, zero_item_employee.full_name)

      get "/api/v1/admin/reports/ytd_summary_xlsx", params: params
      expect(response).to have_http_status(:ok)
      workbook = Roo::Excelx.new(StringIO.new(response.body))
      expect(workbook.sheet("Payroll Summary").row(1)).to include(
        "Employer Social Security",
        "Employer Medicare",
        "Employer Traditional 401(k) Match",
        "Employer Roth 401(k) Match",
        "Employer Contributions",
        "Employer Payroll Cost"
      )
      names = workbook.sheet("Payroll Summary").column(3)
      expect(names).to include(employee.full_name, zero_net_employee.full_name, inactive_employee.full_name)
      expect(names).not_to include(unpaid_employee.full_name, zero_item_employee.full_name)
      expect(workbook.sheet("Report Info").to_a).to include([ "Active $0-pay employees", "Excluded" ])
      expect(workbook.sheet("Payroll Field Activity").to_a.flatten).not_to include(zero_item_employee.full_name)
      expect(workbook.sheet("Payroll Field Totals").to_a.flatten.any? { |value| value.to_s.to_d == BigDecimal("15.00") }).to be(true)

      get "/api/v1/admin/reports/ytd_summary_pdf", params: params
      expect(response).to have_http_status(:ok)
      pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(pdf_text).to include(employee.full_name, zero_net_employee.full_name)
      expect(pdf_text).to include("Employer Social", "Security", "Medicare")
      expect(pdf_text).to include("Employer Traditional 401(k)")
      expect(pdf_text).to match(/Employer Roth 401\(k\) +Other Employer[^\n]*\n[^\n]*\bMatch +Contributions/)
      expect(pdf_text).not_to include(unpaid_employee.full_name, zero_item_employee.full_name)
      expect(pdf_text).to include("Non taxable additions total", "Employer taxes total")
      expect(pdf_text).not_to include("non_taxable_additions_total", "employer_taxes_total")
    end
  end

  # ─── CPR-70: Payroll Register CSV Export ────────────────────────────────────

  describe "uncommitted report download marking" do
    let!(:preview_period) { create(:pay_period, company: company, status: "calculated") }
    before { create(:payroll_item, pay_period: preview_period, employee: employee) }

    %w[calculated approved committed].each do |status|
      it "marks PDF, CSV and spreadsheet reports only for #{status} payroll" do
        preview_period.update_columns(status: status)
        get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: preview_period.id }
        expect(response).to have_http_status(:ok)
        expect(response.body.include?(PayrollReportPreview::LABEL)).to eq(status != "committed")
        %w[payroll_register_pdf payroll_summary_by_employee_pdf deductions_contributions_pdf paycheck_history_pdf retirement_plans_pdf transmittal_log_pdf full_print_package_pdf].each do |endpoint|
          get "/api/v1/admin/reports/#{endpoint}", params: { pay_period_id: preview_period.id }
          expect(response).to have_http_status(:ok), "#{endpoint}: #{response.status}"
          pages = PDF::Reader.new(StringIO.new(response.body)).pages
          pages.each { |page| expect(page.text.include?(PayrollReportPreview::LABEL)).to eq(status != "committed"), endpoint }
        end
        get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: preview_period.id }
        expect(response).to have_http_status(:ok)
        Zip::File.open_buffer(response.body) do |zip|
          xml = zip.entries.select { |entry| entry.name.end_with?(".xml") }.map { |entry| entry.get_input_stream.read }.join
          expect(xml.include?(PayrollReportPreview::LABEL)).to eq(status != "committed")
        end
      end
    end
  end

  describe "GET /api/v1/admin/reports/payroll_register_csv" do
    let!(:pay_period) do
      create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 3, 1),
        end_date:   Date.new(2025, 3, 14),
        pay_date:   Date.new(2025, 3, 19))
    end

    before do
      create(:payroll_item,
        pay_period:          pay_period,
        employee:            employee,
        gross_pay:           2000.00,
        withholding_tax:     150.00,
        social_security_tax: 124.00,
        medicare_tax:        29.00,
        retirement_payment:  80.00,
        total_deductions:    383.00,
        net_pay:             1617.00)
    end

    it "returns 200 with CSV content-type" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/csv")
    end

    it "includes a Content-Disposition attachment header with .csv filename" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("attachment")
      expect(disposition).to include(".csv")
    end

    it "does not double-count mirrored payroll field employer contributions in JSON" do
      item = pay_period.payroll_items.first
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Employer Health",
        kind: "employer_contribution",
        tax_treatment: "employer_contribution",
        category: "insurance"
      )
      [ 45.0, 60.0 ].each_with_index do |amount, index|
        field_entry = item.payroll_item_field_entries.create!(
          payroll_field_definition: index.zero? ? field : nil,
          label: "Employer Health",
          kind: "employer_contribution",
          tax_treatment: "employer_contribution",
          category: "insurance",
          amount: amount,
          source: "manual",
          employee_paid: false,
          employer_paid: true
        )
        deduction_type = DeductionType.create!(
          company: company,
          name: "Payroll Field Employer Health #{index}",
          category: "employer_contribution",
          sub_category: "insurance"
        )
        deduction = item.payroll_item_deductions.create!(
          deduction_type: deduction_type,
          label: "Employer Health",
          category: "employer_contribution",
          amount: amount
        )
        PayrollComponentMirrors.record!(field_entry, deduction)
        field_entry.save!
      end

      get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: pay_period.id }

      row = response.parsed_body["report"]["employees"].first
      contribution_rows = row["employer_contributions_breakdown"].select { |entry| entry["label"] == "Employer Health" }
      expect(contribution_rows.map { |entry| entry["amount"].to_f }).to contain_exactly(45.0, 60.0)
      expect(contribution_rows).to all(include("deduction_type" => "Payroll Field"))
    end

    it "includes payroll field columns and amounts" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Rent Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent"
      )
      pay_period.payroll_items.first.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Rent Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount: 75.00,
        source: "manual"
      )

      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      first_line = response.body.lines.first
      expect(first_line).to include("Payroll Field - Rent Deduction (Post tax deduction; in deductions; field ##{field.id})")
      expect(response.body).to include("75.00")
    end

    it "includes CSV header row with expected columns" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      first_line = response.body.lines.first
      expect(first_line).to include("Employee Name")
      expect(first_line).to include("Gross Pay")
      expect(first_line).to include("Net Pay")
    end

    it "includes employee data row" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      expect(response.body).to include(employee.full_name)
      expect(response.body).to include("2000.00")
    end

    it "renders a locked imported payroll register from the typed pay-run key" do
      _batch, historical_period, historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "typed-register",
        pay_date: Date.new(2025, 2, 14)
      )

      get "/api/v1/admin/reports/payroll_register", params: { pay_run_key: "imported:#{historical_period.id}" }

      expect(response).to have_http_status(:ok), response.body
      report = response.parsed_body.fetch("report")
      expect(report.fetch("pay_period")).to include(
        "key" => "imported:#{historical_period.id}",
        "record_type" => "imported",
        "status" => "locked"
      )
      expect(report.fetch("source")).to include(
        "system" => "quickbooks_online",
        "locked" => true
      )
      expect(report.dig("source", "statement")).to include("cannot be edited or recalculated")
      expect(report.dig("summary", "total_gross").to_f).to eq(500.0)
      expect(report.dig("summary", "total_net").to_f).to eq(300.0)
      expect(report.fetch("employees").sole).to include(
        "historical_paycheck_id" => historical_paycheck.id,
        "gross_pay" => 500.0,
        "withholding_tax" => 90.0,
        "social_security_tax" => 50.0,
        "medicare_tax" => 10.0,
        "total_deductions" => 200.0,
        "net_pay" => 300.0
      )
    end

    it "exports the imported register without substituting current employee payroll values" do
      _batch, historical_period, _historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "typed-register-csv",
        pay_date: Date.new(2025, 2, 28)
      )

      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_run_key: "imported:#{historical_period.id}" }

      expect(response).to have_http_status(:ok), response.body
      employee_row = CSV.parse(response.body, headers: true).find { |row| row["Employee Name"] == employee.full_name }
      expect(employee_row).not_to be_nil
      expect(employee_row["Pay Rate"]).to eq("")
      expect(employee_row["Gross Pay"]).to eq("500.00")
      expect(employee_row["Total Deductions"]).to eq("200.00")
      expect(employee_row["Net Pay"]).to eq("300.00")
    end

    it "identifies locked QuickBooks provenance in imported PDF and Excel exports" do
      _batch, historical_period, _historical_paycheck = create_locked_historical_paycheck(
        employee: employee,
        suffix: "typed-register-formats",
        pay_date: Date.new(2025, 3, 14)
      )
      pay_run_key = "imported:#{historical_period.id}"

      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_run_key: pay_run_key }

      expect(response).to have_http_status(:ok), response.body
      expect(response.headers.fetch("Content-Disposition")).to include("quickbooks_payroll_register")
      pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
      expect(pdf_text).to include("QuickBooks import")
      expect(pdf_text).to include("cannot be edited or recalculated")

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_run_key: pay_run_key }

      expect(response).to have_http_status(:ok), response.body
      expect(response.headers.fetch("Content-Disposition")).to include("quickbooks_payroll_register")
      file = Tempfile.new([ "quickbooks_payroll_register", ".xlsx" ])
      file.binmode
      file.write(response.body)
      file.close
      workbook = Roo::Excelx.new(file.path)
      info_rows = (1..workbook.sheet("Report Info").last_row).map { |row_number| workbook.sheet("Report Info").row(row_number) }
      expect(info_rows).to include([ "Source", "QuickBooks import" ])
      expect(info_rows.find { |row| row.first == "Source handling" }&.second).to include("cannot be edited or recalculated")
    ensure
      file&.unlink
    end

    it "does not expose an imported payroll period from another company" do
      other_company = create(:company)
      other_user = create(:user, company: other_company, role: "admin")
      batch = HistoricalImportBatch.create!(
        company: other_company,
        source_label: "Other company QuickBooks",
        bundle_digest: "other-company-register-#{other_company.id}",
        importer_version: "quickbooks-online-payroll-v5",
        status: "locked",
        locked_at: Time.current,
        locked_by: other_user
      )
      other_period = HistoricalPayPeriod.create!(
        historical_import_batch: batch,
        company: other_company,
        external_key: "other-company-period",
        source_label: "Other company payroll",
        start_date: Date.new(2025, 3, 1),
        end_date: Date.new(2025, 3, 9),
        pay_date: Date.new(2025, 3, 14),
        period_type: "regular",
        paycheck_count: 0,
        totals: {}
      )

      get "/api/v1/admin/reports/payroll_register", params: { pay_run_key: "imported:#{other_period.id}" }

      expect(response).to have_http_status(:not_found)
    end

    it "rejects malformed typed pay-run keys" do
      get "/api/v1/admin/reports/payroll_register", params: { pay_run_key: "quickbooks:123" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("native:<id> or imported:<id>")
    end

    it "includes TOTALS summary row" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: pay_period.id }

      expect(response.body).to include("TOTALS")
    end

    it "returns 422 when pay_period_id is missing" do
      get "/api/v1/admin/reports/payroll_register_csv"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/pay_period_id/)
    end

    it "returns 404 for a pay period belonging to another company" do
      other_company  = create(:company)
      other_period   = create(:pay_period, :committed, company: other_company)

      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: other_period.id }

      expect(response).to have_http_status(:not_found)
    end

    it "rejects a voided pay period from every register format even when its native key is supplied directly" do
      voided_period = create(:pay_period, :voided, company: company)

      %w[payroll_register payroll_register_csv payroll_register_pdf payroll_register_xlsx].each do |endpoint|
        get "/api/v1/admin/reports/#{endpoint}", params: { pay_run_key: "native:#{voided_period.id}" }

        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body.fetch("error")).to eq("Pay period not found")
      end
    end

    it "returns 404 for a non-existent pay period id" do
      get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: 999_999 }

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/admin/reports/payroll_register_xlsx" do
    let!(:processor) do
      User.create!(company: company, email: "processor-#{company.id}@example.com", name: "Payroll Processor", role: "manager", active: true)
    end
    let!(:reviewer) do
      User.create!(company: company, email: "reviewer-#{company.id}@example.com", name: "Payroll Reviewer", role: "admin", active: true)
    end
    let!(:pay_period) do
      create(:pay_period, :committed,
        company: company,
        start_date: Date.new(2026, 7, 1),
        end_date: Date.new(2026, 7, 14),
        pay_date: Date.new(2026, 7, 16),
        calculated_at: Time.zone.parse("2026-07-15 09:00:00"),
        calculated_by_id: processor.id,
        approved_at: Time.zone.parse("2026-07-15 10:00:00"),
        approved_by_id: reviewer.id,
        committed_at: Time.zone.parse("2026-07-15 11:00:00"),
        committed_by_id: admin_user.id)
    end
    let!(:hourly_employee) { create(:employee, company: company, department: department, first_name: "Ana", last_name: "Alpha", employment_type: "hourly", pay_rate: 20.00) }
    let!(:salary_employee) { create(:employee, :salary, company: company, department: department, first_name: "Ben", last_name: "Zulu") }

    before do
      company.update!(simple_payroll_register_enabled: true)
      hourly_item = create(:payroll_item,
        pay_period: pay_period,
        employee: hourly_employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 20.00,
        hours_worked: 80,
        overtime_hours: 5,
        reported_tips: 150.00,
        tips_paid_out: 150.00,
        custom_columns_data: {
          "tip_components" => [
            { "label" => "Tips 1", "amount" => 100.00 },
            { "label" => "Tips 2", "amount" => 50.00 }
          ]
        },
        gross_pay: 1900.00,
        withholding_tax: 120.00,
        additional_withholding: 10.00,
        social_security_tax: 117.80,
        medicare_tax: 27.55,
        retirement_payment: 40.00,
        loan_payment: 25.00,
        total_deductions: 490.35,
        net_pay: 1409.65,
        check_number: "1001")
      hourly_item.payroll_item_earnings.create!(category: "regular", label: "Regular Pay", hours: 80, rate: 20.00, amount: 1600.00)
      hourly_item.payroll_item_earnings.create!(category: "overtime", label: "Overtime Pay", hours: 5, rate: 30.00, amount: 150.00)
      hourly_item.payroll_item_earnings.create!(category: "tips", label: "Tips", amount: 150.00)

      salary_item = create(:payroll_item,
        :salary,
        pay_period: pay_period,
        employee: salary_employee,
        company: company,
        scheduled_hours: 80,
        hours_worked: 80,
        gross_pay: 2_000.00,
        withholding_tax: 200.00,
        social_security_tax: 124.00,
        medicare_tax: 29.00,
        total_deductions: 353.00,
        net_pay: 1_647.00,
        check_number: "1002")
      salary_item.payroll_item_earnings.create!(category: "salary", label: "Salary", amount: 2_000.00)
    end

    def workbook_from_response
      file = Tempfile.new([ "payroll_register", ".xlsx" ])
      file.binmode
      file.write(response.body)
      file.close
      Roo::Excelx.new(file.path)
    end

    it "puts the CEO payroll register sheet first while preserving detail sheets" do
      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      workbook = workbook_from_response
      expect(workbook.sheets.first).to eq("Payroll Register")
      register = workbook.sheet("Payroll Register")
      expect(register.row(1).first).to eq("Pay Period Information")
      expect((1..register.last_row).flat_map { |row_number| register.row(row_number) }.compact.join(" "))
        .not_to match(/simple payroll register format|SCR|AIRE|MHI/)
      expect(workbook.sheets).to include("Employees", "Earnings Detail", "Deductions Detail", "Register Review", "Report Info")
    end

    it "discloses every payroll-field treatment in the register payload and Excel detail sheets" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: hourly_employee)
      treatments = {
        "Shift Bonus" => [ "addition", "taxable_addition", 10.0 ],
        "Phone Allowance" => [ "addition", "non_taxable_addition", 20.0 ],
        "Insurance Premium" => [ "deduction", "pre_tax_deduction", 30.0 ],
        "Uniform Deduction" => [ "deduction", "post_tax_deduction", 40.0 ],
        "Employer Benefit" => [ "employer_contribution", "employer_contribution", 50.0 ]
      }
      treatments.each do |label, (kind, treatment, amount)|
        field = persist_legacy_configuration(PayrollFieldDefinition,
          company: company,
          name: label,
          kind: kind,
          tax_treatment: treatment,
          category: "other"
        )
        item.payroll_item_field_entries.create!(
          payroll_field_definition: field,
          label: label,
          kind: kind,
          tax_treatment: treatment,
          category: "other",
          amount: amount,
          source: "manual",
          employee_paid: kind == "deduction",
          employer_paid: kind == "employer_contribution"
        )
      end

      get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: pay_period.id }

      entries = response.parsed_body.dig("report", "employees").find do |row|
        row.fetch("employee_id") == hourly_employee.id
      end.fetch("payroll_field_entries")
      expect(entries.map { |entry| [ entry.fetch("label"), entry.fetch("tax_treatment"), entry.fetch("amount").to_f ] }).to contain_exactly(
        [ "Shift Bonus", "taxable_addition", 10.0 ],
        [ "Phone Allowance", "non_taxable_addition", 20.0 ],
        [ "Insurance Premium", "pre_tax_deduction", 30.0 ],
        [ "Uniform Deduction", "post_tax_deduction", 40.0 ],
        [ "Employer Benefit", "employer_contribution", 50.0 ]
      )

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      workbook = workbook_from_response
      expect(workbook.sheets).to include("Payroll Fields Detail", "Payroll Fields Totals")
      detail_rows = (1..workbook.sheet("Payroll Fields Detail").last_row).map do |row_number|
        workbook.sheet("Payroll Fields Detail").row(row_number)
      end
      totals_rows = (1..workbook.sheet("Payroll Fields Totals").last_row).map do |row_number|
        workbook.sheet("Payroll Fields Totals").row(row_number)
      end
      treatments.each do |label, (_kind, treatment, amount)|
        expect(detail_rows).to include(include(hourly_employee.full_name, treatment, label, amount))
        expect(totals_rows).to include(include(treatment, label, amount))
      end


      employee_sheet = workbook.sheet("Employees")
      headers = employee_sheet.row(4)
      hourly_row = employee_sheet.row(5)
      salary_row = employee_sheet.row(6)
      treatments.each do |label, (kind, treatment, amount)|
        effect = case kind
        when "deduction" then "in deductions"
        when "employer_contribution" then "employer only"
        else "in gross"
        end
        column = headers.index { |header| header.to_s.start_with?("Payroll Field - #{label} (#{treatment.humanize}; #{effect}; field #") }

        expect(column).not_to be_nil
        expect(hourly_row[column]).to eq(amount)
        expect(salary_row[column]).to be_nil
      end
    end

    it "discloses recurring and manual adjustment treatments in JSON and Excel without changing payroll totals" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: hourly_employee)
      original_totals = item.slice(:gross_pay, :total_deductions, :net_pay)
      item.payroll_adjustments = [
        { "label" => "Shift premium", "treatment" => "taxable_addition", "amount" => 10.0 },
        { "label" => "Mileage", "treatment" => "non_taxable_addition", "amount" => 20.0 },
        { "label" => "Medical premium", "treatment" => "pre_tax_deduction", "amount" => 30.0 },
        { "label" => "Employee loan", "treatment" => "post_tax_deduction", "amount" => 40.0 }
      ]
      item.mark_payroll_adjustments_overridden!
      item.save!

      get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: pay_period.id }

      report = response.parsed_body.fetch("report")
      row = report.fetch("employees").find { |candidate| candidate.fetch("employee_id") == hourly_employee.id }
      expect(row.fetch("payroll_adjustments").map { |entry| [ entry.fetch("label"), entry.fetch("treatment"), entry.fetch("source"), entry.fetch("amount").to_f ] }).to contain_exactly(
        [ "Shift premium", "taxable_addition", "manual", 10.0 ],
        [ "Mileage", "non_taxable_addition", "manual", 20.0 ],
        [ "Medical premium", "pre_tax_deduction", "manual", 30.0 ],
        [ "Employee loan", "post_tax_deduction", "manual", 40.0 ]
      )
      expect(report.fetch("payroll_adjustments").fetch("treatment_totals")).to include(
        "taxable_addition" => "10.0",
        "non_taxable_addition" => "20.0",
        "pre_tax_deduction" => "30.0",
        "post_tax_deduction" => "40.0"
      )
      expect(item.reload.slice(:gross_pay, :total_deductions, :net_pay)).to eq(original_totals)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      workbook = workbook_from_response
      expect(workbook.sheets).to include("Payroll Adjustments Detail", "Payroll Adjustments Totals")
      detail_rows = (1..workbook.sheet("Payroll Adjustments Detail").last_row).map do |row_number|
        workbook.sheet("Payroll Adjustments Detail").row(row_number)
      end
      expect(detail_rows).to include(include(hourly_employee.full_name, "Employee loan", "manual", 40.0))
      employee_headers = workbook.sheet("Employees").row(4)
      expect(employee_headers).to include(a_string_matching(/Payroll Adjustment - Employee loan \(Post tax deduction; manual pay-period entry; item #\d+\/4\)/))
    end

    it "returns the canonical simple register payload used by the browser preview and workbook" do
      get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      report = response.parsed_body.fetch("report")
      simple_register = report.fetch("simple_register")
      expect(simple_register).not_to have_key("note")
      columns = simple_register.fetch("columns")
      hourly_row = simple_register.fetch("rows").find { |row| row.fetch("employee") == hourly_employee.full_name }
      salary_row = simple_register.fetch("rows").find { |row| row.fetch("employee") == salary_employee.full_name }
      total = simple_register.fetch("total")
      information = simple_register.fetch("pay_period_information").index_by { |row| row.fetch("label") }

      expect(columns.map { |column| column.fetch("key") }).to include(
        "tips_1", "tips_2", "total_tips", "bonus", "straight_loan", "installment_loan",
        "employer_contributions", "employer_cost", "net_pay"
      )
      expect(columns.find { |column| column.fetch("key") == "total_tips" }).to include("calculated" => true, "format" => "currency")
      expect(hourly_row).to include(
        "tips_1" => 100.0,
        "tips_2" => 50.0,
        "gross_pay" => 1900.0,
        "straight_loan" => 0.0,
        "installment_loan" => 25.0,
        "net_pay" => 1409.65
      )
      expect(salary_row).to include("regular_hours" => 80.0, "salary_pay" => 2000.0)
      expect(total).to include("total_tips" => 150.0, "gross_pay" => 3900.0, "net_pay" => 3056.65)
      expect(information.fetch("Processed By").fetch("value")).to include("Payroll Processor")
      expect(information.fetch("Approved By").fetch("value")).to include("Payroll Reviewer")
      expect(simple_register.fetch("review")).to contain_exactly(
        include("severity" => "OK", "issue" => "No register exceptions detected")
      )
    end

    it "does not expose the simple register preview payload when the company setting is disabled" do
      company.update!(simple_payroll_register_enabled: false)

      get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("report")).not_to have_key("simple_register")
    end

    it "preserves the standard detailed export for companies without the simple register enabled" do
      company.update!(simple_payroll_register_enabled: false)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      expect(response).to have_http_status(:ok)
      workbook = workbook_from_response
      expect(workbook.sheets.first).to eq("Employees")
      expect(workbook.sheets).not_to include("Payroll Register")
      expect(workbook.sheets).to include("Register Review")
      expect(workbook.sheets).to include("Earnings Detail", "Deductions Detail", "Report Info")
    end

    it "includes count, lifecycle reviewer fields, split tips, salary hours, and stored payroll totals" do
      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      sheet = workbook_from_response.sheet("Payroll Register")
      rows = (1..sheet.last_row).map { |row_number| sheet.row(row_number) }
      header = rows.find { |row| row.include?("Employee") && row.include?("Tips 1") && row.include?("Check #") }
      hourly_row = rows.find { |row| row[1] == hourly_employee.full_name }
      salary_row = rows.find { |row| row[1] == salary_employee.full_name }
      total_row = rows.find { |row| row[1] == "TOTAL" }
      processed_by_row = rows.find { |row| row[1] == "Processed By" }
      approved_by_row = rows.find { |row| row[1] == "Approved By" }

      expect(header.first).to eq("#")
      expect(processed_by_row[2]).to include("Payroll Processor")
      expect(approved_by_row[2]).to include("Payroll Reviewer")
      expect(hourly_row[0].to_i).to eq(1)
      expect(hourly_row[9].to_f).to eq(100.00)
      expect(hourly_row[10].to_f).to eq(50.00)
      expect(hourly_row[13].to_f).to eq(1900.00)
      expect(hourly_row[21].to_f).to eq(25.00)
      expect(hourly_row[23].to_f).to eq(490.35)
      expect(hourly_row[24].to_f).to eq(1409.65)
      expect(salary_row[4].to_f).to eq(80.0)
      expect(salary_row[7].to_f).to eq(2000.00)
      expect(total_row[24].to_f).to eq(3056.65)
    end

    it "recovers split tips from an existing applied intake row when payroll metadata predates the register" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: hourly_employee)
      item.update!(custom_columns_data: {})
      intake_session = create(:payroll_intake_session, company: company, pay_period: pay_period, status: "applied")
      create(:payroll_intake_row,
        payroll_intake_session: intake_session,
        employee: hourly_employee,
        applied_payroll_item: item,
        status: "applied",
        week1_tips: 0.00,
        week2_tips: 150.00,
        reported_tips: 150.00,
        tips_paid_out: 150.00)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      sheet = workbook_from_response.sheet("Payroll Register")
      rows = (1..sheet.last_row).map { |row_number| sheet.row(row_number) }
      hourly_row = rows.find { |row| row[1] == hourly_employee.full_name }

      expect(hourly_row[9].to_f).to eq(0.00)
      expect(hourly_row[10].to_f).to eq(150.00)
      expect(hourly_row[11].to_f).to eq(150.00)
    end

    it "keeps hourly pay aligned with the simple formula and flags holiday or PTO complexity" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: hourly_employee)
      item.update!(holiday_hours: 8, gross_pay: 2_060.00)
      item.payroll_item_earnings.create!(category: "holiday", label: "Holiday Pay", hours: 8, rate: 20.00, amount: 160.00)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      workbook = workbook_from_response
      register_rows = (1..workbook.sheet("Payroll Register").last_row).map { |row_number| workbook.sheet("Payroll Register").row(row_number) }
      review_rows = (1..workbook.sheet("Register Review").last_row).map { |row_number| workbook.sheet("Register Review").row(row_number) }
      hourly_row = register_rows.find { |row| row[1] == hourly_employee.full_name }

      expect(hourly_row[6].to_f).to eq(1_750.00)
      expect(review_rows).to include(include("Review", hourly_employee.full_name, "Holiday/PTO hours present"))
      expect(review_rows).to include(include("Review", hourly_employee.full_name, "Gross pay includes components outside hourly/salary/tips columns"))
    end

    it "flags paid-out tips that are missing from reported taxable tips" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: hourly_employee)
      item.update_columns(reported_tips: 0.00, tips_paid_out: 150.00, custom_columns_data: {})
      item.payroll_item_earnings.where(category: "tips").delete_all

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      workbook = workbook_from_response
      review_rows = (1..workbook.sheet("Register Review").last_row).map { |row_number| workbook.sheet("Register Review").row(row_number) }

      expect(review_rows).to include(include("Review", hourly_employee.full_name, "Tips paid out exceed reported taxable tips"))
    end

    it "shows platform super-admin lifecycle names even when they belong to another company" do
      other_organization = create(:organization, name: "Platform Firm")
      other_company = create(:company, organization: other_organization)
      platform_admin = User.create!(
        company: other_company,
        email: "platform-admin-#{company.id}@example.com",
        name: "Platform Owner",
        role: "super_admin",
        active: true
      )
      pay_period.update!(committed_by_id: platform_admin.id)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      sheet = workbook_from_response.sheet("Payroll Register")
      rows = (1..sheet.last_row).map { |row_number| sheet.row(row_number) }
      committed_by_row = rows.find { |row| row[1] == "Committed By" }

      expect(committed_by_row[2]).to include("Platform Owner")
    end

    it "does not absorb salary-labeled bonus earnings into the Salary column" do
      item = PayrollItem.find_by!(pay_period: pay_period, employee: salary_employee)
      item.update!(gross_pay: 2_200.00, bonus: 200.00)
      item.payroll_item_earnings.create!(category: "other", label: "Salary Bonus", amount: 200.00)

      get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: pay_period.id }

      workbook = workbook_from_response
      register_rows = (1..workbook.sheet("Payroll Register").last_row).map { |row_number| workbook.sheet("Payroll Register").row(row_number) }
      review_rows = (1..workbook.sheet("Register Review").last_row).map { |row_number| workbook.sheet("Register Review").row(row_number) }
      salary_row = register_rows.find { |row| row[1] == salary_employee.full_name }

      expect(salary_row[7].to_f).to eq(2_000.00)
      expect(salary_row[12].to_f).to eq(200.00)
      expect(salary_row[13].to_f).to eq(2_200.00)
      expect(review_rows).not_to include(include("Review", salary_employee.full_name, "Gross pay includes components outside hourly/salary/tips columns"))
    end
  end

  # ─── CPR-70: Payroll Register PDF Export ────────────────────────────────────

  describe "GET /api/v1/admin/reports/payroll_register_pdf" do
    let!(:pay_period) do
      create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 3, 1),
        end_date:   Date.new(2025, 3, 14),
        pay_date:   Date.new(2025, 3, 19))
    end

    before do
      create(:payroll_item,
        pay_period:          pay_period,
        employee:            employee,
        gross_pay:           2000.00,
        withholding_tax:     150.00,
        social_security_tax: 124.00,
        medicare_tax:        29.00,
        retirement_payment:  80.00,
        total_deductions:    383.00,
        net_pay:             1617.00)
    end

    it "returns 200 with PDF content-type" do
      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_run_key: "native:#{pay_period.id}" }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      audit = AuditLog.where(action: "reports#payroll_register_pdf").last
      expect(audit).to have_attributes(
        record_type: "reports",
        record_id: pay_period.id,
        subject_name: AuditRecordSnapshot.subject_name(pay_period),
        event_category: "document_access"
      )
      expect(audit.metadata).to include(
        "changed_fields" => [],
        "report_key" => "payroll_register",
        "report_format" => "PDF",
        "access_type" => "download",
        "report_target_key" => "native:#{pay_period.id}",
        "report_period_subject" => AuditRecordSnapshot.subject_name(pay_period),
        "pay_period_id" => pay_period.id
      )
      expect(AuditLogPresenter.new(audit).headline).to eq(
        "Reports Admin downloaded the payroll register for #{AuditRecordSnapshot.subject_name(pay_period)}"
      )
    end

    it "includes a Content-Disposition attachment header with .pdf filename" do
      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_period_id: pay_period.id }

      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("attachment")
      expect(disposition).to include(".pdf")
    end

    it "returns binary data starting with PDF magic bytes" do
      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_period_id: pay_period.id }

      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ]) # %PDF
    end

    it "generates PDF even with no payroll items (empty period)" do
      empty_period = create(:pay_period, :committed, company: company,
        start_date: Date.new(2025, 4, 1), end_date: Date.new(2025, 4, 14), pay_date: Date.new(2025, 4, 19))

      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_period_id: empty_period.id }

      expect(response).to have_http_status(:ok)
      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
    end

    it "returns 422 when pay_period_id is missing" do
      get "/api/v1/admin/reports/payroll_register_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/pay_period_id/)
    end

    it "returns 404 for a pay period belonging to another company" do
      other_company = create(:company)
      other_period  = create(:pay_period, :committed, company: other_company)

      get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_period_id: other_period.id }

      expect(response).to have_http_status(:not_found)
    end
  end

  # ─── CPR-70: Tax Summary CSV Export ─────────────────────────────────────────

  describe "GET /api/v1/admin/reports/tax_summary_csv" do
    let!(:pay_period_q1) do
      create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 2, 1),
        end_date:   Date.new(2025, 2, 14),
        pay_date:   Date.new(2025, 2, 19))
    end

    before do
      create(:payroll_item,
        pay_period:                   pay_period_q1,
        employee:                     employee,
        gross_pay:                    3000.00,
        withholding_tax:              200.00,
        social_security_tax:          186.00,
        employer_social_security_tax: 186.00,
        medicare_tax:                  43.50,
        employer_medicare_tax:         43.50)
    end

    it "returns 200 with CSV content-type" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/csv")
    end

    it "includes a Content-Disposition attachment header with .csv filename" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025 }

      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("attachment")
      expect(disposition).to include(".csv")
    end

    it "includes period metadata in the CSV body" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025 }

      expect(response.body).to include("Tax Summary Report")
      expect(response.body).to include("2025")
    end

    it "includes Gross Wages total line" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025 }

      expect(response.body).to include("Gross Wages")
      expect(response.body).to include("3000.00")
    end

    it "filters by quarter when provided" do
      q3_period = create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 7, 1),
        end_date:   Date.new(2025, 7, 14),
        pay_date:   Date.new(2025, 7, 19))
      create(:payroll_item,
        pay_period:                   q3_period,
        employee:                     employee,
        gross_pay:                    5000.00,
        withholding_tax:              300.00,
        social_security_tax:          310.00,
        employer_social_security_tax: 310.00,
        medicare_tax:                  72.50,
        employer_medicare_tax:         72.50)

      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025, quarter: 1 }

      # Q1 only — should show Q1 gross, not Q3
      expect(response.body).to include("3000.00")
      expect(response.body).not_to include("5000.00")
    end

    it "returns 422 for an invalid quarter" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025, quarter: 5 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/quarter/)
    end

    it "defaults to current year when year param is omitted" do
      travel_to(Time.utc(2025, 6, 1, 12)) do
        get "/api/v1/admin/reports/tax_summary_csv"

        expect(response).to have_http_status(:ok)
      end
    end

    it "includes Q label when quarter is provided" do
      get "/api/v1/admin/reports/tax_summary_csv", params: { year: 2025, quarter: 1 }

      expect(response.body).to include("Q1")
    end
  end

  # ─── CPR-70: Tax Summary PDF Export ─────────────────────────────────────────

  describe "GET /api/v1/admin/reports/tax_summary_pdf" do
    let!(:pay_period_2025) do
      create(:pay_period, :committed,
        company:    company,
        start_date: Date.new(2025, 2, 1),
        end_date:   Date.new(2025, 2, 14),
        pay_date:   Date.new(2025, 2, 19))
    end

    before do
      create(:payroll_item,
        pay_period:                   pay_period_2025,
        employee:                     employee,
        gross_pay:                    3000.00,
        withholding_tax:              200.00,
        social_security_tax:          186.00,
        employer_social_security_tax: 186.00,
        medicare_tax:                  43.50,
        employer_medicare_tax:         43.50)
    end

    it "returns 200 with PDF content-type" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025 }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
    end

    it "includes a Content-Disposition attachment header with .pdf filename" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025 }

      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("attachment")
      expect(disposition).to include(".pdf")
    end

    it "returns binary data starting with PDF magic bytes" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025 }

      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
    end

    it "generates PDF for a quarter with no payroll (empty totals)" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025, quarter: 4 }

      expect(response).to have_http_status(:ok)
      expect(response.body.bytes.first(4)).to eq([ 0x25, 0x50, 0x44, 0x46 ])
    end

    it "returns 422 for an invalid quarter" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025, quarter: 0 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/quarter/)
    end

    it "defaults to current year when year param is omitted" do
      travel_to(Time.utc(2025, 6, 1, 12)) do
        get "/api/v1/admin/reports/tax_summary_pdf"

        expect(response).to have_http_status(:ok)
      end
    end

    it "includes quarter filter in filename when quarter is provided" do
      get "/api/v1/admin/reports/tax_summary_pdf", params: { year: 2025, quarter: 2 }

      disposition = response.headers["Content-Disposition"]
      expect(disposition).to include("q2")
    end
  end

  describe "GET /api/v1/admin/reports/installment_loans_pdf" do
    it "returns 422 for an invalid as_of_date" do
      get "/api/v1/admin/reports/installment_loans_pdf", params: { as_of_date: "notadate" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Invalid as_of_date - expected YYYY-MM-DD")
    end
  end

  describe "installment loans Excel sheets" do
    it "labels manual payoff reversals the same way as the loan PDF" do
      date = PayrollBusinessClock.today
      loan = EmployeeLoan.create!(employee: employee, company: company, name: "Fixture loan",
        original_amount: 312.47, current_balance: 312.47, payment_amount: 45.25)
      loan.mark_paid_off!(date: date - 1)
      loan.undo_paid_off!(status: "active", actor: admin_user, reason: "Wrong loan")

      sheets = Api::V1::Admin::ReportsController.new.send(:installment_loans_sheets, company, as_of_date: date)
      rows = sheets.first.fetch(:rows)
      expect(rows.drop(1).map { |row| row[9, 4] }).to eq([
        [ "payment", 312.47.to_d, 312.47.to_d, 0.to_d ],
        [ "payoff undone", 312.47.to_d, 0.to_d, 312.47.to_d ]
      ])
    end

    it "uses the as_of_date for transaction filtering and balance snapshots" do
      loan = EmployeeLoan.create!(
        employee: employee,
        company: company,
        name: "Travel Advance",
        original_amount: 300.00,
        current_balance: 100.00,
        payment_amount: 50.00,
        start_date: Date.new(2026, 1, 1),
        status: "active"
      )
      loan.loan_transactions.create!(
        transaction_type: "addition",
        amount: 300.00,
        balance_before: 0.00,
        balance_after: 300.00,
        transaction_date: Date.new(2026, 1, 1)
      )
      loan.loan_transactions.create!(
        transaction_type: "payment",
        amount: 100.00,
        balance_before: 300.00,
        balance_after: 200.00,
        transaction_date: Date.new(2026, 2, 1)
      )
      loan.loan_transactions.create!(
        transaction_type: "payment",
        amount: 100.00,
        balance_before: 200.00,
        balance_after: 100.00,
        transaction_date: Date.new(2026, 4, 1)
      )

      sheets = Api::V1::Admin::ReportsController.new.send(:installment_loans_sheets, company, as_of_date: Date.new(2026, 3, 1))
      rows = sheets.first.fetch(:rows)

      expect(rows.first).to include("Balance As Of", "As Of Date")
      expect(rows.size).to eq(3)
      expect(rows.last).to include(Date.new(2026, 3, 1), Date.new(2026, 2, 1), "payment", 200.00)
      expect(rows.flatten).not_to include(Date.new(2026, 4, 1))
    end
  end

  describe "payroll summary by employee Excel sheets" do
    it "matches payday cost across the PDF, workbook and on-screen selected payroll" do
      company.update!(name: "Payroll Cost Test Company")
      employee.update!(first_name: "Test", last_name: "Fixture Staff")
      source = create(:pay_period, :committed, company: company)
      period = create(:pay_period, :committed, company: company, cycle: "supplemental",
        run_purpose: "correction", corrects_pay_period: source)
      staff_line = create(:payroll_item, company: company, pay_period: period, employee: employee,
        gross_pay: 1_000, net_pay: 945, total_deductions: 100, non_taxable_pay: 25,
        employer_social_security_tax: 62, employer_medicare_tax: 14.50,
        employer_retirement_match: 25, employer_roth_retirement_match: 10,
        payroll_adjustments: [ { "label" => "Mileage", "treatment" => "non_taxable_addition", "amount" => 15 } ])
      staff_line.payroll_item_field_entries.create!(label: "Parking", kind: "addition", tax_treatment: "non_taxable_addition",
        category: "other", source: "manual", amount: 5)
      health = company.deduction_types.create!(name: "Employer Health", category: "employer_contribution", sub_category: "benefit")
      staff_line.payroll_item_deductions.create!(deduction_type: health, label: health.name, category: health.category, amount: 30)
      field_type = company.deduction_types.create!(name: "Payroll Field: Employer Benefit", category: "employer_contribution", sub_category: "benefit")
      staff_line.payroll_item_field_entries.create!(label: "Employer Benefit", kind: "employer_contribution",
        tax_treatment: "employer_contribution", category: "other", source: "manual", amount: 9,
        metadata: { "deduction_mirror" => { "version" => 1, "deduction_type_id" => field_type.id, "payroll_field_definition_id" => nil } })
      staff_line.payroll_item_deductions.create!(deduction_type: field_type, label: "Employer Benefit", category: field_type.category, amount: 9)

      contractor = create(:employee, :contractor, company: company, first_name: "Test", last_name: "Fixture Contractor")
      # Cancelling a paper check alone leaves its payroll cost intact.
      create(:payroll_item, :voided, company: company, pay_period: period, employee: contractor, employment_type: "contractor",
        gross_pay: 300, net_pay: 320, non_taxable_pay: 20, total_deductions: 0,
        withholding_tax: 0, social_security_tax: 0, medicare_tax: 0)
      voided = create(:payroll_item, :voided, company: company, pay_period: period,
        employee: create(:employee, company: company, first_name: "Test", last_name: "Fixture Voided"))
      voided.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: admin_user.id, payroll_reversal_reason: "Fixture wage reversal")

      corrected_employee = create(:employee, company: company, first_name: "Test", last_name: "Fixture Correction")
      original = create(:payroll_item, company: company, pay_period: source, employee: corrected_employee, gross_pay: 500)
      create(:payroll_item, company: company, pay_period: period, employee: corrected_employee,
        correction_for_payroll_item: original, gross_pay: -100, net_pay: -102, total_deductions: -8, non_taxable_pay: -10,
        employer_social_security_tax: -6.20, employer_medicare_tax: -1.45)

      expected = { employee.id => 1_195.50, contractor.id => 320.00, corrected_employee.id => -117.65 }
      total = 1_397.85
      client = create(:user, role: "client", client_access_level: "viewer", company: company)
      CompanyAssignment.create!(user: client, company: company)
      allow_any_instance_of(Api::V1::Client::PayPeriodsController).to receive(:current_user).and_return(client)
      allow_any_instance_of(Api::V1::Client::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
      get "/api/v1/client/pay_periods/#{period.id}"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("pay_period").fetch("totals")).to include(
        "paycheck_count" => 3, "total_payroll_cost" => "1397.85"
      )

      aggregate_failures do
        get "/api/v1/admin/reports/ytd_summary", params: {
          start_date: period.pay_date, end_date: period.pay_date, pay_run_key: "native:#{period.id}", include_zero_pay: false
        }
        expect(response).to have_http_status(:ok), response.body
        report = response.parsed_body.fetch("report")
        expect(report.fetch("employees").to_h { |row| row.values_at("employee_id", "employer_payroll_cost") }).to eq(expected)
        expect(report.dig("company_totals", "employer_payroll_cost")).to eq(total)

        get "/api/v1/admin/reports/payroll_summary_by_employee_pdf", params: { pay_period_id: period.id }
        expect(response).to have_http_status(:ok)
        pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(pdf.scan(/Total payroll cost +(-?\$[\d.]+)/i).flatten)
          .to eq([ "$1397.85", "$320.00", "-$117.65", "$1195.50" ])
        expect(pdf).not_to include("Fixture Voided")

        get "/api/v1/admin/reports/payroll_summary_by_employee_xlsx", params: { pay_period_id: period.id }
        expect(response).to have_http_status(:ok)
        workbook = Roo::Excelx.new(StringIO.new(response.body))
        matrix = workbook.sheet("QB Summary Matrix")
        cost_row = matrix.to_a.find { |row| row.first == "Total payroll cost" }
        expect(cost_row[1]).to eq(total)
        expect(cost_row.drop(2)).to eq([ 320.00, -117.65, 1_195.50 ])
        { "Employee Summary" => [ -117.65, 1_195.50 ], "Contractor Summary" => [ 320.00 ] }.each do |sheet_name, costs|
          sheet = workbook.sheet(sheet_name)
          cost_column = sheet.row(1).index("Total Payroll Cost")
          expect(sheet.drop(1).map { |row| row[cost_column] }).to match_array(costs)
        end
        expect(workbook.sheet("Totals").to_a).to include([ "Total Payroll Cost", 1_077.85 ])
        expect(workbook.sheet("Contractor Totals").to_a).to include([ "Total Payroll Cost", 320.00 ])

        get "/api/v1/admin/reports/paycheck_history_xlsx", params: { pay_period_id: period.id }
        expect(response).to have_http_status(:ok)
        workbook = Roo::Excelx.new(StringIO.new(response.body))
        { "Payroll Detail" => "Employer Cost", "Payroll Register Rows" => "Employer Payroll Cost" }.each do |sheet_name, heading|
          rows = workbook.sheet(sheet_name).to_a
          header = rows.find_index { |row| row.include?(heading) }
          cost_column = rows[header].index(heading)
          costs = rows.drop(header + 1).to_h { |row| [ row.compact.find { |cell| cell.to_s.include?("Fixture") }, row[cost_column] ] }
          { "Contractor" => 320.00, "Correction" => -117.65, "Staff" => 1_195.50 }.each do |name, cost|
            expect(costs.find { |employee_name, _| employee_name.to_s.include?(name) }&.last).to eq(cost), "#{sheet_name} #{name}: #{costs}"
          end
        end
      end
    end

    it "limits the client summary exports to the viewer's company and denies worker accounts" do
      viewer = create(:user, :with_client_assignment, role: "client", client_access_level: "viewer", company: company)
      own_period = create(:pay_period, :committed, company: company)
      other_period = create(:pay_period, :committed)
      allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:current_user).and_return(viewer)
      allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:current_company_id).and_return(company.id)

      %w[pdf xlsx].each do |format|
        route = "/api/v1/client/reports/payroll_summary_by_employee_#{format}"
        get route, params: { pay_period_id: own_period.id }
        expect(response).to have_http_status(:ok)
        get route, params: { pay_period_id: other_period.id }
        expect(response).to have_http_status(:not_found)
      end

      worker = create(:user, role: "employee", company: company)
      allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:current_user).and_return(worker)
      %w[pdf xlsx].each do |format|
        get "/api/v1/client/reports/payroll_summary_by_employee_#{format}", params: { pay_period_id: own_period.id }
        expect(response).to have_http_status(:forbidden)
      end
    end

    it "uses a summary-specific workbook instead of payroll register sheets" do
      report = {
        summary: {
          employee_count: 1,
          total_gross: 1_000.00,
          total_reported_tips: 50.00,
          total_tips_paid_out: 25.00,
          total_bonus: 10.00,
          total_custom_earnings: 20.00,
          total_custom_deductions: 12.00,
          total_withholding: 100.00,
          total_social_security: 62.00,
          total_medicare: 14.50,
          total_traditional_retirement: 40.00,
          total_roth_retirement: 30.00,
          total_employer_traditional_retirement: 20.00,
          total_employer_roth_retirement: 15.00,
          total_deductions: 246.50,
          total_net: 753.50
        },
        employees: [
          {
            employee_last_name: "Terlaje",
            employee_first_name: "Mina",
            employee_name: "Mina Terlaje",
            employment_type: "hourly",
            gross_pay: 1_000.00,
            reported_tips: 50.00,
            tips_paid_out: 25.00,
            bonus: 10.00,
            custom_earnings_total: 20.00,
            custom_deductions_total: 12.00,
            withholding_tax: 100.00,
            social_security_tax: 62.00,
            medicare_tax: 14.50,
            retirement_payment: 40.00,
            roth_retirement_payment: 30.00,
            loan_deduction: 0.00,
            insurance_payment: 0.00,
            total_deductions: 246.50,
            net_pay: 753.50,
            employer_social_security_tax: 62.00,
            employer_medicare_tax: 14.50,
            employer_retirement_match: 20.00,
            employer_roth_retirement_match: 15.00,
            employer_payroll_cost: 1_111.50
          }
        ],
        contractors: [
          {
            employee_last_name: "Santos",
            employee_first_name: "Kai",
            employee_name: "Kai Santos",
            employment_type: "contractor",
            gross_pay: 600.00,
            reported_tips: 0.00,
            tips_paid_out: 0.00,
            bonus: 0.00,
            custom_earnings_total: 75.00,
            custom_deductions_total: 0.00,
            withholding_tax: 0.00,
            social_security_tax: 0.00,
            medicare_tax: 0.00,
            retirement_payment: 0.00,
            roth_retirement_payment: 0.00,
            loan_deduction: 0.00,
            insurance_payment: 0.00,
            total_deductions: 0.00,
            net_pay: 600.00,
            employer_social_security_tax: 0.00,
            employer_medicare_tax: 0.00,
            employer_retirement_match: 0.00,
            employer_roth_retirement_match: 0.00,
            employer_payroll_cost: 600.00
          }
        ]
      }

      sheets = Api::V1::Admin::ReportsController.new.send(:payroll_summary_by_employee_sheets, report)

      expect(sheets.map { |sheet| sheet[:name] }).to include("Employee Summary", "Totals", "Contractor Summary", "Contractor Totals")
      expect(sheets.first[:rows].first).to include("Total Payroll Cost")
      expect(sheets.first[:rows].first).not_to include("Check Number", "Check Date")
      expect(sheets.first[:rows].last).to include("Mina Terlaje", 1_000.00, 1_111.50)
      expect(sheets.second[:rows]).to include([ "Roth 401(k)", 30.00 ])
      contractor_totals = sheets.find { |sheet| sheet[:name] == "Contractor Totals" }
      expect(contractor_totals[:rows]).to include([ "Contractors", 1 ])
      expect(contractor_totals[:rows]).to include([ "Gross Pay", 600.00 ])
      expect(contractor_totals[:rows]).to include([ "Custom Earnings", 75.00 ])
      expect(contractor_totals[:rows]).to include([ "Net Pay", 600.00 ])
    end
  end

  describe "GET /api/v1/admin/reports/form_1099_nec exports" do
    it "returns 422 for a non-numeric year" do
      get "/api/v1/admin/reports/form_1099_nec_xlsx", params: { year: "not-a-year" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("year must be a valid 4-digit tax year")
    end

    %w[
      /api/v1/admin/reports/form_1099_nec
      /api/v1/admin/reports/form_1099_nec_pdf
      /api/v1/admin/reports/form_1099_nec_xlsx
    ].each do |path|
      it "returns 422 from #{path} when the year's reporting threshold is not configured" do
        unsupported_year = Date.current.year + 1
        InformationReturnThreshold.where(form_type: "1099_nec", tax_year: unsupported_year).delete_all

        get path, params: { year: unsupported_year }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq(
          "No 1099_nec reporting threshold is configured for #{unsupported_year}"
        )
      end
    end
  end

  it "labels Box 2 as Guam income tax withheld in W-2GU workbooks" do
    get "/api/v1/admin/reports/w2_gu_xlsx", params: { year: 2026 }
    expect(response).to have_http_status(:ok)
    workbook = Roo::Excelx.new(StringIO.new(response.body))
    expect(workbook.sheet("W-2GU").row(1)).to include("Box 2 Guam Income Tax Withheld")
    expect(workbook.sheet("Totals").column(1)).to include("Box 2 Guam Income Tax Withheld")
  end

  it "formats 1099 compensation and decimal withholding as money in detail and totals sheets" do
    amount = BigDecimal("50.12")
    sheets = Api::V1::Admin::ReportsController.new.send(:form_1099_nec_sheets, {
      meta: { company_name: company.name },
      all_contractors: [ { name: "Synthetic Contractor", total_compensation: 500, federal_withheld: amount } ],
      totals: { total_federal_withheld: amount }
    })
    bytes = SpreadsheetReportExporter.new(filename: "1099.xlsx", sheets: sheets).generate
    Zip::File.open_buffer(StringIO.new(bytes)) do |archive|
      [ [ "sheet1", "G2" ], [ "sheet2", "B1" ] ].each do |sheet, ref|
        xml = Nokogiri::XML(archive.read("xl/worksheets/#{sheet}.xml"))
        cell = xml.at_xpath("//*[local-name()='c'][@r='#{ref}']")
        expect(cell["t"]).to eq("n")
        expect(cell["s"].to_i).to be > 0
        expect(cell.at_xpath("*[local-name()='v']").text.to_d).to eq(amount)
      end
      expect(archive.read("xl/styles.xml")).to include("$#,##0.00")
    end
  end

  describe "filing workbook report info sheets" do
    it "includes client and generated-at metadata for 941-GU, W-2GU, and 1099-NEC sheets" do
      controller = Api::V1::Admin::ReportsController.new
      generated_at = "2026-04-30T12:00:00Z"
      meta = { company_name: company.name, generated_at: generated_at }

      reports = [
        controller.send(:form_941_gu_sheets, {
          meta: meta,
          lines: {},
          tax_detail: {},
          monthly_liability: []
        }),
        controller.send(:w2_gu_sheets, {
          "meta" => meta.stringify_keys,
          "employer" => { "name" => company.name },
          employees: [],
          totals: {}
        }),
        controller.send(:form_1099_nec_sheets, {
          "meta" => meta.stringify_keys,
          "payer" => { "name" => company.name },
          reportable_contractors: [],
          totals: {}
        })
      ]

      reports.each do |sheets|
        rows = sheets.find { |sheet| sheet[:name] == "Report Info" }.fetch(:rows)
        expect(rows).to include([ "Client", company.name ])
        expect(rows).to include([ "Generated At", generated_at ])
      end
    end
  end

  describe "employee pay history Excel sheets" do
    it "uses human-readable labels for the YTD worksheet" do
      sheets = Api::V1::Admin::ReportsController.new.send(:employee_pay_history_sheets, {
        history: [],
        ytd: {
          year: 2026,
          gross_pay: 1_000.00,
          withholding_tax: 100.00,
          social_security_tax: 62.00,
          medicare_tax: 14.50,
          retirement: 50.00,
          roth_retirement: 25.00,
          tips: 20.00,
          tips_paid_out: 15.00,
          bonus: 10.00,
          custom_earnings_total: 20.00,
          total_deductions: 261.50,
          custom_deductions_total: 15.00,
          net_pay: 738.50
        },
        source_summary: {
          mode: "locked_quickbooks_plus_committed_cornerstone",
          cornerstone: {},
          quickbooks: {
            excluded_unlinked_paycheck_count: 2,
            excluded_unlinked_gross_pay: 250.00,
            excluded_unlinked_net_pay: 180.00
          },
          historical_ytd_bridge: {}
        }
      })

      history_header = sheets.first.fetch(:rows).first
      expect(history_header).to include("Source", "Record Type", "Custom Earnings", "Custom Deductions")
      expect(sheets.map { |sheet| sheet.fetch(:name) }).to include("Payroll Sources")
      source_rows = sheets.find { |sheet| sheet[:name] == "Payroll Sources" }.fetch(:rows)
      expect(source_rows).to include([ "Excluded unlinked QuickBooks gross pay", 250.00 ])
      expect(source_rows).to include([ "Excluded unlinked QuickBooks net pay", 180.00 ])

      ytd_rows = sheets.fetch(1).fetch(:rows)
      expect(ytd_rows).to include([ "Metric", "Amount" ])
      expect(ytd_rows).to include([ "Gross Pay", 1_000.00 ])
      expect(ytd_rows).to include([ "Custom Earnings", 20.00 ])
      expect(ytd_rows).to include([ "401(k)", 50.00 ])
      expect(ytd_rows).to include([ "Roth 401(k)", 25.00 ])
      expect(ytd_rows).to include([ "Total Deductions", 261.50 ])
      expect(ytd_rows).to include([ "Custom Deductions", 15.00 ])
      expect(ytd_rows.flatten).not_to include(:gross_pay, :roth_retirement)
    end
  end
  describe "recorded payment labels across report exports" do
    let!(:period) do
      create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 9, 21), end_date: Date.new(2026, 10, 4), pay_date: Date.new(2026, 10, 8))
    end
    let!(:deposit) do
      create(:payroll_item, company: company, employee: employee, pay_period: period,
        payment_delivery_method: "direct_deposit", check_number: nil, gross_pay: 900, net_pay: 700)
    end

    it "prints the recorded method in the paycheck-history PDF and spreadsheet" do
      employee.update!(payment_delivery_method: "paper_check")
      get "/api/v1/admin/reports/paycheck_history_pdf", params: { pay_period_id: period.id }
      expect(response).to have_http_status(:ok)
      text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(text).to include("Direct deposit")
      expect(text).not_to include("No check issued")

      get "/api/v1/admin/reports/paycheck_history_xlsx", params: { pay_period_id: period.id }
      expect(response).to have_http_status(:ok)
      Tempfile.create([ "payment-label-history", ".xlsx" ]) do |file|
        file.binmode
        file.write(response.body)
        file.flush
        sheet = Roo::Excelx.new(file.path).sheet("QB Paycheck History")
        expect(sheet.row(1)).to eq([ "Pay Date", "Name", "Total Pay", "Net Pay", "Pay Method", "Check #", "Status" ])
        expect(sheet.row(2)[4..5]).to eq([ "Direct deposit", nil ])
      end
    end

    it "keeps the check and payment columns in place when appending combined hours" do
      get "/api/v1/admin/reports/employee_pay_history_csv", params: {
        employee_id: employee.id, start_date: "2026-01-01", end_date: "2026-12-31"
      }
      expect(response).to have_http_status(:ok)
      rows = CSV.parse(response.body)
      expect(rows.first[21..]).to eq([ "Check Number", "Payment method", "Combined Hours", "Basis" ])
      expect(rows[1][21, 2]).to eq([ nil, "Direct deposit" ])
    end

    it "retains source methods for imported employee history without using today's profile" do
      create_locked_historical_paycheck(employee: employee, suffix: "source-deposit",
        pay_date: Date.new(2026, 9, 10), payment_method: "Direct Deposit")
      create_locked_historical_paycheck(employee: employee, suffix: "source-unknown",
        pay_date: Date.new(2026, 8, 27))
      get "/api/v1/admin/reports/employee_pay_history", params: {
        employee_id: employee.id, start_date: "2026-01-01", end_date: "2026-12-31"
      }
      expect(response).to have_http_status(:ok)
      imported = response.parsed_body.dig("report", "history").select { |row| row["record_type"] == "imported" }
      expect(imported.map { |row| row["payment_method"] }).to eq([ "Direct Deposit", nil ])

      get "/api/v1/admin/reports/employee_pay_history_csv", params: {
        employee_id: employee.id, start_date: "2026-01-01", end_date: "2026-12-31"
      }
      expect(response).to have_http_status(:ok)
      rows = CSV.parse(response.body, headers: true)
      expect(rows.map { |row| row["Payment method"] }).to eq([ "Direct deposit", "Direct deposit", "Not recorded" ])
    end
  end
  it "formats YTD PDF company totals and basis without changing spreadsheet numbers" do
    period = create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      hours_worked: 1000, gross_pay: 181_113.23, net_pay: 166_498.1)

    get "/api/v1/admin/reports/ytd_summary_pdf", params: { year: 2026 }
    expect(response).to have_http_status(:ok)
    totals = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text)
      .drop_while { |text| !text.include?("Company Totals") }
      .take_while { |text| !text.include?("Payroll Sources") }.join("\n")
    expect(totals).to include("$181,113.23", "$166,498.10", "1,000.00", "Pay date", "Guam income tax withheld")
    expect(totals).not_to include("pay_date", "$2,026.00", "166498.1", "Source labeled after tax 401k")

    get "/api/v1/admin/reports/ytd_summary_xlsx", params: { year: 2026 }
    expect(response).to have_http_status(:ok)
    workbook = Roo::Spreadsheet.open(StringIO.new(response.body), extension: :xlsx)
    expect(workbook.sheet("Company Totals").to_a).to include([ "Gross pay", 181_113.23 ], [ "Net pay", 166_498.1 ])
  end
end
