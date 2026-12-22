# frozen_string_literal: true

require "rails_helper"

# Contractors get the employee app, set up like employees (Leon, Dec 22 2026):
# invited and signed up the same way, then shown as a contractor (1099) with
# nothing withheld. Real Clerk token checks, RLS guard on. Fictional people only.
RSpec.describe "Contractors in the employee app", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Studio") }
  let(:staff) { create(:user, role: :admin, company: company) }
  let(:contractor) do
    create(:employee, :contractor, company: company, first_name: "Casey", last_name: "Synthetic",
      email: "casey.own@example.net", date_of_birth: Date.new(1988, 5, 2), pay_rate: 500)
  end
  let(:stored) { {} }
  let(:storage) { instance_double(R2StorageService) }

  before do
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { "employee_portal" => { "features" => { "stubs" => true, "tax_forms" => true } } }
    )
    activate_employee_app!(company)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:download) { |key| stored[key] }
  end

  def app_headers(link)
    bearer("user_casey").merge("X-Employee-Link-Id" => link.id.to_s)
  end

  def contractor_stub!(person)
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14),
      pay_date: Date.new(2026, 11, 20), committed_at: Time.zone.local(2026, 11, 18))
    item = create(:payroll_item, pay_period: period, employee: person, employment_type: "contractor", pay_rate: 500,
      hours_worked: 0, gross_pay: 500, net_pay: 500, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0,
      payment_delivery_method: "direct_deposit")
    bytes = "%PDF-1.4 contractor stub #{item.id}"
    key = "employee_documents/test/#{item.id}-1.pdf"
    stored[key] = bytes.b
    EmployeeDocument.create!(company_id: company.id, payroll_item: item, revision: 1, status: "posted", storage_key: key,
      sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current, payment_line: "Direct deposit")
  end

  it "invites an individual contractor, who signs up and sees contractor pay with no taxes withheld" do
    invite = invite!(contractor, actor: staff)
    post_activation(activation_params(contractor, token: invite.token))
    expect_sign_up_started
    accept_clerk_invitation!("user_casey")
    get "/api/v1/auth/me", headers: bearer("user_casey")
    expect(response).to have_http_status(:ok)
    link = invite.link.reload
    expect(link).to be_active

    get "/api/v1/employee/context", headers: app_headers(link)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("first_name" => "Casey", "worker_type" => "1099")
    # A contractor has no W-4, so no withholding screen.
    expect(response.parsed_body.fetch("features")).to include("stubs" => true, "tax_forms" => true)
    expect(response.parsed_body.fetch("features")).not_to have_key("withholding")

    get "/api/v1/employee/job", headers: app_headers(link)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("job", "worker_type")).to eq("1099")

    document = contractor_stub!(contractor)
    get "/api/v1/employee/statements", headers: app_headers(link)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("statements").map { |row| row.fetch("id").to_s }).to eq([ document.id.to_s ])

    get "/api/v1/employee/statements/#{document.id}", headers: app_headers(link)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("taxes")).to eq([])
    expect(response.parsed_body.fetch("earnings").map { |row| row.fetch("label") }).to eq([ "Contract Fee" ])
    expect(response.parsed_body).to include("gross_pay" => "500.00", "net_pay" => "500.00")

    # No W-2GU for a contractor: an empty list, not an error.
    get "/api/v1/employee/tax_forms", headers: app_headers(link)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to eq("tax_forms" => [])
  end

  it "asks for a date of birth before inviting a contractor, because sign-up checks it" do
    contractor.update_columns(date_of_birth: nil)
    expect { invite!(contractor, actor: staff) }.to raise_error(EmployeeLinks::Error,
      "Add a date of birth before inviting this contractor to the employee app.")
    expect(EmployeeAccountLink.where(employee_id: contractor.id)).to be_empty
  end

  it "refuses a business contractor, who has an EIN and no SSN to sign up with" do
    business = create(:employee, :business_contractor, company: company, email: "books@example.net", contractor_ein: "12-3456789")
    expect { invite!(business, actor: staff) }.to raise_error(EmployeeLinks::Error, EmployeeLinks::InviteEligibility::BUSINESS_CONTRACTOR_MESSAGE)
    expect(EmployeeAccountLink.where(employee_id: business.id)).to be_empty
  end
end
