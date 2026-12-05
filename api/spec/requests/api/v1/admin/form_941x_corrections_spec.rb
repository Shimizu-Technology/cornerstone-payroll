# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Form941xCorrections", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Supply Co") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company) }
  let!(:client_user) { create(:user, :with_client_assignment, role: :client, organization: organization, company: company) }
  let(:base) { "/api/v1/admin/form_941x_corrections" }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }
  let(:create_payload) do
    {
      tax_year: 2026,
      quarter: 3,
      process_type: "underreported",
      part4_explanation: "Bonus wages were omitted from the original return.",
      line_values: {
        line_8_ss_wages: { corrected: "11000.00", previously_reported: "10000.00", share_split: "both_shares" },
        line_12_medicare_wages_tips: { corrected: "11000.00", previously_reported: "10000.00" }
      }
    }
  end

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } } # 2026-12-10 12:00 ChST

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    create(:company_assignment, user: accountant, company: company)
    ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: nil)
    act_as(org_admin)
  end

  def act_as(user, company_id: company.id)
    @acting_user = user
    @acting_company_id = company_id
    allow_any_instance_of(Api::V1::Admin::Form941xCorrectionsController).to receive(:current_user) { User.find(@acting_user.id) }
    allow_any_instance_of(Api::V1::Admin::Form941xCorrectionsController).to receive(:current_company_id) { @acting_company_id }
  end

  def json
    JSON.parse(response.body)
  end

  def create_correction
    post base, params: create_payload, as: :json
    expect(response).to have_http_status(:created), response.body
    json.fetch("data")
  end

  def upload(path, params = {})
    post path, params: { file: Rack::Test::UploadedFile.new(fixture_path, "text/plain") }.merge(params)
  end

  def turn_switch_off!
    activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Form941xCorrection::SWITCH_KEY)
    ModuleSwitch.turn_off!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Pause")
  end

  it "creates, lists, and shows corrections with computed Column 3/4 and Line 27 totals" do
    data = create_correction
    expect(data).to include("status" => "draft", "irs_disposition" => "pending", "total_tax_correction" => "153.00",
      "holds_quarter" => true)
    expect(data.dig("line_values", "line_8_ss_wages")).to include("difference" => "1000.00", "tax_correction" => "124.00")
    expect(data.dig("line_values", "totals", "line_27_total_tax_correction")).to eq("153.00")
    expect(data["warnings"]).to include(Form941x::Calculator::GUAM_W1_GUIDANCE)
    expect(data["readiness_blockers"].join).to include("Verify Column 2")

    get base
    expect(response).to have_http_status(:ok)
    expect(json["data"].map { |row| row["id"] }).to eq([ data["id"] ])
    expect(json["meta"]).to include("switch_on" => true, "can_write" => true, "can_mark_ready" => true)

    get "#{base}/#{data['id']}"
    expect(json.dig("data", "permissions")).to include("can_edit" => true, "can_void" => true, "can_record_disposition" => false)
  end

  it "previews without saving and returns 409 for a second pending correction in the quarter" do
    post "#{base}/preview", params: create_payload, as: :json
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "total_tax_correction")).to eq("153.00")
    expect(Form941xCorrection.count).to eq(0)

    create_correction
    post base, params: create_payload.merge(process_type: "overreported_claim", line_values: {
      line_8_ss_wages: { corrected: "9000", previously_reported: "10000" }
    }), as: :json
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("quarter_hold")
  end

  it "refuses an invalid Claim with a clear Part 1 Line 2 error" do
    post base, params: create_payload.merge(process_type: "overreported_claim", overreporting_recovery_kind: "paid_refund_or_credit",
      line_values: { line_13_additional_medicare_wages: { corrected: "0", previously_reported: "50000" } }), as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["error"]).to include("Part 1 Line 2", "Additional Medicare Tax")
  end

  it "keeps recorded corrections readable after switch-off and refuses writes" do
    data = create_correction
    turn_switch_off!

    get base
    expect(response).to have_http_status(:ok)
    expect(json["meta"]).to include("switch_on" => false, "can_write" => false)
    get "#{base}/#{data['id']}"
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "permissions")).to include("can_edit" => false, "can_void" => false)

    patch "#{base}/#{data['id']}", params: { lock_version: data["lock_version"], part4_explanation: "Edit" }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(json["code"]).to eq("module_switch_off")
    post base, params: create_payload.merge(quarter: 2), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "refuses clients, practice copies, and ready-to-file without client administration access" do
    act_as(client_user)
    get base
    expect(response).to have_http_status(:forbidden)

    practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now)
    act_as(org_admin, company_id: practice.id)
    get base
    expect(response).to have_http_status(:forbidden)
    post base, params: create_payload, as: :json
    expect(response).to have_http_status(:forbidden)

    act_as(accountant)
    data = create_correction
    post "#{base}/#{data['id']}/mark_ready", params: { lock_version: data["lock_version"] }, as: :json
    expect(response).to have_http_status(:forbidden), response.body
  end

  it "returns 409 for a stale lock_version" do
    data = create_correction
    patch "#{base}/#{data['id']}", params: { lock_version: data["lock_version"] + 5, part4_explanation: "Edit" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(json["code"]).to eq("stale_object")
  end

  it "walks evidence, baseline, review, ready; refuses void after filing and releases on a verified disposition" do
    data = create_correction
    upload("#{base}/#{data['id']}/external_original_evidence",
      external_original_reference: { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "IRS-77" })
    expect(response).to have_http_status(:created), response.body
    original_doc_id = json.dig("data", "evidence", "external_original", "id")

    upload("#{base}/#{data['id']}/external_original_evidence",
      external_original_reference: { original_filed_on: "2026-10-31", original_form_variant: "941" })
    expect(response).to have_http_status(:created)
    detail = json.fetch("data")
    replacement_id = detail.dig("evidence", "external_original", "id")
    expect(replacement_id).not_to eq(original_doc_id)
    expect(detail.dig("evidence", "history").map { |entry| entry["new_document_id"] }).to eq([ original_doc_id, replacement_id ])
    expect(AuditLog.where(action: "form_941x_corrections#evidence_linked", record_id: data["id"]).count).to eq(2)

    get "#{base}/#{data['id']}/documents/#{original_doc_id}/download"
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    replaced = ClientDocument.find(original_doc_id)
    expect(replaced.evidence_retained).to be(true)
    expect { replaced.archive_or_destroy!(actor: org_admin) }.to raise_error(ClientDocument::RetainedEvidenceError)

    post "#{base}/#{data['id']}/verify_baseline", params: { lock_version: detail["lock_version"] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    post "#{base}/#{data['id']}/review", params: { lock_version: json.dig("data", "lock_version") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    post "#{base}/#{data['id']}/mark_ready", params: { lock_version: json.dig("data", "lock_version") }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("data", "status")).to eq("ready_to_file")

    Form941xCorrection.find(data["id"]).update_columns(status: "filed")
    turn_switch_off!
    get "#{base}/#{data['id']}"
    lock_version = json.dig("data", "lock_version")
    expect(json.dig("data", "permissions")).to include("can_void" => false, "can_record_disposition" => true)

    post "#{base}/#{data['id']}/void", params: { lock_version: lock_version, reason: "Mistake" }, as: :json
    expect(response).to have_http_status(:forbidden)

    post "#{base}/#{data['id']}/record_disposition",
      params: { lock_version: lock_version, irs_disposition: "applied_as_filed" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(json.dig("data", "verified_applied_deltas")).to eq("line_8_ss_wages" => "1000.00", "line_12_medicare_wages_tips" => "1000.00")
    expect(json.dig("data", "holds_quarter")).to be(false)

    get "#{base}/#{data['id']}/documents/#{original_doc_id}/download"
    expect(response).to have_http_status(:ok)
  end

  it "flags the workspace in company navigation while the switch is on, and after switch-off once records exist" do
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user) { User.find(@acting_user.id) }
    other = create(:company, organization: organization, name: "Reef Freight Co")
    flags = lambda do
      get "/api/v1/companies"
      response.parsed_body.fetch("companies").to_h { |row| [ row["id"], row["form_941x_workspace_available"] ] }
    end

    expect(flags.call).to include(company.id => true, other.id => nil)
    turn_switch_off!
    expect(flags.call[company.id]).to be_nil

    latest = CompanyModuleSwitch.where(company_id: company.id, key: Form941xCorrection::SWITCH_KEY).order(:id).last
    ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: latest.id)
    create_correction
    turn_switch_off!
    expect(flags.call[company.id]).to be(true)
  end

  it "suggests Column 1 only from live payroll" do
    allow_any_instance_of(Form941GuAggregator).to receive(:generate).and_return(
      lines: { line5a_ss_wages: 1500, line5b_ss_tips: 0, line5c_medicare_wages: 1500, line5d_add_medicare_wages: 0 }
    )
    get "#{base}/suggest_corrected", params: { tax_year: 2026, quarter: 3 }
    expect(response).to have_http_status(:ok)
    expect(json["data"]).to include("column" => "corrected")
    expect(json.dig("data", "corrected", "line_8_ss_wages")).to eq("1500.00")
  end
end
