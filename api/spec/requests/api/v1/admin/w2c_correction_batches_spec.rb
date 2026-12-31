# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::W2cCorrectionBatches", type: :request do
  include UploadScanHelpers
  include ActiveSupport::Testing::TimeHelpers
  include LogCapture

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Supply Co", ein: "66-1234567") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Admin Operator") }
  let!(:client_user) { create(:user, :with_client_assignment, role: :client, organization: organization, company: company) }
  let!(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes", ssn_encrypted: "555-12-3456") }
  let!(:submitter) do
    FilingSubmitter.create!(
      organization: organization,
      ein: "66-7654321",
      name: "Pacific Practice",
      address_line1: "200 Chalan Santo Papa",
      city: "Hagatna",
      state: "GU",
      zip: "96910",
      contact_name: "Filing Contact",
      contact_phone: "6715551234",
      contact_email: "filing@example.com",
      bso_user_id: "ABCDEFGH"
    )
  end
  let(:base) { "/api/v1/admin/w2c_correction_batches" }
  let(:upload) { Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain") }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: org_admin, expected_id: nil)
    act_as(org_admin, company)
  end

  def act_as(user, acting_company)
    @acting_user = user
    @acting_company = acting_company
    [ Api::V1::Admin::W2cCorrectionBatchesController, Api::V1::Admin::ClientDocumentsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { User.find(@acting_user.id) }
      allow_any_instance_of(controller).to receive(:current_company_id) { @acting_company.id }
      allow_any_instance_of(controller).to receive(:current_company) { Company.find(@acting_company.id) }
    end
  end

  def create_batch(agencies: %w[ssa drt])
    post base, params: {
      tax_year: 2025, target_agencies: agencies, reason_summary: "Box 3 understated after a missed bonus",
      ssa_external_original_reference: (w2c_external_reference if agencies.include?("ssa")),
      drt_external_original_reference: (w2c_external_reference.except("efile_required_for_original") if agencies.include?("drt"))
    }.compact, as: :json
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("data")
  end

  def add_item(batch)
    post "#{base}/#{batch['id']}/items", params: {
      employee_id: employee.id, before_ssn: "123-45-6789", after_ssn: "123-45-6780",
      before_values: w2c_values, after_values: w2c_values("social_security_wages" => "51000.00"),
      correction_reason: "Missed bonus", lock_version: batch["lock_version"]
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def post_step(batch, path, extra = {})
    post "#{base}/#{batch['id']}/#{path}", params: { lock_version: batch["lock_version"] }.merge(extra), as: :json
    response.parsed_body["data"] || batch
  end

  it "runs the lifecycle with masked SSNs only in responses, logs, and audit metadata" do
    log = capture_rails_log do
      batch = create_batch
      batch = add_item(batch)
      item = batch["items"].first
      expect(item).to include("before_ssn_masked" => "XXX-XX-6789", "after_ssn_masked" => "XXX-XX-6780", "ssn_changed" => true,
        "touches_federal_fica" => true, "touches_guam_withholding" => false)
      expect(item["delta_values"]).to include("social_security_wages" => "1000.00")
      expect(batch["w3c_totals"]["boxes"]["social_security_wages"]).to eq("before" => "50000.00", "after" => "51000.00", "difference" => "1000.00")
      expect(batch["readiness"]["review_blockers"]).to eq([ "Verify the Previously Reported values." ])
      expect(batch["shared_baseline"]).to include("required" => true, "attested" => false)

      post_step(batch, "verify_baseline")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("No accepted W-2c history confirms")
      batch = post_step(batch, "shared_baseline_attestation", ssa_baseline_verified: true, drt_baseline_verified: true,
        verified_on: "2026-12-09", reference_or_note: "Compared BSO and GuamTax copies")
      expect(response).to have_http_status(:ok), response.body
      expect(batch["shared_baseline"]).to include("attested" => true, "verified_by_name" => "Admin Operator")

      batch = post_step(batch, "verify_baseline")
      expect(response).to have_http_status(:ok), response.body
      batch = post_step(batch, "review")
      expect(response).to have_http_status(:ok), response.body
      expect(batch["status"]).to eq("reviewed")
      post_step(batch, "ready")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("SSA Complete")
      batch = post_step(batch, "ssa_complete", verified_on: "2026-12-09", reference_or_note: "BSO shows SSA Complete")
      expect(response).to have_http_status(:ok), response.body
      batch = post_step(batch, "ready")
      expect(response).to have_http_status(:ok), response.body
      expect(batch).to include("status" => "ready_to_file")
      expect(batch["inputs_fingerprint"]).to match(/\A[0-9a-f]{64}\z/)

      get "#{base}/#{batch['id']}"
      expect(response.headers["Cache-Control"]).to include("no-store")
      get base
      expect(response.parsed_body["data"].first).to include("status" => "ready_to_file", "item_count" => 1)
      expect(response.parsed_body["meta"]).to include("switch_on" => true, "writable" => true)
    end

    expect(log).not_to include("123-45-6789", "123456789", "123-45-6780", "123456780")
    expect(response.body).not_to include("123456789", "123456780")
    metadata = AuditLog.where(company_id: company.id).map { |entry| entry.metadata.to_json }.join
    expect(metadata).not_to include("123456789", "123-45-6789", "123456780")
  end

  describe "role and conflict rules" do
    let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company, name: "Staff Accountant") }

    before { create(:company_assignment, user: accountant, company: company) }

    def reviewed_ssa_batch
      batch = add_item(create_batch(agencies: %w[ssa]))
      batch = post_step(batch, "verify_baseline")
      batch = post_step(batch, "review")
      batch = post_step(batch, "ssa_complete", verified_on: "2026-12-09", reference_or_note: "BSO shows SSA Complete")
      expect(response).to have_http_status(:ok), response.body
      batch
    end

    it "lets accountants draft and review but requires client administration to mark ready" do
      act_as(accountant, company)
      batch = reviewed_ssa_batch
      expect(batch["status"]).to eq("reviewed")
      expect(batch.dig("permissions", "can_mark_ready")).to be(false)
      changes = AuditLog.where("action like 'w2c_correction_batches%'").flat_map { |log| activity_changes(log.action, id: log.id) }
      expect(changes).to include(a_string_matching(/\AStatus: .* → Reviewed\z/), a_string_matching(/\ACorrect amounts: .*[Ww]ages/))

      post_step(batch, "ready")
      expect(response).to have_http_status(:forbidden)
      expect(W2cCorrectionBatch.find(batch["id"]).status).to eq("reviewed")

      act_as(org_admin, company)
      get "#{base}/#{batch['id']}"
      expect(response.parsed_body.dig("data", "permissions", "can_mark_ready")).to be(true)
      batch = post_step(batch, "ready")
      expect(response).to have_http_status(:ok), response.body
      expect(batch["status"]).to eq("ready_to_file")
    end

    it "returns 409 with split guidance when a reviewed combined batch's baselines diverge before ready" do
      batch = add_item(create_batch)
      batch = post_step(batch, "shared_baseline_attestation", ssa_baseline_verified: true, drt_baseline_verified: true,
        verified_on: "2026-12-09", reference_or_note: "Compared BSO and GuamTax copies")
      batch = post_step(batch, "verify_baseline")
      batch = post_step(batch, "review")
      batch = post_step(batch, "ssa_complete", verified_on: "2026-12-09", reference_or_note: "BSO shows SSA Complete")
      expect(response).to have_http_status(:ok), response.body

      original = w2c_original_record(company, agency: "ssa")
      w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "50500.00"),
        before_ssn: "123456789", agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })

      post_step(batch, "ready")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("combined_baseline_diverged")
      expect(response.parsed_body["error"]).to include("Box 3 Social security wages", "separate SSA-only and Guam DRT-only batches")
    end
  end

  it "keeps W-2c wages, Box 12 codes, and suffix out of the request log" do
    batch = create_batch(agencies: %w[drt])
    log = capture_rails_log do
      post "#{base}/#{batch['id']}/items", params: {
        employee_id: employee.id, before_ssn: "123-45-6789",
        before_values: w2c_values("suffix" => "Quintus", "box12" => { "DD" => "7777.71" }),
        after_values: w2c_values("suffix" => "Quintus", "social_security_wages" => "51234.56", "box12" => { "DD" => "7777.71" }),
        lock_version: batch["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end
    expect(log).to match(/Parameters: .*"after_values"\s*=>\s*"\[FILTERED\]"/)
    expect(log).not_to include("51234.56", "7777.71", "Quintus", "123-45-6789")
  end

  it "keeps SSN-shaped W-2c text out of the request log even when the request is refused" do
    batch = create_batch
    log = capture_rails_log do
      patch "#{base}/#{batch['id']}/drt_sibling_tracking", params: {
        status: "prepared", reference: "123-45-6789", notes: "SSN was 123456789", lock_version: batch["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).not_to include("6789")

      patch "#{base}/#{batch['id']}", params: {
        reason_summary: "SSN was 123456789", lock_version: batch["lock_version"],
        ssa_external_original_reference: w2c_external_reference("confirmation_number" => "123-45-6789", "provider_label" => "123 45 6789"),
        drt_external_original_reference: w2c_external_reference("notes" => "SSN was 123456789").except("efile_required_for_original")
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post "#{base}/#{batch['id']}/shared_baseline_attestation", params: {
        ssa_baseline_verified: true, drt_baseline_verified: true, verified_on: "2026-12-09", reference_or_note: "123-45-6789",
        lock_version: batch["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post "#{base}/#{batch['id']}/void", params: { reason: "SSN was 123456789", lock_version: batch["lock_version"] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(log).to include("Parameters:", "[FILTERED]")
    expect(log).not_to include("123-45-6789", "123 45 6789", "123456789")
    expect(log).to include('"status" => "prepared"').or include('"status"=>"prepared"')
    expect(W2cCorrectionBatch.find(batch["id"]).attributes.to_json).not_to include("6789")
  end

  it "keeps a separated SSN right after letters out of the request log" do
    batch = create_batch
    log = capture_rails_log do
      get "#{base}/#{batch['id']}?reference=ref123%2D45%2D6789&keep=keep"
      expect(response).to have_http_status(:ok)

      patch "#{base}/#{batch['id']}/drt_sibling_tracking", params: {
        status: "prepared", reference: "ref123-45-6789", lock_version: batch["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(log).to include("Started GET", "keep=keep", "[FILTERED]")
    expect(log).not_to include("6789")
  end

  it "redacts an SSN-shaped proof file name in the download header and request log" do
    batch = create_batch
    existing = create(:client_document, company: company, uploaded_by: org_admin, scan_status: "clean", visible_to_client: false,
      title: "Original proof", file_name: "proof-123-45-6789.pdf")
    R2StorageService.new.upload(existing.file_key, "proof bytes", content_type: existing.content_type)
    post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "drt", client_document_id: existing.id, lock_version: batch["lock_version"] }
    expect(response).to have_http_status(:created), response.body

    log = capture_rails_log do
      get "#{base}/#{batch['id']}/evidence/#{existing.id}/download"
      expect(response).to have_http_status(:ok), response.body
    end
    expect(response.headers["Content-Disposition"]).to include("proof-%5BREDACTED%5D.pdf")
    expect(response.headers["Content-Disposition"]).not_to include("6789")
    expect(log).not_to include("123-45-6789", "45-6789")
  end

  it "returns a baseline fingerprint and refuses a stale accepted-history save with 409" do
    original = w2c_original_record(company, agency: "ssa")
    w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "52000.00"),
      before_ssn: "123456789", agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })
    batch = create_batch(agencies: %w[ssa])
    get "#{base}/#{batch['id']}/employee_baseline", params: { employee_id: employee.id }
    loaded = response.parsed_body.dig("data", "baselines", "ssa")
    expect(loaded["baseline_fingerprint"]).to match(/\A[0-9a-f]{64}\z/)

    other = create_batch(agencies: %w[ssa])
    post "#{base}/#{other['id']}/baseline_adjustments", params: {
      agency: "ssa", employee_id: employee.id, source: "agency_examination", values: { "social_security_wages" => "53000.00" },
      reason: "SSA exam", proof_reference: "SSA notice 2026-11", verified_on: "2026-11-20", lock_version: other["lock_version"]
    }, as: :json
    expect(response).to have_http_status(:ok), response.body

    item = { employee_id: employee.id, use_cumulative_baseline: "ssa", after_values: loaded["values"].merge("first_name" => "Anna"),
             correction_reason: "Name spelling", lock_version: batch["lock_version"] }
    post "#{base}/#{batch['id']}/items", params: item.merge(expected_baseline_fingerprint: loaded["baseline_fingerprint"]), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "baseline_conflict")
    expect(response.parsed_body["error"]).to include("Reload")
    expect(W2cCorrectionItem.where(w2c_correction_batch_id: batch["id"])).to be_empty

    get "#{base}/#{batch['id']}/employee_baseline", params: { employee_id: employee.id }
    fresh = response.parsed_body.dig("data", "baselines", "ssa")
    expect(fresh.dig("values", "social_security_wages")).to eq("53000.00")
    post "#{base}/#{batch['id']}/items", params: item.merge(after_values: fresh["values"].merge("first_name" => "Anna"),
      expected_baseline_fingerprint: fresh["baseline_fingerprint"]), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "items", 0, "before_values", "social_security_wages")).to eq("53000.00")
  end

  it "returns the masked accepted-history baseline for the item editor" do
    batch = create_batch(agencies: %w[ssa])
    get "#{base}/#{batch['id']}/employee_baseline", params: { employee_id: employee.id }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "baselines")).to eq("ssa" => nil)

    original = w2c_original_record(company, agency: "ssa")
    w2c_filed_batch!(company, employee: employee, before: w2c_values, after: w2c_values("social_security_wages" => "50500.00"),
      before_ssn: "123456789", agencies: %w[ssa], filing_records: { "ssa" => w2c_amendment_record(company, parent: original) })
    get "#{base}/#{batch['id']}/employee_baseline", params: { employee_id: employee.id }
    baseline = response.parsed_body.dig("data", "baselines", "ssa")
    expect(baseline).to include("ssn_masked" => "XXX-XX-6789")
    expect(baseline.dig("values", "social_security_wages")).to eq("50500.00")
    expect(response.body).not_to include("123456789")

    get "#{base}/#{batch['id']}/employee_baseline", params: { employee_id: 999_999_999 }
    expect(response).to have_http_status(:not_found)
  end

  it "returns 409 on a stale lock_version and keeps the batch unchanged" do
    batch = create_batch
    patch "#{base}/#{batch['id']}", params: { reason_summary: "Changed", lock_version: batch["lock_version"] + 5 }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("stale_object")
    expect(W2cCorrectionBatch.find(batch["id"]).reason_summary).to eq("Box 3 understated after a missed bonus")

    post "#{base}/#{batch['id']}/items", params: { employee_id: 999_999_999, before_ssn: "123456789", lock_version: batch["lock_version"] }, as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "suggests Correct Information without changing Previously Reported" do
    batch = add_item(create_batch)
    allow_any_instance_of(W2GuAggregator).to receive(:generate).and_return(employees: [ {
      employee_id: employee.id, box1_wages_tips_other_comp: 52_000.0, box2_federal_income_tax_withheld: 4100.0,
      box3_social_security_wages: 52_000.0, box4_social_security_tax_withheld: 3224.0, box5_medicare_wages_tips: 52_000.0,
      box6_medicare_tax_withheld: 754.0, box7_social_security_tips: 0.0, box12: [], box13_retirement_plan: false
    } ])
    get "#{base}/#{batch['id']}/suggestions", params: { employee_id: employee.id }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "after_values", "social_security_wages")).to eq("52000.00")
    expect(response.parsed_body.dig("data", "employee_ssn_masked")).to eq("XXX-XX-3456")
    expect(response.body).not_to include("555123456", "555-12-3456")
    expect(W2cCorrectionItem.find(batch["items"].first["id"]).canonical_before["social_security_wages"]).to eq("50000.00")

    post "#{base}/#{batch['id']}/items", params: { employee_id: employee.id, use_employee_ssn_for_after: true, lock_version: batch["lock_version"] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "items", 0, "after_ssn_masked")).to eq("XXX-XX-3456")
  end

  it "prints the summary PDF with no-store headers and a document_access audit entry" do
    batch = add_item(create_batch)
    get "#{base}/#{batch['id']}/summary_pdf"
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.body).not_to include("123456789")
    audit = AuditLog.find_by!(action: "w2c_correction_batches#summary_pdf", record_id: batch["id"])
    expect(audit).to have_attributes(event_category: "document_access", record_type: "w2c_correction_batches")
    expect(audit.metadata).to include("draft" => true)
  end

  it "uploads, replaces, and keeps every external original proof retained and downloadable, including after switch-off" do
    batch = create_batch
    post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "ssa", file: upload, lock_version: batch["lock_version"] }
    expect(response).to have_http_status(:created), response.body
    batch = response.parsed_body["data"]
    first_id = batch.dig("originals", "ssa", "external_document", "id")
    first = ClientDocument.find(first_id)
    expect(first).to have_attributes(category: "filing_evidence", visible_to_client: false, evidence_retained: true)

    replacement = create(:client_document, company: company, uploaded_by: org_admin, scan_status: "clean", visible_to_client: false)
    post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "ssa", client_document_id: replacement.id, lock_version: batch["lock_version"] }
    expect(response).to have_http_status(:created), response.body
    batch = response.parsed_body["data"]
    expect(batch.dig("originals", "ssa", "external_document", "id")).to eq(replacement.id)
    history = batch["evidence_history"]
    expect(history.map { |entry| [ entry["document_id"], entry["active"] ] }).to eq([ [ first_id, false ], [ replacement.id, true ] ])
    expect(history.last["previous_document_id"]).to eq(first_id)
    expect(AuditLog.where(action: W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION, record_id: batch["id"]).count).to eq(2)
    expect(replacement.reload.evidence_retained).to be(true)

    [ first, replacement ].each do |document|
      expect(document.reload.hard_retained_evidence?).to be(true)
      expect { document.archive_or_destroy!(actor: org_admin) }.to raise_error(ClientDocument::RetainedEvidenceError)
      expect do
        ClientDocument.transaction(requires_new: true) { ClientDocument.where(id: document.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)
    end

    latest = CompanyModuleSwitch.where(company: company, key: W2cCorrectionBatch::SWITCH_KEY).order(:id).last
    ModuleSwitch.turn_off!(company, W2cCorrectionBatch::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause module")

    get "#{base}/#{batch['id']}/evidence/#{first_id}/download"
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(AuditLog.where(action: "w2c_correction_batches#download_evidence", record_id: first_id, event_category: "document_access")).to exist

    get "/api/v1/admin/client_documents/#{first_id}/download"
    expect(response).to have_http_status(:ok), response.body

    unrelated = create(:client_document, company: company, uploaded_by: org_admin, scan_status: "clean")
    get "#{base}/#{batch['id']}/evidence/#{unrelated.id}/download"
    expect(response).to have_http_status(:not_found)
  end

  it "redacts an SSN-shaped confirmation number on a linked in-app original in the detail JSON and summary PDF" do
    original = w2c_original_record(company, agency: "ssa", confirmation: "123-45-6789")
    post base, params: { tax_year: 2025, target_agencies: %w[ssa], ssa_original_filing_record_id: original.id }, as: :json
    expect(response).to have_http_status(:created), response.body
    batch = add_item(response.parsed_body.fetch("data"))

    get base
    listed = response.parsed_body.fetch("data").find { |row| row["id"] == batch["id"] }
    expect(listed).to include("tax_year" => 2025, "ssa_original_filing_record_id" => original.id, "drt_original_filing_record_id" => nil)
    expect(response.body).not_to include("123-45-6789", "45-6789")

    get "#{base}/#{batch['id']}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "originals", "ssa", "filing_record", "confirmation_number")).to eq("[REDACTED]")
    expect(response.body).not_to include("123-45-6789", "45-6789")

    get "#{base}/#{batch['id']}/summary_pdf"
    expect(response).to have_http_status(:ok)
    text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(text).to include("confirmation [REDACTED]")
    expect(text).not_to include("123-45-6789")
  end

  it "redacts SSN-shaped proof file names in proof history, linkable files, and audit metadata" do
    batch = create_batch
    ssn_upload = Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain",
      original_filename: "123-45-6789.txt")
    post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "ssa", file: ssn_upload, lock_version: batch["lock_version"] }
    expect(response).to have_http_status(:created), response.body
    batch = response.parsed_body["data"]
    uploaded = ClientDocument.find(batch.dig("originals", "ssa", "external_document", "id"))
    expect(uploaded.file_name).to eq("[REDACTED].txt")
    expect(uploaded.file_key).not_to include("123-45-6789", "123_45_6789")

    # An existing client file named after an SSN is linked as Guam DRT proof.
    existing = create(:client_document, company: company, uploaded_by: org_admin, scan_status: "clean", visible_to_client: false,
      title: "Original 123 45 6789", file_name: "123-45-6789.pdf")
    get "#{base}/linkable_documents"
    expect(response.parsed_body["data"].find { |doc| doc["id"] == existing.id }).to include("title" => "Original [REDACTED]", "file_name" => "[REDACTED].pdf")
    expect(response.body).not_to include("45-6789", "45 6789")

    post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "drt", client_document_id: existing.id, lock_version: batch["lock_version"] }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "originals", "drt", "external_document")).to include("title" => "Original [REDACTED]", "file_name" => "[REDACTED].pdf")
    expect(response.parsed_body.dig("data", "evidence_history").map { |entry| entry["file_name"] }).to eq([ "[REDACTED].txt", "[REDACTED].pdf" ])
    expect(response.body).not_to include("45-6789", "45 6789")

    get "#{base}/#{batch['id']}/evidence/#{uploaded.id}/download"
    expect(response).to have_http_status(:ok), response.body
    audits = AuditLog.where(record_id: [ batch["id"], uploaded.id ], action: [ W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION, "w2c_correction_batches#download_evidence" ])
    expect(audits.count).to eq(3)
    audits.each do |audit|
      expect([ audit.metadata.to_json, audit.subject_name.to_s ].join).not_to include("45-6789", "45 6789")
    end
    expect(audits.where(action: W2cCorrectionBatch::EVIDENCE_AUDIT_ACTION).map { |audit| audit.metadata["file_name"] }).to contain_exactly("[REDACTED].txt", "[REDACTED].pdf")
  end

  it "keeps recorded batches, items, proof history, and the PDF readable after switch-off while refusing writes" do
    batch = add_item(create_batch)
    item_id = batch["items"].first["id"]
    latest = CompanyModuleSwitch.where(company: company, key: W2cCorrectionBatch::SWITCH_KEY).order(:id).last
    ModuleSwitch.turn_off!(company, W2cCorrectionBatch::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause module")

    get base
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["meta"]).to include("switch_on" => false, "writable" => false, "batch_count" => 1)
    get "#{base}/#{batch['id']}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "permissions")).to include("writable" => false, "editable" => false)
    expect(response.parsed_body.dig("data", "items", 0, "before_ssn_masked")).to eq("XXX-XX-6789")
    get "#{base}/#{batch['id']}/summary_pdf"
    expect(response).to have_http_status(:ok)

    post base, params: { tax_year: 2025 }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("module_switch_off")
    patch "#{base}/#{batch['id']}/items/#{item_id}/furnishing", params: { furnishing_method: "portal" }, as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{base}/#{batch['id']}/void", params: { reason: "x", lock_version: batch["lock_version"] }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(W2cCorrectionItem.find(item_id).furnishing_method).to eq("pending")
  end

  it "records per-employee furnishing and the Guam DRT W-2cGU sibling status" do
    batch = add_item(create_batch)
    item_id = batch["items"].first["id"]
    patch "#{base}/#{batch['id']}/items/#{item_id}/furnishing", params: { furnishing_method: "paper_handed", furnished_on: "2026-12-09" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "items", 0)).to include("furnishing_method" => "paper_handed", "furnished_by_name" => "Admin Operator")
    expect(response.parsed_body.dig("data", "furnished_count")).to eq(1)

    batch = response.parsed_body["data"]
    patch "#{base}/#{batch['id']}/drt_sibling_tracking", params: { status: "prepared", channel: "guamtax_upload", lock_version: batch["lock_version"] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "drt_sibling_tracking")).to include("status" => "prepared", "channel" => "guamtax_upload")
  end

  it "forbids client users on every endpoint" do
    batch = add_item(create_batch)
    act_as(client_user, company)
    item_id = batch["items"].first["id"]
    [
      [ :get, base ], [ :get, "#{base}/#{batch['id']}" ], [ :post, base ], [ :patch, "#{base}/#{batch['id']}" ],
      [ :post, "#{base}/#{batch['id']}/items" ], [ :delete, "#{base}/#{batch['id']}/items/#{item_id}" ],
      [ :patch, "#{base}/#{batch['id']}/items/#{item_id}/furnishing" ], [ :post, "#{base}/#{batch['id']}/review" ],
      [ :post, "#{base}/#{batch['id']}/ready" ], [ :post, "#{base}/#{batch['id']}/void" ],
      [ :post, "#{base}/#{batch['id']}/external_original_evidence" ], [ :get, "#{base}/#{batch['id']}/summary_pdf" ],
      [ :get, "#{base}/#{batch['id']}/suggestions" ], [ :get, "#{base}/employee_options" ],
      [ :get, "#{base}/#{batch['id']}/employee_baseline" ], [ :post, "#{base}/#{batch['id']}/shared_baseline_attestation" ]
    ].each do |verb, path|
      public_send(verb, path)
      expect(response).to have_http_status(:forbidden), "#{verb} #{path} -> #{response.status}"
    end
  end

  it "refuses writes in a practice copy even for an organization admin" do
    sandbox = create(:company, organization: organization, name: "Harbor Practice", payroll_environment: "migration_rehearsal",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now)
    act_as(org_admin, sandbox)
    post base, params: { tax_year: 2025 }, as: :json
    expect(response).to have_http_status(:forbidden), response.body
    expect(W2cCorrectionBatch.where(company_id: sandbox.id)).to be_empty
    get base
    expect(response.parsed_body.dig("meta", "writable")).to be(false) if response.successful?
  end

  it "isolates batches to the selected company" do
    batch = create_batch
    other = create(:company, organization: organization, name: "Other Client")
    act_as(org_admin, other)
    get "#{base}/#{batch['id']}"
    expect(response).to have_http_status(:not_found)
  end

  it "serializes linked same-company agency notices on index and show, including after switch-off" do
    batch = create_batch
    notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "ssa",
        notice_code: "CAWR-2025",
        title: "W-2 wage mismatch inquiry",
        tax_year: 2025,
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        response_due_on: "2026-12-20",
        linked_w2c_batch_id: batch["id"]
      }
    )

    get base
    expect(response).to have_http_status(:ok), response.body
    index_batch = response.parsed_body.fetch("data").find { |b| b["id"] == batch["id"] }
    expect(index_batch["linked_agency_notices"]).to contain_exactly(
      include(
        "id" => notice.id,
        "agency" => "ssa",
        "notice_code" => "CAWR-2025",
        "title" => "W-2 wage mismatch inquiry",
        "status" => "open",
        "response_due_on" => "2026-12-20"
      )
    )

    # Turn off Phase 1 switch -> linked notices remain readable on show
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: W2cCorrectionBatch::SWITCH_KEY)
    ModuleSwitch.turn_off!(company, W2cCorrectionBatch::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Testing switch-off readability")

    get "#{base}/#{batch['id']}"
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("meta", "switch_on")).to be(false)
    expect(response.parsed_body.dig("data", "linked_agency_notices")).to contain_exactly(
      include("id" => notice.id, "notice_code" => "CAWR-2025")
    )
  end

  it "redacts SSN-shaped text in linked agency notice codes and titles on index and show while preserving ordinary codes" do
    batch = create_batch
    ssn_notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "ssa",
        notice_code: "SSA-123-45-6789",
        title: "Wage mismatch for 987-65-4321",
        tax_year: 2025,
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        response_due_on: "2026-12-20",
        linked_w2c_batch_id: batch["id"]
      }
    )
    ordinary_notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
      company: company,
      attributes: {
        agency: "ssa",
        notice_code: "CAWR-2025",
        title: "Annual wage reconciliation inquiry",
        tax_year: 2025,
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        response_due_on: "2026-12-25",
        linked_w2c_batch_id: batch["id"]
      }
    )

    expected_notices = [
      include(
        "id" => ssn_notice.id,
        "notice_code" => "SSA-[REDACTED]",
        "title" => "Wage mismatch for [REDACTED]"
      ),
      include(
        "id" => ordinary_notice.id,
        "notice_code" => "CAWR-2025",
        "title" => "Annual wage reconciliation inquiry"
      )
    ]

    get base
    expect(response).to have_http_status(:ok), response.body
    index_batch = response.parsed_body.fetch("data").find { |b| b["id"] == batch["id"] }
    expect(index_batch["linked_agency_notices"]).to match_array(expected_notices)
    expect(response.body).not_to include("123-45-6789", "987-65-4321")

    get "#{base}/#{batch['id']}"
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("data", "linked_agency_notices")).to match_array(expected_notices)
    expect(response.body).not_to include("123-45-6789", "987-65-4321")
  end

  it "excludes 1099 contractors from W-2c employee_options while keeping W-2 employees and includes split names" do
    contractor = create(:employee, company: company, first_name: "Casey", last_name: "Contractor", employment_type: "contractor")
    salary_employee = create(:employee, company: company, first_name: "Sam", middle_name: "K", last_name: "Salaried", employment_type: "salary")

    get "#{base}/employee_options"
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body.fetch("data")
    returned_ids = rows.map { |row| row.fetch("id") }
    expect(returned_ids).to include(employee.id, salary_employee.id)
    expect(returned_ids).not_to include(contractor.id)
    expect(rows.find { |row| row["id"] == salary_employee.id }).to include(
      "first_name" => "Sam",
      "middle_name" => "K",
      "last_name" => "Salaried"
    )
  end

  it "surfaces EFW2C preflight blockers before review and mark_ready and uses UI-matching column names on item validation errors" do
    batch = create_batch(agencies: %w[ssa])

    # Missing names report Previously Reported / Correct Information labels instead of Before/After values
    post "#{base}/#{batch['id']}/items", params: {
      employee_id: employee.id, before_ssn: "123-45-6789",
      before_values: w2c_values("first_name" => "", "last_name" => ""),
      after_values: w2c_values("first_name" => "", "last_name" => "", "social_security_wages" => "51000.00"),
      lock_version: batch["lock_version"]
    }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Previously Reported values", "Correct Information values")
    expect(response.parsed_body["error"]).not_to include("Before values", "After values")

    # Digit-only last name and 9xx SSN are caught in review_blockers and efw2c_problems before locking draft
    post "#{base}/#{batch['id']}/items", params: {
      employee_id: employee.id, before_ssn: "900-00-0001",
      before_values: w2c_values("first_name" => "Employee", "last_name" => "01"),
      after_values: w2c_values("first_name" => "Employee", "last_name" => "01", "social_security_wages" => "51000.00"),
      lock_version: batch["lock_version"]
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    batch = response.parsed_body.fetch("data")
    expect(batch.dig("readiness", "review_blockers")).to include(
      a_string_matching(/valid 9-digit Correct SSN is required/),
      a_string_matching(/last name must contain letters \(A-Z\) for SSA EFW2C/)
    )
    expect(batch.dig("readiness", "efw2c_problems")).to include(
      a_string_matching(/valid 9-digit Correct SSN is required/),
      a_string_matching(/last name must contain letters \(A-Z\) for SSA EFW2C/)
    )

    # Fix employee SSN and name, walk to reviewed, then remove submitter -> mark_ready blocks with submitter problem
    post "#{base}/#{batch['id']}/items", params: {
      employee_id: employee.id, before_ssn: "123-45-6789",
      before_values: w2c_values("first_name" => "Ana", "last_name" => "Reyes"),
      after_values: w2c_values("first_name" => "Ana", "last_name" => "Reyes", "social_security_wages" => "51000.00"),
      lock_version: batch["lock_version"]
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    batch = response.parsed_body.fetch("data")
    batch = post_step(batch, "verify_baseline")
    expect(response).to have_http_status(:ok), response.body
    batch = post_step(batch, "review")
    expect(response).to have_http_status(:ok), response.body
    batch = post_step(batch, "ssa_complete", verified_on: "2026-12-09", reference_or_note: "BSO shows SSA Complete")
    expect(response).to have_http_status(:ok), response.body

    submitter.destroy!
    get "#{base}/#{batch['id']}"
    expect(response.parsed_body.dig("data", "readiness", "ready_blockers")).to include(
      a_string_matching(/Add the practice submitter profile/)
    )
    post_step(batch, "ready")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Add the practice submitter profile")
  end

  it "lists every file not held by its safety check while scanner enforcement is off, and only clean files when it is on" do
    docs = %w[not_scanned pending clean infected error].index_with do |status|
      create(:client_document, company: company, uploaded_by: org_admin, scan_status: status, title: "Original #{status}")
    end

    get "#{base}/linkable_documents"
    expect(response.parsed_body["data"].map { |doc| doc["id"] }).to contain_exactly(docs["not_scanned"].id, docs["clean"].id)

    enforce_upload_scans!
    get "#{base}/linkable_documents"
    expect(response.parsed_body["data"].map { |doc| doc["id"] }).to eq([ docs["clean"].id ])
  end
end
