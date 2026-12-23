# frozen_string_literal: true

require "rails_helper"

# After a W-4 signed online is applied (Dec 23 walkthrough QA): the profile's
# onboarding checklist, W-4 summary, Documents and Activity all say it was
# signed online, when, and which payroll it starts on. Fictional data only.
RSpec.describe "A W-4 signed online, after staff apply it", type: :request do
  include W4ReviewSpecHelpers
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "org_admin", clerk_id: "clerk_w4online_admin") }
  let(:employee) { create(:employee, company: company, hire_date: Date.new(2026, 1, 1), first_name: "Jordan", last_name: "Synthetic") }

  def headers
    bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  before do
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Staff walkthrough passed" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })
    employee.update!(ssn_encrypted: "900-46-2222")
  end

  def sign_and_apply!
    signature = e_signed_w4_evidence!(employee, signed_on: "2026-02-01")
    review = W4ReviewSubmission.signed!(employee: employee, actor: signature.user, link: signature.employee_account_link) { signature }
    target = review.w4_timing.default_target
    post "/api/v1/admin/w4_reviews/#{review.id}/apply", headers: headers,
      params: { effective_on: target.effective_on, target_pay_date: target.pay_date }
    expect(response).to have_http_status(:ok)
    [ review, target ]
  end

  it "labels the W-4 summary by how it was signed and dates it by the payroll staff chose" do
    today = PayrollBusinessClock.today
    create(:pay_period, company: company, start_date: today - 3.days, end_date: today + 10.days, pay_date: today + 13.days)
    review, target = sign_and_apply!
    election = employee.employee_w4_elections.find_by!(employee_change_request_id: review.id)
    log = AuditLog.find_by!(action: "employee_w4#applied", record_id: election.id)
    expect(target.pay_date).to be_present
    expect(log.metadata["pay_date"]).to eq(target.pay_date.iso8601)

    get "/api/v1/admin/employees/#{employee.id}/w4_summary", headers: headers
    expect(response).to have_http_status(:ok)
    row = response.parsed_body.dig("data", "elections").find { |item| item["id"] == election.id }
    expect(row).to include("signing_channel" => W4SigningChannel::EMPLOYEE_APP, "effective_on" => election.effective_on.iso8601,
      "first_pay_date" => target.pay_date&.iso8601)
  end

  it "falls back to the pay runs an older applied row names" do
    review, = sign_and_apply!
    election = employee.employee_w4_elections.find_by!(employee_change_request_id: review.id)
    run = create(:pay_period, company: company, pay_date: Date.new(2027, 1, 5))
    with_audit_log_owner_escape_hatch do
      AuditLog.where(action: "employee_w4#applied", record_id: election.id)
        .update_all([ "metadata = (metadata - 'pay_date') || jsonb_build_object('pay_period_ids', jsonb_build_array(?::bigint))", run.id ])
    end

    get "/api/v1/admin/employees/#{employee.id}/w4_summary", headers: headers
    row = response.parsed_body.dig("data", "elections").find { |item| item["id"] == election.id }
    expect(row["first_pay_date"]).to eq("2027-01-05")
  end

  it "lists the signed W-4 on the Documents tab and its events in Activity" do
    review, = sign_and_apply!
    election = employee.employee_w4_elections.find_by!(employee_change_request_id: review.id)

    get "/api/v1/admin/employees/#{employee.id}/signed_forms", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["data"]).to contain_exactly(a_hash_including(
      "form" => "w4", "review_id" => review.id, "status" => "applied", "channel" => W4SigningChannel::EMPLOYEE_APP,
      "effective_on" => election.effective_on.iso8601, "pdf" => true
    ))

    get "/api/v1/admin/record_activities/employees/#{employee.id}", headers: headers
    actions = response.parsed_body["data"].pluck("action")
    expect(actions).to include("employee_w4#submitted", "employee_w4#applied")
  end

  context "with a contractor's W-9 signed through an emailed link" do
    include W9SpecHelpers
    include OnboardingSlice2Helpers

    let(:contractor) do
      create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        first_name: "Dakota", last_name: "Synthetic", email: "dakota@example.test",
        ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
    end

    it "lists the signed W-9, then shows it applied, and a quarantined one never" do
      stub_w9_fingerprint_key!
      slice2_gates_on!(company, admin)
      review = TenantScope.with_company(company.id) do
        create_approved_w9_ceremony!
        slice2_sign_via_invite!(company, contractor, admin).review_request
      end

      get "/api/v1/admin/employees/#{contractor.id}/signed_forms", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["data"]).to contain_exactly(a_hash_including(
        "form" => "w9", "review_id" => review.id, "status" => "pending", "channel" => W4SigningChannel::EMAILED_LINK,
        "applied_at" => nil, "pdf" => true
      ))

      applied_at = Time.zone.parse("2026-12-23 10:00")
      review.update_columns(status: "applied", applied_at: applied_at, reviewed_at: applied_at, reviewed_by_id: admin.id)
      get "/api/v1/admin/employees/#{contractor.id}/signed_forms", headers: headers
      expect(response.parsed_body.dig("data", 0)).to include("status" => "applied", "applied_at" => applied_at.iso8601)

      get "/api/v1/admin/record_activities/employees/#{contractor.id}", headers: headers
      expect(response.parsed_body["data"].pluck("action")).to include("employee_w9#signed")

      # A W-9 quarantined as reaching the wrong person is never listed (only a pending one can be).
      review.update_columns(status: "pending", applied_at: nil, reviewed_at: nil, reviewed_by_id: nil)
      TenantScope.with_company(company.id) { W9Quarantine.quarantine!(review: review.reload, actor: admin) }
      get "/api/v1/admin/employees/#{contractor.id}/signed_forms", headers: headers
      expect(response.parsed_body["data"]).to be_empty

      # Its events leave the contractor's Activity too, while the audit rows stay.
      get "/api/v1/admin/record_activities/employees/#{contractor.id}", headers: headers
      actions = response.parsed_body["data"].pluck("action")
      expect(actions).not_to include("employee_w9#signed")
      expect(AuditLog.where(company_id: company.id, action: "employee_w9#signed",
        record_type: "EmployeeW9Submission", record_id: review.employee_w9_submission_id)).to exist

      # The exclusion covers W-9 events only: a W-4 event whose metadata happens to
      # reuse the quarantined review's and submission's ids stays listed.
      w4_log = TenantScope.with_company(company.id) do
        create(:audit_log, company: company, action: "employee_w4#signed", record_type: "EmployeeW9Submission",
          record_id: review.employee_w9_submission_id,
          metadata: { "employee_id" => contractor.id, "review_request_id" => review.id,
                      "submission_id" => review.employee_w9_submission_id })
      end
      get "/api/v1/admin/record_activities/employees/#{contractor.id}", headers: headers
      expect(response.parsed_body["data"].pluck("id")).to include(w4_log.id)
      expect(response.parsed_body["data"].pluck("action")).not_to include("employee_w9#signed")
    end
  end

  it "refuses the signed forms list to a client manager" do
    manager = create(:user, :with_client_assignment, company: company, organization: company.organization,
      role: "client", client_access_level: "manager", clerk_id: "clerk_w4online_manager")
    get "/api/v1/admin/employees/#{employee.id}/signed_forms",
      headers: bearer(manager.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
    expect(response).to have_http_status(:forbidden)
  end

  it "keeps another company's worker out of the signed forms list" do
    other = create(:employee, company: create(:company))
    get "/api/v1/admin/employees/#{other.id}/signed_forms", headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "says how a done Complete your W-4 task was signed" do
    switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: W4HrTasks::KEY)
    task = HrTaskWriter.seed!(employee: employee, task_key: W4HrTasks::COMPLETE, source_type: "employee_created",
      source_id: employee.id, module_switch_id: switch.id, due_on: Date.new(2026, 1, 20), due_basis: "Before first payday")
    sign_and_apply!
    expect(task.reload.status).to eq("done")

    get "/api/v1/admin/employees/#{employee.id}/hr_tasks", headers: headers
    expect(response).to have_http_status(:ok)
    row = response.parsed_body["tasks"].find { |item| item["task_key"] == W4HrTasks::COMPLETE }
    expect(row).to include("completed_via" => W4SigningChannel::EMPLOYEE_APP, "completed_signed_on" => "2026-02-01")
  end
end
