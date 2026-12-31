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

  it "lets the billing admin issue, download, and record manual delivery of their linked draft" do
    entitle_firm_ops!
    headers = tax_sign_in(billing_admin).merge("X-Finance-Book-Id" => book.id.to_s)
    post link_path, headers: headers, as: :json
    expect(response).to have_http_status(:created), response.body
    invoice = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id"))
    invoice_path = "/api/v1/admin/invoices/#{invoice.id}"

    payload = { "sub" => billing_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    allow_any_instance_of(Api::V1::Admin::InvoicesController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(Api::V1::Admin::InvoicesController).to receive(:verify_clerk_token).and_return(payload)
    post "#{invoice_path}/issue", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("invoice")).to include("base_status" => "open", "manual_delivery_only" => true)

    get "#{invoice_path}/download_artifact", headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.body).to start_with("%PDF")

    post "#{invoice_path}/record_delivery", headers: headers, params: { channel: "hand_delivery" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(invoice.reload.deliveries.sole).to have_attributes(channel: "hand_delivery", recorded_by_id: billing_admin.id)
  ensure
    key = invoice&.reload&.primary_artifact&.storage_key
    R2StorageService.new.delete(key) if key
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

  describe "one rule for a linked bill" do
    let(:return_path) { "/api/v1/tax_practice/returns/#{tax_return.id}" }

    def issued_invoice!
      post link_path, headers: tax_sign_in(billing_admin), as: :json
      Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id")).tap do |invoice|
        invoice.update_columns(status: "open", issued_at: Time.current, due_date: Date.new(2027, 2, 4))
      end
    end

    def pay!(invoice, amount)
      InvoicePaymentService.record!(invoice: invoice, actor: billing_admin, amount: amount, received_on: Date.new(2026, 12, 1),
        payment_method: "check", currency: "USD")
    end

    def bills
      [ return_path, "#{return_path}/payments" ].map do |path|
        get path, headers: tax_sign_in(preparer)
        expect(response).to have_http_status(:ok), response.body
        (response.parsed_body["return"] || response.parsed_body).fetch("bill")
      end
    end

    before { entitle_firm_ops! }

    it "is the return's own amounts until the invoice is issued, then the invoice's, then none once it's voided" do
      expect(bills).to all(include("source" => "return", "fee_cents" => 29_000, "paid_cents" => 0, "balance_cents" => 29_000))
      invoice = issued_invoice!
      pay!(invoice, "100.00")
      credit = InvoiceCreditNote.create!(invoice: invoice, organization: organization, credit_number: "CN-1", total_amount: 40,
        issue_date: Date.new(2026, 12, 2), reason: "Sample credit", status: "issued")
      as_tax_staff(organization) { tax_return.reload.update!(base_fee_cents: 99_000) }
      expect(bills).to all(eq("source" => "invoice", "fee_cents" => 29_000, "paid_cents" => 10_000, "credit_cents" => 4_000,
        "overpaid_cents" => 0, "balance_cents" => 15_000, "due_on" => "2027-02-04"))

      credit.update_columns(status: "voided", voided_at: Time.current, void_reason: "Sample")
      InvoicePaymentService.reverse!(payment: invoice.payments.sole, actor: billing_admin, reason: "Sample")
      invoice.reload.void!(actor: billing_admin, reason: "Sample void")
      expect(bills).to all(include("source" => "voided_invoice"))
    end

    it "refuses to waive a fee while its invoice is out, and allows it once the invoice is voided" do
      invoice = issued_invoice!
      patch return_path, headers: tax_sign_in(preparer), params: { tax_return: { payment_status: "waived" } }, as: :json
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body.fetch("errors")).to eq([ "Void the invoice first, then waive the fee." ])
      invoice.void!(actor: billing_admin, reason: "Sample void")
      patch return_path, headers: tax_sign_in(preparer), params: { tax_return: { payment_status: "waived" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuses to waive a fee beside a draft invoice too, says what to do, and lets it through after that" do
      post link_path, headers: tax_sign_in(billing_admin), as: :json
      waive = -> { patch return_path, headers: tax_sign_in(preparer), params: { tax_return: { payment_status: "waived" } }, as: :json }
      waive.call
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body.fetch("errors")).to eq([ "This return has a draft invoice. Unlink it under Invoice, then waive the fee." ])
      # Other changes still save.
      patch return_path, headers: tax_sign_in(preparer), params: { tax_return: { payment_notes: "Sample note" } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      delete link_path, headers: tax_sign_in(billing_admin)
      waive.call
      expect(response).to have_http_status(:ok), response.body
    end

    it "makes no invoice for a waived fee, until the waiver is off" do
      as_tax_staff(organization) { tax_return.reload.update!(payment_status: "waived") }
      expect { post link_path, headers: tax_sign_in(billing_admin), as: :json }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "invoice_fee_waived",
        "error" => "The fee on this return is waived. Turn off “Waive the fee” and save, then make the invoice.")
      patch return_path, headers: tax_sign_in(preparer), params: { tax_return: { payment_status: "unpaid" } }, as: :json
      post link_path, headers: tax_sign_in(billing_admin), as: :json
      expect(response).to have_http_status(:created), response.body
    end

    it "keeps an invoice linked while a credit counts on it, and lets it go by the steps it gives" do
      invoice = issued_invoice!
      credit = InvoiceCreditService.issue!(invoice: invoice, actor: billing_admin, amount: "290.00", issue_date: Date.new(2026, 12, 2), reason: "Sample credit")
      expect(bills).to all(include("balance_cents" => 0))

      delete link_path, headers: tax_sign_in(billing_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body).to include("code" => "invoice_credit_counts",
        "error" => "This invoice has a credit of $290.00, and unlinking it would make the client owe that again. " \
          "To unlink it, open the bill and void the credit under Payments and credits first. If they still get the money off, " \
          "add it here as a discount on the fee.")
      expect(linked_invoice_id).to eq(invoice.id)
      expect(bills).to all(include("balance_cents" => 0))

      # The steps it names, as the same person: void the credit, unlink, then the discount.
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
      allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token)
        .and_return({ "sub" => billing_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
      post "/api/v1/admin/invoices/#{invoice.id}/credit_notes/#{credit.id}/void", as: :json, params: { reason: "Moving it to the return" },
        headers: tax_sign_in(billing_admin).merge("X-Finance-Book-Id" => book.id.to_s)
      expect(response).to have_http_status(:ok), response.body
      delete link_path, headers: tax_sign_in(billing_admin)
      expect(response).to have_http_status(:ok), response.body
      patch return_path, headers: tax_sign_in(billing_admin), as: :json,
        params: { tax_return: { discount_amount_cents: 30_000, discount_reason: "Sample discount" } }
      expect(response).to have_http_status(:ok), response.body
      expect(bills).to all(include("source" => "return", "balance_cents" => 0))
    end

    it "keeps a payment the return never copied when the invoice is unlinked" do
      invoice = issued_invoice!
      pay!(invoice, "100.00")
      expect(as_tax_staff(organization) { tax_return.reload.amount_paid_cents }).to eq(0)

      delete link_path, headers: tax_sign_in(billing_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(as_tax_staff(organization) { tax_return.reload }).to have_attributes(linked_invoice_id: nil, amount_paid_cents: 10_000,
        payment_status: "partially_paid")
      expect(tax_audit_entries.last.metadata).to include("unlinked_invoice_id" => invoice.id,
        "changed_fields" => %w[amount_paid_cents linked_invoice_id payment_status])
      expect(bills).to all(include("source" => "return", "paid_cents" => 10_000))
    end

    it "locks the return, then the invoice, when unlinking, as the copy does" do
      issued_invoice!
      locks = lambda do |&request|
        seen = []
        counter = ->(*, payload) { seen << payload[:sql][/FROM "(tax_returns|invoices)"/, 1] if payload[:sql].match?(/FOR UPDATE/) }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &request)
        seen.compact
      end
      headers = tax_sign_in(billing_admin)
      expect(locks.call { post "#{link_path}/sync_payment", headers: headers, as: :json }).to eq(%w[tax_returns invoices])
      expect(locks.call { delete link_path, headers: headers }).to eq(%w[tax_returns invoices])
    end

    it "leaves the return's own total alone when only a draft is unlinked" do
      post link_path, headers: tax_sign_in(billing_admin), as: :json
      as_tax_staff(organization) { tax_return.reload.update_columns(amount_paid_cents: 5_000) }
      delete link_path, headers: tax_sign_in(billing_admin)
      expect(as_tax_staff(organization) { tax_return.reload.amount_paid_cents }).to eq(5_000)
    end
  end

  context "with a return linked in a finance book another admin can't open" do
    let(:book_owner) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "user_tax_book_owner") }
    let(:personal_book) do
      organization.finance_books.create!(name: "Owner personal book", legal_name: "Owner personal book", kind: "personal",
        owner_user: book_owner)
    end
    let(:controller_class) { Api::V1::TaxPractice::TaxReturnInvoiceLinksController }

    before do
      entitle_firm_ops!
      tax_grant!(book_owner, organization)
    end

    def link_in_personal_book!(tax_return_record)
      post "/api/v1/tax_practice/returns/#{tax_return_record.id}/invoice_link", params: { finance_book_id: personal_book.id },
        headers: tax_sign_in(book_owner), as: :json
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.dig("invoice_link", "invoice_id")
    end

    it "authorizes against the linked invoice's book, never a finance_book_id the caller sends" do
      invoice_id = link_in_personal_book!(tax_return)

      # An admin who can open the default book can't use it to reach the personal book's invoice.
      [ [ :get, link_path ], [ :post, "#{link_path}/sync_payment" ], [ :delete, link_path ] ].each do |verb, path|
        [ { finance_book_id: book.id }, {} ].each do |params|
          send(verb, path, params: params, headers: tax_sign_in(billing_admin), as: :json)
          expect(response).to have_http_status(:forbidden), "#{verb} #{params}"
          expect(response.parsed_body).to eq("error" => "Forbidden", "code" => "firm_billing_required")
          expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403)
        end
      end
      expect(linked_invoice_id).to eq(invoice_id)

      # The book's owner naming a different book is refused too.
      [ [ :get, link_path ], [ :post, "#{link_path}/sync_payment" ], [ :delete, link_path ] ].each do |verb, path|
        send(verb, path, params: { finance_book_id: book.id }, headers: tax_sign_in(book_owner), as: :json)
        expect(response).to have_http_status(:not_found), "#{verb} #{path}"
        expect(response.parsed_body).to include("code" => "finance_book_mismatch")
        expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404)
      end
      expect(linked_invoice_id).to eq(invoice_id)

      get link_path, params: { finance_book_id: personal_book.id }, headers: tax_sign_in(book_owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("invoice_link")).to include("invoice_id" => invoice_id, "finance_book_id" => personal_book.id)
    end

    it "reads the link again under the return's lock, so a concurrent unlink or relink is never synced or unlinked" do
      other_return = as_tax_staff(organization) do
        TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2027, base_fee_cents: 10_000)
      end
      personal_invoice_id = link_in_personal_book!(other_return)
      post link_path, headers: tax_sign_in(billing_admin), as: :json
      expect(response).to have_http_status(:created), response.body
      own_invoice_id = response.parsed_body.dig("invoice_link", "invoice_id")

      # After the before_action has read (and memoized) the link, another
      # request moves the return to the personal book's invoice.
      relink = lambda do
        TaxReturn.where(id: other_return.id).update_all(linked_invoice_id: nil)
        TaxReturn.where(id: tax_return.id).update_all(linked_invoice_id: personal_invoice_id)
      end
      allow_any_instance_of(controller_class).to receive(:require_invoice_link_access!).and_wrap_original do |original|
        original.call
        relink.call
      end

      post "#{link_path}/sync_payment", headers: tax_sign_in(billing_admin), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "firm_billing_required")
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 403)

      TaxReturn.where(id: tax_return.id).update_all(linked_invoice_id: own_invoice_id)
      delete link_path, headers: tax_sign_in(billing_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "firm_billing_required")
      expect(linked_invoice_id).to eq(personal_invoice_id)

      # An unlink between the before_action and the lock finds no invoice.
      TaxReturn.where(id: tax_return.id).update_all(linked_invoice_id: own_invoice_id)
      relink = -> { TaxReturn.where(id: tax_return.id).update_all(linked_invoice_id: nil) }
      paid_before = as_tax_staff(organization) { tax_return.reload.amount_paid_cents }
      post "#{link_path}/sync_payment", headers: tax_sign_in(billing_admin), as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "invoice_link_missing")
      expect(as_tax_staff(organization) { tax_return.reload.amount_paid_cents }).to eq(paid_before)
    end
  end

  it "writes nothing, not even a default billing profile, when create is refused" do
    entitle_firm_ops!
    customer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, name: "Existing Customer Co")
    expect(InvoiceBillingProfile.where(finance_book: book)).to be_empty

    post link_path, params: { invoice_recipient_id: customer.id }, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_consent_required")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 403)

    tax_consent!(client, clean_tax_document!(tax_return), purpose: "advisory_cross_service")
    post link_path, params: { invoice_recipient_id: customer.id + 1_000 }, headers: tax_sign_in(billing_admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "invoice_recipient_invalid")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

    expect(InvoiceBillingProfile.where(finance_book: book)).to be_empty
    expect(InvoiceRecipient.where(tax_practice_origin: true)).to be_empty
    expect(Invoice.where(tax_practice_origin: true)).to be_empty
    expect(linked_invoice_id).to be_nil
  end
end
