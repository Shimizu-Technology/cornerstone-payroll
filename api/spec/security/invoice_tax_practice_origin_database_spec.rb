# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): the §7216 Invoice Center seam, proven under the real non-owner
# payroll_app role. No new row-level-security table: invoices and
# invoice_recipients stay RLS-exempt Payroll tables, so a Tax staff scope
# creates and links a tagged invoice without entering a Payroll scope. The
# tag never changes, no live recurrence or send schedule exists on a tagged
# invoice or recipient, a return links only to a tagged invoice of its own
# organization, and company_has_tax_or_website_links answers the transfer
# check from the Payroll system scope.
RSpec.describe "Invoice tax_practice_origin database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:book_a) { org_a.finance_books.find_by!(is_default: true) }
  let!(:book_b) { org_b.finance_books.find_by!(is_default: true) }
  let!(:profile_a) { create(:invoice_billing_profile, organization: org_a, finance_book: book_a, is_default: true) }
  let!(:customer_a) { create(:invoice_recipient, organization: org_a, company: nil, finance_book: book_a) }
  let!(:payroll_invoice) do
    create(:invoice, :with_line_item, :generated, organization: org_a, company: nil, finance_book: book_a,
      invoice_billing_profile: profile_a, invoice_recipient: customer_a)
  end
  let!(:creator) { create(:user, organization: org_a, company: company_a, role: "org_admin") }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  # Simulates a row written before the recipient guard: the owner skips
  # triggers for one statement inside the example's transaction.
  def without_recipient_guard
    connection.execute("RESET ROLE")
    connection.execute("SET LOCAL session_replication_role = replica")
    yield
    connection.execute("SET LOCAL session_replication_role = origin")
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  def tax_return!(organization, business: false)
    TenantScope.with_tax_staff(organization.id) do
      client = if business
        TaxClient.create!(organization: organization, client_type: "business", business_name: "Guarded Business LLC")
      else
        TaxClient.create!(organization: organization, client_type: "individual", first_name: "Guarded", last_name: "Filer")
      end
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, base_fee_cents: 10_000)
    end
  end

  # What TaxReturnInvoiceLinksController does, inside the organization's Tax
  # staff scope only.
  def tagged_invoice!(organization, book)
    TenantScope.with_tax_staff(organization.id) do
      recipient = InvoiceRecipient.create!(organization_id: organization.id, finance_book: book, tax_practice_origin: true,
        name: "Filer, Guarded", email: "guarded@example.test")
      invoice = Invoice.new(organization_id: organization.id, finance_book: book, invoice_recipient: recipient,
        invoice_billing_profile: InvoiceBillingProfile.ensure_default_for!(organization, finance_book: book),
        invoice_date: Date.new(2026, 12, 1), tax_practice_origin: true, created_by: creator)
      invoice.line_items.build(line_kind: "service_fee", item_name: "Tax preparation", description: "Tax preparation", quantity: 1,
        rate: 100, position: 0)
      invoice.save!
      InvoiceEvent.record!(invoice: invoice, event_type: "draft_created", actor: creator)
      invoice
    end
  end

  it "adds no row-level-security table and keeps the registered isolated definer functions" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsTables::RLS_EXEMPT_TABLES).to include("invoices", "invoice_recipients")
    # company_has_tax_or_website_links shipped with the Tax Client Master (#971).
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE => "s")
    InvoiceTaxPracticeOriginGuards::FUNCTION_NAMES.each do |name|
      expect(connection.select_value("SELECT prosecdef FROM pg_proc WHERE proname = #{connection.quote(name)}")).to be(false)
      expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(name => InvoiceTaxPracticeOriginGuards::TRIGGER_FUNCTION_ATTRIBUTES)
    end
    foreign_keys = connection.select_values("SELECT conname FROM pg_constraint WHERE conrelid = 'tax_returns'::regclass AND contype = 'f'")
    expect(foreign_keys).to include("fk_tax_returns_linked_invoice_tenant")
    expect(Invoice.column_defaults).to include("tax_practice_origin" => false)
    expect(InvoiceRecipient.column_defaults).to include("tax_practice_origin" => false)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "creates and links a tagged invoice from a Tax staff scope as payroll_app, and Payroll-visible scopes leave it out" do
    tax_return = tax_return!(org_a)
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)

    invoice = tagged_invoice!(org_a, book_a)
    TenantScope.with_tax_staff(org_a.id) do
      tax_return.update!(linked_invoice_id: invoice.id)
      expect(tax_return.reload.linked_invoice_id).to eq(invoice.id)
    end

    TenantScope.as_system(reason: "Prove Payroll scopes leave out Tax Practice invoices") do
      expect(Invoice.payroll_visible.where(organization_id: org_a.id).pluck(:id)).to eq([ payroll_invoice.id ])
      expect(InvoiceRecipient.payroll_visible.where(organization_id: org_a.id).pluck(:id)).to eq([ customer_a.id ])
      expect(InvoiceRecipient.eligible_for_firm_reports(org_a).pluck(:id)).to eq([ customer_a.id ])
      expect(FinanceOverviewSummary.new(finance_book: book_a, as_of: Date.new(2027, 1, 1)).call.to_json).to include("300")
      # The tax_returns row stays invisible to Payroll.
      expect(connection.select_value("SELECT count(*) FROM tax_returns")).to eq(0)
    end
  end

  it "keeps the tag fixed, refuses automation on tagged invoices and links a return only to its own tagged invoice" do
    tax_return = tax_return!(org_a)
    enforce_as_runtime_role!
    invoice = tagged_invoice!(org_a, book_a)
    invoice_b = tagged_invoice!(org_b, book_b)

    TenantScope.as_system(reason: "Prove the tax_practice_origin guards") do
      refused(/invoice_tax_practice_origin_fixed/) { connection.execute("UPDATE invoices SET tax_practice_origin = false WHERE id = #{invoice.id}") }
      refused(/invoice_tax_practice_origin_fixed/) { connection.execute("UPDATE invoices SET tax_practice_origin = true WHERE id = #{payroll_invoice.id}") }
      refused(/invoice_tax_practice_origin_fixed/) do
        connection.execute("UPDATE invoice_recipients SET tax_practice_origin = true WHERE id = #{customer_a.id}")
      end

      schedule = InvoiceSendSchedule.new(organization: org_a, finance_book: book_a, invoice: invoice, recipients: [ "a@example.test" ],
        send_at: Time.current)
      expect(schedule).not_to be_valid
      refused(/tax_practice_invoice_automation_refused/) { schedule.save!(validate: false) }

      recurrence = InvoiceRecurrence.new(organization: org_a, finance_book: book_a, source_invoice: invoice, start_on: Date.new(2027, 1, 1),
        next_on: Date.new(2027, 1, 1), interval_unit: "month", interval_count: 1, due_after_days: 30, time_zone: "Pacific/Guam")
      expect(recurrence).not_to be_valid
      refused(/tax_practice_invoice_automation_refused/) { recurrence.save!(validate: false) }

      # A Payroll invoice never bills a tagged recipient.
      tax_recipient_id = invoice.invoice_recipient_id
      refused(/tax_practice_recipient_needs_tax_invoice/) do
        connection.execute("UPDATE invoices SET invoice_recipient_id = #{tax_recipient_id} WHERE id = #{payroll_invoice.id}")
      end
      refused(/tax_practice_recipient_needs_tax_invoice/) do
        Invoice.new(organization: org_a, finance_book: book_a, invoice_billing_profile: profile_a, invoice_recipient_id: tax_recipient_id,
          invoice_number: "GUARD-1", invoice_date: Date.new(2026, 12, 1)).save!(validate: false)
      end

      # A row from before that guard is still refused automation.
      without_recipient_guard do
        connection.execute("UPDATE invoices SET invoice_recipient_id = #{tax_recipient_id} WHERE id = #{payroll_invoice.id}")
      end
      refused(/tax_practice_invoice_automation_refused/) do
        InvoiceSendSchedule.new(organization: org_a, finance_book: book_a, invoice: payroll_invoice, recipients: [ "a@example.test" ],
          send_at: Time.current).save!(validate: false)
      end
      connection.execute("UPDATE invoices SET invoice_recipient_id = #{customer_a.id} WHERE id = #{payroll_invoice.id}")
      expect(InvoiceSendSchedule.create!(organization: org_a, finance_book: book_a, invoice: payroll_invoice,
        recipients: [ "a@example.test" ], send_at: Time.current)).to be_persisted
    end

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_return_linked_invoice_untagged/) do
        connection.execute("UPDATE tax_returns SET linked_invoice_id = #{payroll_invoice.id} WHERE id = #{tax_return.id}")
      end
      refused(/tax_return_linked_invoice_untagged/) do
        connection.execute("UPDATE tax_returns SET linked_invoice_id = #{invoice_b.id} WHERE id = #{tax_return.id}")
      end
      connection.execute("UPDATE tax_returns SET linked_invoice_id = #{invoice.id} WHERE id = #{tax_return.id}")
      other = TaxReturn.create!(organization: org_a, tax_client_id: tax_return.tax_client_id, tax_year: 2025)
      refused(/idx_tax_returns_linked_invoice/) do
        connection.execute("UPDATE tax_returns SET linked_invoice_id = #{invoice.id} WHERE id = #{other.id}")
      end
    end
  end

  it "answers company_has_tax_or_website_links for the transfer check from the Payroll system scope as payroll_app" do
    tax_return = tax_return!(org_a, business: true)
    enforce_as_runtime_role!
    check = -> { connection.select_value("SELECT company_has_tax_or_website_links(#{company_a.id})") }

    TenantScope.as_system(reason: "Transfer check before any link") { expect(check.call).to be(false) }
    TenantScope.as_tax_system(reason: "Spec company link", actor: "spec", organization_id: org_a.id) do
      TaxClient.where(id: tax_return.tax_client_id).update_all(linked_company_id: company_a.id)
    end
    TenantScope.as_system(reason: "Transfer check after a link") { expect(check.call).to be(true) }
    TenantScope.with_tax_staff(org_b.id) { expect(check.call).to be(false) }
  end
end
