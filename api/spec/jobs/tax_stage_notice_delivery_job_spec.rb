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
end
