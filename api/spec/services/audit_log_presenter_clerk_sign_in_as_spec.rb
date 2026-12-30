# frozen_string_literal: true

require "rails_helper"

RSpec.describe AuditLogPresenter do
  let(:log) do
    build(:audit_log, action: "client_portal_messages#create", record_type: "client_portal_messages",
      subject_name: "Example payroll notes", actor_name: "Fixture Client", organization_id: 1,
      real_user_id: 123, metadata: {
        "clerk_sign_in_as" => { "name" => "Fixture Staff", "organization_id" => 1 },
        "thread_id" => 12
      })
  end

  it "shows the staff name only in the staff projection" do
    expect(described_class.new(log).headline).to eq("Fixture Client sent a message in Example payroll notes")
    expect(PortalActivity.serialize(log, staff_view: true).fetch(:headline))
      .to eq("Sent by Fixture Staff signed in as Fixture Client")
    expect(AuditLogSerializer.call(log)).to include(
      display_action: "Sent by Fixture Staff signed in as Fixture Client",
      metadata: { "thread_id" => 12 }
    )
  end

  it "keeps the action visible for a recorded change" do
    log.action = "employees#update"
    log.subject_name = "Fixture Employee"
    expect(described_class.new(log, staff_view: true).headline)
      .to eq("Fixture Client updated Fixture Employee · Fixture Staff signed in as Fixture Client")
  end

  it "omits a prior firm's staff name when an audit trail moves to another firm" do
    log.organization_id = 2
    expect(described_class.new(log, staff_view: true).headline)
      .to eq("Sent by an unidentified user signed in as Fixture Client")
  end

  it "keeps the established View As headline" do
    log.assign_attributes(action: "view_as#started", subject_name: "Fixture Client", actor_name: "Fixture Staff",
      view_as_grant_id: 2, metadata: {})

    expect(described_class.new(log, staff_view: true).headline).to eq(described_class.new(log).headline)
    expect(described_class.new(log).headline).to eq("Fixture Staff viewed as Fixture Client")
  end
end
