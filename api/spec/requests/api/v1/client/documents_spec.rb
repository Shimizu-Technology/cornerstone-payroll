# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Client::Documents", type: :request do
  let!(:company) { create(:company, name: "Docs Co") }
  let!(:department) { create(:department, company: company) }
  let!(:client_user) { create(:user, company: company, role: "client", email: "docs-client@example.com") }
  let!(:other_client_user) { create(:user, company: company, role: "client", email: "other-docs-client@example.com") }
  let!(:employee) { create(:employee, company: company, department: department, first_name: "Ava", last_name: "Cruz") }
  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }
  let(:upload) { Rack::Test::UploadedFile.new(fixture_path, "text/plain") }

  before do
    CompanyAssignment.create!(user: client_user, company: company)
    CompanyAssignment.create!(user: other_client_user, company: company)
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_user).and_return(client_user)
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_user_id).and_return(client_user.id)
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_company_id).and_return(company.id)
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
  end

  describe "document upload lifecycle" do
    it "creates, lists, downloads, and deletes a client document" do
      expect do
        post "/api/v1/client/documents",
          params: {
            title: "I-9 Packet",
            category: "employee_onboarding",
            employee_id: employee.id,
            notes: "Signed onboarding docs",
            file: upload
          }
      end.to change(ClientDocument, :count).by(1)

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("data").first.fetch("id")
      document = ClientDocument.find(created_id)
      expect(document.download_filename).to eq("client_portal_upload.txt")

      get "/api/v1/client/documents"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(
        include(
          "id" => created_id,
          "employee_id" => employee.id,
          "uploaded_by_id" => client_user.id,
          "category" => "employee_onboarding"
        )
      )

      get "/api/v1/client/documents/#{created_id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Type"]).to include("text/plain")
      expect(response.body).to include("Client upload test document")

      expect do
        delete "/api/v1/client/documents/#{created_id}"
      end.to change(ClientDocument, :count).by(-1)

      expect(response).to have_http_status(:no_content)
    end

    it "links one upload to a readiness item as received without treating it as verified" do
      requirement = create(:employee_document_requirement, company: company, employee: employee)

      post "/api/v1/client/documents",
        params: {
          title: "Signed W-4",
          category: "employee_onboarding",
          employee_id: employee.id,
          requirement_id: requirement.id,
          file: upload
        }

      expect(response).to have_http_status(:created), response.body
      expect(requirement.reload).to have_attributes(status: "received", reviewed_at: nil, reviewed_by_id: nil)
      expect(requirement.client_document).to be_present
      expect(requirement.events.sole).to have_attributes(
        event_type: "document_received",
        from_status: "missing",
        to_status: "received",
        actor: client_user
      )
      expect(AuditLog.where(action: "employee_document_requirements#receive", record_id: requirement.id)).to exist
    end

    %w[verified waived].each do |status|
      it "refuses a client manager's attachment to a #{status} requirement and preserves its review" do
        reviewer = create(:user, company: company, role: "admin")
        requirement = create(:employee_document_requirement, company: company, employee: employee, status: status,
          client_document: (readiness_document if status == "verified"), reviewed_by: reviewer, reviewed_at: Time.current,
          review_note: "Synthetic review evidence")

        expect do
          post "/api/v1/client/documents", params: { employee_id: employee.id, requirement_id: requirement.id, file: upload }
        end.not_to change { [ ClientDocument.count, requirement.reload.attributes, requirement.events.count ] }

        expect(response).to have_http_status(:conflict), response.body
      end
    end

    it "accepts replacement evidence for a rejected requirement" do
      reviewer = create(:user, company: company, role: "admin")
      rejected_document = readiness_document
      requirement = create(:employee_document_requirement, company: company, employee: employee, status: "rejected",
        client_document: rejected_document, reviewed_by: reviewer, reviewed_at: Time.current,
        review_note: "Synthetic evidence needs a signature")

      post "/api/v1/client/documents", params: { employee_id: employee.id, requirement_id: requirement.id, file: upload }

      expect(response).to have_http_status(:created), response.body
      expect(requirement.reload).to have_attributes(status: "received", review_note: nil, reviewed_by_id: nil)
      expect(requirement.client_document).not_to eq(rejected_document)
      expect(requirement.events.sole).to have_attributes(from_status: "rejected", to_status: "received")
    end

    it "refuses a viewer's deletion of their own historical upload" do
      document = create(:client_document, company: company, employee: employee, uploaded_by: client_user)
      client_user.update!(client_access_level: "viewer")

      expect do
        delete "/api/v1/client/documents/#{document.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_view_only")
    end

    it "refuses an upload for an employee of a different company" do
      other_company = create(:company, organization: company.organization)
      other_employee = create(:employee, company: other_company)

      expect do
        post "/api/v1/client/documents", params: { employee_id: other_employee.id, file: upload }
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:not_found)
    end

    it "does not delete a document that is still linked to readiness evidence" do
      linked_document = readiness_document
      requirement = create(
        :employee_document_requirement,
        company: company,
        employee: employee,
        client_document: linked_document,
        status: "received",
        received_at: Time.current
      )

      expect do
        delete "/api/v1/client/documents/#{linked_document.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("message")).to include("archived")
      expect(requirement.reload.client_document).to eq(linked_document)
      expect_readiness_storage_to_exist(linked_document)
    end

    it "does not delete a document retained only by readiness history" do
      linked_document = readiness_document
      requirement = create(:employee_document_requirement, company: company, employee: employee)
      event = requirement.events.create!(
        company: company,
        employee: employee,
        client_document: linked_document,
        document_title: linked_document.title,
        actor: client_user,
        event_type: "document_received",
        from_status: "missing",
        to_status: "received"
      )

      expect do
        delete "/api/v1/client/documents/#{linked_document.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("message")).to include("archived")
      expect(event.reload.client_document).to eq(linked_document)
      expect_readiness_storage_to_exist(linked_document)
    end

    it "returns 422 and preserves an evidence_retained compliance file when a client attempts deletion" do
      retained_document = create(:client_document,
        company: company,
        uploaded_by: client_user,
        visible_to_client: true,
        scan_status: "clean")
      retained_document.retain_as_evidence!

      expect do
        delete "/api/v1/client/documents/#{retained_document.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("error" => "This file is retained compliance evidence and cannot be archived or deleted.")
      expect(retained_document.reload).to have_attributes(evidence_retained: true, archived_at: nil)
    end

    it "returns 422 and preserves an unflagged legacy document linked to a filing event when a client attempts deletion" do
      legacy_evidence = create(:client_document,
        company: company,
        uploaded_by: client_user,
        visible_to_client: true,
        scan_status: "clean")
      filing = PayrollFilingRecord.create!(
        company: company,
        filing_type: "w1",
        tax_year: 2026,
        quarter: 2,
        status: "submitted",
        submitted_at: Time.current,
        confirmation_number: "W1-CLIENT-LEGACY",
        source_fingerprint: "c" * 64
      )
      PayrollFilingEvent.create!(
        payroll_filing_record: filing,
        company: company,
        recorded_by: client_user,
        evidence_document: legacy_evidence,
        event_type: "submitted",
        to_status: "submitted",
        occurred_at: Time.current,
        reference_number: "W1-CLIENT-LEGACY",
        preparer_name: client_user.name,
        source_fingerprint: "c" * 64,
        idempotency_key: SecureRandom.uuid
      )

      expect(legacy_evidence.reload.evidence_retained?).to be(false)
      expect do
        delete "/api/v1/client/documents/#{legacy_evidence.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq("error" => "This file is retained compliance evidence and cannot be archived or deleted.")
      expect(legacy_evidence.reload).to have_attributes(evidence_retained: false, archived_at: nil)
    end

    it "does not allow one client user to delete another uploader's document" do
      document = ClientDocument.create!(
        company: company,
        employee: employee,
        uploaded_by: other_client_user,
        title: "Other uploader doc",
        category: "misc",
        file_name: "client_portal_upload.txt",
        file_key: "client_documents/company_#{company.id}/#{SecureRandom.uuid}_client_portal_upload.txt",
        content_type: "text/plain",
        file_size: 32,
        preview_status: "not_required"
      )

      expect do
        delete "/api/v1/client/documents/#{document.id}"
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:not_found)
      expect(ClientDocument.exists?(document.id)).to be(true)
    end

    it "does not list staff-only documents in the client portal" do
      hidden_document = create(:client_document,
        company: company,
        uploaded_by: client_user,
        title: "Internal memo",
        visible_to_client: false)

      get "/api/v1/client/documents"

      expect(response).to have_http_status(:ok)
      ids = response.parsed_body.fetch("data").map { |document| document.fetch("id") }
      expect(ids).not_to include(hidden_document.id)
    end

    [ [ :get, "/download" ], [ :get, "/preview" ], [ :delete, "" ] ].each do |method, suffix|
      it "hides a staff-only document on #{method.to_s.upcase} #{suffix.presence || 'destroy'} even from its uploader" do
        hidden_document = create(:client_document, company: company, uploaded_by: client_user, visible_to_client: false)

        expect do
          public_send(method, "/api/v1/client/documents/#{hidden_document.id}#{suffix}")
        end.not_to change { hidden_document.reload.attributes }

        expect(response).to have_http_status(:not_found), response.body
      end
    end

    it "keeps storage intact if the database destroy fails" do
      post "/api/v1/client/documents",
        params: {
          title: "I-9 Packet",
          category: "employee_onboarding",
          employee_id: employee.id,
          notes: "Signed onboarding docs",
          file: upload
        }

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("data").first.fetch("id")
      document = ClientDocument.find(created_id)
      storage = R2StorageService.new
      expect(storage.download(document.file_key)).to be_present

      allow_any_instance_of(ClientDocument).to receive(:destroy!)
        .and_raise(ActiveRecord::RecordNotDestroyed.new("fail destroy", document))

      expect do
        delete "/api/v1/client/documents/#{created_id}"
      end.to raise_error(ActiveRecord::RecordNotDestroyed)

      expect(ClientDocument.exists?(created_id)).to be(true)
      expect(storage.download(document.file_key)).to be_present
    end

    it "does not write a destroy audit log if the database delete fails" do
      post "/api/v1/client/documents",
        params: {
          title: "I-9 Packet",
          category: "employee_onboarding",
          employee_id: employee.id,
          notes: "Signed onboarding docs",
          file: upload
        }

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("data").first.fetch("id")
      document = ClientDocument.find(created_id)
      destroy_audit_count = AuditLog.where(action: "client_documents#destroy", record_id: document.id).count

      allow_any_instance_of(ClientDocument).to receive(:destroy!)
        .and_raise(ActiveRecord::RecordNotDestroyed.new("fail destroy", document))

      expect do
        delete "/api/v1/client/documents/#{created_id}"
      end.to raise_error(ActiveRecord::RecordNotDestroyed)

      expect(
        AuditLog.where(action: "client_documents#destroy", record_id: document.id).count
      ).to eq(destroy_audit_count)
    end

    it "rejects unsupported upload types before storing them" do
      file = Tempfile.new([ "malware", ".exe" ])
      file.binmode
      file.write("pretend binary")
      file.rewind
      upload = Rack::Test::UploadedFile.new(file.path, "application/x-msdownload", original_filename: "malware.exe")

      expect do
        post "/api/v1/client/documents",
          params: {
            title: "Bad upload",
            category: "misc",
            file: upload
          }
      end.not_to change(ClientDocument, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("details").fetch("file").join(" ")).to include("must be one of")
    ensure
      file.close!
    end

    it "uploads multiple mixed file types in one request" do
      csv = Tempfile.new([ "client-portal-upload", ".csv" ])
      csv.write("employee,hours\nAvery Sample,40\n")
      csv.rewind
      csv_upload = Rack::Test::UploadedFile.new(csv.path, "text/csv", original_filename: "hours.csv")

      expect do
        post "/api/v1/client/documents",
          params: {
            category: "payroll_source",
            employee_id: employee.id,
            notes: "Weekly source docs",
            files: [ upload, csv_upload ]
          }
      end.to change(ClientDocument, :count).by(2)

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("message")).to eq("2 documents uploaded successfully")
      expect(response.parsed_body.fetch("data")).to match_array(
        [
          include("file_name" => "client_portal_upload.txt", "category" => "payroll_source"),
          include("file_name" => "hours.csv", "category" => "payroll_source")
        ]
      )
    ensure
      csv.close!
    end

    it "generates a preview on demand for office-style files that need server rendering" do
      post "/api/v1/client/documents",
        params: {
          title: "Text upload",
          category: "misc",
          file: upload
        }

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("data").first.fetch("id")
      document = ClientDocument.find(created_id)
      expect(document.preview_status).to eq("pending")

      allow(WriteMaintenance).to receive(:enabled?).and_return(true)
      allow(ClientDocumentPreviewGenerator).to receive(:new).and_call_original
      expect { get "/api/v1/client/documents/#{created_id}/preview" }.not_to change { document.reload.attributes }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "write_maintenance", "error" => /Download the original/)

      expect(ClientDocumentPreviewGenerator).not_to have_received(:new)
      allow(WriteMaintenance).to receive(:enabled?).and_return(false)

      allow_any_instance_of(ClientDocumentPreviewGenerator).to receive(:generate!) do
        preview_key = "client_documents/company_#{company.id}/previews/test-preview.pdf"
        R2StorageService.new.upload(preview_key, StringIO.new("%PDF-1.4\npreview"), content_type: "application/pdf")
        document.update!(
          preview_status: "ready",
          preview_file_key: preview_key,
          preview_content_type: "application/pdf",
          preview_generated_at: Time.current,
          preview_error: nil
        )
      end

      get "/api/v1/client/documents/#{created_id}/preview"

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Type"]).to include("application/pdf")
      expect(response.body).to start_with("%PDF")
    end

    it "hides internal preview generator details from client responses" do
      docx = Tempfile.new([ "client-portal-upload", ".docx" ])
      docx.binmode
      docx.write(office_zip(extension: "docx"))
      docx.rewind
      docx_upload = Rack::Test::UploadedFile.new(
        docx.path,
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        original_filename: "payroll-notes.docx"
      )

      post "/api/v1/client/documents",
        params: {
          title: "Text upload",
          category: "misc",
          file: docx_upload
        }

      expect(response).to have_http_status(:created)
      created_id = response.parsed_body.fetch("data").first.fetch("id")
      document = ClientDocument.find(created_id)
      document.update!(
        preview_status: "failed",
        preview_error: "LibreOffice is not installed on this server"
      )
      allow_any_instance_of(ClientDocumentPreviewGenerator)
        .to receive(:generate!)
        .and_raise(ClientDocumentPreviewGenerator::GenerationUnavailable, "LibreOffice is not installed on this server")

      get "/api/v1/client/documents"
      listed_document = response.parsed_body.fetch("data").find { |item| item["id"] == created_id }
      expect(listed_document.fetch("preview_error")).to eq("Preview is unavailable for this file.")

      get "/api/v1/client/documents/#{created_id}/preview"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Preview is unavailable for this file.")
    ensure
      docx.close!
    end

    it "returns 409 organization_changed with zero persisted document or audit rows when company transfers before upload lock" do
      destination_org = create(:organization)
      expect(ClientDocumentUploadService).not_to receive(:new)
      allow(AuditedClientDocumentUpload).to receive(:call).and_wrap_original do |original, **kwargs, &block|
        Company.where(id: company.id).update_all(organization_id: destination_org.id)
        original.call(**kwargs, &block)
      end

      expect do
        post "/api/v1/client/documents",
          params: {
            title: "Transferred client upload",
            category: "misc",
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
  end

  def readiness_document
    document = create(
      :client_document,
      company: company,
      employee: employee,
      uploaded_by: client_user,
      preview_file_key: "client_documents/company_#{company.id}/previews/#{SecureRandom.uuid}.pdf",
      preview_status: "ready",
      preview_content_type: "application/pdf",
      preview_generated_at: Time.current
    )
    storage = R2StorageService.new
    storage.upload(document.file_key, "retained readiness source", content_type: document.content_type)
    storage.upload(document.preview_file_key, "%PDF-1.4\nretained preview", content_type: "application/pdf")
    document
  end

  def expect_readiness_storage_to_exist(document)
    storage = R2StorageService.new
    expect(storage.download(document.file_key)).to be_present
    expect(storage.download(document.preview_file_key)).to be_present
  end
end
