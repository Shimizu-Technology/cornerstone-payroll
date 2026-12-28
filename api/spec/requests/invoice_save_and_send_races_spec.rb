# frozen_string_literal: true

require "rails_helper"
require "timeout"

# "Save and send" races, with real requests on their own threads and database
# connections (no transactional fixtures): what the person confirmed is what
# gets numbered and emailed, once. Every name here is made up, and no email
# leaves (the send job is only enqueued, and that is stubbed).
RSpec.describe "Invoice: save and send races", type: :request do
  self.use_transactional_tests = false

  let(:controllers) do
    [ Api::V1::Admin::InvoicesController, Api::V1::Admin::InvoiceSendSchedulesController ]
  end

  before do
    @workers = []
    @releases = []
    @firm = create(:company, name: "Lagoon Ledger Race Co", email: "office@lagoon-ledger.example")
    @organization = @firm.organization
    @client = create(:company, organization: @organization, name: "Harbor Bakery Race Sample", email: "books@harbor-bakery.example")
    @admin = create(:user, company: @firm, organization: @organization, role: "admin")
    @profile = create(:invoice_billing_profile, organization: @organization, name: "Lagoon Ledger Race Co", is_default: true)
    @recipient = create(:invoice_recipient, organization: @organization, company: @client, name: "Harbor Bakery Race Sample",
                                            email: "books@harbor-bakery.example", default_rate: nil, payment_terms: "Net 15")
    admin = @admin
    firm_id = @firm.id
    controllers.each do |controller|
      allow_any_instance_of(controller).to receive(:current_user) { admin }
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(firm_id)
    end
    allow(InvoiceSendJob).to receive(:perform_later)
  end

  after do
    # Let any held request finish before its rows are removed.
    @releases.each { |release| 3.times { release << true } }
    @workers.each { |worker| worker.join(30) || worker.kill }
    remove_organization!(@organization.id)
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("invoice-center"))
  end

  # Everything this example committed for its organization, its companies,
  # people and invoices.
  def remove_organization!(organization_id)
    connection = ApplicationRecord.connection
    ApplicationRecord.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      ids = {
        "organization_id" => [ organization_id ],
        "company_id" => Company.where(organization_id: organization_id).ids,
        "user_id" => User.where(organization_id: organization_id).ids,
        "invoice_id" => Invoice.unscoped.where(organization_id: organization_id).ids
      }
      columns = connection.select_rows(<<~SQL.squish)
        SELECT c.table_name, c.column_name FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
          AND c.column_name IN ('organization_id', 'company_id', 'user_id', 'invoice_id')
      SQL
      columns.each do |table, column|
        next if ids.fetch(column).empty?

        connection.execute("DELETE FROM #{connection.quote_table_name(table)} " \
                           "WHERE #{connection.quote_column_name(column)} IN (#{ids.fetch(column).join(', ')})")
      end
      connection.execute("DELETE FROM organizations WHERE id = #{Integer(organization_id)}")
    end
  end

  def invoice_params(rate: 450)
    { invoice_billing_profile_id: @profile.id, invoice_recipient_id: @recipient.id, company_id: @client.id,
      invoice_date: "2026-12-28", line_items: [ { description: "Payroll services for December 2026", quantity: 1, rate: rate } ] }
  end

  def send_params(key, **extra)
    { request_key: key, invoice: invoice_params, recipients: [ "books@harbor-bakery.example" ], confirmed_total: "450.00",
      confirmed_recipient_id: @recipient.id }.merge(extra)
  end

  # A real request on its own thread and database connection; the thread's
  # value is [status, body].
  def request_in_thread(method, path, params)
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        session = open_session
        session.public_send(method, path, params: params, as: :json)
        [ session.response.status, session.response.parsed_body ]
      end
    end
    @workers << worker
    worker
  end

  def pop(queue) = Timeout.timeout(15) { queue.pop }

  def result(worker) = worker.join(30)&.value || raise("request didn't finish")

  # Holds the first call of a controller step until released.
  def hold_first(method, arrived, release, only_if: -> { true })
    @releases << release
    calls = 0
    guard = Mutex.new
    allow_any_instance_of(Api::V1::Admin::InvoicesController).to receive(method).and_wrap_original do |original, *args|
      value = original.call(*args)
      first = guard.synchronize { only_if.call && (calls += 1) == 1 }
      if first
        arrived << value
        pop(release)
      end
      value
    end
  end

  it "makes one invoice, one number and one email from two requests with the same key, on a dedicated lock" do
    arrived = Queue.new
    release = Queue.new
    hold_first(:save_and_send_invoice!, arrived, release)
    key = SecureRandom.uuid

    first = request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key))
    invoice = pop(arrived)
    # The lock is held by its own connection, not a pooled session.
    holders = ApplicationRecord.connection.select_values(<<~SQL.squish)
      SELECT a.application_name FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE l.locktype = 'advisory' AND l.granted
    SQL
    expect(holders).to include(DedicatedAdvisoryLock::APPLICATION_NAME)

    second = request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key))
    sleep 0.5
    expect(second).to be_alive # waiting for the first click
    release << true

    statuses = [ result(first), result(second) ]
    expect(statuses.map(&:first)).to eq([ 200, 200 ]), statuses.inspect
    expect(statuses.map { |(_, body)| body.dig("invoice", "id") }.uniq).to eq([ invoice.id ])
    expect(Invoice.where(finance_book_id: invoice.finance_book_id).count).to eq(1)
    expect(invoice.reload.invoice_number).not_to start_with("DRAFT-")
    expect(invoice.artifacts.count).to eq(1)
    expect(InvoiceSendSchedule.where(invoice_id: invoice.id).count).to eq(1)
    expect(InvoiceSendJob).to have_received(:perform_later).once
  end

  it "tells a second click that the first is still being saved when it waits too long" do
    stub_const("InvoiceSaveAndSendActions::SAVE_AND_SEND_LOCK_WAIT_SECONDS", 0.3)
    arrived = Queue.new
    release = Queue.new
    hold_first(:save_and_send_invoice!, arrived, release)
    key = SecureRandom.uuid

    first = request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key))
    pop(arrived)
    second = result(request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key)))
    release << true

    expect(second.first).to eq(409)
    expect(second.last["error"]).to eq("This invoice is still being saved from your first click. Wait a moment, then check again.")
    expect(result(first).first).to eq(200)
    expect(Invoice.where(organization_id: @organization.id).count).to eq(1)
  end

  it "never numbers or emails a total changed by another screen after the check" do
    arrived = Queue.new
    release = Queue.new
    hold_first(:save_and_send_change, arrived, release)
    key = SecureRandom.uuid

    sender = request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key))
    pop(arrived)
    # Another screen edits the draft, on its own connection, after the check.
    invoice = Invoice.where(organization_id: @organization.id).sole
    editor = result(request_in_thread(:patch, "/api/v1/admin/invoices/#{invoice.id}", { invoice: { line_items: [
      { id: invoice.line_items.first.id, description: "Payroll services for December 2026", quantity: 1, rate: 500 }
    ] } }))
    expect(editor.first).to eq(200), editor.inspect
    release << true

    status, body = result(sender)
    expect(status).to eq(409), body.inspect
    expect(body).to include("step" => "confirm")
    expect(body["error"]).to include("The total is now $500.00, not the $450.00 you confirmed", "Nothing was sent")
    expect(invoice.reload).to have_attributes(status: "draft", total_amount: 500.to_d)
    expect(invoice.issued_at).to be_nil
    expect(invoice.artifacts).to be_empty
    expect(InvoiceSendSchedule.where(invoice_id: invoice.id)).to be_empty
  end

  it "sends one email when this page and the Invoices page send the same invoice at once" do
    key = SecureRandom.uuid
    first = result(request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key)))
    expect(first.first).to eq(200), first.inspect
    invoice = Invoice.find(first.last.dig("invoice", "id"))
    cancelled = InvoiceSendSchedule.where(invoice_id: invoice.id).sole
    cancelled.update_columns(status: "cancelled")

    arrived = Queue.new
    release = Queue.new
    # Held inside the invoice's row lock, after "is there a live send?".
    hold_first(:save_and_send_change, arrived, release, only_if: -> { Invoice.connection.transaction_open? })
    this_page = request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(key, seen_send_id: cancelled.id))
    pop(arrived)
    invoices_page = request_in_thread(:post, "/api/v1/admin/invoice_send_schedules",
                                      { invoice_id: invoice.id, recipients: [ "books@harbor-bakery.example" ], send_now: true })
    sleep 0.5
    expect(invoices_page).to be_alive # waiting on the invoice's row lock
    release << true

    expect(result(this_page).first).to eq(200)
    status, body = result(invoices_page)
    expect(status).to eq(422), body.inspect
    expect(body["error"]).to eq("Invoice #{invoice.invoice_number} is already being emailed to books@harbor-bakery.example. " \
                                "Wait for that email to finish before sending another.")
    expect(InvoiceSendSchedule.where(invoice_id: invoice.id).order(:id).pluck(:status)).to eq(%w[cancelled pending])

    # The Invoices page may send again once that one is sent, as today.
    InvoiceSendSchedule.where(invoice_id: invoice.id, status: "pending").update_all(status: "sent", sent_at: Time.current)
    again = result(request_in_thread(:post, "/api/v1/admin/invoice_send_schedules",
                                     { invoice_id: invoice.id, recipients: [ "books@harbor-bakery.example" ], send_now: true }))
    expect(again.first).to eq(201), again.inspect
  end

  # Every path locks the invoice before its sends, so "Send again" here and
  # Retry on the Invoices page can't deadlock or both queue an email.
  it "locks the invoice before the send when the Invoices page retries a failed email" do
    first = result(request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(SecureRandom.uuid)))
    expect(first.first).to eq(200), first.inspect
    schedule = InvoiceSendSchedule.where(invoice_id: first.last.dig("invoice", "id")).sole
    schedule.update_columns(status: "failed", attempts: 1, claimed_at: 1.minute.ago, last_error: "RuntimeError: provider down")

    holding = Queue.new
    release = Queue.new
    @releases << release
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Invoice.transaction do
          Invoice.lock.find(schedule.invoice_id)
          holding << true
          pop(release)
        end
      end
    end
    @workers << holder
    pop(holding)
    retry_request = request_in_thread(:patch, "/api/v1/admin/invoice_send_schedules/#{schedule.id}", { retry: true })
    sleep 0.5
    expect(retry_request).to be_alive # waiting for the invoice

    # It waits for the invoice without holding the send row.
    expect do
      InvoiceSendSchedule.transaction do
        InvoiceSendSchedule.connection.execute("SELECT id FROM invoice_send_schedules WHERE id = #{schedule.id} FOR UPDATE NOWAIT")
      end
    end.not_to raise_error
    release << true

    expect(result(retry_request).first).to eq(200)
    expect(schedule.reload.status).to eq("pending")
  end

  # Holds the invoice's row on its own connection until released.
  def hold_invoice(invoice_id)
    holding = Queue.new
    release = Queue.new
    @releases << release
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Invoice.transaction do
          Invoice.lock.find(invoice_id)
          holding << true
          pop(release)
        end
      end
    end
    @workers << holder
    pop(holding)
    release
  end

  def send_row_free?(schedule_id)
    InvoiceSendSchedule.transaction do
      InvoiceSendSchedule.connection.execute("SELECT id FROM invoice_send_schedules WHERE id = #{Integer(schedule_id)} FOR UPDATE NOWAIT")
    end
    true
  rescue ActiveRecord::LockWaitTimeout, ActiveRecord::StatementInvalid
    false
  end

  # The sender takes the invoice's row before its send's, when it claims and
  # when it records the delivery, like every other path (review 4).
  it "locks the invoice before the send in the sender, both to claim and to record the delivery" do
    first = result(request_in_thread(:post, "/api/v1/admin/invoices/save_and_send", send_params(SecureRandom.uuid)))
    expect(first.first).to eq(200), first.inspect
    schedule = InvoiceSendSchedule.where(invoice_id: first.last.dig("invoice", "id")).sole
    allow(StagingMailTransport).to receive(:available?).and_return(true)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("INVOICE_MAILER_FROM_EMAIL").and_return("invoices@example.com")
    delivering = Queue.new
    answer = Queue.new
    @releases << answer
    allow(StagingMailTransport).to receive(:deliver) do
      delivering << true
      pop(answer)
      { "id" => "synthetic-ordered" }
    end

    claim_release = hold_invoice(schedule.invoice_id)
    sender = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { InvoiceScheduledSender.send!(schedule.id) }
    end
    @workers << sender
    sleep 0.5
    expect(sender).to be_alive # waiting for the invoice to claim
    expect(send_row_free?(schedule.id)).to be(true)
    claim_release << true
    pop(delivering)

    record_release = hold_invoice(schedule.invoice_id)
    answer << true
    sleep 0.5
    expect(sender).to be_alive # waiting for the invoice to record the delivery
    expect(send_row_free?(schedule.id)).to be(true)
    record_release << true

    expect(sender.join(30)).to be_truthy
    expect(schedule.reload).to have_attributes(status: "sent", provider_reference: "synthetic-ordered")
  end
end
