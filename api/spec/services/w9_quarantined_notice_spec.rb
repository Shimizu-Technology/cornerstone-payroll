# frozen_string_literal: true

require "rails_helper"

# The incident owner's notice after a quarantine (onboarding spec v5 §8.4): it
# stays owed until it goes out. Fictional people and numbers only.
RSpec.describe W9Notifications::QuarantinedNotice do
  include W9SpecHelpers
  include OnboardingSlice2Helpers
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:mailer) { W9Notifications::QuarantinedEmail }
  let(:review) do
    in_company do
      create_approved_w9_ceremony!
      slice2_sign_via_invite!(company, contractor, admin).review_request
    end
  end

  before do
    stub_w9_fingerprint_key!
    slice2_gates_on!(company, admin)
    review
  end

  after { travel_back }

  def in_company(&) = TenantScope.with_company(company.id, &)

  def quarantine! = in_company { W9Quarantine.quarantine!(review: review, actor: admin) }

  def outcomes
    AuditLog.where(action: described_class::OUTCOME_ACTION, record_id: review.id).order(:id).map(&:metadata)
  end

  it "survives a failed send: the W-9 stays quarantined, and the sweep sends the notice once mail is back" do
    allow(mailer).to receive(:deliver).and_return(:failed, :failed, :sent)
    quarantine!
    expect { 2.times { perform_enqueued_jobs(only: SendW9QuarantinedNoticeJob) } }.not_to raise_error
    expect(outcomes.map { |row| row.values_at("outcome", "attempt") }).to eq([ [ "failed", 1 ], [ "failed", 2 ] ])
    expect(review.reload.status).to eq("quarantined")
    expect(SendW9QuarantinedNoticeJob.perform_now).to eq(0)

    travel(described_class.retry_after(2) + 1.minute)
    expect(SendW9QuarantinedNoticeJob.perform_now).to eq(1)
    expect(outcomes.last).to include("outcome" => "sent", "attempt" => 3, "notified_user_ids" => [ admin.id ])
    expect(described_class.due_review_ids).to be_empty
    expect(described_class.deliver_pending!(review.id)).to eq(:done)
    expect(outcomes.to_json).not_to include("@", "Synthetic", W9SpecHelpers::SYNTHETIC_SSN)
  end

  it "finds a quarantine whose job was lost, after the grace window" do
    allow(mailer).to receive(:deliver).and_return(:sent)
    quarantine!
    clear_enqueued_jobs
    expect(described_class.due_review_ids).to be_empty
    expect(described_class.deliver_pending!(review.id, sweep: true)).to eq(:not_due)
    travel(described_class::PENDING_GRACE + 1.second)
    expect(described_class.retry_due!).to eq(1)
    expect(mailer).to have_received(:deliver).once
  end

  it "retries only the admins it didn't reach" do
    other = create(:user, role: :org_admin, company: company, organization: company.organization)
    allow(mailer).to receive(:deliver).and_return(:sent, :failed, :sent)
    quarantine!
    expect { described_class.deliver_pending!(review.id) }.to raise_error(described_class::DeliveryError)
    expect(described_class.deliver_pending!(review.id)).to eq(:sent)
    expect(outcomes.map { |row| row["notified_user_ids"] }).to eq([ [ admin.id ], [ other.id ] ])
    expect(mailer).to have_received(:deliver).exactly(3).times
  end

  it "keeps the notice owed while mail is off or the organization has no admin" do
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
    quarantine!
    expect { described_class.deliver_pending!(review.id) }.to raise_error(described_class::DeliveryError)
    allow(mailer).to receive(:recipients).and_return([])
    expect { described_class.deliver_pending!(review.id) }.to raise_error(described_class::DeliveryError)
    expect(outcomes.last).to include("outcome" => "failed", "reason" => "no_recipients")
  end

  it "owes nothing once the quarantine is undone, and a new notice if it's quarantined again" do
    allow(mailer).to receive(:deliver).and_return(:sent)
    quarantine!
    expect(described_class.deliver_pending!(review.id)).to eq(:sent)
    in_company { W9Quarantine.release!(review: review, actor: admin, reason: "Owner confirmed the address") }
    expect(described_class.deliver_pending!(review.id)).to eq(:not_owed)
    travel(1.minute)
    quarantine!
    expect(described_class.deliver_pending!(review.id)).to eq(:sent)
    expect(mailer).to have_received(:deliver).twice
  end

  it "gives up after the last attempt and reports it" do
    allow(mailer).to receive(:deliver).and_return(:failed)
    allow(Rails.error).to receive(:report)
    quarantine!
    described_class::MAX_ATTEMPTS.times do
      expect { described_class.deliver_pending!(review.id) }.to raise_error(described_class::DeliveryError)
    end
    expect(described_class.deliver_pending!(review.id)).to eq(:gave_up)
    expect(Rails.error).to have_received(:report).with(kind_of(described_class::DeliveryError), handled: true, severity: :error).once
  end

  it "puts no name or taxpayer ID in the message" do
    captured = nil
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(W9Notifications::InviteEmail).to receive(:deliver_message) do |_company, payload, **|
      captured = payload.to_json
      :sent
    end
    expect(mailer.deliver(company: company, to: "owner@example.test", idempotency_key: "synthetic")).to eq(:sent)
    expect(captured).to include("quarantined")
    expect(captured).not_to match(/Jordan|899-?43/)
  end

  it "is swept every 15 minutes" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).dig("production", "retry_w9_quarantined_notices")
    expect(schedule).to include("class" => "SendW9QuarantinedNoticeJob", "schedule" => "every 15 minutes")
  end
end
