# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::ClientDocuments", type: :request do
  let!(:company) { create(:company, name: "Admin Docs Co") }
  let!(:admin_user) { create(:user, company: company, role: "admin", email: "admin-docs@example.com") }
  let(:actor) { admin_user }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }
  let(:upload) { Rack::Test::UploadedFile.new(fixture_path, "text/plain") }
  let!(:document) do
    create(:client_document,
      company: company,
      uploaded_by: admin_user,
      title: "Admin Review Doc",
      file_name: "admin-review.txt",
      file_key: "client_documents/company_#{company.id}/2026/04/admin-review.txt",
      preview_file_key: "client_documents/company_#{company.id}/previews/admin-review-preview.pdf",
      preview_status: "ready",
      preview_content_type: "application/pdf",
      preview_generated_at: Time.current)
  end

  before do
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user_id).and_return(actor.id)
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_company_id).and_return(company.id)

    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    storage = R2StorageService.new
    storage.upload(document.file_key, "admin review document", content_type: "text/plain")
    storage.upload(document.preview_file_key, "%PDF-1.4\npreview", content_type: "application/pdf")
  end

  it "serves an existing preview and defers on-demand generation during maintenance" do
    allow(WriteMaintenance).to receive(:enabled?).and_return(true)
    expect(ClientDocumentPreviewGenerator).not_to receive(:new)
    path = "/api/v1/admin/client_documents/#{document.id}/preview"

    get path
    expect(response).to have_http_status(:ok)
    expect(response.body).to start_with("%PDF")

    document.update!(preview_status: "pending", preview_file_key: nil)
    expect { get path }.not_to change { document.reload.attributes }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "write_maintenance", "error" => /Download the original/)
  end

  it "lists one sender's files at a time and counts both sides" do
    from_client = create(:client_document, company: company, uploaded_by: create(:user, company: company, role: "client"),
      shared_by_staff: false, title: "From the client")
    document.update!(shared_by_staff: true)

    get "/api/v1/admin/client_documents", params: { sent_by: "client" }
    expect(response.parsed_body.fetch("data").pluck("id")).to eq([ from_client.id ])
    expect(response.parsed_body.fetch("meta")).to include("from_client_count" => 1, "from_firm_count" => 1, "total_count" => 1)

    get "/api/v1/admin/client_documents", params: { sent_by: "firm" }
    expect(response.parsed_body.fetch("data").pluck("id")).to eq([ document.id ])

    # Anything else keeps the whole list, as before.
    get "/api/v1/admin/client_documents"
    expect(response.parsed_body.fetch("data").pluck("id")).to contain_exactly(from_client.id, document.id)
  end

  it "allows staff to upload a document for client portal sharing" do
    expect do
      post "/api/v1/admin/client_documents",
        params: {
          title: "Payroll packet",
          category: "payroll_source",
          notes: "Shared by accounting",
          visible_to_client: "true",
          file: upload
        }
    end.to change(ClientDocument, :count).by(1)

    expect(response).to have_http_status(:created)
    created = ClientDocument.order(:created_at).last
    expect(created.shared_by_staff).to be(true)
    expect(created.visible_to_client).to be(true)
    expect(created.uploaded_by).to eq(admin_user)
    expect(AuditLog.where(action: "admin_client_documents#create", record_id: created.id)).to exist
  end

  %w[admin accountant].each do |role|
    context "as a staff #{role}" do
      let(:actor) { create(:user, company: company, role: role) }
      let(:employee) { create(:employee, company: company) }
      let(:evidence) { create(:client_document, company: company, employee: employee, uploaded_by: admin_user) }

      before { create(:company_assignment, user: actor, company: company) }

      %w[verified waived].each do |status|
        it "refuses an attachment to a #{status} requirement and preserves its review" do
          requirement = create(:employee_document_requirement, company: company, employee: employee, status: status,
            client_document: (evidence if status == "verified"), reviewed_by: admin_user, reviewed_at: Time.current,
            review_note: "Synthetic review evidence")

          expect do
            post "/api/v1/admin/client_documents", params: { employee_id: employee.id, requirement_id: requirement.id, file: upload }
          end.not_to change { [ ClientDocument.count, requirement.reload.attributes, requirement.events.count ] }

          expect(response).to have_http_status(:conflict), response.body
        end
      end
    end
  end

  context "as a client manager" do
    let(:actor) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "manager") }

    it "denies reads and writes to the staff document collection" do
      get "/api/v1/admin/client_documents"
      expect(response).to have_http_status(:forbidden)

      expect do
        post "/api/v1/admin/client_documents", params: { file: upload }
      end.not_to change(ClientDocument, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "keeps storage intact if the database destroy fails" do
    storage = R2StorageService.new
    expect(storage.download(document.file_key)).to be_present
    expect(storage.download(document.preview_file_key)).to be_present

    allow_any_instance_of(ClientDocument).to receive(:destroy!)
      .and_raise(ActiveRecord::RecordNotDestroyed.new("fail destroy", document))

    expect do
      delete "/api/v1/admin/client_documents/#{document.id}"
    end.to raise_error(ActiveRecord::RecordNotDestroyed)

    expect(ClientDocument.exists?(document.id)).to be(true)
    expect(storage.download(document.file_key)).to be_present
    expect(storage.download(document.preview_file_key)).to be_present
  end

  it "retains a document and both storage objects while it is actively linked to readiness" do
    employee = create(:employee, company: company)
    document.update!(employee: employee)
    requirement = create(
      :employee_document_requirement,
      company: company,
      employee: employee,
      client_document: document,
      status: "received",
      received_at: Time.current
    )

    expect do
      delete "/api/v1/admin/client_documents/#{document.id}"
    end.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("message")).to include("archived")
    expect(requirement.reload.client_document).to eq(document)
    expect_readiness_storage_to_exist(document)
  end

  it "retains a document and both storage objects when only readiness history links it" do
    employee = create(:employee, company: company)
    document.update!(employee: employee)
    requirement = create(:employee_document_requirement, company: company, employee: employee)
    event = requirement.events.create!(
      company: company,
      employee: employee,
      client_document: document,
      document_title: document.title,
      actor: admin_user,
      event_type: "document_received",
      from_status: "missing",
      to_status: "received"
    )

    expect do
      delete "/api/v1/admin/client_documents/#{document.id}"
    end.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("message")).to include("archived")
    expect(event.reload.client_document).to eq(document)
    expect_readiness_storage_to_exist(document)
  end

  it "returns 422 and prevents archiving an unflagged legacy document linked to a filing event" do
    filing = PayrollFilingRecord.create!(
      company: company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 2,
      status: "submitted",
      submitted_at: Time.current,
      confirmation_number: "W1-123",
      source_fingerprint: "d" * 64
    )
    PayrollFilingEvent.create!(
      payroll_filing_record: filing,
      company: company,
      recorded_by: admin_user,
      evidence_document: document,
      event_type: "submitted",
      to_status: "submitted",
      occurred_at: Time.current,
      reference_number: "W1-123",
      preparer_name: admin_user.name,
      source_fingerprint: "d" * 64,
      idempotency_key: SecureRandom.uuid
    )

    expect(document.reload.evidence_retained?).to be(false)
    expect { delete "/api/v1/admin/client_documents/#{document.id}" }.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to eq("error" => "This file is retained compliance evidence and cannot be archived or deleted.")
    expect(document.reload.archived_at).to be_nil
    expect(R2StorageService.new.download(document.file_key)).to be_present
  end

  it "returns 422 and preserves both the row and storage when deleting evidence_retained compliance files" do
    document.retain_as_evidence!

    expect { delete "/api/v1/admin/client_documents/#{document.id}" }.not_to change(ClientDocument, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to eq("error" => "This file is retained compliance evidence and cannot be archived or deleted.")
    expect(document.reload.archived_at).to be_nil
    expect(document.evidence_retained?).to be(true)
    expect_readiness_storage_to_exist(document)
  end

  context "with files a payroll was built from" do
    let(:client) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "manager", email: "sender@example.com") }

    def send_with_files(import_status:)
      run = create(:pay_period, company: company)
      period = PayrollSubmissionPeriod.create!(company: company, pay_period: run, start_date: run.start_date, end_date: run.end_date, source: "pay_period")
      submission = period.submissions.create!(company: company, revision: 1, submitted_by: client, submitted_at: Time.current,
        content_fingerprint: "c", request_fingerprint: "r")
      submission.submission_documents.create!(company: company, client_document: document, role: "revel_payroll", sha256: "a" * 64,
        file_name_snapshot: "hours.pdf", file_size_snapshot: 1)
      selection = PayrollImportRecord.create!(pay_period: run, status: import_status)
      PayrollSubmissionImport.create!(payroll_import: selection, payroll_submission: submission, current_submission: submission,
        selected_by: admin_user, source_route: "portal")
    end

    def used_in_payroll
      get "/api/v1/admin/client_documents"
      response.parsed_body.fetch("data").find { |row| row["id"] == document.id }.fetch("used_in_payroll")
    end

    it "refuses to delete or archive them and says why" do
      %w[applied partially_applied].each do |status|
        PayrollSubmissionImport.delete_all
        PayrollSubmissionDocument.delete_all
        PayrollSubmission.delete_all
        PayrollSubmissionPeriod.delete_all
        send_with_files(import_status: status)
        expect(used_in_payroll).to be(true)

        expect { delete "/api/v1/admin/client_documents/#{document.id}" }.not_to change(ClientDocument, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to eq("error" => "A payroll was built from this file, so it can't be deleted.")
        expect(document.reload.archived_at).to be_nil
      end
    end

    it "refuses the client who sent them too" do
      document.update!(uploaded_by: client, visible_to_client: true)
      send_with_files(import_status: "applied")
      stub_portal_user(Api::V1::Client::DocumentsController, client, company)

      expect { delete "/api/v1/client/documents/#{document.id}" }.not_to change(ClientDocument, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("A payroll was built from this file")
      expect(document.reload.archived_at).to be_nil
    end

    it "still archives files that were only looked at" do
      send_with_files(import_status: "previewed")
      expect(used_in_payroll).to be(false)

      delete "/api/v1/admin/client_documents/#{document.id}"
      expect(response).to have_http_status(:ok)
      expect(document.reload.archived_at).to be_present
    end

    it "tells nobody else about them: another company, a view-only client or an employee" do
      send_with_files(import_status: "applied")
      other_company = create(:company, organization: company.organization)
      allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_company_id).and_return(other_company.id)
      get "/api/v1/admin/client_documents"
      expect(response.parsed_body.to_s).not_to include("used_in_payroll")
      delete "/api/v1/admin/client_documents/#{document.id}"
      expect(response.status).to be_in([ 403, 404 ])

      allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_company_id).and_return(company.id)
      viewer = create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer", email: "viewer@example.com")
      worker = create(:user, company: company, role: "employee", email: "worker@example.com")
      [ viewer, worker ].each do |user|
        allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user).and_return(user)
        allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user_id).and_return(user.id)
        get "/api/v1/admin/client_documents"
        expect(response).to have_http_status(:forbidden)
        delete "/api/v1/admin/client_documents/#{document.id}"
        expect(response).to have_http_status(:forbidden)
      end
      expect(document.reload.archived_at).to be_nil
    end
  end

  it "writes an audit log only after a successful delete" do
    destroy_audit_count = AuditLog.where(action: "admin_client_documents#destroy", record_id: document.id).count

    expect do
      delete "/api/v1/admin/client_documents/#{document.id}"
    end.to change(ClientDocument, :count).by(-1)

    expect(response).to have_http_status(:no_content)
    expect(
      AuditLog.where(action: "admin_client_documents#destroy", record_id: document.id).count
    ).to eq(destroy_audit_count + 1)
  end

  it "does not write a destroy audit log if the database delete fails" do
    destroy_audit_count = AuditLog.where(action: "admin_client_documents#destroy", record_id: document.id).count

    allow_any_instance_of(ClientDocument).to receive(:destroy!)
      .and_raise(ActiveRecord::RecordNotDestroyed.new("fail destroy", document))

    expect do
      delete "/api/v1/admin/client_documents/#{document.id}"
    end.to raise_error(ActiveRecord::RecordNotDestroyed)

    expect(
      AuditLog.where(action: "admin_client_documents#destroy", record_id: document.id).count
    ).to eq(destroy_audit_count)
  end

  it "returns 409 organization_changed with zero persisted document or audit rows when company transfers before upload lock" do
    destination_org = create(:organization)
    expect(ClientDocumentUploadService).not_to receive(:new)
    allow(AuditedClientDocumentUpload).to receive(:call).and_wrap_original do |original, **kwargs, &block|
      Company.where(id: company.id).update_all(organization_id: destination_org.id)
      original.call(**kwargs, &block)
    end

    expect do
      post "/api/v1/admin/client_documents",
        params: {
          title: "Transferred company packet",
          category: "payroll_source",
          visible_to_client: "true",
          file: upload
        }
    end.not_to change {
      [
        ClientDocument.count,
        AuditLog.where(company_id: company.id).count,
        AuditLog.where.not(action: %w[authentication#signed_in portal_access#failed]).count
      ]
    }

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("code")).to eq("organization_changed")
  end

  def expect_readiness_storage_to_exist(retained_document)
    storage = R2StorageService.new
    expect(storage.download(retained_document.file_key)).to be_present
    expect(storage.download(retained_document.preview_file_key)).to be_present
  end
end
