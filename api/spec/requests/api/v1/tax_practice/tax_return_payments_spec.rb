# frozen_string_literal: true

require "rails_helper"

# p2.57: payments listed on a Tax return. amount_paid_cents stays the whole
# total: "Paid before" plus what is recorded here, or, with a linked invoice,
# what the invoice was paid, never both.
RSpec.describe "Api::V1::TaxPractice::TaxReturnPayments", type: :request do
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_payments_preparer", name: "Joel Demo") }
  let!(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Rosa", last_name: "Demo") }
  end
  let!(:tax_return) { return!(base_fee_cents: 40_000) }
  let(:path) { "/api/v1/tax_practice/returns/#{tax_return.id}/payments" }
  let(:today) { PayrollBusinessClock.today }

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
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def return!(**attributes)
    as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, **attributes) }
  end

  def headers
    @headers ||= tax_sign_in(preparer)
  end

  def record!(amount_cents: 25_000, key: SecureRandom.hex(16), **attributes)
    post path, headers: headers, as: :json, params: { payment: { amount_cents: amount_cents, received_on: today.iso8601,
      payment_method: "cash", request_key: key }.merge(attributes) }
  end

  def total
    as_tax_staff(organization) { tax_return.reload.amount_paid_cents }
  end

  it "records a cash payment with its receipt number, and the total follows" do
    record!(reference: " 1042 ", note: "Paid at the front desk")
    expect(response).to have_http_status(:created), response.body
    body = response.parsed_body
    expect(body).to include("amount_paid_cents" => 25_000, "paid_before_cents" => 0, "recorded_cents" => 25_000,
      "balance_due_cents" => 15_000, "payment_status" => "partially_paid", "recorded_on" => "return")
    expect(body.fetch("payments").sole).to include("amount_cents" => 25_000, "payment_method" => "cash", "reference" => "1042",
      "note" => "Paid at the front desk", "received_on" => today.iso8601, "recorded_by" => "Joel Demo", "removed_at" => nil)

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_type: "TaxReturnPayment",
      tax_client_id: client.id)
    expect(entry.metadata.to_json).not_to match(/25000|1042|front desk/)
    expect(as_tax_staff(organization) { tax_return.workflow_events.order(:id).last }).to have_attributes(event_type: "payment_updated")

    record!(amount_cents: 15_000, payment_method: "check", reference: "889")
    expect(response.parsed_body).to include("amount_paid_cents" => 40_000, "payment_status" => "paid", "balance_due_cents" => 0)
  end

  it "keeps an amount from before payments were listed as Paid before, and never counts it twice" do
    as_tax_staff(organization) { tax_return.update!(amount_paid_cents: 10_000, payment_notes: "Paid at drop-off") }

    get path, headers: headers
    expect(response.parsed_body).to include("payments" => [], "paid_before_cents" => 10_000, "amount_paid_cents" => 10_000,
      "payment_notes" => "Paid at drop-off")

    record!(amount_cents: 25_000)
    expect(response.parsed_body).to include("paid_before_cents" => 10_000, "recorded_cents" => 25_000, "amount_paid_cents" => 35_000)

    patch "#{path}/paid_before", headers: headers, as: :json, params: { paid_before_cents: 5_000, expected_cents: 10_000 }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("paid_before_cents" => 5_000, "amount_paid_cents" => 30_000)

    # Someone else's correction since the page loaded is never overwritten.
    patch "#{path}/paid_before", headers: headers, as: :json, params: { paid_before_cents: 0, expected_cents: 10_000 }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payment_changed")
    expect(total).to eq(30_000)
  end

  it "records a repeated request once" do
    key = SecureRandom.hex(16)
    record!(key: key)
    record!(key: key)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("payments").size).to eq(1)
    expect(total).to eq(25_000)
  end

  it "answers a changed resend with what was saved, and records nothing more" do
    key = SecureRandom.hex(16)
    record!(amount_cents: 10_000, key: key)
    expect(response.parsed_body.fetch("payment")).to include("amount_cents" => 10_000)

    [ { amount_cents: 15_000 }, { amount_cents: 10_000, payment_method: "check" }, { amount_cents: 10_000, reference: "1042" },
      { amount_cents: 10_000, received_on: (today - 1).iso8601 } ].each do |changed|
      record!(key: key, **changed)
      expect(response).to have_http_status(:conflict), changed.inspect
      expect(response.parsed_body).to include("code" => "payment_already_recorded",
        "error" => "$100.00 was already recorded. Remove it to change it.", "payment" => include("amount_cents" => 10_000))
    end
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 409)
    expect([ tax_audit_entries.last.reason, tax_audit_entries.last.metadata.to_json ].join).not_to match(/\$|100\.00/)

    record!(amount_cents: 10_000, key: key)
    expect(response).to have_http_status(:ok)
    expect(total).to eq(10_000)

    post "#{path}/#{response.parsed_body.dig("payment", "id")}/remove", headers: headers, as: :json, params: { reason: "Typed twice" }
    record!(amount_cents: 10_000, key: key)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("$100.00 was recorded and then removed. Close this and record it again.")
    expect(total).to eq(0)
  end

  it "removes a payment with a reason, keeps the line, and takes it off the total once" do
    as_tax_staff(organization) { tax_return.update!(amount_paid_cents: 10_000) }
    record!
    id = response.parsed_body.fetch("payments").sole.fetch("id")

    post "#{path}/#{id}/remove", headers: headers, as: :json
    expect(response.parsed_body).to include("code" => "payment_reason_required")
    expect(total).to eq(35_000)

    2.times do
      post "#{path}/#{id}/remove", headers: headers, as: :json, params: { reason: "Typed twice" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("amount_paid_cents" => 10_000, "paid_before_cents" => 10_000, "recorded_cents" => 0)
    end
    expect(response.parsed_body.fetch("payments").sole).to include("removal_reason" => "Typed twice", "removed_by" => "Joel Demo")
  end

  it "refuses an amount, day, kind or waived fee that can't be right, in plain words" do
    {
      { amount_cents: 0 } => "Enter an amount above 0.",
      { amount_cents: 12.5 } => "Enter an amount above 0.",
      { received_on: (today + 1).iso8601 } => "Enter the day it was paid. It can't be in the future.",
      { received_on: "" } => "Enter the day it was paid. It can't be in the future.",
      { payment_method: "crypto" } => "Choose how it was paid."
    }.each do |attributes, message|
      record!(**attributes)
      expect(response).to have_http_status(:unprocessable_content), attributes.inspect
      expect(response.parsed_body).to include("code" => "payment_invalid", "error" => message)
    end
    expect(total).to eq(0)

    as_tax_staff(organization) { tax_return.update!(payment_status: "waived") }
    record!
    expect(response.parsed_body).to include("code" => "payment_fee_waived")
  end

  it "leaves payments on the invoice when there is one, and refuses an invoice when payments are here" do
    book = organization.finance_books.find_by!(is_default: true)
    invoice = create(:invoice, :with_line_item, company: nil, organization: organization, finance_book: book, tax_practice_origin: true,
      invoice_billing_profile: create(:invoice_billing_profile, organization: organization, finance_book: book, is_default: true),
      invoice_recipient: create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true))
    as_tax_staff(organization) { tax_return.update!(linked_invoice_id: invoice.id, amount_paid_cents: 12_000) }

    get path, headers: headers
    expect(response.parsed_body).to include("recorded_on" => "invoice", "paid_before_cents" => 0, "amount_paid_cents" => 12_000)
    record!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payment_on_invoice")
    patch "#{path}/paid_before", headers: headers, as: :json, params: { paid_before_cents: 1, expected_cents: 0 }
    expect(response.parsed_body).to include("code" => "payment_on_invoice")
    expect(total).to eq(12_000)

    as_tax_staff(organization) { tax_return.update!(linked_invoice_id: nil, amount_paid_cents: 0) }
    record!
    billing_admin = create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_payments_admin")
    tax_grant!(billing_admin, organization)
    OrganizationEntitlement.create!(organization: organization, effective_on: today, version: 1, enforcement_mode: "advisory",
      enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Payments spec")
    post "/api/v1/tax_practice/returns/#{tax_return.id}/invoice_link", headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "invoice_payments_on_return")
  end

  it "refuses a typed total once payments are listed, and still takes the same total back" do
    record!
    patch "/api/v1/tax_practice/returns/#{tax_return.id}", headers: headers, as: :json,
      params: { tax_return: { amount_paid_cents: 99_000 } }
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(total).to eq(25_000)

    patch "/api/v1/tax_practice/returns/#{tax_return.id}", headers: headers, as: :json,
      params: { tax_return: { amount_paid_cents: 25_000, bill_shared: true, bill_due_on: "2027-04-15" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("bill_shared" => true, "bill_due_on" => "2027-04-15")
  end

  it "answers 404 for another firm's return and for a payment on another return" do
    foreign = TenantScope.with_tax_staff(other_organization.id) do
      other = TaxClient.create!(organization: other_organization, first_name: "Other", last_name: "Demo")
      TaxReturn.create!(organization: other_organization, tax_client: other, tax_year: 2026, base_fee_cents: 1_000)
    end
    get "/api/v1/tax_practice/returns/#{foreign.id}/payments", headers: headers
    expect(response).to have_http_status(:not_found)

    record!
    id = response.parsed_body.fetch("payments").sole.fetch("id")
    neighbor = return!(form_type: "GRT")
    post "/api/v1/tax_practice/returns/#{neighbor.id}/payments/#{id}/remove", headers: headers, as: :json, params: { reason: "x" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payment_missing")
    expect(total).to eq(25_000)
  end
end
