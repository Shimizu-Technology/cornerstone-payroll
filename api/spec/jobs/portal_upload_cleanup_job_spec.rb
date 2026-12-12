# frozen_string_literal: true

require "rails_helper"

RSpec.describe PortalUploadCleanupJob, type: :job do
  it "reaches a newer cleanup when more than a batch of older ones keep failing" do
    company = create(:company)
    stuck = Array.new(100) { |i| PortalUploadCleanup.create!(company_id: company.id, file_key: "stuck-#{i}", attempts: 5) }
    newer = PortalUploadCleanup.create!(company_id: company.id, file_key: "newer")
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:delete).and_raise(R2StorageService::UploadError, "outage")
    allow(storage).to receive(:delete).with("newer").and_return(nil)

    described_class.perform_now

    expect(newer.reload.completed_at).to be_present
    expect(stuck.map { |cleanup| cleanup.reload.attempts }.count(6)).to eq(99)
  end

  it "keeps the PDF a committed wage determination refers to (CP-0.4)" do
    company = create(:company)
    actor = create(:user, company: company)
    project = CertifiedPayrollProject.create!(company: company, code: "P", name: "P", contractor_role: "prime", created_by: actor)
    layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: actor)
    key = "certified_payroll/company_#{company.id}/wage_determinations/2026/12/kept.pdf"
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU1", modification_number: "0",
      wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), created_by: actor, source_document_storage_key: key, source_document_filename: "wd.pdf",
      source_document_content_type: "application/pdf", source_document_byte_size: 10, source_document_sha256: "a" * 64,
      source_document_uploaded_at: Time.current, source_document_uploaded_by: actor)
    cleanup = PortalUploadCleanup.create!(company_id: company.id, file_key: key)
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    expect(storage).not_to receive(:delete)

    described_class.perform_now

    expect(cleanup.reload.completed_at).to be_present
  end

  it "keeps a wage determination PDF that was replaced, since its upload is still in the audit trail" do
    company = create(:company)
    key = "certified_payroll/company_#{company.id}/wage_determinations/2026/12/replaced.pdf"
    AuditLog.record!(user: create(:user, company: company), company_id: company.id, organization_id: company.organization_id,
      action: "certified_payroll_wage_determination#attach_document", record_type: "CertifiedPayrollWageDetermination", record_id: 1,
      event_category: "compliance", metadata: { storage_key: key })
    cleanup = PortalUploadCleanup.create!(company_id: company.id, file_key: key)
    storage = instance_double(R2StorageService)
    allow(R2StorageService).to receive(:new).and_return(storage)
    expect(storage).not_to receive(:delete)

    described_class.perform_now

    expect(cleanup.reload.completed_at).to be_present
  end
end
