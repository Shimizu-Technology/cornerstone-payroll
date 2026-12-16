# frozen_string_literal: true

require "rails_helper"

# The four flows that upload a client document and link it in one
# transaction (PR #967, "Before turning enforcement on"). With a scanner that
# starts uploads pending, the upload links while pending and queues its scan,
# but every read refuses it until the scan records clean. A pending file
# picked by id is still refused at link time.
RSpec.describe "Upload-then-link flows under upload scanning", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers
  include UploadScanHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Supply Co", ein: "66-1234567") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Admin Operator") }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }
  let(:blocked_reads) { %w[pending infected error] }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } } # 2026-12-10 12:00 ChST

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    clear_enqueued_jobs
    [
      Api::V1::Admin::AgencyNoticesController, Api::V1::Admin::W2cCorrectionBatchesController,
      Api::V1::Admin::Form941xCorrectionsController, Api::V1::Admin::PayrollFilingRecordsController,
      Api::V1::Admin::ClientDocumentsController
    ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { User.find(org_admin.id) }
      allow_any_instance_of(controller).to receive(:current_company_id) { company.id }
      allow_any_instance_of(controller).to receive(:current_company) { Company.find(company.id) }
    end
  end

  def upload_file
    Rack::Test::UploadedFile.new(fixture_path, "text/plain")
  end

  def scan_jobs
    enqueued_jobs.select { |job| job[:job] == ScanClientDocumentJob }.map { |job| job[:args] }
  end

  def picked(status)
    create(:client_document, company: company, uploaded_by: org_admin, category: "filing_evidence", visible_to_client: false,
      scan_status: status, title: "Picked #{status}")
  end

  # Checks a flow's own download route and the shared document download and
  # preview. A clean text file may still have no preview, so the preview only
  # checks the scan gate.
  def expect_reads(document, path, allowed:)
    shared = "/api/v1/admin/client_documents/#{document.id}"
    [ path, "#{shared}/download", "#{shared}/preview" ].uniq.each do |read|
      get read
      label = "#{read} (#{document.reload.scan_status}): #{response.status} #{response.body.first(200)}"
      refused = response.status == 422 && response.parsed_body["error"].to_s.match?(/safety check/)
      expect(refused).to be(!allowed), label
      expect(response).to have_http_status(:ok), label if allowed && !read.end_with?("/preview")
    end
  end

  # Upload committed pending: a queued scan, reads refused while pending,
  # infected or error, and allowed once the scan records clean.
  def expect_scanned_before_reads(document, path)
    expect(document.reload.scan_status).to eq("pending")
    expect(scan_jobs.count([ document.id ])).to eq(1)

    blocked_reads.each do |status|
      document.update_columns(scan_status: status)
      expect_reads(document, path, allowed: false)
    end

    document.update_columns(scan_status: "pending")
    ScanClientDocumentJob.perform_now(document.id)
    expect(document.reload.scan_status).to eq("clean")
    expect_reads(document, path, allowed: true)
  end

  def expect_unscanned_upload(document, path)
    expect(document.reload.scan_status).to eq("not_scanned")
    expect(scan_jobs).to be_empty
    expect_reads(document, path, allowed: true)
  end

  describe "ClientDocument link-time scan check" do
    it "lets only the in-memory upload link before its scan starts, and starts it pending under a scanner" do
      enforce_upload_scans!
      document = nil
      ClientDocument.transaction do
        document = ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
          file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
        expect(document).to be_awaiting_link_scan
        expect(document).to be_linkable_scan_status
        expect { document.ensure_linkable! }.not_to raise_error
        expect { document.ensure_usable_for!(:download) }.to raise_error(ClientDocumentScanner::Blocked)

        loaded = ClientDocument.find(document.id)
        expect(loaded).not_to be_awaiting_link_scan
        expect(loaded).not_to be_linkable_scan_status
        expect { loaded.ensure_linkable! }.to raise_error(ClientDocumentScanner::Blocked)

        document.start_scan_after_link!
        expect(document).not_to be_awaiting_link_scan
        expect(document.scan_status).to eq("pending")
        expect(document).not_to be_linkable_scan_status
      end
      expect(scan_jobs).to eq([ [ document.id ] ])
      expect(document.reload.scan_status).to eq("pending")
    end

    it "refuses to create a linkable upload outside a transaction" do
      allow(ClientDocument.connection).to receive(:transaction_open?).and_return(false)
      expect do
        ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
          file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
      end.to raise_error(ArgumentError, /inside the linking transaction/)
      expect(ClientDocument.count).to eq(0)
    end

    it "keeps a pending, infected or error upload out of the shortcut" do
      enforce_upload_scans!
      document = ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
        file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
      blocked_reads.each do |status|
        document.scan_status = status
        expect(document).not_to be_awaiting_link_scan
        expect(document).not_to be_linkable_scan_status
      end
    end

    it "refuses to commit an upload whose scan was never started" do
      enforce_upload_scans!
      expect do
        ClientDocument.transaction do
          ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
            file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
        end
      end.to raise_error(ClientDocument::LinkScanNotStarted)
      expect(ClientDocument.count).to eq(0)
    end

    it "keeps refusing a not_scanned upload when enforcement is on without a real scanner" do
      allow(ClientDocumentScanner).to receive(:enforcement).and_return(true)
      document = ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
        file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
      expect(document).not_to be_awaiting_link_scan
      expect(document).not_to be_linkable_scan_status
      expect { document.ensure_linkable! }.to raise_error(ClientDocumentScanner::Blocked)
    end

    it "changes nothing under the no-op scanner" do
      document = ClientDocument.create_for_link!(company: company, uploaded_by: org_admin, title: "Proof", category: "filing_evidence",
        file_name: "proof.txt", file_key: "client_documents/proof.txt", content_type: "text/plain", file_size: 10)
      expect { document.start_scan_after_link! }.not_to(change { document.reload.updated_at })
      expect(document.scan_status).to eq("not_scanned")
      expect(scan_jobs).to be_empty
    end
  end

  describe "agency notice proof" do
    let(:notice) do
      ModuleSwitch.turn_on!(company, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: nil)
      AgencyNotices::NoticeService.new(actor: org_admin).create!(company: company, attributes: {
        agency: "irs", notice_code: "CP161", title: "Balance due", notice_date: "2026-12-01", received_on: "2026-12-03"
      })
    end
    let(:base) { "/api/v1/admin/agency_notices/#{notice.id}" }

    def upload_proof
      post "#{base}/documents", params: { file: upload_file, role: "notice_copy" }
      expect(response).to have_http_status(:created), response.body
      ClientDocument.find(response.parsed_body.dig("data", "documents", 0, "client_document_id"))
    end

    def link_picked(document)
      post "#{base}/documents", params: { client_document_id: document.id, role: "supporting_evidence" }
    end

    def picker_ids
      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company.id }
      response.parsed_body.fetch("data").map { |doc| doc["id"] }
    end

    it "keeps today's behavior with enforcement off and the no-op scanner" do
      document = upload_proof
      expect_unscanned_upload(document, "#{base}/documents/#{document.id}/download")

      pending = picked("pending")
      link_picked(pending)
      expect(response).to have_http_status(:unprocessable_content)
      link_picked(picked("not_scanned"))
      expect(response).to have_http_status(:created), response.body
    end

    it "links its own pending upload and holds every read until the scan is clean" do
      enforce_upload_scans!
      document = upload_proof
      expect(AgencyNoticeDocument.where(agency_notice: notice, client_document: document)).to exist
      expect(AgencyNoticeEvent.where(agency_notice: notice, client_document: document, event_type: "document_attached")).to exist
      expect(picker_ids).not_to include(document.id)
      expect_scanned_before_reads(document, "#{base}/documents/#{document.id}/download")
      expect(picker_ids).to include(document.id)
    end

    it "still refuses a picked file that is not clean" do
      enforce_upload_scans!
      %w[not_scanned pending infected error].each do |status|
        document = picked(status)
        expect { link_picked(document) }.not_to change(AgencyNoticeDocument, :count)
        expect(response).to have_http_status(:unprocessable_content), "#{status}: #{response.status}"
      end
      link_picked(picked("clean"))
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "W-2c external original proof" do
    let(:base) { "/api/v1/admin/w2c_correction_batches" }
    let(:batch) do
      ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: org_admin, expected_id: nil)
      post base, params: {
        tax_year: 2025, target_agencies: %w[ssa], reason_summary: "Box 3 understated after a missed bonus",
        ssa_external_original_reference: w2c_external_reference
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.fetch("data")
    end

    def upload_proof
      post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "ssa", file: upload_file, lock_version: batch["lock_version"] }
      expect(response).to have_http_status(:created), response.body
      ClientDocument.find(response.parsed_body.dig("data", "originals", "ssa", "external_document", "id"))
    end

    def link_picked(document)
      lock_version = W2cCorrectionBatch.find(batch["id"]).lock_version
      post "#{base}/#{batch['id']}/external_original_evidence", params: { agency: "ssa", client_document_id: document.id, lock_version: lock_version }
    end

    def picker_ids
      get "#{base}/linkable_documents"
      response.parsed_body.fetch("data").map { |doc| doc["id"] }
    end

    it "keeps today's behavior with enforcement off and the no-op scanner" do
      document = upload_proof
      expect_unscanned_upload(document, "#{base}/#{batch['id']}/evidence/#{document.id}/download")

      link_picked(picked("pending"))
      expect(response).to have_http_status(:unprocessable_content)
      link_picked(picked("not_scanned"))
      expect(response).to have_http_status(:created), response.body
    end

    it "links its own pending upload and holds every read until the scan is clean" do
      enforce_upload_scans!
      document = upload_proof
      expect(W2cCorrectionBatch.find(batch["id"]).ssa_external_original_document_id).to eq(document.id)
      expect(document.reload.evidence_retained).to be(true)
      expect(picker_ids).not_to include(document.id)
      expect_scanned_before_reads(document, "#{base}/#{batch['id']}/evidence/#{document.id}/download")
      expect(picker_ids).to include(document.id)
    end

    it "verifies Previously Reported values and marks ready only once the proof is clean" do
      enforce_upload_scans!
      create(:employee, company: company, first_name: "Ana", last_name: "Reyes", ssn_encrypted: "555-12-3456")
      FilingSubmitter.create!(organization: organization, ein: "66-7654321", name: "Pacific Practice", address_line1: "200 Chalan Santo Papa",
        city: "Hagatna", state: "GU", zip: "96910", contact_name: "Filing Contact", contact_phone: "6715551234",
        contact_email: "filing@example.com", bso_user_id: "ABCDEFGH")
      document = upload_proof
      step = lambda do |path, extra = {}|
        post "#{base}/#{batch['id']}/#{path}", params: { lock_version: W2cCorrectionBatch.find(batch["id"]).lock_version }.merge(extra), as: :json
      end
      post "#{base}/#{batch['id']}/items", params: {
        employee_id: Employee.find_by!(company: company, first_name: "Ana").id, before_ssn: "123-45-6789", after_ssn: "123-45-6780",
        before_values: w2c_values, after_values: w2c_values("social_security_wages" => "51000.00"),
        correction_reason: "Missed bonus", lock_version: W2cCorrectionBatch.find(batch["id"]).lock_version
      }, as: :json
      expect(response).to have_http_status(:ok), response.body

      step.call("verify_baseline")
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to match(/safety check/)
      expect(W2cCorrectionBatch.find(batch["id"]).baseline_verified_at).to be_nil

      ScanClientDocumentJob.perform_now(document.id)
      step.call("verify_baseline")
      expect(response).to have_http_status(:ok), response.body
      step.call("review")
      expect(response).to have_http_status(:ok), response.body
      step.call("ssa_complete", verified_on: "2026-12-09", reference_or_note: "BSO shows SSA Complete")
      expect(response).to have_http_status(:ok), response.body

      blocked_reads.each do |status|
        document.update_columns(scan_status: status)
        step.call("ready")
        expect(response).to have_http_status(:unprocessable_content), "#{status}: #{response.body}"
        expect(response.parsed_body["error"]).to match(/safety check/)
        expect(W2cCorrectionBatch.find(batch["id"]).status).to eq("reviewed")
      end
      document.update_columns(scan_status: "clean")
      step.call("ready")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "status")).to eq("ready_to_file")
    end

    it "still refuses a picked file that is not clean" do
      enforce_upload_scans!
      batch
      %w[not_scanned pending infected error].each do |status|
        document = picked(status)
        expect { link_picked(document) }.not_to(change { W2cCorrectionBatch.find(batch["id"]).ssa_external_original_document_id })
        expect(response).to have_http_status(:unprocessable_content), "#{status}: #{response.status}"
      end
      link_picked(picked("clean"))
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "Form 941-X evidence" do
    let(:base) { "/api/v1/admin/form_941x_corrections" }
    let(:reference) { { original_filed_on: "2026-10-30", original_form_variant: "941", confirmation_number: "IRS-77" } }
    let(:correction) do
      ModuleSwitch.turn_on!(company, Form941xCorrection::SWITCH_KEY, actor: org_admin, expected_id: nil)
      post base, params: {
        tax_year: 2026, quarter: 3, process_type: "underreported",
        part4_explanation: "Bonus wages were omitted from the original return.",
        amended_schedule_b: { depositor_schedule: "monthly" },
        cawr_w2_certification: { line_3_certified: true, w2_status: "w2_not_yet_filed", w2c_required: false,
          explanation: "Current-year 2026 Forms W-2 have not been filed yet." },
        line_values: {
          line_8_ss_wages: { corrected: "11000.00", previously_reported: "10000.00", share_split: "both_shares" },
          line_12_medicare_wages_tips: { corrected: "11000.00", previously_reported: "10000.00" }
        }
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.fetch("data")
    end

    def lock_version = Form941xCorrection.find(correction["id"]).lock_version

    def upload_proof(field)
      params = { file: upload_file, lock_version: lock_version }
      params[:external_original_reference] = reference if field == "external_original"
      post "#{base}/#{correction['id']}/#{field}_evidence", params: params
      expect(response).to have_http_status(:created), response.body
      ClientDocument.find(response.parsed_body.dig("data", "evidence", field, "id"))
    end

    def link_picked(document)
      post "#{base}/#{correction['id']}/external_original_evidence",
        params: { client_document_id: document.id, lock_version: lock_version, external_original_reference: reference }, as: :json
    end

    it "keeps today's behavior with enforcement off and the no-op scanner" do
      document = upload_proof("external_original")
      expect_unscanned_upload(document, "#{base}/#{correction['id']}/documents/#{document.id}/download")

      link_picked(picked("pending"))
      expect(response).to have_http_status(:unprocessable_content)
      link_picked(picked("not_scanned"))
      expect(response).to have_http_status(:created), response.body
    end

    it "links its own pending upload and holds every read until the scan is clean" do
      enforce_upload_scans!
      %w[external_original statute_extension].each do |field|
        document = upload_proof(field)
        expect(Form941xCorrection.find(correction["id"]).public_send(Form941xCorrection::EVIDENCE_FIELDS.fetch(field))).to eq(document.id)
        expect_scanned_before_reads(document, "#{base}/#{correction['id']}/documents/#{document.id}/download")
      end
    end

    it "verifies Column 2 and marks ready only once the proof is clean" do
      enforce_upload_scans!
      document = upload_proof("external_original")
      step = lambda do |path, extra = {}|
        post "#{base}/#{correction['id']}/#{path}", params: { lock_version: lock_version }.merge(extra), as: :json
      end
      verify = lambda do
        get "#{base}/#{correction['id']}"
        step.call("verify_baseline", expected_baseline_fingerprint: response.parsed_body.dig("data", "baseline", "fingerprint"))
      end

      verify.call
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to match(/safety check/)
      expect(Form941xCorrection.find(correction["id"]).baseline_verified_at).to be_nil

      ScanClientDocumentJob.perform_now(document.id)
      verify.call
      expect(response).to have_http_status(:ok), response.body
      step.call("review")
      expect(response).to have_http_status(:ok), response.body

      blocked_reads.each do |status|
        document.update_columns(scan_status: status)
        step.call("mark_ready")
        expect(response).to have_http_status(:unprocessable_content), "#{status}: #{response.body}"
        expect(response.parsed_body["error"]).to match(/safety check/)
        expect(Form941xCorrection.find(correction["id"]).status).to eq("reviewed")
      end
      document.update_columns(scan_status: "clean")
      step.call("mark_ready")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "status")).to eq("ready_to_file")
    end

    it "refuses to split a draft into a paired group while its uploaded proof is still being scanned" do
      enforce_upload_scans!
      document = upload_proof("external_original")
      split = lambda do
        post "#{base}/#{correction['id']}/split_into_paired_group", params: {
          lock_version: lock_version,
          claim_attributes: {
            overreporting_recovery_kind: "paid_refund_or_credit",
            line_values: { line_12_medicare_wages_tips: { corrected: "9000.00", previously_reported: "10000.00" } }
          }
        }, as: :json
      end

      expect { split.call }.not_to change(Form941xCorrection, :count)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to match(/safety check/)

      ScanClientDocumentJob.perform_now(document.id)
      expect(document.reload.scan_status).to eq("clean")
      expect { split.call }.to change(Form941xCorrection, :count).by(1)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "adjustment", "id")).to eq(correction["id"])
    end

    it "still refuses a picked file that is not clean" do
      enforce_upload_scans!
      correction
      %w[not_scanned pending infected error].each do |status|
        document = picked(status)
        expect { link_picked(document) }.not_to(change { Form941xCorrection.find(correction["id"]).external_original_document_id })
        expect(response).to have_http_status(:unprocessable_content), "#{status}: #{response.status}"
      end
      link_picked(picked("clean"))
      expect(response).to have_http_status(:created), response.body
    end
  end

  describe "payroll filing evidence" do
    let(:base) { "/api/v1/admin/payroll_filing_records/events" }
    let(:source) do
      PayrollFilingSourceSnapshot::Result.new(snapshot: { schema_version: "v1", company_id: company.id }, fingerprint: "c" * 64)
    end
    let(:attributes) do
      { filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "submitted", occurred_at: Time.current.iso8601,
        reference_number: "W1-RECEIPT-123", preparer_name: "Dana Accountant", signer_name: "Client Owner" }
    end

    before do
      allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))
      packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: org_admin)
      packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    end

    def upload_proof
      expect do
        post base, params: attributes.merge(idempotency_key: SecureRandom.uuid, file: upload_file)
      end.to change(PayrollFilingEvent, :count).by(1)
      expect(response).to have_http_status(:created), response.body
      ClientDocument.find(response.parsed_body.dig("filing", "events", 0, "evidence_document", "id"))
    end

    def record_picked(document)
      PayrollFilingEvidenceRecorder.new(company: company, actor: org_admin, evidence_document: document,
        attributes: attributes.merge(company_id: company.id, idempotency_key: SecureRandom.uuid)).call
    end

    it "keeps today's behavior with enforcement off and the no-op scanner" do
      expect { record_picked(picked("pending")) }.to raise_error(PayrollFilingEvidenceRecorder::Error, /safety check/)
      clear_enqueued_jobs # the picked pending file's own scan
      document = upload_proof
      expect_unscanned_upload(document, "/api/v1/admin/client_documents/#{document.id}/download")
    end

    it "keeps accepting a picked not_scanned file with enforcement off" do
      expect(record_picked(picked("not_scanned"))).to be_a(PayrollFilingEvent)
    end

    it "links its own pending upload and holds every read until the scan is clean" do
      enforce_upload_scans!
      document = upload_proof
      event = PayrollFilingEvent.find_by!(evidence_document_id: document.id)
      expect(event.to_status).to eq("submitted")
      expect(document.reload).to have_attributes(category: "filing_evidence", visible_to_client: false, evidence_retained: true)
      expect_scanned_before_reads(document, "/api/v1/admin/client_documents/#{document.id}/download")
    end

    it "uploads one file at a time for a link" do
      service = ClientDocumentUploadService.new(company_id: company.id, current_user: org_admin, for_link: true,
        params: ActionController::Parameters.new(files: [ upload_file, upload_file ], category: "filing_evidence"))
      expect { service.upload! }.to raise_error(ArgumentError, "Choose one file.")
    end

    it "still refuses a picked file that is not clean" do
      enforce_upload_scans!
      %w[not_scanned pending infected error].each do |status|
        expect { record_picked(picked(status)) }.to raise_error(PayrollFilingEvidenceRecorder::Error, /safety check/)
      end
      expect(PayrollFilingEvent.count).to eq(0)
      expect(record_picked(picked("clean"))).to be_a(PayrollFilingEvent)
    end
  end
end
