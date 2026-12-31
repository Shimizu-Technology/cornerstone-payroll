# frozen_string_literal: true

require "rails_helper"

# p2.57: tax_return_payments and tax_portal_share_requests are isolated Tax
# tables, proven under the real non-owner payroll_app role, with their own
# guards: a recorded payment and a named person never change, nothing is
# deleted, and a return's payments live in one place.
RSpec.describe "Tax bill payments and share requests database guards", :rls do
  include EnforcedRlsHelpers
  include TaxConsentSpecHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org) { create(:organization) }
  let!(:other_org) { create(:organization) }
  let!(:company) { create(:company, organization: org) }
  let!(:staff_user) { create(:user, organization: org, company: nil, role: :tax_only) }
  let!(:taxpayer) { create(:user, organization: org, company: nil, role: :tax_client) }
  let!(:helper) { create(:user, organization: org, company: nil, role: :tax_client) }
  let!(:client) { staff { TaxClient.create!(organization: org, first_name: "Rosa", last_name: "Demo") } }
  let!(:neighbor) { staff { TaxClient.create!(organization: org, first_name: "Neighbor", last_name: "Demo") } }
  let!(:tax_return) { staff { TaxReturn.create!(organization: org, tax_client: client, tax_year: 2026, base_fee_cents: 40_000, portal_visible: true) } }
  let!(:consent) do
    tax_consent!(client, clean_tax_document!(tax_return), purpose: "portal_third_party_access", recipient_name: "Tomas Demo")
  end
  let!(:self_link) { link!(client, taxpayer, "self") }
  let!(:view_link) { link!(client, helper, "authorized_representative", "sec_7216_disclosure_consent", consent) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def staff(organization = org, &)
    TenantScope.with_tax_staff(organization.id, &)
  end

  def link!(tax_client, user, relationship, basis = nil, consent = nil)
    staff do
      TaxClientAccountLink.create!(organization: org, tax_client: tax_client, user: user, relationship: relationship,
        authorization_basis: basis, tax_return_consent: consent, status: "active", accepted_at: Time.current)
    end
  end

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def payment!(**attributes)
    staff do
      TaxReturnPayment.create!({ organization: org, tax_client: client, tax_return: tax_return, amount_cents: 25_000,
        received_on: PayrollBusinessClock.today, payment_method: "cash", request_key: SecureRandom.hex(16),
        recorded_by: staff_user }.merge(attributes))
    end
  end

  def request!(link: self_link, tax_client: client)
    TaxPortalShareRequest.create!(organization: org, tax_client: tax_client, tax_return_consent: consent,
      requested_by_link_id: link.id, person_name: "Tomas Demo", email: "tomas@example.test", relationship: "relative")
  end

  def portal(link, tax_client = client, &)
    TenantScope.with_tax_portal(org.id, tax_client.id, link_id: link.id, &)
  end

  it "registers both tables with forced Tax RLS and their guards" do
    %w[tax_return_payments tax_portal_share_requests].each do |table|
      expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include(table)
      status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == table }
      expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true)
    end
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "never changes or deletes a recorded payment, and removes one once" do
    payment = payment!
    staff do
      refused(/never changes/) { TaxReturnPayment.where(id: payment.id).update_all(amount_cents: 1) }
      refused(/never deleted/) { TaxReturnPayment.where(id: payment.id).delete_all }
      refused(/tax_return_payments_removal_check/) { payment.update_columns(removed_at: Time.current) }
      payment.update!(removed_at: Time.current, removed_by: staff_user, removal_reason: "Typed twice")
      refused(/stays removed/) { payment.update_columns(removed_at: nil, removed_by_id: nil, removal_reason: nil) }
    end
  end

  it "keeps payments in one place: the return or its invoice" do
    book = org.finance_books.find_by!(is_default: true)
    invoice = create(:invoice, :with_line_item, company: nil, organization: org, finance_book: book, tax_practice_origin: true,
      invoice_billing_profile: create(:invoice_billing_profile, organization: org, finance_book: book, is_default: true),
      invoice_recipient: create(:invoice_recipient, company: nil, organization: org, finance_book: book, tax_practice_origin: true))
    payment = payment!
    staff do
      refused(/already has payments/) { tax_return.update_columns(linked_invoice_id: invoice.id) }
      payment.update!(removed_at: Time.current, removed_by: staff_user, removal_reason: "Moved to the invoice")
      tax_return.update_columns(linked_invoice_id: invoice.id)
    end
    refused(/recorded on its invoice/) { payment! }
  end

  it "lists its grants in db/rls_runtime_role.sql, like every other Tax function and undeletable table" do
    sql = File.read(Rails.root.join("db/rls_runtime_role.sql"))
    RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.each_key do |signature|
      expect(sql).to match(/GRANT EXECUTE ON FUNCTION #{Regexp.escape(signature[/\A\w+/])}\(/), signature
    end
    expect(sql).to include("GRANT EXECUTE ON FUNCTION tax_portal_payment_instructions() TO payroll_app;")
    TaxBillSharingGuards::TABLES.each { |table| expect(sql).to include("REVOKE DELETE ON TABLE public.#{table} FROM payroll_app;") }
  end

  it "takes one invoice payment per key, and still takes payments without one" do
    book = org.finance_books.find_by!(is_default: true)
    invoice, other = Array.new(2) { create(:invoice, :with_line_item, company: company, organization: org, finance_book: book) }
    row = { organization_id: org.id, amount: 10, received_on: PayrollBusinessClock.today, payment_method: "cash" }
    key = SecureRandom.hex(16)
    [ [ invoice, key ], [ other, key ], [ invoice, nil ], [ invoice, nil ] ].each do |target, request_key|
      InvoicePayment.create!(row.merge(invoice: target, request_key: request_key))
    end
    refused(/idx_invoice_payments_request_key/) { InvoicePayment.new(row.merge(invoice: invoice, request_key: key)).save!(validate: false) }
    refused(/check_invoice_payments_request_key/) { InvoicePayment.new(row.merge(invoice: invoice, request_key: "short")).save!(validate: false) }
  end

  context "under the runtime role" do
    before { enforce_as_runtime_role! }

    it "lets staff alone say a consent's paper is in the firm's file, never the portal" do
      terms = { organization: org, tax_client: client, consent_kind: "disclosure", purpose_key: "portal_third_party_access",
        recipient_name: "Someone Demo", disclosure_version: "2026.1", disclosure_text_sha256: "d" * 64, signature_method: "staff_offline",
        paper_on_file: true, signer_name: "Rosa Demo", granted_at: 1.hour.ago, copy_delivered_at: 1.hour.ago,
        copy_delivery_channel: "in_person" }
      portal(self_link) { refused(/only staff say a signed paper is in the firm's file/) { TaxReturnConsent.create!(terms) } }
      expect(staff { TaxReturnConsent.create!(terms) }).to be_persisted
    end

    it "shows payments to this firm's Tax staff only: no portal, no other firm, no Payroll scope" do
      payment!
      expect(staff { TaxReturnPayment.count }).to eq(1)
      expect(staff(other_org) { TaxReturnPayment.count }).to eq(0)
      expect(portal(self_link) { TaxReturnPayment.count }).to eq(0)
      expect(TenantScope.as_system(reason: "Prove Payroll reads no Tax payments") { TaxReturnPayment.count }).to eq(0)
      staff { refused(/never deleted/) { TaxReturnPayment.delete_all } }
    end

    it "lets only the taxpayer's own link ask and look, and never invite or change anything" do
      request = portal(self_link) { request! }
      expect(portal(self_link) { TaxPortalShareRequest.pluck(:id) }).to eq([ request.id ])
      expect(portal(view_link) { TaxPortalShareRequest.count }).to eq(0)
      expect(staff(other_org) { TaxPortalShareRequest.count }).to eq(0)
      expect(TenantScope.as_system(reason: "Prove Payroll reads no share requests") { TaxPortalShareRequest.count }).to eq(0)

      portal(self_link) do
        expect(TaxPortalShareRequest.where(id: request.id).update_all(status: "dismissed", closed_at: Time.current)).to eq(0)
      end
      staff do
        refused(/never changes/) { TaxPortalShareRequest.where(id: request.id).update_all(email: "else@example.test") }
        refused(/never deleted/) { TaxPortalShareRequest.delete_all }
        TaxPortalShareRequest.find(request.id).close!("dismissed", actor: staff_user)
        refused(/stays closed/) { TaxPortalShareRequest.where(id: request.id).update_all(status: "open", closed_at: nil, closed_by_id: nil) }
      end
    end

    it "refuses a request from a view-only link, for another client, or in another link's name" do
      portal(view_link) { refused(/row-level security/) { request!(link: view_link) } }
      portal(self_link) do
        refused(/row-level security/) { request!(link: view_link) }
        attributes = { organization_id: org.id, tax_client_id: neighbor.id, tax_return_consent_id: consent.id,
          requested_by_link_id: self_link.id, person_name: "Tomas Demo", email: "tomas@example.test", relationship: "relative",
          created_at: Time.current, updated_at: Time.current }
        refused(/row-level security|foreign key/) { TaxPortalShareRequest.insert_all!([ attributes ]) }
      end
    end

    it "gives a portal session its own firm's how-to-pay text and no settings row" do
      staff { TaxPracticeSetting.create!(organization: org, payment_instructions: "Pay at 1 Demo Street.") }
      staff(other_org) { TaxPracticeSetting.create!(organization: other_org, payment_instructions: "Someone else's text") }
      portal(self_link) do
        expect(TaxPracticeSetting.portal_payment_instructions).to eq("Pay at 1 Demo Street.")
        expect(TaxPracticeSetting.count).to eq(0)
      end
      expect(staff { TaxPracticeSetting.portal_payment_instructions }).to be_nil
    end
  end
end
