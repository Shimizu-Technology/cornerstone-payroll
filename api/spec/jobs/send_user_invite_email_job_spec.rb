# frozen_string_literal: true

require "rails_helper"

RSpec.describe SendUserInviteEmailJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:inviter) { create(:user, role: "super_admin", email: "inviter@example.test") }
  let(:invitee) do
    create(
      :user,
      company: inviter.company,
      organization: inviter.organization,
      role: "accountant",
      email: "invitee@example.test",
      clerk_id: "pending_invitee",
      invitation_status: "pending",
      clerk_invitation_id: "inv_gen_1",
      invite_nonce_digest: Digest::SHA256.hexdigest("nonce-gen-1"),
      invite_email_status: "queued"
    )
  end
  let(:invitation_url) { "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_gen_1" }

  around do |example|
    saved = ENV.to_h.slice("RESEND_API_KEY", "RESEND_FROM_EMAIL")
    ENV.update("RESEND_API_KEY" => "re_test_synthetic", "RESEND_FROM_EMAIL" => "payroll@mail.example")
    example.run
  ensure
    %w[RESEND_API_KEY RESEND_FROM_EMAIL].each { |key| ENV[key] = saved[key] }
  end

  before do
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(false)
  end

  it "skips an already-sent invite for the same invitation without calling the mail transport" do
    invitee.update_columns(invite_email_status: "sent")
    expect(StagingMailTransport).not_to receive(:deliver)

    expect(described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")).to eq(:already_sent)
    expect(invitee.reload.invite_email_status).to eq("sent")
  end

  it "skips a legacy job without clerk_invitation_id when the current invite is already sent" do
    invitee.update_columns(invite_email_status: "sent")
    expect(StagingMailTransport).not_to receive(:deliver)

    expect(described_class.perform_now(invitee.id, inviter.id, invitation_url)).to eq(:already_sent)
  end

  it "sends once and skips a duplicate replay after the first attempt marks the invite sent" do
    delivered = []
    allow(StagingMailTransport).to receive(:deliver) do |payload, options: {}|
      delivered << { payload: payload, options: options }
      { "id" => "em_first" }
    end

    described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")
    expect(invitee.reload.invite_email_status).to eq("sent")

    expect(described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")).to eq(:already_sent)
    expect(delivered.size).to eq(1)
  end

  it "reuses the same Resend idempotency key on retry across wall-clock time" do
    keys = []
    allow(StagingMailTransport).to receive(:deliver) do |_payload, options: {}|
      keys << options.fetch(:idempotency_key)
      { "id" => "em_retry" }
    end

    travel_to(Time.utc(2026, 12, 6, 10, 0, 0)) do
      described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")
    end

    # Simulate a PITR restore rolling invite_email_status back to queued before replay.
    invitee.update_columns(invite_email_status: "queued")

    travel_to(Time.utc(2026, 12, 6, 14, 30, 0)) do
      described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")
    end

    expect(keys.size).to eq(2)
    expect(keys.uniq.size).to eq(1)
    expect(keys.first).to start_with(UserInviteEmailService::IDEMPOTENCY_KEY_PREFIX)
  end

  it "uses a different Resend idempotency key for a regenerated invite while rejecting the stale invite" do
    keys = []
    allow(StagingMailTransport).to receive(:deliver) do |_payload, options: {}|
      keys << options.fetch(:idempotency_key)
      { "id" => "em_gen" }
    end

    described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")

    new_url = "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_gen_2"
    invitee.update_columns(
      clerk_invitation_id: "inv_gen_2",
      invite_nonce_digest: Digest::SHA256.hexdigest("nonce-gen-2"),
      invite_email_status: "queued"
    )

    expect(described_class.perform_now(invitee.id, inviter.id, invitation_url, "inv_gen_1")).to eq(:stale)

    described_class.perform_now(invitee.id, inviter.id, new_url, "inv_gen_2")

    expect(keys.size).to eq(2)
    expect(keys.first).not_to eq(keys.second)
  end
end
