# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payroll filing records", type: :request do
  let(:company) { create(:company) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:upload) { Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain") }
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

  it "records receipt-free annual submissions per agency, audits them, and warns after inputs change" do
    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:validate_w2_readiness!)
    allow_any_instance_of(AnnualFilingDownloads).to receive(:fingerprint).and_return("a" * 64)
    download = AuditLog.record!(user: admin, company_id: company.id, action: "efw2#download", record_type: "Company",
      metadata: { year: 2026, mode: "final", file_digest: FilingFileDigest.call("final filing bytes"), digest_alg: FilingFileDigest::ALGORITHM, readiness_fingerprint: "a" * 64 })
    %w[ssa drt].each do |agency|
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w2_gu_w3_ss", agency: agency, tax_year: 2026, event_type: "submitted",
        reference_number: "CONF-#{agency}", preparer_name: "Dana", idempotency_key: SecureRandom.uuid, download_audit_id: download.id
      }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("filing", "agency")).to eq(agency)
      expect(response.parsed_body.dig("filing", "events", 0, "file_digest")).to eq(FilingFileDigest.call("final filing bytes"))
      expect(response.parsed_body.dig("filing", "events", 0).keys).not_to include("sha256", "file_sha256")
      expect(AuditLog.where(action: "payroll_filing_records#submitted").last.metadata.keys).not_to include("sha256", "file_sha256")
      expect(AuditLog.where(action: "payroll_filing_records#submitted").last.metadata).to include("agency" => agency, "download_audit_id" => download.id)
    end
    expect(PayrollFilingRecord.where(company: company).count).to eq(2)
    allow_any_instance_of(AnnualFilingDownloads).to receive(:fingerprint).and_return("c" * 64)
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", agency: "ssa", tax_year: 2026 }
    expect(response.parsed_body.dig("filing", "source_changed")).to be(true)
  end

  it "lists current and stale final downloads" do
    allow_any_instance_of(AnnualFilingDownloads).to receive(:fingerprint).and_return("a" * 64)
    allow_any_instance_of(AnnualFilingDownloads).to receive(:final?).and_return(true)
    [ "a", "c" ].each do |fingerprint|
      AuditLog.record!(user: admin, company_id: company.id, action: "efw2#download", record_type: "Company",
        metadata: { year: 2026, mode: "final", file_digest: FilingFileDigest.call("final filing bytes"), digest_alg: FilingFileDigest::ALGORITHM, readiness_fingerprint: fingerprint * 64 })
    end
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", agency: "ssa", tax_year: 2026 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("downloads").map { |file| file["current"] }).to eq([ false, true ])
    response.parsed_body.fetch("downloads").each do |file|
      expect(file["file_digest"]).to eq(FilingFileDigest.call("final filing bytes"))
      expect(file.keys).not_to include("sha256", "file_sha256")
    end
  end

  it "labels no download current once the sign-off no longer matches" do
    allow_any_instance_of(AnnualFilingDownloads).to receive(:fingerprint).and_return("a" * 64)
    allow(Form1099Readiness).to receive(:final?).and_return(false)
    AuditLog.record!(user: admin, company_id: company.id, action: "pub1220#download", record_type: "Company",
      metadata: { year: 2026, mode: "final", file_digest: FilingFileDigest.call("final 1099 bytes"), digest_alg: FilingFileDigest::ALGORITHM, readiness_fingerprint: "a" * 64 })
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "form_1099_nec", tax_year: 2026 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("downloads").map { |file| file["current"] }).to eq([ false ])
  end

  it "loads a 1099 year whose inputs can't be read yet" do
    allow(Form1099InputsFingerprint).to receive(:new).and_raise(ArgumentError, "No 1099_nec reporting threshold is configured for 2027")
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "form_1099_nec", tax_year: 2027 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("filing" => nil, "downloads" => [])
    AuditLog.record!(user: admin, company_id: company.id, action: "pub1220#download", record_type: "Company",
      metadata: { year: 2027, mode: "final", file_digest: FilingFileDigest.call("final 1099 bytes"), digest_alg: FilingFileDigest::ALGORITHM, readiness_fingerprint: "a" * 64 })
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "form_1099_nec", tax_year: 2027 }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("downloads").map { |file| file["current"] }).to eq([ false ])
  end

  it "loads and advances prior-year legacy evidence without agency or final-file binding" do
    old = PayrollFilingRecord.create!(company: company, filing_type: "w2_gu_w3_ss", tax_year: 2025,
      status: "rejected", submitted_at: 1.year.ago, confirmation_number: "OLD", source_fingerprint: "a" * 64)
    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:validate_w2_readiness!)
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w2_gu_w3_ss", tax_year: 2025, agency: "ssa" }
    expect(response.parsed_body.dig("filing", "id")).to eq(old.id)
    params = { filing_type: "w2_gu_w3_ss", tax_year: 2025, event_type: "resubmitted",
      reference_number: "RETRY", preparer_name: "Dana", idempotency_key: SecureRandom.uuid }
    post "/api/v1/admin/payroll_filing_records/events", params: params
    expect(response).to have_http_status(:unprocessable_entity)
    post "/api/v1/admin/payroll_filing_records/events", params: params.merge(file: upload)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Signer name is required for a tax return submission")
    post "/api/v1/admin/payroll_filing_records/events", params: params.merge(file: upload, signer_name: "Pat Owner", idempotency_key: SecureRandom.uuid)
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("filing", "id")).to eq(old.id)
    expect(old.reload.status).to eq("submitted")
  end

  it "keeps filing-review capability required for recording" do
    allow(StaffRolePolicy).to receive(:allowed?).and_call_original
    allow(StaffRolePolicy).to receive(:allowed?).with(admin, :manage_filing_review, company: anything).and_return(false)
    post "/api/v1/admin/payroll_filing_records/events", params: { filing_type: "w2_gu_w3_ss", agency: "ssa", tax_year: 2026 }
    expect(response).to have_http_status(:forbidden)
    expect(PayrollFilingEvent.count).to eq(0)
  end

  it "blocks recording in a test workspace" do
    source = create(:company, organization: company.organization)
    company.update_columns(payroll_environment: "migration_rehearsal", test_workspace_purpose: "training_replay", migration_rehearsal_status: "ready", migration_source_company_id: source.id, test_workspace_expires_at: 30.days.from_now)
    post "/api/v1/admin/payroll_filing_records/events", params: { filing_type: "w2_gu_w3_ss", agency: "ssa", tax_year: 2026 }
    expect(response).to have_http_status(:forbidden)
    expect(PayrollFilingEvent.count).to eq(0)
  end

  it "returns no external record until submission evidence exists" do
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w1", tax_year: 2026, quarter: 2 }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("filing")).to be_nil
  end

  it "rejects an invalid filing identity" do
    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "schedule_b", tax_year: 2026, quarter: 2 }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("Unsupported filing type")
  end

  it "uploads private proof and records submission separately from agency acceptance" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        event_type: "submitted",
        occurred_at: Time.current.iso8601,
        reference_number: "W1-RECEIPT-123",
        preparer_name: "Dana Accountant",
        signer_name: "Client Owner",
        idempotency_key: SecureRandom.uuid,
        file: upload
      }
    end.to change(PayrollFilingEvent, :count).by(1).and change(ClientDocument, :count).by(1)

    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("filing", "status")).to eq("submitted")
    document = ClientDocument.find(response.parsed_body.dig("filing", "events", 0, "evidence_document", "id"))
    expect(document).to have_attributes(category: "filing_evidence", visible_to_client: false)
    expect(AuditLog.where(action: "payroll_filing_records#submitted", record_id: PayrollFilingRecord.last.id)).to exist
  end

  it "reports when committed payroll changes after submission using the real source snapshot" do
    allow(PayrollFilingSourceSnapshot).to receive(:new).and_call_original
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "submitted",
      reference_number: "W1-SOURCE-1", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: SecureRandom.uuid, file: upload
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("filing", "source_changed")).to eq(false)

    employee = create(:employee, company: company)
    period = create(
      :pay_period,
      :committed,
      company: company,
      start_date: Date.new(2026, 4, 1),
      end_date: Date.new(2026, 4, 15),
      pay_date: Date.new(2026, 4, 20),
      committed_by_id: admin.id
    )
    create(
      :payroll_item,
      company: company,
      pay_period: period,
      employee: employee,
      gross_pay: 1_000,
      total_deductions: 200,
      net_pay: 800
    )

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w1", tax_year: 2026, quarter: 2 }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "source_changed")).to eq(true)
  end

  it "returns the original result when an identical transport request is replayed" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    key = SecureRandom.uuid
    occurred_at = 1.minute.ago.change(sec: 0).iso8601
    event_params = {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      event_type: "submitted",
      occurred_at: occurred_at,
      reference_number: "W1-REPLAY-123",
      preparer_name: "Dana Accountant",
      signer_name: "Client Owner",
      idempotency_key: key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: event_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:created)

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: event_params.merge(
        file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
      )
    end.not_to change(PayrollFilingEvent, :count)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "events").length).to eq(1)
    expect(ClientDocument.where(category: "filing_evidence").count).to eq(1)
  end

  it "returns the original result when an identical request races with the first submission" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    key = SecureRandom.uuid
    occurred_at = 1.minute.ago.change(sec: 0).iso8601
    event_params = {
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      event_type: "submitted",
      occurred_at: occurred_at,
      reference_number: "W1-RACE-123",
      preparer_name: "Dana Accountant",
      signer_name: "Client Owner",
      idempotency_key: key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: event_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    event = PayrollFilingEvent.find_by!(company_id: company.id, idempotency_key: key)
    stale_lookup = instance_double(ActiveRecord::Relation)
    allow(PayrollFilingEvent).to receive(:includes).with(:evidence_document).and_return(stale_lookup)
    allow(stale_lookup).to receive(:find_by).and_return(nil, event)

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: event_params.merge(
        file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
      )
    end.not_to change(PayrollFilingEvent, :count)

    expect(response).to have_http_status(:ok), response.body
    expect(ClientDocument.where(category: "filing_evidence").count).to eq(1)
  end

  it "rejects reuse of an idempotency key for different evidence" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    key = SecureRandom.uuid
    base_params = {
      filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "submitted",
      occurred_at: 1.minute.ago.change(sec: 0).iso8601,
      reference_number: "W1-IDEMPOTENT-1", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: key
    }

    post "/api/v1/admin/payroll_filing_records/events", params: base_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/payroll_filing_records/events", params: base_params.merge(
      reference_number: "W1-IDEMPOTENT-2",
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/already used for different filing evidence/)
    expect(PayrollFilingEvent.count).to eq(1)
    expect(ClientDocument.where(category: "filing_evidence").count).to eq(1)
  end

  it "removes an uploaded proof file when readiness validation rejects the event" do
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: {
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        event_type: "submitted",
        reference_number: "NOT-READY",
        preparer_name: "Dana Accountant",
        signer_name: "Client Owner",
        idempotency_key: SecureRandom.uuid,
        file: upload
      }
    end.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to match(/Start the quarterly filing workflow/)
    expect(PayrollFilingRecord.count).to eq(0)
  end

  it "rolls back evidence and removes the uploaded file when audit recording fails" do
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    allow(AuditLog).to receive(:record!).and_raise("audit unavailable")

    expect do
      expect do
        post "/api/v1/admin/payroll_filing_records/events", params: {
          filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "submitted",
          reference_number: "ROLLBACK-1", preparer_name: "Dana Accountant",
          signer_name: "Client Owner", idempotency_key: SecureRandom.uuid, file: upload
        }
      end.to raise_error(RuntimeError, "audit unavailable")
    end.not_to change(ClientDocument, :count)

    expect(PayrollFilingRecord.count).to eq(0)
    expect(PayrollFilingEvent.count).to eq(0)
    expect(Dir.glob(R2StorageService::LOCAL_STORAGE_ROOT.join("**", "*")).select { |path| File.file?(path) }).to be_empty
  end

  it "supports Journey J1.1(a) multi-attempt original chains with preserved evidence, lineage fields, and OFF-safe replacement originals" do
    org_admin = create(:user, company: company, organization: company.organization, role: "org_admin")
    activation = ModuleSwitch.turn_on!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: nil
    )
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")

    t1 = Time.zone.parse("2026-10-15T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-10-16T10:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-10-17T11:00:00+10:00").iso8601
    t4 = Time.zone.parse("2026-10-18T12:00:00+10:00").iso8601

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, event_type: "submitted",
      occurred_at: t1, reference_number: "W1-Q3-ATTEMPT-1", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created), response.body
    attempt1_id = response.parsed_body.dig("filing", "id")
    expect(response.parsed_body.dig("filing", "sequence_number")).to eq(1)
    expect(response.parsed_body.dig("filing", "lineage_preserved")).to be(true)

    # Turn switch OFF to verify OFF-safe replacement original over HTTP
    ModuleSwitch.turn_off!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: activation.id,
      reason: "Verify OFF-safe replacement original"
    )

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "rejected", occurred_at: t2, reference_number: "DRT-REJ-Q3",
      preparer_name: "Dana Accountant", notes: "Rejected for EIN typo",
      idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("filing", "confirmation_number")).to eq("W1-Q3-ATTEMPT-1")
    expect(response.parsed_body.dig("filing", "status")).to eq("rejected")

    resubmit_key = SecureRandom.uuid
    resubmit_params = {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "resubmitted", occurred_at: t3, reference_number: "W1-Q3-ATTEMPT-2",
      preparer_name: "Dana Accountant", signer_name: "Client Owner",
      idempotency_key: resubmit_key
    }
    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:created), response.body
    attempt2_id = response.parsed_body.dig("filing", "id")
    expect(attempt2_id).not_to eq(attempt1_id)
    expect(response.parsed_body.dig("filing", "sequence_number")).to eq(2)
    expect(response.parsed_body.dig("filing", "supersedes_filing_record_id")).to eq(attempt1_id)
    expect(response.parsed_body.fetch("filings").length).to eq(2)

    # Replay the exact same resubmission request with the same idempotency_key -> 200 OK
    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("filing", "id")).to eq(attempt2_id)
    expect(PayrollFilingRecord.where(company: company, filing_type: "w1", tax_year: 2026, quarter: 3).count).to eq(2)

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt2_id,
      event_type: "accepted", occurred_at: t4, reference_number: "DRT-ACC-Q3",
      preparer_name: "Dana Accountant", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created), response.body

    get "/api/v1/admin/payroll_filing_records", params: { filing_type: "w1", tax_year: 2026, quarter: 3 }
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.dig("filing", "id")).to eq(attempt2_id)
    expect(body.dig("filing", "status")).to eq("accepted")
    expect(body.dig("filing", "confirmation_number")).to eq("W1-Q3-ATTEMPT-2")
    expect(body.fetch("filings").map { |row| [ row["sequence_number"], row["status"], row["confirmation_number"], row["superseded_at"].present? ] }).to eq([
      [ 1, "rejected", "W1-Q3-ATTEMPT-1", true ],
      [ 2, "accepted", "W1-Q3-ATTEMPT-2", false ]
    ])
  end

  it "returns 409 Conflict for omitted or stale superseded filing_record_id on preserved chains while keeping single-row legacy OFF working without an ID" do
    org_admin = create(:user, company: company, organization: company.organization, role: "org_admin")

    # Single-row legacy OFF accepts ID-less outcome cleanly
    q2_packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 2, user: admin)
    q2_packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "submitted",
      reference_number: "W1-Q2-LEGACY", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 2, event_type: "accepted",
      reference_number: "DRT-Q2-LEGACY-ACC", preparer_name: "Dana Accountant",
      idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created), response.body

    # Preserved chain requires exact active filing_record_id
    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: org_admin, expected_id: nil)
    q3_packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: admin)
    q3_packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")

    t1 = Time.zone.parse("2026-10-15T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-10-16T10:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-10-17T11:00:00+10:00").iso8601
    t4 = Time.zone.parse("2026-10-18T12:00:00+10:00").iso8601

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, event_type: "submitted",
      occurred_at: t1, reference_number: "W1-Q3-A1", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    attempt1_id = response.parsed_body.dig("filing", "id")

    # Omitting filing_record_id on preserved chain -> 409 Conflict
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, event_type: "rejected",
      occurred_at: t2, reference_number: "DRT-REJ-OMIT", preparer_name: "Dana Accountant",
      notes: "Omitted ID", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/Specify filing_record_id/)

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "rejected", occurred_at: t2, reference_number: "DRT-REJ-A1",
      preparer_name: "Dana Accountant", notes: "EIN typo", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "resubmitted", occurred_at: t3, reference_number: "W1-Q3-A2",
      preparer_name: "Dana Accountant", signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created)
    attempt2_id = response.parsed_body.dig("filing", "id")

    # Stale superseded filing_record_id -> 409 Conflict
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "accepted", occurred_at: t4, reference_number: "DRT-STALE-A1",
      preparer_name: "Dana Accountant", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/Superseded filing records cannot be updated/)
    expect(PayrollFilingRecord.find(attempt2_id).status).to eq("submitted")

    # Well-formed non-matching filing_record_id on an existing preserved chain -> 409 Conflict
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt2_id + 99_999,
      event_type: "accepted", occurred_at: t4, reference_number: "DRT-STALE-MISSING",
      preparer_name: "Dana Accountant", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/no longer the current filing attempt/)
    expect(PayrollFilingRecord.find(attempt2_id).status).to eq("submitted")
  end

  it "enforces exact original request target on idempotent replay across fast-path and duplicate-key recovery, and returns current actionable filing on delayed replay" do
    org_admin = create(:user, company: company, organization: company.organization, role: "org_admin")
    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: org_admin, expected_id: nil)
    packet = QuarterlyCompliancePacket.find_or_create_for!(company: company, year: 2026, quarter: 3, user: admin)
    packet.quarterly_compliance_tasks.find_by!(task_type: "w1").update!(status: "ready_to_file")

    t1 = Time.zone.parse("2026-10-15T09:00:00+10:00").iso8601
    t2 = Time.zone.parse("2026-10-16T10:00:00+10:00").iso8601
    t3 = Time.zone.parse("2026-10-17T11:00:00+10:00").iso8601
    t4 = Time.zone.parse("2026-10-18T12:00:00+10:00").iso8601
    t5 = Time.zone.parse("2026-10-19T13:00:00+10:00").iso8601
    t6 = Time.zone.parse("2026-10-20T14:00:00+10:00").iso8601

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, event_type: "submitted",
      occurred_at: t1, reference_number: "W1-IDEM-1", preparer_name: "Dana Accountant",
      signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    attempt1_id = response.parsed_body.dig("filing", "id")

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "rejected", occurred_at: t2, reference_number: "DRT-REJ-1",
      preparer_name: "Dana Accountant", notes: "Rejected attempt 1", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }

    resubmit_key = SecureRandom.uuid
    resubmit_params = {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt1_id,
      event_type: "resubmitted", occurred_at: t3, reference_number: "W1-IDEM-2",
      preparer_name: "Dana Accountant", signer_name: "Client Owner", idempotency_key: resubmit_key
    }
    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:created)
    attempt2_id = response.parsed_body.dig("filing", "id")

    # Fast-path: changed filing_record_id (#2) or omitted -> 409 Conflict
    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
      filing_record_id: attempt2_id,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:conflict)

    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.except(:filing_record_id).merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:conflict)

    # Duplicate-key recovery path: force controller rescue ActiveRecord::RecordNotUnique end-to-end
    resubmit_event = PayrollFilingEvent.find_by!(company_id: company.id, idempotency_key: resubmit_key)
    stale_lookup = instance_double(ActiveRecord::Relation)
    allow(PayrollFilingEvent).to receive(:includes).with(:evidence_document).and_return(stale_lookup)
    allow(stale_lookup).to receive(:find_by).and_return(nil, resubmit_event)
    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:call)
      .and_raise(ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"idx_payroll_filing_events_idempotency\"")

    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
        file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
      )
    end.not_to change(ClientDocument, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("filing", "id")).to eq(attempt2_id)

    allow(stale_lookup).to receive(:find_by).and_return(nil, resubmit_event)
    expect do
      post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
        filing_record_id: attempt2_id,
        file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
      )
    end.not_to change(ClientDocument, :count)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("This idempotency key was already used for different filing evidence")
    allow_any_instance_of(PayrollFilingEvidenceRecorder).to receive(:call).and_call_original
    allow(PayrollFilingEvent).to receive(:includes).and_call_original

    # Reject #2 and replace with #3, then accept #3
    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt2_id,
      event_type: "rejected", occurred_at: t4, reference_number: "DRT-REJ-2",
      preparer_name: "Dana Accountant", notes: "Rejected attempt 2", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/payroll_filing_records/events", params: {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt2_id,
      event_type: "resubmitted", occurred_at: t5, reference_number: "W1-IDEM-3",
      preparer_name: "Dana Accountant", signer_name: "Client Owner", idempotency_key: SecureRandom.uuid,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    }
    expect(response).to have_http_status(:created)
    attempt3_id = response.parsed_body.dig("filing", "id")

    # Delayed replay of #1 -> #2 returns current preferred Attempt #3 as `filing` and Attempt #2 as `recorded_filing`
    post "/api/v1/admin/payroll_filing_records/events", params: resubmit_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("filing", "id")).to eq(attempt3_id)
    expect(response.parsed_body.dig("recorded_filing", "id")).to eq(attempt2_id)
    expect(response.parsed_body.fetch("filings").map { |row| row["id"] }).to eq([ attempt1_id, attempt2_id, attempt3_id ])

    # Outcome on #3 replayed with predecessor #2 or omitted -> 409 Conflict (no predecessor fallback)
    accept_key = SecureRandom.uuid
    accept_params = {
      filing_type: "w1", tax_year: 2026, quarter: 3, filing_record_id: attempt3_id,
      event_type: "accepted", occurred_at: t6, reference_number: "DRT-ACC-3",
      preparer_name: "Dana Accountant", idempotency_key: accept_key
    }
    post "/api/v1/admin/payroll_filing_records/events", params: accept_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/payroll_filing_records/events", params: accept_params.merge(
      filing_record_id: attempt2_id,
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:conflict)

    post "/api/v1/admin/payroll_filing_records/events", params: accept_params.except(:filing_record_id).merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:conflict)

    post "/api/v1/admin/payroll_filing_records/events", params: accept_params.merge(
      file: Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain")
    )
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("filing", "id")).to eq(attempt3_id)
  end
end
