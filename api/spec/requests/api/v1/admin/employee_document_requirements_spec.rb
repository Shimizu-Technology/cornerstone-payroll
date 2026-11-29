# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::EmployeeDocumentRequirements", type: :request do
  let(:company) { create(:company) }
  let(:admin) { create(:user, company: company, role: "admin") }
  let(:actor) { admin }
  let(:employee) { create(:employee, company: company) }
  let(:document) { create(:client_document, company: company, employee: employee, uploaded_by: admin) }
  let(:requirement) do
    create(
      :employee_document_requirement,
      company: company,
      employee: employee,
      client_document: document,
      status: "received",
      received_at: Time.current
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeDocumentRequirementsController).to receive(:current_user).and_return(actor)
  end

  def update_requirement(item, status, company: item.company, document: item.client_document)
    patch "/api/v1/admin/employees/#{item.employee_id}/document_requirements/#{item.id}",
      headers: { "X-Company-Id" => company.id.to_s },
      params: { document_requirement: {
        status: status, client_document_id: document&.id,
        review_note: "Synthetic checklist evidence", lock_version: item.lock_version
      } }
  end

  it "returns the employee checklist without storage keys" do
    requirement

    get "/api/v1/admin/employees/#{employee.id}/document_requirements"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data").first).to include(
      "id" => requirement.id,
      "client_document_id" => document.id,
      "document_title" => document.title,
      "status" => "received"
    )
    expect(response.body).not_to include(document.file_key)
  end

  it "verifies a received document and records an audit event" do
    patch "/api/v1/admin/employees/#{employee.id}/document_requirements/#{requirement.id}", params: {
      document_requirement: {
        status: "verified",
        client_document_id: document.id,
        review_note: "Reviewed signed source against payroll setup.",
        lock_version: requirement.lock_version
      }
    }

    expect(response).to have_http_status(:ok), response.body
    expect(requirement.reload.status).to eq("verified")
    expect(AuditLog.where(action: "employee_document_requirements#update", record_id: requirement.id)).to exist
    expect(response.parsed_body.fetch("readiness")).to include("ready_for_payroll" => true)
    expect(response.parsed_body.dig("data", 0, "history", 0)).to include(
      "event_type" => "status_changed",
      "from_status" => "received",
      "to_status" => "verified",
      "document_title" => document.title,
      "actor_name" => admin.name
    )
  end

  it "rejects a stale browser update" do
    stale_version = requirement.lock_version
    requirement.update!(received_at: 1.minute.ago)

    patch "/api/v1/admin/employees/#{employee.id}/document_requirements/#{requirement.id}", params: {
      document_requirement: { status: "received", lock_version: stale_version }
    }

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to include("Refresh")
  end

  it "does not expose another company's requirement" do
    other_company = create(:company)
    other_employee = create(:employee, company: other_company)
    other_requirement = create(:employee_document_requirement, company: other_company, employee: other_employee)

    get "/api/v1/admin/employees/#{other_employee.id}/document_requirements"
    expect(response).to have_http_status(:not_found)

    patch "/api/v1/admin/employees/#{employee.id}/document_requirements/#{other_requirement.id}", params: {
      document_requirement: { status: "received", lock_version: other_requirement.lock_version }
    }
    expect(response).to have_http_status(:not_found)

    update_requirement(other_requirement, "received", company: company)
    expect(response).to have_http_status(:not_found)
  end

  context "as a client manager" do
    let(:actor) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "manager") }

    it "denies reads and writes to the staff checklist" do
      get "/api/v1/admin/employees/#{employee.id}/document_requirements"
      expect(response).to have_http_status(:forbidden)

      expect { update_requirement(requirement, "verified") }.not_to change { requirement.reload.attributes }
      expect(response).to have_http_status(:forbidden)
    end
  end

  context "as an accountant" do
    let(:actor) { create(:user, company: company, role: "accountant") }

    before { create(:company_assignment, user: actor, company: company) }

    %w[verified rejected waived].each do |status|
      it "forbids recording #{status} without client configuration access" do
        expect { update_requirement(requirement, status) }.not_to change { requirement.reload.attributes }
        expect(response).to have_http_status(:forbidden), response.body
      end
    end

    it "can mark a missing requirement received" do
      requirement.update!(status: "missing", client_document: nil, received_at: nil)

      update_requirement(requirement, "received", document: document)

      expect(response).to have_http_status(:ok), response.body
      expect(requirement.reload).to have_attributes(status: "received", client_document: document)
    end

    it "rejects receiving evidence if write access changed after the initial authorization" do
      requirement.update!(status: "missing", client_document: nil, received_at: nil)
      allow_any_instance_of(Api::V1::Admin::EmployeeDocumentRequirementsController)
        .to receive(:set_requirement).and_wrap_original do |original|
          original.call
          User.find(actor.id).update!(active: false)
        end

      expect { update_requirement(requirement, "received", document: document) }.not_to change { requirement.reload.attributes }
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body.fetch("code")).to eq("company_context_unavailable")
    end

    it "can review only in the company that delegated client management" do
      company.company_assignments.find_by!(user: actor).update!(client_management: true, granted_by: admin)
      other_company = create(:company, organization: company.organization)
      create(:company_assignment, user: actor, company: other_company)
      other_employee = create(:employee, company: other_company)
      other_requirement = create(:employee_document_requirement, company: other_company, employee: other_employee)

      update_requirement(requirement, "verified")
      expect(response).to have_http_status(:ok), response.body
      expect(requirement.reload.status).to eq("verified")

      expect { update_requirement(other_requirement, "waived") }.not_to change { other_requirement.reload.attributes }
      expect(response).to have_http_status(:forbidden), response.body
    end
  end

  context "in a practice workspace" do
    let(:source) { create(:company) }
    let(:company) do
      create(:company, organization: source.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: source, migration_rehearsal_status: "ready",
        test_workspace_expires_at: 10.days.from_now)
    end
    let(:actor) { create(:user, company: source, role: "manager") }

    it "allows reviewers to read the checklist and forbids their writes" do
      create(:company_assignment, user: actor, company: company, workspace_access_level: "reviewer")
      get "/api/v1/admin/employees/#{employee.id}/document_requirements", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:ok), response.body

      expect { update_requirement(requirement, "received") }.not_to change { requirement.reload.attributes }
      expect(response).to have_http_status(:forbidden), response.body
    end

    context "as an operator" do
      before { create(:company_assignment, user: actor, company: company, workspace_access_level: "operator") }

      %w[verified rejected waived].each do |status|
        it "forbids recording #{status}" do
          expect { update_requirement(requirement, status) }.not_to change { requirement.reload.attributes }
          expect(response).to have_http_status(:forbidden), response.body
        end
      end

      it "forbids reopening an existing reviewed outcome through received" do
        requirement.update!(status: "verified", reviewed_by: admin, reviewed_at: Time.current, review_note: "Synthetic review")

        expect { update_requirement(requirement, "received") }.not_to change { requirement.reload.attributes }
        expect(response).to have_http_status(:forbidden), response.body
      end

      it "can mark missing evidence received" do
        requirement.update!(status: "missing", client_document: nil, received_at: nil)

        update_requirement(requirement, "received", document: document)

        expect(response).to have_http_status(:ok), response.body
        expect(requirement.reload.status).to eq("received")
      end
    end
  end
end
