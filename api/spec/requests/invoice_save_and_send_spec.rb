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

  # What the page sends after "Yes, send it": the form, and what the person
  # confirmed (customer, email, total).
  def save_and_send(key, recipient_id, total: "450.00", recipients: [ "books@harbor-bakery.example" ], rate: 450,
                    confirmed_recipient_id: recipient_id, **extra)
    post "/api/v1/admin/invoices/save_and_send",
         params: { request_key: key, invoice: invoice_params(recipient_id, rate: rate), recipients: recipients, confirmed_total: total,
                   confirmed_recipient_id: confirmed_recipient_id }.merge(extra),
         as: :json
  end

  def save_draft(key, recipient_id, rate: 450)
    post "/api/v1/admin/invoices/save_and_send",
         params: { request_key: key, invoice: invoice_params(recipient_id, rate: rate), draft_only: true }, as: :json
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

    it "returns a customer that already existed for the client exactly as saved, never changed quietly" do
      existing = create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Sample",
                                            email: "old@harbor-bakery.example", address: "9 Saved Street")
      customer_for(client, name: "Harbor Bakery Renamed", email: "books@harbor-bakery.example", address: "1 New Street")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("reused" => true, "restored" => false)
      expect(response.parsed_body["invoice_recipient"]).to include("id" => existing.id, "email" => "old@harbor-bakery.example", "name" => "Harbor Bakery Sample")
      expect(existing.reload).to have_attributes(email: "old@harbor-bakery.example", name: "Harbor Bakery Sample", address: "9 Saved Street")
      expect(InvoiceRecipient.where(company: client).count).to eq(1)
    end

    it "lists a client whose only customer was archived with its saved details, and brings it back unchanged" do
      archived = create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Saved",
                                            email: "saved@harbor-bakery.example", active: false)
      get "/api/v1/admin/invoice_recipients/payroll_clients"
      row = response.parsed_body.fetch("payroll_clients").find { |item| item["company_id"] == client.id }
      expect(row).to include("customer_removed" => true)
      expect(row["customer"]).to include("id" => archived.id, "email" => "saved@harbor-bakery.example", "active" => false)

      customer_for(client, name: "Something Else", email: "other@harbor-bakery.example")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("reused" => true, "restored" => true)
      expect(archived.reload).to have_attributes(active: true, name: "Harbor Bakery Saved", email: "saved@harbor-bakery.example")
      expect(InvoiceRecipient.where(company: client).count).to eq(1)
    end

    it "uses the customer last billed when a client has several, then the newest, and says which" do
      older = create(:invoice_recipient, organization: organization, company: client, name: "Harbor Older", email: "older@harbor-bakery.example")
      newer = create(:invoice_recipient, organization: organization, company: client, name: "Harbor Newer", email: "newer@harbor-bakery.example")
      customer_for(client, name: "Harbor Bakery Sample")
      expect(response.parsed_body).to include("customer_choice" => "newest", "customer_count" => 2)
      expect(response.parsed_body.dig("invoice_recipient", "id")).to eq(newer.id)

      create(:invoice, :with_line_item, company: client, organization: organization, invoice_recipient: older, invoice_billing_profile: profile,
                       status: "open", issued_at: 1.day.ago)
      customer_for(client, name: "Harbor Bakery Sample")
      expect(response.parsed_body).to include("customer_choice" => "last_billed")
      expect(response.parsed_body.dig("invoice_recipient", "id")).to eq(older.id)
      get "/api/v1/admin/invoice_recipients/payroll_clients"
      row = response.parsed_body.fetch("payroll_clients").find { |item| item["company_id"] == client.id }
      expect(row).to include("customer_choice" => "last_billed", "customer_count" => 2)
      expect(row.dig("customer", "id")).to eq(older.id)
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

    it "points to support while the invoice sender is unavailable and restores retry when it is ready" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      schedule.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, sender_email: "sender@invoice.example",
        last_error: "ArgumentError: Invoice sender email is not configured")

      allow(StagingMailTransport).to receive(:available?).and_return(false)
      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to include("Ask Shimizu Technology to set up invoice email")
      expect(response.parsed_body.fetch("email_state")).to include("next_action" => "none")

      allow(StagingMailTransport).to receive(:available?).and_return(true)
      save_and_send(key, recipient.id)
      expect(response.parsed_body.fetch("email_state")).to include("next_action" => "send_again")
    end

    it "retries a failed email under the same schedule once the person has seen it fail, never a second invoice" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      # Stopped before the email service had it (no first_claimed_at).
      schedule.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")

      # The same request again (a retry or Back) reports the failure; it doesn't resend.
      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("step" => "email")
      expect(response.parsed_body["error"]).to include("didn't go: Provider down.", "Press Send again")
      expect(schedule.reload.status).to eq("failed")

      # Send again, from a page that saw the failure, and an address typed in another case.
      save_and_send(key, recipient.id, recipients: [ "Books@Harbor-Bakery.example" ], seen_send_id: schedule.id)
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
      expect(response.parsed_body["error"]).to eq("Enter the email address the invoice goes to.")

      expect { save_and_send(key, recipient.id, total: "0") }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)

      # Under half a cent rounds to $0.00.
      expect { save_and_send(key, recipient.id, total: "0.004", rate: 0.004) }.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("An invoice must be more than $0.00 to send.")
    end

    it "refuses a malformed address before anything is saved or numbered" do
      expect do
        save_and_send(key, recipient.id, recipients: [ "books@harbor-bakery.example", "not an email" ])
      end.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("“not an email” doesn't look like an email address", "Nothing was saved or sent")
    end

    it "refuses an invoice issued elsewhere with another total, and shows the real one" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_draft(key, recipient.id)
      draft = Invoice.find(response.parsed_body.dig("invoice", "id"))
      patch "/api/v1/admin/invoices/#{draft.id}", params: { invoice: { line_items: [
        { id: draft.line_items.first.id, description: "Payroll services for December 2026", quantity: 1, rate: 500 }
      ] } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/admin/invoices/#{draft.id}/issue", as: :json
      expect(draft.reload).to be_open

      save_and_send(key, recipient.id, total: "450.00")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("step" => "confirm")
      expect(response.parsed_body["error"]).to include("The total is now $500.00, not the $450.00 you confirmed", "Nothing was sent")
      expect(response.parsed_body.dig("invoice", "total_amount")).to eq(500.0)
      expect(InvoiceSendSchedule.where(invoice: draft)).to be_empty
    end

    it "never emails customer B's invoice to customer A after a failed PDF: a changed customer is confirmed again" do
      allow(InvoiceSendJob).to receive(:perform_later)
      other = create(:invoice_recipient, organization: organization, company: client_without_email, name: "Reef Diner Sample",
                                         email: "pay@reef-diner.example", default_rate: nil)
      storage = R2StorageService.new
      allow(R2StorageService).to receive(:new).and_return(storage)
      calls = 0
      allow(storage).to receive(:upload).and_wrap_original do |original, *args, **kwargs|
        calls += 1
        raise R2StorageService::UploadError, "storage down" if calls == 1

        original.call(*args, **kwargs)
      end

      save_and_send(key, recipient.id)
      expect(response.parsed_body).to include("step" => "issue")
      invoice_id = response.parsed_body.dig("invoice", "id")

      # The form now says B; the page still holds A's confirmation.
      save_and_send(key, other.id, confirmed_recipient_id: recipient.id, recipients: [ "books@harbor-bakery.example" ])
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("step" => "confirm")
      expect(response.parsed_body["error"]).to include("now for Reef Diner Sample", "Nothing was sent")
      expect(Invoice.find(invoice_id)).to be_draft
      expect(InvoiceSendSchedule.where(invoice_id: invoice_id)).to be_empty

      # B's address with A still confirmed is refused too.
      save_and_send(key, other.id, recipients: [ "books@harbor-bakery.example" ])
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["error"]).to include("pay@reef-diner.example", "Nothing was sent")

      # Confirmed again for B: B's invoice goes to B.
      save_and_send(key, other.id, recipients: [ "pay@reef-diner.example" ])
      expect(response).to have_http_status(:ok), response.body
      expect(Invoice.find(invoice_id)).to have_attributes(status: "open", invoice_recipient_id: other.id)
      expect(InvoiceSendSchedule.where(invoice_id: invoice_id).sole.recipients).to eq([ "pay@reef-diner.example" ])
    end

    it "keeps a cancelled email cancelled; sending again is a new, confirmed choice" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      schedule_id = response.parsed_body.dig("send_schedule", "id")
      patch "/api/v1/admin/invoice_send_schedules/#{schedule_id}", params: { cancel: true }, as: :json
      expect(response).to have_http_status(:ok), response.body

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["error"]).to include("was cancelled, so it wasn't sent", "press Send again and confirm")
      expect(InvoiceSendSchedule.where(invoice_id: response.parsed_body.dig("invoice", "id")).pluck(:status)).to eq([ "cancelled" ])

      save_and_send(key, recipient.id, seen_send_id: schedule_id)
      expect(response).to have_http_status(:ok), response.body
      expect(InvoiceSendSchedule.where(invoice_id: response.parsed_body.dig("invoice", "id")).order(:id).pluck(:status)).to eq(%w[cancelled pending])
    end

    it "keeps the one email when a repeat asks for another address, and says where it's really going" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice_id = response.parsed_body.dig("invoice", "id")
      save_and_send(key, recipient.id, recipients: [ "someone-else@harbor-bakery.example" ])
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["notice"]).to include("already going to books@harbor-bakery.example", "isn't going to someone-else@harbor-bakery.example")
      expect(InvoiceSendSchedule.where(invoice_id: invoice_id).sole.recipients).to eq([ "books@harbor-bakery.example" ])
    end

    it "doesn't repeat a day-old send that may have gone; a new email is confirmed knowing that, in plain words" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      schedule = InvoiceSendSchedule.find(response.parsed_body.dig("send_schedule", "id"))
      schedule.update_columns(status: "failed", attempts: 1, first_claimed_at: 25.hours.ago, last_error: "ArgumentError: Mailbox unavailable")

      save_and_send(key, recipient.id, seen_send_id: schedule.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("step" => "confirm")
      error = response.parsed_body["error"]
      expect(error).to include("isn't known whether", "Check with the customer whether it arrived")
      expect(error).not_to match(/24|idempotency|unpaid open|didn't go/i)
      expect(response.parsed_body["email_state"]).to include("next_action" => "send", "repeat" => false)
      expect(response.parsed_body.dig("email_state", "confirm_note")).to include("isn't known whether the earlier email")
      expect(schedule.reload.status).to eq("failed")

      save_and_send(key, recipient.id, recipients: [ "accounts@harbor-bakery.example" ], seen_send_id: schedule.id, unknown_acknowledged: true)
      expect(response).to have_http_status(:ok), response.body
      rows = InvoiceSendSchedule.where(invoice_id: schedule.invoice_id).order(:id)
      expect(rows.map { |row| [ row.status, row.recipients ] }).to eq([
        [ "failed", [ "books@harbor-bakery.example" ] ], [ "pending", [ "accounts@harbor-bakery.example" ] ]
      ])
    end

    it "never brings back an older failed send when a newer one was cancelled" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      older = InvoiceSendSchedule.find(response.parsed_body.dig("send_schedule", "id"))
      older.update_columns(status: "failed", attempts: 1, first_claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")
      newer = InvoiceSendSchedule.create!(organization: organization, finance_book: older.finance_book, invoice: older.invoice,
                                          recipients: older.recipients, send_at: Time.current, status: "cancelled")

      save_and_send(key, recipient.id, seen_send_id: older.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body.dig("send_schedule", "id")).to eq(newer.id)
      expect(older.reload.status).to eq("failed")
      expect(InvoiceSendSchedule.where(invoice_id: older.invoice_id).count).to eq(2)
    end

    it "says a paid invoice has nothing to email instead of the old wording" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      schedule.update_columns(status: "cancelled")
      InvoicePaymentService.record!(invoice: invoice, actor: admin, amount: "450.00", received_on: Date.new(2026, 12, 29), payment_method: "check", currency: "USD")

      save_and_send(key, recipient.id, seen_send_id: schedule.id)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to include("was cancelled, so it wasn't sent",
                                                       "Invoice #{invoice.invoice_number} is already paid in full, so there's nothing to email.")
      expect(response.parsed_body["error"]).not_to include("Press Send again")
    end

    it "makes the confirmed amount due and the email agree when part is already paid" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_and_send(key, recipient.id)
      invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
      schedule = InvoiceSendSchedule.where(invoice: invoice).sole
      schedule.update_columns(status: "cancelled")
      InvoicePaymentService.record!(invoice: invoice, actor: admin, amount: "200.00", received_on: Date.new(2026, 12, 29), payment_method: "check", currency: "USD")

      save_and_send(key, recipient.id, seen_send_id: schedule.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["error"]).to include("is $450.00, and $200.00 is already paid or credited", "will say $250.00 is due")
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)

      save_and_send(key, recipient.id, seen_send_id: schedule.id, confirmed_amount_due: "250.00")
      expect(response).to have_http_status(:ok), response.body
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(2)
      expect(InvoiceEmailContent.default_body(invoice.reload)).to include("The amount due is $250.00")
    end

    it "never issues, changes or emails a deleted draft under the same key" do
      allow(InvoiceSendJob).to receive(:perform_later)
      save_draft(key, recipient.id)
      draft = Invoice.find(response.parsed_body.dig("invoice", "id"))
      delete "/api/v1/admin/invoices/#{draft.id}"
      expect(draft.reload).to be_archived

      save_and_send(key, recipient.id, rate: 450)
      expect(response).to have_http_status(:gone), response.body
      expect(response.parsed_body).to include("saved" => false, "step" => "deleted")
      expect(response.parsed_body["error"]).to include("deleted in Invoices", "Start another invoice")
      save_draft(key, recipient.id, rate: 999)
      expect(response).to have_http_status(:gone), response.body
      expect(draft.reload).to have_attributes(status: "draft", archived: true, total_amount: 450.to_d)
      expect(InvoiceSendSchedule.where(invoice: draft)).to be_empty
      expect(Invoice.where(finance_book_id: draft.finance_book_id).count).to eq(1)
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
        recipients: [ "books@harbor-bakery.example" ], confirmed_total: "450.00", confirmed_recipient_id: recipient.id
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

  # Review 3: what was confirmed is what goes out, once, checked under the
  # invoice's row lock, and the answer says truthfully what happened.
  describe "review 3" do
    let(:recipient) { create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Sample", email: "books@harbor-bakery.example", default_rate: nil, payment_terms: "Net 15") }
    let(:key) { SecureRandom.uuid }

    before { allow(InvoiceSendJob).to receive(:perform_later) }

    def sent_once
      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      InvoiceSendSchedule.find(response.parsed_body.dig("send_schedule", "id"))
    end

    # Runs a change from "another screen" after the unlocked checks, right
    # before the email step takes the invoice's row lock.
    def before_email_step(&change)
      allow_any_instance_of(Api::V1::Admin::InvoicesController).to receive(:ensure_invoice_email!).and_wrap_original do |original, *args|
        change.call
        original.call(*args)
      end
    end

    it "refuses retrying an older failed email on the Invoices page while another one is waiting" do
      older = sent_once
      older.update_columns(status: "failed", attempts: 1, first_claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")
      newer = InvoiceSendSchedule.create!(organization: organization, finance_book: older.finance_book, invoice: older.invoice,
                                          recipients: [ "accounts@harbor-bakery.example" ], send_at: Time.current)

      patch "/api/v1/admin/invoice_send_schedules/#{older.id}", params: { retry: true }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to include("already being emailed to accounts@harbor-bakery.example")
      expect([ older.reload.status, newer.reload.status ]).to eq(%w[failed pending])
    end

    it "checks the amount due again under the row lock: a payment after the check sends nothing" do
      cancelled = sent_once
      cancelled.update_columns(status: "cancelled")
      invoice = cancelled.invoice
      before_email_step do
        InvoicePaymentService.record!(invoice: Invoice.find(invoice.id), actor: admin, amount: "200.00", received_on: Date.new(2026, 12, 29),
                                      payment_method: "check", currency: "USD")
      end

      save_and_send(key, recipient.id, seen_send_id: cancelled.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("step" => "confirm")
      expect(response.parsed_body["error"]).to include("will say $250.00 is due", "Nothing was sent")
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
    end

    it "never emails an invoice deleted after the check" do
      cancelled = sent_once
      cancelled.update_columns(status: "cancelled")
      invoice = cancelled.invoice
      before_email_step { Invoice.find(invoice.id).archive!(actor: admin) }

      save_and_send(key, recipient.id, seen_send_id: cancelled.id)
      expect(response).to have_http_status(:gone), response.body
      expect(response.parsed_body).to include("step" => "deleted")
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
    end

    it "answers a repeat after a part payment with the email that was sent, never 'Nothing was sent'" do
      schedule = sent_once
      schedule.update_columns(status: "sent", sent_at: Time.current)
      InvoicePaymentService.record!(invoice: schedule.invoice, actor: admin, amount: "200.00", received_on: Date.new(2026, 12, 29),
                                    payment_method: "check", currency: "USD")

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["error"]).to be_nil
      expect(response.parsed_body.dig("send_schedule", "status")).to eq("sent")
    end

    it "says a deleted invoice was already emailed instead of 'nothing was sent'" do
      schedule = sent_once
      schedule.update_columns(status: "sent", sent_at: Time.current)
      schedule.invoice.archive!(actor: admin)

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:gone), response.body
      error = response.parsed_body["error"]
      expect(error).to include("was deleted in Invoices", "was emailed to books@harbor-bakery.example", "Nothing more will be sent")
      expect(error).not_to include("nothing was saved or sent")
    end

    it "says the invoice is saved and numbered when its email can't be queued" do
      allow(InvoiceSendSchedule).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(InvoiceSendSchedule.new))

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      body = response.parsed_body
      invoice = Invoice.find(body.dig("invoice", "id"))
      expect(invoice.invoice_number).not_to start_with("DRAFT-")
      expect(body).to include("saved" => true, "step" => "email")
      expect(body["error"]).to include("Invoice #{invoice.invoice_number} is saved and numbered, but its email couldn't be queued")
    end

    it "doesn't say Press Send again about a voided invoice's failed email" do
      schedule = sent_once
      schedule.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")
      schedule.invoice.update_columns(status: "voided")

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:conflict), response.body
      error = response.parsed_body["error"]
      expect(error).to include("didn't go", "was voided")
      expect(error).not_to include("Press Send again")
    end

    it "says it isn't known whether an interrupted email went out, instead of 'didn't go'" do
      schedule = sent_once
      schedule.update_columns(status: "failed", attempts: 1, first_claimed_at: 2.hours.ago,
                              last_error: "Sending was interrupted; verify provider delivery before retrying")

      save_and_send(key, recipient.id)
      expect(response).to have_http_status(:conflict), response.body
      error = response.parsed_body["error"]
      expect(error).to include("isn't known whether", "went out")
      expect(error).not_to include("didn't go")
      expect(response.parsed_body.dig("send_schedule", "delivery_unknown")).to be(true)
    end

    it "refuses the Invoices page's email when the invoice was voided after its check" do
      invoice = sent_once.invoice
      InvoiceSendSchedule.where(invoice: invoice).update_all(status: "sent")
      allow(InvoiceEmailState).to receive(:lock).and_wrap_original do |original, invoice_id|
        Invoice.where(id: invoice_id).update_all(status: "voided")
        original.call(invoice_id)
      end

      post "/api/v1/admin/invoice_send_schedules", params: { invoice_id: invoice.id, recipients: [ "books@harbor-bakery.example" ], send_now: true }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(InvoiceSendSchedule.where(invoice: invoice).count).to eq(1)
    end

    it "never emails a deleted invoice from a waiting send" do
      schedule = sent_once
      schedule.invoice.archive!(actor: admin)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("test-key")
      allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")

      InvoiceScheduledSender.send!(schedule.id)
      expect(schedule.reload.status).to eq("cancelled")
      expect(Resend::Emails).not_to have_received(:send)
    end

    it "records that a send handed to the email service without an answer may have gone out" do
      schedule = sent_once
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("test-key")
      allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)

      expect { InvoiceScheduledSender.send!(schedule.id) }.to raise_error(Net::ReadTimeout)
      expect(schedule.reload).to have_attributes(status: "failed", delivery_unknown?: true)
      expect(schedule.last_error).to start_with("Not confirmed by the email service")
    end

    it "checks client access on import and on adding or changing a customer" do
      allow(admin).to receive(:accessible_company_ids).and_return([ firm.id ])
      allow(admin).to receive(:can_access_company?) { |id| id == firm.id }

      post "/api/v1/admin/invoice_recipients", params: { invoice_recipient: { name: "Harbor Bakery Sample", company_id: client.id } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(InvoiceRecipient.where(company: client)).to be_empty

      own = create(:invoice_recipient, organization: organization, company: nil, name: "Walk-in Sample")
      patch "/api/v1/admin/invoice_recipients/#{own.id}", params: { invoice_recipient: { company_id: client.id } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(own.reload.company_id).to be_nil

      file = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4 sample"), "application/pdf", original_filename: "sample.pdf")
      expect do
        post "/api/v1/admin/invoices/import", params: { company_id: client.id, file: file, invoice_recipient_id: own.id, invoice_billing_profile_id: profile.id,
                                                      total_amount: "450.00", invoice_number: "OLD-1001", invoice_date: "2026-12-01" }
      end.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to eq("Source company not found")
    end
  end

  describe "the older create and update endpoints" do
    let(:recipient) { create(:invoice_recipient, organization: organization, company: client, email: "books@harbor-bakery.example", default_rate: nil) }

    it "refuse a payroll client this person can't open, like save and send" do
      allow(admin).to receive(:accessible_company_ids).and_return([ firm.id ])
      allow(admin).to receive(:can_access_company?) { |id| id == firm.id }

      expect do
        post "/api/v1/admin/invoices", params: { invoice: invoice_params(recipient.id) }, as: :json
      end.not_to change(Invoice, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Source company not found")

      draft = create(:invoice, :with_line_item, company: firm, organization: organization, invoice_recipient: recipient,
                                                invoice_billing_profile: profile, status: "draft", invoice_number: "DRAFT-#{SecureRandom.uuid}")
      patch "/api/v1/admin/invoices/#{draft.id}", params: { invoice: { company_id: client.id } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(draft.reload.company_id).to eq(firm.id)

      patch "/api/v1/admin/invoices/#{draft.id}", params: { invoice: { company_id: firm.id, notes: "Checked" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "a practice copy or demo" do
    it "allows the two new reads and refuses every new write" do
      reads = { "api/v1/admin/invoice_billing_profiles" => "firm_details", "api/v1/admin/invoice_recipients" => "payroll_clients" }
      reads.each do |path, action|
        expect(TestWorkspaceSafetyPolicy.blocked?(controller_path: path, action_name: action, request_method: "GET")).to be(false)
        expect(TestWorkspaceSafetyPolicy.blocked?(controller_path: path, action_name: action, request_method: "GET", demo: true)).to be(false)
      end
      writes = { "api/v1/admin/invoices" => "save_and_send", "api/v1/admin/invoice_recipients" => "for_payroll_client" }
      writes.each do |path, action|
        expect(TestWorkspaceSafetyPolicy.blocked?(controller_path: path, action_name: action, request_method: "POST")).to be(true)
        expect(TestWorkspaceSafetyPolicy.blocked?(controller_path: path, action_name: action, request_method: "POST", demo: true)).to be(true)
      end
    end
  end

  describe "firm details for a client's own book" do
    it "uses that client's details, not the firm's" do
      client.update!(address_line1: "12 Sample Street", city: "Hagåtña", state: "GU", zip: "96910", phone: "671-555-0199")
      book = FinanceBook.create!(organization: organization, company: client, kind: "client", name: "Harbor Bakery Sample books",
                                 legal_name: "Harbor Bakery Sample LLC")
      get "/api/v1/admin/invoice_billing_profiles/firm_details", headers: { "X-Finance-Book-Id" => book.id.to_s }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("firm_details")).to include(
        "name" => "Harbor Bakery Sample LLC", "email" => "books@harbor-bakery.example", "phone" => "671-555-0199"
      )
      expect(response.parsed_body.dig("firm_details", "address")).to include("12 Sample Street")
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
