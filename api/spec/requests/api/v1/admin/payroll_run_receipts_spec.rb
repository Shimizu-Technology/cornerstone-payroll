# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayrollRunReceipts", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company, demo: false, auto_create_fit_check: false, client_payroll_approval_required: true) }
  let!(:org_admin) { create(:user, organization: company.organization, company: company, role: "org_admin", name: "Admin Operator") }
  let!(:accountant) { create(:user, organization: company.organization, company: company, role: "accountant", name: "Accountant Operator") }
  let!(:calc_staff) { create(:user, organization: company.organization, company: company, role: "accountant", name: "Internal Calculator") }
  let!(:approve_staff) { create(:user, organization: company.organization, company: company, role: "manager", name: "Internal Approver") }
  let!(:client_manager) { create(:user, :with_client_assignment, organization: company.organization, company: company, role: "client", client_access_level: "manager", name: "Client Manager") }
  let!(:employee) { create(:employee, company: company, pay_rate: 25, pay_frequency: "biweekly", allowances: 0) }

  around do |example|
    original = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    original.nil? ? ENV.delete("E2E_TEST_MODE") : ENV["E2E_TEST_MODE"] = original
  end

  before do
    create(:tax_table)
    create(:company_assignment, user: accountant, company: company)
  end

  def auth_headers(user, target_company = company)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => target_company.id.to_s }
  end

  def commit_with_receipt!
    switch = ModuleSwitch.turn_on!(
      company,
      ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
      actor: org_admin,
      expected_id: nil,
      checks: {}
    )
    period = create(
      :pay_period,
      :calculated,
      company: company,
      calculated_by_id: calc_staff.id,
      calculated_at: Time.current - 30.minutes
    )
    item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
    PayrollCalculator.for(employee, item).calculate
    item.save!

    PayPeriodLifecycleService.new(pay_period: period, actor: approve_staff).approve!
    package = period.payroll_review_packages.current.first
    PayrollReview::RevisionService.new(pay_period: period, actor: client_manager).approve!(
      approver: client_manager,
      recorded_by: client_manager,
      method: "client_portal",
      acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT,
      revision_id: package.id,
      notes: "Confirmed"
    )
    PayPeriodLifecycleService.new(pay_period: period, actor: org_admin).commit!
    [ period.reload, switch ]
  end

  it "returns the full staff receipt JSON and PDF even after switch-off, including VOIDED banner when voided and access audit" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 14, 0, 0)) do
      period, switch = commit_with_receipt!
      receipt = period.payroll_run_receipt
      expect(receipt).to be_present

      # Turn module switch OFF — receipt remains readable!
      ModuleSwitch.turn_off!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause feature")

      get "/api/v1/admin/pay_periods/#{period.id}/receipt", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")
      body = response.parsed_body.fetch("receipt")
      expect(body.fetch("receipt_number")).to eq(receipt.receipt_number)
      expect(body.dig("lifecycle", "calculated", "actor_name")).to eq("Internal Calculator")
      expect(body.dig("lifecycle", "staff_approved", "actor_name")).to eq("Internal Approver")
      expect(body.dig("lifecycle", "committed", "actor_name")).to eq("Admin Operator")
      expect(body.dig("approval", "approval_method")).to eq("client_portal")
      expect(body.dig("approval", "approved_by_name")).to eq("Client Manager")
      expect(body.fetch("voided")).to be(false)
      expect(body).not_to have_key("staff_notification_plan")

      # Void the pay period — staff receipt JSON and PDF show prominent VOIDED banner
      period.update_columns(correction_status: "voided", voided_at: Time.current)

      get "/api/v1/admin/pay_periods/#{period.id}/receipt", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      voided_body = response.parsed_body.fetch("receipt")
      expect(voided_body.fetch("voided")).to be(true)
      expect(voided_body.fetch("void_banner")).to include("VOIDED on", "Guam time")

      expect do
        get "/api/v1/admin/pay_periods/#{period.id}/receipt/pdf", headers: auth_headers(accountant)
      end.to change { AuditLog.where(action: "payroll_run_receipt#pdf", record_type: "PayrollRunReceipt", record_id: receipt.id).count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")
      expect(response.headers.fetch("X-Content-Type-Options")).to eq("nosniff")

      pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
      expect(pdf_text).to include(receipt.receipt_number, "VOIDED on", "Internal Calculator", "Internal Approver", "Admin Operator")
    end
  end

  it "returns 404 when no receipt exists and 403 for client users" do
    period = create(:pay_period, :committed, company: company)

    get "/api/v1/admin/pay_periods/#{period.id}/receipt", headers: auth_headers(accountant)
    expect(response).to have_http_status(:not_found)

    get "/api/v1/admin/pay_periods/#{period.id}/receipt", headers: auth_headers(client_manager)
    expect(response).to have_http_status(:forbidden)
  end
end
