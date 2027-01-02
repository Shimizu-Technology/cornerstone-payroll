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

  def send_bill(key: SecureRandom.hex(16), plan: preview, date: due_on, staff: preparer)
    post path, headers: tax_sign_in(staff), as: :json,
      params: plan.except("recipient_email", "skip_label").merge("request_key" => key, "due_on" => date)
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

  it "gives an open return a new version when somebody else's bill is queued, goes out or is stopped" do
    own_login!
    versions = [ -> { }, -> { send_bill(staff: staff_for(organization)) }, -> { deliver(notices.last) },
      -> { send_bill(date: "2027-01-30") },
      -> { as_tax_staff(organization) { TaxReturns::StageNotice.skip!(notices.last) } } ].map do |change|
      change.call
      get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer), params: { refresh: true }
      response.parsed_body.fetch("return").then { |body| [ body.fetch("version"), body.dig("bill_delivery", "last", "status") ] }
    end
    expect(versions.map(&:last)).to eq([ nil, "pending", "sent", "pending", "skipped" ])
    expect(versions.map(&:first).uniq.size).to eq(5)
    get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer), params: { refresh: true, known_version: versions.last.first }
    expect(response.parsed_body).to eq("unchanged" => true)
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
      expect(text).to include("Sample Office", "671-555-0100", "Sample Filer", "2026 tax return",
        "Fee: $150.00", "Paid: $0.00", "Still owed: $150.00", "January 23, 2027", "Pay by check at the office.",
        "This is our fee for preparing your return. It isn’t your tax.")
      expect(text).not_to include("Private", "1040")
    end
    audit = tax_audit_entries.map { |entry| [ entry.reason, entry.metadata ] }.to_json
    expect(audit).not_to include("sample@example.test", "1040", "Private", "15000", "150.00", due_on, "Your bill is ready")
  end

  it "reuses a waiting email across staff and keeps that receipt after the email goes out" do
    own_login!
    first_tab = preview
    send_bill(plan: first_tab)
    first_id = response.parsed_body.dig("bill_delivery", "last", "id")
    second_staff = staff_for(organization)
    second_key = SecureRandom.hex(16)
    send_bill(plan: first_tab, key: second_key, staff: second_staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("bill_delivery", "last", "id")).to eq(first_id)
    expect(notices.sole.id).to eq(first_id)
    expect(TaxReturns::StageNotice).to have_received(:schedule_deliveries).once
    expect(deliver(notices.sole)).to eq(:sent)

    send_bill(plan: first_tab, key: second_key, staff: second_staff)
    expect(response.parsed_body.dig("bill_delivery", "last")).to include("id" => first_id, "status" => "sent")
    send_bill
    expect(response.parsed_body.dig("bill_delivery", "last", "id")).not_to eq(first_id)
    expect(notices.map(&:status)).to eq(%w[sent pending])
  end

  it "replaces pending emails even when the date changes back, or the fee and paid change without changing the balance" do
    send_bill
    send_bill(date: "2027-02-01")
    send_bill
    as_tax_staff(organization) { tax_return.update!(base_fee_cents: 15_000, amount_paid_cents: 1_000) }
    send_bill

    expect(notices.map(&:status)).to eq(%w[skipped skipped skipped pending])
    notices.first(3).each do |notice|
      expect(notice.skip_reason).to eq("bill_replaced")
      expect(deliver(notice)).to eq(:gone)
    end
    expect(TaxReturns::StageNotice.payload(notices.first)[:skip_label]).to eq("Replaced by a newer bill")
    expect(deliver(notices.last)).to eq(:sent)
    expect(PortalNotifications::Transport).to have_received(:deliver).once
  end

  it "rejects a reused request key with new details and leaves the first bill alone" do
    key = SecureRandom.hex(16)
    plan = preview
    send_bill(key: key, plan: plan)
    send_bill(key: key, plan: plan, date: "2027-02-01")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "bill_request_conflict", "error" => /already used for a different bill/)
    expect(notices.sole.metadata["due_on"]).to eq(due_on)
    expect(TaxReturns::StageNotice).to have_received(:schedule_deliveries).once
  end

  it "won’t replace an email while its provider call is in progress" do
    send_bill
    locked = Queue.new
    finish = Queue.new
    return_id = tax_return.id
    thread = Thread.new do
      TaxReturns::BillDelivery.with_delivery_lock(return_id) { locked << true; finish.pop }
    end
    expect(locked.pop(timeout: 5)).to be(true)
    send_bill(date: "2027-02-01")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "bill_delivery_in_progress")
    expect(notices.sole).to have_attributes(status: "pending")
  ensure
    finish&.push(true)
    thread&.value
  end

  it "requires another confirmation for a new email address and checks the address again before sending" do
    old_plan = preview
    expect(old_plan).to include("recipient_email" => "sample@example.test")
    as_tax_staff(organization) { tax_client.update!(email: "changed@example.test") }
    send_bill(plan: old_plan)
    expect(response.parsed_body).to include("code" => "bill_preview_changed")
    expect(notices).to be_empty
    new_plan = preview
    expect(new_plan.fetch("confirmation_digest")).not_to eq(old_plan.fetch("confirmation_digest"))
    send_bill(plan: new_plan)
    as_tax_staff(organization) { tax_client.update!(email: "third@example.test") }
    expect(deliver(notices.sole)).to eq(:skipped)
    expect(notices.sole.skip_reason).to eq("bill_email_changed")
    expect(PortalNotifications::Transport).not_to have_received(:deliver)
    expect(tax_audit_entries.map(&:attributes).to_json).not_to match(/(?:sample|changed|third)@example\.test/)
  end

  it "says at once when a waiting email won't go out, and why, in the fee card and the email list" do
    own_login!
    send_bill
    card = lambda do
      get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)
      response.parsed_body.dig("return", "bill_delivery", "last").values_at("status", "skip_label")
    end
    listed = lambda do
      get "/api/v1/tax_practice/returns/#{tax_return.id}/client_emails", headers: tax_sign_in(preparer)
      response.parsed_body.fetch("client_emails").sole.values_at("status", "skip_label")
    end
    expect(card.call).to eq([ "pending", nil ])
    expect(listed.call).to eq([ "pending", nil ])
    {
      "The client can no longer see this bill online" => [ tax_return, { bill_shared: false }, { bill_shared: true } ],
      "This return is set to no client email" => [ tax_return, { client_emails_off: true }, { client_emails_off: false } ],
      "The client’s email address changed before the bill went out" =>
        [ tax_client, { email: "right@example.test" }, { email: "sample@example.test" } ],
      "The bill changed before the email went out" => [ tax_return, { amount_paid_cents: 1_000 }, { amount_paid_cents: 0 } ],
      "There’s nothing left to bill on this return" => [ tax_return, { amount_paid_cents: 15_000 }, { amount_paid_cents: 0 } ]
    }.each do |label, (subject, change, back)|
      as_tax_staff(organization) { subject.reload.update!(change) }
      expect(card.call).to eq([ "skipped", label ])
      expect(listed.call).to eq([ "skipped", label ])
      as_tax_staff(organization) { subject.update!(back) }
    end
    expect(card.call).to eq([ "pending", nil ])
    expect(deliver(notices.sole)).to eq(:sent)
  end

  it "replaces a waiting email when the address or delivery method changes" do
    send_bill
    as_tax_staff(organization) { tax_client.update!(email: "new@example.test") }
    send_bill
    own_login!
    send_bill
    expect(notices.map { |notice| [ notice.status, notice.metadata["method"] ] }).to eq([
      %w[skipped pdf], %w[skipped pdf], %w[pending portal]
    ])
    expect(notices.last.recipient_email).to eq("new@example.test")
  end

  it "prepares a print with no email or portal publication, and audits preview and print" do
    as_tax_staff(organization) { tax_client.update!(email: nil) }
    expect(preview).to include("method" => "print", "show_return" => false)
    send_bill
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("bill_delivery", "last", "status")).to eq("printed")
    expect(pdf_text(Base64.strict_decode64(response.parsed_body.fetch("pdf_base64")))).to include("Your bill")
    expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
    expect(notices.sole.channel).to eq("manual")
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers).to include("Cache-Control" => "private, no-store", "X-Content-Type-Options" => "nosniff")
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

    it "keeps a bill from going to an unapproved address when the hold is off" do
      expect(preview).to include("skip_reason" => "demo_address_refused")
      send_bill
      expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "demo_address_refused")
      expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
    end
  end

  it "warns before saving if email isn't set up" do
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(false)
    expect(preview).to include("method" => "pdf", "skip_reason" => "email_not_set_up")
    send_bill
    expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "email_not_set_up")
  end

  it "says on the return how a bill sent now would go, the same way sending it does" do
    planned = lambda do
      get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)
      [ response.parsed_body.dig("return", "bill_delivery", "next_method"), preview.fetch("method") ]
    end
    expect(planned.call).to eq(%w[pdf pdf])

    # Marked to show online, but nobody can sign in to see it: with no email it can only be printed.
    as_tax_staff(organization) do
      tax_client.update!(email: nil)
      tax_return.update!(portal_visible: true)
    end
    expect(planned.call).to eq(%w[print print])

    own_login!
    as_tax_staff(organization) { tax_return.update!(portal_visible: false) }
    expect(planned.call).to eq(%w[portal portal])
  end

  it "does not treat a view-only link as the client’s own sign-in" do
    portal_on!
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: tax_client, user: portal_user,
        relationship: "authorized_representative", authorization_basis: "form_8821", status: "active", accepted_at: Time.current)
    end
    expect(preview).to include("method" => "pdf", "show_return" => false)
  end

  [
    { relationship: "spouse", basis: "joint_return_spouse", client: { filing_status: "married_filing_jointly" } },
    { relationship: "business_owner", basis: "entity_officer", client: { client_type: "business", business_name: "Sample Shop" } }
  ].each do |scenario|
    it "lets the #{scenario.fetch(:relationship)} see the same bill the portal presents" do
      portal_on!
      link = as_tax_staff(organization) do
        tax_client.update!(scenario.fetch(:client))
        TaxClientAccountLink.create!(organization: organization, tax_client: tax_client, user: portal_user,
          relationship: scenario.fetch(:relationship), authorization_basis: scenario.fetch(:basis),
          invited_email: "different@example.test", status: "active", accepted_at: Time.current)
      end
      expect(preview).to include("method" => "portal", "show_return" => true)
      send_bill
      expect(response.parsed_body.dig("bill_delivery", "portal_shown")).to be(true)
      expect(as_tax_staff(organization) do
        TaxPortal::BillPresenter.new(link: link, tax_client: tax_client, returns: [ tax_return ]).bill(tax_return.reload)
      end).to include(balance_cents: 15_000, status: "due")
    end
  end

  it "refuses archived clients before displaying a print option" do
    plan = preview
    as_tax_staff(organization) do
      tax_client.update!(email: nil)
      tax_client.archive!(preparer)
    end
    get path, headers: tax_sign_in(preparer)
    expect(response.parsed_body).to include("code" => "bill_client_archived", "error" => /back from the archive/)
    send_bill(plan: plan)
    expect(response.parsed_body).to include("code" => "bill_client_archived")
    expect(notices).to be_empty
  end

  it "warns about an unusable address on an older record" do
    as_tax_staff(organization) { tax_client.update_column(:email, "unusable") }
    expect(preview).to include("method" => "pdf", "recipient_email" => nil, "skip_reason" => "email_address_unusable")
    send_bill
    expect(notices.sole).to have_attributes(status: "skipped", recipient_email: nil)
    expect(TaxReturns::StageNotice).not_to have_received(:schedule_deliveries)
  end

  it "refuses PDF attachments on a staged deployment, including an email already queued" do
    send_bill
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(true)
    staged_plan = as_tax_staff(organization) { TaxReturns::BillDelivery.preview(tax_return, organization: organization) }
    expect(staged_plan).to include(skip_reason: "bill_pdf_attachments_off")
    expect(deliver(notices.sole)).to eq(:skipped)
    expect(notices.sole.skip_reason).to eq("bill_pdf_attachments_off")
    expect(PortalNotifications::Transport).not_to have_received(:deliver)
  end

  it "labels test capture before confirmation, while waiting and after capture" do
    allow(PortalNotifications::Transport).to receive(:capture?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "captured" => true })
    expect(preview).to include("test_capture" => true)
    send_bill
    expect(response.parsed_body.dig("bill_delivery", "last")).to include("status" => "pending", "test_capture" => true)
    expect(TaxReturns::StageNotice.payload(notices.sole)[:test_capture]).to be(true)
    expect(deliver(notices.sole)).to eq(:sent)
    get "/api/v1/tax_practice/returns/#{tax_return.id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("return", "bill_delivery", "last", "status")).to eq("captured")
  end

  it "recovers a missing job in the sweep and retries a failed PDF email with the attachment and same provider key" do
    allow(PortalNotifications::Transport).to receive(:deliver).and_invoke(
      ->(*) { raise IOError }, ->(*) { { "id" => "accepted" } }
    )
    send_bill
    notice = notices.sole
    after_grace = notice.deliver_after + TaxStageNoticeSweepJob::GRACE + 1.second
    expect { TaxStageNoticeSweepJob.perform_now(now: after_grace) }.to have_enqueued_job(TaxStageNoticeDeliveryJob)
      .with(organization.id, notice.id)
    expect(deliver(notice)).to eq(:retry)
    retry_at = notices.sole.next_attempt_at + 1.second
    expect(TaxReturns::StageNoticeDelivery.run!(organization_id: organization.id, notice_id: notice.id, now: retry_at)).to eq(:sent)
    expect(PortalNotifications::Transport).to have_received(:deliver).with(
      hash_including(attachments: [ hash_including(filename: "your-bill.pdf") ]), idempotency_key: "tax-stage-notice-#{notice.id}"
    ).twice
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

  it "rolls back the bill and notices and schedules no job if the staff audit fails" do
    own_login!
    plan = preview
    allow(TaxAuditLog).to receive(:append!).and_call_original
    allow(TaxAuditLog).to receive(:append!).with(hash_including(event_category: "mutation")).and_raise(ActiveRecord::StatementInvalid)
    expect { send_bill(plan: plan) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
    expect(response).to have_http_status(:service_unavailable)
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

  it "flows long, multilingual bill details to a second page and uses the letter subject" do
    as_tax_staff(organization) do
      tax_client.update!(first_name: "美咲", last_name: "Wiśniewska")
      tax_return.update!(return_type: "notice", form_type: "Earlier subject · #{"e" * 32}", letter_subject: "Income tax letter")
      TaxPracticeSetting.current_for(organization).update!(
        firm_address: Array.new(8, "100 Example Road, Hagåtña").join("\n"), firm_hours: "Monday to Friday",
        payment_instructions: ([ "お支払い" ] + (1..53).map { |n| "Payment step #{n}." }).join("\n")
      )
    end
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body.first(100)
    pages = PDF::Reader.new(StringIO.new(response.body)).pages
    expect(pages.size).to eq(2)
    text = pages.map(&:text).join("\n")
    expect(text).to include("美咲", "Wiśniewska", "Hagåtña", "Monday to Friday", "Income tax letter", "お支払い", "Payment step 53.",
      "This is our fee for answering your letter. It isn’t your tax.")
    expect(text).not_to include("Earlier subject", "Pay by", "e" * 32)
  end

  it "omits missing contact details and pay-by dates and labels a waived fee" do
    as_tax_staff(organization) do
      tax_return.update!(payment_status: "waived", bill_due_on: due_on)
      TaxPracticeSetting.current_for(organization).update!(firm_phone: nil, firm_email: nil, payment_instructions: nil)
    end
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    text = pdf_text(response.body)
    expect(text).to include("Sample Office", "Sample Filer", "Fee waived")
    expect(text).not_to include("Pay by", "How to pay", "$150.00", "our fee")
  end

  it "says whether the bill can tell the client how to pay" do
    expect(preview).to include("payment_instructions_set" => true)
    as_tax_staff(organization) { TaxPracticeSetting.current_for(organization).update!(payment_instructions: nil) }
    expect(preview).to include("payment_instructions_set" => false)
  end

  it "gives a plain response to a PDF failure and rolls back a print confirmation" do
    as_tax_staff(organization) { tax_client.update!(email: nil) }
    allow(PdfUnicodeFont).to receive(:document).and_raise(Prawn::Errors::CannotFit)
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("error" => "The bill couldn’t be opened as a PDF. Try again.")
    send_bill
    expect(response.parsed_body).to include("code" => "bill_pdf_unrenderable")
    expect(notices).to be_empty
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
    expect(response.parsed_body).to include("code" => "bill_invoice_unlinked", "error" => /delete the draft/)
    draft.archive!(actor: admin)
    get "#{path}/pdf", headers: tax_sign_in(preparer)
    expect(response.media_type).to eq("application/pdf")
    draft.restore!(actor: admin)
    draft.issue!(actor: admin)
    send_bill
    expect(response.parsed_body).to include("code" => "bill_invoice_unlinked", "error" => /void the invoice/)
    draft.void!(actor: admin, reason: "Billing from the return")
    send_bill
    expect(response).to have_http_status(:ok), response.body
    post link_path, headers: tax_sign_in(admin), as: :json
    expect(response.parsed_body).to include("code" => "return_billed_directly")
  end

  it "doesn't email a bill once an unlinked invoice is back in Invoices" do
    admin = create(:user, organization: organization, company: create(:company, organization: organization), role: :org_admin, clerk_id: "user_bill_restore")
    tax_grant!(admin, organization)
    OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
      enforcement_mode: "advisory", enabled_module_keys: %w[org.firm_ops org.tax_practice], reason: "Spec billing")
    link_path = path.sub(/bill\z/, "invoice_link")
    post link_path, headers: tax_sign_in(admin), as: :json
    draft = Invoice.find(response.parsed_body.dig("invoice_link", "invoice_id"))
    delete link_path, headers: tax_sign_in(admin)
    draft.archive!(actor: admin)
    send_bill
    expect(response).to have_http_status(:ok), response.body
    draft.restore!(actor: admin)
    expect(deliver(notices.sole)).to eq(:skipped)
    expect(notices.sole.skip_reason).to eq("bill_in_invoices")
    expect(PortalNotifications::Transport).not_to have_received(:deliver)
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
