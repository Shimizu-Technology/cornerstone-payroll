# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Upload scan enforcement" do
  include ActiveJob::TestHelper
  include UploadScanHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, organization: organization, company: company, role: "admin") }
  let(:employee) { create(:employee, company: company) }
  let(:statuses) { ClientDocument::SCAN_STATUSES }

  before { clear_enqueued_jobs }

  def signed_w9(scan_status: ClientDocumentScanner.adapter.initial_status)
    EmployeeSignedFormUpload.create!(
      company: company, employee: employee, uploaded_by: admin, form_kind: "w9",
      received_on: Date.current, legibility_confirmed_at: Time.current,
      original_filename: "w9.pdf", content_type: "application/pdf", byte_size: 24,
      sha256: Digest::SHA256.hexdigest(SecureRandom.hex), scan_status: scan_status,
      storage_key: "signed_forms/company_#{company.id}/w9/#{SecureRandom.uuid}.pdf"
    )
  end

  def expense_artifact(scan_status: ClientDocumentScanner.adapter.initial_status)
    vendor = ExpenseVendor.create!(organization: organization, name: "Pacific Vendor #{SecureRandom.hex(3)}")
    expense = Expense.create!(organization: organization, expense_vendor: vendor, category: "Fees",
      description: "Receipt", expense_on: Date.current, total_amount: 10, currency: "USD")
    expense.expense_artifacts.create!(organization: organization, storage_key: "expense-ledger/#{SecureRandom.uuid}.pdf",
      filename: "receipt.pdf", content_type: "application/pdf", byte_size: 10, sha256: "a" * 64, scan_status: scan_status)
  end

  def timecard(scan_status: ClientDocumentScanner.adapter.initial_status)
    Timecard.create!(company: company, image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg",
      image_hash: SecureRandom.hex(32), ocr_status: "pending", scan_status: scan_status)
  end

  def company_logo(key, scan_status:)
    { brand_logo_storage_key: key, brand_logo_content_type: "image/png", brand_logo_sha256: Digest::SHA256.hexdigest(key),
      brand_logo_byte_size: 10, brand_logo_scan_status: scan_status }
  end

  def invoice_logo(key, scan_status:)
    { logo_storage_key: key, logo_content_type: "image/png", logo_sha256: Digest::SHA256.hexdigest(key), logo_byte_size: 10,
      logo_scan_status: scan_status }
  end

  # The scan-status errors from the filing evidence, agency notice proof and
  # W-2c (or other amendment) external original validations.
  def filing_validation_errors(document)
    event = PayrollFilingEvent.new(company: company, evidence_document: document)
    record = PayrollFilingRecord.new(company: company, filing_kind: "amendment", external_original_document: document)
    notice = AgencyNoticeDocument.new(company: company, client_document: document)
    [ event, record, notice ].each(&:valid?)
    [
      event.errors[:evidence_document].grep(/safety scan status/),
      record.errors[:external_original_document].grep(/safety scan status/),
      notice.errors[:client_document].grep(/blocked scan status/)
    ]
  end

  def refused(message, &statement)
    expect { ApplicationRecord.transaction(requires_new: true, &statement) }.to raise_error(ActiveRecord::StatementInvalid, message)
  end

  def staff_uploads(status)
    session = create(:payroll_intake_session, company: company, status: "draft")
    batch = create(:historical_import_batch, company: company)
    chat = create(:invoice_chat_session, organization: organization, company: company)
    {
      expense: expense_artifact(scan_status: status),
      chat: create(:invoice_chat_message, invoice_chat_session: chat, image_urls: [ "invoice-assistant/a.png" ], scan_status: status),
      intake: session.documents.create!(document_type: "pdf", storage_reference: "payroll-intake/#{SecureRandom.uuid}.pdf",
        scan_status: status),
      source: HistoricalImportSourceFile.create!(historical_import_batch: batch, company: company, uploaded_by: admin,
        original_filename: "Payroll Details.xlsx", content_type: "application/vnd.ms-excel", byte_size: 10, sha256: "b" * 64,
        storage_key: "qbo/#{SecureRandom.uuid}.xlsx", report_type: "payroll_details", position: 0,
        verification_status: "verified", verified_at: Time.current, scan_status: status),
      timecard: timecard(scan_status: status)
    }
  end

  describe "with enforcement off (the default)" do
    it "is off unless UPLOAD_SCAN_ENFORCEMENT turns it on" do
      expect(ClientDocumentScanner.enforcing?).to be(false)
      expect(ClientDocumentScanner.adapter).to be_a(ClientDocumentScanner::Noop)
    end

    it "keeps today's gates: only pending, infected and error files are held back" do
      expect(statuses.select { |status| ClientDocumentScanner.usable_status?(status) }).to eq(%w[not_scanned clean])
      docs = statuses.index_with { |status| create(:client_document, company: company, scan_status: status) }
      expect(ClientDocument.attachable).to contain_exactly(docs["not_scanned"], docs["clean"])
      expect { ClientDocumentScanner.ensure_allowed!(docs["not_scanned"], purpose: :download) }.not_to raise_error
      expect { ClientDocumentScanner.ensure_allowed!(docs["pending"], purpose: :download) }.to raise_error(ClientDocumentScanner::Blocked)
    end

    it "accepts a not_scanned file as filing evidence, agency notice proof or a W-2c original, as today" do
      unscanned = create(:client_document, company: company, scan_status: "not_scanned")
      expect(filing_validation_errors(unscanned)).to all(be_empty)
      blocked = create(:client_document, company: company, scan_status: "pending")
      expect(filing_validation_errors(blocked)).to all(be_present)
    end

    it "records signed forms and staff uploads not_scanned, creates no scan state and queues no scan" do
      upload = signed_w9
      uploads = staff_uploads(ClientDocumentScanner.adapter.initial_status)
      company.update!(company_logo("tenant-brand/logo.png", scan_status: ClientDocumentScanner.adapter.initial_status))
      company.update!(company_logo("tenant-brand/replacement.png", scan_status: ClientDocumentScanner.adapter.initial_status))

      expect(upload.scan_state).to be_nil
      expect(upload.upload_scan_status).to eq("not_scanned")
      expect { upload.ensure_usable_for!(:download) }.not_to raise_error
      expect(uploads.values.map(&:upload_scan_status).uniq).to eq([ "not_scanned" ])
      expect(uploads.values).to all(be_upload_scan_usable)
      expect(company.reload.brand_logo_scan_status).to eq("not_scanned")
      expect(EmployeeSignedFormUploadScan.count).to eq(0)
      expect(enqueued_jobs.map { |job| job[:job] }).not_to include(ScanUploadJob, ScanClientDocumentJob)
    end
  end

  describe "with enforcement on" do
    let!(:scanner) { enforce_upload_scans! }

    it "lets every gate and list accept only clean files" do
      expect(statuses.select { |status| ClientDocumentScanner.usable_status?(status) }).to eq(%w[clean])
      docs = statuses.index_with { |status| create(:client_document, company: company, scan_status: status) }
      expect(ClientDocument.attachable).to contain_exactly(docs["clean"])
      expect(ClientDocumentScanner.usable(ClientDocument.all)).to contain_exactly(docs["clean"])
      (statuses - [ "clean" ]).each do |status|
        expect { docs[status].ensure_usable_for!(:download) }.to raise_error(ClientDocumentScanner::Blocked)
      end
      expect { docs["clean"].ensure_usable_for!(:download) }.not_to raise_error
    end

    it "refuses an unscanned file as filing evidence, agency notice proof or a W-2c original" do
      (statuses - [ "clean" ]).each do |status|
        document = create(:client_document, company: company, scan_status: status)
        expect(filing_validation_errors(document)).to all(be_present), "expected #{status} to be refused"
      end
      clean = create(:client_document, company: company, scan_status: "clean")
      expect(filing_validation_errors(clean)).to all(be_empty)
    end

    {
      "clean" => [ "clean", false ],
      "infected" => [ "infected", true ],
      "error" => [ Timeout::Error.new("scanner timed out"), true ]
    }.each do |label, (result, blocked)|
      it "records a #{label} result for a signed form scan without touching the append-only upload row" do
        upload = signed_w9
        expect(upload.read_attribute(:scan_status)).to eq("pending")
        expect(upload.scan_state.scan_status).to eq("pending")
        expect(enqueued_jobs).to include(hash_including(job: ScanUploadJob, args: [ "EmployeeSignedFormUpload", upload.id ]))
        expect { upload.ensure_usable_for!(:download) }.to raise_error(ClientDocumentScanner::Blocked)
        before = upload.reload.attributes

        scanner.result = result
        if result.is_a?(Exception)
          expect { ScanUploadJob.perform_now("EmployeeSignedFormUpload", upload.id) }.to raise_error(Timeout::Error)
        else
          ScanUploadJob.perform_now("EmployeeSignedFormUpload", upload.id)
        end

        upload.reload
        expect(upload.attributes).to eq(before)
        expect(upload.upload_scan_status).to eq(label)
        expect(scanner.scanned_keys).to eq([ upload.storage_key ])
        audit = AuditLog.find_by!(action: "signed_form_upload#scan_result", record_id: upload.id)
        expect(audit.metadata).to include("from" => "pending", "to" => label, "form_kind" => "w9")
        if blocked
          expect { upload.ensure_usable_for!(:download) }.to raise_error(ClientDocumentScanner::Blocked)
        else
          expect { upload.ensure_usable_for!(:download) }.not_to raise_error
        end
      end
    end

    it "keeps the first recorded signed form result when a duplicate scan finishes later" do
      upload = signed_w9
      racing = double(initial_status: "pending")
      allow(racing).to receive(:scan) do |document:, **|
        EmployeeSignedFormUploadScan.where(employee_signed_form_upload_id: document.id).update_all(scan_status: "clean")
        "error"
      end
      allow(ClientDocumentScanner).to receive(:adapter).and_return(racing)

      expect(ClientDocumentScanner.scan!(upload)).to be(false)
      expect(upload.upload_scan_status).to eq("clean")
      expect(AuditLog.where(action: "signed_form_upload#scan_result", record_id: upload.id)).to be_empty
    end

    it "guards signed form scan state in the database" do
      upload = signed_w9
      state = upload.scan_state
      scans = EmployeeSignedFormUploadScan.where(id: state.id)

      other = signed_w9

      expect { refused(/must be retained/) { scans.delete_all } }.not_to change(EmployeeSignedFormUploadScan, :count)
      refused(/Only the scan status/) { scans.update_all(employee_signed_form_upload_id: other.id) }
      refused(/cannot return to not scanned/) { scans.update_all(scan_status: "not_scanned") }
      scans.update_all(scan_status: "infected")
      refused(/stays infected/) { scans.update_all(scan_status: "clean") }
      refused(/append-only/) { EmployeeSignedFormUpload.where(id: upload.id).update_all(scan_status: "clean") }
      expect(state.reload.scan_status).to eq("infected")
      expect(state.employee_signed_form_upload_id).to eq(upload.id)
      expect(state.destroy).to be(false)
    end

    it "tracks and scans each staff upload path" do
      uploads = staff_uploads(ClientDocumentScanner.adapter.initial_status)
      uploads.each_value do |upload|
        expect(upload.upload_scan_status).to eq("pending")
        expect(upload).not_to be_upload_scan_usable
        expect(enqueued_jobs).to include(hash_including(job: ScanUploadJob, args: [ upload.class.name, upload.id ]))
      end

      uploads.each_value { |upload| ScanUploadJob.perform_now(upload.class.name, upload.id) }
      expect(uploads.values.map { |upload| upload.reload.upload_scan_status }.uniq).to eq([ "clean" ])
      expect(scanner.scanned_keys).to include("invoice-assistant/a.png", "timecards/#{uploads[:timecard].image_url}",
        uploads[:source].storage_key)
    end

    it "scans timecard images where R2 stores them, including legacy URL and staging references" do
      scanner.require_stored = true
      key = "#{company.id}/#{SecureRandom.uuid}/original.jpg"
      stored = Tempfile.create([ "timecard", ".jpg" ]) do |file|
        file.write("timecard image")
        file.flush
        production = TimecardOcr::StorageService.upload(file.path, key, content_type: "image/jpeg")
        # Shared staging credentials write under staging/ and keep that prefix in the reference.
        allow(StagingStoragePolicy).to receive_messages(shared?: true, write_prefix: "staging/")
        [ production, TimecardOcr::StorageService.upload(file.path, key, content_type: "image/jpeg") ]
      end
      expect(stored).to eq([ key, "staging/timecards/#{key}" ])

      {
        stored.first => "timecards/#{key}",
        "r2://cornerstone/timecards/#{key}" => "timecards/#{key}",
        "https://files.example.test/timecards/#{key}" => "timecards/#{key}",
        stored.last => "staging/timecards/#{key}"
      }.each do |reference, object_key|
        card = Timecard.create!(company: company, image_url: reference, image_hash: SecureRandom.hex(32),
          ocr_status: "pending", scan_status: ClientDocumentScanner.adapter.initial_status)
        expect(card.scan_storage_keys).to eq([ object_key ])
        ScanUploadJob.perform_now("Timecard", card.id)
        expect(card.reload.upload_scan_status).to eq("clean")
      end

      missing = timecard
      expect { ScanUploadJob.perform_now("Timecard", missing.id) }.to raise_error(ArgumentError, /No stored object/)
      expect(missing.reload.upload_scan_status).to eq("error")
    ensure
      R2StorageService.new.then do |storage|
        [ "timecards/#{key}", "staging/timecards/#{key}" ].each { |object_key| storage.delete(object_key) if storage.exists?(object_key) }
      end
    end

    it "tracks logos and drops a result for a logo replaced during its scan" do
      profile = create(:invoice_billing_profile, organization: organization)
      profile.update!(invoice_logo("invoice-brand/first.png", scan_status: ClientDocumentScanner.adapter.initial_status))
      company.update!(company_logo("tenant-brand/first.png", scan_status: "pending"))
      expect(enqueued_jobs).to include(hash_including(job: ScanUploadJob, args: [ "InvoiceBillingProfile", profile.id ]),
        hash_including(job: ScanUploadJob, args: [ "Company", company.id ]))

      scanned = Company.find(company.id)
      company.update!(company_logo("tenant-brand/second.png", scan_status: "pending"))
      expect(ClientDocumentScanner.scan!(scanned)).to be(false)
      expect(company.reload.brand_logo_scan_status).to eq("pending")

      ScanUploadJob.perform_now("Company", company.id)
      ScanUploadJob.perform_now("InvoiceBillingProfile", profile.id)
      expect(company.reload.brand_logo_scan_status).to eq("clean")
      expect(profile.reload.logo_scan_status).to eq("clean")
      expect(scanner.scanned_keys).to include("tenant-brand/second.png", "invoice-brand/first.png")
    end

    it "queues a scan for a logo replaced while the previous one is still pending" do
      company.update!(company_logo("tenant-brand/first.png", scan_status: "pending"))
      profile = create(:invoice_billing_profile, organization: organization)
      profile.update!(invoice_logo("invoice-brand/first.png", scan_status: "pending"))
      clear_enqueued_jobs

      company.update!(company_logo("tenant-brand/second.png", scan_status: "pending"))
      profile.update!(invoice_logo("invoice-brand/second.png", scan_status: "pending"))
      jobs = enqueued_jobs.select { |job| job[:job] == ScanUploadJob }.map { |job| job[:args] }
      expect(jobs).to contain_exactly([ "Company", company.id ], [ "InvoiceBillingProfile", profile.id ])

      clear_enqueued_jobs
      company.update!(name: "Renamed #{SecureRandom.hex(3)}")
      expect(enqueued_jobs).to be_empty
    end

    it "refuses a scan status outside the known set" do
      upload = timecard
      upload.scan_status = "unknown"
      expect(upload).not_to be_valid
      expect(upload.errors[:scan_status]).to be_present
    end

    it "refuses an unknown upload type" do
      expect { ScanUploadJob.perform_now("User", admin.id) }.to raise_error(ArgumentError, "Unknown scanned upload type")
    end
  end

  describe ClientDocumentScanRecoveryJob do
    it "re-queues stale signed form and staff upload scans" do
      enforce_upload_scans!
      upload = signed_w9
      artifact = expense_artifact
      fresh = timecard
      company.update!(company_logo("tenant-brand/logo.png", scan_status: "pending"))
      EmployeeSignedFormUploadScan.where(id: upload.scan_state.id).update_all(updated_at: 1.hour.ago)
      ExpenseArtifact.where(id: artifact.id).update_all(updated_at: 1.hour.ago)
      Company.where(id: company.id).update_all(updated_at: 1.hour.ago)
      clear_enqueued_jobs

      described_class.perform_now

      args = enqueued_jobs.select { |job| job[:job] == ScanUploadJob }.map { |job| job[:args] }
      expect(args).to contain_exactly([ "EmployeeSignedFormUpload", upload.id ], [ "ExpenseArtifact", artifact.id ], [ "Company", company.id ])
      expect(args).not_to include([ "Timecard", fresh.id ])
      clear_enqueued_jobs
      described_class.perform_now
      expect(enqueued_jobs).to be_empty
    end

    it "does nothing with the no-op scanner" do
      artifact = expense_artifact(scan_status: "pending")
      ExpenseArtifact.where(id: artifact.id).update_all(updated_at: 1.hour.ago)
      clear_enqueued_jobs
      expect { described_class.perform_now }.not_to have_enqueued_job(ScanUploadJob)
    end
  end
end
