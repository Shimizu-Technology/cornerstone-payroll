# frozen_string_literal: true

require "rails_helper"

# "They gave me a paper W-4" opens the paper W-4 entry that already exists
# (EmployeeForm's paper section, saved through the employee update). These
# are the server checks behind that button. Fictional people only.
RSpec.describe "Paper W-4 from the person page and the W-4 list", type: :request do
  include W4ReviewSpecHelpers
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Example Bookkeeping") }
  let(:company) { create(:company, organization: organization, name: "Starfruit Lane Kitchen") }
  let(:other_organization) { create(:organization, name: "Other Example Firm") }
  let(:other_company) { create(:company, organization: other_organization, name: "Other Example Cafe") }
  let(:admin) { create(:user, company: company, organization: organization, role: "org_admin", clerk_id: "clerk_paper_admin") }
  let(:other_admin) { create(:user, company: other_company, organization: other_organization, role: "org_admin", clerk_id: "clerk_paper_other_admin") }
  let(:manager) { client("clerk_paper_manager") }
  let(:viewer) { client("clerk_paper_viewer", client_access_level: "viewer") }
  let(:outsider) do
    create(:user, company: other_company, organization: other_organization, role: "client", clerk_id: "clerk_paper_outsider").tap do |user|
      CompanyAssignment.create!(user: user, company: other_company)
    end
  end
  let(:salaried) { create(:employee, company: company, first_name: "Mia", last_name: "Example", hire_date: Date.new(2025, 1, 1)) }
  let(:hourly) do
    create(:employee, :hourly, company: company, first_name: "Kai", last_name: "Example", hire_date: Date.new(2025, 1, 1), pay_rate: 15)
  end
  let(:paper) { paper_w4(received_on: "2026-12-20", w4_signed_on: "2026-12-19", filing_status: "single") }

  def client(clerk_id, **attributes)
    create(:user, company: company, organization: organization, role: "client", clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end

  def headers(user, target = company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  # What EmployeeForm sends when a client manager only records a paper W-4
  # (captured from the form): the loaded profile, unchanged, plus the receipt.
  def form_payload(employee)
    {
      first_name: employee.first_name, middle_name: "", name_suffix: "", last_name: employee.last_name, job_title: "",
      hire_date: employee.hire_date.iso8601, employment_type: employee.employment_type, salary_type: employee.salary_type || "annual",
      pay_rate: employee.pay_rate.to_f, pay_frequency: employee.pay_frequency, payment_delivery_method: nil,
      retirement_rate: 0, roth_retirement_rate: 0, employer_retirement_match_rate: 0, employer_roth_match_rate: 0,
      w4_paper_entry: true, received_on: paper[:received_on], withholding_exempt: false, exempt_tax_year: nil,
      nonresident_alien: false, w4_original_holder: "client_office", w4_original_location: "",
      w4_paper_receipt: paper.merge(w4_original_location: "")
    }
  end

  # A client login's paper W-4 scan needs these on besides the W-4 ones.
  def enable_client_scans!
    claims = { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true }
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil, checks: { "staff_script" => "Passed" })
    ModuleSwitch.turn_on!(company, "hr.signed_form_uploads", actor: admin, expected_id: nil, session_claims: claims,
      checks: { "upload_walkthrough" => "Passed", "r2_private_bucket" => "Verified", "r2_no_overwrite_412" => "Verified" })
  end

  def upload_scan(employee, **target)
    scan = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n"),
      "application/pdf", original_filename: "w4.pdf")
    post "/api/v1/client/employees/#{employee.id}/signed_form_uploads", headers: headers(manager), params: {
      form_kind: "w4", file: scan, legibility_confirmed: true, received_on: paper[:received_on], **target
    }
  end

  around { |example| travel_to(Time.utc(2026, 12, 21, 2)) { example.run } }

  before { enable_w4_review!(company, admin) }

  it "sends a client manager's paper W-4 to the firm as one W-4 request, with no separate employee update" do
    [ salaried, hourly ].each do |worker|
      patch "/api/v1/client/employees/#{worker.id}", params: { employee: form_payload(worker) }, headers: headers(manager), as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["change_request"]).to be_nil
      w4 = EmployeeChangeRequest.find(response.parsed_body.dig("w4_request", "id"))
      expect(w4).to have_attributes(request_kind: "w4", status: "pending", employee_id: worker.id)
      expect(EmployeeChangeRequest.where(employee: worker).pluck(:request_kind)).to eq([ "w4" ])
      expect(worker.employee_w4_elections.where(employee_change_request_id: w4.id)).to be_empty
    end
  end

  it "makes no employee update when a rate is blank on file and the form sends 0, and says one plain thing" do
    hourly.update_columns(retirement_rate: nil, roth_retirement_rate: nil, employer_retirement_match_rate: nil, employer_roth_match_rate: nil)
    patch "/api/v1/client/employees/#{hourly.id}", params: { employee: form_payload(hourly) }, headers: headers(manager), as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["change_request"]).to be_nil
    expect(EmployeeChangeRequest.where(employee: hourly).pluck(:request_kind)).to eq([ "w4" ])
    expect(response.parsed_body["message"]).to eq("Paper W-4 sent to Example Bookkeeping. They check it before it's used for pay.")
    expect(hourly.reload.retirement_rate).to be_nil
  end

  it "with all four rates blank, sends a W-4 and a raise in one save, and staff approve both without touching the rates" do
    hourly.update_columns(retirement_rate: nil, roth_retirement_rate: nil, employer_retirement_match_rate: nil, employer_roth_match_rate: nil)
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31))
    patch "/api/v1/client/employees/#{hourly.id}",
      params: { employee: form_payload(hourly).merge(pay_rate: 16.5) }, headers: headers(manager), as: :json

    expect(response).to have_http_status(:ok), response.body
    update = EmployeeChangeRequest.find(response.parsed_body.dig("change_request", "id"))
    w4 = EmployeeChangeRequest.find(response.parsed_body.dig("w4_request", "id"))
    # Only the raise goes for approval: the blank rates and the form's 0s are the same.
    expect(update.proposed_changes.keys).to eq([ "pay_rate" ])
    expect(update.original_values.keys).to eq([ "pay_rate" ])

    patch "/api/v1/admin/employee_change_requests/#{update.id}/approve", headers: headers(admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    target = w4.reload.w4_timing.default_target
    post "/api/v1/admin/w4_reviews/#{w4.id}/apply", headers: headers(admin), as: :json,
      params: { effective_on: target.effective_on, target_pay_date: target.pay_date }
    expect(response).to have_http_status(:ok), response.body

    expect(update.reload.status).to eq("approved")
    expect(w4.reload.status).to eq("approved")
    expect(hourly.reload.pay_rate.to_f).to eq(16.5)
    expect(hourly.slice(:retirement_rate, :roth_retirement_rate, :employer_retirement_match_rate, :employer_roth_match_rate).values).to all(be_nil)
  end

  it "saves a direct change beside blank rates without writing the rates" do
    hourly.update_columns(retirement_rate: nil, roth_retirement_rate: nil, employer_retirement_match_rate: nil, employer_roth_match_rate: nil)
    patch "/api/v1/client/employees/#{hourly.id}",
      params: { employee: form_payload(hourly).except(:w4_paper_entry, :received_on, :w4_paper_receipt).merge(job_title: "Line cook") },
      headers: headers(manager), as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(hourly.reload.job_title).to eq("Line cook")
    expect(hourly.retirement_rate).to be_nil
    expect(EmployeeChangeRequest.where(employee: hourly)).to be_empty
  end

  it "still counts a blank against 0 as a change for fields outside the rates and extra withholding" do
    service = ClientEmployeeUpdateService.new(employee: hourly, attrs: {}, requested_by: manager, company: company)
    hourly.update_columns(department_id: nil)
    expect(service.send(:attribute_changed?, :department_id, 0)).to be(true)
    hourly.update_columns(additional_withholding: nil, retirement_rate: nil)
    expect(service.send(:attribute_changed?, :additional_withholding, 0)).to be(false)
    expect(service.send(:attribute_changed?, :retirement_rate, "")).to be(false)
    expect(service.send(:attribute_changed?, :retirement_rate, 0.05)).to be(true)
  end

  it "sends an employee update too only when the form also changes something the firm approves" do
    patch "/api/v1/client/employees/#{hourly.id}",
      params: { employee: form_payload(hourly).merge(pay_rate: 16.5) }, headers: headers(manager), as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(EmployeeChangeRequest.where(employee: hourly).order(:id).pluck(:request_kind)).to eq(%w[update w4])
    expect(EmployeeChangeRequest.find(response.parsed_body.dig("change_request", "id")).proposed_changes.keys).to eq([ "pay_rate" ])
  end

  # Why testers saw an "Employee update": where the client runs its own
  # employees, the W-4 is used at once and the firm gets one item to check
  # against the paper ("Employee update to verify"). It isn't a request and
  # nothing waits on it; the firm needs it to see changes it didn't make.
  it "uses a client-managed paper W-4 at once and gives the firm one W-4 item to verify" do
    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    post "/api/v1/client/employees/#{salaried.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: headers(manager), as: :json

    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "kind")).to eq("w4_election")
    expect(EmployeeChangeRequest.where(employee: salaried)).to be_empty
    expect(EmployeeVerificationItem.where(employee: salaried).pluck(:event_kind)).to eq([ "w4_change" ])
  end

  # A paper W-4 a tax agency's lock-in letter rules out is kept as invalid.
  # Both client save paths say only that, never that it was sent, and its scan
  # has nothing to attach to (scan uploads are on, and a W-4 that was kept takes one).
  [ [ "approval", false ], [ "client-managed", true ] ].each do |label, client_managed|
    it "says only kept as invalid when the lock-in guard rejects a paper W-4 (#{label}), and takes no scan for it" do
      enable_client_scans!
      allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(client_managed)
      allow(W4LockInGuard).to receive(:check!).and_raise(W4LockInGuard::Decrease, W4LockInGuard::DRAFT_MESSAGE)
      patch "/api/v1/client/employees/#{salaried.id}", params: { employee: form_payload(salaried) }, headers: headers(manager), as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["message"]).to eq("Paper W-4 kept as invalid. Ask the employee for a new W-4.")
      expect(response.parsed_body.to_json).not_to match(/sent to|submitted/i)
      rejected = EmployeeChangeRequest.find(response.parsed_body.dig("w4_request", "id"))
      expect(rejected).to have_attributes(request_kind: "w4", status: "rejected")
      expect(salaried.employee_w4_elections).to be_empty

      expect { upload_scan(salaried, employee_change_request_id: rejected.id) }.not_to change(EmployeeSignedFormUpload, :count)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("error" => "Paper W-4 request not found for this employee")

      allow(W4LockInGuard).to receive(:check!).and_call_original
      patch "/api/v1/client/employees/#{hourly.id}", params: { employee: form_payload(hourly) }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok), response.body
      target = client_managed ? { employee_w4_election_id: hourly.employee_w4_elections.order(:id).last.id }
        : { employee_change_request_id: response.parsed_body.dig("w4_request", "id") }
      expect { upload_scan(hourly, **target) }.to change(EmployeeSignedFormUpload, :count).by(1)
      expect(response).to have_http_status(:created), response.body
    end
  end

  # The other changes in the same save still went through, so the answer says so.
  it "says what happened to the other changes when the paper W-4 is kept as invalid" do
    allow(W4LockInGuard).to receive(:check!).and_raise(W4LockInGuard::Decrease, W4LockInGuard::DRAFT_MESSAGE)
    kept = "Paper W-4 kept as invalid. Ask the employee for a new W-4."

    patch "/api/v1/client/employees/#{hourly.id}",
      params: { employee: form_payload(hourly).merge(pay_rate: 16.5) }, headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("change_request", "status")).to eq("pending")
    expect(response.parsed_body["message"]).to eq("#{kept} Your other changes went to Example Bookkeeping for approval.")

    patch "/api/v1/client/employees/#{salaried.id}",
      params: { employee: form_payload(salaried).merge(first_name: "Maya") }, headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["change_request"]).to be_nil
    expect(salaried.reload.first_name).to eq("Maya")
    expect(response.parsed_body["message"]).to eq("#{kept} Your other changes were saved.")

    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    patch "/api/v1/client/employees/#{salaried.id}",
      params: { employee: form_payload(salaried).merge(first_name: "Mara") }, headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(salaried.reload.first_name).to eq("Mara")
    expect(response.parsed_body["message"]).to eq("#{kept} Your other changes were saved.")
  end

  it "lets firm staff enter the paper W-4 directly" do
    patch "/api/v1/admin/employees/#{salaried.id}", headers: headers(admin), as: :json, params: { employee: {
      w4_paper_entry: true, received_on: "2026-12-20", w4_signed_on: "2026-12-19", w4_form_version: 2026,
      filing_status: "married", w4_original_holder: "cornerstone_file", w4_original_location: "Payroll drawer 2",
      w4_effective_on: W4PaperEntryService.timing_payload(company: company, employee: salaried, received_on: Date.new(2026, 12, 20),
        signed_on: "2026-12-19", form_year: 2026)[:default_effective_on]
    } }

    expect(response).to have_http_status(:ok), response.body
    expect(salaried.employee_w4_elections.order(:id).last).to have_attributes(filing_status: "married", source: "paper")
  end

  it "refuses view-only people, View As and another company on every paper W-4 action" do
    paths = ->(worker) {
      [
        [ :patch, "/api/v1/client/employees/#{worker.id}", { employee: form_payload(worker) } ],
        [ :post, "/api/v1/client/employees/#{worker.id}/w4_paper_entry", { w4_paper_entry: paper } ]
      ]
    }

    paths.call(salaried).each do |verb, path, body|
      public_send(verb, path, params: body, headers: headers(viewer), as: :json)
      expect(response).to have_http_status(:forbidden), "viewer #{verb} #{path}: #{response.status}"

      # Another company's manager, naming their own company or this one.
      public_send(verb, path, params: body, headers: headers(outsider, other_company), as: :json)
      expect(response).to have_http_status(:not_found), "outsider #{verb} #{path}: #{response.status}"
      public_send(verb, path, params: body, headers: headers(outsider), as: :json)
      expect(response.status).to be_in([ 403, 404 ]), "outsider (this company) #{verb} #{path}: #{response.status}"
    end

    # Staff from another firm can't reach this worker either.
    patch "/api/v1/admin/employees/#{salaried.id}", headers: headers(other_admin, other_company), as: :json,
      params: { employee: { w4_paper_entry: true, received_on: "2026-12-20", w4_signed_on: "2026-12-19" } }
    expect(response).to have_http_status(:not_found)
    patch "/api/v1/admin/employees/#{salaried.id}", headers: headers(other_admin), as: :json,
      params: { employee: { w4_paper_entry: true, received_on: "2026-12-20", w4_signed_on: "2026-12-19" } }
    expect(response.status).to be_in([ 403, 404 ])

    expect(EmployeeChangeRequest.where(employee: salaried)).to be_empty
    expect(salaried.employee_w4_elections.where(source: "paper")).to be_empty
  end

  it "refuses a support person viewing as the client manager" do
    support = create(:user, company: company, organization: organization, role: :super_admin, view_as_allowed: true,
      clerk_id: "clerk_paper_support", name: "Support Example")
    saved = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    auth = bearer(support.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
    post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Check a paper W-4 question" },
      headers: auth.merge("X-Company-Id" => company.id.to_s), as: :json
    expect(response).to have_http_status(:created), response.body
    viewing = auth.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"), "X-Company-Id" => company.id.to_s)

    patch "/api/v1/client/employees/#{salaried.id}", params: { employee: form_payload(salaried) }, headers: viewing, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "view_as_read_only")
    post "/api/v1/client/employees/#{salaried.id}/w4_paper_entry", params: { w4_paper_entry: paper }, headers: viewing, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(EmployeeChangeRequest.where(employee: salaried)).to be_empty
  ensure
    ENV["REQUIRE_MFA"] = saved
  end
end
