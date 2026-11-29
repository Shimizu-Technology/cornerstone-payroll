# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocumentUploadService do
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, role: "client") }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
  end

  it "cleans up uploaded storage objects when document creation fails after upload" do
    upload = Rack::Test::UploadedFile.new(fixture_path, "text/plain")
    service = described_class.new(
      company_id: company.id,
      current_user: user,
      params: {
        file: upload,
        category: "invalid_category"
      }
    )
    storage_key = "client_documents/company_#{company.id}/failed-upload.txt"
    allow(service).to receive(:build_file_key).and_return(storage_key)

    expect { service.upload! }.to raise_error(ActiveRecord::RecordInvalid)
    expect(R2StorageService.new.download(storage_key)).to be_nil
  end

  it "uploads before taking the company lock for a readiness attachment" do
    employee = create(:employee, company: company)
    requirement = create(:employee_document_requirement, company: company, employee: employee)
    upload = Rack::Test::UploadedFile.new(fixture_path, "text/plain")
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    expect(storage).to receive(:upload).ordered
    expect(Company).to receive(:lock).ordered.and_call_original

    result = described_class.new(
      company_id: company.id,
      current_user: user,
      params: {
        file: upload,
        employee_id: employee.id,
        requirement_id: requirement.id,
        category: "employee_onboarding"
      }
    ).upload!

    expect(result.document_requirement.reload).to have_attributes(status: "received")
  end

  it "deletes an uploaded object if the readiness item changes before attachment" do
    employee = create(:employee, company: company)
    requirement = create(:employee_document_requirement, company: company, employee: employee)
    upload = Rack::Test::UploadedFile.new(fixture_path, "text/plain")
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload) { requirement.destroy! }
    expect(storage).to receive(:delete).once

    service = described_class.new(
      company_id: company.id,
      current_user: user,
      params: {
        file: upload,
        employee_id: employee.id,
        requirement_id: requirement.id,
        category: "employee_onboarding"
      }
    )

    expect { service.upload! }.to raise_error(ActiveRecord::RecordNotFound, "Document requirement not found")
    expect(ClientDocument.where(employee: employee)).to be_empty
  end

  it "discards the uploaded object when the readiness item is waived before attachment" do
    employee = create(:employee, company: company)
    requirement = create(:employee_document_requirement, company: company, employee: employee)
    reviewer = create(:user, company: company, role: "admin")
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload) do
      requirement.update!(status: "waived", reviewed_by: reviewer, reviewed_at: Time.current, review_note: "Synthetic waiver")
    end
    expect(storage).to receive(:delete).once

    service = described_class.new(company_id: company.id, current_user: user, params: {
      file: Rack::Test::UploadedFile.new(fixture_path, "text/plain"),
      employee_id: employee.id,
      requirement_id: requirement.id
    })

    expect { service.upload! }.to raise_error(described_class::RequirementAlreadyReviewed)
    expect(requirement.reload).to have_attributes(status: "waived", reviewed_by: reviewer, review_note: "Synthetic waiver")
    expect(ClientDocument.where(employee: employee)).to be_empty
  end

  it "replays a successful attachment retry after review without changing readiness" do
    employee = create(:employee, company: company)
    requirement = create(:employee_document_requirement, company: company, employee: employee)
    reviewer = create(:user, company: company, role: "admin")
    attachment = -> do
      described_class.new(company_id: company.id, current_user: user, params: {
        file: Rack::Test::UploadedFile.new(fixture_path, "text/plain"),
        employee_id: employee.id,
        requirement_id: requirement.id,
        upload_key: "synthetic-evidence"
      }).upload!
    end

    original = attachment.call
    requirement.reload.update!(status: "verified", reviewed_by: reviewer, reviewed_at: Time.current, review_note: "Synthetic review")

    expect(attachment.call).to have_attributes(replayed: true, documents: original.documents)
    expect(requirement.reload).to have_attributes(status: "verified", reviewed_by: reviewer, review_note: "Synthetic review")
    expect(requirement.events.count).to eq(1)
  end

  it "retains committed pending uploads when the scan queue is unavailable" do
    allow(ClientDocumentScanner).to receive(:adapter).and_return(double(initial_status: "pending", scan: "clean", allowed?: true))
    allow(ScanClientDocumentJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "queue unavailable")
    upload = Rack::Test::UploadedFile.new(fixture_path, "text/plain")
    result = described_class.new(company_id: company.id, current_user: user, params: { file: upload }).upload!
    document = result.documents.sole
    expect(document.reload.scan_status).to eq("pending")
    expect(R2StorageService.new.download(document.file_key)).to eq(File.binread(fixture_path))
    allow(ScanClientDocumentJob).to receive(:perform_later).and_call_original
    document.update!(updated_at: 16.minutes.ago)
    expect { ClientDocumentScanRecoveryJob.perform_now }.to have_enqueued_job(ScanClientDocumentJob).with(document.id)
    ScanClientDocumentJob.perform_now(document.id)
    expect(document.reload.scan_status).to eq("clean")
    expect { document.ensure_usable_for!(:download) }.not_to raise_error
    expect(R2StorageService.new.download(document.file_key)).to eq(File.binread(fixture_path))
  end
end
