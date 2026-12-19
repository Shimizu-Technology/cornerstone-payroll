# frozen_string_literal: true

require "rails_helper"

# What EmployeeLinks::InviteEmail reports for each transport answer. A local
# production copy's capture (local_captured) is :captured, never :sent; every
# other answer keeps its meaning (M1.3 regression).
RSpec.describe EmployeeLinks::InviteEmail do
  let(:company) { create(:company) }
  let(:link) do
    instance_double(EmployeeAccountLink, id: 7, company: company, invite_email: "worker@example.com",
      invite_token_digest: "a" * 64, invite_expires_at: 3.days.from_now)
  end

  before do
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(EmployeeLinks::AppUrl).to receive(:invite_url).and_return("https://example.test/invite")
    allow(described_class).to receive(:payload).and_return({ to: "worker@example.com", subject: "Invite" })
  end

  def deliver_with(response)
    allow(PortalNotifications::Transport).to receive(:deliver).and_return(response)
    described_class.deliver(link: link, token: "token", path: "sign_up")
  end

  {
    { "id" => "re_123" } => :sent,
    { "id" => "captured-1", "captured" => true } => :captured,
    { "id" => "staging-captured", "staging_captured" => true, "staging_recipients" => [] } => :captured,
    { "id" => "local-1", "local_captured" => true, "message_id" => "msg-1" } => :captured,
    StagingMailTransport::SUPPRESSED => :skipped
  }.each do |response, status|
    it "reports #{status} for #{response.keys.join(', ')}" do
      expect(deliver_with(response.dup)).to eq(status)
    end
  end

  # Codex review of #1370: the local instrumentation must not evaluate the
  # link before the delivery check or outside the original rescue.
  [ "production", "staging", "development", "test", nil, "local" ].each do |deployment|
    context "when DEPLOYMENT_ENV is #{deployment.inspect} and the link's company lookup times out" do
      let(:timing_out) do
        instance_double(EmployeeAccountLink, id: 9).tap do |link|
          allow(link).to receive(:company).and_raise(ActiveRecord::ConnectionTimeoutError)
          allow(link).to receive(:invite_email).and_raise(ActiveRecord::ConnectionTimeoutError)
        end
      end

      let(:dir) { Dir.mktmpdir }

      before { stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => deployment, "LOCAL_MAIL_CAPTURE_DIR" => dir).compact) }
      after { FileUtils.rm_rf(dir) }

      it "reports :skipped with notifications off, without reading the link (as before)" do
        allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
        expect(described_class.deliver(link: timing_out, token: "token", path: "sign_up")).to eq(:skipped)
        expect(timing_out).not_to have_received(:company)
      end

      it "reports :failed with notifications on (as before)" do
        allow(EmployeeLinks::AppUrl).to receive(:invite_url).and_call_original
        expect(described_class.deliver(link: timing_out, token: "token", path: "sign_up")).to eq(:failed)
      end
    end
  end

  it "reports :skipped without sending while notifications are off, and :failed when the transport raises" do
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
    allow(PortalNotifications::Transport).to receive(:deliver)
    expect(described_class.deliver(link: link, token: "token", path: "sign_up")).to eq(:skipped)
    expect(PortalNotifications::Transport).not_to have_received(:deliver)

    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:deliver).and_raise(StandardError)
    expect(described_class.deliver(link: link, token: "token", path: "sign_up")).to eq(:failed)
  end
end
