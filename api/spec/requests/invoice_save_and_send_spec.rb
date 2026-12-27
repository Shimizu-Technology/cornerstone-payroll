# frozen_string_literal: true

require "rails_helper"

# Sending an invoice from one page (usability piece 6b): set up the sender,
# add a customer from a payroll client, then one "Save and send". Every name
# and address here is made up. No email leaves: Resend is stubbed and the
# job is only enqueued unless a test runs it.
RSpec.describe "Invoice: save and send from one page", type: :request do
  include ActiveJob::TestHelper

  let!(:firm) { create(:company, name: "Lagoon Ledger Co", email: "office@lagoon-ledger.example") }
  let(:organization) { firm.organization }
  let!(:client) { create(:company, organization: organization, name: "Harbor Bakery Sample", email: "books@harbor-bakery.example") }
  let!(:client_without_email) { create(:company, organization: organization, name: "Reef Diner Sample", email: nil) }
  let!(:admin) { create(:user, company: firm, organization: organization, role: "admin") }
  let(:actor) { admin }
  let!(:profile) { create(:invoice_billing_profile, organization: organization, name: "Lagoon Ledger Co", is_default: true) }
  let(:controllers) do
    [ Api::V1::Admin::InvoicesController, Api::V1::Admin::InvoiceRecipientsController,
      Api::V1::Admin::InvoiceBillingProfilesController, Api::V1::Admin::InvoiceSendSchedulesController ]
  end

  before do
    controllers.each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { actor }
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(firm.id)
    end
    allow(Resend::Emails).to receive(:send).and_return({ "id" => "synthetic-provider-id" })
  end

  after do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("invoice-center"))
  end

  def customer_for(company, **attributes)
    post "/api/v1/admin/invoice_recipients/for_payroll_client",
         params: { company_id: company.id, invoice_recipient: attributes }, as: :json
  end

  def invoice_params(recipient_id, rate: 450)
    { invoice_billing_profile_id: profile.id, invoice_recipient_id: recipient_id, company_id: client.id,
      invoice_date: "2026-12-28", line_items: [ { description: "Payroll services for December 2026", quantity: 1, rate: rate } ] }
  end

  def save_and_send(key, recipient_id, total: "450.00", recipients: [ "books@harbor-bakery.example" ], **extra)
    post "/api/v1/admin/invoices/save_and_send",
         params: { request_key: key, invoice: invoice_params(recipient_id), recipients: recipients, confirmed_total: total }.merge(extra),
         as: :json
  end

  describe "firm details for the first sender" do
    it "fills in the firm's name, address and email without saving anything" do
      expect do
        get "/api/v1/admin/invoice_billing_profiles/firm_details"
      end.not_to change(InvoiceBillingProfile, :count)
      expect(response).to have_http_status(:ok), response.body
      details = response.parsed_body.fetch("firm_details")
      expect(details["name"]).to eq(organization.finance_books.first.legal_name)
      expect(details["email"]).to be_present
      expect(details["address"]).to include("Marine Corps Dr")
    end

    it "saves the first sender through the normal billing-profile endpoint" do
      profile.destroy!
      post "/api/v1/admin/invoice_billing_profiles", params: { invoice_billing_profile: {
        name: "Lagoon Ledger Co", legal_name: "Lagoon Ledger Co", email: "office@lagoon-ledger.example",
        address: "1 Sample Way", invoice_prefix: "INV", is_default: true
      } }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(InvoiceBillingProfile.where(organization: organization).sole).to have_attributes(is_default: true, email: "office@lagoon-ledger.example")
    end
  end

  describe "payroll clients and customers" do
    it "lists the clients this person can open with the email on file, and nothing from another firm" do
      other_firm_client = create(:company, name: "Other Firm Client Sample")
      get "/api/v1/admin/invoice_recipients/payroll_clients"
      expect(response).to have_http_status(:ok), response.body
      rows = response.parsed_body.fetch("payroll_clients")
      expect(rows.map { |row| row["company_id"] }).to include(client.id, client_without_email.id)
      expect(rows.map { |row| row["company_id"] }).not_to include(other_firm_client.id)
      expect(rows.find { |row| row["company_id"] == client.id }).to include("email" => "books@harbor-bakery.example", "customer" => nil)
      expect(rows.find { |row| row["company_id"] == client_without_email.id }["email"]).to be_nil
    end

    it "leaves out a client the person isn't assigned to" do
      manager_scope = [ firm.id ]
      allow(admin).to receive(:accessible_company_ids).and_return(manager_scope)
      get "/api/v1/admin/invoice_recipients/payroll_clients"
      expect(response.parsed_body.fetch("payroll_clients").map { |row| row["company_id"] }).to eq([ firm.id ])

      customer_for(client, name: "Harbor Bakery Sample")
      expect(response).to have_http_status(:not_found)
      expect(InvoiceRecipient.where(company: client)).to be_empty
    end

    it "makes one customer when a client is picked twice, and keeps the email typed for it" do
      customer_for(client_without_email, name: "Reef Diner Sample", email: "pay@reef-diner.example")
      expect(response).to have_http_status(:created), response.body
      first_id = response.parsed_body.dig("invoice_recipient", "id")

      customer_for(client_without_email, name: "Reef Diner Sample", email: "")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("reused" => true)
      expect(response.parsed_body.dig("invoice_recipient", "id")).to eq(first_id)
      expect(InvoiceRecipient.where(company: client_without_email).count).to eq(1)
      expect(InvoiceRecipient.find(first_id).email).to eq("pay@reef-diner.example")

      get "/api/v1/admin/invoice_recipients/payroll_clients"
      row = response.parsed_body.fetch("payroll_clients").find { |item| item["company_id"] == client_without_email.id }
      expect(row.dig("customer", "id")).to eq(first_id)
    end

    it "reuses a customer that already existed for the client" do
      existing = create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Sample", email: "old@harbor-bakery.example")
      customer_for(client, name: "Harbor Bakery Sample", email: "books@harbor-bakery.example")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice_recipient", "id")).to eq(existing.id)
      expect(existing.reload.email).to eq("books@harbor-bakery.example")
      expect(InvoiceRecipient.where(company: client).count).to eq(1)
    end

    it "refuses another firm's client" do
      other_firm_client = create(:company, name: "Other Firm Client Sample")
      customer_for(other_firm_client, name: "Other Firm Client Sample")
      expect(response).to have_http_status(:not_found)
      expect(InvoiceRecipient.where(company: other_firm_client)).to be_empty
    end

    it "refuses an email that isn't one" do
      customer_for(client, name: "Harbor Bakery Sample", email: "not an email")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(InvoiceRecipient.where(company: client)).to be_empty
    end
  end

  describe "save and send" do
    let(:recipient) { create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Sample", email: "books@harbor-bakery.example", default_rate: nil, payment_terms: "Net 15") }
    let(:key) { SecureRandom.uuid }

    it "saves, numbers, makes the PDF and queues one email; the same request again changes nothing" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      invoice = Invoice.find(body.dig("invoice", "id"))
      expect(invoice).to have_attributes(status: "open", total_amount: 450.to_d, company_id: client.id, due_date: Date.new(2027, 1, 12))
      expect(invoice.invoice_number).not_to start_with("DRAFT-")
      expect(invoice.primary_artifact.content_type).to eq("application/pdf")
      expect(body.dig("send_schedule", "status")).to eq("pending")
      expect(body.dig("send_schedule", "recipients")).to eq([ "books@harbor-bakery.example" ])

      2.times { save_and_send(key, recipient.id) }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "id")).to eq(invoice.id)
      expect(Invoice.where(finance_book_id: invoice.finance_book_id).count).to eq(1)
      expect(invoice.reload.invoice_number).to eq(body.dig("invoice", "invoice_number"))
      expect(invoice.artifacts.count).to eq(1)
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
      expect(InvoiceSendJob).to have_received(:perform_later).once
    end

    it "sends exactly one email, with the same total as the page, the PDF and the email text" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("test-key")
      allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")
      messages = []
      allow(Resend::Emails).to receive(:send) { |message, **| messages << message; { "id" => "synthetic-#{messages.size}" } }

      perform_enqueued_jobs do
        save_and_send(key, recipient.id)
        save_and_send(key, recipient.id)
      end
      expect(response).to have_http_status(:ok), response.body
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      expect(schedule.reload.status).to eq("sent")
      expect(messages.size).to eq(1)
      expect(messages.first[:to]).to eq([ "books@harbor-bakery.example" ])
      expect(invoice.total_amount).to eq(450.to_d)
      expect(BigDecimal(invoice.snapshot.dig("invoice", "total_amount"))).to eq(450.to_d)
      expect(messages.first[:text]).to include("$450.00")
      pdf_text = PDF::Reader.new(StringIO.new(InvoiceArtifactStorageService.new.download(invoice.primary_artifact))).pages.map(&:text).join("\n")
      expect(pdf_text).to include("$450.00")
    end

    it "keeps the saved invoice when the PDF can't be made, and Send again finishes the same invoice" do
      allow(InvoiceSendJob).to receive(:perform_later)
      storage = R2StorageService.new
      allow(R2StorageService).to receive(:new).and_return(storage)
      calls = 0
      allow(storage).to receive(:upload).and_wrap_original do |original, *args, **kwargs|
        calls += 1
        raise R2StorageService::UploadError, "storage down" if calls == 1

        original.call(*args, **kwargs)
      end

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      body = response.parsed_body
      expect(body).to include("saved" => true, "step" => "issue")
      expect(body["error"]).to start_with("Saved as a draft, but the invoice PDF couldn't be made, so nothing was sent.")
      invoice = Invoice.find(body.dig("invoice", "id"))
      expect(invoice).to be_draft
      expect(InvoiceSendSchedule.where(invoice: invoice)).to be_empty

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "id")).to eq(invoice.id)
      expect(invoice.reload).to be_open
      expect(Invoice.where(finance_book_id: invoice.finance_book_id).count).to eq(1)
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
    end

    it "retries a failed email under the same schedule, never a second invoice" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      schedule.update_columns(status: "failed", attempts: 1, first_claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("send_schedule", "id")).to eq(schedule.id)
      expect(schedule.reload).to have_attributes(status: "pending", last_error: nil)
      expect(invoice.events.where(event_type: "email_retry_requested").count).to eq(1)
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
      expect(Invoice.where(finance_book_id: invoice.finance_book_id).count).to eq(1)
    end

    it "refuses to send when the confirmed total isn't the invoice total, and keeps the draft" do
      save_and_send(key, recipient.id, total: "400.00")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("saved" => true, "step" => "confirm")
      expect(response.parsed_body["error"]).to include("$450.00", "$400.00", "Nothing was sent")
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      expect(invoice).to be_draft
      expect(InvoiceSendSchedule.where(invoice: invoice)).to be_empty
    end

    it "asks for an email address and a total before saving anything" do
      expect { save_and_send(key, recipient.id, recipients: []) }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Enter the email address the invoice goes to")

      expect { save_and_send(key, recipient.id, total: "0") }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "saves a draft under the page's key and sends that same draft later" do
      allow(InvoiceSendJob).to receive(:perform_later)
      2.times do
        post "/api/v1/admin/invoices/save_and_send",
             params: { request_key: key, invoice: invoice_params(recipient.id), draft_only: true }, as: :json
      end
      expect(response).to have_http_status(:ok), response.body
      draft = Invoice.find(response.parsed_body.dig("invoice", "id"))
      expect(draft).to be_draft
      expect(InvoiceSendSchedule.where(invoice: draft)).to be_empty
      expect(Invoice.where(finance_book_id: draft.finance_book_id).count).to eq(1)

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "id")).to eq(draft.id)
      expect(draft.reload).to be_open
    end

    it "refuses another firm's customer" do
      other_recipient = create(:invoice_recipient, company: create(:company, name: "Other Firm Client Sample"))
      expect { save_and_send(key, other_recipient.id) }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Invoice recipient not found")
    end

    it "refuses another firm's payroll client" do
      other_client = create(:company, name: "Other Firm Client Sample")
      post "/api/v1/admin/invoices/save_and_send", params: {
        request_key: key, invoice: invoice_params(recipient.id).merge(company_id: other_client.id),
        recipients: [ "books@harbor-bakery.example" ], confirmed_total: "450.00"
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(Invoice.count).to eq(0)
    end

    it "doesn't let another person's request find this page's invoice" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      first_id = response.parsed_body.dig("invoice", "id")
      other_admin = create(:user, company: firm, organization: organization, role: "admin")
      allow_any_instance_of(Api::V1::Admin::InvoicesController).to receive(:current_user).and_return(other_admin)
      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("invoice", "id")).not_to eq(first_id)
    end
  end

  describe "who may do each step" do
    let(:recipient) { create(:invoice_recipient, organization: organization, company: client, email: "books@harbor-bakery.example", default_rate: nil) }

    {
      "org_admin" => :ok,
      "manager" => :forbidden,
      "accountant" => :forbidden,
      "client" => :forbidden,
      "employee" => :forbidden
    }.each do |role, outcome|
      context "as #{role}" do
        let(:actor) { create(:user, company: role.in?(%w[client employee]) ? client : firm, organization: organization, role: role) }

        it "is #{outcome} for firm details, payroll clients, adding a customer and save and send" do
          allow(InvoiceSendJob).to receive(:perform_later)
          get "/api/v1/admin/invoice_billing_profiles/firm_details"
          expect(response).to have_http_status(outcome), "firm_details: #{response.body}"
          get "/api/v1/admin/invoice_recipients/payroll_clients"
          expect(response).to have_http_status(outcome), "payroll_clients: #{response.body}"
          customer_for(client_without_email, name: "Reef Diner Sample", email: "pay@reef-diner.example")
          expect(response).to have_http_status(outcome == :ok ? :created : outcome), "for_payroll_client: #{response.body}"
          save_and_send(SecureRandom.uuid, recipient.id)
          expect(response).to have_http_status(outcome), "save_and_send: #{response.body}"
          expect(Invoice.count).to eq(outcome == :ok ? 1 : 0)
        end
      end
    end
  end
end
