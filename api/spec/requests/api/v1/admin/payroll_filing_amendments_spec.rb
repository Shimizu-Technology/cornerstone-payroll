# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll filing amendments HTTP API (p1.03)", type: :request do
  let(:company) { create(:company) }
  let(:org_admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:source) do
    PayrollFilingSourceSnapshot::Result.new(
      snapshot: { schema_version: "v1", company_id: company.id },
      fingerprint: "c" * 64
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_company).and_return(company)
    allow_any_instance_of(Api::V1::Admin::PayrollFilingRecordsController).to receive(:current_user).and_return(admin)
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_return(instance_double(PayrollFilingSourceSnapshot, call: source))
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
  end

  def enable_switch!
    ModuleSwitch.turn_on!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: nil
    )
  end

  def uploaded_file(content = "agency receipt proof", filename = "receipt.txt")
    tempfile = Tempfile.new([ "filing-proof", File.extname(filename) ])
    tempfile.write(content)
    tempfile.rewind
    Rack::Test::UploadedFile.new(tempfile.path, "text/plain", false, original_filename: filename)
  end

  def create_accepted_original(filing_type: "w1", tax_year: 2026, quarter: 2, agency: "")
    PayrollFilingRecord.create!(
      company: company,
      filing_type: filing_type,
      tax_year: tax_year,
      quarter: filing_type.in?(PayrollFilingRecord::ANNUAL_TYPES) ? nil : quarter,
      agency: agency,
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "accepted",
      submitted_at: 3.days.ago,
      resolved_at: 2.days.ago,
      confirmation_number: "ORIG-ACC-1",
      source_fingerprint: "c" * 64
    )
  end

  it "exposes amendment chains in index, enforces anti-forking 409, and validates full-target idempotency across fast-path and duplicate-key recovery" do
    enable_switch!
    original = create_accepted_original(filing_type: "federal_941", quarter: 2)

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "federal_941", tax_year: 2026, quarter: 2 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("amendments")).to eq([])
    expect(response.parsed_body.dig("amendment_chains", "adjustment")).to include(
      "chain_head_id" => original.id,
      "effective_baseline_id" => original.id,
      "in_flight_amendment_id" => nil
    )

    t1 = Time.zone.parse("2026-08-01T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-08-02T09:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-08-03T09:00:00+10:00").iso8601
    t4 = Time.zone.parse("2026-08-04T09:00:00+10:00").iso8601

    submit_key = SecureRandom.uuid
    submit_params = {
      filing_type: "federal_941",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      amendment_track: "adjustment",
      event_type: "submitted",
      expected_head_id: original.id,
      expected_effective_baseline_id: original.id,
      expected_sequence_number: 1,
      correction_record_type: "Form941xCorrection",
      correction_record_id: 901,
      occurred_at: t1,
      reference_number: "941X-B-1",
      preparer_name: "Dana Accountant",
      notes: "Corrected Q2 Social Security wages",
      idempotency_key: submit_key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("bytes-v1"))
    expect(response).to have_http_status(:created), response.body
    amend_b_id = response.parsed_body.dig("recorded_filing", "id")
    expect(response.parsed_body.dig("amendment_chains", "adjustment", "chain_head_id")).to eq(amend_b_id)
    expect(response.parsed_body.dig("amendment_chains", "adjustment", "in_flight_amendment_id")).to eq(amend_b_id)

    # Identical replay returns 200 OK without duplicating records or documents
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("bytes-v1"))
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("recorded_filing", "id")).to eq(amend_b_id)

    # Fast-path idempotency conflict for EVERY mutated binding field (including file SHA-256 and predecessor vs created ID)
    [
      submit_params.merge(expected_head_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(expected_effective_baseline_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(amendment_track: "claim", file: uploaded_file("bytes-v1")),
      submit_params.merge(expected_sequence_number: 2, file: uploaded_file("bytes-v1")),
      submit_params.merge(correction_record_id: 902, file: uploaded_file("bytes-v1")),
      submit_params.merge(filing_kind: "original", amendment_track: "", file: uploaded_file("bytes-v1")),
      submit_params.merge(filing_record_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(file: uploaded_file("DIFFERENT-BYTES-V2"))
    ].each do |mismatched|
      post "/api/v1/admin/payroll_filing_records/events", params: mismatched
      expect(response).to have_http_status(:conflict), "Expected 409 for #{mismatched.except(:file).inspect}, got #{response.status}: #{response.body}"
      expect(response.parsed_body.fetch("error")).to match(/already used for different filing evidence/)
    end

    # Duplicate-key recovery path (RecordNotUnique rescue): matching succeeds 200 OK; different file SHA-256 or head returns 409 and cleans upload
    stored_event = PayrollFilingEvent.find_by!(company_id: company.id, idempotency_key: submit_key)
    stale_lookup = instance_double(ActiveRecord::Relation)
    allow(PayrollFilingEvent).to receive(:includes).with(:evidence_document).and_return(stale_lookup)
    allow(stale_lookup).to receive(:find_by).and_return(nil, stored_event)
    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:call)
      .and_raise(ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"idx_payroll_filing_events_idempotency\"")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("bytes-v1"))
    end.not_to change(ClientDocument, :count)
    expect(response).to have_http_status(:ok), response.body

    allow(stale_lookup).to receive(:find_by).and_return(nil, stored_event)
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("TAMPERED-BYTES"))
    end.not_to change(ClientDocument, :count)
    expect(response).to have_http_status(:conflict)

    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:call).and_call_original
    allow(PayrollFilingEvent).to receive(:includes).and_call_original

    # Reject B, retry -> C, accept C, then verify stale fork naming A or B fails 409
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "federal_941", tax_year: 2026, quarter: 2,
      filing_kind: "amendment", amendment_track: "adjustment",
      filing_record_id: amend_b_id, event_type: "rejected",
      occurred_at: t2, reference_number: "IRS-REJ-B",
      preparer_name: "Dana Accountant", notes: "IRS rejected signature",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("rej-b")
    }
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "federal_941", tax_year: 2026, quarter: 2,
      filing_kind: "amendment", amendment_track: "adjustment",
      filing_record_id: amend_b_id, expected_head_id: amend_b_id, expected_effective_baseline_id: original.id,
      event_type: "resubmitted", occurred_at: t3, reference_number: "941X-C-2",
      preparer_name: "Dana Accountant", notes: "Resubmitted with corrected signature",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("resub-c")
    }
    expect(response).to have_http_status(:created), response.body
    amend_c_id = response.parsed_body.dig("recorded_filing", "id")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "federal_941", tax_year: 2026, quarter: 2,
      filing_kind: "amendment", amendment_track: "adjustment",
      filing_record_id: amend_c_id, event_type: "accepted",
      occurred_at: t4, reference_number: "IRS-ACC-C",
      preparer_name: "Dana Accountant", notes: "Accepted by IRS",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("acc-c")
    }
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "federal_941", tax_year: 2026, quarter: 2,
      filing_kind: "amendment", amendment_track: "adjustment",
      expected_head_id: original.id, expected_effective_baseline_id: original.id,
      event_type: "submitted", occurred_at: (Time.zone.parse(t4) + 1.hour).iso8601,
      reference_number: "STALE-FORK", preparer_name: "Dana Accountant",
      notes: "Stale fork attempt", idempotency_key: SecureRandom.uuid, file: uploaded_file("stale")
    }
    expect(response).to have_http_status(:conflict)
  end

  it "rejects forbidden document ID keys inside external_original_reference JSON and preserves external original documents over HTTP" do
    enable_switch!
    ext_doc = create(:client_document, company: company, uploaded_by: admin, category: "payroll_source", visible_to_client: true, scan_status: "clean")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      event_type: "submitted",
      external_original_reference: {
        provider_label: "Prior Provider",
        confirmation_number: "EXT-1",
        original_filed_on: "2026-10-10",
        document_id: ext_doc.id
      },
      reference_number: "W1-EXT-BAD",
      preparer_name: "Dana Accountant",
      notes: "Should fail because document_id is in JSONB",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("bad-ext")
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to match(/cannot be stored inside external_original_reference/)

    ext_key = SecureRandom.uuid
    ext_params = {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      event_type: "submitted",
      external_original_reference: {
        provider_label: "Prior Provider",
        confirmation_number: "EXT-Q3-99",
        original_filed_on: "2026-10-10",
        original_medium: "paper",
        efile_required_for_original: false
      }.to_json,
      external_original_document_id: ext_doc.id,
      reference_number: "W1-EXT-1",
      preparer_name: "Dana Accountant",
      notes: "Amending prior-provider Q3 Guam W-1",
      idempotency_key: ext_key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: ext_params.merge(file: uploaded_file("ext-amend-bytes"))
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("recorded_filing", "external_original_document", "id")).to eq(ext_doc.id)
    expect(ext_doc.reload.evidence_retained?).to be(true)

    # Reusing ext_key with a different external_original_document_id or reference fails 409
    other_ext_doc = create(:client_document, company: company, uploaded_by: admin, category: "payroll_source", visible_to_client: true, scan_status: "clean")
    post "/api/v1/admin/payroll_filing_records/events", params: ext_params.merge(
      external_original_document_id: other_ext_doc.id,
      file: uploaded_file("ext-amend-bytes")
    )
    expect(response).to have_http_status(:conflict)
  end

  it "requires uploaded evidence for 2026 annual DRT and 1099-NEC amendments and supports pre-2026 legacy splits over HTTP" do
    enable_switch!
    legacy_2025 = create_accepted_original(filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "legacy")
    orig_1099 = create_accepted_original(filing_type: "form_1099_nec", tax_year: 2026, agency: "drt")

    # 2026 1099-NEC amendment WITHOUT uploaded file is rejected (unlike original 2026 receipt-free path)
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "form_1099_nec",
      tax_year: 2026,
      agency: "drt",
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: orig_1099.id,
      expected_effective_baseline_id: orig_1099.id,
      reference_number: "1099-AMEND-NO-FILE",
      preparer_name: "Dana Accountant",
      notes: "Missing receipt file",
      idempotency_key: SecureRandom.uuid
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("Choose the agency receipt or response file")

    # With uploaded file, 2026 1099-NEC amendment bypasses Form1099NecFilingState & downloads and succeeds
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "form_1099_nec",
      tax_year: 2026,
      agency: "drt",
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: orig_1099.id,
      expected_effective_baseline_id: orig_1099.id,
      reference_number: "1099-AMEND-1",
      preparer_name: "Dana Accountant",
      notes: "Corrected contractor box 1 amount",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("1099-amend-receipt")
    }
    expect(response).to have_http_status(:created), response.body

    # Pre-2026 W-2 legacy split to SSA & DRT independently over HTTP
    %w[ssa drt].each do |agency|
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w2_gu_w3_ss",
        tax_year: 2025,
        agency: agency,
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: legacy_2025.id,
        expected_effective_baseline_id: legacy_2025.id,
        reference_number: "2025-#{agency.upcase}-W2C",
        preparer_name: "Dana Accountant",
        notes: "2025 W-2c correction for #{agency}",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("2025-#{agency}-receipt")
      }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("recorded_filing", "agency")).to eq(agency)
      expect(response.parsed_body.dig("recorded_filing", "supersedes_filing_record_id")).to eq(legacy_2025.id)
    end

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "ssa" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "id")).to eq(legacy_2025.id)
    expect(response.parsed_body.fetch("amendments").map { |row| row["agency"] }).to eq([ "ssa" ])
  end
end
