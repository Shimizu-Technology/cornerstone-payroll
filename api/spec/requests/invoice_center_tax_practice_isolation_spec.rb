# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): Invoice Center hides invoices and recipients tagged
# tax_practice_origin from Payroll-only admins, AI features and finance API
# tokens (a guessed ID is a 404 or 422 with no taxpayer data). A Tax-cleared
# admin may open a tagged invoice; Payroll's audit_logs then records nothing
# and tax_audit_logs records the access, fail-closed. Scheduled email and
# recurrence are refused on tagged invoices for everyone.
RSpec.describe "Invoice Center §7216 isolation", type: :request do
  let(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:book) { organization.finance_books.find_by!(is_default: true) }
  let!(:profile) { create(:invoice_billing_profile, organization: organization, finance_book: book, is_default: true) }
  let!(:customer) { create(:invoice_recipient, company: nil, organization: organization, finance_book: book, name: "Visible Customer") }
  let!(:taxpayer) do
    create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true,
      name: "Taxpayer Sample", email: "taxpayer@example.test")
  end
  let!(:visible_invoice) { create_invoice(customer) }
  let!(:tax_invoice) { create_invoice(taxpayer, tax_practice_origin: true) }
  let(:payroll_admin) { create(:user, organization: organization, company: company, role: "admin", clerk_id: "user_invoice_payroll_admin") }
  let(:cleared_admin) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_invoice_tax_admin") }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before { RlsDatabase.reset_isolated_runtime_cache! }
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def create_invoice(recipient, **attributes)
    create(:invoice, :with_line_item, company: nil, organization: organization, finance_book: book, invoice_billing_profile: profile,
      invoice_recipient: recipient, **attributes)
  end

  def sign_in(user, two_factor_enabled: true)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => two_factor_enabled }
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def clear_for_tax!(user)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Tax invoice isolation spec")
    tax_workspace_on!(organization)
    tax_grant!(user, organization)
  end

  def payroll_audit_rows
    TenantScope.as_system(reason: "Read spec Payroll audit entries") { AuditLog.order(:id).to_a }
  end

  def expect_no_taxpayer_data(body = response.body)
    expect(body).not_to include("Taxpayer Sample")
    expect(body).not_to include("taxpayer@example.test")
  end

  describe "a Payroll-only admin" do
    let(:headers) { sign_in(payroll_admin) }

    it "never lists a tagged invoice or recipient and gets a plain 404 for a guessed ID" do
      audit_before = payroll_audit_rows.size

      get "/api/v1/admin/invoices", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("invoices").map { |row| row.fetch("id") }).to eq([ visible_invoice.id ])
      expect_no_taxpayer_data

      get "/api/v1/admin/invoices", params: { recipient_id: taxpayer.id }, headers: headers
      expect(response.parsed_body.fetch("invoices")).to be_empty

      get "/api/v1/admin/invoice_recipients", headers: headers
      expect(response.parsed_body.fetch("invoice_recipients").map { |row| row.fetch("id") }).to eq([ customer.id ])
      expect_no_taxpayer_data

      [
        [ :get, "/api/v1/admin/invoices/#{tax_invoice.id}" ],
        [ :post, "/api/v1/admin/invoices/#{tax_invoice.id}/preview_pdf" ],
        [ :get, "/api/v1/admin/invoices/#{tax_invoice.id}/download_artifact" ],
        [ :patch, "/api/v1/admin/invoices/#{tax_invoice.id}", { invoice: { notes: "x" } } ],
        [ :post, "/api/v1/admin/invoices/#{tax_invoice.id}/payments", { amount: "1", received_on: "2026-12-01", payment_method: "check" } ],
        [ :post, "/api/v1/admin/invoices/#{tax_invoice.id}/credit_notes", { amount: "1", reason: "x" } ],
        [ :get, "/api/v1/admin/invoice_recipients/#{taxpayer.id}" ],
        [ :get, "/api/v1/admin/invoice_receivables/statement", { recipient_id: taxpayer.id } ],
        [ :post, "/api/v1/admin/invoice_send_schedules", { invoice_id: tax_invoice.id, send_now: true } ],
        [ :post, "/api/v1/admin/invoice_recurrences", { source_invoice_id: tax_invoice.id, start_on: "2027-01-01", interval_unit: "month" } ]
      ].each do |verb, path, params|
        public_send(verb, path, params: params, headers: headers, as: (verb == :get ? nil : :json))
        expect(response).to have_http_status(:not_found), "#{verb} #{path}: #{response.status} #{response.body}"
        expect_no_taxpayer_data
      end

      expect(payroll_audit_rows.size).to eq(audit_before)
      expect(tax_invoice.reload.notes).not_to eq("x")
    end

    it "refuses a guessed tagged recipient ID on create, update and import with no taxpayer data" do
      post "/api/v1/admin/invoices", params: { invoice: { invoice_recipient_id: taxpayer.id, invoice_billing_profile_id: profile.id,
        invoice_date: "2026-12-01", line_items: [ { description: "Work", quantity: 1, rate: 10 } ] } }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("error" => "Invoice recipient not found")
      expect_no_taxpayer_data

      patch "/api/v1/admin/invoices/#{visible_invoice.id}", params: { invoice: { invoice_recipient_id: taxpayer.id } },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(visible_invoice.reload.invoice_recipient_id).to eq(customer.id)

      post "/api/v1/admin/invoices/import", params: { invoice_recipient_id: taxpayer.id, invoice_billing_profile_id: profile.id,
        invoice_number: "IMP-1", invoice_date: "2026-12-01", total_amount: "10.00" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("error" => "Invoice recipient not found")
      expect(Invoice.where(invoice_recipient_id: taxpayer.id).count).to eq(1)
    end

    it "keeps the invoice assistant off tagged recipients" do
      allow_any_instance_of(Api::V1::Admin::InvoiceChatSessionsController).to receive(:current_company_id).and_return(company.id)
      post "/api/v1/admin/invoice_chat_sessions", params: { invoice_chat_session: { invoice_recipient_id: taxpayer.id } },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect_no_taxpayer_data
    end

    it "never runs the Tax clearance check for an ordinary invoice" do
      expect(TaxPracticeInvoiceAccess).not_to receive(:payroll_cleared?)
      get "/api/v1/admin/invoices/#{visible_invoice.id}", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("invoice")).not_to have_key("manual_delivery_only")
      post "/api/v1/admin/invoices/#{visible_invoice.id}/preview_pdf", headers: headers
      expect(response).to have_http_status(:ok)
      get "/api/v1/admin/invoice_receivables/statement", params: { recipient_id: customer.id }, headers: headers
      expect(response).to have_http_status(:ok)
    end

    it "is not cleared by a Tax grant without a verified second factor" do
      clear_for_tax!(payroll_admin)
      get "/api/v1/admin/invoices/#{tax_invoice.id}", headers: sign_in(payroll_admin, two_factor_enabled: false)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "a Tax-cleared admin" do
    let(:headers) { sign_in(cleared_admin) }

    before { clear_for_tax!(cleared_admin) }

    it "opens and previews a tagged invoice with nothing in Payroll audit_logs and the access in tax_audit_logs" do
      audit_before = payroll_audit_rows.size

      get "/api/v1/admin/invoices/#{tax_invoice.id}", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "manual_delivery_only")).to be(true)
      expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success", resource_type: "Invoice",
        resource_id: tax_invoice.id.to_s, organization_id: organization.id, actor_user_id: cleared_admin.id)

      post "/api/v1/admin/invoices/#{tax_invoice.id}/preview_pdf", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.media_type).to eq("application/pdf")
      expect(tax_audit_entries.last).to have_attributes(event_category: "download", outcome: "success",
        action: "api/v1/admin/invoices#preview_pdf")

      get "/api/v1/admin/invoice_receivables/statement", params: { recipient_id: taxpayer.id }, headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(tax_audit_entries.last).to have_attributes(event_category: "export", resource_type: "InvoiceRecipient")

      # The Payroll audit trail, and so Payroll-only org admins, never see it.
      expect(payroll_audit_rows.size).to eq(audit_before)
      expect(payroll_audit_rows.map { |row| [ row.subject_name, row.record_id.to_s, row.metadata.to_json ] }.flatten.join)
        .not_to include("Taxpayer Sample")

      # Lists still leave it out.
      get "/api/v1/admin/invoices", headers: headers
      expect(response.parsed_body.fetch("invoices").map { |row| row.fetch("id") }).to eq([ visible_invoice.id ])
    end

    it "records mutations in tax_audit_logs in the same transaction, and a refused one rolls back" do
      audit_before = payroll_audit_rows.size
      patch "/api/v1/admin/invoices/#{tax_invoice.id}", params: { invoice: { notes: "Updated by Tax" } }, headers: headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(tax_invoice.reload.notes).to eq("Updated by Tax")
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success", http_status: 200)

      patch "/api/v1/admin/invoices/#{tax_invoice.id}", params: { invoice: { notes: "Moved", invoice_recipient_id: customer.id } },
        headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("error" => "A Tax Practice invoice keeps its recipient")
      expect(tax_invoice.reload).to have_attributes(notes: "Updated by Tax", invoice_recipient_id: taxpayer.id)
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

      allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit down")
      patch "/api/v1/admin/invoices/#{tax_invoice.id}", params: { invoice: { notes: "Unaudited" } }, headers: headers, as: :json
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "tax_audit_unavailable")
      expect(tax_invoice.reload.notes).to eq("Updated by Tax")

      post "/api/v1/admin/invoices/#{tax_invoice.id}/preview_pdf", headers: headers
      expect(response).to have_http_status(:service_unavailable)
      expect(response.media_type).to eq("application/json")
      expect(response.headers["Content-Disposition"]).to be_nil
      expect(payroll_audit_rows.size).to eq(audit_before)
    end

    it "records a missing payment or credit note, and a raising action, on a tagged invoice as denied in tax_audit_logs" do
      tax_invoice.update_columns(status: "open", issued_at: Time.current)
      audit_before = payroll_audit_rows.size

      post "/api/v1/admin/invoices/#{tax_invoice.id}/payments/999999999/reverse", params: { reason: "x" }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 404,
        resource_type: "Invoice", resource_id: tax_invoice.id.to_s, action: "api/v1/admin/invoice_payments#reverse")

      post "/api/v1/admin/invoices/#{tax_invoice.id}/credit_notes/999999999/void", params: { reason: "x" }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404,
        action: "api/v1/admin/invoice_credit_notes#void")

      # params.require raises inside the action; the entry records the status Rails maps it to.
      patch "/api/v1/admin/invoices/#{tax_invoice.id}/update_status", params: {}, headers: headers, as: :json
      expect(response).to have_http_status(:bad_request)
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 400,
        action: "api/v1/admin/invoices#update_status")

      expect(payroll_audit_rows.size).to eq(audit_before)
    end

    it "records a payment on a tagged invoice only in tax_audit_logs" do
      tax_invoice.update_columns(status: "open", issued_at: Time.current)
      audit_before = payroll_audit_rows.size
      post "/api/v1/admin/invoices/#{tax_invoice.id}/payments",
        params: { amount: "100.00", received_on: "2026-12-01", payment_method: "check" }, headers: headers, as: :json
      expect(response).to have_http_status(:ok).or have_http_status(:created)
      expect(tax_invoice.reload.amount_paid).to eq(100.to_d)
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success",
        action: "api/v1/admin/invoice_payments#create")
      expect(payroll_audit_rows.size).to eq(audit_before)
    end

    it "refuses scheduled email and recurrence on a tagged invoice with a logged 422" do
      tax_invoice.update_columns(status: "open", issued_at: Time.current)
      post "/api/v1/admin/invoice_send_schedules", params: { invoice_id: tax_invoice.id, send_now: true }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "tax_practice_invoice_automation_refused")
      expect_no_taxpayer_data
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422, resource_type: "Invoice")

      post "/api/v1/admin/invoice_recurrences", params: { source_invoice_id: tax_invoice.id, start_on: "2027-01-01",
        interval_unit: "month" }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "tax_practice_invoice_automation_refused")
      expect(InvoiceSendSchedule.count + InvoiceRecurrence.count).to eq(0)
      expect(InvoiceEvent.where(invoice_id: tax_invoice.id)).to be_empty
    end
  end

  describe "an external finance API token" do
    let!(:token_secret) { FinanceApiToken.issue!(finance_book: book, actor: payroll_admin, name: "Agent", scopes: %w[read draft_write]).last }
    let(:headers) do
      { "Authorization" => "Bearer #{token_secret}", "X-Organization-Id" => organization.id.to_s, "X-Finance-Book-Id" => book.id.to_s }
    end

    it "never lists, reads or bills a tagged invoice or recipient" do
      get "/api/v1/finance/invoices", headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("invoices").map { |row| row.fetch("id") }).to eq([ visible_invoice.id ])
      expect(response.parsed_body.dig("meta", "total_count")).to eq(1)

      get "/api/v1/finance/invoices/#{tax_invoice.id}", headers: headers
      expect(response).to have_http_status(:not_found)
      expect_no_taxpayer_data

      get "/api/v1/finance/recipients", headers: headers
      expect(response.parsed_body.fetch("recipients").map { |row| row.fetch("id") }).to eq([ customer.id ])

      post "/api/v1/finance/invoices", params: { invoice: { invoice_recipient_id: taxpayer.id, invoice_billing_profile_id: profile.id,
        invoice_date: "2026-12-01", line_items: [ { description: "Work", quantity: 1, rate: 10 } ] } },
        headers: headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.to_json).to include("Invoice recipient not found in this book")
      expect_no_taxpayer_data
    end
  end
end
