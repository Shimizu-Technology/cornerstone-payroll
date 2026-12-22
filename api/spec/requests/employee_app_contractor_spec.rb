# frozen_string_literal: true

require "rails_helper"

# Contractors get the employee app, set up like employees (Leon, Dec 22 2026):
# invited and signed up the same way (a business with its EIN), then shown as
# a contractor (1099) with nothing withheld. Real Clerk token checks, RLS guard on. Fictional people only.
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

  # A business contractor has an EIN and no SSN, so it can't answer date of
  # birth and SSN last 4. It answers with the business's full 9-digit EIN
  # instead, on the same emailed invite, under the same failure count and lock.
  describe "a business contractor (EIN on file, no SSN)" do
    let(:business) do
      create(:employee, :business_contractor, company: company, first_name: "Robin", last_name: "Synthetic",
        business_name: "Harbor Design LLC", email: "books@example.net", contractor_ein: "12-3456789")
    end

    def business_attempt(invite, ein)
      post_activation({ token: invite.token, ein: ein, email: business.email })
      response.parsed_body
    end

    let(:generic) { { "error" => Api::V1::EmployeePortal::ActivationsController::FAILED, "code" => "activation_failed" } }

    it "signs up with the business's full EIN and the emailed invite, then uses the app as a contractor" do
      invite = invite!(business, actor: staff)
      post_activation({ token: invite.token, ein: "12-3456789", email: business.email })
      expect_sign_up_started
      accept_clerk_invitation!("user_casey")
      get "/api/v1/auth/me", headers: bearer("user_casey")
      expect(response).to have_http_status(:ok), response.body
      link = invite.link.reload
      expect(link).to be_active

      get "/api/v1/employee/context", headers: app_headers(link)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("worker_type" => "1099")
    end

    it "takes the EIN typed with spaces or a spaced dash" do
      [ "12 3456789", " 12 - 3456789 " ].each_with_index do |typed, index|
        other = create(:employee, :business_contractor, company: company, business_name: "Typed EIN #{index} LLC",
          email: "typed#{index}@example.net", contractor_ein: format("%02d-3456789", 20 + index))
        invite = invite!(other, actor: staff)
        post_activation({ token: invite.token, ein: typed.sub("12", (20 + index).to_s), email: other.email })
        expect_sign_up_started
      end
    end

    it "counts a wrong EIN like any wrong detail, and locks the invite for 24 hours after five" do
      invite = invite!(business, actor: staff)
      4.times { expect(business_attempt(invite, "123456780")).to eq(generic) }
      expect(invite.link.reload).to have_attributes(failed_activation_attempts: 4, activation_locked_until: nil)

      expect(business_attempt(invite, "123456780")).to eq(generic)
      link = invite.link.reload
      expect(link.activation_locked_until).to be_within(1.minute).of(24.hours.from_now)
      expect(link_audits(link, "activation_locked").count).to eq(1)

      # Locked: even the right EIN gets the same answer, and nothing starts.
      expect(business_attempt(invite, "12-3456789")).to eq(generic)
      expect(link.reload.user).to be_nil
      expect(clerk_invitations).to be_empty
    end

    it "never takes date of birth and SSN last 4 on a business invite" do
      invite = invite!(business, actor: staff)
      post_activation({ token: invite.token, date_of_birth: "1988-05-02", ssn_last4: "6789", email: business.email })
      expect(response.parsed_body).to eq(generic)
      expect(invite.link.reload.failed_activation_attempts).to eq(1)
    end

    it "refuses the EIN path on an individual contractor's invite, even with an EIN on file, and counts the try" do
      contractor.update_columns(contractor_ein: "12-3456789")
      invite = invite!(contractor, actor: staff)
      post_activation({ token: invite.token, ein: "12-3456789", email: contractor.email })
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(generic)
      expect(invite.link.reload.failed_activation_attempts).to eq(1)
      expect(clerk_invitations).to be_empty

      # The person's own details still work.
      post_activation(activation_params(contractor, token: invite.token))
      expect_sign_up_started
    end

    it "asks staff for the EIN in plain words before inviting a business with none on file" do
      business.update_columns(contractor_ein: nil)
      expect { invite!(business, actor: staff) }.to raise_error(EmployeeLinks::Error,
        "Add the business's 9-digit EIN before inviting this contractor to the employee app. A business signs up with its EIN.")
      expect(EmployeeAccountLink.where(employee_id: business.id)).to be_empty
    end

    it "fails sign-up the usual way if the EIN is removed after the invite went out" do
      invite = invite!(business, actor: staff)
      business.update_columns(contractor_ein: nil)
      expect(business_attempt(invite, "12-3456789")).to eq(generic)
      expect(clerk_invitations).to be_empty
    end
  end
end
