# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W-2c EFW2C download, channel eligibility, and transactional filing evidence binding", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, status: "active") }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "Harbor Supply Co",
      ein: "66-1234567",
      establishment_number: "A001",
      filing_contact_name: "Employer Contact",
      phone: "6715554321",
      email: "employer@example.com",
      address_line1: "100 Marine Corps Dr",
      city: "Hagatna",
      state: "GU",
      zip: "96910",
      kind_of_employer: "N",
      employment_code: "R"
    )
  end
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Payroll Admin") }
  let(:operator) { create(:user, role: :accountant, organization: organization, company: company, name: "Payroll Operator") }
  let(:employee) do
    create(
      :employee,
      company: company,
      first_name: "Ana",
      last_name: "Reyes",
      ssn_encrypted: "123-45-6789",
      address_line1: "123 Main St",
      city: "Tamuning",
      state: "GU",
      zip: "96913"
    )
  end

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

  before do
    ModuleSwitch.turn_on!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: nil)
    allow_any_instance_of(R2StorageService).to receive(:upload).and_return(true)
    allow_any_instance_of(R2StorageService).to receive(:delete).and_return(true)
  end

  def auth_headers(user, target_company = company)
    @acting_user = user
    @acting_company = target_company
    [ Api::V1::Admin::W2cCorrectionBatchesController, Api::V1::Admin::PayrollFilingRecordsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { User.find(@acting_user.id) }
      allow_any_instance_of(controller).to receive(:current_company_id) { @acting_company.id }
      allow_any_instance_of(controller).to receive(:current_company) { Company.find(@acting_company.id) }
      allow_any_instance_of(controller).to receive(:authorized_company_organization_id) { @acting_company.organization_id }
    end
    { "X-Company-Id" => target_company.id.to_s }
  end

  def uploaded_pdf(name = "receipt.pdf", body: "%PDF-1.4\n%W2cTestReceipt\n%%EOF\n")
    tempfile = Tempfile.new([ name, ".pdf" ])
    tempfile.binmode
    tempfile.write(body)
    tempfile.rewind
    Rack::Test::UploadedFile.new(tempfile.path, "application/pdf", original_filename: name)
  end

  def create_ready_batch(tax_year: 2026, agencies: %w[ssa drt], channel: "efw2c_upload", ssa_orig: nil, drt_orig: nil, ssa_ext: nil, drt_ext: nil, before_vals: nil, after_vals: nil)
    service = W2c::BatchService.new(actor: admin)
    batch = service.create!(
      company: company,
      attributes: {
        tax_year: tax_year,
        target_agencies: agencies,
        reason_summary: "Correct Box 3 wages",
        ssa_submission_channel: channel,
        ssa_original_filing_record_id: ssa_orig&.id,
        drt_original_filing_record_id: drt_orig&.id,
        ssa_external_original_reference: ssa_ext,
        drt_external_original_reference: drt_ext
      }.compact
    )
    service.upsert_item!(
      batch: batch,
      attributes: {
        lock_version: batch.lock_version,
        employee_id: employee.id,
        before_ssn: "123456789",
        before_values: before_vals || w2c_values(social_security_wages: "50000.00"),
        after_values: after_vals || w2c_values(social_security_wages: "51500.00")
      }
    )
    batch.reload
    if agencies.sort == %w[drt ssa]
      batch = service.attest_shared_baseline!(
        batch: batch,
        attributes: { lock_version: batch.lock_version, ssa_baseline_verified: true, drt_baseline_verified: true, verified_on: "2026-02-01", reference_or_note: "Checked both originals" }
      )
    end
    batch = service.verify_baseline!(batch: batch, lock_version: batch.lock_version)
    batch = service.review!(batch: batch, lock_version: batch.lock_version)
    if agencies.include?("ssa")
      batch = service.confirm_ssa_complete!(
        batch: batch,
        attributes: { lock_version: batch.lock_version, verified_on: "2026-02-05", reference_or_note: "BSO SSA Complete" }
      )
    end
    service.mark_ready!(batch: batch, lock_version: batch.lock_version)
  end

  describe "GET /api/v1/admin/w2c_correction_batches/:id/efw2c_download" do
    it "restricts download to client administration, logs SHA-256 without SSNs, and returns 1,024-byte CRLF records" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(tax_year: 2026, agencies: %w[ssa], channel: "efw2c_upload", ssa_orig: ssa_orig)

      # Non-admin payroll operator gets 403
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(operator)
      expect(response).to have_http_status(:forbidden)

      # Client admin succeeds
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.content_type).to include("text/plain")

      lines = response.body.split("\r\n", -1)[0...-1]
      expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
      expect(lines).to all(have_attributes(bytesize: 1024))

      audit = AuditLog.find_by!(company_id: company.id, action: "efw2c#download", record_id: batch.id)
      expect(audit.metadata["batch_id"]).to eq(batch.id)
      expect(audit.metadata["batch_fingerprint"]).to eq(batch.inputs_fingerprint)
      expect(audit.metadata["file_digest"]).to eq(Digest::SHA256.hexdigest(response.body))
      expect(audit.metadata.to_json).not_to include("123456789")
      expect(audit.metadata.to_json).not_to include("123-45-6789")
    end

    it "blocks EFW2C download on deployed demos and allows it on local demos" do
      demo_company = create(
        :company,
        organization: organization,
        name: "Demo Harbor Co",
        demo: true,
        ein: "66-1234567",
        establishment_number: "A001",
        filing_contact_name: "Demo Contact",
        phone: "6715554321",
        email: "demo@example.com",
        address_line1: "100 Marine Dr",
        city: "Hagatna",
        state: "GU",
        zip: "96910",
        kind_of_employer: "N",
        employment_code: "R"
      )
      demo_admin = create(:user, role: :org_admin, organization: organization, company: demo_company, name: "Demo Admin")
      ModuleSwitch.turn_on!(demo_company, W2cCorrectionBatch::SWITCH_KEY, actor: demo_admin, expected_id: nil)
      demo_emp = create(:employee, company: demo_company, first_name: "Ana", last_name: "Reyes", ssn_encrypted: "123-45-6789", address_line1: "123 Main St", city: "Hagatna", state: "GU", zip: "96910")
      demo_orig = w2c_original_record(demo_company, agency: "ssa", tax_year: 2026, status: "accepted")
      service = W2c::BatchService.new(actor: demo_admin)
      batch = service.create!(company: demo_company, attributes: { tax_year: 2026, target_agencies: %w[ssa], reason_summary: "Demo", ssa_original_filing_record_id: demo_orig.id })
      service.upsert_item!(batch: batch, attributes: { lock_version: batch.lock_version, employee_id: demo_emp.id, before_ssn: "123456789", before_values: w2c_values, after_values: w2c_values(social_security_wages: "51000.00") })
      batch = service.verify_baseline!(batch: batch.reload, lock_version: batch.lock_version)
      batch = service.review!(batch: batch, lock_version: batch.lock_version)
      batch = service.confirm_ssa_complete!(batch: batch, attributes: { lock_version: batch.lock_version, verified_on: "2026-02-05", reference_or_note: "BSO" })
      batch = service.mark_ready!(batch: batch, lock_version: batch.lock_version)

      allow(LocalDeployment).to receive(:local?).and_return(false)
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(demo_admin, demo_company)
      expect(response).to have_http_status(:forbidden)

      allow(LocalDeployment).to receive(:local?).and_return(true)
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(demo_admin, demo_company)
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "transactional SSA and Guam DRT W-2c filing evidence binding" do
    it "requires matching efw2c#download for efw2c_upload, binds dual-agency SSA + DRT atomically, blocks duplicate active submission, and allows retry after rejection" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      drt_orig = w2c_original_record(company, agency: "drt", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(tax_year: 2026, agencies: %w[ssa drt], channel: "efw2c_upload", ssa_orig: ssa_orig, drt_orig: drt_orig)

      # Fails before EFW2C download
      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: ssa_orig.id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-W2C-001",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-01T12:00:00Z",
          notes: "EFW2C upload submission",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("ssa-receipt-1.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Download the current SSA EFW2C file/)

      # Download EFW2C
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      # Now SSA filing evidence recording succeeds and binds atomically
      ssa_key = SecureRandom.uuid
      ssa_params = {
        filing_type: "w2_gu_w3_ss",
        tax_year: 2026,
        agency: "ssa",
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: ssa_orig.id,
        expected_effective_baseline_id: ssa_orig.id,
        correction_record_type: "W2cCorrectionBatch",
        correction_record_id: batch.id,
        reference_number: "BSO-W2C-001",
        preparer_name: "Payroll Admin",
        occurred_at: "2026-03-01T12:00:00Z",
        notes: "EFW2C upload submission",
        idempotency_key: ssa_key,
        file: uploaded_pdf("ssa-receipt-1.pdf")
      }
      post "/api/v1/admin/payroll_filing_records/events", params: ssa_params, headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      ssa_filing_id = response.parsed_body.dig("recorded_filing", "id")

      batch.reload
      expect(batch.status).to eq("filed")
      expect(batch.ssa_filing_record_id).to eq(ssa_filing_id)
      expect(batch.drt_filing_record_id).to be_nil

      # Idempotent replay returns 200 OK
      post "/api/v1/admin/payroll_filing_records/events", params: ssa_params.merge(file: uploaded_pdf("ssa-receipt-1.pdf")), headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      # Batch items are locked after SSA is filed
      patch "/api/v1/admin/w2c_correction_batches/#{batch.id}", params: { lock_version: batch.lock_version, reason_summary: "Mutate" }, as: :json, headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)

      # Duplicate active SSA submission is refused (409)
      post "/api/v1/admin/payroll_filing_records/events",
        params: ssa_params.merge(idempotency_key: SecureRandom.uuid, file: uploaded_pdf("ssa-dup.pdf")),
        headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      # Second agency (Guam DRT) on the same dual-agency batch binds cleanly and syncs drt_sibling_tracking!
      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "drt",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: drt_orig.id,
          expected_effective_baseline_id: drt_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "DRT-W2CGU-001",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-02T12:00:00Z",
          notes: "Guam DRT W-2cGU filed",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("drt-receipt-1.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      drt_filing_id = response.parsed_body.dig("recorded_filing", "id")

      batch.reload
      expect(batch.drt_filing_record_id).to eq(drt_filing_id)
      expect(batch.drt_sibling_tracking["status"]).to eq("submitted")
      expect(batch.drt_sibling_tracking["reference"]).to eq("DRT-W2CGU-001")

      # Recording DRT acceptance updates drt_sibling_tracking automatically
      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "drt",
          filing_kind: "amendment",
          filing_record_id: drt_filing_id,
          event_type: "accepted",
          reference_number: "DRT-ACK-001",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-05T12:00:00Z",
          notes: "Guam DRT accepted",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("drt-ack.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(batch.reload.drt_sibling_tracking["status"]).to eq("accepted")

      # Reject SSA filing, then retry via event_type: "resubmitted" -> updates batch.ssa_filing_record_id!
      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          filing_record_id: ssa_filing_id,
          event_type: "rejected",
          reference_number: "BSO-REJ-001",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-04T12:00:00Z",
          notes: "Transmission formatting error",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("ssa-rej.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          filing_record_id: ssa_filing_id,
          expected_head_id: ssa_filing_id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          event_type: "resubmitted",
          reference_number: "BSO-W2C-002",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-06T12:00:00Z",
          notes: "Retry EFW2C upload",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("ssa-retry.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      retry_id = response.parsed_body.dig("recorded_filing", "id")
      expect(retry_id).not_to eq(ssa_filing_id)
      expect(batch.reload.ssa_filing_record_id).to eq(retry_id)
    end

    it "allows bso_direct_entry and paper_ssa without EFW2C download (with channel proof checks)" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      bso_batch = create_ready_batch(tax_year: 2026, agencies: %w[ssa], channel: "bso_direct_entry", ssa_orig: ssa_orig)

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: ssa_orig.id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: bso_batch.id,
          reference_number: "BSO-ONLINE-77",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Entered via BSO W-2c Online",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("bso-receipt.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(bso_batch.reload.status).to eq("filed")
      expect(bso_batch.ssa_filing_record_id).to eq(response.parsed_body.dig("recorded_filing", "id"))

      # Paper SSA for a permitted paper external original (2025): requires explicit occurred_at + receipt PDF, no EFW2C download
      paper_ext = w2c_external_reference(original_filed_on: "2026-01-20", original_medium: "paper", efile_required_for_original: false)
      paper_batch = create_ready_batch(tax_year: 2025, agencies: %w[ssa], channel: "paper_ssa", ssa_ext: paper_ext)

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2025,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          external_original_reference: paper_ext.to_json,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: paper_batch.id,
          reference_number: "USPS-CERT-99",
          preparer_name: "Payroll Admin",
          notes: "Mailed paper W-2c without date",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("paper-scan.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/paper W-2c filing date/)

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2025,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          external_original_reference: paper_ext.to_json,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: paper_batch.id,
          reference_number: "USPS-CERT-99",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-12",
          notes: "Mailed paper W-2c to SSA",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("paper-scan.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(paper_batch.reload.status).to eq("filed")
    end

    it "routes older wage reductions past 3y3m15d to manual SSA review and requires client admin sign-off before mark_ready" do
      old_ext = w2c_external_reference(original_filed_on: "2022-01-25", original_medium: "electronic", efile_required_for_original: true)
      service = W2c::BatchService.new(actor: admin)
      batch = service.create!(company: company, attributes: { tax_year: 2021, target_agencies: %w[ssa], reason_summary: "Old SS wage reduction", ssa_external_original_reference: old_ext })
      service.upsert_item!(batch: batch, attributes: { lock_version: batch.lock_version, employee_id: employee.id, before_ssn: "123456789", before_values: w2c_values(social_security_wages: "50000.00"), after_values: w2c_values(social_security_wages: "48000.00") })
      batch = service.verify_baseline!(batch: batch.reload, lock_version: batch.lock_version)
      batch = service.review!(batch: batch, lock_version: batch.lock_version)
      batch = service.confirm_ssa_complete!(batch: batch, attributes: { lock_version: batch.lock_version, verified_on: "2026-02-01", reference_or_note: "BSO" })
      expect(batch.manual_ssa_review_required).to be(true)

      # Auto mark_ready is blocked until manual SSA review is attested
      post "/api/v1/admin/w2c_correction_batches/#{batch.id}/ready", params: { lock_version: batch.lock_version }, as: :json, headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Manual SSA\/CPA review sign-off/)

      # Non-admin operator cannot attest manual SSA review (403)
      post "/api/v1/admin/w2c_correction_batches/#{batch.id}/manual_ssa_review",
        params: { lock_version: batch.lock_version, reviewed_on: "2026-03-01", exception_proof_reference: "CPA-MEMO-2026-1" },
        as: :json,
        headers: auth_headers(operator)
      expect(response).to have_http_status(:forbidden)

      # Client admin attests manual SSA review, then mark_ready succeeds
      post "/api/v1/admin/w2c_correction_batches/#{batch.id}/manual_ssa_review",
        params: { lock_version: batch.lock_version, reviewed_on: "2026-03-01", exception_proof_reference: "CPA-MEMO-2026-1" },
        as: :json,
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/admin/w2c_correction_batches/#{batch.id}/ready", params: { lock_version: batch.reload.lock_version }, as: :json, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "status")).to eq("ready_to_file")
    end

    it "invalidates a Form 8508-only manual review sign-off when a wage-reduction window expires before submission" do
      ext_ref = w2c_external_reference(original_filed_on: "2023-01-25", original_medium: "electronic", efile_required_for_original: true)
      service = W2c::BatchService.new(actor: admin)
      batch = nil

      travel_to(Time.utc(2026, 4, 15, 2, 0, 0)) do
        batch = service.create!(
          company: company,
          attributes: { tax_year: 2022, target_agencies: %w[ssa], reason_summary: "2022 SS wage reduction", ssa_external_original_reference: ext_ref }
        )
        service.upsert_item!(
          batch: batch,
          attributes: {
            lock_version: batch.lock_version,
            employee_id: employee.id,
            before_ssn: "123456789",
            before_values: w2c_values(social_security_wages: "50000.00"),
            after_values: w2c_values(social_security_wages: "48000.00")
          }
        )
        batch = service.record_form_8508_waiver!(
          batch: batch.reload,
          attributes: { lock_version: batch.lock_version, reference: "IRS-8508-2026-22", approved_on: "2026-03-01", select_paper_ssa: true }
        )
        batch = service.verify_baseline!(batch: batch, lock_version: batch.lock_version)
        batch = service.review!(batch: batch, lock_version: batch.lock_version)
        batch = service.confirm_ssa_complete!(
          batch: batch,
          attributes: { lock_version: batch.lock_version, verified_on: "2026-03-05", reference_or_note: "BSO" }
        )
        batch = service.attest_manual_ssa_review!(
          batch: batch,
          attributes: { lock_version: batch.lock_version, reviewed_on: "2026-04-15", exception_proof_reference: "WAIVER-ONLY-PROOF" }
        )
        expect(batch.ssa_original_complete_metadata.dig("manual_ssa_review", "reason_codes")).to eq([ W2c::ChannelEligibility::MANUAL_REASON_FORM_8508_WAIVER ])
        batch = service.mark_ready!(batch: batch, lock_version: batch.lock_version)
      end

      # Submitting on April 16, 2026 (past April 15 cutoff for 2022) must be refused because
      # wage_reduction_outside_window was not part of the signed-off reason_codes.
      travel_to(Time.utc(2026, 4, 16, 2, 0, 0)) do
        post "/api/v1/admin/payroll_filing_records/events",
          params: {
            filing_type: "w2_gu_w3_ss",
            tax_year: 2022,
            agency: "ssa",
            filing_kind: "amendment",
            event_type: "submitted",
            external_original_reference: ext_ref.to_json,
            correction_record_type: "W2cCorrectionBatch",
            correction_record_id: batch.id,
            reference_number: "USPS-2022-LATE",
            preparer_name: "Payroll Admin",
            occurred_at: "2026-04-16",
            notes: "Paper W-2c past wage reduction cutoff",
            idempotency_key: SecureRandom.uuid,
            file: uploaded_pdf("paper-late.pdf")
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to match(/Manual SSA\/CPA review sign-off/)
        expect(batch.reload.ssa_filing_record_id).to be_nil
      end
    end

    it "returns 409 Conflict on idempotency replay mismatch with a different batch, agency, or evidence" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      drt_orig = w2c_original_record(company, agency: "drt", tax_year: 2026, status: "accepted")
      batch_one = create_ready_batch(tax_year: 2026, agencies: %w[ssa drt], channel: "bso_direct_entry", ssa_orig: ssa_orig, drt_orig: drt_orig)
      batch_two = create_ready_batch(tax_year: 2026, agencies: %w[ssa], channel: "bso_direct_entry", ssa_orig: ssa_orig)

      shared_key = SecureRandom.uuid
      base_params = {
        filing_type: "w2_gu_w3_ss",
        tax_year: 2026,
        agency: "ssa",
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: ssa_orig.id,
        expected_effective_baseline_id: ssa_orig.id,
        correction_record_type: "W2cCorrectionBatch",
        correction_record_id: batch_one.id,
        reference_number: "BSO-IDEMP-1",
        preparer_name: "Payroll Admin",
        occurred_at: "2026-03-10T12:00:00Z",
        notes: "BSO submission",
        idempotency_key: shared_key,
        file: uploaded_pdf("receipt-a.pdf", body: "%PDF-1.4\n%ReceiptA\n%%EOF\n")
      }

      post "/api/v1/admin/payroll_filing_records/events", params: base_params, headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body

      # Different batch under same idempotency_key -> 409
      post "/api/v1/admin/payroll_filing_records/events",
        params: base_params.merge(
          correction_record_id: batch_two.id,
          file: uploaded_pdf("receipt-a.pdf", body: "%PDF-1.4\n%ReceiptA\n%%EOF\n")
        ),
        headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      # Different agency under same idempotency_key -> 409
      post "/api/v1/admin/payroll_filing_records/events",
        params: base_params.merge(
          agency: "drt",
          expected_head_id: drt_orig.id,
          expected_effective_baseline_id: drt_orig.id,
          file: uploaded_pdf("receipt-a.pdf", body: "%PDF-1.4\n%ReceiptA\n%%EOF\n")
        ),
        headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      # Different evidence bytes under same idempotency_key -> 409
      post "/api/v1/admin/payroll_filing_records/events",
        params: base_params.merge(
          file: uploaded_pdf("receipt-b.pdf", body: "%PDF-1.4\n%ReceiptB-DifferentBytes\n%%EOF\n")
        ),
        headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
    end

    it "refuses W-2c amendment submission when payroll.filing_corrections_and_notices switch is OFF" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(tax_year: 2026, agencies: %w[ssa], channel: "bso_direct_entry", ssa_orig: ssa_orig)

      active_switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: W2cCorrectionBatch::SWITCH_KEY)
      ModuleSwitch.turn_off!(company, W2cCorrectionBatch::SWITCH_KEY, actor: admin, expected_id: active_switch.id, reason: "Close corrections module")

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: ssa_orig.id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-SWOFF-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Attempt while switch off",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("switch-off.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/filing corrections module to be enabled/)
      expect(batch.reload.status).to eq("ready_to_file")
      expect(batch.ssa_filing_record_id).to be_nil
    end

    it "returns 409 Conflict when another accepted W-2c amendment makes the cumulative baseline stale after mark_ready" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(
        tax_year: 2026,
        agencies: %w[ssa],
        channel: "bso_direct_entry",
        ssa_orig: ssa_orig,
        before_vals: w2c_values(social_security_wages: "50000.00"),
        after_vals: w2c_values(social_security_wages: "52000.00")
      )

      # Another W-2c amendment for the same employee is filed and accepted by SSA after batch was marked ready.
      intervening_filing = w2c_amendment_record(company, parent: ssa_orig, status: "accepted")
      w2c_filed_batch!(
        company,
        employee: employee,
        before: w2c_values(social_security_wages: "50000.00"),
        after: w2c_values(social_security_wages: "51000.00"),
        before_ssn: "123456789",
        agencies: %w[ssa],
        filing_records: { "ssa" => intervening_filing },
        tax_year: 2026
      )

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: intervening_filing.id,
          expected_effective_baseline_id: intervening_filing.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-STALE-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-07-01T12:00:00Z",
          notes: "Submit against stale cumulative baseline",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("stale-baseline.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to match(/no longer match the verified cumulative SSA baseline/)
      expect(batch.reload.ssa_filing_record_id).to be_nil
    end

    it "refuses an EFW2C download recorded under an earlier inputs_fingerprint after batch revision and re-readiness" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(tax_year: 2026, agencies: %w[ssa], channel: "efw2c_upload", ssa_orig: ssa_orig)
      original_fingerprint = batch.inputs_fingerprint

      # Download EFW2C under original_fingerprint
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      # Simulate the batch being revised and re-readied under a new inputs_fingerprint
      item = batch.items.first
      item.update!(after_values: w2c_values(social_security_wages: "53000.00"))
      new_fingerprint = batch.reload.compute_inputs_fingerprint
      expect(new_fingerprint).not_to eq(original_fingerprint)
      batch.update!(inputs_fingerprint: new_fingerprint)

      # Submitting with only the earlier fingerprint's EFW2C download is refused
      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: ssa_orig.id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-STALE-DL-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Submit with stale download fingerprint",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("stale-download.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to match(/Download the current SSA EFW2C file/)

      # Re-downloading under the current fingerprint unblocks submission
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/efw2c_download", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "ssa",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: ssa_orig.id,
          expected_effective_baseline_id: ssa_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "BSO-FRESH-DL-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Submit with fresh download fingerprint",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("fresh-download.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(batch.reload.status).to eq("filed")

      # W-2c detail exposes proof_document_id and allows downloading the filing proof via the W-2c evidence endpoint
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      ssa_filing = response.parsed_body.dig("data", "filing_records", "ssa")
      expect(ssa_filing["proof_document_id"]).to be_present
      expect(ssa_filing["proof_filename"]).to eq("fresh-download.pdf")
      expect(ClientDocument.find(ssa_filing["proof_document_id"]).title).to eq("Form W-2c / W-3c (SSA) Submitted evidence")

      allow_any_instance_of(R2StorageService).to receive(:download).and_return("%PDF-1.4\nproof\n%%EOF")
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}/evidence/#{ssa_filing['proof_document_id']}/download", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).to include("proof")

      # Once SSA filing is submitted/accepted, efw2c_problems stays empty even if submitter config later changes
      submitter.destroy!
      get "/api/v1/admin/w2c_correction_batches/#{batch.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "readiness", "efw2c_problems")).to eq([])
    end

    it "titles Guam DRT W-2cGU amendment evidence documents as Form W-2cGU (Guam DRT)" do
      drt_orig = w2c_original_record(company, agency: "drt", tax_year: 2026, status: "accepted")
      batch = create_ready_batch(tax_year: 2026, agencies: %w[drt], channel: nil, drt_orig: drt_orig)

      post "/api/v1/admin/payroll_filing_records/events",
        params: {
          filing_type: "w2_gu_w3_ss",
          tax_year: 2026,
          agency: "drt",
          filing_kind: "amendment",
          event_type: "submitted",
          expected_head_id: drt_orig.id,
          expected_effective_baseline_id: drt_orig.id,
          correction_record_type: "W2cCorrectionBatch",
          correction_record_id: batch.id,
          reference_number: "DRT-W2CGU-TITLE-1",
          preparer_name: "Payroll Admin",
          occurred_at: "2026-03-10T12:00:00Z",
          notes: "Filed W-2cGU with Guam DRT",
          idempotency_key: SecureRandom.uuid,
          file: uploaded_pdf("drt-w2cgu.pdf")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      doc_id = response.parsed_body.dig("recorded_filing", "events", 0, "evidence_document", "id")
      expect(ClientDocument.find(doc_id).title).to eq("Form W-2cGU (Guam DRT) Submitted evidence")
    end

    it "filters Form 8508 waiver reference and approved_on in request logs without hiding bare reference elsewhere" do
      ssa_orig = w2c_original_record(company, agency: "ssa", tax_year: 2026, status: "accepted")
      service = W2c::BatchService.new(actor: admin)
      batch = service.create!(
        company: company,
        attributes: { tax_year: 2026, target_agencies: %w[ssa], reason_summary: "Waiver log test", ssa_original_filing_record_id: ssa_orig.id }
      )

      output = StringIO.new
      capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :info }
      Rails.logger.broadcast_to(capture)
      begin
        post "/api/v1/admin/w2c_correction_batches/#{batch.id}/form_8508_waiver?reference=QS-WAIVER-SECRET&%72eference=QS-ENC-SECRET&approved_on=2026-02-01",
          params: { lock_version: batch.lock_version, reference: "IRS-8508-SECRET-44", approved_on: "2026-02-05", select_paper_ssa: true },
          as: :json,
          headers: auth_headers(admin)
        get "/api/v1/admin/w2c_correction_batches?reference=keep-readable", headers: auth_headers(admin)
      ensure
        Rails.logger.stop_broadcasting_to(capture)
      end

      started_post = output.string.lines.find { |line| line.include?("Started POST") }
      started_get = output.string.lines.find { |line| line.include?("Started GET") }
      expect(started_post).to include("form_8508_waiver?", "reference=[FILTERED]", "approved_on=[FILTERED]")
      expect(output.string).not_to include("QS-WAIVER-SECRET", "QS-ENC-SECRET", "IRS-8508-SECRET-44", "2026-02-01", "2026-02-05")
      expect(started_get).to include("reference=keep-readable")
    end
  end
end
