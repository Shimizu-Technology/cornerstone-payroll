# frozen_string_literal: true

require "rails_helper"

# Delivery of automatic client status emails (TaxReturns::StageNotice).
RSpec.describe TaxStageNoticeDeliveryJob, type: :job do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Harbor Example Org", portal_host_label: "harbor-example") }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tsn_preparer") }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, client_type: "individual", first_name: "Avery", last_name: "Sample",
        email: "avery.sample@example.test")
    end
  end
  let!(:tax_return) do
    as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, stage: stages.fetch("in_preparation"))
    end
  end

  around do |example|
    keys = %w[TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS PORTAL_EMAIL_NOTIFICATIONS_ENABLED PORTAL_EMAIL_TRANSPORT]
    original = keys.index_with { |key| ENV.fetch(key, nil) }
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
    ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
    ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
    PortalNotifications::Transport.clear_captured!
    described_class.throttle_seconds = 0
    example.run
  ensure
    described_class.throttle_seconds = described_class::THROTTLE
    PortalNotifications::Transport.clear_captured!
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_grant!(preparer, organization)
    as_tax_staff(organization) do
      # Exercise delivery in a firm that has turned off approval for these email stages.
      stages.values_at("ready_to_sign", "ready_for_pickup").each { |stage| stage.update!(requires_review_before_entry: false) }
      TaxPracticeSetting.create!(organization: organization, firm_name: "Example Tax Office", firm_phone: "671-555-0100",
        firm_hours: "Mon–Fri, 8am to 5pm", firm_email: "office@example.test")
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  # Moves the return like the transition endpoint does, and returns the notice.
  def move!(stage_key, **options)
    as_tax_staff(organization) do
      record = TaxReturn.find(tax_return.id)
      from = record.tax_workflow_stage_id
      TaxReturn.transaction do
        record.lock!
        record.stage = stages.fetch(stage_key)
        record.save!
        TaxReturnWorkflowEvent.record_return_changes!(record, actor: preparer)
      end
      TaxReturns::StageNotice.enqueue_for(record, from: from, to: record.stage, actor: preparer, **options)
    end
  end

  def reload(notice)
    as_tax_staff(organization) { TaxPracticeNotification.find(notice.id) }
  end

  def deliver(notice)
    described_class.perform_now(organization.id, notice.id)
  end

  def ask!(*labels)
    notice = nil
    as_tax_staff(organization) do
      TaxReturns::DocumentRequests.new(tax_return: TaxReturn.find(tax_return.id), actor: preparer)
        .ask!(labels.map { |label| { label: label, category: "other", note: "A private note" } }) { |_requests, sent| notice = sent }
    end
    notice
  end

  # An issued $400 invoice linked to the return, with a credit on it.
  def linked_invoice!(credit: nil)
    book = organization.finance_books.find_by!(is_default: true)
    profile = create(:invoice_billing_profile, organization: organization, finance_book: book, is_default: true)
    recipient = create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true)
    invoice = create(:invoice, company: nil, organization: organization, finance_book: book, tax_practice_origin: true,
      invoice_billing_profile: profile, invoice_recipient: recipient,
      line_items: [ InvoiceLineItem.new(line_kind: "service_fee", item_name: "Tax preparation", description: "Tax preparation",
        quantity: 1, rate: 400, position: 0) ])
    invoice.issue!(actor: preparer)
    InvoiceCreditService.issue!(invoice: invoice, actor: preparer, amount: credit, issue_date: PayrollBusinessClock.today, reason: "Sample") if credit
    as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(linked_invoice_id: invoice.id) }
  end

  it "waits out the hold, then sends one email with the office phone and hours and no tax details" do
    notice = move!("documents_pending")
    expect(deliver(notice)).to eq(:waiting)
    expect(PortalNotifications::Transport.captured).to be_empty

    travel_to(6.minutes.from_now) do
      expect(deliver(notice)).to eq(:sent)
      expect(deliver(notice)).to eq(:gone)
    end
    email = PortalNotifications::Transport.captured.sole
    expect(email).to include(to: "avery.sample@example.test", subject: "We need more information for your tax return",
      idempotency_key: "tax-stage-notice-#{notice.id}", reply_to: "office@example.test")
    expect(email[:text]).to include("your 2026 tax return", "Please call us", "671-555-0100 (Mon–Fri, 8am to 5pm)")
    expect(email[:text]).not_to include("http")
    expect(email[:html]).not_to include("Open my client portal")
    expect(reload(notice)).to have_attributes(status: "sent", attempts: 0)
    expect(reload(notice).sent_at).to be_present
  end

  describe "the portal link" do
    let(:portal_user) { create(:user, organization: organization, company: company, role: :client, email: "avery.portal@example.test") }

    before do
      allow(TaxPortalOriginRegistry).to receive(:portal_origin).with("harbor-example").and_return("https://harbor-example.portal.test")
    end

    def portal_on!
      TenantScope.as_system(reason: "Spec client portal") do
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
          turned_on_at: Time.current)
      end
    end

    def own_login!(**attributes)
      as_tax_staff(organization) do
        TaxClientAccountLink.create!({ organization: organization, tax_client: client, user: portal_user, relationship: "self",
          status: "active", accepted_at: Time.current }.merge(attributes))
      end
    end

    def show_in_portal!
      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(portal_visible: true) }
    end

    def sent_email
      notice = move!("ready_to_sign")
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:sent) }
      [ PortalNotifications::Transport.captured.sole, reload(notice) ]
    end

    it "links to the portal when it is on, the return is shown there, and the client has their own login" do
      portal_on!
      show_in_portal!
      own_login!
      email, notice = sent_email
      expect(email[:subject]).to eq("Your tax return is ready for your review and signature")
      expect(email[:text]).to include("Form 8879", "Open my client portal: https://harbor-example.portal.test")
      # Returns aren't signed online, so the email never says they are.
      expect(email[:text]).to include("Sign in to your client portal to look it over. Then come by our office to sign, or call us to set a time.")
      expect(email[:text]).not_to include("671-555-0100")
      expect(notice.metadata).to include("portal_link" => true)
    end

    it "gives the office phone instead while the practice's client portal is off" do
      show_in_portal!
      own_login!
      email, notice = sent_email
      expect(email[:text]).to include("671-555-0100")
      expect(email[:text]).not_to include("portal.test")
      expect(notice.metadata).to include("portal_link" => false)
    end

    it "gives the office phone instead while the return isn't shown in the portal" do
      portal_on!
      own_login!
      email, = sent_email
      expect(email[:text]).not_to include("portal.test")
    end

    it "counts an entity officer's login only when it belongs to the address the email goes to" do
      portal_on!
      show_in_portal!
      # Another officer's login doesn't give this address a portal to open.
      own_login!(relationship: "business_owner", authorization_basis: "entity_officer", invited_email: "other.officer@example.test")
      email, = sent_email
      expect(email[:text]).not_to include("portal.test")

      PortalNotifications::Transport.clear_captured!
      own_login!(relationship: "business_owner", authorization_basis: "entity_officer", invited_email: "AVERY.SAMPLE@example.test",
        user: create(:user, organization: organization, company: company, role: :client, email: "avery.officer@example.test"))
      move!("in_preparation")
      email, = sent_email
      expect(email[:text]).to include("Open my client portal: https://harbor-example.portal.test")
    end
  end

  # p2.57: a person the client shared with sees part of the portal, and never changes the client's own email.
  describe "beside somebody the client shared with" do
    include TaxConsentSpecHelpers

    let(:helper) { create(:user, organization: organization, company: company, role: :client, email: "helper.portal@example.test") }

    before do
      allow(TaxPortalOriginRegistry).to receive(:portal_origin).with("harbor-example").and_return("https://harbor-example.portal.test")
      TenantScope.as_system(reason: "Spec client portal") do
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
          turned_on_at: Time.current)
      end
      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(portal_visible: true) }
      consent = tax_consent!(client, clean_tax_document!(tax_return), purpose: "portal_third_party_access", recipient_name: "Helper Sample",
        tax_year: 2026)
      login!(helper, relationship: "authorized_representative", authorization_basis: "sec_7216_disclosure_consent",
        tax_return_consent: consent, invited_email: client.email, notification_preference: "none")
    end

    def login!(user, **attributes)
      as_tax_staff(organization) do
        TaxClientAccountLink.create!(organization: organization, tax_client: client, user: user, status: "active",
          accepted_at: Time.current, **attributes)
      end
    end

    def sent(notice)
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:sent) }
      PortalNotifications::Transport.captured.last
    end

    it "sends document and stage emails to the client only, without counting the other person's login or email choice" do
      [ ask!("1099-INT"), move!("ready_to_sign") ].each do |notice|
        email = sent(notice)
        expect(email[:to]).to eq("avery.sample@example.test")
        expect(email[:text]).not_to include("portal.test")
      end
      expect(PortalNotifications::Transport.captured.size).to eq(2)
    end

    it "links to the portal only while the shared rule lets the client's own login open that return" do
      login!(create(:user, organization: organization, company: company, role: :client, email: "avery.portal@example.test"), relationship: "self")
      expect(sent(ask!("1099-INT"))[:text]).to include("https://harbor-example.portal.test")

      allow(TaxPortal::VisibleReturns).to receive(:for).and_return(TaxReturn.none)
      expect(sent(ask!("Photo ID"))[:text]).not_to include("portal.test")
    end

    it "holds the invitation and the document email with one switch, and lets both go with it" do
      link = as_tax_staff(organization) do
        TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", authorization_basis: "self",
          status: "invited", invited_email: client.email, invite_token_digest: "e" * 64, invite_expires_at: 2.days.from_now)
      end
      allow(TaxPortal::StaffPortalAccessService).to receive(:invite_url).and_return("https://harbor-example.portal.test/invite")
      invite = -> { TaxPortal::InviteEmail.deliver(organization: organization, link: link, raw_token: "sample") }

      ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = ""
      expect(invite.call).to eq(:held)
      expect(reload(ask!("1099-INT"))).to have_attributes(status: "skipped", skip_reason: "email_on_hold")
      expect(PortalNotifications::Transport.captured).to be_empty

      ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
      expect(invite.call).to eq(:captured)
      sent(ask!("Photo ID"))
      expect(PortalNotifications::Transport.captured.size).to eq(2)
    end

    it "follows the client's own opt-outs for document and stage emails alike" do
      own = login!(create(:user, organization: organization, company: company, role: :client, email: "avery.portal@example.test"),
        relationship: "self", notification_preference: "none")
      expect(reload(ask!("1099-INT"))).to have_attributes(status: "skipped", skip_reason: "client_portal_emails_off")
      expect(reload(move!("ready_to_sign"))).to have_attributes(status: "skipped", skip_reason: "client_portal_emails_off")

      as_tax_staff(organization) do
        TaxClientAccountLink.find(own.id).update!(notification_preference: "email")
        TaxClient.find(client.id).update!(notification_preference: "none")
      end
      expect(reload(ask!("Photo ID"))).to have_attributes(status: "skipped", skip_reason: "client_emails_off")
      expect(PortalNotifications::Transport.captured).to be_empty
    end
  end

  it "names the balance due on the ready email and nothing else about money" do
    as_tax_staff(organization) do
      TaxReturn.find(tax_return.id).update!(base_fee_cents: 125_050, tax_outcome_status: "refund", tax_outcome_amount_cents: 98_700,
        signature_status: "signed")
    end
    notice = move!("ready_for_pickup")
    travel_to(6.minutes.from_now) { deliver(notice) }

    email = PortalNotifications::Transport.captured.sole
    expect(email[:subject]).to eq("Your tax return is ready: balance due")
    expect(email[:text]).to include("A balance of $1,250.50 is due")
    expect(email[:text]).not_to include("987")
  end

  it "names what the linked invoice still says is owed, credits included" do
    as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(base_fee_cents: 40_000, signature_status: "signed") }
    linked_invoice!(credit: 100)
    notice = move!("ready_for_pickup")
    travel_to(6.minutes.from_now) { deliver(notice) }
    expect(PortalNotifications::Transport.captured.sole[:text]).to include("A balance of $300.00 is due")

    PortalNotifications::Transport.clear_captured!
    invoice = Invoice.find(as_tax_staff(organization) { TaxReturn.find(tax_return.id).linked_invoice_id })
    InvoiceCreditService.issue!(invoice: invoice, actor: preparer, amount: 300, issue_date: PayrollBusinessClock.today, reason: "Sample")
    move!("in_preparation")
    paid = move!("ready_for_pickup")
    travel_to(6.minutes.from_now) { deliver(paid) }
    expect(PortalNotifications::Transport.captured.last).to include(subject: "Your tax return is ready for pickup")
    expect(PortalNotifications::Transport.captured.last[:text]).not_to include("balance")
  end

  it "skips an email whose return moved on, or whose client turned email off, before it went" do
    notice = move!("documents_pending")
    as_tax_staff(organization) do
      # A move that bypasses enqueue_for still stops the email at send time.
      record = TaxReturn.find(tax_return.id)
      record.update!(stage: stages.fetch("in_preparation"))
      TaxReturnWorkflowEvent.record_return_changes!(record, actor: preparer)
    end
    travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:skipped) }
    expect(reload(notice)).to have_attributes(status: "skipped", skip_reason: "stage_changed_again")

    second = move!("documents_pending")
    as_tax_staff(organization) { client.update!(notification_preference: "none") }
    travel_to(6.minutes.from_now) { deliver(second) }
    expect(reload(second)).to have_attributes(status: "skipped", skip_reason: "client_emails_off")
    expect(PortalNotifications::Transport.captured).to be_empty
  end

  it "holds every email while the practice's Tax email is on hold" do
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = ""
    notice = move!("documents_pending")
    travel_to(6.minutes.from_now) { deliver(notice) }
    expect(reload(notice)).to have_attributes(status: "skipped", skip_reason: "email_on_hold")
    expect(PortalNotifications::Transport.captured).to be_empty
  end

  it "retries a failed send with backoff, then records it as failed" do
    notice = move!("documents_pending")
    allow(PortalNotifications::Transport).to receive(:deliver).and_raise(StandardError, "provider said no to avery.sample@example.test")
    start = 6.minutes.from_now.change(usec: 0)
    travel_to(start) do
      expect { expect(deliver(notice)).to eq(:retry) }.to have_enqueued_job(described_class).at(start + 1.minute)
    end
    expect(reload(notice)).to have_attributes(status: "pending", attempts: 1, failure_reason: "Delivery failed (StandardError)")

    TaxReturns::StageNotice::RETRY_BACKOFF.each do |wait|
      travel_to(start += wait + 1.second) { deliver(notice) }
    end
    expect(reload(notice)).to have_attributes(status: "failed", attempts: TaxReturns::StageNotice::MAX_ATTEMPTS)
    expect(reload(notice).failure_reason).not_to include("avery")
  end

  it "never sends a \"we need more from you\" email waiting on a retry once a later move replaced it" do
    notice = move!("documents_pending")
    start = 6.minutes.from_now.change(usec: 0)
    allow(PortalNotifications::Transport).to receive(:deliver).and_raise(StandardError, "provider busy")
    travel_to(start) { expect(deliver(notice)).to eq(:retry) }
    allow(PortalNotifications::Transport).to receive(:deliver).and_call_original

    # The documents arrive before the retry: the return moves on.
    travel_to(start + 10.seconds) { move!("intake_received") }
    expect(reload(notice)).to have_attributes(status: "skipped", skip_reason: "replaced_by_later_move")

    travel_to(start + 2.minutes) { expect(deliver(notice)).to eq(:gone) }
    expect(reload(notice).status).to eq("skipped")
    expect(PortalNotifications::Transport.captured).to be_empty
  end

it "waits its throttle after a failed send too, so a provider rate limit gets room" do
  notice = move!("documents_pending")
  allow(PortalNotifications::Transport).to receive(:deliver).and_raise(StandardError, "rate limited")
  described_class.throttle_seconds = 0.25
  job = described_class.new(organization.id, notice.id)
  expect(job).to receive(:sleep).with(0.25)
  travel_to(6.minutes.from_now) { expect(job.perform_now).to eq(:retry) }
end

it "is picked up by the sweep, after its grace, when its delivery job was lost" do
    notice = move!("documents_pending")
    expect(TaxStageNoticeSweepJob.perform_now).to eq(0)
    travel_to(TaxReturns::StageNotice::HOLD.from_now + 20.minutes) do
      expect(TaxStageNoticeSweepJob.perform_now).to eq(0)
    end
    travel_to(TaxReturns::StageNotice::HOLD.from_now + TaxStageNoticeSweepJob::GRACE + 1.minute) do
      expect { TaxStageNoticeSweepJob.perform_now }.to have_enqueued_job(described_class).with(organization.id, notice.id)
    end
  end

  describe "asking for a document" do
    def requests
      as_tax_staff(organization) { TaxDocumentRequest.where(tax_return_id: tax_return.id).order(:id).to_a }
    end

    def finish!(request, status)
      attributes = status == "cancelled" ? { cancelled_at: Time.current } : { received_at: Time.current, received_via: "paper" }
      as_tax_staff(organization) { TaxDocumentRequest.find(request.id).update!(status: status, **attributes) }
    end

    it "sends one email for several asks, naming the return and never the document" do
      notice = ask!("1099-INT", "Photo ID")
      expect(ask!("Property tax bill").id).to eq(notice.id)
      expect(deliver(notice)).to eq(:waiting)
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:sent) }
      email = PortalNotifications::Transport.captured.sole
      expect(email).to include(to: "avery.sample@example.test", subject: "Please send us something for your 2026 tax return")
      expect(email[:text]).to include("To keep working on your 2026 tax return, we need something from you.", "Please call us")
      expect("#{email[:text]}#{email[:html]}").not_to match(/1099|Photo|Property|private note/i)
      expect(reload(notice).attributes.to_json).not_to match(/1099|Photo|Property|private note/i)

      # Once it has gone, the next ask sends its own.
      expect(ask!("Bank letter").id).not_to eq(notice.id)
    end

    it "sends nothing when everything came in or was cancelled during the wait" do
      notice = ask!("1099-INT", "Photo ID")
      finish!(requests.first, "received")
      finish!(requests.last, "cancelled")
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:skipped) }
      expect(reload(notice)).to have_attributes(status: "skipped", skip_reason: "nothing_still_needed")
      expect(PortalNotifications::Transport.captured).to be_empty
    end

    it "still goes after the return moves to another stage, or has none" do
      notice = ask!("1099-INT")
      move!("in_review")
      as_tax_staff(organization) { TaxReturn.where(id: tax_return.id).update_all(tax_workflow_stage_id: nil) }
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:sent) }
    end

    it "keeps to the client's email choice and the practice's hold when it is sent" do
      notice = ask!("1099-INT")
      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(client_emails_off: true) }
      travel_to(6.minutes.from_now) { expect(deliver(notice)).to eq(:skipped) }
      expect(reload(notice).skip_reason).to eq("return_emails_off")

      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(client_emails_off: false) }
      second = ask!("Photo ID")
      ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = ""
      travel_to(6.minutes.from_now) { expect(deliver(second)).to eq(:skipped) }
      expect(reload(second).skip_reason).to eq("email_on_hold")
      expect(PortalNotifications::Transport.captured).to be_empty
    end

    it "covers a move to a documents-needed stage, so the client gets one email" do
      stage_notice = move!("documents_pending")
      asked = ask!("1099-INT")
      travel_to(6.minutes.from_now) do
        expect(deliver(stage_notice)).to eq(:skipped)
        expect(deliver(asked)).to eq(:sent)
      end
      expect(reload(stage_notice).skip_reason).to eq("document_request_covers_it")
      expect(PortalNotifications::Transport.captured.size).to eq(1)

      # With nothing named still needed, the stage's own email goes.
      again = nil
      travel_to(1.hour.from_now) do
        move!("in_review")
        finish!(requests.first, "received")
        again = move!("documents_pending")
      end
      travel_to(70.minutes.from_now) { expect(deliver(again)).to eq(:sent) }
    end

    it "still covers a move confirmed just after that email went, as staff were told" do
      asked = ask!("1099-INT")
      travel_to(6.minutes.from_now) { expect(deliver(asked)).to eq(:sent) }
      moved = travel_to(7.minutes.from_now) { move!("documents_pending") }
      travel_to(13.minutes.from_now) { expect(deliver(moved)).to eq(:skipped) }
      expect(reload(moved).skip_reason).to eq("document_request_covers_it")
      expect(PortalNotifications::Transport.captured.size).to eq(1)
    end

    it "doesn't cover something put back on the list after that email went" do
      asked = ask!("1099-INT", "Photo ID")
      finish!(requests.last, "received")
      travel_to(6.minutes.from_now) { expect(deliver(asked)).to eq(:sent) }
      moved = travel_to(7.minutes.from_now) do
        finish!(requests.first, "received")
        as_tax_staff(organization) { TaxDocumentRequest.find(requests.last.id).update!(TaxDocumentRequest.needed_again_attributes) }
        move!("documents_pending")
      end
      travel_to(13.minutes.from_now) { expect(deliver(moved)).to eq(:sent) }
    end

    it "says so before the move too, as delivery will" do
      stage = ->(key) { stages.fetch(key) }
      preview = lambda do |key|
        as_tax_staff(organization) do
          TaxReturns::StageNotice.preview(TaxReturn.find(tax_return.id), to: stage.call(key), organization: organization)
        end
      end
      expect(preview.call("documents_pending")).to have_attributes(will_email: true, skip_reason: nil)
      asked = ask!("1099-INT")
      expect(preview.call("documents_pending")).to have_attributes(will_email: false, skip_reason: "document_request_covers_it",
        skip_label: "The email asking for documents already covers this")
      expect(preview.call("ready_to_sign")).to have_attributes(will_email: true)

      # Once that email has gone, a later move to the stage emails again; and one for something already in covers nothing.
      travel_to(6.minutes.from_now) { deliver(asked) }
      travel_to(7.minutes.from_now) { expect(preview.call("documents_pending")).to have_attributes(will_email: false) }
      travel_to(12.minutes.from_now) do
        expect(preview.call("documents_pending")).to have_attributes(will_email: true)
        ask!("Photo ID")
        requests.each { |request| finish!(request, "received") }
        expect(preview.call("documents_pending")).to have_attributes(will_email: true)
      end
    end

    it "sends no stage email either once everything asked for is in, as the portal says" do
      asked = ask!("1099-INT")
      stage_notice = move!("documents_pending")
      travel_to(1.minute.from_now) { finish!(requests.sole, "received") }
      travel_to(6.minutes.from_now) do
        expect(deliver(asked)).to eq(:skipped)
        expect(deliver(stage_notice)).to eq(:skipped)
      end
      expect(reload(stage_notice)).to have_attributes(status: "skipped", skip_reason: "nothing_still_needed")
      expect(PortalNotifications::Transport.captured).to be_empty
    end

    it "sends no stage email for something staff no longer need" do
      stage_notice = move!("documents_pending")
      ask!("1099-INT")
      travel_to(1.minute.from_now) { finish!(requests.sole, "cancelled") }
      travel_to(6.minutes.from_now) { expect(deliver(stage_notice)).to eq(:skipped) }
      expect(reload(stage_notice).skip_reason).to eq("nothing_still_needed")
    end

    it "sends a new email, not an old one's retry, for something asked for after a send failed" do
      first = ask!("1099-INT")
      second = nil
      travel_to(6.minutes.from_now) do
        allow(PortalNotifications::Transport).to receive(:deliver).and_raise(Timeout::Error)
        expect(deliver(first)).to eq(:retry)
        allow(PortalNotifications::Transport).to receive(:deliver).and_call_original
        second = ask!("Photo ID")
        expect(second.id).not_to eq(first.id)
        expect(second.deliver_after).to be_within(1.second).of(5.minutes.from_now)
        expect(reload(first)).to have_attributes(status: "skipped", skip_reason: "replaced_by_later_ask")
        expect(deliver(first)).to eq(:gone)
      end
      travel_to(12.minutes.from_now) { expect(deliver(second)).to eq(:sent) }
      expect(PortalNotifications::Transport.captured.sole).to include(idempotency_key: "tax-stage-notice-#{second.id}")
    end

    it "sends no stage email when the client sent something in the meantime, and still sends one when only some of it is in" do
      stage_notice = move!("documents_pending")
      travel_to(1.minute.from_now) do
        as_tax_staff(organization) do
          key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: organization.id,
            tax_return_id: tax_return.id, filename: "sample.pdf")
          TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: client.id, category: "other",
            filename: "sample.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, client_visible: true,
            scan_status: "pending", upload_source: "portal", quarantine_key: key)
        end
      end
      travel_to(6.minutes.from_now) { expect(deliver(stage_notice)).to eq(:skipped) }
      expect(reload(stage_notice).skip_reason).to eq("documents_came_in")

      travel_to(1.hour.from_now) do
        move!("in_review")
        asked = ask!("1099-INT", "Photo ID")
        as_tax_staff(organization) { TaxReturns::StageNotice.skip!(reload(asked)) }
        stage_notice = move!("documents_pending")
        finish!(requests.first, "received")
      end
      travel_to(70.minutes.from_now) { expect(deliver(stage_notice)).to eq(:sent) }
    end

    it "is picked up by the sweep when its job was lost" do
      notice = ask!("1099-INT")
      travel_to(1.hour.from_now) do
        expect { TaxStageNoticeSweepJob.perform_now }.to have_enqueued_job(described_class).with(organization.id, notice.id)
      end
    end
  end
end
