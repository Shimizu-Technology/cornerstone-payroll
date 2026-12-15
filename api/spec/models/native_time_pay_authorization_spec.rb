# frozen_string_literal: true

require "rails_helper"

RSpec.describe NativeTimePayAuthorization, type: :model do
  include NativeTimePayFixture
  include OwnershipFenceStub
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:real_company) { create(:company, organization: organization, name: "AIRE Real Co", payroll_environment: "live") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: real_company, clerk_id: "user_auth_model_admin") }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)) { example.run }
  end

  def enable_phone_clock!(company)
    claims = { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: admin, note: "Client approved wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: admin, expected_id: nil,
        checks: readiness, session_claims: claims)
    end
  end

  def enable_cutoff_controls!(company)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: admin, expected_id: nil)
    end
  end

  def build_authorization(company)
    described_class.new(
      company: company,
      starts_on: Date.new(2027, 1, 1),
      reason: "Authorize native Payroll time pay for cutover",
      authorized_by: admin,
      authorized_at: Time.current
    )
  end

  it "allows an active live demo company" do
    demo = native_pay_company!(organization: organization)
    auth = build_authorization(demo)

    expect(auth).to be_valid
    expect { auth.save! }.not_to raise_error
  end

  it "allows an active real company with phone_clock and cutoff_controls open" do
    enable_phone_clock!(real_company)
    enable_cutoff_controls!(real_company)

    auth = build_authorization(real_company)
    expect(auth).to be_valid
    expect { auth.save! }.not_to raise_error
  end

  it "refuses a real company with only phone_clock on (Cornerstone Tax shape, without cutoff_controls)" do
    enable_phone_clock!(real_company)

    auth = build_authorization(real_company)
    expect(auth).not_to be_valid
    expect(auth.errors[:company]).to include(/cutoff notices/)
  end

  it "refuses a real company with neither phone_clock nor cutoff_controls" do
    auth = build_authorization(real_company)

    expect(auth).not_to be_valid
    expect(auth.errors[:company]).to include(/phone clock/)
  end

  it "refuses practice copies (sandbox and migration_rehearsal) in the model and database" do
    sandbox = create(:company, organization: organization, name: "AIRE Sandbox",
      payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_rehearsal_status: "ready", migration_source_company: real_company)
    batch = create(:historical_import_batch, company: real_company, status: "locked")
    rehearsal = create(:company, organization: organization, name: "AIRE Migration Rehearsal",
      payroll_environment: "migration_rehearsal", test_workspace_purpose: "migration_rehearsal",
      migration_rehearsal_status: "ready", migration_source_company: real_company, migration_source_batch: batch)

    [ sandbox, rehearsal ].each do |copy|
      auth = build_authorization(copy)
      expect(auth).not_to be_valid
      expect(auth.errors[:company]).to include(/active operating company/)
      expect {
        ApplicationRecord.transaction(requires_new: true) { auth.save!(validate: false) }
      }.to raise_error(ActiveRecord::CheckViolation, /active operating company/)
    end
  end

  it "refuses legacy migration_rehearsal demo companies in the model" do
    legacy_demo = Company.create!(organization: organization, name: "Legacy Rehearsal Demo",
      payroll_environment: "migration_rehearsal", demo: false, test_workspace_purpose: "demo",
      migration_rehearsal_status: "ready", migration_rehearsal_created_by: admin,
      migration_rehearsal_created_at: 1.day.ago, migration_rehearsal_completed_at: 23.hours.ago,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "legacy-rehearsal-demo" })

    auth = build_authorization(legacy_demo)
    expect(auth).not_to be_valid
    expect(auth.errors[:company]).to include(/live payroll/)
  end

  it "refuses inactive/suspended real companies in the model and database" do
    enable_phone_clock!(real_company)
    enable_cutoff_controls!(real_company)
    real_company.update!(active: false)

    auth = build_authorization(real_company)
    expect(auth).not_to be_valid
    expect(auth.errors[:company]).to include(/active operating company/)
    expect {
      ApplicationRecord.transaction(requires_new: true) { auth.save!(validate: false) }
    }.to raise_error(ActiveRecord::CheckViolation, /active operating company/)
  end

  it "refuses an active live real company with test_workspace_archived_at set in the model, ownership service, and database" do
    enable_phone_clock!(real_company)
    enable_cutoff_controls!(real_company)
    real_company.update_columns(test_workspace_archived_at: 1.day.ago)

    auth = build_authorization(real_company)
    expect(auth).not_to be_valid
    expect(auth.errors[:company]).to include(/active operating company/)

    expect {
      TenantScope.with_company(real_company.id) do
        Timekeeping::NativePayOwnership.new(actor: admin).authorize!(
          company: real_company,
          expected_company_name: real_company.name,
          starts_on: "2027-01-01",
          reason: "Archived company should never be authorized"
        )
      end
    }.to raise_error(Timekeeping::NativePayOwnership::Error, /active company that runs live payroll/)

    expect {
      ApplicationRecord.transaction(requires_new: true) { auth.save!(validate: false) }
    }.to raise_error(ActiveRecord::CheckViolation, /active operating company/)
  end

  describe "TimekeepingPeriodOwnershipFence seam" do
    before do
      enable_phone_clock!(real_company)
      enable_cutoff_controls!(real_company)
    end

    it "allows authorization when the fence is native_active and starts_on is on or after native_effective_on" do
      stub_ownership_fence!("native_active", effective_on: Date.new(2027, 1, 1))

      auth = build_authorization(real_company)
      expect(auth).to be_valid
      expect { auth.save! }.not_to raise_error
    end

    it "refuses authorization when the fence is native_active but starts_on precedes native_effective_on" do
      stub_ownership_fence!("native_active", effective_on: Date.new(2027, 1, 1))

      early = described_class.new(
        company: real_company,
        starts_on: Date.new(2026, 12, 15),
        reason: "Should refuse dates still owned by external source",
        authorized_by: admin,
        authorized_at: Time.current
      )
      expect(early).not_to be_valid
      expect(early.errors[:company]).to include(/external time source still owns/)

      expect {
        TenantScope.with_company(real_company.id) do
          Timekeeping::NativePayOwnership.new(actor: admin).authorize!(
            company: real_company,
            expected_company_name: real_company.name,
            starts_on: "2026-12-15",
            reason: "Should refuse dates still owned by external source"
          )
        end
      }.to raise_error(Timekeeping::NativePayOwnership::Error, /external time source still owns/)
    end

    %w[legacy_only activating_native rolling_back_to_legacy].each do |state|
      it "refuses authorization in the model and ownership service when the fence is #{state}" do
        stub_ownership_fence!(state)

        auth = build_authorization(real_company)
        expect(auth).not_to be_valid
        expect(auth.errors[:company]).to include(/time ownership isn't on Payroll time/)

        expect {
          TenantScope.with_company(real_company.id) do
            Timekeeping::NativePayOwnership.new(actor: admin).authorize!(
              company: real_company,
              expected_company_name: real_company.name,
              starts_on: "2027-01-01",
              reason: "Cutover before fence is native_active"
            )
          end
        }.to raise_error(Timekeeping::NativePayOwnership::Error, /time ownership isn't on Payroll time/)
      end
    end

    it "refuses authorization when no fence row exists and an active external time source is still connected" do
      stub_ownership_fence!(nil)
      allow(Timekeeping::NativePayApply).to receive(:external_source_active?).with(real_company, lock: anything).and_return(true)

      auth = build_authorization(real_company)
      expect(auth).not_to be_valid
      expect(auth.errors[:company]).to include(/time ownership isn't on Payroll time/)
    end
  end
end
