# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p1.09: Real multi-connection PostgreSQL concurrency specs proving the atomic
# four-surface downgrade cascade never deadlocks (40P01), never raises
# OrganizationLock::NestedUpgradeError / OutOfOrderLockError, refuses stale
# confirmations when a concurrent turn-on commits first, and refuses concurrent
# turn-ons with ModuleNotEntitled when the downgrade commits first.
RSpec.describe "Platform entitlements downgrade cascade concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @token = SecureRandom.hex(4)

    TenantScope.as_system(reason: "Create p1.09 downgrade concurrency fixtures") do
      @organization = create(:organization, slug: "p109-org-#{@token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "P1-09 Co #{@token}",
        payroll_environment: "live", demo: false, subdomain_slug: "p109-co-#{@token}",
        auto_create_fit_check: false)
      @demo_company = create(:company, organization: @organization, name: "P1-09 Demo #{@token}",
        payroll_environment: "live", demo: true, auto_create_fit_check: false,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p109-conc-#{@token}" })
      @super_admin = create(:user, company: @company, organization: @organization, role: "super_admin",
        email: "p109-super-#{@token}@example.test", clerk_id: "p109_super_#{@token}")
      @org_admin = create(:user, company: @company, organization: @organization, role: "org_admin",
        email: "p109-admin-#{@token}@example.test", clerk_id: "p109_admin_#{@token}")
      @start = PayrollBusinessClock.today + 7
      create(:pay_period, company: @company, start_date: @start, end_date: @start + 13, pay_date: @start + 18)

      assigner = PlatformEntitlements::InitialAssigner.new(actor: @super_admin, reason: "Concurrency baseline")
      assigner.assign_organization!(
        organization: @organization,
        enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops org.tax_practice],
        limits: { client_limit: 5, staff_seat_limit: 5, seasonal_seat_limit: 1 }
      )
      assigner.assign_company!(
        company: @company,
        plan_key: "portals_hr",
        enforcement_mode: "enforced"
      )
    end
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @organization
      TenantScope.as_system(reason: "Clean up p1.09 downgrade concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            company_ids = [ @company.id, @demo_company.id ]
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")

            connection.execute("ALTER TABLE employee_app_activations DISABLE TRIGGER employee_app_activations_immutable")
            EmployeeAppActivation.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE employee_app_activations ENABLE TRIGGER employee_app_activations_immutable")

            OrganizationModuleSwitch.where(organization_id: @organization.id).delete_all
            ClientOperatingProfile.where(company_id: company_ids).delete_all
            PayPeriod.where(company_id: company_ids).delete_all
            CompanyEntitlement.where(company_id: company_ids).delete_all
            OrganizationEntitlement.where(organization_id: @organization.id).delete_all
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
            CompanyAssignment.where(company_id: company_ids).delete_all
            User.where(id: [ @super_admin.id, @org_admin.id ]).delete_all
            Organization.where(id: @organization.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: @organization.id).delete_all
            Company.where(id: company_ids).delete_all
            Organization.where(id: @organization.id).delete_all
          end
        end
      end
    end
  end

  def fresh_claims_for(user)
    {
      "sub" => user.clerk_id,
      "iat" => Time.current.to_i,
      "fva" => [ 0, 0 ],
      "two_factor_enabled" => true
    }
  end

  def updater_for(user = @super_admin)
    PlatformEntitlements::Updater.new(actor: User.find(user.id), session_claims: fresh_claims_for(user))
  end

  def system_worker(&block)
    thread = Thread.new do
      pool.with_connection { TenantScope.as_system(reason: "p1.09 concurrency worker", &block) }
    end
    thread.report_on_exception = false
    @workers << thread
    thread
  end

  def company_worker(company_id = @company.id, &block)
    thread = Thread.new do
      pool.with_connection { TenantScope.with_company(company_id, &block) }
    end
    thread.report_on_exception = false
    @workers << thread
    thread
  end

  def backend_pid
    ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()").to_i
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def outcome(thread)
    Timeout.timeout(15) { thread.value }
  end

  def wait_until_blocked(waiter_pid, blockers, waiter_thread: nil)
    blocker_ids = Array(blockers).map { |pid| Integer(pid) }
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        loop do
          if waiter_thread && !waiter_thread.alive?
            raise "Waiter thread exited before blocking: #{waiter_thread.value.inspect}"
          end

          blocking = connection.select_value("SELECT pg_blocking_pids(#{Integer(waiter_pid)})::text")
          parsed = blocking.to_s.scan(/\d+/).map(&:to_i)
          break if (parsed & blocker_ids).any?

          sleep 0.01
        end
      end
    end
  end

  it "races confirmed organization revocation against concurrent OrganizationModuleSwitchService.turn_on! and ModuleSwitch.turn_on! with zero deadlocks and zero open switches left behind" do
    firm_switch = nil
    filing_switch = nil
    TenantScope.as_system(reason: "Open org.firm_ops.enabled and filing_corrections switches") do
      firm_switch = OrganizationModuleSwitch.create!(
        organization: @organization,
        key: OrganizationModuleSwitch::FIRM_OPS_KEY,
        turned_on_at: 1.day.ago,
        turned_on_by: @super_admin,
        checks: {}
      )
      filing_switch = CompanyModuleSwitch.create!(
        company: @demo_company,
        key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
        turned_on_at: 1.day.ago,
        turned_on_by: @super_admin,
        checks: []
      )
    end

    confirm_payload = {
      "organization_switch_ids" => [ firm_switch.id ],
      "company_switch_ids" => [ filing_switch.id ],
      "employee_app_activation_ids" => [],
      "client_portal_profile_ids" => []
    }

    # Hold the org revocation cascade open right after locking all surfaces,
    # then queue BOTH OrganizationModuleSwitchService.turn_on! (org.tax_staff_shared_login)
    # AND ModuleSwitch.turn_on! (payroll.filing_corrections_and_notices on @company) behind it.
    holding = Queue.new
    release = Queue.new
    org_switcher_started = Queue.new
    company_switcher_started = Queue.new
    paused = false

    allow(PlatformEntitlements::DowngradeCascade).to receive(:apply_for_organization!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      unless paused
        paused = true
        holding << backend_pid
        pop(release)
      end
      result
    end

    revoker = system_worker do
      updater_for.update_organization!(
        organization: Organization.find(@organization.id),
        params: {
          enforcement_mode: "enforced",
          enabled_module_keys: [],
          reason: "Concurrent org revocation cascade",
          confirm_downgrade: confirm_payload
        }
      )
      :revoked
    end

    holder_pid = pop(holding)

    org_switcher = system_worker do
      org_switcher_started << backend_pid
      begin
        OrganizationModuleSwitchService.turn_on!(
          Organization.find(@organization.id),
          OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          actor: User.find(@org_admin.id),
          expected_id: nil,
          session_claims: fresh_claims_for(@org_admin)
        )
        :turned_on
      rescue OrganizationModuleSwitchService::ModuleNotEntitled => error
        [ :not_entitled, error.module_key ]
      end
    end

    org_pid = pop(org_switcher_started)
    wait_until_blocked(org_pid, holder_pid, waiter_thread: org_switcher)

    company_switcher = company_worker(@company.id) do
      company_switcher_started << backend_pid
      begin
        ModuleSwitch.turn_on!(
          Company.find(@company.id),
          ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
          actor: User.find(@org_admin.id),
          expected_id: nil
        )
        :turned_on
      rescue PlatformEntitlements::ModuleNotEntitled => error
        [ :not_entitled, error.module_key ]
      end
    end

    company_pid = pop(company_switcher_started)
    wait_until_blocked(company_pid, [ holder_pid, org_pid ], waiter_thread: company_switcher)
    release << true

    expect(outcome(revoker)).to eq(:revoked)
    expect(outcome(org_switcher)).to eq([ :not_entitled, "org.tax_practice" ])
    expect(outcome(company_switcher)).to eq([ :not_entitled, "org.firm_ops" ])

    TenantScope.as_system(reason: "Verify zero open org or org-owned company switches remain") do
      expect(OrganizationModuleSwitch.open.where(organization_id: @organization.id)).to be_empty
      expect(@organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(CompanyModuleSwitch.open.where(company_id: [ @company.id, @demo_company.id ])).to be_empty
    end
  ensure
    release << true if defined?(release) && release
  end

  it "detects drift (409 downgrade_confirmation_stale) when OrganizationModuleSwitchService.turn_on! commits while a confirmed org revocation waits on OrganizationLock" do
    confirm_payload = {
      "organization_switch_ids" => [],
      "company_switch_ids" => [],
      "employee_app_activation_ids" => [],
      "client_portal_profile_ids" => []
    }

    holding = Queue.new
    release = Queue.new
    revoker_started = Queue.new
    paused = false

    allow(OrganizationModuleSwitchService).to receive(:ensure_entitled!).and_wrap_original do |original, org, key|
      result = original.call(org, key)
      if !paused && org.id == @organization.id && key == OrganizationModuleSwitch::FIRM_OPS_KEY
        paused = true
        holding << backend_pid
        pop(release)
      end
      result
    end

    switcher = system_worker do
      OrganizationModuleSwitchService.turn_on!(
        Organization.find(@organization.id),
        OrganizationModuleSwitch::FIRM_OPS_KEY,
        actor: User.find(@org_admin.id),
        expected_id: nil
      )
    end

    holder_pid = pop(holding)

    revoker = system_worker do
      revoker_started << backend_pid
      begin
        updater_for.update_organization!(
          organization: Organization.find(@organization.id),
          params: {
            enforcement_mode: "enforced",
            enabled_module_keys: [],
            reason: "Stale org revocation",
            confirm_downgrade: confirm_payload
          }
        )
        :revoked
      rescue PlatformEntitlements::Updater::Conflict => error
        [ :conflict, error.code, error.conflicts.dig(:confirmation_payload, :organization_switch_ids) ]
      end
    end

    wait_until_blocked(pop(revoker_started), holder_pid)
    release << true

    opened = outcome(switcher)
    expect(opened).to be_open
    expect(outcome(revoker)).to eq([ :conflict, "downgrade_confirmation_stale", [ opened.id ] ])

    TenantScope.as_system(reason: "Verify entitlement rolled back cleanly") do
      expect(PlatformEntitlements.for_organization(Organization.find(@organization.id)).entitled?("org.firm_ops")).to be(true)
    end
  ensure
    release << true if defined?(release) && release
  end

  def setup_company_downgrade_surfaces!
    hr_switch = nil
    profile = nil
    activation = nil
    TenantScope.with_company(@company.id) do
      hr_switch = CompanyModuleSwitch.create!(
        company: @company,
        key: "hr.checklists",
        turned_on_at: 1.day.ago,
        turned_on_by: @super_admin
      )
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(@company, effective_on: PayrollBusinessClock.today - 20)
      profile = ClientOperatingProfile.create!(
        base.merge(
          version: 1,
          client_portal_enabled: true,
          employee_portal_enabled: false,
          options: base[:options].deep_merge("subdomain_enabled" => true)
        )
      )
      activation = EmployeeAppActivation.create!(
        company: @company,
        part: EmployeeAppSwitch::SUBDOMAIN,
        activated_by: @super_admin,
        activated_at: 1.day.ago,
        checks: []
      )
    end

    {
      "organization_switch_ids" => [],
      "company_switch_ids" => [ hr_switch.id ],
      "employee_app_activation_ids" => [ activation.id ],
      "client_portal_profile_ids" => [ profile.id ]
    }
  end

  def race_confirmed_company_downgrade_against(&racer_block)
    confirm_payload = setup_company_downgrade_surfaces!

    TenantSubdomainRegistry.invalidate!
    origin = TenantSubdomainRegistry.tenant_origin(@company.subdomain_slug)
    expect(TenantSubdomainRegistry.enabled_origin_company_id(origin)).to eq(@company.id)

    holding = Queue.new
    release = Queue.new
    racer_started = Queue.new
    paused = false

    allow(PlatformEntitlements::DowngradeCascade).to receive(:apply_for_company!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      unless paused
        paused = true
        holding << backend_pid
        pop(release)
      end
      result
    end

    downgrader = system_worker do
      updater_for.update_company!(
        company: Company.find(@company.id),
        params: {
          plan_key: "base",
          enforcement_mode: "enforced",
          reason: "Concurrent company downgrade cascade",
          confirm_downgrade: confirm_payload
        }
      )
      :downgraded
    end

    holder_pid = pop(holding)

    racer = company_worker(@company.id) do
      racer_started << backend_pid
      racer_block.call
    end

    wait_until_blocked(pop(racer_started), holder_pid, waiter_thread: racer)
    release << true

    expect(outcome(downgrader)).to eq(:downgraded)
    racer_result = outcome(racer)

    # Real commit invalidated TenantSubdomainRegistry cache and closed all surfaces
    expect(TenantSubdomainRegistry.enabled_origin_company_id(origin)).to be_nil
    TenantScope.with_company(@company.id) do
      expect(CompanyModuleSwitch.open.where(company_id: @company.id)).to be_empty
      expect(EmployeeAppActivation.open.where(company_id: @company.id)).to be_empty
      current = ClientOperatingProfile.for_date(@company.id, PayrollBusinessClock.today)
      expect(current.client_portal_enabled).to be(false)
      expect(current.employee_portal_enabled).to be(false)
      expect(current.option_value("subdomain_enabled")).to be(false)
    end

    racer_result
  ensure
    release << true if defined?(release) && release
  end

  it "races confirmed company downgrade against concurrent ModuleSwitch.turn_on! with zero deadlocks and real subdomain invalidation" do
    result = race_confirmed_company_downgrade_against do
      ModuleSwitch.turn_on!(Company.find(@company.id), "hr.w4_summary", actor: User.find(@org_admin.id), expected_id: nil)
      :turned_on
    rescue PlatformEntitlements::ModuleNotEntitled => error
      [ :not_entitled, error.switch_key ]
    end

    expect(result).to eq([ :not_entitled, "hr.w4_summary" ])
  end

  it "races confirmed company downgrade against concurrent ClientOperatingProfiles::UpdateService with zero deadlocks" do
    result = race_confirmed_company_downgrade_against do
      ClientOperatingProfiles::UpdateService.new(
        company: Company.find(@company.id),
        actor: User.find(@org_admin.id),
        effective_on: @start.iso8601,
        changes: { "client_portal_enabled" => true },
        reason: "Concurrent portal re-enable",
        lock_version: 0
      ).call
      :updated
    rescue PlatformEntitlements::ModuleNotEntitled => error
      [ :not_entitled, error.switch_key ]
    rescue ClientOperatingProfiles::UpdateService::Conflict
      :profile_conflict
    end

    # The cascade split the profile (advancing lock_version), so the waiting edit gets Conflict
    expect(result).to eq(:profile_conflict)

    # Retrying with the fresh lock_version immediately fails with ModuleNotEntitled
    TenantScope.with_company(@company.id) do
      latest = ClientOperatingProfile.where(company_id: @company.id).history_order.first
      expect do
        ClientOperatingProfiles::UpdateService.new(
          company: Company.find(@company.id),
          actor: User.find(@org_admin.id),
          effective_on: @start.iso8601,
          changes: { "client_portal_enabled" => true },
          reason: "Retry portal re-enable after downgrade",
          lock_version: latest.lock_version
        ).call
      end.to raise_error(PlatformEntitlements::ModuleNotEntitled) { |error|
        expect(error.switch_key).to eq("client_portal_enabled")
      }
    end
  end

  it "races confirmed company downgrade against concurrent EmployeeAppSwitch::Update with zero deadlocks" do
    result = race_confirmed_company_downgrade_against do
      EmployeeAppSwitch::Update.new(
        company: Company.find(@company.id),
        actor: User.find(@org_admin.id),
        changes: { EmployeeAppSwitch::MASTER => true },
        reason: "Concurrent employee app enable",
        session_claims: fresh_claims_for(@org_admin)
      ).call
      :enabled
    rescue PlatformEntitlements::ModuleNotEntitled => error
      [ :not_entitled, error.switch_key ]
    end

    expect(result).to eq([ :not_entitled, EmployeeAppSwitch::MASTER ])
  end

  it "detects drift (409 downgrade_confirmation_stale) when ClientOperatingProfiles::UpdateService commits before a waiting company downgrade" do
    TenantScope.with_company(@company.id) do
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(@company, effective_on: PayrollBusinessClock.today - 20)
          .merge(version: 1, client_portal_enabled: false, employee_portal_enabled: false)
      )
    end

    stale_confirm = {
      "organization_switch_ids" => [],
      "company_switch_ids" => [],
      "employee_app_activation_ids" => [],
      "client_portal_profile_ids" => []
    }

    holding = Queue.new
    release = Queue.new
    downgrader_started = Queue.new

    writer = company_worker(@company.id) do
      ApplicationRecord.transaction do
        result = ClientOperatingProfiles::UpdateService.new(
          company: Company.find(@company.id),
          actor: User.find(@org_admin.id),
          effective_on: @start.iso8601,
          changes: { "client_portal_enabled" => true },
          reason: "Enable portal ahead of downgrade",
          lock_version: 0
        ).call
        holding << backend_pid
        pop(release)
        result
      end
    end

    holder_pid = pop(holding)

    downgrader = system_worker do
      downgrader_started << backend_pid
      begin
        updater_for.update_company!(
          company: Company.find(@company.id),
          params: {
            plan_key: "base",
            enforcement_mode: "enforced",
            reason: "Stale company downgrade",
            confirm_downgrade: stale_confirm
          }
        )
        :downgraded
      rescue PlatformEntitlements::Updater::Conflict => error
        [ :conflict, error.code, error.conflicts.dig(:confirmation_payload, :client_portal_profile_ids) ]
      end
    end

    wait_until_blocked(pop(downgrader_started), holder_pid)
    release << true

    new_profile = outcome(writer)
    expect(new_profile.client_portal_enabled).to be(true)
    expect(outcome(downgrader)).to eq([ :conflict, "downgrade_confirmation_stale", [ new_profile.id ] ])

    TenantScope.with_company(@company.id) do
      expect(PlatformEntitlements.for_company(Company.find(@company.id)).plan_key).to eq("portals_hr")
    end
  ensure
    release << true if defined?(release) && release
  end

  it "never deadlocks (40P01) when ModuleSwitch.with_open_or_skip on payroll.remittance_estimates writes a company-FK AuditLog concurrently with a company downgrade or upgrade" do
    remittance_switch = nil
    hr_switch = nil
    TenantScope.with_company(@company.id) do
      remittance_switch = CompanyModuleSwitch.create!(
        company: @company,
        key: "payroll.remittance_estimates",
        turned_on_at: 1.day.ago,
        turned_on_by: @super_admin
      )
      hr_switch = CompanyModuleSwitch.create!(
        company: @company,
        key: "hr.checklists",
        turned_on_at: 1.day.ago,
        turned_on_by: @super_admin
      )
    end

    # 1. Downgrade revoking company.portals_and_hr (closes hr.checklists while payroll.remittance_estimates stays open)
    #    racing against ModuleSwitch.with_open_or_skip("payroll.remittance_estimates") + FK AuditLog insert.
    writer_holding = Queue.new
    release_writer = Queue.new
    updater_holding = Queue.new
    release_updater = Queue.new
    paused_updater = false

    allow(PlatformEntitlements::DowngradeCascade).to receive(:apply_for_company!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      unless paused_updater
        paused_updater = true
        updater_holding << backend_pid
        pop(release_updater)
      end
      result
    end

    writer = company_worker(@company.id) do
      ModuleSwitch.with_open_or_skip(Company.find(@company.id), "payroll.remittance_estimates") do |activation|
        writer_holding << backend_pid
        pop(release_writer)
        AuditLog.record!(
          user: User.find(@org_admin.id),
          organization_id: @organization.id,
          company_id: @company.id,
          action: "remittance_estimate#concurrency_probe",
          record_type: "CompanyModuleSwitch",
          record_id: activation.id,
          event_category: "payroll",
          metadata: { phase: "downgrade_race" }
        )
        :wrote_audit
      end
    end

    writer_pid = pop(writer_holding)

    downgrader = system_worker do
      updater_for.update_company!(
        company: Company.find(@company.id),
        params: {
          plan_key: "base",
          enforcement_mode: "enforced",
          reason: "Revoke portals_hr while remittance writer holds FOR SHARE",
          confirm_downgrade: {
            "organization_switch_ids" => [],
            "company_switch_ids" => [ hr_switch.id ],
            "employee_app_activation_ids" => [],
            "client_portal_profile_ids" => []
          }
        }
      )
      :downgraded
    end

    downgrader_pid = pop(updater_holding)
    release_writer << true
    wait_until_blocked(writer_pid, downgrader_pid, waiter_thread: writer)
    release_updater << true

    expect(outcome(downgrader)).to eq(:downgraded)
    expect(outcome(writer)).to eq(:wrote_audit)

    TenantScope.with_company(@company.id) do
      expect(hr_switch.reload).not_to be_open
      expect(remittance_switch.reload).to be_open
      expect(AuditLog.where(company_id: @company.id, action: "remittance_estimate#concurrency_probe").count).to eq(1)
    end

    # 2. Upgrade (base -> workforce_suite) racing against the same core remittance writer
    #    locks ZERO CompanyModuleSwitch rows and completes with zero deadlocks.
    upgrade_writer_holding = Queue.new
    release_upgrade_writer = Queue.new
    upgrade_holding = Queue.new
    release_upgrade = Queue.new
    paused_upgrade = false

    allow(PlatformEntitlements::DowngradeCascade).to receive(:apply_for_company!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      unless paused_upgrade
        paused_upgrade = true
        upgrade_holding << backend_pid
        pop(release_upgrade)
      end
      result
    end

    upgrade_writer = company_worker(@company.id) do
      ModuleSwitch.with_open_or_skip(Company.find(@company.id), "payroll.remittance_estimates") do |activation|
        upgrade_writer_holding << backend_pid
        pop(release_upgrade_writer)
        AuditLog.record!(
          user: User.find(@org_admin.id),
          organization_id: @organization.id,
          company_id: @company.id,
          action: "remittance_estimate#concurrency_probe",
          record_type: "CompanyModuleSwitch",
          record_id: activation.id,
          event_category: "payroll",
          metadata: { phase: "upgrade_race" }
        )
        :wrote_upgrade_audit
      end
    end

    upgrade_writer_pid = pop(upgrade_writer_holding)

    upgrader = system_worker do
      updater_for.update_company!(
        company: Company.find(@company.id),
        params: {
          plan_key: "workforce_suite",
          enforcement_mode: "enforced",
          reason: "Upgrade while remittance writer holds FOR SHARE"
        }
      )
      :upgraded
    end

    upgrader_pid = pop(upgrade_holding)
    release_upgrade_writer << true
    wait_until_blocked(upgrade_writer_pid, upgrader_pid, waiter_thread: upgrade_writer)
    release_upgrade << true

    expect(outcome(upgrader)).to eq(:upgraded)
    expect(outcome(upgrade_writer)).to eq(:wrote_upgrade_audit)

    TenantScope.with_company(@company.id) do
      expect(remittance_switch.reload).to be_open
      expect(PlatformEntitlements.for_company(Company.find(@company.id)).plan_key).to eq("workforce_suite")
      expect(AuditLog.where(company_id: @company.id, action: "remittance_estimate#concurrency_probe").count).to eq(2)
    end
  ensure
    release_writer << true if defined?(release_writer) && release_writer
    release_updater << true if defined?(release_updater) && release_updater
    release_upgrade_writer << true if defined?(release_upgrade_writer) && release_upgrade_writer
    release_upgrade << true if defined?(release_upgrade) && release_upgrade
  end
end
