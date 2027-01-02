# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Client::PayrollRunReceipts", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company, demo: false, auto_create_fit_check: false, client_payroll_approval_required: true) }
  let!(:org_admin) { create(:user, organization: company.organization, company: company, role: "org_admin", name: "Secret Commit Staff") }
  let!(:calc_staff) { create(:user, organization: company.organization, company: company, role: "accountant", name: "Secret Calc Staff") }
  let!(:approve_staff) { create(:user, organization: company.organization, company: company, role: "manager", name: "Secret Approve Staff") }
  let!(:client_manager) { create(:user, :with_client_assignment, organization: company.organization, company: company, role: "client", client_access_level: "manager", name: "Client Manager Approver") }
  let!(:client_viewer) { create(:user, :with_client_assignment, organization: company.organization, company: company, role: "client", client_access_level: "viewer", name: "Client Viewer User") }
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
  end

  def auth_headers(user, target_company = company)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => target_company.id.to_s }
  end

  it "allows both client manager and viewer to read receipt JSON & PDF after switch-off, hides internal staff names, and hides voided runs" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2024, 1, 20, 14, 0, 0)) do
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
      # Use distinct review generator so we test generated_by visibility vs internal staff omission cleanly
      review_prep = create(:user, organization: company.organization, company: company, role: "manager", name: "Review Package Preparer")
      package.update_columns(generated_by_id: review_prep.id)
      PayrollReview::RevisionService.new(pay_period: period, actor: client_manager).approve!(
        approver: client_manager,
        recorded_by: client_manager,
        method: "client_portal",
        acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT,
        revision_id: package.id,
        notes: "Approved for payment"
      )
      PayPeriodLifecycleService.new(pay_period: period, actor: org_admin).commit!
      receipt = period.reload.payroll_run_receipt

      # Switch turned OFF — client can still read receipt & download PDF
      ModuleSwitch.turn_off!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause feature")

      [ client_manager, client_viewer ].each do |client_user|
        get "/api/v1/client/pay_periods/#{period.id}/receipt", headers: auth_headers(client_user)
        expect(response).to have_http_status(:ok)
        expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")

        body = response.parsed_body.fetch("receipt")
        expect(body.fetch("receipt_number")).to eq(receipt.receipt_number)
        expect(body.fetch("review_revision")).to eq(package.revision)
        expect(body.dig("approval", "generated_by_name")).to eq("Review Package Preparer")
        expect(body.dig("approval", "approved_by_name")).to eq("Client Manager Approver")
        expect(body.dig("approval", "approval_recorded_by_name")).to eq("Client Manager Approver")
        expect(body.dig("approval", "approval_method")).to eq("client_portal")
        expect(body.dig("approval", "approval_notes")).to eq("Approved for payment")
        expect(body.dig("lifecycle", "committed", "actor_name")).to eq("Cornerstone Payroll")
        expect(body.dig("lifecycle", "committed", "at_chst")).to end_with(" Guam time")
        expect(body.fetch("lifecycle")).not_to have_key("calculated")
        expect(body.fetch("lifecycle")).not_to have_key("staff_approved")
        expect(response.body).not_to include("Secret Calc Staff", "Secret Approve Staff", "Secret Commit Staff")

        expect do
          get "/api/v1/client/pay_periods/#{period.id}/receipt/pdf", headers: auth_headers(client_user)
        end.to change { AuditLog.where(action: "client_payroll_run_receipt#pdf", record_type: "PayrollRunReceipt", record_id: receipt.id).count }.by(1)

        expect(response).to have_http_status(:ok)
        expect(response.content_type).to include("application/pdf")
        expect(response.headers.fetch("Cache-Control")).to eq("private, no-store")
        expect(response.headers.fetch("X-Content-Type-Options")).to eq("nosniff")

        pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
        expect(pdf_text).to include(receipt.receipt_number, "Cornerstone Payroll", "Client Manager Approver", "Review Package Preparer")
        expect(pdf_text).not_to include("Secret Calc Staff", "Secret Approve Staff", "Secret Commit Staff")
      end

      # Voided pay periods are hidden from client endpoints (404)
      period.update_columns(correction_status: "voided", voided_at: Time.current)
      get "/api/v1/client/pay_periods/#{period.id}/receipt", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/client/pay_periods/#{period.id}/receipt/pdf", headers: auth_headers(client_viewer)
      expect(response).to have_http_status(:not_found)
    end
  end
end
