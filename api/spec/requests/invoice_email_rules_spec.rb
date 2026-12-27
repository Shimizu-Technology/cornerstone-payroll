# frozen_string_literal: true

require "rails_helper"

# One set of rules decides whether an invoice's email may be queued and says
# what happened to it (InvoiceEmailState): save and send on
# /tools/invoices/new, Send email and Retry send on the Invoices page, and the
# sender. Every name and address is made up, and no email leaves: the email
# service is stubbed and its calls are counted.
RSpec.describe "Invoice email rules", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let!(:firm) { create(:company, name: "Lagoon Ledger Co", email: "office@lagoon-ledger.example") }
  let(:organization) { firm.organization }
  let!(:client) { create(:company, organization: organization, name: "Harbor Bakery Sample", email: "books@harbor-bakery.example") }
  let!(:admin) { create(:user, company: firm, organization: organization, role: "admin") }
  let!(:profile) { create(:invoice_billing_profile, organization: organization, name: "Lagoon Ledger Co", is_default: true) }
  let(:recipient) do
    create(:invoice_recipient, organization: organization, company: client, name: "Harbor Bakery Sample",
                               email: "books@harbor-bakery.example", default_rate: nil, payment_terms: "Net 15")
  end
  let(:key) { SecureRandom.uuid }
  let(:messages) { [] }

  before do
    [ Api::V1::Admin::InvoicesController, Api::V1::Admin::InvoiceSendSchedulesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { admin }
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(firm.id)
    end
    allow(InvoiceSendJob).to receive(:perform_later)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("test-key")
    allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")
    sent = messages
    allow(Resend::Emails).to receive(:send) { |message, *| sent << message; { "id" => "synthetic-#{sent.size}" } }
  end

  after { FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("invoice-center")) }

  def invoice_params
    { invoice_billing_profile_id: profile.id, invoice_recipient_id: recipient.id, company_id: client.id,
      invoice_date: "2026-12-28", line_items: [ { description: "Payroll services for December 2026", quantity: 1, rate: 450 } ] }
  end

  def save_and_send(amount_due: "450.00", recipients: [ "books@harbor-bakery.example" ], **extra)
    post "/api/v1/admin/invoices/save_and_send",
         params: { request_key: key, invoice: invoice_params, recipients: recipients, confirmed_total: "450.00",
                   confirmed_recipient_id: recipient.id, confirmed_amount_due: amount_due }.merge(extra), as: :json
  end

  def email_state
    get "/api/v1/admin/invoices/save_and_send_state", params: { request_key: key }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("email_state")
  end

  # Saved, numbered and its first email queued (the job is stubbed).
  def issued_with_send
    save_and_send
    expect(response).to have_http_status(:ok), response.body
    InvoiceSendSchedule.find(response.parsed_body.dig("send_schedule", "id"))
  end

  def pay(invoice, amount)
    InvoicePaymentService.record!(invoice: invoice, actor: admin, amount: amount, received_on: Date.new(2026, 12, 29),
                                  payment_method: "check", currency: "USD")
  end

  # Runs every email waiting for this invoice, as the queue would.
  def run_waiting_sends(invoice)
    InvoiceSendSchedule.where(invoice_id: invoice.id, status: %w[pending queued]).order(:id).each do |schedule|
      InvoiceScheduledSender.send!(schedule.id)
    rescue StandardError
      nil
    end
  end

  describe "a send that stopped (review 4)" do
    it "emails the amount due now when a send that never reached the email service is tried again after a part payment" do
      schedule = issued_with_send
      invoice = schedule.invoice
      storage = InvoiceArtifactStorageService.new
      allow(InvoiceArtifactStorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:download).and_raise(R2StorageService::DownloadError, "storage down")
      expect { InvoiceScheduledSender.send!(schedule.id) }.to raise_error(R2StorageService::DownloadError)
      expect(schedule.reload.status).to eq("failed")
      expect(schedule.delivery_unknown?).to be(false)
      allow(storage).to receive(:download).and_call_original
      pay(invoice, "200.00")

      save_and_send(amount_due: "250.00", seen_send_id: schedule.id)
      expect(response).to have_http_status(:ok), response.body
      run_waiting_sends(invoice)

      expect(messages.size).to eq(1)
      expect(messages.first[:text]).to include("The amount due is $250.00")
      expect(messages.first[:text]).not_to include("$450.00")
    end

    it "doesn't resend by itself when it isn't known whether a send went and the amount due changed since" do
      schedule = issued_with_send
      invoice = schedule.invoice
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      expect { InvoiceScheduledSender.send!(schedule.id) }.to raise_error(Net::ReadTimeout)
      expect(schedule.reload.delivery_unknown?).to be(true)
      sent = messages
      allow(Resend::Emails).to receive(:send) { |message, *| sent << message; { "id" => "synthetic-#{sent.size}" } }
      pay(invoice, "200.00")

      save_and_send(amount_due: "250.00", seen_send_id: schedule.id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["error"]).to include("isn't known whether", "Check with the customer")
      expect(schedule.reload.status).to eq("failed")
      run_waiting_sends(invoice)
      expect(messages).to be_empty

      # A new email, confirmed knowing the first may have gone, says $250.00.
      save_and_send(amount_due: "250.00", seen_send_id: schedule.id, unknown_acknowledged: true)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("send_schedule", "id")).not_to eq(schedule.id)
      run_waiting_sends(invoice)
      expect(messages.size).to eq(1)
      expect(messages.first[:text]).to include("The amount due is $250.00")
    end

    it "keeps words written in the send panel but refuses them once the amount due has changed" do
      schedule = issued_with_send
      invoice = schedule.invoice
      schedule.update_columns(status: "cancelled")
      post "/api/v1/admin/invoice_send_schedules", params: {
        invoice_id: invoice.id, recipients: [ "books@harbor-bakery.example" ], send_now: true,
        subject: "Your invoice", body: "Hello, $450.00 is due by January 12. Thank you."
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      panel = InvoiceSendSchedule.find(response.parsed_body.dig("invoice_send_schedule", "id"))
      pay(invoice, "200.00")

      InvoiceScheduledSender.send!(panel.id)
      expect(messages).to be_empty
      expect(panel.reload).to have_attributes(status: "failed")
      expect(panel.last_error).to include("$250.00", "Check the message")
      expect(panel.delivery_unknown?).to be(false)

      patch "/api/v1/admin/invoice_send_schedules/#{panel.id}", params: { retry: true }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["error"]).to include("$250.00", "Check the message")
    end

    describe "changing a send that waits, after a part payment" do
      let(:words) { { subject: "Your invoice", body: "Hello, $450.00 is due by January 12. Thank you." } }
      let(:waiting) do
        schedule = issued_with_send
        schedule.update_columns(status: "cancelled")
        post "/api/v1/admin/invoice_send_schedules", params: {
          invoice_id: schedule.invoice_id, recipients: [ "books@harbor-bakery.example" ], send_at: 1.hour.from_now.iso8601, **words
        }, as: :json
        expect(response).to have_http_status(:created), response.body
        InvoiceSendSchedule.find(response.parsed_body.dig("invoice_send_schedule", "id"))
      end

      # The Invoices page always sends the subject and message back.
      def change_and_run(schedule, **changes)
        patch "/api/v1/admin/invoice_send_schedules/#{schedule.id}",
              params: { recipients: [ "books@harbor-bakery.example" ], send_at: 2.hours.from_now.iso8601, **words, **changes }, as: :json
        expect(response).to have_http_status(:ok), response.body
        travel_to(3.hours.from_now) { InvoiceScheduledSender.send!(schedule.id) }
        schedule.reload
      end

      it "still refuses the old words when only the time or address changed" do
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, recipients: [ "accounts@harbor-bakery.example" ])
        expect(messages).to be_empty
        expect(waiting).to have_attributes(status: "failed")
        expect(waiting.last_error).to include("$450.00 was due", "$250.00 is due now")
      end

      it "still refuses them when only the subject changed, because the message names the old amount" do
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, subject: "Your December invoice")
        expect(messages).to be_empty
        expect(waiting).to have_attributes(status: "failed")
      end

      it "still refuses an old subject when only the message was cleared" do
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, body: "")
        expect(messages).to be_empty
        expect(waiting).to have_attributes(status: "failed")
      end

      it "sends the invoice's own email for the amount due now when the subject and message were both cleared" do
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, subject: "", body: "")
        expect(waiting).to have_attributes(status: "sent")
        expect(messages.sole[:text]).to include("The amount due is $250.00")
      end

      it "sends a message written again for the amount due now" do
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, body: "Hello, $250.00 is due by January 12. Thank you.")
        expect(waiting).to have_attributes(status: "sent")
        expect(messages.sole[:text]).to include("$250.00 is due")
      end

      it "sends a new subject with the invoice's own message made for the amount due now" do
        waiting.update_columns(rendered_subject: nil, rendered_body: nil)
        pay(waiting.invoice, "200.00")

        change_and_run(waiting, subject: "Your December invoice", body: "")
        expect(waiting).to have_attributes(status: "sent")
        expect(messages.sole).to include(subject: "Your December invoice")
        expect(messages.sole[:text]).to include("The amount due is $250.00")
      end
    end

    it "says an email scheduled for later is waiting, not being sent" do
      schedule = issued_with_send
      expect(email_state).to include("sending" => true)

      schedule.update_columns(send_at: 2.days.from_now)
      expect(email_state).to include("sending" => false, "next_action" => "none", "sentence" => a_string_including("is waiting to go on"))
    end
  end

  describe "all of an invoice's sends, not only the newest (review 4)" do
    it "never sends a second email when an older send is live behind a newer cancelled one" do
      older = issued_with_send
      older.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, first_claimed_at: nil,
                           last_error: "RuntimeError: provider down")
      newer = InvoiceSendSchedule.create!(organization: organization, finance_book: older.finance_book, invoice: older.invoice,
                                          created_by: admin, recipients: [ "accounts@harbor-bakery.example" ], send_at: Time.current)
      newer.update_columns(status: "cancelled")
      patch "/api/v1/admin/invoice_send_schedules/#{older.id}", params: { retry: true }, as: :json
      expect(response).to have_http_status(:ok), response.body

      save_and_send(seen_send_id: newer.id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("send_schedule", "id")).to eq(older.id)
      expect(InvoiceSendSchedule.where(invoice_id: older.invoice_id).count).to eq(2)
    end

    it "says a deleted invoice was emailed when an older send went and a newer one was cancelled" do
      older = issued_with_send
      older.update_columns(status: "sent", sent_at: 1.hour.ago, attempts: 1, first_claimed_at: 1.hour.ago)
      newer = InvoiceSendSchedule.create!(organization: organization, finance_book: older.finance_book, invoice: older.invoice,
                                          created_by: admin, recipients: [ "accounts@harbor-bakery.example" ], send_at: Time.current)
      newer.update_columns(status: "cancelled")
      older.invoice.archive!(actor: admin)

      save_and_send(seen_send_id: newer.id)
      expect(response).to have_http_status(:gone), response.body
      expect(response.parsed_body["error"]).to include("was emailed to books@harbor-bakery.example")
      expect(response.parsed_body["error"]).not_to include("wasn't emailed")
    end

    it "says it isn't known whether a deleted invoice's email went" do
      schedule = issued_with_send
      schedule.update_columns(status: "failed", attempts: 1, first_claimed_at: 1.minute.ago,
                              last_error: "#{InvoiceSendSchedule::UNCONFIRMED_ERROR}, so it may have been sent (Net::ReadTimeout)")
      schedule.invoice.archive!(actor: admin)

      save_and_send(seen_send_id: schedule.id)
      expect(response).to have_http_status(:gone), response.body
      expect(response.parsed_body["error"]).to include("isn't known whether")
      expect(response.parsed_body["error"]).not_to include("wasn't emailed")
    end
  end

  describe "a worker that stops (review 4)" do
    it "marks a send interrupted after 10 minutes when no worker holds it" do
      schedule = issued_with_send
      schedule.update_columns(status: "sending", attempts: 1, claimed_at: 11.minutes.ago, first_claimed_at: nil)
      InvoiceSendDispatchJob.perform_now
      expect(schedule.reload.status).to eq("failed")
      expect(schedule.last_error).to start_with(InvoiceSendSchedule::INTERRUPTED_ERROR)
      expect(schedule.delivery_unknown?).to be(false)
    end

    it "records the email as sent when a slow worker finishes after it was marked interrupted" do
      schedule = issued_with_send
      sent = messages
      allow(Resend::Emails).to receive(:send) do |message, *|
        sent << message
        # Recovery marks it interrupted while the email service is answering.
        InvoiceSendSchedule.where(id: schedule.id).update_all(status: "failed", last_error: InvoiceSendSchedule::INTERRUPTED_ERROR)
        { "id" => "synthetic-late" }
      end
      InvoiceScheduledSender.send!(schedule.id)

      expect(schedule.reload).to have_attributes(status: "sent", provider_reference: "synthetic-late", last_error: nil)
      expect(schedule.invoice.deliveries.where(provider_reference: "synthetic-late").count).to eq(1)
    end
  end

  # Every email state × every invoice state × what the person does, from the
  # page: Send (a first confirmation), Send again (following what the server
  # says, as the page does) and a reload. Checked: what goes out once the
  # queue runs, how many times, the amount in its text, and the sentence.
  describe "the rules as a table (review 4)" do
    def put_send(row, state)
      case state
      when "pending" then row.update_columns(status: "pending", send_at: Time.current)
      when "queued" then row.update_columns(status: "queued")
      when "sending" then row.update_columns(status: "sending", attempts: 1, claimed_at: Time.current)
      when "sent"
        row.update_columns(status: "sent", attempts: 1, claimed_at: 1.hour.ago, first_claimed_at: 1.hour.ago, sent_at: 1.hour.ago,
                           provider_reference: "synthetic-earlier")
      when "failed_before"
        row.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, last_error: "R2StorageService::DownloadError: storage down")
      when "failed_unknown"
        content = InvoiceEmailContent.for(row.invoice)
        row.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, first_claimed_at: 1.minute.ago,
                           rendered_subject: content[:subject], rendered_body: content[:body],
                           last_error: "#{InvoiceSendSchedule::UNCONFIRMED_ERROR}, so it may have been sent (Net::ReadTimeout)")
      when "cancelled" then row.update_columns(status: "cancelled")
      end
    end

    def with_sends(state)
      first = issued_with_send
      invoice = first.invoice
      older, newer = state.split("_then_")
      if state == "none"
        first.delete
      elsif newer
        put_send(first, older == "unknown" ? "failed_unknown" : older)
        second = InvoiceSendSchedule.create!(organization: organization, finance_book: invoice.finance_book, invoice: invoice,
                                             created_by: admin, recipients: [ "books@harbor-bakery.example" ], send_at: Time.current)
        put_send(second, newer)
      else
        put_send(first, state)
      end
      invoice.reload
    end

    def with_invoice_state(invoice, state)
      case state
      when "part_paid" then pay(invoice, "200.00")
      when "paid" then pay(invoice, "450.00")
      when "void" then invoice.update_columns(status: "voided")
      when "deleted", "draft_deleted" then invoice.archive!(actor: admin)
      end
    end

    def act(action, due)
      case action
      when "send" then save_and_send(amount_due: due)
      when "send_again"
        state = email_state
        save_and_send(amount_due: due, recipients: state["send_to"].presence || [ "books@harbor-bakery.example" ],
                      seen_send_id: state["seen_send_id"], unknown_acknowledged: state["confirm_note"].present? && !state["repeat"])
      end
    end

    # The rules, in plain terms: how many emails go out and what the page says.
    def expected_out(email, invoice_state, action)
      return 0 if invoice_state.in?(%w[paid void deleted draft_deleted])
      return 1 if email.in?(%w[pending queued pending_then_cancelled]) # the waiting one, once
      return 0 if email.in?(%w[sending sent sent_then_cancelled])
      return action == "reload" ? 0 : 1 if email == "none"

      action == "send_again" ? 1 : 0 # a stopped send is told first; it goes only after Send again
    end

    def expected_phrases(email, invoice_state)
      closed = invoice_state.in?(%w[paid void deleted])
      want = []
      want << "deleted" if invoice_state.in?(%w[deleted draft_deleted])
      want << "was voided" if invoice_state == "void"
      want << "paid in full" if invoice_state == "paid"
      want << "Saved as a draft" if invoice_state == "draft"
      want << "nothing was saved or sent" if invoice_state == "draft_deleted"
      want << "was emailed to" if email.in?(%w[sent sent_then_cancelled])
      want << "isn't known whether" if email.in?(%w[failed_unknown unknown_then_cancelled])
      want << "didn't go" if email == "failed_before"
      want << "was cancelled" if email.in?(%w[cancelled unknown_then_cancelled sent_then_cancelled])
      want << (closed ? "won't be sent" : "is being emailed to") if email.in?(%w[pending queued pending_then_cancelled])
      want << (closed ? "may have gone" : "is being emailed to") if email == "sending"
      if email == "none" && !invoice_state.start_with?("draft")
        want << (invoice_state == "deleted" ? "wasn't emailed" : "hasn't been emailed")
      end
      never = []
      never += [ "wasn't emailed", "nothing was sent", "Nothing was sent" ] if email.in?(%w[sent sent_then_cancelled failed_unknown unknown_then_cancelled sending])
      never << "Press Send again" if closed
      [ want, never ]
    end

    email_states = %w[none pending queued sending sent failed_before failed_unknown cancelled
                      sent_then_cancelled unknown_then_cancelled pending_then_cancelled]
    cases = email_states.product(%w[open part_paid paid void deleted]) + [ %w[none draft], %w[none draft_deleted] ]
    cases.each do |email, invoice_state|
      %w[send send_again reload].each do |action|
        it "#{email} × #{invoice_state} × #{action}" do
          if invoice_state.start_with?("draft")
            post "/api/v1/admin/invoices/save_and_send", params: { request_key: key, invoice: invoice_params, draft_only: true }, as: :json
            invoice = Invoice.find(response.parsed_body.dig("invoice", "id"))
          else
            invoice = with_sends(email)
          end
          with_invoice_state(invoice, invoice_state)
          due = invoice_state == "part_paid" ? "250.00" : "450.00"

          want, never = expected_phrases(email, invoice_state)
          sentence = email_state.fetch("sentence")
          want.each { |phrase| expect(sentence).to include(phrase) }
          never.each { |phrase| expect(sentence).not_to include(phrase) }

          act(action, due)
          answer = response.parsed_body
          never.each { |phrase| expect(answer["error"].to_s).not_to include(phrase) }
          run_waiting_sends(invoice)

          expect(messages.size).to eq(expected_out(email, invoice_state, action)), "#{response.status} #{answer['error']}"
          messages.each { |message| expect(message[:text]).to include("The amount due is $#{due}") }
          expect(messages.map { |message| message[:to] }.uniq.size).to be <= 1
        end
      end
    end
  end

  describe "the Invoices page's draft edit (review 4)" do
    it "keeps a payroll client this person can't open when it isn't changed, and refuses changing to one" do
      other = create(:company, organization: organization, name: "Reef Diner Sample")
      draft = create(:invoice, organization: organization, finance_book: organization.finance_books.first,
                               invoice_billing_profile: profile, invoice_recipient: recipient, company: client, status: "draft")
      allow(admin).to receive(:can_access_company?).and_call_original
      allow(admin).to receive(:can_access_company?).with(client.id).and_return(false)
      allow(admin).to receive(:can_access_company?).with(other.id).and_return(false)

      patch "/api/v1/admin/invoices/#{draft.id}", params: { invoice: { company_id: client.id, notes: "December" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(draft.reload).to have_attributes(company_id: client.id, notes: "December")

      patch "/api/v1/admin/invoices/#{draft.id}", params: { invoice: { company_id: other.id } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(draft.reload.company_id).to eq(client.id)
    end
  end
end
