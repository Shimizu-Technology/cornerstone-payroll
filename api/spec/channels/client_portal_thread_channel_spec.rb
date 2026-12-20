# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientPortalThreadChannel, type: :channel do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:user) { create(:user, company: company, organization: organization) }

  before do
    stub_connection(current_user: user, current_company: company)
  end

  it "confirms an authorized subscription" do
    subscribe

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_for(company)
  end

  it "rejects an inactive user's new subscription" do
    user.update_columns(active: false)

    subscribe

    expect(subscription).to be_rejected
  end

  it "transmits a broadcast only while local access remains authorized" do
    subscribe
    allow(subscription).to receive(:transmit)

    subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

    expect(subscription).to have_received(:transmit).with("event" => "thread_updated")
  end

  context "with private files in a conversation" do
    let(:uploader) { create(:user, :with_client_assignment, company: company, organization: organization, role: :client) }
    let(:colleague) { create(:user, :with_client_assignment, company: company, organization: organization, role: :client) }
    let(:viewer) do
      create(:user, :with_client_assignment, company: company, organization: organization, role: :client, client_access_level: "viewer")
    end
    let(:staff) { create(:user, company: company, organization: organization, role: :org_admin) }
    let(:thread) { create(:client_portal_thread, company: company, created_by: uploader) }
    let!(:passport) { create(:client_document, company: company, uploaded_by: uploader, category: "identity", title: "Passport scan") }
    let!(:timesheet) { create(:client_document, company: company, uploaded_by: uploader, title: "Timesheet") }

    before do
      ClientPortalMessage.create!(client_portal_thread: thread, company: company, author: uploader, body: "Both files",
        attach_documents: [ passport, timesheet ])
    end

    def delivered_to(recipient)
      stub_connection(current_user: recipient, current_company: company)
      subscribe
      expect(subscription).to be_confirmed
      sent = nil
      allow(subscription).to receive(:transmit) { |payload| sent = payload }
      broadcast = nil
      allow(described_class).to receive(:broadcast_to) { |_company, payload| broadcast = payload }
      described_class.broadcast_thread(thread, event: "message_created")
      subscription.send(:transmit_if_authorized, JSON.parse(broadcast.to_json))
      sent
    end

    it "sends each person only the files they may see" do
      [ [ uploader, [ passport, timesheet ] ], [ staff, [ passport, timesheet ] ], [ colleague, [ timesheet ] ], [ viewer, [ timesheet ] ] ]
        .each do |recipient, expected|
        payload = delivered_to(recipient)
        rows = [ payload.dig("thread", "latest_message"), *payload.dig("thread", "messages") ]
        expect(rows.size).to eq(2)
        rows.each do |row|
          expect(row.fetch("documents").pluck("id")).to eq(expected.map(&:id))
          expect(row.dig("document", "id")).to eq(expected.first.id)
          expect(row.fetch("body")).to eq("Both files")
        end
        expect(payload.to_json.include?("Passport scan")).to be(expected.include?(passport))
      end
    end
  end

  it "closes a stale socket instead of transmitting after deactivation" do
    subscribe
    allow(subscription).to receive(:stop_all_streams)
    connection.define_singleton_method(:close) { |**| }
    allow(connection).to receive(:close)
    allow(subscription).to receive(:transmit)
    user.update_columns(active: false)

    subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

    expect(subscription).not_to have_received(:transmit)
    expect(subscription).to have_received(:stop_all_streams)
    expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)
  end

  context "when an active accountant's assignments change after subscribing" do
    include ActiveSupport::Testing::TimeHelpers

    let(:user) { create(:user, role: :accountant, company: company, organization: organization) }
    let(:target_company) { create(:company, organization: organization) }
    let(:remaining_company) { create(:company, organization: organization) }
    let!(:home_assignment) { create(:company_assignment, user: user, company: company) }
    let!(:remaining_assignment) { create(:company_assignment, user: user, company: remaining_company) }
    let!(:target_assignment) do
      create(:company_assignment, user: user, company: target_company, expires_at: 1.minute.from_now)
    end

    before do
      stub_connection(current_user: user, current_company: target_company)
      subscribe
      expect(subscription).to be_confirmed
      expect(subscription).to have_stream_for(target_company)
      # The real subscription's access check seeds the long-lived user's memo.
      expect(user.accessible_company_ids).to contain_exactly(company.id, remaining_company.id, target_company.id)
      allow(subscription).to receive(:transmit).and_call_original
      allow(subscription).to receive(:stop_all_streams).and_call_original
      connection.define_singleton_method(:close) { |**| }
      allow(connection).to receive(:close)
    end

    def expect_revoked_target_and_authorized_remaining_companies
      expect(User.find(user.id)).to be_active
      expect(User.find(user.id).accessible_company_ids).to contain_exactly(company.id, remaining_company.id)
      subscription.send(:transmit_if_authorized, { "event" => "thread_updated", "scope" => "revoked_target" })
      expect(subscription).not_to have_received(:transmit)
      expect(subscription).to have_received(:stop_all_streams)
      expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)

      [ company, remaining_company ].each do |allowed_company|
        stub_connection(current_user: user, current_company: allowed_company)
        subscribe
        expect(subscription).to be_confirmed
        allow(subscription).to receive(:transmit).and_call_original
        subscription.send(:transmit_if_authorized, { "event" => "thread_updated", "scope" => "retained_company" })
        expect(subscription).to have_received(:transmit).with("event" => "thread_updated", "scope" => "retained_company")
      end
    end

    it "does not deliver target-company data after its assignment is removed" do
      target_assignment.destroy!

      expect_revoked_target_and_authorized_remaining_companies
    end

    it "does not deliver target-company data after its assignment expires" do
      travel_to(target_assignment.expires_at + 1.second) do
        expect_revoked_target_and_authorized_remaining_companies
      end
    end
  end

  it "closes a stale socket when its user was deleted" do
    subscribe
    allow(subscription).to receive(:stop_all_streams).and_call_original
    connection.define_singleton_method(:close) { |**| }
    allow(connection).to receive(:close)
    allow(subscription).to receive(:transmit).and_call_original
    user.destroy!

    subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

    expect(subscription).not_to have_received(:transmit)
    expect(subscription).to have_received(:stop_all_streams)
    expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)
  end

  context "when an assisted W-4 handoff fences the connection's Clerk session" do
    let(:demo_company) { create(:company, organization: organization, demo: true) }
    let(:employee) { create(:employee, company: demo_company, ssn_encrypted: "900-43-4113") }
    let(:fenced_sid) { "sess_thread_fenced" }
    let(:fenced_digest) { Digest::SHA256.hexdigest(fenced_sid) }
    let(:fresh_digest) { Digest::SHA256.hexdigest("sess_thread_fresh") }

    def fence_session!(digest)
      now = Time.current
      EmployeeW4AssistedSession.create!(
        company: demo_company,
        employee: employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: user,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest("grant_thread_#{SecureRandom.hex(8)}"),
        launch_grant_expires_at: now + 2.minutes,
        redemption_attempted_at: now,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_session_ref_sha256: digest,
        device_ip_address: "127.0.0.1",
        device_user_agent: "RSpec",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )
    end

    it "rejects a new subscription from a fenced Clerk session" do
      fence_session!(fenced_digest)
      stub_connection(current_user: user, current_company: company, current_session_ref_sha256: fenced_digest)

      subscribe

      expect(subscription).to be_rejected
    end

    it "stops streams and closes a connected socket without transmitting once its Clerk session is fenced, while keeping unfenced sessions working" do
      stub_connection(current_user: user, current_company: company, current_session_ref_sha256: fenced_digest)
      subscribe
      expect(subscription).to be_confirmed
      allow(subscription).to receive(:transmit)
      allow(subscription).to receive(:stop_all_streams)
      connection.define_singleton_method(:close) { |**| }
      allow(connection).to receive(:close)

      fence_session!(fenced_digest)
      subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

      expect(subscription).not_to have_received(:transmit)
      expect(subscription).to have_received(:stop_all_streams)
      expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)

      # An unfenced session for the same user still subscribes and receives broadcasts.
      stub_connection(current_user: user, current_company: company, current_session_ref_sha256: fresh_digest)
      subscribe
      expect(subscription).to be_confirmed
      allow(subscription).to receive(:transmit)
      subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })
      expect(subscription).to have_received(:transmit).with("event" => "thread_updated")
    end

    it "stops delivery and rejects subscribe on a digest-less socket once the facilitator is fenced after connect" do
      connected_at = 2.minutes.ago
      stub_connection(current_user: user, current_company: company, current_session_ref_sha256: nil, connected_at: connected_at)
      subscribe
      expect(subscription).to be_confirmed
      allow(subscription).to receive(:transmit)
      allow(subscription).to receive(:stop_all_streams)
      connection.define_singleton_method(:close) { |**| }
      allow(connection).to receive(:close)

      fence_session!(fenced_digest)
      subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

      expect(subscription).not_to have_received(:transmit)
      expect(subscription).to have_received(:stop_all_streams)
      expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)

      stub_connection(current_user: user, current_company: company, current_session_ref_sha256: nil, connected_at: connected_at)
      subscribe
      expect(subscription).to be_rejected
    end
  end
  # Settings → Demo access: removing a demo client's address stops delivery
  # on its open socket and closes it, without waiting for a reconnect.
  context "when a demo client's approved address is removed after subscribing" do
    let(:company) { create_demo_company(organization: organization) }
    let(:admin) { create(:user, role: :admin, organization: organization, company: create(:company, organization: organization)) }
    let(:user) do
      approval
      create(:user, role: :client, company: company, organization: organization, email: "demo-client@example.org").tap do |login|
        CompanyAssignment.create!(user: login, company: company)
      end
    end
    let(:approval) do
      DemoEmailApproval.create!(company: company, email: "demo-client@example.org", source: "admin_added", created_by: admin)
    end

    it "stops delivering, closes the socket and dispatches revocation" do
      subscribe
      expect(subscription).to be_confirmed
      allow(subscription).to receive(:stop_all_streams)
      connection.define_singleton_method(:close) { |**| }
      allow(connection).to receive(:close)
      allow(subscription).to receive(:transmit)
      allow(PayrollAccess::RevocationDispatcher).to receive(:call)

      DemoAccess.remove!(company: company, approval_id: approval.id, actor: admin)
      subscription.send(:transmit_if_authorized, { "event" => "thread_updated" })

      expect(PayrollAccess::RevocationDispatcher).to have_received(:call).with(user)
      expect(subscription).not_to have_received(:transmit)
      expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)
    end
  end
end
