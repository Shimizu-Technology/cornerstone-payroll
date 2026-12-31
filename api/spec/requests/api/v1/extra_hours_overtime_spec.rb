# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Extra hours overtime handling (issue #665)", type: :request do
  let(:csv_mime) { "text/csv" }
  let(:pdf_mime) { "application/pdf" }
  let(:organization) { create(:organization) }
  let(:stored_objects) { {} }
  let(:storage) do
    entries = stored_objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end

  before do
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
  end

  def setup_tax_config(year = 2026)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: year)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    config
  end

  def preview_token_for(body = response.parsed_body, index = 0)
    Array(body.dig("client_change_prefill", "rows")).find { |row| row["change_index"] == index }&.fetch("preview_token", nil)
  end

  it "saves real earnings, deductions, scheduled loan lines and retirement when staff only Calculate" do
    setup_tax_config
    company, staff = loan_schedule_company!
    turn_on_loan_schedules!(company, staff)
    stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, company)
    previous = regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15")
    run = regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30")
    earner = create(:employee, company: company, default_custom_earnings: [ { label: "Tool allowance", amount: 15 } ])
    member = sample_employee!(company, "Member")
    dues = DeductionType.create!(company: company, name: "Club dues", category: "post_tax", sub_category: "other", active: true)
    member.employee_deductions.create!(deduction_type: dues, amount: 20, is_percentage: false, active: true)
    borrower = sample_employee!(company, "Borrower")
    loan = legacy_scheduled_loan!(borrower, actor: staff, amount: 25)
    commit_run!(calculate_run!(previous, [ borrower ]), staff)
    saver = create(:employee, :with_retirement, company: company, pay_rate: 25)
    workers = [ earner, member, borrower, saver ]
    workers.each do |worker|
      run.payroll_items.create!(employee: worker, company: company, employment_type: "hourly", pay_rate: worker.pay_rate, hours_worked: 68)
    end

    post "/api/v1/admin/pay_periods/#{run.id}/run_payroll", params: { employee_ids: workers.map(&:id) }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to eq([])
    earnings, deductions, loan_pay, retirement = workers.map { |worker| run.payroll_items.find_by!(employee: worker) }
    expect(earnings.custom_columns_data).to include("custom_earnings_source" => "employee_default")
    expect(earnings.custom_earnings).to contain_exactly(include("label" => "Tool allowance"))
    expect(earnings.payroll_item_earnings.find_by!(label: "Tool allowance").amount).to eq(15)
    expect(deductions.payroll_item_deductions.find_by!(deduction_type: dues).amount).to eq(20)
    expect(loan_pay.loan_payment).to eq(25)
    expect(loan_pay.payroll_item_deductions.find_by!(employee_loan: loan).amount).to eq(25)
    expect(loan_pay.loan_schedule_lines.find_by!(employee_loan: loan)).to have_attributes(target: 25, taken: 25)
    expect(retirement.retirement_payment).to eq(68)
    expect(retirement.retirement_rule_snapshot.dig("applied", "traditional").to_d).to eq(68)
  end

  describe "biweekly universal workbook (7-day workweek overtime)" do
    let(:company) do
      create(
        :company,
        organization: organization,
        name: "Synthetic Biweekly Co",
        pay_frequency: "biweekly",
        payroll_intake_source_types: [ "cornerstone_workbook" ]
      )
    end
    let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
    let(:client_user) do
      user = create(:user, organization: organization, company: company, role: "client")
      CompanyAssignment.create!(user: user, company: company)
      user
    end
    let!(:workweek) do
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: staff,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday workweek"
      )
    end
    let!(:pay_period) do
      create(
        :pay_period,
        company: company,
        company_workweek: workweek,
        start_date: Date.new(2026, 6, 14),
        end_date: Date.new(2026, 6, 27),
        pay_date: Date.new(2026, 7, 3),
        status: "draft"
      )
    end
    let!(:employee) { create(:employee, company: company, first_name: "Worker", last_name: "Alpha", pay_rate: 20.00) }
    let!(:primary_rate) do
      employee.employee_wage_rates.find_by(is_primary: true) ||
        employee.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)
    end
    let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

    before do
      setup_tax_config(2026)
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
    end

    def workbook_upload(week1:, week2:, target: employee, bonus: "", tips_for: nil)
      csv_body = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ target.id, target.full_name, week1, week2, "", "", "", "", "", "", bonus, "", "", "", "", "" ]
        csv << [ tips_for.id, tips_for.full_name, "0", "0", "", "", "", "", "80", "NO" ] if tips_for
      end
      portal_hours_upload(csv_body, period: pay_period, name: "biweekly.xlsx")
    end

    it "exposes both workweek date ranges in the portal period detail" do
      get "/api/v1/client/payroll_submission_periods/#{ref}"
      expect(response).to have_http_status(:ok), response.body
      config = response.parsed_body.dig("data", "extra_hours_config")
      expect(config).to eq(
        "mode" => "workweek",
        "overtime_mode" => "weekly_split",
        "overtime_past_40_only" => true,
        "workweeks" => [
          { "index" => 1, "start_date" => "2026-06-14", "end_date" => "2026-06-20", "label" => "Jun 14–20" },
          { "index" => 2, "start_date" => "2026-06-21", "end_date" => "2026-06-27", "label" => "Jun 21–27" }
        ]
      )
    end

    it "keeps a fractional-cent regular rate out of the picker and refuses it on send" do
      worker = create(:employee, company: company, first_name: "Robin", last_name: "Example", pay_rate: 10)
      worker.employee_compensation_changes.update_all(pay_rate: 10.125)
      worker.update_columns(pay_rate: 10.125)
      stub_portal_user(Api::V1::Client::EmployeesController, client_user, company)
      get "/api/v1/client/employees", params: { rates_on: pay_period.end_date.iso8601 }
      expect(response).to have_http_status(:ok), response.body
      listed = response.parsed_body.fetch("data").find { |row| row["id"] == worker.id }
      expect(listed).not_to have_key("regular_extra_hours_rate")

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: {
        payroll_workbook: workbook_upload(week1: "40", week2: "40"), no_changes: "false", changes: [ {
          kind: "extra_hours", employee_id: worker.id, rate_source: "regular", shown_rate: "10.13", hours: "4", workweek: 1
        } ].to_json
      }
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.body).to include("Robin Example", "notes")
    end

    it "pays client-only hours in both weeks at the regular rate in effect at period end and rejects applying twice" do
      worker = create(:employee, company: company, first_name: "Robin", last_name: "Example", pay_rate: 19)
      EmployeeCompensationChangeService.new(employee: worker, actor: staff, source: "spec", pay_rate: 20.13,
        effective_on: pay_period.start_date + 7).call!
      worker.reload
      expect(worker.payroll_rate_on(pay_period.start_date)).to eq(19)
      expect(worker.payroll_rate_on(pay_period.end_date)).to eq(BigDecimal("20.13"))
      expect(worker.wage_rates_on(pay_period.end_date)).to be_empty

      stub_portal_user(Api::V1::Client::EmployeesController, client_user, company)
      get "/api/v1/client/employees", params: { rates_on: pay_period.end_date.iso8601 }
      expect(response).to have_http_status(:ok), response.body
      listed = response.parsed_body.fetch("data").find { |row| row["id"] == worker.id }
      expect(listed).to include("regular_extra_hours_rate" => "20.13")

      changes = [ [ 1, "43" ], [ 2, "41" ] ].map do |week, hours|
        { kind: "extra_hours", employee_id: worker.id, rate_source: "regular", shown_rate: "20.13",
          wage_rate: "1", hours: hours, workweek: week }
      end
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: {
        payroll_workbook: workbook_upload(week1: "40", week2: "40"), no_changes: "false", changes: changes.to_json
      }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")
      workbook_id = response.parsed_body.dig("data", "submissions", 0, "documents", 0, "document", "id")
      expect(PayrollSubmission.find(submission_id).change_rows).to all(include("wage_rate" => "20.13"))

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body
      expect(data.dig("client_change_prefill", "rows")).to all(include("wage_rate" => "20.13", "wage_rate_label" => "Regular pay rate"))
      reviewed = changes.each_with_index.map do |change, index|
        change.slice(:hours, :workweek).merge(change_index: index, preview_token: preview_token_for(data, index))
      end
      apply = { import_id: data.fetch("import_id"), rates_shown: data.fetch("rates_shown"), portal_source_id: data.dig("portal_source", "selection_id"),
        confirm_client_changes: true, reviewed_changes: reviewed }
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: apply, as: :json
      expect(response).to have_http_status(:ok), response.body
      item = pay_period.payroll_items.find_by!(employee: worker)
      expect(item).to have_attributes(hours_worked: 80, overtime_hours: 4, pay_rate: BigDecimal("20.13"),
        gross_pay: BigDecimal("1731.18"), reported_tips: 0, loan_deduction: 0)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: apply, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(item.reload).to have_attributes(hours_worked: 80, overtime_hours: 4, gross_pay: BigDecimal("1731.18"))

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: { based_on_revision: 1,
        keep_document_ids: [ workbook_id ], no_changes: "false", changes: [ changes.first.merge(hours: "42") ].to_json }
      expect(response).to have_http_status(:created), response.body
      next_id = response.parsed_body.dig("data", "submissions", 0, "id")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: next_id,
        supersedes_package_id: data.dig("source_package", "package_id"), supersession_reason: "Corrected client hours" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole["error"]).to be_nil
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: {
        import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"), portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
        confirm_client_changes: true, reviewed_changes: [ { change_index: 0, hours: "42", workweek: 1, preview_token: preview_token_for } ]
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload).to have_attributes(hours_worked: 40, overtime_hours: 2, gross_pay: BigDecimal("865.59"))
    end

    it "replaces 68 client-only hours with 70 after Calculate" do
      worker = create(:employee, company: company, first_name: "Robin", last_name: "Example", pay_rate: 35)
      changes = [ 1, 2 ].map { |week| { kind: "extra_hours", employee_id: worker.id, rate_source: "regular", shown_rate: "35", hours: "34", workweek: week } }
      client_url = "/api/v1/client/payroll_submission_periods/#{ref}/submissions"
      run_url = "/api/v1/admin/pay_periods/#{pay_period.id}"
      post client_url, params: { payroll_workbook: workbook_upload(week1: "40", week2: "40"), no_changes: "false", changes: changes.to_json }
      expect(response).to have_http_status(:created), response.body
      first = response.parsed_body.dig("data", "submissions", 0)
      post "#{run_url}/preview_import", params: { submission_id: first.fetch("id") }, as: :json
      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body
      apply_review = lambda do |preview, rows|
        reviewed = rows.each_with_index.map do |change, index|
          change.slice(:hours, :workweek).merge(change_index: index, preview_token: preview_token_for(preview, index))
        end
        post "#{run_url}/apply_import", params: { import_id: preview.fetch("import_id"), rates_shown: preview.fetch("rates_shown"),
          portal_source_id: preview.dig("portal_source", "selection_id"), confirm_client_changes: true, reviewed_changes: reviewed }, as: :json
        expect(response).to have_http_status(:ok), response.body
      end
      apply_review.call(data, changes)
      item = pay_period.payroll_items.find_by!(employee: worker)
      expect(item).to have_attributes(hours_worked: 68, overtime_hours: 0, gross_pay: 2380)

      stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, company)
      post "#{run_url}/run_payroll", params: { employee_ids: [ worker.id ] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload.custom_columns_data).to include("custom_earnings_source" => "employee_default")
      expect(item.custom_earnings).to be_empty

      corrected = changes.map { |change| change.merge(hours: "35") }
      post client_url, params: { based_on_revision: 1, keep_document_ids: [ first.dig("documents", 0, "document", "id") ],
        no_changes: "false", changes: corrected.to_json }
      expect(response).to have_http_status(:created), response.body
      post "#{run_url}/preview_import", params: { submission_id: response.parsed_body.dig("data", "submissions", 0, "id"),
        supersedes_package_id: data.dig("source_package", "package_id"), supersession_reason: "Corrected client hours" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").pluck("error")).to eq([ nil, nil ])
      apply_review.call(response.parsed_body, corrected)
      expect(item.reload).to have_attributes(hours_worked: 70, overtime_hours: 0, gross_pay: 2450)
      expect(item.wage_rate_hours.sum { |line| line.fetch("regular_hours").to_d }).to eq(70)
    end

    [ true, false ].each do |in_files|
      it "requires named removal when staff decline one week at regular rate #{in_files ? 'with a tips-only file row' : 'outside both files'}" do
        worker = create(:employee, company: company, first_name: "Robin", last_name: "Example", pay_rate: 35)
        client_url = "/api/v1/client/payroll_submission_periods/#{ref}/submissions"
        run_url = "/api/v1/admin/pay_periods/#{pay_period.id}"
        changes = [ 1, 2 ].map do |week|
          { kind: "extra_hours", employee_id: worker.id, rate_source: "regular", shown_rate: "35", hours: "34", workweek: week }
        end
        post client_url, params: { payroll_workbook: workbook_upload(week1: "40", week2: "40", tips_for: in_files ? worker : nil),
          no_changes: "false", changes: changes.to_json }
        expect(response).to have_http_status(:created), response.body
        source = response.parsed_body.dig("data", "submissions", 0)
        post "#{run_url}/preview_import", params: { submission_id: source.fetch("id") }, as: :json
        expect(response).to have_http_status(:ok), response.body
        first = response.parsed_body
        apply_params = lambda do |data|
          { import_id: data.fetch("import_id"), rates_shown: data.fetch("rates_shown"), portal_source_id: data.dig("portal_source", "selection_id"), confirm_client_changes: true }
        end
        reviewed = changes.each_with_index.map do |row, index|
          row.slice(:hours, :workweek).merge(change_index: index, preview_token: preview_token_for(first, index))
        end
        post "#{run_url}/apply_import", params: apply_params.call(first).merge(reviewed_changes: reviewed), as: :json
        expect(response).to have_http_status(:ok), response.body
        item = pay_period.payroll_items.find_by!(employee: worker)
        expect(item).to have_attributes(hours_worked: 68, overtime_hours: 0, reported_tips: in_files ? 80 : 0)
        before = item.attributes

        corrected = changes.map { |row| row.merge(hours: "35") }
        post client_url, params: { based_on_revision: 1, keep_document_ids: [ source.dig("documents", 0, "document", "id") ],
          no_changes: "false", changes: corrected.to_json }
        expect(response).to have_http_status(:created), response.body
        post "#{run_url}/preview_import", params: { submission_id: response.parsed_body.dig("data", "submissions", 0, "id"),
          supersedes_package_id: first.dig("source_package", "package_id"), supersession_reason: "Corrected client hours" }, as: :json
        expect(response).to have_http_status(:ok), response.body
        next_preview = response.parsed_body
        expect(next_preview.dig("client_change_prefill", "earlier_extra_hours")).to contain_exactly(
          include("employee_name" => worker.full_name, "keep_counts" => (in_files ? [ 2 ] : [ 2, 0 ])))
        input = apply_params.call(next_preview).merge(reviewed_changes: [
          { change_index: 0, hours: "35", workweek: 1, preview_token: preview_token_for(next_preview, 0) },
          { change_index: 1, decision: "decline", reason: "Remove the second week's client hours" }
        ])
        post "#{run_url}/apply_import", params: input.merge(confirmed_extra_hours_removal_employee_ids: []), as: :json
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body.fetch("error")).to include("Confirm", worker.full_name)
        expect(item.reload.attributes).to eq(before)

        post "#{run_url}/apply_import", params: input.merge(confirmed_extra_hours_removal_employee_ids: [ worker.id ]), as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(item.reload).to have_attributes(hours_worked: 35, overtime_hours: 0, reported_tips: in_files ? 80 : 0)
        expect(item.wage_rate_hours.sum { |line| line.fetch("regular_hours").to_d }).to eq(35)
      end
    end

    it "refuses a regular-rate submission if staff add a saved job before import" do
      worker = create(:employee, company: company, first_name: "Robin", last_name: "Example", pay_rate: 20)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions", params: {
        payroll_workbook: workbook_upload(week1: "40", week2: "40"), no_changes: "false",
        changes: [ { kind: "extra_hours", employee_id: worker.id, rate_source: "regular", shown_rate: "20",
          hours: "4", workweek: 1 } ].to_json
      }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")
      create(:employee_wage_rate, employee: worker, label: "Prep", rate: 20)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body
      refusal = data.dig("client_change_prefill", "rows").sole.fetch("error")
      expect(refusal).to include("Robin Example has a saved job")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import", params: { import_id: data.fetch("import_id"), rates_shown: data.fetch("rates_shown"),
        portal_source_id: data.dig("portal_source", "selection_id"), confirm_client_changes: true,
        reviewed_changes: [ { change_index: 0, hours: "4", workweek: 1, preview_token: preview_token_for(data) } ] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.fetch("error")).to eq(refusal)
      expect(pay_period.payroll_items).to be_empty
    end

    it "keeps dated picker rates within the company and refuses viewers and employee logins" do
      own_worker = create(:employee, company: company, pay_rate: 20)
      other_worker = create(:employee, company: create(:company, organization: organization), pay_rate: 25)
      stub_portal_user(Api::V1::Client::EmployeesController, client_user, company)
      get "/api/v1/client/employees", params: { rates_on: pay_period.end_date.iso8601 }
      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body.fetch("data")
      expect(data).to include(include("id" => own_worker.id, "regular_extra_hours_rate" => "20.0"))
      expect(data).not_to include(include("id" => other_worker.id))

      viewer = create(:user, organization: organization, company: company, role: "client", client_access_level: "viewer")
      worker_login = create(:user, organization: organization, company: company, role: "employee")
      [ viewer, worker_login ].each do |user|
        stub_portal_user(Api::V1::Client::EmployeesController, user, company)
        get "/api/v1/client/employees", params: { rates_on: pay_period.end_date.iso8601 }
        expect(response).to have_http_status(:forbidden), response.body
      end
    end

    it "recomputes week 2 overtime: 45/35 + 6.50 in week 2 -> 80.00 reg / 6.50 OT / $1,795.00 gross (+$145.00)" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "45.00", week2: "35.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "6.50", workweek: 2 }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body

      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "extra_hours_mode" => "workweek",
        "workweek" => 2,
        "workweek_start_date" => "2026-06-21",
        "workweek_end_date" => "2026-06-27",
        "needs_classification" => false,
        "baseline_regular_hours" => "75.0",
        "baseline_overtime_hours" => "5.0",
        "baseline_week1_hours" => "45.0",
        "baseline_week2_hours" => "35.0",
        "delta_regular_hours" => "5.0",
        "delta_overtime_hours" => "1.5",
        "resulting_regular_hours" => "80.0",
        "resulting_overtime_hours" => "6.5",
        "gross_pay_delta" => "145.00"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.50", workweek: 2, preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      # Week 1 = 45 (40 reg / 5 OT), Week 2 = 35 + 6.50 = 41.50 (40 reg / 1.50 OT)
      # Total: 80.00 reg @ $20 ($1,600.00) + 6.50 OT @ $30 ($195.00) = $1,795.00
      expect(item.hours_worked).to eq(BigDecimal("80.00"))
      expect(item.overtime_hours).to eq(BigDecimal("6.50"))
      expect(item.gross_pay).to eq(BigDecimal("1795.00"))
      expect(item.wage_rate_hours.sole).to include("regular_hours" => 80.0, "overtime_hours" => 6.5)
      expect(item.custom_columns_data["client_change_evidence"]).to include(
        "hours_mode" => "workweek",
        "workweek" => 2,
        "workweek_start_date" => "2026-06-21",
        "workweek_end_date" => "2026-06-27",
        "delta_regular_hours" => "5.0",
        "delta_overtime_hours" => "1.5",
        "gross_pay_delta" => "145.00",
        "applied_regular_hours" => "80.0",
        "applied_overtime_hours" => "6.5"
      )
    end

    it "recomputes week 1 overtime: 45/35 + 6.50 in week 1 -> 75.00 reg / 11.50 OT / $1,845.00 gross (+$195.00)" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "45.00", week2: "35.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "6.50", workweek: 1 }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body

      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "workweek" => 1,
        "delta_regular_hours" => "0.0",
        "delta_overtime_hours" => "6.5",
        "resulting_regular_hours" => "75.0",
        "resulting_overtime_hours" => "11.5",
        "gross_pay_delta" => "195.00"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.50", workweek: 1, preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      # Week 1 = 45 + 6.50 = 51.50 (40 reg / 11.50 OT), Week 2 = 35 (35 reg / 0 OT)
      # Total: 75.00 reg @ $20 ($1,500.00) + 11.50 OT @ $30 ($345.00) = $1,845.00
      expect(item.hours_worked).to eq(BigDecimal("75.00"))
      expect(item.overtime_hours).to eq(BigDecimal("11.50"))
      expect(item.gross_pay).to eq(BigDecimal("1845.00"))
    end

    it "rejects a new biweekly client submission without a workweek" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "45.00", week2: "35.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "6.50" }
             ].to_json
           }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1").join).to include("workweek")
    end

    it "requires staff to choose a workweek for an existing pending change that has none (never silently assumes regular)" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "45.00", week2: "35.00"),
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      submission = PayrollSubmission.find(response.parsed_body.dig("data", "submissions", 0, "id"))
      # Simulate a pre-existing pending change saved before workweek was captured
      submission.update_columns(
        no_changes: false,
        change_rows: [
          {
            "kind" => "extra_hours",
            "employee_id" => employee.id,
            "employee_wage_rate_id" => primary_rate.id,
            "wage_rate" => "20.0",
            "wage_rate_label" => "Primary",
            "hours" => "6.5"
          }
        ]
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission.id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include("extra_hours_mode" => "workweek", "needs_classification" => true)
      expect(prefill["workweek"]).to be_nil

      import_id = response.parsed_body.fetch("import_id")
      rates_shown = response.parsed_body.fetch("rates_shown")
      selection_id = response.parsed_body.dig("portal_source", "selection_id")
      token = preview_token_for

      # Applying without choosing a workweek is rejected
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.5", preview_token: token, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("workweek")
      expect(pay_period.payroll_items).to be_empty

      # Applying after staff selects Week 2 succeeds with exact OT recomputation
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.5", workweek: 2, preview_token: token, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      expect(item.hours_worked).to eq(BigDecimal("80.00"))
      expect(item.overtime_hours).to eq(BigDecimal("6.50"))
      expect(item.gross_pay).to eq(BigDecimal("1795.00"))
    end

    it "refuses extra hours on a hand-entered paycheck absent from a universal workbook" do
      other = create(:employee, company: company, first_name: "Manual", last_name: "Worker", pay_rate: 20.00)
      other_rate = other.employee_wage_rates.find_by(is_primary: true) ||
        other.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)
      create(:payroll_item, company: company, pay_period: pay_period, employee: other,
             employment_type: "hourly", pay_rate: 20.00, hours_worked: 30.00, overtime_hours: 0.00,
             import_source: nil)

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "40.00", week2: "40.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: other.id, employee_wage_rate_id: other_rate.id, hours: "6.50", workweek: 2 }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "extra_hours_mode" => "split",
        "needs_classification" => true,
        "error" => include(other.full_name, "payroll worksheet")
      )

      import_id = response.parsed_body.fetch("import_id")
      rates_shown = response.parsed_body.fetch("rates_shown")
      selection_id = response.parsed_body.dig("portal_source", "selection_id")
      token = preview_token_for

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ other.id ],
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, regular_hours: "4", overtime_hours: "2.5", preview_token: token, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.fetch("error")).to eq(prefill.fetch("error"))
      item = pay_period.payroll_items.find_by!(employee: other)
      expect(item).to have_attributes(hours_worked: 30, overtime_hours: 0, gross_pay: 0)
    end

    it "keeps 1099 hourly contractor extra hours straight time with no overtime premium" do
      contractor = create(
        :employee,
        company: company,
        first_name: "Contractor",
        last_name: "Hourly",
        employment_type: "contractor",
        contractor_pay_type: "hourly",
        pay_rate: 20.00
      )
      contractor_rate = contractor.employee_wage_rates.find_by(is_primary: true) ||
        contractor.employee_wage_rates.create!(label: "Contract Hourly", rate: 20.00, is_primary: true, active: true)

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "40.00", week2: "35.00", target: contractor),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: contractor.id, employee_wage_rate_id: contractor_rate.id, hours: "6.50" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "extra_hours_mode" => "straight_time",
        "is_contractor" => true,
        "delta_regular_hours" => "6.5",
        "delta_overtime_hours" => "0.0",
        "gross_pay_delta" => "130.00"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.50", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: contractor)
      # 75 + 6.50 = 81.50 straight time @ $20/hr = $1,630.00, 0 OT
      expect(item.hours_worked).to eq(BigDecimal("81.50"))
      expect(item.overtime_hours).to eq(BigDecimal("0.00"))
      expect(item.gross_pay).to eq(BigDecimal("1630.00"))
    end

    it "resolves portal picker compensation as of period end date for W-2 -> 1099 and 1099 -> W-2 transitions" do
      # Employee A: W-2 hourly in June, transitions to 1099 hourly on July 1
      w2_to_1099 = create(:employee, company: company, first_name: "JuneW2", last_name: "JulyContractor",
                          employment_type: "hourly", pay_rate: 20.00)
      w2_to_1099_rate = w2_to_1099.employee_wage_rates.find_by(is_primary: true) ||
        w2_to_1099.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)

      # Employee B: 1099 hourly in June, transitions to W-2 hourly on July 1
      contractor_to_w2 = create(:employee, company: company, first_name: "JuneContractor", last_name: "JulyW2",
                                employment_type: "contractor", contractor_pay_type: "hourly", pay_rate: 20.00)
      contractor_to_w2_rate = contractor_to_w2.employee_wage_rates.find_by(is_primary: true) ||
        contractor_to_w2.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)

      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 7, 2))
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 7, 2))

      w2_to_1099.allow_tax_classification_change = true
      EmployeeCompensationChangeService.new(
        employee: w2_to_1099,
        actor: staff,
        source: "spec",
        effective_on: Date.new(2026, 7, 1),
        basis: { employment_type: "contractor", contractor_pay_type: "hourly" }
      ).call!
      contractor_to_w2.allow_tax_classification_change = true
      EmployeeCompensationChangeService.new(
        employee: contractor_to_w2,
        actor: staff,
        source: "spec",
        effective_on: Date.new(2026, 7, 1),
        basis: { employment_type: "hourly", contractor_pay_type: nil }
      ).call!

      stub_portal_user(Api::V1::Client::EmployeesController, client_user, company)

      # Without rates_on, picker reflects July 2 (today)
      get "/api/v1/client/employees", params: { status: "active", per_page: 200 }
      expect(response).to have_http_status(:ok), response.body
      today_by_id = response.parsed_body.fetch("data").index_by { |row| row["id"] }
      expect(today_by_id.fetch(w2_to_1099.id)["employment_type"]).to eq("contractor")
      expect(today_by_id.fetch(contractor_to_w2.id)["employment_type"]).to eq("hourly")

      # With rates_on=2026-06-27 (period end date), picker matches server validation for June 14-27
      get "/api/v1/client/employees", params: { status: "active", per_page: 200, rates_on: "2026-06-27" }
      expect(response).to have_http_status(:ok), response.body
      june_by_id = response.parsed_body.fetch("data").index_by { |row| row["id"] }
      expect(june_by_id.fetch(w2_to_1099.id)["employment_type"]).to eq("hourly")
      expect(june_by_id.fetch(contractor_to_w2.id)).to include("employment_type" => "contractor", "contractor_pay_type" => "hourly")

      # Malformed and out-of-range rates_on values are refused (422)
      get "/api/v1/client/employees", params: { status: "active", rates_on: "not-a-date" }
      expect(response).to have_http_status(:unprocessable_entity)

      get "/api/v1/client/employees", params: { status: "active", rates_on: "9999-12-31" }
      expect(response).to have_http_status(:unprocessable_entity)

      # Valid ISO date that is NOT an open submittable period end date is refused (422)
      get "/api/v1/client/employees", params: { status: "active", rates_on: "2026-06-26" }
      expect(response).to have_http_status(:unprocessable_entity)

      # Client viewer is refused rates_on (403) while omitted param keeps today's behavior unchanged
      viewer = create(:user, organization: organization, company: company, role: "client", client_access_level: "viewer")
      CompanyAssignment.create!(user: viewer, company: company)
      stub_portal_user(Api::V1::Client::EmployeesController, viewer, company)

      get "/api/v1/client/employees", params: { status: "active", rates_on: "2026-06-27" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("client_view_only")

      get "/api/v1/client/employees", params: { status: "active", per_page: 200 }
      expect(response).to have_http_status(:ok), response.body
      viewer_today_by_id = response.parsed_body.fetch("data").index_by { |row| row["id"] }
      expect(viewer_today_by_id.fetch(w2_to_1099.id)["employment_type"]).to eq("contractor")
      expect(viewer_today_by_id.fetch(contractor_to_w2.id)["employment_type"]).to eq("hourly")

      # Admin endpoint accepts a company period end date and refuses out-of-range / malformed / unrelated dates
      stub_portal_user(Api::V1::Admin::EmployeesController, staff, company)
      get "/api/v1/admin/employees", params: { status: "active", per_page: 200, rates_on: "2026-06-27" }
      expect(response).to have_http_status(:ok), response.body
      admin_june_by_id = response.parsed_body.fetch("data").index_by { |row| row["id"] }
      expect(admin_june_by_id.fetch(w2_to_1099.id)["employment_type"]).to eq("hourly")
      expect(admin_june_by_id.fetch(contractor_to_w2.id)["employment_type"]).to eq("contractor")

      get "/api/v1/admin/employees", params: { status: "active", rates_on: "9999-12-31" }
      expect(response).to have_http_status(:unprocessable_entity)

      get "/api/v1/admin/employees", params: { status: "active", rates_on: "not-a-date" }
      expect(response).to have_http_status(:unprocessable_entity)

      # Restore client manager stub for remaining submission assertions
      stub_portal_user(Api::V1::Client::EmployeesController, client_user, company)

      # Direction 1 (W-2 in June -> 1099 in July): June submission without workweek is rejected, with workweek succeeds
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "45.00", week2: "35.00", target: w2_to_1099),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: w2_to_1099.id, employee_wage_rate_id: w2_to_1099_rate.id, hours: "6.50" }
             ].to_json
           }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1").join).to include("workweek")

      # Direction 2 (1099 in June -> W-2 in July): June submission accepts straight-time hours with no workweek and applies 0 OT
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "40.00", week2: "35.00", target: contractor_to_w2),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: contractor_to_w2.id, employee_wage_rate_id: contractor_to_w2_rate.id, hours: "6.50" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      sub_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: sub_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole).to include(
        "extra_hours_mode" => "straight_time",
        "is_contractor" => true,
        "gross_pay_delta" => "130.00"
      )
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.50", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      item = pay_period.reload.payroll_items.find_by!(employee: contractor_to_w2)
      expect(item.hours_worked).to eq(BigDecimal("81.50"))
      expect(item.overtime_hours).to eq(BigDecimal("0.00"))
      expect(item.gross_pay).to eq(BigDecimal("1630.00"))
    end

    it "matches saved gross pay to the exact cent on fractional rounding boundaries (0.01h + 0.05h @ $10.50 -> +$0.52)" do
      EmployeeCompensationChangeService.new(
        employee: employee,
        actor: staff,
        source: "spec",
        effective_on: Date.new(2026, 1, 1),
        pay_rate: BigDecimal("10.50"),
        wage_rate_edits: [ { id: primary_rate.id, rate: BigDecimal("10.50") } ]
      ).call!

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "0.01", week2: "0.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "0.05", workweek: 1 }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      # Baseline line: round(0.01 * 10.50) = 0.11; new line: round(0.06 * 10.50) = 0.63; delta = 0.52 (not 0.53)
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole).to include(
        "gross_pay_delta" => "0.52"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "0.05", workweek: 1, preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      expect(item.gross_pay).to eq(BigDecimal("0.63"))
      expect(item.custom_columns_data.dig("client_change_evidence", "gross_pay_delta")).to eq("0.52")
    end

    it "applies two approved workweek extra-hours rows for the same employee cumulatively" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: workbook_upload(week1: "38.00", week2: "35.00"),
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "4.00", workweek: 1 },
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "6.50", workweek: 2 }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, hours: "4.00", workweek: 1, baseline_regular_hours: "73.0", baseline_overtime_hours: "0.0", preview_token: preview_token_for(response.parsed_body, 0), decision: "apply" },
               { change_index: 1, hours: "6.50", workweek: 2, baseline_regular_hours: "73.0", baseline_overtime_hours: "0.0", preview_token: preview_token_for(response.parsed_body, 1), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      # Week 1: 38 + 4 = 42 (40 reg / 2 OT); Week 2: 35 + 6.5 = 41.5 (40 reg / 1.5 OT)
      # Combined: 80.00 reg @ $20 ($1,600) + 3.50 OT @ $30 ($105) = $1,705.00 (+$245.00 over $1,460.00 baseline)
      expect(item.hours_worked).to eq(BigDecimal("80.00"))
      expect(item.overtime_hours).to eq(BigDecimal("3.50"))
      expect(item.gross_pay).to eq(BigDecimal("1705.00"))
      expect(item.custom_columns_data["client_change_evidence"]).to include(
        "delta_regular_hours" => "7.0",
        "delta_overtime_hours" => "3.5",
        "gross_pay_delta" => "245.00",
        "applied_regular_hours" => "80.0",
        "applied_overtime_hours" => "3.5"
      )
      expect(item.custom_columns_data.dig("client_change_evidence", "entries").size).to eq(2)
    end

    it "rejects workweek resolution when stored baseline differs from weekly split by even 0.01h" do
      expect do
        PayrollIntake::ExtraHoursPolicy.resolve_deltas!(
          mode: "workweek",
          baseline_regular: BigDecimal("39.99"),
          baseline_overtime: BigDecimal("0.00"),
          rate: BigDecimal("20.00"),
          hours: "0.01",
          workweek: 1,
          baseline_week1: BigDecimal("40.00"),
          baseline_week2: BigDecimal("0.00")
        )
      end.to raise_error(ArgumentError, /Weekly hours baseline no longer matches/)
    end
  end

  describe "weekly universal workbook (single workweek — no choice needed)" do
    let(:company) do
      create(
        :company,
        organization: organization,
        name: "Synthetic Weekly Co",
        pay_frequency: "weekly",
        payroll_intake_source_types: [ "cornerstone_workbook" ]
      )
    end
    let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
    let(:client_user) do
      user = create(:user, organization: organization, company: company, role: "client")
      CompanyAssignment.create!(user: user, company: company)
      user
    end
    let!(:workweek) do
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: staff,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday workweek"
      )
    end
    let!(:pay_period) do
      create(
        :pay_period,
        company: company,
        company_workweek: workweek,
        start_date: Date.new(2026, 6, 14),
        end_date: Date.new(2026, 6, 20),
        pay_date: Date.new(2026, 6, 26),
        status: "draft"
      )
    end
    let!(:employee) { create(:employee, company: company, first_name: "Weekly", last_name: "Worker", pay_rate: 20.00) }
    let!(:primary_rate) do
      employee.employee_wage_rates.find_by(is_primary: true) ||
        employee.employee_wage_rates.create!(label: "Primary", rate: 20.00, is_primary: true, active: true)
    end
    let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

    before do
      setup_tax_config(2026)
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 21))
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
    end

    it "auto-selects the single workweek without asking and recomputes OT across 40 hours" do
      csv_body = CSV.generate do |csv|
        csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
        csv << [ employee.id, employee.full_name, "38.00", "", "", "", "", "", "", "", "", "", "", "", "", "" ]
      end
      upload = portal_hours_upload(csv_body, period: pay_period, name: "weekly.xlsx")

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             payroll_workbook: upload,
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: primary_rate.id, hours: "5.00" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")
      expect(response.parsed_body.dig("data", "submissions", 0, "changes", 0)).to include("workweek" => 1)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "extra_hours_mode" => "workweek",
        "workweek" => 1,
        "needs_classification" => false,
        "resulting_regular_hours" => "40.0",
        "resulting_overtime_hours" => "3.0",
        "gross_pay_delta" => "130.00" # +2 reg ($40) + 3 OT ($90) = $130
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "5.00", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      expect(item.hours_worked).to eq(BigDecimal("40.00"))
      expect(item.overtime_hours).to eq(BigDecimal("3.00"))
      expect(item.gross_pay).to eq(BigDecimal("890.00")) # 40 * $20 + 3 * $30
    end
  end

  describe "source_reports company (MoSa Revel)" do
    let(:company) do
      create(
        :company,
        organization: organization,
        name: "Synthetic Source Reports Co",
        pay_frequency: "biweekly",
        payroll_intake_source_types: [ "mosa_revel" ],
        payroll_intake_settings: { "mosa_revel" => { "required_sources" => [ "revel_hours" ] } }
      )
    end
    let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
    let(:client_user) do
      user = create(:user, organization: organization, company: company, role: "client")
      CompanyAssignment.create!(user: user, company: company)
      user
    end
    let!(:pay_period) do
      create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 6, 14),
        end_date: Date.new(2026, 6, 27),
        pay_date: Date.new(2026, 7, 3),
        status: "draft"
      )
    end
    let!(:workweek) do
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: pay_period.start_date.wday,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: staff,
        confirmed_at: Time.current,
        notes: "Confirmed workweek"
      )
    end
    let!(:employee) { create(:employee, company: company, first_name: "Avery", last_name: "Example", pay_rate: 20.00) }
    let!(:job) { create(:employee_wage_rate, employee: employee, label: "Service", rate: 20.00, is_primary: true) }
    let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

    before do
      setup_tax_config(2026)
      allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
      stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
      stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
    end

    def revel_pdf_upload(regular:, overtime:)
      bytes = File.binread(build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: regular, overtime_hours: overtime, regular_pay: 9999 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      ))
      portal_upload("revel.pdf", bytes, pdf_mime)
    end

    it "applies 4 regular + 2.5 OT extra hours: +4 reg, +2.5 OT, gross +$80 + $75 (+$155.00) at $20/hr" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 70, overtime: 2),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: job.id, regular_hours: "4", overtime_hours: "2.5" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body

      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include(
        "extra_hours_mode" => "split",
        "regular_hours" => "4",
        "overtime_hours" => "2.5",
        "needs_classification" => false,
        "delta_regular_hours" => "4.0",
        "delta_overtime_hours" => "2.5",
        "resulting_regular_hours" => "74.0",
        "resulting_overtime_hours" => "4.5",
        "gross_pay_delta" => "155.00"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, regular_hours: "4", overtime_hours: "2.5", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      # Baseline: 70 reg ($1,400) + 2 OT ($60) = $1,460.00
      # Extra: +4 reg ($80) + 2.5 OT ($75) = +$155.00 -> $1,615.00 gross
      expect(item.hours_worked).to eq(BigDecimal("74.00"))
      expect(item.overtime_hours).to eq(BigDecimal("4.50"))
      expect(item.gross_pay).to eq(BigDecimal("1615.00"))
      expect(item.wage_rate_hours.sole).to include("regular_hours" => 74.0, "overtime_hours" => 4.5)
      expect(item.custom_columns_data["client_change_evidence"]).to include(
        "hours_mode" => "split",
        "delta_regular_hours" => "4.0",
        "delta_overtime_hours" => "2.5",
        "gross_pay_delta" => "155.00",
        "applied_regular_hours" => "74.0",
        "applied_overtime_hours" => "4.5"
      )
    end

    it "rejects bare hours without regular/overtime split on source_reports portal submissions and legacy pending apply" do
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 70, overtime: 2),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: job.id, hours: "6.5" }
             ].to_json
           }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1").join).to include("regular hours")

      # Legacy pending submission with no split forces staff to choose
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 70, overtime: 2),
             workbook_choice: "none",
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      submission = PayrollSubmission.find(response.parsed_body.dig("data", "submissions", 0, "id"))
      submission.update_columns(
        no_changes: false,
        change_rows: [
          {
            "kind" => "extra_hours",
            "employee_id" => employee.id,
            "employee_wage_rate_id" => job.id,
            "wage_rate" => "20.0",
            "wage_rate_label" => "Service",
            "hours" => "6.5"
          }
        ]
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission.id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole).to include("needs_classification" => true)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, hours: "6.5", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Split")
    end

    it "restores baseline overtime and job allocations exactly when a replacement revision withdraws nonzero client OT" do
      # Include the second worker in the first file, then omit them from the corrected file.
      absent_worker = create(:employee, company: company, first_name: "Baseline", last_name: "Absent", pay_rate: 20.00)
      absent_job = create(:employee_wage_rate, employee: absent_worker, label: "Support", rate: 20.00, is_primary: true)
      create(:payroll_item,
                                    company: company,
                                    pay_period: pay_period,
                                    employee: absent_worker,
                                    pay_rate: 20.00,
                                    hours_worked: 2.0,
                                    overtime_hours: 1.0,
                                    import_source: "mosa_revel",
                                    wage_rate_hours: [
                                      { employee_wage_rate_id: absent_job.id, label: "Support", rate: 20.0, regular_hours: 2.0, overtime_hours: 1.0, holiday_hours: 0.0, pto_hours: 0.0, is_primary: true, active: true }
                                    ])
      pdf_bytes = File.binread(build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 70, overtime_hours: 2, regular_pay: 9999 },
          { name: "Absent, Baseline", regular_hours: 2, overtime_hours: 1, regular_pay: 40 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      ))

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: portal_upload("revel.pdf", pdf_bytes, pdf_mime),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: job.id, regular_hours: "4", overtime_hours: "2.5" },
               { kind: "extra_hours", employee_id: absent_worker.id, employee_wage_rate_id: absent_job.id, regular_hours: "3", overtime_hours: "1.5" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      rev1_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev1_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      first_package_id = response.parsed_body.dig("source_package", "package_id")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "2.5", preview_token: preview_token_for(response.parsed_body, 0), decision: "apply" },
               { change_index: 1, regular_hours: "3", overtime_hours: "1.5", preview_token: preview_token_for(response.parsed_body, 1), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      present_item = pay_period.reload.payroll_items.find_by!(employee: employee)
      absent_item = pay_period.payroll_items.find_by!(employee: absent_worker)
      expect(present_item.hours_worked).to eq(BigDecimal("74.00"))
      expect(present_item.overtime_hours).to eq(BigDecimal("4.50"))
      expect(absent_item.hours_worked).to eq(BigDecimal("5.00"))
      expect(absent_item.overtime_hours).to eq(BigDecimal("2.50"))

      # The replacement file omits the second worker and withdraws both extra-hours changes.
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             based_on_revision: 1,
             revel_payroll: revel_pdf_upload(regular: 70, overtime: 2),
             workbook_choice: "none",
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      rev2_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev2_id, supersedes_package_id: first_package_id,
           supersession_reason: "Corrected source hours" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             confirmed_extra_hours_removal_employee_ids: [ employee.id, absent_worker.id ],
             reviewed_changes: []
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      present_item.reload
      absent_item.reload
      expect(present_item.hours_worked).to eq(BigDecimal("70.00"))
      expect(present_item.overtime_hours).to eq(BigDecimal("2.00"))
      expect(present_item.gross_pay).to eq(BigDecimal("1460.00"))
      expect(present_item.wage_rate_hours).to eq([])
      expect(present_item.custom_columns_data["client_change_evidence"]).to be_nil

      expect(absent_item.hours_worked).to eq(BigDecimal("2.00"))
      expect(absent_item.overtime_hours).to eq(BigDecimal("1.00"))
      expect(absent_item.gross_pay).to eq(BigDecimal("70.00"))
      expect(absent_item.wage_rate_hours).to be_empty
      expect(absent_item.custom_columns_data["client_change_evidence"]).to be_nil
    end

    it "matches preview, evidence, and saved gross to the exact cent for fractional rates ($20.125/hr -> $20.13, 2 OT -> +$60.39, $865.59 gross)" do
      # Schema stores scale: 6 rates (e.g. imported/legacy rates like $20.125/hr).
      # PayrollItem#wage_rate_hours= rounds the rate to $20.13 (currency cents),
      # so 40 reg = $805.20 and +2 OT = +$60.39 -> $865.59 saved gross.
      employee.update_columns(pay_rate: BigDecimal("20.125"))
      employee.employee_compensation_changes.update_all(pay_rate: BigDecimal("20.125"))
      job.update_columns(rate: BigDecimal("20.125"))
      job.employee_wage_rate_versions.update_all(rate: BigDecimal("20.125"))

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 40, overtime: 0),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: job.id, regular_hours: "0", overtime_hours: "2" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole).to include(
        "wage_rate" => "20.125",
        "gross_pay_delta" => "60.39"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             confirm_client_changes: true,
             reviewed_changes: [ { change_index: 0, regular_hours: "0", overtime_hours: "2", preview_token: preview_token_for, decision: "apply" } ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      expect(item.hours_worked).to eq(BigDecimal("40.00"))
      expect(item.overtime_hours).to eq(BigDecimal("2.00"))
      expect(item.gross_pay).to eq(BigDecimal("865.59"))
      expect(item.custom_columns_data.dig("client_change_evidence", "gross_pay_delta")).to eq("60.39")
    end

    it "rejects applying a regular/OT split when worksheet hours changed between preview and apply" do
      manual_worker = create(:employee, company: company, first_name: "Drift", last_name: "Worker", pay_rate: 20.00)
      manual_job = create(:employee_wage_rate, employee: manual_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(manual_worker, pay_period)
      item.save!
      original_inputs = item.attributes.except("id", "created_at", "updated_at")

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 40, overtime: 0),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: manual_worker.id, employee_wage_rate_id: manual_job.id, regular_hours: "4", overtime_hours: "0" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      prefill = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(prefill).to include("baseline_regular_hours" => "0.0", "resulting_regular_hours" => "4.0")
      import_id = response.parsed_body.fetch("import_id")
      rates_shown = response.parsed_body.fetch("rates_shown")
      selection_id = response.parsed_body.dig("portal_source", "selection_id")
      tab_a_token = prefill.fetch("preview_token")

      # Opening the same unchanged import in another reviewer's tab reuses the token without invalidating Tab A
      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("client_change_prefill", "rows").sole.fetch("preview_token")).to eq(tab_a_token)

      # Worksheet changes from blank to 31 regular between preview and apply
      stub_portal_user(Api::V1::Admin::PayrollItemsController, staff, company)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{item.id}",
            params: { payroll_item: { hours_worked: 31 } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      # Before current_import rotates the token, sending tab_a_token WITHOUT echoed baseline fields
      # is still rejected against the stored preview baseline
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ manual_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "0", preview_token: tab_a_token, decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include(manual_worker.full_name, "payroll worksheet")
      expect(item.reload.hours_worked).to eq(BigDecimal("31.00"))

      refusal = response.parsed_body.fetch("error")

      # Stale apply echoing the old preview baseline is also rejected
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ manual_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "0", baseline_regular_hours: "0.0", baseline_overtime_hours: "0.0", preview_token: tab_a_token, decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(refusal)
      expect(item.reload.hours_worked).to eq(BigDecimal("31.00"))

      # A fresh preview gives staff the same refusal.
      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"
      expect(response).to have_http_status(:ok), response.body
      refreshed = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(refreshed.fetch("error")).to eq(refusal)
      expect(refreshed.fetch("preview_token")).not_to eq(tab_a_token)
      item.update_columns(original_inputs)
      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"
      expect(response).to have_http_status(:ok), response.body
      refreshed = response.parsed_body.dig("client_change_prefill", "rows").sole
      expect(refreshed).to include("baseline_regular_hours" => "0.0", "resulting_regular_hours" => "4.0")
      tab_b_token = refreshed.fetch("preview_token")
      expect(tab_b_token).not_to eq(tab_a_token)

      # Stale Tab A (holding tab_a_token, even without sending baseline fields) is refused after Tab B refreshed
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ manual_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "0", preview_token: tab_a_token, decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Preview again")
      expect(item.reload.hours_worked).to eq(0)

      # Fresh Tab B has the current token and can add the hours.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ manual_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "0", baseline_regular_hours: "0.0", baseline_overtime_hours: "0.0", preview_token: tab_b_token, decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(item.reload.hours_worked).to eq(BigDecimal("4.00"))
    end

    it "fails closed with 422 when stored preview baseline is missing (e.g. pre-deploy preview)" do
      manual_worker = create(:employee, company: company, first_name: "Legacy", last_name: "Preview", pay_rate: 20.00)
      manual_job = create(:employee_wage_rate, employee: manual_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(manual_worker, pay_period)
      item.save!

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 40, overtime: 0),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: manual_worker.id, employee_wage_rate_id: manual_job.id, regular_hours: "4", overtime_hours: "0" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      import_id = response.parsed_body.fetch("import_id")
      rates_shown = response.parsed_body.fetch("rates_shown")
      selection_id = response.parsed_body.dig("portal_source", "selection_id")
      issued_token = preview_token_for

      # Simulate a pre-deploy preview record without stored previewed_extra_hours_baselines
      import_record = PayrollImportRecord.find(import_id)
      import_record.update_columns(raw_data: import_record.raw_data.except("previewed_extra_hours_baselines"))

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: import_id, rates_shown: rates_shown,
             portal_source_id: selection_id,
             force_overwrite: true,
             overwrite_employee_ids: [ manual_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "0", preview_token: issued_token, decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Preview baseline is missing", "Preview again")
      expect(item.reload.hours_worked).to eq(0)
    end

    it "does not clobber a concurrently saved confirmed tip treatment when current_import persists preview baselines" do
      manual_worker = create(:employee, company: company, first_name: "Tip", last_name: "Race", pay_rate: 20.00)
      manual_job = create(:employee_wage_rate, employee: manual_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      item = create(:payroll_item, company: company, pay_period: pay_period, employee: manual_worker,
                    pay_rate: 20.00, hours_worked: 30.0, overtime_hours: 0.0, import_source: nil)

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 40, overtime: 0),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: manual_worker.id, employee_wage_rate_id: manual_job.id, regular_hours: "4", overtime_hours: "0" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      import_id = response.parsed_body.fetch("import_id")
      rates_shown = response.parsed_body.fetch("rates_shown")

      # Seed confirmed "tips not already paid" in raw_data, then change worksheet 30 -> 31
      # so current_import must persist a refreshed baseline & token.
      record = PayrollImportRecord.find(import_id)
      record.update_columns(raw_data: record.raw_data.merge(
        "tips_paid_out_from_tips" => false,
        "tip_treatment_confirmed" => { "source" => "review", "user_id" => staff.id, "at" => 5.minutes.ago.iso8601 }
      ))
      item.update_columns(hours_worked: BigDecimal("31.00"))

      # Interleave: current_import loads a stale import_record copy (tips_paid_out_from_tips: false),
      # then another request confirms tips_paid_out_from_tips: true before current_import persists baselines.
      stale_record = PayrollImportRecord.find(import_id)
      confirmed_at = Time.current.iso8601
      allow(PayrollImport::CurrentReview).to receive(:import_record_for).and_wrap_original do |_orig, *_args|
        PayrollImportRecord.where(id: import_id).update_all(
          raw_data: stale_record.raw_data.merge(
            "tips_paid_out_from_tips" => true,
            "tip_treatment_confirmed" => { "source" => "review", "user_id" => staff.id, "at" => confirmed_at }
          )
        )
        stale_record
      end

      get "/api/v1/admin/pay_periods/#{pay_period.id}/current_import"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("preview", "tips_paid_out_from_tips")).to be(true)
      expect(response.parsed_body.dig("preview", "tip_treatment_confirmed")).to be(true)

      persisted = PayrollImportRecord.find(import_id).raw_data
      expect(persisted["tips_paid_out_from_tips"]).to be(true)
      expect(persisted.dig("tip_treatment_confirmed", "at")).to eq(confirmed_at)
      expect(persisted.dig("previewed_extra_hours_baselines", "#{submission_id}:0", "baseline_regular_hours")).to eq("31.0")
    end

    it "preserves client regular-hours evidence when staff edit only overtime, so a later revision removes regular hours without losing the staff OT edit" do
      alloc_worker = create(:employee, company: company, first_name: "Alloc", last_name: "OnlyOT", pay_rate: 20.00)
      alloc_job = create(:employee_wage_rate, employee: alloc_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      alloc_item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(alloc_worker, pay_period).tap(&:save!)

      flat_worker = create(:employee, company: company, first_name: "Flat", last_name: "OnlyOT", pay_rate: 20.00)
      flat_job = create(:employee_wage_rate, employee: flat_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      flat_item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(flat_worker, pay_period).tap(&:save!)

      pdf_bytes = File.binread(build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, overtime_hours: 0, regular_pay: 800 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      ))

      # Revision 1: client adds +4 regular + 2 OT for each worker with a blank paycheck
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: portal_upload("revel.pdf", pdf_bytes, pdf_mime),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: alloc_worker.id, employee_wage_rate_id: alloc_job.id, regular_hours: "4", overtime_hours: "2" },
               { kind: "extra_hours", employee_id: flat_worker.id, employee_wage_rate_id: flat_job.id, regular_hours: "4", overtime_hours: "2" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      rev1_id = response.parsed_body.dig("data", "submissions", 0, "id")
      rev1_doc_id = response.parsed_body.dig("data", "submissions", 0, "documents", 0, "document", "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev1_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             force_overwrite: true,
             overwrite_employee_ids: [ alloc_worker.id, flat_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "2", preview_token: preview_token_for(response.parsed_body, 0), decision: "apply" },
               { change_index: 1, regular_hours: "4", overtime_hours: "2", preview_token: preview_token_for(response.parsed_body, 1), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      expect(alloc_item.reload).to have_attributes(hours_worked: BigDecimal("4.00"), overtime_hours: BigDecimal("2.00"))
      expect(flat_item.reload).to have_attributes(hours_worked: BigDecimal("4.00"), overtime_hours: BigDecimal("2.00"))

      # Staff edits ONLY overtime to 3.0 (via job allocations on alloc_worker, and via flat field on flat_worker)
      stub_portal_user(Api::V1::Admin::PayrollItemsController, staff, company)
      edited_allocations = alloc_item.wage_rate_hours.map { |entry| entry.merge("overtime_hours" => 3.0) }
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{alloc_item.id}",
            params: { payroll_item: { wage_rate_hours: edited_allocations } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{flat_item.id}",
            params: { payroll_item: { overtime_hours: 3.0 } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      [ alloc_item.reload, flat_item.reload ].each do |updated|
        evidence = updated.custom_columns_data["client_change_evidence"]
        expect(evidence).to include(
          "kind" => "extra_hours",
          "baseline_regular_hours" => "0.0",
          "applied_regular_hours" => "4.0",
          "baseline_overtime_hours" => "3.0",
          "applied_overtime_hours" => "3.0",
          "delta_regular_hours" => "4.0",
          "delta_overtime_hours" => "0.0",
          "reviewed_value" => "4"
        )
      end

      # Revision 2 drops both extra-hours entries (keeping byte-identical PDF)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             based_on_revision: 1,
             keep_document_ids: [ rev1_doc_id ],
             workbook_choice: "none",
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      rev2_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev2_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             force_overwrite: true,
             overwrite_employee_ids: [ alloc_worker.id, flat_worker.id ],
             confirm_client_changes: true,
             confirmed_extra_hours_removal_employee_ids: [ alloc_worker.id, flat_worker.id ],
             reviewed_changes: []
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      # Client's 4 regular hours are removed (restoring zero regular), while staff's 3.00 OT edit is preserved ($90.00 gross)
      [ alloc_item.reload, flat_item.reload ].each do |restored|
        expect(restored.hours_worked).to eq(BigDecimal("0.00"))
        expect(restored.overtime_hours).to eq(BigDecimal("3.00"))
        expect(restored.gross_pay).to eq(BigDecimal("90.00"))
        expect(restored.custom_columns_data["client_change_evidence"]).to be_nil
      end
      expect(alloc_item.wage_rate_hours.sole).to include("regular_hours" => 0.0, "overtime_hours" => 3.0)
      expect(flat_item.wage_rate_hours).to eq([])
    end

    it "preserves client overtime evidence when staff edit only regular hours (flat or via job allocations), so withdrawal keeps regular and removes client OT" do
      flat_worker = create(:employee, company: company, first_name: "Flat", last_name: "OnlyReg", pay_rate: 20.00)
      flat_job = create(:employee_wage_rate, employee: flat_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      flat_item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(flat_worker, pay_period).tap(&:save!)

      alloc_worker = create(:employee, company: company, first_name: "Alloc", last_name: "OnlyReg", pay_rate: 20.00)
      alloc_job = create(:employee_wage_rate, employee: alloc_worker, label: "Maintenance", rate: 20.00, is_primary: true)
      alloc_item = PayrollSubmissions::ExtraHoursPaycheck.blank_item(alloc_worker, pay_period).tap(&:save!)

      ordinary_worker = create(:employee, company: company, first_name: "Plain", last_name: "Worker", pay_rate: 20.00)
      ordinary_item = create(:payroll_item, company: company, pay_period: pay_period, employee: ordinary_worker,
                             pay_rate: 20.00, hours_worked: 30.0, overtime_hours: 0.0, import_source: nil, custom_columns_data: {})

      pdf_bytes = File.binread(build_revel_pdf(
        [ { name: "Example, Avery", regular_hours: 40, overtime_hours: 0, regular_pay: 800 } ],
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      ))

      # Revision 1: client adds +4 regular + 2 OT for each worker with a blank paycheck
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: portal_upload("revel.pdf", pdf_bytes, pdf_mime),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: flat_worker.id, employee_wage_rate_id: flat_job.id, regular_hours: "4", overtime_hours: "2" },
               { kind: "extra_hours", employee_id: alloc_worker.id, employee_wage_rate_id: alloc_job.id, regular_hours: "4", overtime_hours: "2" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      rev1_id = response.parsed_body.dig("data", "submissions", 0, "id")
      rev1_doc_id = response.parsed_body.dig("data", "submissions", 0, "documents", 0, "document", "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev1_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             force_overwrite: true,
             overwrite_employee_ids: [ alloc_worker.id, flat_worker.id ],
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "4", overtime_hours: "2", preview_token: preview_token_for(response.parsed_body, 0), decision: "apply" },
               { change_index: 1, regular_hours: "4", overtime_hours: "2", preview_token: preview_token_for(response.parsed_body, 1), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      expect(flat_item.reload).to have_attributes(hours_worked: BigDecimal("4.00"), overtime_hours: BigDecimal("2.00"))
      expect(alloc_item.reload).to have_attributes(hours_worked: BigDecimal("4.00"), overtime_hours: BigDecimal("2.00"))

      # Staff edit ONLY regular hours 34 -> 35 (flat on flat_worker, via wage_rate_hours on alloc_worker)
      stub_portal_user(Api::V1::Admin::PayrollItemsController, staff, company)
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{flat_item.id}",
            params: { payroll_item: { hours_worked: 35.0 } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      edited_allocations = alloc_item.wage_rate_hours.map { |entry| entry.merge("regular_hours" => 35.0) }
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{alloc_item.id}",
            params: { payroll_item: { wage_rate_hours: edited_allocations } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      [ flat_item.reload, alloc_item.reload ].each do |updated|
        evidence = updated.custom_columns_data["client_change_evidence"]
        expect(evidence).to include(
          "kind" => "extra_hours",
          "baseline_regular_hours" => "35.0",
          "applied_regular_hours" => "35.0",
          "baseline_overtime_hours" => "0.0",
          "applied_overtime_hours" => "2.0",
          "delta_regular_hours" => "0.0",
          "delta_overtime_hours" => "2.0",
          "reviewed_value" => "2"
        )
        expect(evidence["applied_hours"]).to include("hours_worked" => "35.0", "overtime_hours" => "2.0")
      end

      # Ordinary regular-hours edit without client changes preserves explicit null key shape like main
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{ordinary_item.id}",
            params: { payroll_item: { hours_worked: 31.0 } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(ordinary_item.reload.custom_columns_data.key?("client_change_evidence")).to be(true)
      expect(ordinary_item.custom_columns_data["client_change_evidence"]).to be_nil

      # Revision 2 drops both extra-hours entries (keeping byte-identical PDF)
      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             based_on_revision: 1,
             keep_document_ids: [ rev1_doc_id ],
             workbook_choice: "none",
             no_changes: "true",
             changes: "[]"
           }
      expect(response).to have_http_status(:created), response.body
      rev2_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: rev2_id }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             force_overwrite: true,
             overwrite_employee_ids: [ alloc_worker.id, flat_worker.id ],
             confirm_client_changes: true,
             confirmed_extra_hours_removal_employee_ids: [ alloc_worker.id, flat_worker.id ],
             reviewed_changes: []
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      # Staff's 35.00 regular edit is kept, client's 2.00 OT is removed -> $700.00 gross at $20/hr
      [ flat_item.reload, alloc_item.reload ].each do |restored|
        expect(restored.hours_worked).to eq(BigDecimal("35.00"))
        expect(restored.overtime_hours).to eq(BigDecimal("0.00"))
        expect(restored.gross_pay).to eq(BigDecimal("700.00"))
        expect(restored.custom_columns_data["client_change_evidence"]).to be_nil
      end
      expect(flat_item.wage_rate_hours).to eq([])
      expect(alloc_item.wage_rate_hours.sole).to include("regular_hours" => 35.0, "overtime_hours" => 0.0)
    end

    it "applies two approved split extra-hours rows for the same employee cumulatively across jobs" do
      second_job = create(:employee_wage_rate, employee: employee, label: "Bar", rate: 30.00)

      post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
           params: {
             revel_payroll: revel_pdf_upload(regular: 70, overtime: 2),
             workbook_choice: "none",
             no_changes: "false",
             changes: [
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: job.id, regular_hours: "2", overtime_hours: "0.5" },
               { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: second_job.id, regular_hours: "1", overtime_hours: "1.5" }
             ].to_json
           }
      expect(response).to have_http_status(:created), response.body
      submission_id = response.parsed_body.dig("data", "submissions", 0, "id")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
           params: {
             import_id: response.parsed_body.fetch("import_id"), rates_shown: response.parsed_body.fetch("rates_shown"),
             portal_source_id: response.parsed_body.dig("portal_source", "selection_id"),
             wage_rate_choices: { employee.id.to_s => job.id },
             confirm_client_changes: true,
             reviewed_changes: [
               { change_index: 0, regular_hours: "2", overtime_hours: "0.5", baseline_regular_hours: "70.0", baseline_overtime_hours: "2.0", preview_token: preview_token_for(response.parsed_body, 0), decision: "apply" },
               { change_index: 1, regular_hours: "1", overtime_hours: "1.5", baseline_regular_hours: "70.0", baseline_overtime_hours: "2.0", preview_token: preview_token_for(response.parsed_body, 1), decision: "apply" }
             ]
           },
           as: :json
      expect(response).to have_http_status(:ok), response.body

      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      # Baseline: 70 reg ($1,400) + 2 OT ($60) = $1,460.00
      # Row 0 (Job A @ $20): +2 reg ($40) + 0.5 OT ($15) = +$55.00
      # Row 1 (Job B @ $30): +1 reg ($30) + 1.5 OT ($67.50) = +$97.50
      # Total: 73.00 reg / 4.00 OT / $1,612.50 gross (+$152.50)
      expect(item.hours_worked).to eq(BigDecimal("73.00"))
      expect(item.overtime_hours).to eq(BigDecimal("4.00"))
      expect(item.gross_pay).to eq(BigDecimal("1612.50"))
      expect(item.wage_rate_hours).to contain_exactly(
        include("employee_wage_rate_id" => job.id, "regular_hours" => 72.0, "overtime_hours" => 2.5),
        include("employee_wage_rate_id" => second_job.id, "regular_hours" => 1.0, "overtime_hours" => 1.5)
      )
      expect(item.custom_columns_data["client_change_evidence"]).to include(
        "delta_regular_hours" => "3.0",
        "delta_overtime_hours" => "2.0",
        "gross_pay_delta" => "152.50"
      )
      expect(item.custom_columns_data.dig("client_change_evidence", "entries").size).to eq(2)
    end
  end
end
