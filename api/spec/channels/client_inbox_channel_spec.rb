# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientInboxChannel, type: :channel do
  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, organization: company.organization, role: :manager, platform_owner: false) }

  it "streams only generic invalidation signals to payroll staff" do
    stub_connection current_user: staff, current_company: company
    subscribe
    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_for(company.organization)
  end

  it "transmits generic invalidation and closes a stale staff socket after revocation" do
    stub_connection current_user: staff, current_company: company
    subscribe
    allow(subscription).to receive(:transmit)
    subscription.send(:transmit_if_authorized)
    expect(subscription).to have_received(:transmit).with({ event: "work_changed" })
    staff.update_columns(role: User.roles.fetch("client"))
    connection.define_singleton_method(:close) { |**| }
    allow(connection).to receive(:close)
    subscription.send(:transmit_if_authorized)
    expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)
    expect(subscription).to have_received(:transmit).once
  end

  it "rejects clients" do
    staff.update!(role: :client)
    stub_connection current_user: staff, current_company: company
    subscribe
    expect(subscription).to be_rejected
  end

  it "rejects inactive users" do
    staff.update!(active: false)
    stub_connection current_user: staff, current_company: company
    subscribe
    expect(subscription).to be_rejected
  end

  it "rejects subscriptions and closes connected sockets when the Clerk session is fenced by an assisted W-4 handoff" do
    demo_company = create(:company, organization: company.organization, demo: true)
    employee = create(:employee, company: demo_company, ssn_encrypted: "900-43-4114")
    fenced_digest = Digest::SHA256.hexdigest("sess_inbox_fenced")

    stub_connection current_user: staff, current_company: company, current_session_ref_sha256: fenced_digest
    subscribe
    expect(subscription).to be_confirmed
    allow(subscription).to receive(:transmit)
    connection.define_singleton_method(:close) { |**| }
    allow(connection).to receive(:close)

    now = Time.current
    EmployeeW4AssistedSession.create!(
      company: demo_company,
      employee: employee,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: staff,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: Digest::SHA256.hexdigest("grant_inbox_#{SecureRandom.hex(8)}"),
      launch_grant_expires_at: now + 2.minutes,
      redemption_attempted_at: now,
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: now,
      manager_step_up_at: now,
      manager_auth_level: "second_factor",
      manager_session_ref_sha256: fenced_digest,
      device_ip_address: "127.0.0.1",
      device_user_agent: "RSpec",
      status: "pending_handoff",
      started_at: now,
      expires_at: now + 30.minutes,
      visited_steps: {}
    )

    subscription.send(:transmit_if_authorized)
    expect(subscription).not_to have_received(:transmit)
    expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)

    # New subscription on the same fenced session is rejected.
    stub_connection current_user: staff, current_company: company, current_session_ref_sha256: fenced_digest
    subscribe
    expect(subscription).to be_rejected
  end

  it "rejects subscribe and stops delivery on a digest-less socket once the facilitator is fenced after connect" do
    demo_company = create(:company, organization: company.organization, demo: true)
    employee = create(:employee, company: demo_company, ssn_encrypted: "900-43-4115")
    connected_at = 2.minutes.ago

    stub_connection current_user: staff, current_company: company, current_session_ref_sha256: nil, connected_at: connected_at
    subscribe
    expect(subscription).to be_confirmed
    allow(subscription).to receive(:transmit)
    connection.define_singleton_method(:close) { |**| }
    allow(connection).to receive(:close)

    now = Time.current
    EmployeeW4AssistedSession.create!(
      company: demo_company,
      employee: employee,
      form_kind: "w4",
      form_year: 2026,
      assisted_by_user: staff,
      assisted_by_role: "cornerstone_staff",
      launch_grant_digest: Digest::SHA256.hexdigest("grant_inbox_legacy_#{SecureRandom.hex(8)}"),
      launch_grant_expires_at: now + 2.minutes,
      redemption_attempted_at: now,
      assisted_id_type: "guam_driver_license",
      assisted_id_attested_at: now,
      manager_step_up_at: now,
      manager_auth_level: "second_factor",
      manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_inbox_legacy_fenced"),
      device_ip_address: "127.0.0.1",
      device_user_agent: "RSpec",
      status: "pending_handoff",
      started_at: now,
      expires_at: now + 30.minutes,
      visited_steps: {}
    )

    subscription.send(:transmit_if_authorized)
    expect(subscription).not_to have_received(:transmit)
    expect(connection).to have_received(:close).with(reason: "Payroll access revoked", reconnect: false)

    stub_connection current_user: staff, current_company: company, current_session_ref_sha256: nil, connected_at: connected_at
    subscribe
    expect(subscription).to be_rejected
  end
end
