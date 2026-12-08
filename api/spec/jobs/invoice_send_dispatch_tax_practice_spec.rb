# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): a due send schedule on a Tax Practice invoice (one that
# predates refuse_tax_practice_invoice_automation) is cancelled unsent and
# never rolls back the claim of every other due send.
RSpec.describe InvoiceSendDispatchJob, type: :job do
  let(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:book) { organization.finance_books.find_by!(is_default: true) }
  let!(:profile) { create(:invoice_billing_profile, organization: organization, finance_book: book) }

  before { allow(InvoiceSendJob).to receive(:perform_later) }

  def invoice_for(recipient, tagged: false)
    create(:invoice, :with_line_item, :generated, company: nil, organization: organization, finance_book: book,
      invoice_billing_profile: profile, invoice_recipient: recipient, tax_practice_origin: tagged)
  end

  # Written before the database guard existed: the owner skips triggers for
  # one insert inside the example's transaction.
  def pre_guard_schedule!(invoice)
    connection = ActiveRecord::Base.connection
    connection.execute("SET LOCAL session_replication_role = replica")
    schedule = InvoiceSendSchedule.new(organization: organization, finance_book: book, invoice: invoice,
      recipients: [ "taxpayer@example.test" ], send_at: 2.minutes.ago)
    schedule.save!(validate: false)
    connection.execute("SET LOCAL session_replication_role = origin")
    schedule
  end

  it "cancels a Tax Practice schedule unsent and still queues every other due send" do
    customer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book)
    taxpayer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true)
    restricted = pre_guard_schedule!(invoice_for(taxpayer, tagged: true))
    valid = InvoiceSendSchedule.create!(organization: organization, finance_book: book, invoice: invoice_for(customer),
      recipients: [ "customer@example.com" ], send_at: 1.minute.ago)

    described_class.perform_now

    expect(valid.reload.status).to eq("queued")
    expect(InvoiceSendJob).to have_received(:perform_later).with(valid.id)
    expect(restricted.reload).to have_attributes(status: "cancelled",
      last_error: "Tax Practice invoices are never emailed on a schedule")
    expect(InvoiceSendJob).not_to have_received(:perform_later).with(restricted.id)
    expect(InvoiceEvent.where(invoice_id: restricted.invoice_id)).to be_empty
  end

  it "refuses a new schedule on a Tax Practice invoice in the database" do
    taxpayer = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true)
    schedule = InvoiceSendSchedule.new(organization: organization, finance_book: book, invoice: invoice_for(taxpayer, tagged: true),
      recipients: [ "taxpayer@example.test" ], send_at: 1.minute.ago)
    expect(schedule).not_to be_valid
    expect { ActiveRecord::Base.transaction(requires_new: true) { schedule.save!(validate: false) } }
      .to raise_error(ActiveRecord::StatementInvalid, /tax_practice_invoice_automation_refused/)
  end
end
