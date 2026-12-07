# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): a Tax return links to an Invoice Center invoice only for an
# organization with org.firm_ops and an actor holding both a Tax grant and
# firm billing authorization. The invoice and any recipient made for it are
# tagged tax_practice_origin; reusing an existing Payroll-visible recipient
# needs an advisory_cross_service consent; payment sync copies what the
# invoice was paid. Every request writes tax_audit_logs only.
RSpec.describe "Api::V1::TaxPractice::TaxReturnInvoiceLinks", type: :request do
  let(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:book) { organization.finance_books.find_by!(is_default: true) }
  let(:billing_admin) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_tax_billing_admin") }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tax_preparer") }
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, client_type: "individual", first_name: "Sample", last_name: "Filer",
        email: "filer@example.test")
    end
  end
  let!(:tax_return) do
    as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, base_fee_cents: 25_000,
        fee_line_items: [ { "label" => "Schedule C", "amount_cents" => 5_000 } ], discount_amount_cents: 1_000,
        discount_reason: "Returning client")
    end
  end
  let(:link_path) { "/api/v1/tax_practice/returns/#{tax_return.id}/invoice_link" }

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
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def entitle_firm_ops!
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Tax invoice link spec")
  end

  def payroll_audit_count
    TenantScope.as_system(reason: "Count spec Payroll audit entries") { AuditLog.count }
  end

  def linked_invoice_id
    as_tax_staff(organization) { tax_return.reload.linked_invoice_id }
  end

  it "drafts and links a tagged invoice and recipient from the return's fees, logged only in tax_audit_logs" do
    entitle_firm_ops!
    payroll_before = payroll_audit_count

    post link_path, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:created), response.body
    link = response.parsed_body.fetch("invoice_link")
    expect(link).to include("linked" => true, "total" => "290.0", "recipient_tax_practice_origin" => true, "status" => "draft")
    expect(response.body).not_to include("Filer")

    invoice = Invoice.find(link.fetch("invoice_id"))
    expect(invoice).to have_attributes(tax_practice_origin: true, organization_id: organization.id, finance_book_id: book.id,
      discount_type: "amount", discount_value: 10.to_d)
    expect(invoice.line_items.map { |item| [ item.item_name, item.rate ] }).to eq([ [ "Tax preparation", 250.to_d ], [ "Schedule C", 50.to_d ] ])
    expect(invoice.invoice_recipient).to have_attributes(tax_practice_origin: true, name: "Filer, Sample", company_id: nil)
    expect(linked_invoice_id).to eq(invoice.id)

    expect(payroll_audit_count).to eq(payroll_before)
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success", tax_client_id: client.id,
      resource_type: "TaxReturn", resource_id: tax_return.id.to_s)
    expect(tax_audit_entries.last.metadata).to include("linked_invoice_id" => invoice.id, "recipient_created" => true)
    events = as_tax_staff(organization) { tax_return.workflow_events.order(:id).last }
    expect(events).to have_attributes(event_type: "payment_updated")

    # A second link is refused until the first is removed.
    post link_path, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "invoice_already_linked")
  end

  it "reuses the tagged recipient an earlier return of the client created" do
    entitle_firm_ops!
    post link_path, headers: tax_sign_in(billing_admin), as: :json
    first_recipient = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id")).invoice_recipient_id
    later = as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2027, base_fee_cents: 30_000)
    end

    post "/api/v1/tax_practice/returns/#{later.id}/invoice_link", headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("invoice_link", "invoice_recipient_id")).to eq(first_recipient)
  end

  it "refuses without org.firm_ops or firm billing authorization, before any invoice exists" do
    post link_path, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "firm_ops_required")

    entitle_firm_ops!
    post link_path, headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "firm_billing_required")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403)

    # A Payroll admin without a Tax grant never reaches the endpoint.
    payroll_admin = create(:user, organization: organization, company: company, role: "admin", clerk_id: "user_payroll_only_admin")
    post link_path, headers: tax_sign_in(payroll_admin), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")
    expect(Invoice.where(tax_practice_origin: true)).to be_empty
    expect(InvoiceRecipient.where(tax_practice_origin: true)).to be_empty
  end

  it "bills an existing Payroll customer only under an advisory_cross_service consent, checked before the ID is read" do
    entitle_firm_ops!
    customer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, name: "Existing Customer Co")
    other_org_customer = create(:invoice_recipient)

    [ customer.id, other_org_customer.id, 2**63, "abc" ].each do |recipient_id|
      post link_path, params: { invoice_recipient_id: recipient_id }, headers: tax_sign_in(billing_admin), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_consent_required")
      expect(response.body).not_to include("Existing Customer")
    end

    tax_consent!(client, clean_tax_document!(tax_return), purpose: "advisory_cross_service")
    post link_path, params: { invoice_recipient_id: other_org_customer.id }, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "invoice_recipient_invalid")

    post link_path, params: { invoice_recipient_id: customer.id }, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:created), response.body
    invoice = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id"))
    expect(invoice).to have_attributes(tax_practice_origin: true, invoice_recipient_id: customer.id)
    expect(customer.reload.tax_practice_origin).to be(false)
    expect(tax_audit_entries.last.metadata).to include("purpose_key" => "advisory_cross_service", "consent_id" => kind_of(Integer))
  end

  it "syncs the invoice's payments onto the return in one click, and unlinks without un-hiding the invoice" do
    entitle_firm_ops!
    post link_path, headers: tax_sign_in(billing_admin), as: :json
    invoice = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id"))
    invoice.update_columns(status: "open", issued_at: Time.current)
    InvoicePaymentService.record!(invoice: invoice, actor: billing_admin, amount: "100.00", received_on: Date.new(2026, 12, 1),
      payment_method: "check", currency: "USD")
    payroll_before = payroll_audit_count

    post "#{link_path}/sync_payment", headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    synced = as_tax_staff(organization) { tax_return.reload }
    expect(synced).to have_attributes(amount_paid_cents: 10_000, payment_status: "partially_paid", paid_at: nil)

    InvoicePaymentService.record!(invoice: invoice, actor: billing_admin, amount: "190.00", received_on: Date.new(2026, 12, 2),
      payment_method: "check", currency: "USD")
    post "#{link_path}/sync_payment", headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:ok), response.body
    synced = as_tax_staff(organization) { tax_return.reload }
    expect(synced).to have_attributes(amount_paid_cents: 29_000, payment_status: "paid")
    expect(synced.paid_at).to be_present
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("synced" => true, "changed_fields" => include("amount_paid_cents"))
    expect(payroll_audit_count).to eq(payroll_before)

    get link_path, headers: tax_sign_in(billing_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("invoice_link")).to include("paid" => true, "balance_due" => "0.0")

    delete link_path, headers: tax_sign_in(billing_admin)
    expect(response).to have_http_status(:ok)
    expect(linked_invoice_id).to be_nil
    expect(invoice.reload.tax_practice_origin).to be(true)

    post "#{link_path}/sync_payment", headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to include("code" => "invoice_link_missing")
  end
end
