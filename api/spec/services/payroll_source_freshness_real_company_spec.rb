# frozen_string_literal: true

require "rails_helper"

# #1324: freshness keeps Payroll time authorized for the same companies that
# may apply it (Timekeeping::NativePayApply.company_eligible?), so approval
# and commit work for an opted-in real company once it can hold an
# authorization. Authorizations stay demo-only in the model and database for
# now (#1321), so the authorization record is isolated here.
RSpec.describe PayrollSourceFreshness do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let!(:clock_only) { create(:company, organization: organization, name: "Clock Only Co", payroll_environment: "live") }
  let!(:opted_in) { create(:company, organization: organization, name: "Opted In Co", payroll_environment: "live") }
  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: opted_in, name: "Rosa Admin", clerk_id: "user_lane_h_fresh")
  end

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 15, 9)) { example.run } }

  def go_live!(company)
    claims = { "sub" => org_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil, checks: readiness,
        session_claims: claims)
    end
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    go_live!(clock_only)
    go_live!(opted_in)
    TenantScope.with_company(opted_in.id) do
      ModuleSwitch.turn_on!(opted_in, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil)
    end
  end

  def authorization_problem(company, recorded)
    period = TenantScope.with_company(company.id) { create(:pay_period, company: company) }
    TenantScope.with_company(company.id) { described_class.new(period).send(:authorization_problem, company, recorded) }
  end

  it "keeps a covering authorization valid for an opted-in real company" do
    recorded = instance_double(NativeTimePayAuthorization, covers?: true)
    expect(Timekeeping::NativePayApply.company_eligible?(opted_in)).to be(true)

    expect(authorization_problem(opted_in, recorded)).to be_nil
  end

  it "refuses it for a real company with only the phone clock on" do
    recorded = instance_double(NativeTimePayAuthorization, covers?: true)
    expect(Timekeeping::NativePayApply.company_eligible?(clock_only)).to be(false)

    expect(authorization_problem(clock_only, recorded)&.first).to eq("payroll_time_not_authorized")
  end

  it "refuses an opted-in real company whose recorded authorization no longer covers the run" do
    recorded = instance_double(NativeTimePayAuthorization, covers?: false)

    expect(authorization_problem(opted_in, recorded)&.first).to eq("payroll_time_not_authorized")
  end
end
