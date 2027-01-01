# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Tax return bill delivery", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, portal_host_label: "sample-tax", demo: demo) }
  let(:demo) { false }
  let(:preparer) { staff_for(organization) }
  let(:tax_client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Sample", last_name: "Filer", email: "sample@example.test")
    end
  end
  let(:tax_return) do
    as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: tax_client, tax_year: 2026, form_type: "1040", base_fee_cents: 14_000,
        fee_line_items: [ { label: "Private item", amount_cents: 2_000 } ], discount_amount_cents: 1_000,
        discount_reason: "Private reason", payment_notes: "Private receipt")
    end
  end
  let(:path) { "/api/v1/tax_practice/returns/#{tax_return.id}/bill" }
  let(:portal_user) { create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_bill_client") }
  let(:due_on) { "2027-01-23" }

  before do
    tax_workspace_on!(organization)
    allow(TaxPortal::EmailHold).to receive(:held?).and_return(false)
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "accepted" })
    allow(TaxReturns::StageNotice).to receive(:schedule_deliveries).and_call_original
    allow(TaxPortalOriginRegistry).to receive(:portal_origin).with("sample-tax").and_return("https://sample-tax.portal.example.test")
    as_tax_staff(organization) do
      TaxPracticeSetting.create!(organization: organization, firm_name: "Sample Office", firm_phone: "671-555-0100",
        firm_email: "office@example.test", payment_instructions: "Pay by check at the office.")
    end
  end

  def staff_for(org)
    create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_bill_#{SecureRandom.hex(5)}").tap { |user| tax_grant!(user, org) }
  end

  def portal_on!
    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  def own_login!(preference: "email")
    portal_on!
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: tax_client, user: portal_user, relationship: "self",
        status: "active", accepted_at: Time.current, notification_preference: preference)
    end
  end

  def preview
    get path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("preview")
  end

  def send_bill(key: SecureRandom.hex(16), plan: preview, date: due_on)
    post path, headers: tax_sign_in(preparer), as: :json, params: plan.merge("request_key" => key, "due_on" => date)
  end

  def notices
    as_tax_staff(organization) { TaxReturns::BillDelivery.scope(tax_return).order(:id).to_a }
  end

  def deliver(notice)
    travel_to(notice.deliver_after + 1.second) do
      TaxReturns::StageNoticeDelivery.run!(organization_id: organization.id, notice_id: notice.id)
    end
  end

  def pdf_text(bytes)
    pages = PDF::Reader.new(StringIO.new(bytes)).pages
    expect(pages.size).to eq(1)
    pages.first.text
  end

  it "saves and publishes once as a preparer, queues one email, and replays the answer after a lost response" do
    own_login!(preference: "action_needed")
    plan = preview
    expect(plan).to include("method" => "portal", "show_return" => true, "skip_reason" => nil, "balance_cents" => 15_000)
    key = SecureRandom.hex(16)
    send_bill(key: key, plan: plan)
    expect(response).to have_http_status(:ok), response.body
    saved = response.parsed_body
    send_bill(key: key, plan: plan)
    expect(response.parsed_body).to eq(saved)
    expect(saved).to include("bill_shared" => true, "portal_visible" => true, "bill_due_on" => due_on)
    expect(TaxReturns::StageNotice).to have_received(:schedule_deliveries).once
    notice = notices.sole
    events = as_tax_staff(organization) { tax_return.workflow_events.where(event_type: "bill_prepared").to_a }
    expect(events.sole.description).to eq("Bill saved and email queued")

    expect(deliver(notice)).to eq(:sent)
    expect(deliver(notice)).to eq(:gone)
    expect(PortalNotifications::Transport).to have_received(:deliver).once do |payload, idempotency_key:|
      expect(idempotency_key).to eq("tax-stage-notice-#{notice.id}")
      expect(payload[:text]).to include("Sign in to see your bill", "https://sample-tax.portal.example.test")
      expect(payload).not_to have_key(:attachments)
      expect(payload.values_at(:subject, :text, :html).join).not_to include("1040", "Private", "150.00")
    end
    get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("return", "bill_delivery", "last")).to include("status" => "sent")
  end

  it "emails the amount only in a one-page PDF when the client has no sign-in" do
    expect(preview).to include("method" => "pdf", "show_return" => false, "skip_reason" => nil)
    send_bill
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("portal_visible" => false, "bill_shared" => false)
    expect(deliver(notices.sole)).to eq(:sent)
    expect(PortalNotifications::Transport).to have_received(:deliver).once do |payload|
      expect(payload[:subject]).to eq("Your bill is ready")
      expect(payload.values_at(:subject, :text, :html).join).not_to include("1040", "Private", "150.00", "2026")
      attachment = payload.fetch(:attachments).sole
      text = pdf_text(attachment.fetch(:content).pack("C*"))
      expect(text).to include("Sample Office", "671-555-0100", "Sample", "Filer", "2026 tax return",
        "Fee: $150.00", "Paid: $0.00", "Still owed: $150.00", "January 23, 2027", "Pay by check at the office.")
      expect(text).not_to include("Private", "1040")
    end
    audit = tax_audit_entries.map { |entry| [ entry.reason, entry.metadata ] }.to_json
    expect(audit).not_to include("sample@example.test", "1040", "Private", "15000", "150.00", due_on, "Your bill is ready")
  end

  it "prepares a print with no email or portal publication, and audits preview and print" do
    as_tax_staff(organization) { tax_client.update!(email: nil) }
    expect(preview).to include("method" => "print", "show_return" => false)
    send_bill
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("bill_delivery", "last", "status")).to eq("printed")
    expect(pdf_text(Base64.strict_decode64(response.parsed_body.fetch("pdf_base64")))).to include("Tax bill")
    expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
    expect(notices.sole.channel).to eq("manual")
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response.media_type).to eq("application/pdf")
    get "#{path}/pdf", headers: tax_sign_in(preparer), params: { purpose: "print" }
    expect(response.media_type).to eq("application/pdf")
    audits = tax_audit_entries.select { |entry| entry.event_category == "download" }
    expect(audits.map { |entry| entry.metadata.fetch("purpose") }).to eq(%w[print preview print])
  end

  it "shows the bill when the client opted out but records that no email was sent" do
    own_login!(preference: "none")
    expect(preview).to include("method" => "portal", "skip_reason" => "client_portal_emails_off")
    send_bill
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("bill_delivery", "portal_shown")).to be(true)
    expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "client_portal_emails_off")
    expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
  end

  context "when the firm is a demo" do
    let(:demo) { true }

    it "records a held demo email and shows the bill without sending it" do
      own_login!
      allow(TaxPortal::EmailHold).to receive(:held?).and_return(true)
      expect(preview).to include("method" => "portal", "skip_reason" => "email_on_hold")
      send_bill
      expect(response.parsed_body.dig("bill_delivery", "last", "status")).to eq("skipped")
      expect(notices.sole.skip_reason).to eq("email_on_hold")
      expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
    end
  end

  it "warns before saving if email isn't set up" do
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(false)
    expect(preview).to include("method" => "pdf", "skip_reason" => "email_not_set_up")
    send_bill
    expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "email_not_set_up")
  end

  it "does not treat a view-only link as the client’s own sign-in" do
    portal_on!
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: tax_client, user: portal_user,
        relationship: "authorized_representative", authorization_basis: "form_8821", status: "active", accepted_at: Time.current)
    end
    expect(preview).to include("method" => "pdf", "show_return" => false)
  end

  it "checks portal access again before delivery and never falls back to an attachment" do
    link = own_login!
    send_bill
    notice = notices.sole
    as_tax_staff(organization) { link.update!(status: "revoked", revoked_at: Time.current) }
    expect(preview).to include("method" => "pdf")
    expect(deliver(notice)).to eq(:skipped)
    expect(notices.sole.skip_reason).to eq("bill_no_longer_shown")
    expect(PortalNotifications::Transport).not_to have_received(:deliver)
  end

  it "does not overwrite the return when the confirmed plan or the workflow history can't be saved" do
    own_login!
    plan = preview
    allow(TaxPortal::EmailHold).to receive(:held?).and_return(true)
    send_bill(plan: plan)
    expect(response.parsed_body).to include("code" => "bill_preview_changed")
    allow(TaxReturnWorkflowEvent).to receive(:record!).and_raise(ActiveRecord::RecordInvalid.new(tax_return))
    send_bill
    expect(response.parsed_body).to include("code" => "bill_not_saved")
    expect(notices).to be_empty
    expect(as_tax_staff(organization) { tax_return.reload }).to have_attributes(bill_shared: false, portal_visible: false, bill_due_on: nil)
  end

  it "records changes against the sent bill and won't send when the balance is zero" do
    send_bill
    notice = notices.sole
    as_tax_staff(organization) { tax_return.update!(base_fee_cents: 16_500, bill_due_on: due_on.to_date + 2.days) }
    expect(deliver(notice)).to eq(:skipped)
    expect(notices.sole.skip_reason).to eq("bill_changed")
    get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("return", "bill_delivery", "last", "changed")).to be(true)
    as_tax_staff(organization) { tax_return.update!(amount_paid_cents: tax_return.final_fee_cents) }
    send_bill
    expect(response.parsed_body).to include("code" => "bill_nothing_owed")
    as_tax_staff(organization) { tax_return.update!(payment_status: "waived", amount_paid_cents: 0) }
    send_bill
    expect(response.parsed_body).to include("code" => "bill_nothing_owed")
    expect(notices.size).to eq(1)
  end

  it "keeps direct billing and Invoices exclusive, including a live invoice left behind by unlinking" do
    admin = create(:user, organization: organization, company: create(:company, organization: organization), role: :org_admin, clerk_id: "user_bill_admin")
    tax_grant!(admin, organization)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Spec billing")
    link_path = path.sub(/bill\z/, "invoice_link")
    post link_path, headers: tax_sign_in(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    draft = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id"))
    send_bill
    expect(response.parsed_body).to include("code" => "bill_invoice_linked")
    delete link_path, headers: tax_sign_in(admin)
    expect(response).to have_http_status(:ok)
    send_bill
    expect(response.parsed_body).to include("code" => "bill_invoice_unlinked")
    draft.issue!(actor: admin)
    draft.void!(actor: admin, reason: "Billing from the return")
    send_bill
    expect(response).to have_http_status(:ok), response.body
    post link_path, headers: tax_sign_in(admin), as: :json
    expect(response.parsed_body).to include("code" => "return_billed_directly")
  end

  it "refuses all endpoints for another firm's Tax staff, ungranted and revoked staff, clients, and signed-out visitors" do
    other = create(:organization)
    tax_workspace_on!(other)
    payroll = create(:user, organization: organization, company: create(:company, organization: organization), role: :admin, clerk_id: "user_bill_payroll")
    revoked = staff_for(organization)
    TenantScope.as_system(reason: "Spec revoke") do
      TaxStaffAccessGrant.find_by!(user: revoked).update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Spec")
    end
    { staff_for(other) => 404, payroll => 403, revoked => 403, portal_user => 403, nil => 401 }.each do |user, status|
      headers = user ? tax_sign_in(user) : {}
      { get: path, post: path, get_pdf: "#{path}/pdf" }.each do |action, url|
        public_send(action == :get_pdf ? :get : action, url, headers: headers)
        expect(response.status).to eq(status)
        expect(response.body).not_to include("Sample Filer", "sample@example.test", "150.00")
      end
    end
  end
end
