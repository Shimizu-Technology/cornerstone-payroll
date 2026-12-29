# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayrollHistory", type: :request do
  let!(:company) { create(:company, historical_payroll_enabled: false) }
  let!(:admin) { create(:user, company: company, organization: company.organization, role: "admin", name: "Payroll Admin") }
  let(:current_actor) { admin }

  before do
    [
      Api::V1::Admin::PayrollHistoryController,
      Api::V1::Admin::ImportedPayPeriodsController
    ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user).and_return(current_actor)
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
    end
  end

  def create_batch(company:, status:, suffix:, actor: admin)
    HistoricalImportBatch.create!(
      company: company,
      source_label: "QuickBooks #{suffix}",
      bundle_digest: "bundle-#{suffix}",
      importer_version: "quickbooks-online-payroll-v5",
      status: status,
      locked_at: status == "locked" ? Time.zone.parse("2024-03-20 09:00") : nil,
      locked_by: status == "locked" ? actor : nil
    )
  end

  def create_historical_period(batch:, suffix:, pay_date:, period_type: "regular", totals: {})
    HistoricalPayPeriod.create!(
      historical_import_batch: batch,
      company: batch.company,
      external_key: "period-#{suffix}",
      source_label: "Payroll #{suffix}",
      start_date: pay_date - 13.days,
      end_date: pay_date - 5.days,
      pay_date: pay_date,
      paycheck_count: 1,
      period_type: period_type,
      totals: { "gross_pay" => "1200.50", "net_pay" => "925.25" }.merge(totals)
    )
  end

  def create_historical_paycheck(batch:, period:, suffix:, employee: nil)
    worker = HistoricalWorker.create!(
      historical_import_batch: batch,
      company: batch.company,
      employee: employee,
      external_key: "worker-#{suffix}",
      source_name: "Worker, #{suffix}",
      normalized_name: "worker #{suffix.downcase}",
      source_status: "active",
      mapping_status: employee ? "exact_match" : "archive_only"
    )
    HistoricalPaycheck.create!(
      historical_import_batch: batch,
      historical_pay_period: period,
      historical_worker: worker,
      company: batch.company,
      employee: employee,
      external_key: "check-#{suffix}",
      source_employee_name: "Worker, #{suffix}",
      source_row_number: 1,
      source_status: "paid",
      reconciliation_status: employee ? "matched" : "unmatched",
      period_start: period.start_date,
      period_end: period.end_date,
      pay_date: period.pay_date,
      hours_total: 80,
      gross_pay: 1200.50,
      adjusted_gross: 1200.50,
      employee_taxes: 200,
      federal_income_tax: 100,
      social_security_tax: 75,
      medicare_tax: 25,
      after_tax_deductions: 75.25,
      net_pay: 925.25,
      total_payroll_cost: 1300,
      source_metadata: { "private" => "must-not-leak", "storage_key" => "secret/path" }
    )
  end

  it "interleaves native payroll with only locked regular QuickBooks periods" do
    employee = create(:employee, company: company)
    native = create(:pay_period, :committed, company: company, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 14), pay_date: Date.new(2024, 1, 19), committed_by_id: admin.id)
    create(:payroll_item, pay_period: native, employee: employee, gross_pay: 900, net_pay: 700)

    locked = create_batch(company: company, status: "locked", suffix: "locked")
    imported = create_historical_period(batch: locked, suffix: "locked", pay_date: Date.new(2024, 2, 2))
    create_historical_paycheck(batch: locked, period: imported, suffix: "Locked", employee: employee)
    create_historical_period(batch: locked, suffix: "opening", pay_date: Date.new(2023, 12, 31), period_type: "opening_summary")
    applied = create_batch(company: company, status: "applied", suffix: "applied")
    create_historical_period(batch: applied, suffix: "applied", pay_date: Date.new(2024, 2, 16))

    get "/api/v1/admin/payroll_history"

    expect(response).to have_http_status(:ok), response.body
    records = response.parsed_body.fetch("data")
    expect(records.map { |record| record.fetch("key") }).to eq([ "imported:#{imported.id}", "native:#{native.id}" ])
    expect(records.first).to include(
      "status" => "locked",
      "total_gross" => 1200.5,
      "total_net" => 925.25,
      "employee_count" => 1,
      "capabilities" => include("view" => true, "edit" => false, "delete" => false, "run" => false)
    )
    expect(records.first.dig("source", "label")).to eq("QuickBooks import")
    expect(records.second.dig("source", "label")).to eq("Cornerstone")
    expect(response.parsed_body.fetch("meta")).to include(
      "total_count" => 2,
      "statuses" => include("locked" => 1, "committed" => 1),
      "years" => [ 2024 ]
    )
  end

  it "excludes disposed empty legacy items from native period headcount" do
    period = create(:pay_period, :committed, company: company)
    paid_employee = create(:employee, company: company)
    unpaid_employee = create(:employee, company: company)
    create(:payroll_item, pay_period: period, employee: paid_employee, hours_worked: 40, gross_pay: 600, net_pay: 500)
    empty = create(:payroll_item, pay_period: period, employee: unpaid_employee, hours_worked: 0)
    entry = PayrollItemLegacyDispositionService.preview(company_id: company.id)
      .find { |row| row[:payroll_item_id] == empty.id }
      .slice(:payroll_item_id, :evidence_digest)
    PayrollItemLegacyDispositionService.apply!(company_id: company.id, actor: admin, entries: [ entry ])

    get "/api/v1/admin/payroll_history"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").sole).to include(
      "employee_count" => 1, "total_gross" => 600.0, "total_net" => 500.0
    )
  end

  it "returns the staff approval summary only on approved native runs" do
    company.update!(client_payroll_approval_required: true)
    period = create(:pay_period, :approved, company: company)
    now = Time.current.change(usec: 0)
    period.payroll_review_packages.create!(company: company, revision: 1, schema_version: 1,
      calculation_checksum: "a" * 64, calculation_snapshot: {}, source_manifest: {}, generated_at: now, published_at: now)
    locked = create_batch(company: company, status: "locked", suffix: "approval")
    create_historical_period(batch: locked, suffix: "approval", pay_date: Date.new(2024, 2, 2))

    get "/api/v1/admin/payroll_history"

    expect(response).to have_http_status(:ok), response.body
    records = response.parsed_body.fetch("data")
    native = records.find { |row| row["record_type"] == "native" }
    expect(native).to include("client_payroll_approval_required" => true)
    expect(native.fetch("payroll_review")).to eq(
      "status" => "pending", "published_at" => now.as_json, "approval_method" => nil, "change_request_open" => false
    )
    imported = records.find { |row| row["record_type"] == "imported" }
    expect(imported.keys).not_to include("client_payroll_approval_required", "payroll_review")
  end

  it "filters and paginates the union on the server" do
    batch = create_batch(company: company, status: "locked", suffix: "filters")
    first = create_historical_period(batch: batch, suffix: "Alpha", pay_date: Date.new(2023, 12, 22))
    second = create_historical_period(batch: batch, suffix: "Beta", pay_date: Date.new(2024, 1, 5))

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks", status: "locked", year: 2024, search: "Beta", page: 1, per_page: 1 }

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(second.id)
    expect(response.parsed_body.fetch("meta")).to include("total_count" => 1, "total_pages" => 1)

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks", sort: "pay_date", direction: "asc", page: 2, per_page: 1 }
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(second.id)
    expect(response.parsed_body.dig("meta", "total_count")).to eq(2)

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks", sort: "pay_date", direction: "asc", page: 1, per_page: 1 }
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(first.id)

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks", search: "Jan" }
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(second.id)

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks", search: "Dec 9 - 17, 2023" }
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(first.id)
  end

  it "limits register choices to locked imports and non-voided committed live payroll" do
    draft = create(:pay_period, company: company, pay_date: Date.new(2026, 8, 7))
    calculated = create(:pay_period, :calculated, company: company, pay_date: Date.new(2026, 8, 14))
    approved = create(:pay_period, :approved, company: company, pay_date: Date.new(2026, 8, 21))
    committed = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 8, 28))
    voided = create(:pay_period, :voided, company: company, pay_date: Date.new(2026, 9, 4))
    batch = create_batch(company: company, status: "locked", suffix: "register-live")
    imported = create_historical_period(batch: batch, suffix: "register-live", pay_date: Date.new(2026, 9, 11))

    get "/api/v1/admin/payroll_history", params: { register_eligible: true }

    expect(response).to have_http_status(:ok)
    keys = response.parsed_body.fetch("data").pluck("key")
    expect(keys).to contain_exactly("imported:#{imported.id}", "native:#{committed.id}")
    expect(keys).not_to include(*[ draft, calculated, approved, voided ].map { |period| "native:#{period.id}" })
  end

  it "includes calculated and approved rehearsal runs but not drafts or voided runs" do
    source_company = create(:company, organization: company.organization)
    source_batch = create_batch(company: source_company, status: "locked", suffix: "register-source")
    company.update!(
      payroll_environment: "migration_rehearsal",
      migration_source_company: source_company,
      migration_source_batch: source_batch,
      migration_rehearsal_status: "ready"
    )
    draft = create(:pay_period, company: company, pay_date: Date.new(2026, 8, 7))
    calculated = create(:pay_period, :calculated, company: company, pay_date: Date.new(2026, 8, 14))
    approved = create(:pay_period, :approved, company: company, pay_date: Date.new(2026, 8, 21))
    batch = create_batch(company: company, status: "locked", suffix: "register-test")
    imported = create_historical_period(batch: batch, suffix: "register-test", pay_date: Date.new(2026, 8, 28))

    get "/api/v1/admin/payroll_history", params: { register_eligible: true }

    expect(response).to have_http_status(:ok)
    keys = response.parsed_body.fetch("data").pluck("key")
    expect(keys).to contain_exactly("imported:#{imported.id}", "native:#{calculated.id}", "native:#{approved.id}")
    expect(keys).not_to include("native:#{draft.id}")
    expect(response.parsed_body.dig("meta", "total_count")).to eq(3)
  end

  it "keeps a training baseline visible without offering edit actions" do
    source_company = create(:company, organization: company.organization)
    company.update!(
      payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "training_replay",
      migration_source_company: source_company,
      migration_rehearsal_status: "ready"
    )
    source_period = create(:pay_period, :committed, company: source_company)
    baseline = create(
      :pay_period,
      :approved,
      company: company,
      parallel_run: true,
      test_workspace_role: "baseline",
      test_workspace_source_pay_period: source_period
    )

    get "/api/v1/admin/payroll_history"

    expect(response).to have_http_status(:ok), response.body
    record = response.parsed_body.fetch("data").find { |entry| entry.fetch("id") == baseline.id }
    expect(record.fetch("test_workspace_role")).to eq("baseline")
    expect(record.fetch("capabilities")).to include(
      "view" => true,
      "edit" => false,
      "delete" => false,
      "enter_hours" => false,
      "run" => false,
      "approve" => false,
      "commit" => false
    )
  end

  it "shows the operator when an organization administrator commits payroll for another client" do
    home_company = create(:company, organization: company.organization)
    organization_admin = create(
      :user,
      company: home_company,
      organization: company.organization,
      role: "admin",
      name: "Organization Payroll Admin"
    )
    period = create(:pay_period, :committed, company: company, committed_by_id: organization_admin.id)

    get "/api/v1/admin/payroll_history"

    expect(response).to have_http_status(:ok), response.body
    record = response.parsed_body.fetch("data").find { |entry| entry.fetch("id") == period.id }
    expect(record.fetch("processed_by_name")).to eq("Organization Payroll Admin")
  end

  it "shows a paginated imported detail without exposing private source metadata" do
    employee = create(:employee, company: company, first_name: "Linked", last_name: "Worker")
    batch = create_batch(company: company, status: "locked", suffix: "detail")
    period = create_historical_period(batch: batch, suffix: "detail", pay_date: Date.new(2024, 4, 5))
    paycheck = create_historical_paycheck(batch: batch, period: period, suffix: "Detail", employee: employee)

    get "/api/v1/admin/imported_pay_periods/#{period.id}", params: { page: 1, per_page: 1 }

    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body.dig("data", "id")).to eq(period.id)
    expect(body.dig("data", "paychecks").sole).to include(
      "id" => paycheck.id,
      "historical_pay_period_id" => period.id,
      "historical_worker_id" => paycheck.historical_worker_id,
      "employee_name" => "Linked Worker",
      "pay_date" => "2024-04-05",
      "period_type" => "regular",
      "federal_income_tax" => "100.0",
      "social_security_tax" => "75.0",
      "medicare_tax" => "25.0"
    )
    expect(body.dig("meta", "total_count")).to eq(1)
    expect(response.body).not_to include("source_metadata", "must-not-leak", "storage_key", "secret/path")
  end

  it "keeps imported payroll readable when the migration tool is disabled" do
    batch = create_batch(company: company, status: "locked", suffix: "feature-off")
    period = create_historical_period(batch: batch, suffix: "feature-off", pay_date: Date.new(2024, 5, 3))

    get "/api/v1/admin/payroll_history", params: { source: "quickbooks" }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").sole.fetch("id")).to eq(period.id)
  end

  def status_for(run)
    get "/api/v1/admin/payroll_history"
    expect(response).to have_http_status(:ok)
    row = response.parsed_body.fetch("data").sole
    expect(row.fetch("id")).to eq(run.id)
    row.fetch("client_files_status")
  end

  it "skips submission queries when the page has no eligible pay runs" do
    create(:pay_period, :committed, company:)
    expect(PayrollSubmissionPeriod).not_to receive(:where)
    get "/api/v1/admin/payroll_history"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").sole).not_to have_key("client_files_status")
  end

  it "reports the current client files for the open payday in this company" do
    company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
    dates = { start_date: "2026-12-01", end_date: "2026-12-14", pay_date: "2026-12-18" }
    run = create(:pay_period, company:, **dates)
    [ company.organization, create(:organization) ].each do |organization|
      create(:pay_period, company: create(:company, organization:), **dates)
    end
    files = PayrollSubmissionPeriod.create!(company:, pay_period: run, source: "pay_period", **dates)

    expect(status_for(run)).to eq("not_sent")
    first = files.submissions.create!(company:, revision: 1, submitted_at: Time.current,
      content_fingerprint: "synthetic-content-1", request_fingerprint: "synthetic-request-1")
    expect(status_for(run)).to eq("waiting")
    record = PayrollImportRecord.create!(pay_period: run, status: "applied")
    PayrollSubmissionImport.create!(payroll_submission: first, current_submission: first, payroll_import: record,
      source_route: "portal", selected_by: admin, applied_at: Time.current)
    expect(status_for(run)).to eq("used")
    files.submissions.create!(company:, revision: 2, submitted_at: Time.current,
      content_fingerprint: "synthetic-content-2", request_fingerprint: "synthetic-request-2")
    expect(status_for(run)).to eq("waiting")
  end

  it "matches unlinked files by date only while one open payroll has those dates" do
    company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
    dates = { start_date: "2026-12-01", end_date: "2026-12-14", pay_date: "2026-12-18" }
    first = create(:pay_period, company:, **dates)
    files = PayrollSubmissionPeriod.create!(company:, source: "pay_period", **dates)
    files.update_columns(pay_period_id: nil)
    files.submissions.create!(company:, revision: 1, submitted_at: Time.current,
      content_fingerprint: "synthetic-content", request_fingerprint: "synthetic-request")

    get "/api/v1/admin/payroll_history"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").to_h { |row| row.values_at("id", "client_files_status") })
      .to eq(first.id => "waiting")

    second = create(:pay_period, company:, **dates)
    # One payroll a page: the other one still counts.
    get "/api/v1/admin/payroll_history", params: { per_page: 1 }
    expect(response.parsed_body.fetch("data").sole["client_files_status"]).to be_nil
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body.fetch("data").to_h { |row| row.values_at("id", "client_files_status") })
      .to eq(first.id => nil, second.id => nil)

    files.update!(pay_period: first)
    get "/api/v1/admin/payroll_history"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").to_h { |row| row.values_at("id", "client_files_status") })
      .to eq(first.id => "waiting", second.id => "not_sent")

    # The linked payroll was voided: its files are waiting for the one that replaces it.
    first.update_columns(status: "committed", correction_status: "voided")
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body.fetch("data").to_h { |row| row.values_at("id", "client_files_status") }.fetch(second.id)).to eq("waiting")
  end

  it "gives a correction the files of the voided payroll it replaces, and ignores payrolls that take no files" do
    company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
    dates = { start_date: "2026-12-01", end_date: "2026-12-14", pay_date: "2026-12-18" }
    statuses = lambda do
      get "/api/v1/admin/payroll_history"
      expect(response).to have_http_status(:ok)
      response.parsed_body.fetch("data").to_h { |row| row.values_at("id", "client_files_status") }
    end
    original = create(:pay_period, :committed, company:, **dates)
    files = PayrollSubmissionPeriod.create!(company:, pay_period: original, source: "pay_period", **dates)
    original.update_columns(correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")
    correction = create(:pay_period, company:, correction_status: "correction", run_purpose: "correction",
      run_purpose_source: "system_correction", source_pay_period: original, **dates)
    original.update_columns(superseded_by_id: correction.id)
    bonus = create(:pay_period, company:, run_purpose: "bonus", **dates)
    second = create(:pay_period, company:, **dates)
    files.update_columns(pay_period_id: original.id)

    # Nothing sent yet, so there is nothing to guess about.
    expect(statuses.call.slice(correction.id, second.id, bonus.id))
      .to eq(correction.id => "not_sent", second.id => "not_sent", bonus.id => nil)

    files.submissions.create!(company:, revision: 1, submitted_at: Time.current,
      content_fingerprint: "synthetic-content", request_fingerprint: "synthetic-request")
    files.reload.update_columns(pay_period_id: original.id)
    expect(statuses.call.slice(correction.id, second.id, bonus.id)).to eq(correction.id => nil, second.id => nil, bonus.id => nil)

    second.destroy!
    files.reload.update_columns(pay_period_id: original.id)
    expect(statuses.call.slice(correction.id, bonus.id)).to eq(correction.id => "waiting", bonus.id => nil)
  end

  context "when the current staff member is an accountant" do
    let(:current_actor) { create(:user, company: company, organization: company.organization, role: "accountant") }

    it "allows read-only payroll history access" do
      get "/api/v1/admin/payroll_history"
      expect(response).to have_http_status(:ok)
    end
  end

  %w[manager viewer].each do |level|
    context "when the current user is a client with #{level} access" do
      let(:current_actor) { create(:user, :with_client_assignment, company:, role: "client", client_access_level: level) }

      it "denies access to the staff payroll-history endpoint" do
        get "/api/v1/admin/payroll_history"
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  context "when the current user is an employee" do
    let(:current_actor) { create(:user, company:, role: "employee") }

    it "denies access to staff payroll history" do
      get "/api/v1/admin/payroll_history"
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "does not return an imported period from another company" do
    other_company = create(:company, organization: company.organization)
    batch = create_batch(company: other_company, status: "locked", suffix: "other", actor: admin)
    period = create_historical_period(batch: batch, suffix: "other", pay_date: Date.new(2024, 6, 7))

    get "/api/v1/admin/imported_pay_periods/#{period.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "does not expose a regular period until its import batch is locked" do
    batch = create_batch(company: company, status: "applied", suffix: "not-locked")
    period = create_historical_period(batch: batch, suffix: "not-locked", pay_date: Date.new(2024, 7, 5))

    get "/api/v1/admin/imported_pay_periods/#{period.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "reports recorded prior-provider history only between Record and Turn on YTD" do
    history_company, history_admin, _employees, _runs, payload = history_fixture(period_count: 2)
    allow_any_instance_of(Api::V1::Admin::PayrollHistoryController).to receive(:current_user).and_return(history_admin)
    allow_any_instance_of(Api::V1::Admin::PayrollHistoryController).to receive(:current_company_id).and_return(history_company.id)
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body["meta"]).not_to have_key("prior_provider_history_recorded")

    onboarding = convert_history(history_company, history_admin, payload)
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body["data"]).to eq([])
    expect(response.parsed_body.dig("meta", "prior_provider_history_recorded")).to eq("period_count" => 2)

    # A history waiting for another tax year counts too.
    other_batch = create(:historical_import_batch, company: history_company)
    HistoricalPayPeriod.create!(company: history_company, historical_import_batch: other_batch, external_key: "other-year", source_label: "Other year",
      start_date: "2025-03-01", end_date: "2025-03-14", pay_date: "2025-03-14")
    other = PriorProviderHistoryOnboarding.create!(company: history_company, historical_import_batch: other_batch, created_by: history_admin,
      tax_year: 2025, takeover_on: "2025-12-31", preview_digest: "other-year", idempotency_key: "other-year-key")
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body.dig("meta", "prior_provider_history_recorded")).to eq("period_count" => 3)
    other.update_columns(status: "reversed")

    activate_history(onboarding, history_admin)
    get "/api/v1/admin/payroll_history"
    expect(response.parsed_body["meta"]).not_to have_key("prior_provider_history_recorded")
    expect(response.parsed_body["data"].map { |row| row["record_type"] }).to eq(%w[imported imported])
  ensure
    HistoricalImportSourceFile.where(company: history_company).find_each { |file| R2StorageService.new.delete(file.storage_key) } if history_company
  end
end
