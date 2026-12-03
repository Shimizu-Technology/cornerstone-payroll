# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe SignedFormUploadService do
  include W4ReviewSpecHelpers

  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, organization: organization, company: company, role: "org_admin") }
  let(:employee) { create(:employee, company: company) }
  let(:other_employee) { create(:employee, company: company) }
  let(:now) { Time.utc(2026, 6, 15, 2, 0, 0) }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 5, 0 ], "two_factor_enabled" => true } }

  let(:paper_election) do
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 21),
      receipt_method: "paper",
      source: "paper",
      reason: "Paper W-4",
      created_by: admin
    )
  end

  let(:i9_record) do
    EmployeeI9Record.create!(
      company: company,
      employee: employee,
      employment_span_start: Date.new(2026, 1, 10),
      first_work_day: Date.new(2026, 1, 10),
      form_choice: "new_form"
    )
  end

  let(:valid_pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n".b }
  let(:valid_png_bytes) do
    "\x89PNG\r\n\x1A\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1F\x15\xC4\x89\x00\x00\x00\nIDATx\x9Cc\x00\x01\x00\x00\x05\x00\x01\r\n-\xB4\x00\x00\x00\x00IEND\xAEB`\x82".b
  end
  let(:valid_jpeg_bytes) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xD9".b }
  let(:valid_webp_bytes) { "RIFF\x1A\x00\x00\x00WEBPVP8 \x0E\x00\x00\x00\x30\x01\x00\x9D\x01\x2A\x01\x00\x01\x00\x00\x00\x00\x00".b }

  def uploaded_file(bytes, filename:, content_type:)
    tmp = Tempfile.new([ "signed-form", File.extname(filename) ], binmode: true)
    tmp.write(bytes)
    tmp.rewind
    Rack::Test::UploadedFile.new(tmp.path, content_type, true, original_filename: filename)
  end

  def enable_switches!
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Passed" }, session_claims: claims)
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.i9_dates", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.signed_form_uploads", actor: admin, expected_id: nil,
      checks: {
        "upload_walkthrough" => "Passed",
        "r2_private_bucket" => "Verified private bucket",
        "r2_no_overwrite_412" => "Verified 412 on staging R2"
      }, session_claims: claims)
  end

  around { |example| travel_to(now) { example.run } }

  before { enable_switches! }

  it "accepts valid PDF, PNG, JPEG, and WebP files with Noop scanner, key-only storage, and SHA-256 verification" do
    samples = [
      [ valid_pdf_bytes, "signed-w4.pdf", "application/pdf" ],
      [ valid_png_bytes, "signed-w4.png", "image/png" ],
      [ valid_jpeg_bytes, "signed-w4.jpg", "image/jpeg" ],
      [ valid_webp_bytes, "signed-w4.webp", "image/webp" ]
    ]

    samples.each do |bytes, filename, mime|
      file = uploaded_file(bytes, filename: filename, content_type: mime)
      upload = described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: file,
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id,
        notes: "Scanned front and back"
      ).call!

      expect(upload.storage_key).to start_with("signed_forms/company_#{company.id}/w4/")
      expect(upload.storage_key).not_to include("://")
      expect(upload.content_type).to eq(mime)
      expect(upload.byte_size).to eq(bytes.bytesize)
      expect(upload.sha256).to eq(Digest::SHA256.hexdigest(bytes))
      expect(upload.scan_status).to eq("not_scanned")
      expect(upload.legibility_confirmed_at).to be_present

      downloaded = SignedFormUploadDownloadService.new(upload: upload).fetch_verified_bytes!
      expect(downloaded.bytes).to eq(bytes)
    end
  end

  it "rejects wrong file types, magic-byte mismatches, empty files, oversize files, missing legibility confirmation, and SSN in notes" do
    invalid_cases = [
      [ "PK\x03\x04fake-docx".b, "form.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", :file ],
      [ "PK\x03\x04fake-zip".b, "archive.zip", "application/zip", :file ],
      [ "<svg xmlns='http://www.w3.org/2000/svg'></svg>".b, "scan.svg", "image/svg+xml", :file ],
      [ "a,b\n1,2\n".b, "data.csv", "text/csv", :file ],
      [ "MZ\x90\x00binary".b, "payload.exe", "application/octet-stream", :file ],
      [ "".b, "empty.pdf", "application/pdf", :file ],
      [ valid_png_bytes, "disguised.pdf", "application/pdf", :file ]
    ]

    invalid_cases.each do |bytes, filename, mime, expected_field|
      file = uploaded_file(bytes, filename: filename, content_type: mime)
      expect do
        described_class.new(
          company: company,
          employee: employee,
          actor: admin,
          form_kind: "w4",
          file: file,
          received_on: "2026-01-21",
          legibility_confirmed: true,
          employee_w4_election_id: paper_election.id
        ).call!
      end.to raise_error(described_class::Error) { |err| expect(err.field).to eq(expected_field) }
    end

    # Oversize (> 10 MB) measured on actual read bytes
    oversize_bytes = "%PDF-1.4\n".b + ("A".b * (10.megabytes + 1))
    oversize_file = uploaded_file(oversize_bytes, filename: "huge.pdf", content_type: "application/pdf")
    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: oversize_file,
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id
      ).call!
    end.to raise_error(described_class::Error, /10 MB/)

    # Missing legibility confirmation
    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: uploaded_file(valid_pdf_bytes, filename: "w4.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: false,
        employee_w4_election_id: paper_election.id
      ).call!
    end.to raise_error(described_class::Error, /complete and legible/)

    # SSN in notes
    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: uploaded_file(valid_pdf_bytes, filename: "w4.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id,
        notes: "Worker 900-42-1111 signed"
      ).call!
    end.to raise_error(described_class::Error, /Social Security/)
  end

  it "rejects duplicate bytes for the same target and permits a clearer replacement scan while keeping the original" do
    first = described_class.new(
      company: company,
      employee: employee,
      actor: admin,
      form_kind: "w4",
      file: uploaded_file(valid_pdf_bytes, filename: "w4-blurry.pdf", content_type: "application/pdf"),
      received_on: "2026-01-21",
      legibility_confirmed: true,
      employee_w4_election_id: paper_election.id
    ).call!

    # Identical bytes for the same election are rejected as duplicate
    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: uploaded_file(valid_pdf_bytes, filename: "w4-duplicate.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id
      ).call!
    end.to raise_error(described_class::DuplicateUploadError)

    # Clearer scan with different bytes links via replaces_upload_id and preserves the original
    clearer_bytes = "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Clearer true >>\nendobj\n%%EOF\n".b
    second = described_class.new(
      company: company,
      employee: employee,
      actor: admin,
      form_kind: "w4",
      file: uploaded_file(clearer_bytes, filename: "w4-clear.pdf", content_type: "application/pdf"),
      received_on: "2026-01-21",
      legibility_confirmed: true,
      employee_w4_election_id: paper_election.id,
      replaces_upload_id: first.id
    ).call!

    expect(second.replaces_upload_id).to eq(first.id)
    expect(EmployeeSignedFormUpload.find(first.id)).to eq(first)
    expect(SignedFormUploadDownloadService.new(upload: first).fetch_verified_bytes!.bytes).to eq(valid_pdf_bytes)
    expect(SignedFormUploadDownloadService.new(upload: second).fetch_verified_bytes!.bytes).to eq(clearer_bytes)
  end

  it "refuses same-company wrong-worker targets and enforces private R2 no-overwrite and safe rollback cleanup" do
    other_election = other_employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 2, 1),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 20),
      received_on: Date.new(2026, 1, 21),
      receipt_method: "paper",
      source: "paper",
      reason: "Other worker W-4",
      created_by: admin
    )

    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: uploaded_file(valid_pdf_bytes, filename: "w4.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: other_election.id
      ).call!
    end.to raise_error(described_class::TargetNotFoundError)

    # Refuses public bucket configuration (R2_PUBLIC_URL set)
    saved_public_url = ENV["R2_PUBLIC_URL"]
    begin
      ENV["R2_PUBLIC_URL"] = "https://public.example.test"
      expect do
        R2StorageService.new.upload_immutable_private("signed_forms/test.pdf", valid_pdf_bytes, content_type: "application/pdf")
      end.to raise_error(R2StorageService::ConfigurationError, /private R2 bucket/)
    ensure
      ENV["R2_PUBLIC_URL"] = saved_public_url
    end

    # Never overwrites existing object key
    storage = R2StorageService.new
    key = "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf"
    expect(storage.upload_immutable_private(key, valid_pdf_bytes, content_type: "application/pdf")).to eq(key)
    expect do
      storage.upload_immutable_private(key, valid_pdf_bytes, content_type: "application/pdf")
    end.to raise_error(R2StorageService::ObjectAlreadyExistsError)
    storage.delete(key)

    # Failed DB transaction cleans up uncommitted object; if delete fails, enqueues PortalUploadCleanup
    storage_spy = R2StorageService.new
    captured_key = nil
    allow(storage_spy).to receive(:upload_immutable_private).and_wrap_original do |method, k, *args, **kwargs|
      captured_key = k
      method.call(k, *args, **kwargs)
    end
    allow(EmployeeSignedFormUpload).to receive(:create!).and_raise(ActiveRecord::StatementInvalid, "simulated db failure")

    expect do
      described_class.new(
        company: company,
        employee: employee,
        actor: admin,
        form_kind: "w4",
        file: uploaded_file(valid_pdf_bytes, filename: "rollback.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21",
        legibility_confirmed: true,
        employee_w4_election_id: paper_election.id,
        storage: storage_spy
      ).call!
    end.to raise_error(ActiveRecord::StatementInvalid, /simulated db failure/)

    expect(captured_key).to be_present
    expect(storage_spy.exists?(captured_key)).to be(false)

    # PortalUploadCleanupJob NEVER deletes a key referenced by a committed row
    allow(EmployeeSignedFormUpload).to receive(:create!).and_call_original
    committed = described_class.new(
      company: company,
      employee: employee,
      actor: admin,
      form_kind: "i9",
      file: uploaded_file(valid_pdf_bytes, filename: "i9-committed.pdf", content_type: "application/pdf"),
      received_on: "2026-01-21",
      legibility_confirmed: true,
      employee_i9_record_id: i9_record.id
    ).call!

    cleanup = PortalUploadCleanup.create!(company_id: company.id, file_key: committed.storage_key)
    PortalUploadCleanupJob.perform_now(cleanup.id)
    expect(cleanup.reload.completed_at).to be_present
    expect(R2StorageService.new.exists?(committed.storage_key)).to be(true)
  end

  it "detects tampered bytes on download and enforces scanner status blocks" do
    upload = described_class.new(
      company: company,
      employee: employee,
      actor: admin,
      form_kind: "w4",
      file: uploaded_file(valid_pdf_bytes, filename: "w4-verify.pdf", content_type: "application/pdf"),
      received_on: "2026-01-21",
      legibility_confirmed: true,
      employee_w4_election_id: paper_election.id
    ).call!

    # Tampered storage bytes fail SHA-256 verification
    tampered_storage = instance_double(R2StorageService)
    allow(tampered_storage).to receive(:download_with_limit).with(upload.storage_key, max_bytes: EmployeeSignedFormUpload::MAX_FILE_SIZE)
      .and_return("%PDF-1.4\nTAMPERED\n%%EOF\n".b)
    expect do
      SignedFormUploadDownloadService.new(upload: upload, storage: tampered_storage).fetch_verified_bytes!
    end.to raise_error(SignedFormUploadDownloadService::IntegrityError)

    # Scanner blocks infected/error/pending even though Noop allows not_scanned
    %w[infected error pending].each do |blocked_status|
      blocked_upload = EmployeeSignedFormUpload.new(scan_status: blocked_status)
      expect do
        SignedFormUploadDownloadService.new(upload: blocked_upload).fetch_verified_bytes!
      end.to raise_error(ClientDocumentScanner::Blocked)
    end
  end

  describe "scans of W-4s recorded before paper entry" do
    legacy_sources = %w[staff client_direct client_approved employee_creation].freeze
    refused_sources = %w[
      default_withholding legacy_profile quickbooks_history system_exempt_lapse
      agency_lock_in agency_release employee_esigned
    ].freeze

    def election_from(source, effective_on: Date.new(2026, 3, 1))
      unsigned = %w[agency_lock_in agency_release system_exempt_lapse default_withholding legacy_profile quickbooks_history].include?(source)
      attrs = {
        company: company, effective_on: effective_on, filing_status: "single", w4_form_version: 2026,
        source: source, reason: "Synthetic #{source} W-4", created_by: admin
      }
      attrs.merge!(w4_signed_on: effective_on - 10) unless unsigned
      if source == "employee_esigned"
        attrs.merge!(received_on: effective_on, receipt_method: "employee_esign",
          employee_w4_signature: e_signed_w4_evidence!(employee, signed_on: effective_on - 10))
      end
      if source.start_with?("agency_")
        attrs.merge!(agency_letter_evidence!(employee, source: source, effective_on: effective_on, recorded_by: admin))
      end
      employee.employee_w4_elections.create!(attrs)
    end

    def upload_for(election, bytes: valid_pdf_bytes)
      described_class.new(
        company: company, employee: employee, actor: admin, form_kind: "w4",
        file: uploaded_file(bytes, filename: "scan.pdf", content_type: "application/pdf"),
        received_on: "2026-01-21", legibility_confirmed: true, employee_w4_election_id: election.id
      ).call!
    end

    legacy_sources.each do |source|
      it "links a #{source} election and records that it predates paper entry, leaving the election untouched" do
        election = election_from(source)
        before = election.reload.attributes

        upload = upload_for(election)

        expect(upload.employee_w4_election_id).to eq(election.id)
        expect(upload.linked_to_legacy_source).to be(true)
        expect(election.reload.attributes).to eq(before)
      end
    end

    it "does not flag a scan of a paper election" do
      expect(upload_for(paper_election).linked_to_legacy_source).to be(false)
    end

    refused_sources.each do |source|
      it "refuses a #{source} election and writes nothing" do
        election = election_from(source)

        expect { upload_for(election) }
          .to raise_error(described_class::Error) { |error| expect(error.field).to eq(:employee_w4_election_id) }
        expect(EmployeeSignedFormUpload.where(employee_id: employee.id)).to be_empty
      end
    end

    it "keeps the flag false for a replacement scan of a paper election and true for a legacy one" do
      legacy = election_from("staff")
      first = upload_for(legacy)
      replacement = described_class.new(
        company: company, employee: employee, actor: admin, form_kind: "w4",
        file: uploaded_file(valid_png_bytes, filename: "clearer.png", content_type: "image/png"),
        received_on: "2026-01-21", legibility_confirmed: true, replaces_upload_id: first.id
      ).call!

      expect(replacement.employee_w4_election_id).to eq(legacy.id)
      expect(replacement.linked_to_legacy_source).to be(true)
    end

    it "requires a new W-4 upload to carry an explicit flag" do
      unflagged = EmployeeSignedFormUpload.new(
        company: company, employee: employee, uploaded_by: admin, form_kind: "w4", employee_w4_election: paper_election,
        received_on: Date.new(2026, 1, 21), legibility_confirmed_at: Time.current, original_filename: "w4.pdf",
        content_type: "application/pdf", byte_size: 10, sha256: Digest::SHA256.hexdigest("unflagged"),
        storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf", linked_to_legacy_source: nil
      )

      expect(unflagged).not_to be_valid
      expect(unflagged.errors[:linked_to_legacy_source]).to be_present
    end

    it "derives the flag from the election for a row saved without one" do
      legacy_row = EmployeeSignedFormUpload.new(form_kind: "w4", employee_w4_election: election_from("client_approved"))
      paper_row = EmployeeSignedFormUpload.new(form_kind: "w4", employee_w4_election: paper_election)
      stored_row = EmployeeSignedFormUpload.new(form_kind: "w4", employee_w4_election: paper_election, linked_to_legacy_source: true)

      expect(legacy_row.linked_to_legacy_source?).to be(true)
      expect(paper_row.linked_to_legacy_source?).to be(false)
      expect(stored_row.linked_to_legacy_source?).to be(true)
    end

    it "rejects a row whose flag disagrees with the linked election's source" do
      legacy = election_from("client_direct")
      mismatched = EmployeeSignedFormUpload.new(
        company: company, employee: employee, uploaded_by: admin, form_kind: "w4", employee_w4_election: legacy,
        received_on: Date.new(2026, 1, 21), legibility_confirmed_at: Time.current, original_filename: "w4.pdf",
        content_type: "application/pdf", byte_size: 10, sha256: Digest::SHA256.hexdigest("mismatch"),
        storage_key: "signed_forms/company_#{company.id}/w4/2026/01/#{SecureRandom.uuid}.pdf", linked_to_legacy_source: false
      )

      expect(mismatched).not_to be_valid
      expect(mismatched.errors[:linked_to_legacy_source]).to be_present
    end
  end
end
