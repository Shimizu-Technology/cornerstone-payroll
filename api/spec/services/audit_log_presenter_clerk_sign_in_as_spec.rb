# frozen_string_literal: true

require "rails_helper"

RSpec.describe AuditLogPresenter do
  let(:log) do
    build(:audit_log, action: "client_portal_messages#create", record_type: "client_portal_messages",
      subject_name: "Example payroll notes", actor_name: "Fixture Client", actor_type: "client_user", organization_id: 1,
      real_user_id: 123, metadata: {
        "clerk_sign_in_as" => { "name" => "Fixture Staff", "organization_id" => 1 },
        "thread_id" => 12
      })
  end

  it "shows the staff name only in the staff projection" do
    expect(described_class.new(log).headline).to eq("Fixture Client sent a message in Example payroll notes")
    expect(PortalActivity.serialize(log, staff_view: true).fetch(:headline))
      .to eq("Fixture Client sent a message in Example payroll notes · Fixture Staff signed in as Fixture Client")
    expect(AuditLogSerializer.call(log)).to include(
      display_action: "Fixture Client sent a message in Example payroll notes · Fixture Staff signed in as Fixture Client",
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
      .to eq("Fixture Client sent a message in Example payroll notes · support sign-in as Fixture Client")
  end

  it "preserves the headline for old records with non-object metadata" do
    log.metadata = [ "legacy value" ]
    expect(described_class.new(log, staff_view: true).headline)
      .to eq("Fixture Client sent a message in Example payroll notes")
  end

  it "does not attach a staff sign-in to a system entry from the same request" do
    sign_in_as = ClerkSignInAs.from_verified_token("act" => { "iss" => "https://dashboard.clerk.com", "sub" => "user_dashboard_fixture" })
    Current.set(clerk_sign_in_as: sign_in_as) do
      system_log = AuditLog.record!(actor: AuditActor.system_job("Fixture job"), company_id: nil,
        action: "test#recorded", record_type: "test", metadata: { clerk_sign_in_as: { "sub" => "user_forged" } })
      expect(system_log.metadata).to eq({})
      expect(described_class.new(system_log, staff_view: true).headline).not_to include("signed in as")
    end
  end

  it "strips either key spelling before persisting a normal record" do
    [ "clerk_sign_in_as", :clerk_sign_in_as ].each do |key|
      created = create(:audit_log, metadata: { key => { "sub" => "user_forged" }, "keep" => true })
      expect(created.reload.metadata).to eq("keep" => true)
    end
  end

  it "caps all verified strings before saving them and ignores other claim types" do
    oversized = "a" * 300
    sign_in_as = ClerkSignInAs.from_verified_token("act" => { "iss" => oversized, "sub" => oversized, "sid" => oversized,
      "unrelated" => oversized }, "sid" => oversized)
    expect(sign_in_as.claims).to eq(%w[iss sub sid token_sid].index_with { "a" * 255 })
    expect(ClerkSignInAs.from_verified_token("act" => { "iss" => [], "sub" => 123, "sid" => {} }, "sid" => 456).claims).to eq({})
  end

  it "keeps the established View As headline" do
    log.assign_attributes(action: "view_as#started", subject_name: "Fixture Client", actor_name: "Fixture Staff",
      view_as_grant_id: 2, metadata: {})

    expect(described_class.new(log, staff_view: true).headline).to eq(described_class.new(log).headline)
    expect(described_class.new(log).headline).to eq("Fixture Staff viewed as Fixture Client")
  end
end
