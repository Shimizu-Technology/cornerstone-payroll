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

  it "exposes amendment chains in index, enforces anti-forking 409, validates full-target idempotency without R2 download, and returns 409 on omitted file replay" do
    enable_switch!
    original = create_accepted_original(filing_type: "w1", quarter: 2)

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w1", tax_year: 2026, quarter: 2 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("amendments")).to eq([])
    expect(response.parsed_body.dig("amendment_chains", ":")).to include(
      "agency" => "",
      "amendment_track" => "",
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
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: original.id,
      expected_effective_baseline_id: original.id,
      expected_sequence_number: 1,
      correction_group_id: "grp-w1-1",
      occurred_at: t1,
      reference_number: "W1-B-1",
      preparer_name: "Dana Accountant",
      notes: "Corrected Q2 Guam withholding wages",
      idempotency_key: submit_key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("bytes-v1"))
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("filing", "id")).to eq(original.id)
    amend_b_id = response.parsed_body.dig("recorded_filing", "id")
    expect(response.parsed_body.dig("recorded_filing", "filing_kind")).to eq("amendment")
    expect(response.parsed_body.dig("amendment_chains", ":", "chain_head_id")).to eq(amend_b_id)
    expect(response.parsed_body.dig("amendment_chains", ":", "in_flight_amendment_id")).to eq(amend_b_id)

    # Identical replay returns 200 OK without duplicating records/documents AND without calling R2StorageService#download
    allow_any_instance_of(R2StorageService).to receive(:download).and_raise(StandardError, "NoSuchKey")
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: submit_params.merge(file: uploaded_file("bytes-v1"))
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("recorded_filing", "id")).to eq(amend_b_id)

    # Fast-path idempotency conflict for every mutated binding field, omitted occurred_at, and omitted file (409, not 422)
    [
      submit_params.merge(expected_head_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(expected_effective_baseline_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(expected_sequence_number: 2, file: uploaded_file("bytes-v1")),
      submit_params.merge(correction_group_id: "grp-w1-other", file: uploaded_file("bytes-v1")),
      submit_params.except(:occurred_at).merge(file: uploaded_file("bytes-v1")),
      submit_params.merge(filing_kind: "original", file: uploaded_file("bytes-v1")),
      submit_params.merge(filing_record_id: amend_b_id, file: uploaded_file("bytes-v1")),
      submit_params.merge(file: uploaded_file("DIFFERENT-BYTES-V2")),
      submit_params # omitted file MUST return 409 Conflict, NOT 422!
    ].each do |mismatched|
      post "/api/v1/admin/payroll_filing_records/events", params: mismatched
      expect(response).to have_http_status(:conflict), "Expected 409 for #{mismatched.except(:file).inspect}, got #{response.status}: #{response.body}"
      expect(response.parsed_body.fetch("error")).to match(/already used for different filing evidence/)
    end

    # Duplicate-key recovery path (RecordNotUnique rescue): matching succeeds 200 OK; different file SHA-256 returns 409 and cleans upload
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
    allow_any_instance_of(R2StorageService).to receive(:download).and_call_original

    # Reject B, retry -> C, accept C, then verify stale fork naming A or B fails 409
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2,
      filing_kind: "amendment",
      filing_record_id: amend_b_id, event_type: "rejected",
      occurred_at: t2, reference_number: "DRT-REJ-B",
      preparer_name: "Dana Accountant", notes: "DRT rejected signature",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("rej-b")
    }
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2,
      filing_kind: "amendment",
      filing_record_id: amend_b_id, expected_head_id: amend_b_id, expected_effective_baseline_id: original.id,
      event_type: "resubmitted", occurred_at: t3, reference_number: "W1-C-2",
      preparer_name: "Dana Accountant", notes: "Resubmitted with corrected signature",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("resub-c")
    }
    expect(response).to have_http_status(:created), response.body
    amend_c_id = response.parsed_body.dig("recorded_filing", "id")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2,
      filing_kind: "amendment",
      filing_record_id: amend_c_id, event_type: "accepted",
      occurred_at: t4, reference_number: "DRT-ACC-C",
      preparer_name: "Dana Accountant", notes: "Accepted by DRT",
      idempotency_key: SecureRandom.uuid, file: uploaded_file("acc-c")
    }
    expect(response).to have_http_status(:created), response.body

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2,
      filing_kind: "amendment",
      expected_head_id: original.id, expected_effective_baseline_id: original.id,
      event_type: "submitted", occurred_at: (Time.zone.parse(t4) + 1.hour).iso8601,
      reference_number: "STALE-FORK", preparer_name: "Dana Accountant",
      notes: "Stale fork attempt", idempotency_key: SecureRandom.uuid, file: uploaded_file("stale")
    }
    expect(response).to have_http_status(:conflict)
  end

  it "fails closed with 422 for SSA W-2c and Form 941-X amendment submissions over HTTP while still exposing 941-X tracks and allowing outcomes on existing records" do
    enable_switch!
    orig_941 = create_accepted_original(filing_type: "federal_941", quarter: 2)
    orig_ssa = create_accepted_original(filing_type: "w2_gu_w3_ss", tax_year: 2026, agency: "ssa")

    # Form 941-X submission fails closed (omitted or bogus correction_record_id)
    [
      {},
      { correction_record_type: "Form941xCorrection", correction_record_id: 901 }
    ].each do |extra|
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "federal_941",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        amendment_track: "adjustment",
        event_type: "submitted",
        expected_head_id: orig_941.id,
        expected_effective_baseline_id: orig_941.id,
        reference_number: "941X-BLOCKED",
        preparer_name: "Dana Accountant",
        notes: "Should fail closed until 941-X slice lands",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("941x-proof"),
        **extra
      }
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.fetch("error")).to match(/Form 941-X amendments require a ready Form 941-X correction record/)
    end

    # SSA W-2c submission fails closed (omitted or bogus correction_record_id)
    [
      {},
      { correction_record_type: "W2cCorrectionBatch", correction_record_id: 401 }
    ].each do |extra|
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w2_gu_w3_ss",
        tax_year: 2026,
        agency: "ssa",
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: orig_ssa.id,
        expected_effective_baseline_id: orig_ssa.id,
        reference_number: "W2C-SSA-BLOCKED",
        preparer_name: "Dana Accountant",
        notes: "Should fail closed until W-2c slice lands",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("w2c-proof"),
        **extra
      }
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body.fetch("error")).to match(/SSA W-2c amendments require a ready W-2c correction batch/)
    end

    # Existing 941-X adjustment amendment can still receive agency outcome over HTTP and shows cleanly in GET index
    existing_941x = PayrollFilingRecord.create!(
      company: company,
      filing_type: "federal_941",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      amendment_track: "adjustment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: orig_941,
      effective_baseline_filing_record: orig_941,
      status: "submitted",
      submitted_at: 2.hours.ago,
      confirmation_number: "941X-EXIST-1",
      source_fingerprint: "c" * 64
    )
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "federal_941",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      amendment_track: "adjustment",
      filing_record_id: existing_941x.id,
      event_type: "accepted",
      reference_number: "IRS-941X-ACC",
      preparer_name: "Dana Accountant",
      notes: "Accepted by IRS",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("941x-acc")
    }
    expect(response).to have_http_status(:created), response.body

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "federal_941", tax_year: 2026, quarter: 2 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("amendment_chains", ":adjustment")).to include(
      "agency" => "",
      "amendment_track" => "adjustment",
      "chain_head_id" => existing_941x.id,
      "effective_baseline_id" => existing_941x.id
    )
    expect(response.parsed_body.dig("amendment_chains", ":claim")).to include(
      "agency" => "",
      "amendment_track" => "claim",
      "chain_head_id" => orig_941.id,
      "effective_baseline_id" => orig_941.id
    )
  end

  it "detects omitted-file replay conflict on 2026 annual original with optional receipt even if R2 download fails" do
    create(:payroll_filing_responsibility, :annual, company: company, tax_year: 2026, filing_type: "w2_gu", responsible_party: "cornerstone", source_cutoff_date: nil)
    W2FilingReadiness.create!(
      company: company,
      year: 2026,
      status: "filing_ready",
      preflight_fingerprint: "f" * 64,
      ready_fingerprint: "f" * 64,
      marked_ready_by: admin,
      marked_ready_at: 1.hour.ago
    )
    allow_any_instance_of(W2FilingInputsFingerprint).to receive(:call).and_return("f" * 64)
    allow_any_instance_of(W2GuPreflightValidator).to receive(:run).and_return({ blocking_count: 0, findings: [] })
    download = AuditLog.record!(
      user: admin,
      company_id: company.id,
      action: "efw2#download",
      record_type: "Company",
      metadata: {
        year: 2026,
        mode: "final",
        file_digest: "b" * 64,
        digest_alg: FilingFileDigest::ALGORITHM,
        readiness_fingerprint: "f" * 64
      }
    )
    allow_any_instance_of(AnnualFilingDownloads).to receive(:fingerprint).and_return("f" * 64)
    allow_any_instance_of(AnnualFilingDownloads).to receive(:readable_fingerprint).and_return("f" * 64)

    key = SecureRandom.uuid
    t1 = 1.hour.ago.change(sec: 0).iso8601
    base_params = {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2026,
      agency: "ssa",
      event_type: "submitted",
      download_audit_id: download.id,
      occurred_at: t1,
      reference_number: "SSA-ORIG-OPT-FILE",
      preparer_name: "Dana Accountant",
      idempotency_key: key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: base_params.merge(file: uploaded_file("optional-receipt-bytes"))
    expect(response).to have_http_status(:created), response.body

    # Simulate R2 storage error (NoSuchKey) and retry with file omitted -> MUST return 409 Conflict!
    allow_any_instance_of(R2StorageService).to receive(:download).and_raise(StandardError, "NoSuchKey")
    post "/api/v1/admin/payroll_filing_records/events", params: base_params
    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body.fetch("error")).to match(/already used for different filing evidence/)

    # Retrying with identical optional receipt bytes succeeds 200 OK without touching R2!
    post "/api/v1/admin/payroll_filing_records/events", params: base_params.merge(file: uploaded_file("optional-receipt-bytes"))
    expect(response).to have_http_status(:ok), response.body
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

    # Nested hash value inside external_original_reference is rejected (422)
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      event_type: "submitted",
      external_original_reference: {
        provider_label: { document_id: 7 },
        confirmation_number: "EXT-NESTED",
        original_filed_on: "2026-10-10"
      }.to_json,
      reference_number: "W1-EXT-NESTED",
      preparer_name: "Dana Accountant",
      notes: "Should fail because provider_label is a nested object",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("bad-nested")
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to match(/provider label must be a string/)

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
    # POST returns filing: nil for external-original amendments and recorded_filing for the amendment
    expect(response.parsed_body.fetch("filing")).to be_nil
    expect(response.parsed_body.dig("recorded_filing", "filing_kind")).to eq("amendment")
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

    # Pre-2026 W-2 legacy split: DRT succeeds over HTTP and SSA existing accepted amendment stays isolated in GET without agency
    ssa_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "ssa",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: legacy_2025,
      effective_baseline_filing_record: legacy_2025,
      status: "accepted",
      submitted_at: 2.days.ago,
      resolved_at: 1.day.ago,
      confirmation_number: "2025-SSA-W2C",
      source_fingerprint: "c" * 64
    )

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "drt",
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: legacy_2025.id,
      expected_effective_baseline_id: legacy_2025.id,
      reference_number: "2025-DRT-W2C",
      preparer_name: "Dana Accountant",
      notes: "2025 W-2c correction for Guam DRT",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("2025-drt-receipt")
    }
    expect(response).to have_http_status(:created), response.body
    drt_amend_id = response.parsed_body.dig("recorded_filing", "id")
    expect(response.parsed_body.dig("recorded_filing", "agency")).to eq("drt")
    expect(response.parsed_body.dig("recorded_filing", "supersedes_filing_record_id")).to eq(legacy_2025.id)

    # GET without agency on pre-2026 W-2 never mixes DRT head with SSA baseline and uses stable "agency:track" keys
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "id")).to eq(legacy_2025.id)
    expect(response.parsed_body.fetch("chain_head_id")).to be_nil
    expect(response.parsed_body.fetch("effective_baseline_id")).to be_nil
    expect(response.parsed_body.dig("amendment_chains", "ssa:")).to include(
      "agency" => "ssa",
      "amendment_track" => "",
      "chain_head_id" => ssa_amend.id,
      "effective_baseline_id" => ssa_amend.id,
      "in_flight_amendment_id" => nil
    )
    expect(response.parsed_body.dig("amendment_chains", "drt:")).to include(
      "agency" => "drt",
      "amendment_track" => "",
      "chain_head_id" => drt_amend_id,
      "effective_baseline_id" => legacy_2025.id,
      "in_flight_amendment_id" => drt_amend_id
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "ssa" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "id")).to eq(legacy_2025.id)
    expect(response.parsed_body.fetch("chain_head_id")).to eq(ssa_amend.id)
    expect(response.parsed_body.fetch("effective_baseline_id")).to eq(ssa_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "ssa:")).to include(
      "agency" => "ssa",
      "amendment_track" => "",
      "chain_head_id" => ssa_amend.id,
      "effective_baseline_id" => ssa_amend.id
    )
    expect(response.parsed_body.fetch("amendments").map { |row| row["agency"] }).to eq([ "ssa" ])
  end

  it "validates conflicting correction_group_id BEFORE touching R2 or creating ClientDocument rows" do
    enable_switch!
    original = create_accepted_original(filing_type: "w1", quarter: 2)

    t1 = Time.zone.parse("2026-08-01T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-08-02T09:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-08-03T09:00:00+10:00").iso8601

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: original.id,
      expected_effective_baseline_id: original.id,
      correction_group_id: "grp-G",
      occurred_at: t1,
      reference_number: "W1-G-1",
      preparer_name: "Dana Accountant",
      notes: "Initial amendment in group G",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("group-g-submit")
    }
    expect(response).to have_http_status(:created), response.body
    amend_b_id = response.parsed_body.dig("recorded_filing", "id")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      filing_record_id: amend_b_id,
      event_type: "rejected",
      occurred_at: t2,
      reference_number: "W1-G-REJ",
      preparer_name: "Dana Accountant",
      notes: "Rejected by DRT",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("group-g-reject")
    }
    expect(response).to have_http_status(:created), response.body

    # Even if R2 upload fails, a fresh-key retry with conflicting group H MUST fail 409 BEFORE uploading or creating ClientDocument!
    expect_any_instance_of(R2StorageService).not_to receive(:upload)
    allow_any_instance_of(R2StorageService).to receive(:upload).and_raise(R2StorageService::UploadError, "R2 should not be called")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        filing_record_id: amend_b_id,
        expected_head_id: amend_b_id,
        expected_effective_baseline_id: original.id,
        correction_group_id: "grp-H",
        event_type: "resubmitted",
        occurred_at: t3,
        reference_number: "W1-H-CONFLICT",
        preparer_name: "Dana Accountant",
        notes: "Conflicting group retry",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("group-h-retry")
      }
    end.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body.fetch("error")).to match(/Correction group cannot change/)
  end

  it "matches nanosecond-precision occurred_at replays at microsecond precision and returns 422 for malformed non-file params" do
    enable_switch!
    original = create_accepted_original(filing_type: "w1", quarter: 2)

    # Non-file string for params[:file] returns 422, NOT 500
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: original.id,
      expected_effective_baseline_id: original.id,
      reference_number: "W1-BAD-FILE",
      preparer_name: "Dana Accountant",
      notes: "Malformed non-file param",
      idempotency_key: SecureRandom.uuid,
      file: "not-a-file"
    }
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body.fetch("error")).to eq("Upload a valid receipt or response file")

    # Nanosecond occurred_at replay matches stored timestamp(6) microsecond value -> 200 OK
    nano_key = SecureRandom.uuid
    nano_params = {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      filing_kind: "amendment",
      event_type: "submitted",
      expected_head_id: original.id,
      expected_effective_baseline_id: original.id,
      occurred_at: "2026-04-01T10:20:30.123456789Z",
      reference_number: "W1-NANO-1",
      preparer_name: "Dana Accountant",
      notes: "Nanosecond timestamp replay test",
      idempotency_key: nano_key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: nano_params.merge(file: uploaded_file("nano-receipt"))
    expect(response).to have_http_status(:created), response.body
    created_id = response.parsed_body.dig("recorded_filing", "id")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: nano_params.merge(file: uploaded_file("nano-receipt"))
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("recorded_filing", "id")).to eq(created_id)
  end

  it "keeps filing: nil on external-original amendment POSTs even after an unrelated in-app original exists" do
    enable_switch!
    t1 = Time.zone.parse("2026-08-01T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-08-02T09:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-08-03T09:00:00+10:00").iso8601
    t4 = Time.zone.parse("2026-08-04T09:00:00+10:00").iso8601

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      event_type: "submitted",
      external_original_reference: {
        provider_label: "Prior Provider",
        confirmation_number: "EXT-Q3-ORIG",
        original_filed_on: "2026-07-15"
      }.to_json,
      occurred_at: t1,
      reference_number: "W1-EXT-B",
      preparer_name: "Dana Accountant",
      notes: "External original amendment B",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("ext-b")
    }
    expect(response).to have_http_status(:created), response.body
    amend_b_id = response.parsed_body.dig("recorded_filing", "id")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      filing_record_id: amend_b_id,
      event_type: "rejected",
      occurred_at: t2,
      reference_number: "W1-EXT-B-REJ",
      preparer_name: "Dana Accountant",
      notes: "DRT rejected B",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("ext-b-rej")
    }
    expect(response).to have_http_status(:created), response.body

    # An unrelated accepted in-app original A is later recorded for the same period
    create_accepted_original(filing_type: "w1", quarter: 3)

    # Retrying B MUST return filing: nil and recorded_filing for amendment C
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      filing_record_id: amend_b_id,
      expected_head_id: amend_b_id,
      event_type: "resubmitted",
      occurred_at: t3,
      reference_number: "W1-EXT-C",
      preparer_name: "Dana Accountant",
      notes: "Retry B after unrelated in-app original exists",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("ext-c")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("filing")).to be_nil
    amend_c_id = response.parsed_body.dig("recorded_filing", "id")
    expect(response.parsed_body.dig("recorded_filing", "filing_kind")).to eq("amendment")

    # Recording an outcome on C MUST also return filing: nil and recorded_filing for amendment C
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      filing_record_id: amend_c_id,
      event_type: "accepted",
      occurred_at: t4,
      reference_number: "W1-EXT-C-ACC",
      preparer_name: "Dana Accountant",
      notes: "Accepted by DRT",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("ext-c-acc")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("filing")).to be_nil
    expect(response.parsed_body.dig("recorded_filing", "id")).to eq(amend_c_id)
    expect(response.parsed_body.dig("recorded_filing", "filing_kind")).to eq("amendment")

    # Starting a subsequent amendment D off Accepted C (External -> Rejected B -> Accepted C -> D)
    # MUST carry external_original_reference forward and STILL return filing: nil even though an unrelated in-app original exists
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      filing_kind: "amendment",
      expected_head_id: amend_c_id,
      expected_effective_baseline_id: amend_c_id,
      event_type: "submitted",
      occurred_at: (Time.zone.parse(t4) + 1.hour).iso8601,
      reference_number: "W1-EXT-D",
      preparer_name: "Dana Accountant",
      notes: "Subsequent amendment D off accepted external amendment C",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("ext-d")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("filing")).to be_nil
    expect(response.parsed_body.dig("recorded_filing", "filing_kind")).to eq("amendment")
    expect(response.parsed_body.dig("recorded_filing", "sequence_number")).to eq(3)
    expect(response.parsed_body.dig("recorded_filing", "external_original_reference", "confirmation_number")).to eq("EXT-Q3-ORIG")
  end

  it "validates future occurred_at BEFORE calling R2StorageService#upload or creating ClientDocument rows" do
    enable_switch!
    original = create_accepted_original(filing_type: "w1", quarter: 2)

    expect_any_instance_of(R2StorageService).not_to receive(:upload)
    allow_any_instance_of(R2StorageService).to receive(:upload).and_raise(R2StorageService::UploadError, "R2 should not be called")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        occurred_at: 1.hour.from_now.iso8601,
        reference_number: "W1-FUTURE-1",
        preparer_name: "Dana Accountant",
        notes: "Future timestamp should fail before R2 upload",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("future-bytes")
      }
    end.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body.fetch("error")).to match(/cannot be in the future/)
  end

  it "preserves exact idempotency replay compatibility for pre-deploy events with uploaded evidence or omitted occurred_at" do
    # (a) Pre-deploy event with uploaded evidence (request_filing_kind/request_occurred_at_omitted/request_evidence_digest all nil)
    orig_w1 = create_accepted_original(filing_type: "w1", quarter: 1)
    legacy_file_bytes = "pre-deploy-w1-receipt-bytes"
    legacy_doc = create(
      :client_document,
      company: company,
      uploaded_by: admin,
      category: "filing_evidence",
      visible_to_client: false,
      file_key: "filing_evidence/pre-deploy-w1.txt",
      evidence_retained: true
    )
    R2StorageService.new.upload(legacy_doc.file_key, legacy_file_bytes, content_type: "text/plain")

    legacy_t1 = 2.hours.ago.change(usec: 0)
    legacy_key_with_file = SecureRandom.uuid
    PayrollFilingEvent.create!(
      payroll_filing_record: orig_w1,
      company: company,
      recorded_by: admin,
      evidence_document: legacy_doc,
      event_type: "submitted",
      from_status: nil,
      to_status: "submitted",
      occurred_at: legacy_t1,
      reference_number: "LEGACY-W1-1",
      preparer_name: "Dana Accountant",
      signer_name: "Client Owner",
      source_fingerprint: "c" * 64,
      source_snapshot: { schema_version: "v1" },
      request_target_record_id: nil,
      request_target_omitted: false,
      request_filing_kind: nil,
      request_occurred_at_omitted: nil,
      request_evidence_digest: nil,
      idempotency_key: legacy_key_with_file
    )

    legacy_retry_params = {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 1,
      event_type: "submitted",
      occurred_at: legacy_t1.iso8601,
      reference_number: "LEGACY-W1-1",
      preparer_name: "Dana Accountant",
      signer_name: "Client Owner",
      idempotency_key: legacy_key_with_file
    }

    # Exact retry WITH matching upload returns 200 OK
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(file: uploaded_file(legacy_file_bytes))
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:ok), response.body

    # Retry with omitted file or different file returns 409 Conflict (never accepts omitted file!)
    [
      legacy_retry_params,
      legacy_retry_params.merge(file: uploaded_file("different-legacy-bytes"))
    ].each do |bad_retry|
      post "/api/v1/admin/payroll_filing_records/events", params: bad_retry
      expect(response).to have_http_status(:conflict), response.body
    end

    # A storage outage is retryable (503), never a permanent 409 for this key
    allow_any_instance_of(R2StorageService).to receive(:download).and_raise(R2StorageService::DownloadError, "Storage outage")
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(file: uploaded_file(legacy_file_bytes))
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:service_unavailable), response.body
    allow_any_instance_of(R2StorageService).to receive(:download).and_call_original
    post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(file: uploaded_file(legacy_file_bytes))
    expect(response).to have_http_status(:ok), response.body

    # A whitespace-only target reads as omitted, like the pre-deploy event; the
    # event's own record still matches, and a different record ID conflicts.
    post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(filing_record_id: " ", file: uploaded_file(legacy_file_bytes))
    expect(response).to have_http_status(:ok), response.body
    post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(filing_record_id: orig_w1.id, file: uploaded_file(legacy_file_bytes))
    expect(response).to have_http_status(:ok), response.body
    other_w1 = create_accepted_original(filing_type: "w1", quarter: 3)
    post "/api/v1/admin/payroll_filing_records/events", params: legacy_retry_params.merge(filing_record_id: other_w1.id, file: uploaded_file(legacy_file_bytes))
    expect(response).to have_http_status(:conflict), response.body

    # (b) Pre-deploy receipt-free annual event with omitted occurred_at
    orig_ssa = create_accepted_original(filing_type: "w2_gu_w3_ss", tax_year: 2026, agency: "ssa")
    legacy_key_receipt_free = SecureRandom.uuid
    PayrollFilingEvent.create!(
      payroll_filing_record: orig_ssa,
      company: company,
      recorded_by: admin,
      evidence_document: nil,
      event_type: "accepted",
      from_status: "submitted",
      to_status: "accepted",
      occurred_at: 1.hour.ago.change(usec: 0),
      reference_number: "LEGACY-SSA-ACC",
      preparer_name: "Dana Accountant",
      source_fingerprint: "c" * 64,
      source_snapshot: { schema_version: "v1" },
      request_target_record_id: nil,
      request_target_omitted: false,
      request_filing_kind: nil,
      request_occurred_at_omitted: nil,
      request_evidence_digest: nil,
      idempotency_key: legacy_key_receipt_free
    )

    legacy_annual_params = {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2026,
      agency: "ssa",
      event_type: "accepted",
      reference_number: "LEGACY-SSA-ACC",
      preparer_name: "Dana Accountant",
      idempotency_key: legacy_key_receipt_free
    }

    # Exact retry with omitted occurred_at and no file returns 200 OK
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: legacy_annual_params
    end.not_to change(PayrollFilingEvent, :count)
    expect(response).to have_http_status(:ok), response.body

    # Retry adding an unexpected file returns 409 Conflict
    post "/api/v1/admin/payroll_filing_records/events", params: legacy_annual_params.merge(file: uploaded_file("unexpected-file"))
    expect(response).to have_http_status(:conflict), response.body
  end

  it "returns consistent multi-agency W-2 amendment history on unfiltered 2026+ GET and pre-2026 original POST" do
    enable_switch!

    # (a) Unfiltered 2026+ W-2 GET returns ssa: and drt: chains and amendments instead of legacy-only
    orig_2026_ssa = create_accepted_original(filing_type: "w2_gu_w3_ss", tax_year: 2026, agency: "ssa")
    orig_2026_drt = create_accepted_original(filing_type: "w2_gu_w3_ss", tax_year: 2026, agency: "drt")
    ssa_2026_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2026,
      agency: "ssa",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: orig_2026_ssa,
      effective_baseline_filing_record: orig_2026_ssa,
      status: "accepted",
      submitted_at: 2.days.ago,
      resolved_at: 1.day.ago,
      confirmation_number: "2026-SSA-W2C",
      source_fingerprint: "c" * 64
    )
    drt_2026_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2026,
      agency: "drt",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: orig_2026_drt,
      effective_baseline_filing_record: orig_2026_drt,
      status: "submitted",
      submitted_at: 1.day.ago,
      confirmation_number: "2026-DRT-W2C",
      source_fingerprint: "c" * 64
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2026 }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("chain_head_id")).to be_nil
    expect(response.parsed_body.fetch("effective_baseline_id")).to be_nil
    expect(response.parsed_body.fetch("amendments").map { |row| row["id"] }).to contain_exactly(ssa_2026_amend.id, drt_2026_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "ssa:")).to include(
      "agency" => "ssa",
      "amendment_track" => "",
      "chain_head_id" => ssa_2026_amend.id,
      "effective_baseline_id" => ssa_2026_amend.id,
      "in_flight_amendment_id" => nil
    )
    expect(response.parsed_body.dig("amendment_chains", "drt:")).to include(
      "agency" => "drt",
      "amendment_track" => "",
      "chain_head_id" => drt_2026_amend.id,
      "effective_baseline_id" => orig_2026_drt.id,
      "in_flight_amendment_id" => drt_2026_amend.id
    )

    # (b) Pre-2026 W-2 original POST (agency omitted) preserves existing ssa/drt amendments instead of returning []
    ext_2025_drt_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "drt",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      external_original_reference: {
        "provider_label" => "Prior Payroll Co",
        "confirmation_number" => "PRIOR-2025-W2",
        "original_filed_on" => "2026-01-25"
      },
      status: "accepted",
      submitted_at: 2.days.ago,
      resolved_at: 1.day.ago,
      confirmation_number: "2025-DRT-EXT-W2C",
      source_fingerprint: "c" * 64
    )
    # The external-original amendment came first: the trigger refuses one
    # beside an existing original, so the legacy original is recorded after it.
    submitted_2025_legacy = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "legacy",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "submitted",
      submitted_at: 3.days.ago,
      confirmation_number: "2025-LEGACY-SUB",
      source_fingerprint: "c" * 64
    )

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      filing_record_id: submitted_2025_legacy.id,
      event_type: "accepted",
      occurred_at: 1.hour.ago.iso8601,
      reference_number: "2025-LEGACY-ACC",
      preparer_name: "Dana Accountant",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("2025-legacy-acc")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("amendments").map { |row| row["id"] }).to eq([ ext_2025_drt_amend.id ])
    expect(response.parsed_body.dig("amendment_chains", "drt:", "chain_head_id")).to eq(ext_2025_drt_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "ssa:", "chain_head_id")).to eq(submitted_2025_legacy.id)
    expect(response.parsed_body.fetch("chain_head_id")).to be_nil
    expect(response.parsed_body.fetch("effective_baseline_id")).to be_nil

    # (c) Pre-2026 W-2 original POST and GET with EXPLICIT agency: "legacy" preserve both ssa: and drt: chains
    submitted_2025_legacy.reload
    ssa_2025_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "ssa",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: submitted_2025_legacy,
      effective_baseline_filing_record: submitted_2025_legacy,
      status: "accepted",
      submitted_at: 45.minutes.ago,
      resolved_at: 30.minutes.ago,
      confirmation_number: "2025-SSA-W2C",
      source_fingerprint: "c" * 64
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "legacy" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("amendments").map { |row| row["id"] }).to contain_exactly(ext_2025_drt_amend.id, ssa_2025_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "drt:", "chain_head_id")).to eq(ext_2025_drt_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "ssa:", "chain_head_id")).to eq(ssa_2025_amend.id)

    ext_2024_drt_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2024,
      agency: "drt",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      external_original_reference: {
        "provider_label" => "Prior Payroll Co",
        "confirmation_number" => "PRIOR-2024-DRT",
        "original_filed_on" => "2025-01-25"
      },
      status: "accepted",
      submitted_at: 2.days.ago,
      resolved_at: 1.day.ago,
      confirmation_number: "2024-DRT-EXT-W2C",
      source_fingerprint: "c" * 64
    )
    ext_2024_ssa_amend = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2024,
      agency: "ssa",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      external_original_reference: {
        "provider_label" => "Prior Payroll Co",
        "confirmation_number" => "PRIOR-2024-SSA",
        "original_filed_on" => "2025-01-25"
      },
      status: "accepted",
      submitted_at: 2.days.ago,
      resolved_at: 1.day.ago,
      confirmation_number: "2024-SSA-EXT-W2C",
      source_fingerprint: "c" * 64
    )
    # The external-original amendments came first: the trigger refuses one
    # beside an existing original, so the legacy original is recorded after them.
    submitted_2024_legacy = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2024,
      agency: "legacy",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "submitted",
      submitted_at: 3.days.ago,
      confirmation_number: "2024-LEGACY-SUB",
      source_fingerprint: "c" * 64
    )

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2024,
      agency: "legacy",
      filing_record_id: submitted_2024_legacy.id,
      event_type: "accepted",
      occurred_at: 1.hour.ago.iso8601,
      reference_number: "2024-LEGACY-ACC",
      preparer_name: "Dana Accountant",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("2024-legacy-acc")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("amendments").map { |row| row["id"] }).to contain_exactly(ext_2024_drt_amend.id, ext_2024_ssa_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "drt:", "chain_head_id")).to eq(ext_2024_drt_amend.id)
    expect(response.parsed_body.dig("amendment_chains", "ssa:", "chain_head_id")).to eq(ext_2024_ssa_amend.id)
    expect(response.parsed_body.fetch("chain_head_id")).to be_nil
    expect(response.parsed_body.fetch("effective_baseline_id")).to be_nil
  end

  it "removes the stored receipt and its document row when a duplicate key aborts the save before commit" do
    enable_switch!
    original = create_accepted_original(filing_type: "w1", quarter: 2)
    stored_keys = []
    allow_any_instance_of(ClientDocumentUploadService).to receive(:upload!).and_wrap_original do |upload, *args|
      result = upload.call(*args)
      stored_keys.concat(result.uploaded_keys)
      expect(ClientDocument.where(file_key: result.uploaded_keys)).to exist
      result.uploaded_keys.each { |key| expect(R2StorageService.new.download(key)).to eq("lost-race-bytes") }
      result
    end
    allow(PayrollFilingEvent).to receive(:create!)
      .and_raise(ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"idx_payroll_filing_events_idempotency\"")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        filing_kind: "amendment",
        event_type: "submitted",
        expected_head_id: original.id,
        expected_effective_baseline_id: original.id,
        occurred_at: 1.hour.ago.iso8601,
        reference_number: "W1-LOST-RACE",
        preparer_name: "Dana Accountant",
        notes: "Corrected Q2 withholding",
        idempotency_key: SecureRandom.uuid,
        file: uploaded_file("lost-race-bytes")
      }
    end.not_to change(ClientDocument, :count)
    expect(response).to have_http_status(:conflict), response.body
    expect(stored_keys).not_to be_empty
    expect(ClientDocument.where(file_key: stored_keys)).to be_empty
    stored_keys.each { |key| expect(R2StorageService.new.download(key)).to be_nil }
    expect(PayrollFilingRecord.amendments.where(company: company)).to be_empty
  end

  it "flags a pre-2026 legacy W-2 original as amended by a DRT amendment even in the SSA view" do
    enable_switch!
    legacy_original = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "legacy",
      filing_kind: "original",
      sequence_number: 1,
      lineage_preserved: true,
      status: "accepted_with_errors",
      submitted_at: 3.days.ago,
      resolved_at: 2.days.ago,
      confirmation_number: "2025-LEGACY-AWE",
      source_fingerprint: "c" * 64
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "ssa" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("filing", "has_amendment_children")).to be(false)

    drt_amendment = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      agency: "drt",
      filing_kind: "amendment",
      sequence_number: 1,
      lineage_preserved: true,
      supersedes_filing_record: legacy_original,
      effective_baseline_filing_record: legacy_original,
      status: "submitted",
      submitted_at: 1.day.ago,
      confirmation_number: "2025-DRT-W2C",
      source_fingerprint: "c" * 64
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "ssa" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("amendments")).to eq([])
    expect(response.parsed_body.dig("filing", "id")).to eq(legacy_original.id)
    expect(response.parsed_body.dig("filing", "has_amendment_children")).to be(true)
    expect(response.parsed_body.fetch("filings").map { |row| row["has_amendment_children"] }).to eq([ true ])

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "drt" }
    amendment_row = response.parsed_body.fetch("amendments").find { |row| row["id"] == drt_amendment.id }
    expect(amendment_row).not_to have_key("has_amendment_children")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w2_gu_w3_ss",
      tax_year: 2025,
      filing_record_id: legacy_original.id,
      event_type: "resubmitted",
      occurred_at: 1.hour.ago.iso8601,
      reference_number: "2025-LEGACY-RESUB",
      preparer_name: "Dana Accountant",
      signer_name: "Client Owner",
      idempotency_key: SecureRandom.uuid,
      file: uploaded_file("2025-legacy-resub")
    }
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body.fetch("error")).to match(/already has an amendment filed against it/)
  end
end
