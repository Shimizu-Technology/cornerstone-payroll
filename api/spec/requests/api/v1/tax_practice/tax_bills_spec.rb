# frozen_string_literal: true

require "rails_helper"

# p2.57: a bill made on a Tax return, all the way to the client paying it, by
# the person who can bill, with the RLS context guard on (production) and off
# (local and test sites, where the invoice page used to answer "not found").
# The list of Tax bills is theirs alone: Payroll's list stays as it was.
RSpec.describe "Tax bills from return to payment", type: :request do
  let(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:book) { organization.finance_books.find_by!(is_default: true) }
  let(:billing_admin) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_bills_admin") }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_bills_preparer") }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: "admin", clerk_id: "user_bills_payroll_admin") }
  let!(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Rosa", last_name: "Demo") }
  end
  let!(:tax_return) do
    as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, base_fee_cents: 15_000) }
  end
  let(:return_path) { "/api/v1/tax_practice/returns/#{tax_return.id}" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(billing_admin, organization)
    tax_grant!(preparer, organization)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Tax bills spec")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def sign_in(user)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    tax_sign_in(user).merge("X-Finance-Book-Id" => book.id.to_s)
  end

  %w[off raise].each do |mode|
    it "makes, opens, issues, sends and gets paid for a bill, then shows it on the return (guard #{mode})" do
      allow(RlsContextGuard).to receive(:mode).and_return(mode)
      headers = sign_in(billing_admin)

      post "#{return_path}/invoice_link", headers: headers, as: :json
      expect(response).to have_http_status(:created), response.body
      invoice_id = response.parsed_body.dig("invoice_link", "invoice_id")
      invoice_path = "/api/v1/admin/invoices/#{invoice_id}"

      get invoice_path, headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("invoice")).to include("base_status" => "draft")

      post "#{invoice_path}/issue", headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "#{invoice_path}/record_delivery", headers: headers, params: { channel: "hand_delivery" }, as: :json
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/tax_practice/bills", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("bills").sole).to include("invoice_id" => invoice_id, "sent" => true, "status" => "open",
        "total" => "150.0", "balance_due" => "150.0", "finance_book_id" => book.id,
        "tax_return" => include("id" => tax_return.id, "client_name" => "Demo, Rosa", "bill_shared" => false))

      payment = { amount: "100.00", received_on: PayrollBusinessClock.today.iso8601, payment_method: "check",
        request_key: SecureRandom.hex(16) }
      post "#{invoice_path}/payments", headers: headers, as: :json, params: payment
      expect(response).to have_http_status(:created), response.body
      payment_id = response.parsed_body.fetch("payment_id")

      # The answer got lost and the form was sent again, written a little differently: still one payment.
      [ payment, payment.merge(amount: "100", reference_number: " ") ].each do |again|
        post "#{invoice_path}/payments", headers: headers, as: :json, params: again
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("payment_id" => payment_id, "repeated" => true)
        expect(response.parsed_body.fetch("invoice")).to include("payments" => [ include("id" => payment_id, "amount" => 100.0) ])
      end

      # Anything really changed is refused, so nobody thinks the change was saved.
      { amount: "50.00", received_on: (PayrollBusinessClock.today - 1).iso8601, payment_method: "cash", reference_number: "1042" }.each do |field, value|
        post "#{invoice_path}/payments", headers: headers, as: :json, params: payment.merge(field => value)
        expect(response).to have_http_status(:conflict), "#{field}: #{response.body}"
        expect(response.parsed_body).to include("code" => "payment_already_recorded", "payment_id" => payment_id,
          "error" => "$100.00 was already recorded from this form. If that’s wrong, reverse it under Payments and credits, then record it again.")
        expect(response.parsed_body.fetch("invoice")).to include("payments" => [ include("id" => payment_id, "amount" => 100.0, "payment_method" => "check") ])
      end
      expect(InvoicePayment.where(invoice_id: invoice_id).count).to eq(1)

      # Without a key, each one is its own payment, as before.
      unkeyed = payment.except(:request_key).merge(amount: "1.00")
      2.times { post "#{invoice_path}/payments", headers: headers, as: :json, params: unkeyed }
      expect(response).to have_http_status(:created), response.body
      InvoicePayment.where(invoice_id: invoice_id, request_key: nil).find_each do |extra|
        InvoicePaymentService.reverse!(payment: extra, actor: billing_admin, reason: "Sample")
      end

      post "#{return_path}/invoice_link/sync_payment", headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("return")).to include("amount_paid_cents" => 10_000)

      get "#{return_path}/payments", headers: headers
      expect(response.parsed_body).to include("recorded_on" => "invoice", "amount_paid_cents" => 10_000, "balance_due_cents" => 5_000,
        "payments" => [])

      # Payroll's own list still leaves it out.
      get "/api/v1/admin/invoices", headers: headers
      expect(response.parsed_body.fetch("invoices")).to eq([])
    ensure
      key = Invoice.find_by(id: invoice_id)&.primary_artifact&.storage_key
      R2StorageService.new.delete(key) if key
    end
  end

  it "lists bills only for the person who can bill, and only this firm's" do
    post "#{return_path}/invoice_link", headers: sign_in(billing_admin), as: :json
    linked = response.parsed_body.dig("invoice_link", "invoice_id")
    delete "#{return_path}/invoice_link", headers: sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:ok)

    # An unlinked bill still needs finding.
    get "/api/v1/tax_practice/bills", headers: sign_in(billing_admin)
    expect(response.parsed_body.fetch("bills").sole).to include("invoice_id" => linked, "tax_return" => nil)

    get "/api/v1/tax_practice/bills", headers: sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "firm_billing_required")
    get "/api/v1/tax_practice/bills", headers: sign_in(payroll_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")

    other = create(:organization)
    other_company = create(:company, organization: other)
    other_admin = create(:user, organization: other, company: other_company, role: "org_admin", clerk_id: "user_bills_other")
    tax_workspace_on!(other)
    tax_grant!(other_admin, other)
    OrganizationEntitlement.create!(organization: other, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Tax bills spec")
    get "/api/v1/tax_practice/bills", headers: sign_in(other_admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("bills")).to eq([])
  end
end
