# frozen_string_literal: true

require "rails_helper"

# p1.06: the client portal is part of Portals & HR. While a company's plan is
# enforced without it, every client write answers 403 module_not_entitled;
# reads, read receipts and C-05 commit receipts keep working. The write sweep
# reads the routes, so a new client write endpoint is covered without editing
# this spec.
RSpec.describe "Client portal entitlement enforcement", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization, demo: false, auto_create_fit_check: false, client_payroll_approval_required: true) }
  let!(:org_admin) { create(:user, organization: organization, company: company, role: "org_admin") }
  let!(:owner) { create(:user, organization: organization, company: company, role: "super_admin") }
  let!(:manager) { create(:user, :with_client_assignment, organization: organization, company: company, role: "client", client_access_level: "manager") }
  let!(:department) { create(:department, company: company) }
  let!(:employee) { create(:employee, company: company, department: department, pay_rate: 25, pay_frequency: "biweekly", allowances: 0) }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: owner, reason: "Assign the spec plan") }

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  def headers(user = manager)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => company.id.to_s }
  end

  def assign!(plan_key, mode: "enforced")
    assigner.assign_company!(company: company, plan_key: plan_key, enforcement_mode: mode)
  end

  def expect_not_entitled(label)
    expect(response).to have_http_status(:forbidden), "#{label} answered #{response.status}: #{response.body}"
    expect(response.parsed_body).to include("code" => "module_not_entitled", "module_key" => "company.portals_and_hr"), label
  end

  def client_write_routes
    Rails.application.routes.routes.filter_map do |route|
      path = route.path.spec.to_s.delete_suffix("(.:format)")
      verbs = route.verb.to_s.split("|").reject { |verb| %w[GET HEAD].include?(verb) || verb.empty? }
      next unless path.start_with?("/api/v1/client/") && verbs.any?

      action = "#{route.defaults[:controller]}##{route.defaults[:action]}"
      filled = path.gsub(/:company_id/, company.id.to_s).gsub(/:employee_id/, employee.id.to_s)
        .gsub(/:operation/, "invite").gsub(/:id/, path.include?("departments") ? department.id.to_s : "1")
        .gsub(/:[a-z_]+/, "1")
      verbs.map { |verb| [ verb.downcase.to_sym, filled, action ] }
    end.flatten(1).uniq
  end

  it "refuses every client write endpoint while enforced without Portals & HR" do
    assign!("base")
    routes = client_write_routes
    expect(routes.map(&:last)).to include(
      "api/v1/client/portal_threads#create", "api/v1/client/portal_threads#update", "api/v1/client/portal_messages#create",
      "api/v1/client/documents#create", "api/v1/client/documents#destroy", "api/v1/client/pay_periods#approve_review",
      "api/v1/client/payroll_submission_periods#submissions", "api/v1/client/payroll_submission_periods#decision",
      "api/v1/client/employees#create", "api/v1/client/employees#update", "api/v1/client/departments#create"
    )

    routes.each do |verb, path, action|
      next if ClientPortalAccess::VIEWER_WRITES.include?(action)

      public_send(verb, path, headers: headers, params: {}, as: :json)
      expect_not_entitled("#{verb.upcase} #{path} (#{action})")
    end
    expect(ClientPortalThread.where(company: company)).to be_empty
    expect(ClientDocument.where(company: company)).to be_empty
    expect(Department.where(company: company).count).to eq(1)
  end

  it "refuses a view-only client's messages too where the plan has no portal, and takes them where it does" do
    viewer = create(:user, :with_client_assignment, organization: organization, company: company, role: "client", client_access_level: "viewer")
    message = { subject: "A question", body: "When is payday?" }
    assign!("base")
    post "/api/v1/client/portal_threads", headers: headers(viewer), params: message, as: :json
    expect_not_entitled("viewer message")
    expect(ClientPortalThread.where(company: company)).to be_empty

    assign!("base", mode: "advisory")
    post "/api/v1/client/portal_threads", headers: headers(viewer), params: message, as: :json
    expect(response).to have_http_status(:created), response.body
  end

  it "refuses thread, message and document writes on real records but keeps reads and read receipts" do
    thread = create(:client_portal_thread, company: company, created_by: manager)
    create(:client_portal_message, client_portal_thread: thread, company: company, author: manager)
    document = create(:client_document, company: company, uploaded_by: manager)
    assign!("base")

    post "/api/v1/client/portal_threads", params: { subject: "Payroll", body: "Hello" }, headers: headers, as: :json
    expect_not_entitled("thread create")
    post "/api/v1/client/portal_threads/#{thread.id}/messages", params: { body: "Reply" }, headers: headers, as: :json
    expect_not_entitled("message create")
    patch "/api/v1/client/portal_threads/#{thread.id}", params: { subject: "Renamed" }, headers: headers, as: :json
    expect_not_entitled("thread rename")
    delete "/api/v1/client/documents/#{document.id}", headers: headers, as: :json
    expect_not_entitled("document delete")
    expect(thread.reload.messages.count).to eq(1)
    expect(document.reload).to be_present

    %W[/api/v1/client/portal_threads /api/v1/client/documents /api/v1/client/pay_periods /api/v1/client/employees].each do |path|
      get path, headers: headers
      expect(response).to have_http_status(:ok), "GET #{path} answered #{response.status}"
    end

    post "/api/v1/client/documents/#{document.id}/opened", headers: headers, as: :json
    expect(response).to have_http_status(:no_content), response.body
    get "/api/v1/client/portal_threads/#{thread.id}", headers: headers
    shown = response.parsed_body.fetch("data")
    post "/api/v1/client/portal_threads/#{thread.id}/mark_read", headers: headers, as: :json,
      params: { foreground: true, display_token: shown.fetch("display_token"), displayed_message_ids: shown.fetch("messages").pluck("id") }
    expect(response).to have_http_status(:ok), response.body
  end

  it "re-checks terminate and rehire inside the company lock when the plan changes after the pre-check" do
    terminated = create(:employee, company: company, department: department, status: "terminated",
      termination_date: PayrollBusinessClock.today - 30)
    assign!("base")
    # The plan was downgraded after the before_action passed.
    allow_any_instance_of(Api::V1::Client::EmployeesController).to receive(:refuse_unentitled_client_portal_write!)
    expect(PlatformEntitlements).to receive(:require_module!).twice
      .with(having_attributes(id: company.id), "company.portals_and_hr").and_call_original

    post "/api/v1/client/employees/#{employee.id}/terminate", headers: headers, as: :json,
      params: { reason_category: EmployeeStatusEvent::TERMINATION_REASONS.first, effective_date: PayrollBusinessClock.today.iso8601 }
    expect_not_entitled("terminate")
    post "/api/v1/client/employees/#{terminated.id}/rehire", headers: headers, as: :json,
      params: { effective_date: PayrollBusinessClock.today.iso8601 }
    expect_not_entitled("rehire")
    expect(employee.reload.status).to eq("active")
    expect(terminated.reload.status).to eq("terminated")
  end

  it "keeps advisory and entitled companies writing" do
    post "/api/v1/client/portal_threads", params: { subject: "Legacy", body: "Hello" }, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body

    assign!("base", mode: "advisory")
    post "/api/v1/client/portal_threads", params: { subject: "Advisory", body: "Hello" }, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body

    assign!("portals_hr")
    post "/api/v1/client/portal_threads", params: { subject: "Entitled", body: "Hello" }, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(ClientPortalThread.where(company: company).count).to eq(3)
  end

  it "keeps C-05 commit receipts readable after a downgrade" do
    create(:tax_table)
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 14, 0, 0)) do
      ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: org_admin, expected_id: nil, checks: {})
      period = create(:pay_period, :calculated, company: company, calculated_by_id: org_admin.id, calculated_at: Time.current - 30.minutes)
      item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      approver = create(:user, organization: organization, company: company, role: "manager")
      PayPeriodLifecycleService.new(pay_period: period, actor: approver).approve!
      package = period.payroll_review_packages.current.first
      PayrollReview::RevisionService.new(pay_period: period, actor: manager).approve!(
        approver: manager, recorded_by: manager, method: "client_portal",
        acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: package.id, notes: "Approved"
      )
      PayPeriodLifecycleService.new(pay_period: period, actor: org_admin).commit!
      receipt = period.reload.payroll_run_receipt
      expect(receipt).to be_present

      assign!("base")
      get "/api/v1/client/pay_periods/#{period.id}/receipt", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("receipt", "receipt_number")).to eq(receipt.receipt_number)
      get "/api/v1/client/pay_periods/#{period.id}/receipt/pdf", headers: headers
      expect(response).to have_http_status(:ok)
      get "/api/v1/client/pay_periods/#{period.id}", headers: headers
      expect(response).to have_http_status(:ok)

      post "/api/v1/client/pay_periods/#{period.id}/request_changes", params: { note: "Too late" }, headers: headers, as: :json
      expect_not_entitled("request changes")
    end
  end
end
