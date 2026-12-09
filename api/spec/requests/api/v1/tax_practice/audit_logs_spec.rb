# frozen_string_literal: true

require "rails_helper"
require "csv"

# p2.13 (#981): the Tax audit log viewer and export behind
# TaxPractice::BaseController, for Tax admins only. Every read and export is
# itself recorded in tax_audit_logs, an export fail-closed before the file
# leaves, and nothing reaches Payroll's audit_logs.
RSpec.describe "Api::V1::TaxPractice::AuditLogs", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_tal_admin") }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tal_preparer") }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_tal_payroll") }
  let(:path) { "/api/v1/tax_practice/audit_logs" }
  let(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, client_type: "business", business_name: "Example Trading LLC") }
  end

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def seed(org, action, **attributes)
    TenantScope.with_tax_staff(org.id) do
      TaxAuditLog.append!(organization_id: org.id, actor_type: "staff", event_category: "read", action: action,
        outcome: "success", **attributes)
    end
  end

  def seed_entries!
    seed(organization, "api/v1/tax_practice/clients#index", actor_user_id: preparer.id)
    seed(organization, "api/v1/tax_practice/clients#show", actor_user_id: preparer.id, tax_client_id: client.id,
      resource_type: "TaxClient", resource_id: client.id.to_s)
    seed(organization, "api/v1/tax_practice/returns#index", outcome: "denied", http_status: 403, event_category: "security",
      reason: "Tax admin role required", actor_user_id: preparer.id)
    seed(other_org, "api/v1/tax_practice/clients#index", reason: "Other organization")
  end

  def entries_for(action)
    tax_audit_entries.select { |entry| entry.action == "api/v1/tax_practice/audit_logs##{action}" }
  end

  it "lists this organization's entries newest first, with staff and client names, and logs the read" do
    seed_entries!
    get path, headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok), response.body
    logs = response.parsed_body.fetch("audit_logs")
    expect(logs.pluck("action")).to eq(%w[
      api/v1/tax_practice/returns#index api/v1/tax_practice/clients#show api/v1/tax_practice/clients#index
    ])
    expect(logs.pluck("reason")).not_to include("Other organization")
    shown = logs.find { |entry| entry["action"].end_with?("clients#show") }
    expect(shown).to include("actor_name" => preparer.name, "tax_client_id" => client.id, "tax_client_name" => "Example Trading LLC",
      "resource_type" => "TaxClient", "event_category" => "read", "outcome" => "success")
    expect(shown.fetch("occurred_at_chst")).to end_with("+10:00")
    expect(response.parsed_body.dig("meta", "has_more")).to be(false)
    expect(response.parsed_body.dig("filter_options", "outcomes")).to eq(%w[success denied error])
    expect(response.headers["Cache-Control"]).to include("no-store")

    read = entries_for("index").last
    expect(read).to have_attributes(event_category: "read", outcome: "success", http_status: 200, resource_type: "TaxAuditLog",
      actor_user_id: tax_admin.id, organization_id: organization.id)
    expect(read.metadata).to include("result_count" => 3)
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "filters by outcome, category, action prefix, actor, client, resource type and Guam dates" do
    seed_entries!
    headers = tax_sign_in(tax_admin)

    get path, headers: headers, params: { outcome: "denied" }
    expect(response.parsed_body.fetch("audit_logs").pluck("reason")).to eq([ "Tax admin role required" ])
    get path, headers: headers, params: { event_category: "security" }
    expect(response.parsed_body.fetch("audit_logs").size).to eq(1)
    get path, headers: headers, params: { action_prefix: "api/v1/tax_practice/clients" }
    expect(response.parsed_body.fetch("audit_logs").pluck("action")).to all(start_with("api/v1/tax_practice/clients"))
    get path, headers: headers, params: { tax_client_id: client.id, resource_type: "TaxClient" }
    expect(response.parsed_body.fetch("audit_logs").pluck("action")).to eq([ "api/v1/tax_practice/clients#show" ])
    get path, headers: headers, params: { actor_user_id: preparer.id, outcome: "success" }
    expect(response.parsed_body.fetch("audit_logs").size).to eq(2)

    today = PayrollBusinessClock.today
    get path, headers: headers, params: { from: today.iso8601, to: today.iso8601 }
    expect(response.parsed_body.fetch("audit_logs").size).to be >= 3
    get path, headers: headers, params: { from: (today + 1).iso8601, to: (today + 2).iso8601 }
    expect(response.parsed_body.fetch("audit_logs")).to be_empty
    expect(entries_for("index").last.metadata.fetch("filters")).to eq("from" => (today + 1).iso8601, "to" => (today + 2).iso8601)
  end

  it "pages with a keyset cursor and refuses bad filters with a logged 422 that names only the filter" do
    seed_entries!
    headers = tax_sign_in(tax_admin)
    get path, headers: headers, params: { per_page: 2 }
    first = response.parsed_body
    expect(first.fetch("audit_logs").size).to eq(2)
    expect(first.dig("meta", "has_more")).to be(true)
    get path, headers: headers, params: { per_page: 2, cursor: first.dig("meta", "next_cursor") }
    second = response.parsed_body.fetch("audit_logs")
    expect(second.pluck("id") & first.fetch("audit_logs").pluck("id")).to be_empty
    expect(second.pluck("action")).to eq([ "api/v1/tax_practice/clients#index" ]) # older than the cursor only
    expect(response.parsed_body.dig("meta", "has_more")).to be(false)

    [
      { outcome: "maybe" }, { event_category: "everything" }, { actor_user_id: "1 OR 1=1" }, { tax_client_id: "-4" },
      { resource_type: "drop table" }, { action_prefix: "%" }, { from: "2026-13-01" }, { from: "2026-12-08", to: "2026-12-01" },
      { from: "2025-01-01", to: "2026-12-31" }, { cursor: "abc" }
    ].each do |params|
      get path, headers: headers, params: params
      expect(response).to have_http_status(:unprocessable_content), params.inspect
      expect(response.parsed_body.fetch("code")).to eq("invalid_filter")
    end
    refusal = entries_for("index").last
    expect(refusal).to have_attributes(outcome: "error", http_status: 422)
    expect(refusal.metadata).to eq("invalid_filter" => "cursor")
  end

  it "refuses a cursor whose time is out of range with a logged 422 instead of a database error" do
    seed_entries!
    get path, headers: tax_sign_in(tax_admin), params: { cursor: "99999999999999999999.1" }
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body).to eq("error" => "Invalid cursor filter", "code" => "invalid_filter")
    refusal = entries_for("index").sole
    expect(refusal).to have_attributes(event_category: "read", outcome: "error", http_status: 422, resource_type: "TaxAuditLog",
      actor_user_id: tax_admin.id)
    expect(refusal.metadata).to eq("invalid_filter" => "cursor")
  end

  it "exports CSV as a private attachment with formula cells escaped, and records the export with its filters" do
    seed(organization, "api/v1/tax_practice/clients#show", reason: "=HYPERLINK(\"http://example.test\")", actor_user_id: preparer.id)
    seed(organization, "api/v1/tax_practice/clients#index", reason: "+1 refused", actor_user_id: preparer.id)
    seed(organization, "api/v1/tax_practice/clients#index", reason: "-2 refused")
    seed(organization, "api/v1/tax_practice/clients#index", reason: "@SUM(A1)")
    seed(organization, "api/v1/tax_practice/clients#index", reason: "Plain reason")

    get "#{path}/export", headers: tax_sign_in(tax_admin), params: { export_format: "csv", action_prefix: "api/v1/tax_practice/clients" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Content-Disposition"]).to match(/\Aattachment; filename="tax-audit-log-\d{8}-\d{4}-chst\.csv"/)
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.media_type).to eq("text/csv")

    rows = CSV.parse(response.body, headers: true)
    expect(rows.headers).to eq(described_class_columns)
    expect(rows.map { |row| row["reason"] }).to contain_exactly(
      "'=HYPERLINK(\"http://example.test\")", "'+1 refused", "'-2 refused", "'@SUM(A1)", "Plain reason"
    )
    # The audit sink strips stored text, so a leading tab or carriage return
    # can't reach a cell through it; the escaping still covers them.
    escape = ->(value) { Api::V1::TaxPractice::AuditLogsController.new.send(:csv_cell, value) }
    expect([ "\tTabbed", "\rReturned", "Plain", nil, 42 ].map(&escape)).to eq([ "'\tTabbed", "'\rReturned", "Plain", nil, "42" ])
    expect([ " =1+1", "\n=1+1", "\u00A0=1+1", "\u200B@x", "\vX", "a=b" ].map(&escape)).to eq(
      [ "' =1+1", "'\n=1+1", "'\u00A0=1+1", "'\u200B@x", "'\vX", "a=b" ]
    )
    expect(rows.find { |row| row["actor_user_id"] == preparer.id.to_s }["actor_name"]).to eq(preparer.name)

    export = entries_for("export").sole
    expect(export).to have_attributes(event_category: "export", outcome: "success", resource_type: "TaxAuditLog",
      actor_user_id: tax_admin.id)
    expect(export.metadata).to eq("format" => "csv", "row_count" => 5, "filters" => { "action_prefix" => "api/v1/tax_practice/clients" })
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "escapes formula cells hidden behind leading whitespace, line breaks or a no-break space in the CSV export" do
    # The audit sink strips ASCII whitespace from stored text, so the spaced
    # and line-break cases reach the file through staff names instead.
    spaced = create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tal_spaced")
    broken = create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tal_broken")
    spaced.update_column(:name, " =HYPERLINK(\"http://example.test\")")
    broken.update_column(:name, "\n=1+1")
    seed(organization, "api/v1/tax_practice/clients#index", actor_user_id: spaced.id, reason: "Spaced name")
    seed(organization, "api/v1/tax_practice/clients#index", actor_user_id: broken.id, reason: "Broken name")
    seed(organization, "api/v1/tax_practice/clients#index", reason: "\u00A0=cmd|' /C calc'!A0")

    get "#{path}/export", headers: tax_sign_in(tax_admin), params: { export_format: "csv" }
    expect(response).to have_http_status(:ok), response.body
    rows = CSV.parse(response.body, headers: true)
    expect(rows.find { |row| row["reason"] == "Spaced name" }["actor_name"]).to eq("' =HYPERLINK(\"http://example.test\")")
    expect(rows.find { |row| row["reason"] == "Broken name" }["actor_name"]).to eq("'\n=1+1")
    expect(rows.map { |row| row["reason"] }).to include("'\u00A0=cmd|' /C calc'!A0")
  end

  it "exports JSON with the same entries and refuses an export larger than the limit without cutting it short" do
    seed_entries!
    get "#{path}/export", headers: tax_sign_in(tax_admin), params: { export_format: "json", outcome: "denied" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.media_type).to eq("application/json")
    body = JSON.parse(response.body)
    expect(body).to include("row_count" => 1, "filters" => { "outcome" => "denied" })
    expect(body.fetch("audit_logs").sole).to include("reason" => "Tax admin role required", "http_status" => 403)

    stub_const("#{described_class_name}::MAX_EXPORT_ROWS", 2)
    get "#{path}/export", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "audit_export_too_large", "limit" => 2)
    expect(response.headers["Content-Disposition"]).to be_nil
    expect(entries_for("export").last).to have_attributes(outcome: "denied", http_status: 422)

    get "#{path}/export", headers: tax_sign_in(tax_admin), params: { export_format: "xlsx" }
    expect(response.parsed_body.fetch("code")).to eq("invalid_filter")
    refusal = entries_for("export").last
    expect(refusal).to have_attributes(event_category: "export", outcome: "error", http_status: 422)
    expect(refusal.metadata).to eq("invalid_filter" => "export_format")
  end

  it "withholds the export with a 503 when its audit entry can't be written" do
    seed_entries!
    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      raise ActiveRecord::StatementInvalid, "audit sink down" if attributes[:event_category].to_s == "export"

      original.call(**attributes)
    end

    get "#{path}/export", headers: tax_sign_in(tax_admin), params: { export_format: "csv" }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => "Tax audit logging is unavailable. Try again shortly.", "code" => "tax_audit_unavailable")
    expect(response.headers["Content-Disposition"]).to be_nil
    expect(response.body).not_to include("api/v1/tax_practice")
    expect(entries_for("export")).to be_empty
  end

  it "withholds the list with a 503 when its read can't be logged" do
    seed_entries!
    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      raise ActiveRecord::StatementInvalid, "audit sink down" if attributes[:resource_type] == "TaxAuditLog"

      original.call(**attributes)
    end

    get path, headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("clients#index")
  end

  it "refuses Tax employees and Payroll-only admins with a logged 403, on the list and the export" do
    seed_entries!
    get path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
    get "#{path}/export", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Content-Disposition"]).to be_nil

    get path, headers: tax_sign_in(payroll_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
    get "#{path}/export", headers: tax_sign_in(payroll_admin)
    expect(response).to have_http_status(:forbidden)

    denials = tax_audit_entries.select { |entry| entry.action.start_with?("api/v1/tax_practice/audit_logs#") }
    expect(denials.map { |entry| [ entry.actor_user_id, entry.outcome, entry.http_status, entry.reason ] }).to eq([
      [ preparer.id, "denied", 403, "Tax admin role required" ], [ preparer.id, "denied", 403, "Tax admin role required" ],
      [ payroll_admin.id, "denied", 403, "No active Tax staff grant for this organization" ],
      [ payroll_admin.id, "denied", 403, "No active Tax staff grant for this organization" ]
    ])
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "refuses a View-As session before any read" do
    get path, headers: tax_sign_in(tax_admin).merge(ViewAsGrant::HEADER => "grant-token")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_view_as_prohibited")
  end

  context "under the payroll_app runtime role with RLS enforced", :rls do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }
    let(:other_admin) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tal_other") }

    it "shows each Tax admin only their own organization's entries, even when asking for another's" do
      tax_workspace_on!(other_org)
      tax_grant!(other_admin, other_org, tax_role: "admin")
      seed_entries!
      seed(other_org, "api/v1/tax_practice/returns#show", reason: "Other organization read")
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      enforce_as_runtime_role!

      get path, headers: tax_sign_in(tax_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("audit_logs").pluck("reason")).not_to include("Other organization", "Other organization read")

      get "#{path}/export", headers: tax_sign_in(other_admin), params: { export_format: "json" }
      expect(response).to have_http_status(:ok), response.body
      reasons = JSON.parse(response.body).fetch("audit_logs").pluck("reason")
      expect(reasons).to include("Other organization", "Other organization read")
      expect(reasons).not_to include("Tax admin role required")

      get path, headers: tax_sign_in(tax_admin).merge("X-Organization-Id" => other_org.id.to_s)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("organization_forbidden")
    end
  end

  def described_class_name
    "Api::V1::TaxPractice::AuditLogsController"
  end

  def described_class_columns
    Api::V1::TaxPractice::AuditLogsController::CSV_COLUMNS
  end
end
