# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): the bulk Tax Client CSV import, a Tax-admin dry run and
# execute with per-row errors and duplicate detection. Live migration imports
# are refused on a demo organization; sample onboarding works everywhere.
RSpec.describe "Api::V1::TaxPractice::ClientImports", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_ci_preparer") }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_ci_admin") }
  let(:preview_path) { "/api/v1/tax_practice/client_imports/preview" }
  let(:import_path) { "/api/v1/tax_practice/client_imports" }
  let(:sample_csv) do
    <<~CSV
      first_name,last_name,email,filing_status,has_crypto_transactions,business_name,client_type
      Alex,Sample,alex@example.test,Single,yes,,
      Blair,Example,blair@example.test,head of household,no,,
      ,,,,,Coastal Sample LLC,business
    CSV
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
    tax_grant!(preparer, organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def csv_upload(content, name: "clients.csv")
    file = Tempfile.new([ "tax-clients", ".csv" ])
    file.binmode
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, "text/csv", original_filename: name)
  end

  def client_names(org = organization)
    as_tax_staff(org) { TaxClient.for_organization(org).ordered.map(&:display_name) }
  end

  it "previews without writing, then imports every row" do
    post preview_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(sample_csv) }

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("dry_run" => true, "import_mode" => "onboarding", "total_rows" => 3,
      "valid_rows" => 3, "invalid_rows" => 0)
    expect(response.parsed_body.fetch("rows").pluck("row_number")).to eq([ 2, 3, 4 ])
    expect(client_names).to be_empty
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("dry_run" => true, "total_rows" => 3)

    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(sample_csv) }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("dry_run" => false, "created_count" => 3)
    expect(client_names).to eq([ "Coastal Sample LLC", "Example, Blair", "Sample, Alex" ])
    alex = as_tax_staff(organization) { TaxClient.find_by(email: "alex@example.test") }
    expect(alex).to have_attributes(filing_status: "single", has_crypto_transactions: true, is_new_client: true)
    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_type: "TaxClient")
    expect(entry.metadata).to include("created_count" => 3, "import_mode" => "onboarding")
    expect(entry.metadata.to_json).not_to include("alex@example.test", "Alex")
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "reports per-row validation errors and duplicates, and imports nothing unless asked to skip invalid rows" do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Existing", last_name: "Person", email: "taken@example.test")
    end
    csv = <<~CSV
      first_name,last_name,email,filing_status,denied_eic_actc_year,has_tax_returns
      Good,Row,good@example.test,single,,yes
      Dup,Email,TAKEN@example.test,,,
      existing,person,,,,
      Good,Row,other@example.test,,,
      Bad,Status,bad@example.test,unknown,abc,maybe
      ,Missing,missing@example.test,,,
    CSV

    post preview_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv) }
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body.fetch("rows").index_by { |row| row["row_number"] }
    expect(response.parsed_body).to include("valid_rows" => 1, "invalid_rows" => 5)
    expect(rows[2]).to include("status" => "valid")
    expect(rows[3].fetch("errors")).to include(a_string_matching(/Duplicate of existing tax client #\d+ \(same email\)/))
    expect(rows[4].fetch("errors")).to include(a_string_matching(/existing tax client #\d+ \(same name\)/))
    expect(rows[5].fetch("errors")).to include("Duplicate of row 2 in this file (same name)")
    expect(rows[6].fetch("errors")).to include("denied_eic_actc_year must be a year", "has_tax_returns must be yes or no",
      a_string_matching(/Filing status/))
    expect(rows[7].fetch("errors")).to include(a_string_matching(/First name/))

    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv) }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "csv_rows_invalid", "invalid_rows" => 5)
    expect(client_names).to eq([ "Person, Existing" ])
    refusal = tax_audit_entries.last
    expect(refusal).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(refusal.metadata).to include("invalid_rows" => 5, "dry_run" => false)
    expect(refusal.metadata.to_json).not_to include("taken@example.test")

    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv) }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("Duplicate of existing")
    allow(TaxAuditLog).to receive(:append!).and_call_original

    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv), skip_invalid_rows: "true" }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).to include("created_count" => 1)
    expect(client_names).to eq([ "Person, Existing", "Row, Good" ])

    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv), skip_invalid_rows: "true" }
    expect(response.parsed_body).to include("created_count" => 0)
  end

  it "refuses malformed, mis-encoded, oversized, headerless and unknown-column files with a clear 422" do
    headers = tax_sign_in(tax_admin)
    cases = {
      "csv_malformed" => "first_name,last_name\n\"Unclosed,Quote\nNext,Row\n",
      "csv_encoding_invalid" => "first_name,last_name\nJos\xE9,Sample\n".b,
      "csv_encoding_invalid_nul" => "first_name,last_name\nNul\u0000Byte,Sample\n",
      "csv_headers_unknown" => "first_name,last_name,ssn\nA,B,123\n",
      "csv_headers_missing" => "email\nonly@example.test\n",
      "csv_headers_duplicate" => "first_name,last_name,email,Email\nA,B,a@example.test,b@example.test\n",
      "csv_no_rows" => "first_name,last_name\n",
      "csv_empty" => "   \n",
      "csv_too_many_rows" => "first_name,last_name\n" + Array.new(TaxClientCsvImport::MAX_ROWS + 1) { |i| "F#{i},L#{i}" }.join("\n")
    }
    cases.each do |code, content|
      post preview_path, headers: headers, params: { file: csv_upload(content) }
      expect(response).to have_http_status(:unprocessable_content), "expected 422 for #{code}: #{response.body}"
      expect(response.parsed_body).to include("code" => code.delete_suffix("_nul"))
    end

    stub_const("TaxClientCsvImport::MAX_BYTES", 32)
    post preview_path, headers: headers, params: { file: csv_upload(sample_csv) }
    expect(response.parsed_body).to include("code" => "csv_too_large")

    post preview_path, headers: headers
    expect(response.parsed_body).to include("code" => "csv_missing")
    post preview_path, headers: headers, params: { file: csv_upload(sample_csv), import_mode: "bogus" }
    expect(response.parsed_body).to include("code" => "import_mode_invalid")
  end

  it "parses the file before taking the organization lock and stops reading past the row limit" do
    stub_const("TaxClientCsvImport::MAX_ROWS", 2)
    expect(OrganizationLock).not_to receive(:acquire!)
    parsed = 0
    allow_any_instance_of(CSV).to receive(:shift).and_wrap_original { |original| original.call.tap { parsed += 1 } }

    post import_path, headers: tax_sign_in(tax_admin),
      params: { file: csv_upload("first_name,last_name\n" + Array.new(50) { |i| "F#{i},L#{i}" }.join("\n")) }

    expect(response.parsed_body).to include("code" => "csv_too_many_rows")
    expect(parsed).to eq(3)
  end

  it "accepts a UTF-8 file with a byte order mark" do
    post preview_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload("﻿first_name,last_name\nAnna,Bom\n") }

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("valid_rows" => 1)
  end

  it "is Tax-admin only" do
    post preview_path, headers: tax_sign_in(preparer), params: { file: csv_upload(sample_csv) }
    expect(response).to have_http_status(:forbidden)
    post import_path, headers: tax_sign_in(preparer), params: { file: csv_upload(sample_csv) }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_admin_required")
    expect(client_names).to be_empty
  end

  it "keeps legacy_source_id for live migration imports on a live organization" do
    csv = "first_name,last_name,legacy_source_id\nLegacy,Client,legacy-001\nLegacy,Second,legacy-001\n"

    post preview_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv) }
    expect(response.parsed_body).to include("code" => "legacy_source_id_requires_live_migration")

    post import_path, headers: tax_sign_in(tax_admin), params: { file: csv_upload(csv), import_mode: "live_migration",
      skip_invalid_rows: "true" }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("rows").last.fetch("errors")).to include(a_string_matching(/same legacy_source_id/))
    expect(as_tax_staff(organization) { TaxClient.pluck(:legacy_source_id) }).to eq([ "legacy-001" ])
  end

  describe "on a demo organization" do
    let(:demo) { create(:organization, demo: true) }
    let(:demo_admin) { create(:user, organization: demo, company: nil, role: :tax_only, clerk_id: "user_ci_demo_admin") }

    before do
      tax_workspace_on!(demo)
      tax_grant!(demo_admin, demo, tax_role: "admin")
    end

    it "refuses live migration imports, logging the refusal, while sample onboarding works" do
      headers = tax_sign_in(demo_admin)

      [ preview_path, import_path ].each do |path|
        post path, headers: headers, params: { file: csv_upload(sample_csv), import_mode: "live_migration" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "live_migration_refused_on_demo")
        post path, headers: headers, params: { file: csv_upload("first_name,last_name,legacy_source_id\nA,B,x-1\n"),
          import_mode: "sample_onboarding" }
        expect(response.parsed_body).to include("code" => "live_migration_refused_on_demo")
      end
      refusals = tax_audit_entries.select { |entry| entry.outcome == "denied" && entry.organization_id == demo.id }
      expect(refusals.size).to eq(4)
      expect(refusals.map(&:http_status).uniq).to eq([ 422 ])
      expect(client_names(demo)).to be_empty

      post import_path, headers: headers, params: { file: csv_upload(sample_csv), import_mode: "sample_onboarding" }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).to include("import_mode" => "sample_onboarding", "created_count" => 3)
      expect(client_names(demo).size).to eq(3)
    end
  end
end
