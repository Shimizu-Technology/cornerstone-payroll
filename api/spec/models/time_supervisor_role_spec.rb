# frozen_string_literal: true

require "rails_helper"

# p3.01 (#874): the time supervisor role holds no staff or client capability,
# no staff/client company access, and only phone-clock companies on its own
# side of the demo boundary.
RSpec.describe "Time supervisor role", type: :model do
  let(:organization) { create(:organization) }
  let(:demo_company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      subdomain_slug: "sup-role-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sup-role-demo" })
  end
  let(:dark_demo_company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      subdomain_slug: "sup-role-dark-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sup-role-dark" })
  end
  let(:live_company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: demo_company) }
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: demo_company, email: "role.sup@demo-clock.example")
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "role.sup@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    TenantScope.with_company(demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
    end
  end

  it "holds no staff or client capability and no staff/client company access" do
    CompanyAssignment.create!(user: supervisor, company: demo_company, granted_by: admin)

    expect(StaffRolePolicy.capabilities_for(supervisor)).to eq([])
    expect(StaffRolePolicy.capabilities_for(supervisor, company: demo_company)).to eq([])
    StaffRolePolicy::CAPABILITY_ROLES.each_key do |capability|
      expect(StaffRolePolicy.allowed?(supervisor, capability, company: demo_company)).to be(false), capability.to_s
    end
    expect(supervisor.staff_member?).to be(false)
    expect(supervisor.client?).to be(false)
    expect(supervisor.accessible_company_ids).to eq([])
    expect(supervisor.can_access_company?(demo_company.id)).to be(false)
    expect(supervisor.supervisor_company_ids).to eq([ demo_company.id ])
    expect(AuditActor.for_user(supervisor).type).to eq("client_user")
  end

  it "drops expired assignments and reads them fresh" do
    assignment = CompanyAssignment.create!(user: supervisor, company: demo_company, granted_by: admin)
    expect(supervisor.supervisor_company_ids).to eq([ demo_company.id ])
    assignment.update_columns(expires_at: 1.minute.ago)
    expect(supervisor.supervisor_company_ids).to eq([])
  end

  it "reads only its own side of the demo boundary at request time" do
    CompanyAssignment.create!(user: supervisor, company: demo_company, granted_by: admin)
    CompanyAssignment.new(user: supervisor, company: live_company, granted_by: admin).save!(validate: false)

    expect(supervisor.supervisor_company_ids).to eq([ demo_company.id ])
  end

  it "refuses a company whose phone clock is off, and a live company for a demo login" do
    dark = CompanyAssignment.new(user: supervisor, company: dark_demo_company, granted_by: admin)
    expect(dark).not_to be_valid
    expect(dark.errors[:company].join).to include("phone clock")

    live = CompanyAssignment.new(user: supervisor, company: live_company, granted_by: admin)
    expect(live).not_to be_valid
    expect(live.errors[:company].join).to include("same kind of client")
  end

  it "needs an approved address while its home company is a demo" do
    expect(supervisor.payroll_access_allowed?).to be(true)
    ENV[DemoOutbound::ENV_KEY] = ""
    expect(User.find(supervisor.id).payroll_access_allowed?).to be(false)
  end
end
