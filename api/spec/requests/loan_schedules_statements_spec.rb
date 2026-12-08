# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Scheduled loan notes in employee portal and AIRE statements", type: :request do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Synthetic Demo Co") }
  let(:actor) { create(:user, company: company, name: "Synthetic Admin") }
  let(:employee) { create(:employee, company: company, first_name: "Taylor", last_name: "Ng", pay_rate: 30, ssn_encrypted: "123-45-6789") }
  let(:worker) { create(:user, role: :portal_employee, company: company, clerk_id: "user_taylor_loan") }
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", shared_secret: "aire-loan-secret") }
  let(:worker_uuid) { SecureRandom.uuid }
  let(:activation) { schedule_activation!(company, actor) }
  let(:period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
      pay_date: Date.new(2026, 12, 31), committed_at: Time.zone.local(2026, 12, 31, 9))
  end
  let(:item) do
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      hours_worked: 80, pay_rate: 30, gross_pay: 2400, net_pay: 1800,
      withholding_tax: 200, social_security_tax: 148.80, medicare_tax: 34.80,
      total_deductions: 150, payment_delivery_method: "direct_deposit")
  end

  before do
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { "employee_portal" => { "features" => { "stubs" => true } } }
    )
    activate_employee_app!(company)
    TimeTrackingEmployeeMapping.create!(
      company: company, time_tracking_source: source, employee: employee,
      source_user_id: "aire-#{employee.id}", source_user_uuid: worker_uuid
    )

    truck_type = DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    @truck_loan = scheduled_loan!(employee, actor: actor, name: "Truck loan", deduction_type: truck_type, payment_amount: 100)
    item.payroll_item_deductions.create!(deduction_type: truck_type, employee_loan: @truck_loan, category: "post_tax", label: "Truck loan", amount: 150)

    frozen_schedule_line!(item: item, loan: @truck_loan, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])

    bytes = PayStubGenerator.new(item, employee_copy: true).generate
    @document = EmployeeDocument.create!(
      company_id: company.id, payroll_item: item, revision: 1, status: "posted",
      storage_key: "employee_documents/test/#{item.id}-1.pdf",
      sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current, payment_line: "Direct deposit"
    )
  end

  it "includes loan_notes in the employee app statement detail while leaving AIRE JSON untouched" do
    get "/api/v1/employee/statements/#{@document.id}",
      headers: bearer("user_taylor_loan").merge("X-Employee-Link-Id" => link.id.to_s)
    expect(response).to have_http_status(:ok)
    employee_body = response.parsed_body
    expect(employee_body["loan_notes"]).to eq([
      {
        "employee_loan_id" => @truck_loan.id,
        "loan_name" => "Truck loan",
        "deduction_label" => "Truck loan",
        "kind" => "deduction",
        "lines" => [ "Includes $50.00 carried from Nov 25, 2026" ]
      }
    ])

    get "/api/v1/integrations/time_payroll/workers/#{worker_uuid}/statements/#{item.id}",
      headers: { "X-Shared-Secret" => "aire-loan-secret" }
    expect(response).to have_http_status(:ok)
    aire_body = response.parsed_body
    expect(aire_body).not_to have_key("loan_notes")
    expect(aire_body["deductions"]).to eq([
      { "label" => "Truck loan", "amount" => "150.00", "ytd" => "150.00" }
    ])

    get "/api/v1/integrations/time_payroll/workers/#{worker_uuid}/statements/#{item.id}/pdf",
      headers: { "X-Shared-Secret" => "aire-loan-secret" }
    expect(response).to have_http_status(:ok)
    aire_pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(aire_pdf_text).to include("Includes $50.00 carried from Nov 25, 2026")
  end
end
