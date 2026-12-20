# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "Staff W-4 review", type: :request do
  include W4ReviewSpecHelpers
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "org_admin", clerk_id: "clerk_w43_admin") }
  let(:manager) { create(:user, :with_client_assignment, company: company, organization: company.organization, role: "client", client_access_level: "manager", clerk_id: "clerk_w43_manager") }
  let(:employee) { create(:employee, company: company, hire_date: Date.new(2026, 1, 1)) }
  let(:endpoint) { "/api/v1/admin/w4_reviews" }
  let(:paper) do
    {
      filing_status: "married", w4_form_version: 2026, w4_signed_on: "2026-01-08", received_on: "2026-01-09",
      w4_original_holder: "client_office", w4_original_location: "Synthetic filing room"
    }
  end

  def headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def enable_digital!
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Staff walkthrough passed" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })
  end

  def submit_paper
    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: headers(manager)
    expect(response).to have_http_status(:created)
    EmployeeChangeRequest.find(response.parsed_body.dig("data", "id"))
  end

  it "gates the queue and paper submission while the module is off" do
    get endpoint, headers: headers(admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to include("code" => "module_switched_off")

    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: headers(manager)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to include("code" => "module_switched_off")
  end

  it "queues approval-first paper, displays its review, and applies the original entries once" do
    enable_digital!
    request = submit_paper
    expect(request).to be_pending
    expect(employee.employee_w4_elections.where(employee_change_request_id: request.id)).to be_empty

    get "#{endpoint}/#{request.id}", headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body.dig("data", "can_review")).to be(true)
    starting_on = response.parsed_body.dig("data", "timing", "default_effective_on")

    post "#{endpoint}/#{request.id}/apply", params: { effective_on: starting_on, filing_status: "single" }, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_approved
    expect(employee.employee_w4_elections.find_by!(employee_change_request_id: request.id)).to have_attributes(
      source: "paper", filing_status: "married", receipt_method: "paper"
    )

    post "#{endpoint}/#{request.id}/apply", params: { effective_on: starting_on }, headers: headers(admin)
    expect(response).to have_http_status(:conflict)
  end

  it "filters a W-4 decision note without masking similarly named parameter keys" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

    expect(filter.filter("note" => "Synthetic private reviewer note", "notes_count" => 2, "notification_enabled" => true))
      .to eq("note" => "[FILTERED]", "notes_count" => 2, "notification_enabled" => true)
  end

  it "allows invalidation without sharing the staff note with the client" do
    enable_digital!
    request = submit_paper
    post "#{endpoint}/#{request.id}/invalid", params: { reason: "other", note: "Synthetic private reviewer note" }, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_rejected

    get "/api/v1/client/employee_change_requests/#{request.id}", headers: headers(manager)
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("Synthetic private reviewer note")
  end
  it "splits a W-4 from other reviewable changes on the ordinary client update path" do
    enable_digital!
    patch "/api/v1/client/employees/#{employee.id}", params: {
      employee: { pay_rate: 51.25, w4_paper_receipt: paper }
    }, headers: headers(manager)

    expect(response).to have_http_status(:ok)
    payroll = EmployeeChangeRequest.find(response.parsed_body.dig("change_request", "id"))
    w4 = EmployeeChangeRequest.find(response.parsed_body.dig("w4_request", "id"))
    expect(payroll.proposed_changes.keys).to eq([ "pay_rate" ])
    expect(w4).to have_attributes(request_kind: "w4", status: "pending")
    expect(w4.proposed_changes).to include("receipt_method" => "paper")
  end

  it "records a client-managed paper election and its verification without a review request" do
    enable_digital!
    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: headers(manager)

    expect(response).to have_http_status(:created)
    election = employee.employee_w4_elections.find(response.parsed_body.dig("data", "id"))
    expect(election).to have_attributes(source: "client_direct", receipt_method: "paper")
    expect(EmployeeVerificationItem.find_by!(source_record: election)).to have_attributes(event_kind: "w4_change")
    expect(EmployeeChangeRequest.w4.find_by(employee: employee)).to be_nil
  end

  it "shares the deny decision between the UI, apply, and invalidate for assigned accountants" do
    enable_digital!
    pending = submit_paper
    accountant = create(:user, company: company, organization: company.organization, role: :accountant, clerk_id: "clerk_w43_accountant")
    create(:company_assignment, company: company, user: accountant, granted_by: admin)

    get "#{endpoint}/#{pending.id}", headers: headers(accountant)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "can_review")).to be(false)
    post "#{endpoint}/#{pending.id}/apply", params: { effective_on: "2026-01-09" }, headers: headers(accountant)
    expect(response).to have_http_status(:forbidden)
    post "#{endpoint}/#{pending.id}/invalid", params: { reason: "identity_doubt" }, headers: headers(accountant)
    expect(response).to have_http_status(:forbidden)
    expect(pending.reload).to be_pending
  end

  it "retains the pending-request scan link after apply and exposes the same bytes to staff" do
    enable_digital!
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Synthetic walkthrough passed" })
    ModuleSwitch.turn_on!(company, "hr.signed_form_uploads", actor: admin, expected_id: nil,
      checks: { "upload_walkthrough" => "Synthetic walkthrough passed", "r2_private_bucket" => "Synthetic private storage",
                "r2_no_overwrite_412" => "Synthetic no-overwrite check" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })

    pending = submit_paper
    bytes = "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n".b
    Tempfile.create([ "w43-synthetic-scan", ".pdf" ], binmode: true) do |file|
      file.write(bytes)
      file.rewind
      post "/api/v1/client/employees/#{employee.id}/signed_form_uploads", params: {
        form_kind: "w4", file: Rack::Test::UploadedFile.new(file.path, "application/pdf", true),
        legibility_confirmed: "true", received_on: paper.fetch(:received_on), employee_change_request_id: pending.id
      }, headers: headers(manager)
    end
    expect(response).to have_http_status(:created)
    upload = pending.signed_form_uploads.sole
    get "#{endpoint}/#{pending.id}", headers: headers(admin)
    expect(response.parsed_body.dig("data", "scan_upload_ids")).to eq([ upload.id ])
    starting_on = response.parsed_body.dig("data", "timing", "default_effective_on")
    post "#{endpoint}/#{pending.id}/apply", params: { effective_on: starting_on }, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    election = employee.employee_w4_elections.find_by!(employee_change_request_id: pending.id)
    expect(election.linked_signed_form_uploads).to contain_exactly(upload)
    expect(upload.reload.employee_w4_election_id).to be_nil

    get "/api/v1/admin/employees/#{employee.id}/signed_form_uploads/#{upload.id}/download", headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(bytes)
  end

  %w[apply invalid agency_copy].each do |action|
    it "denies #{action} in a view-as session before writing or accessing evidence" do
      enable_digital!
      staff = create(:user, company: company, role: "super_admin", clerk_id: "w43_support_admin", view_as_allowed: true)
      employee.update!(ssn_encrypted: "900-46-1111")
      signature = e_signed_w4_evidence!(employee, signed_on: "2026-02-01")
      review = W4ReviewSubmission.signed!(employee: employee, actor: signature.user, link: signature.employee_account_link) { signature }
      post "/api/v1/auth/view_as", headers: headers(staff), params: {
        target_type: "client", target_id: manager.id, reason: "Review synthetic client access"
      }, as: :json
      expect(response).to have_http_status(:created)
      support_headers = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

      expect do
        post "#{endpoint}/#{review.id}/#{action}", headers: support_headers,
          params: { effective_on: review.w4_timing.default_target.effective_on, reason: "identity_doubt" }
      end.not_to change { AuditLog.where("action LIKE 'employee_w4#%'").count }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "view_as_read_only")
      expect(review.reload).to be_pending
    end
  end

  it "returns a pending W-4 for both client-managed endpoints when a manager submits their own paper form" do
    enable_digital!
    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    EmployeeAccountLink.create!(company: company, employee: employee, user: manager, status: "active")

    post "/api/v1/client/employees/#{employee.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: headers(manager)
    expect(response).to have_http_status(:created)

    patch "/api/v1/client/employees/#{employee.id}", params: { employee: { w4_paper_receipt: paper } }, headers: headers(manager)
    expect(response).to have_http_status(:ok)
    pending = EmployeeChangeRequest.w4.pending.find(response.parsed_body.dig("w4_request", "id"))
    expect(pending.employee).to eq(employee)
    expect(employee.employee_w4_elections).to be_empty
  end
  describe "Form W-4 editions for client managers" do
    include ActiveSupport::Testing::TimeHelpers

    def edition_years(payload)
      Array(payload).map { |edition| edition.fetch("year") }
    end

    def company_summary
      get "/api/v1/companies", headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      Array(response.parsed_body["companies"] || response.parsed_body["data"]).find { |row| row["id"] == company.id }
    end

    it "lists the 2027 edition for client review from its paper release and accepts a 2027 exempt renewal" do
      travel_to(Time.utc(2026, 12, 20, 2)) do # December 20, 2026 in Guam
        enable_digital!

        get "/api/v1/client/employees/#{employee.id}", headers: headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("data", "w4_digital_enabled")).to be(true)
        expect(edition_years(response.parsed_body.dig("data", "w4_editions"))).to eq([ 2026, 2027 ])
        expect(edition_years(company_summary["w4_editions"])).to eq([ 2026, 2027 ])

        paper.merge!(w4_form_version: 2027, w4_signed_on: "2026-12-19", received_on: "2026-12-20",
          filing_status: "single", withholding_exempt: true, exempt_tax_year: 2027)
        request = submit_paper
        expect(request).to be_pending
        expect(request.proposed_changes.transform_keys(&:to_s).values_at("w4_form_version", "exempt_tax_year").map(&:to_i)).to eq([ 2027, 2027 ])
      end
    end

    it "keeps listing both editions after the Guam new year" do
      travel_to(Time.utc(2027, 1, 2, 2)) do # January 2, 2027 in Guam
        enable_digital!

        get "/api/v1/client/employees/#{employee.id}", headers: headers(manager)
        expect(response).to have_http_status(:ok), response.body
        expect(edition_years(response.parsed_body.dig("data", "w4_editions"))).to eq([ 2026, 2027 ])
        expect(edition_years(company_summary["w4_editions"])).to eq([ 2026, 2027 ])
      end
    end

    it "omits editions while the digital W-4 module is off" do
      get "/api/v1/client/employees/#{employee.id}", headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["data"]).not_to have_key("w4_editions")
    end
  end
end
