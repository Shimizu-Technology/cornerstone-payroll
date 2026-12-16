# frozen_string_literal: true

require "rails_helper"

RSpec.describe SharedIdentity::SessionFence do
  let(:clerk) { instance_double(ClerkInvitationService) }
  let(:closed_at) { Time.zone.parse("2026-12-01T04:00:00Z") }
  let(:payload) { { "sub" => "user_shared_1", "sid" => "sess_shared_1" } }

  def session_payload(created_at, id: "sess_shared_1", user_id: "user_shared_1")
    { "id" => id, "user_id" => user_id, "status" => "active", "created_at" => (created_at.to_r * 1000).floor }
  end

  around do |example|
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = previous
  end

  it "fences pre-deactivation sessions for any user role even after reactivation" do
    %i[admin org_admin manager accountant client portal_employee tax_only].each do |role|
      Rails.cache.clear
      user = build(:user, role: role, clerk_id: "user_shared_1", active: true, deactivated_at: closed_at)

      allow(clerk).to receive(:fetch_session).with("sess_shared_1")
        .and_return(session_payload(closed_at + described_class::SESSION_SKEW_ALLOWANCE))
      expect(described_class.fenced?(user, payload, clerk: clerk)).to be(true), "expected #{role} to be fenced at cutoff"

      Rails.cache.clear
      allow(clerk).to receive(:fetch_session).with("sess_shared_1")
        .and_return(session_payload(closed_at + described_class::SESSION_SKEW_ALLOWANCE + 1.second))
      expect(described_class.fenced?(user, payload, clerk: clerk)).to be(false), "expected #{role} to pass after cutoff"
    end
  end

  it "keeps EmployeeLinks::SessionFence scoped to portal_employee users" do
    allow(clerk).to receive(:fetch_session)
    staff = build(:user, role: :admin, clerk_id: "user_shared_1", active: true, deactivated_at: closed_at)

    expect(EmployeeLinks::SessionFence.fenced?(staff, payload, clerk: clerk)).to be(false)
    expect(clerk).not_to have_received(:fetch_session)
  end

  it "fails closed when Clerk session lookup fails for a deactivated/reactivated tax_only user" do
    user = build(:user, role: :tax_only, clerk_id: "user_shared_1", active: true, deactivated_at: closed_at)
    allow(clerk).to receive(:fetch_session).with("sess_shared_1").and_return(nil)

    expect(described_class.fenced?(user, payload, clerk: clerk)).to be(true)
  end
end
