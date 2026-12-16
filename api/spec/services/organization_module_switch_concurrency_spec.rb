# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "OrganizationModuleSwitchService concurrency and entitlement lock ordering", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:fresh_second_factor_claims) do
    {
      "sub" => @actor.clerk_id,
      "iat" => Time.current.to_i,
      "fva" => [ 0, 0 ],
      "two_factor_enabled" => true
    }
  end

  before do
    @workers = []

    TenantScope.as_system(reason: "Create OrganizationModuleSwitch concurrency fixtures") do
      @token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p1-05-org-#{@token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "P1-05 Co #{@token}", payroll_environment: "live", demo: false)
      @actor = create(:user,
        organization: @organization,
        company: @company,
        role: "org_admin",
        email: "p1-05-admin-#{@token}@example.test",
        clerk_id: "p105_admin_#{@token}")
      @initial_entitlement = OrganizationEntitlement.create!(
        organization: @organization,
        effective_on: PayrollBusinessClock.today,
        version: 1,
        enforcement_mode: "enforced",
        enabled_module_keys: %w[org.firm_ops org.tax_practice],
        changed_by: @actor,
        reason: "Initial entitled baseline"
      )
    end
  end

  after do
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @organization
      TenantScope.as_system(reason: "Clean up OrganizationModuleSwitch concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            OrganizationModuleSwitch.where(organization_id: @organization.id).delete_all
            OrganizationEntitlement.where(organization_id: @organization.id).delete_all
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
            CompanyAssignment.where(user_id: @actor.id).delete_all
            User.where(id: @actor.id).delete_all
            Organization.where(id: @organization.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: @organization.id).delete_all
            Company.where(id: @company.id).delete_all
            Organization.where(id: @organization.id).delete_all
          end
        end
      end
    end
  end

  def system_worker(&block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "OrganizationModuleSwitch concurrency worker", &block)
      end
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def outcome(thread)
    Timeout.timeout(10) { thread.value }
  end

  def pg_pid
    pool.with_connection { |connection| connection.select_value("SELECT pg_backend_pid()").to_i }
  end

  def wait_until_blocked(waiter, holder)
    Timeout.timeout(10) do
      pool.with_connection do |connection|
        until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
          sleep 0.01
        end
      end
    end
  end

  it "prevents an unentitled org.firm_ops.enabled turn-on from slipping past a concurrent entitlement revocation under OrganizationLock without deadlocking" do
    holding, release, switching = Array.new(3) { Queue.new }

    entitlement_revoker = system_worker do
      ApplicationRecord.transaction do
        locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        holding << pg_pid
        pop(release)

        current = OrganizationEntitlement.current.where(organization_id: locked_org.id).lock.sole
        current.update!(superseded_at: ApplicationRecord.database_now)
        OrganizationEntitlement.create!(
          organization: locked_org,
          effective_on: PayrollBusinessClock.today,
          version: current.version + 1,
          enforcement_mode: "enforced",
          enabled_module_keys: %w[org.tax_practice],
          changed_by_id: @actor.id,
          reason: "Revoke org.firm_ops under lock"
        )
        :revoked
      end
    end

    holder_pid = pop(holding)
    switcher = system_worker do
      switching << pg_pid
      begin
        OrganizationModuleSwitchService.turn_on!(
          Organization.find(@organization.id),
          OrganizationModuleSwitch::FIRM_OPS_KEY,
          actor: User.find(@actor.id),
          expected_id: nil
        )
        :turned_on
      rescue OrganizationModuleSwitchService::ModuleNotEntitled => error
        [ :not_entitled, error.module_key ]
      end
    end

    wait_until_blocked(pop(switching), holder_pid)
    release << true

    expect(outcome(entitlement_revoker)).to eq(:revoked)
    expect(outcome(switcher)).to eq([ :not_entitled, "org.firm_ops" ])

    TenantScope.as_system(reason: "Verify no unentitled switch persisted") do
      expect(OrganizationModuleSwitch.for_organization(@organization).for_key(OrganizationModuleSwitch::FIRM_OPS_KEY).open).to be_empty
    end
  ensure
    release << true if defined?(release) && release
  end

  it "prevents an unentitled org.tax_staff_shared_login turn-on (and org flag flip) from slipping past a concurrent org.tax_practice revocation" do
    holding, release, switching = Array.new(3) { Queue.new }
    claims = fresh_second_factor_claims

    entitlement_revoker = system_worker do
      ApplicationRecord.transaction do
        locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        holding << pg_pid
        pop(release)

        current = OrganizationEntitlement.current.where(organization_id: locked_org.id).lock.sole
        current.update!(superseded_at: ApplicationRecord.database_now)
        OrganizationEntitlement.create!(
          organization: locked_org,
          effective_on: PayrollBusinessClock.today,
          version: current.version + 1,
          enforcement_mode: "enforced",
          enabled_module_keys: %w[org.firm_ops],
          changed_by_id: @actor.id,
          reason: "Revoke org.tax_practice under lock"
        )
        :revoked
      end
    end

    holder_pid = pop(holding)
    switcher = system_worker do
      switching << pg_pid
      begin
        OrganizationModuleSwitchService.turn_on!(
          Organization.find(@organization.id),
          OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
          actor: User.find(@actor.id),
          expected_id: nil,
          session_claims: claims
        )
        :turned_on
      rescue OrganizationModuleSwitchService::ModuleNotEntitled => error
        [ :not_entitled, error.module_key ]
      end
    end

    wait_until_blocked(pop(switching), holder_pid)
    release << true

    expect(outcome(entitlement_revoker)).to eq(:revoked)
    expect(outcome(switcher)).to eq([ :not_entitled, "org.tax_practice" ])

    TenantScope.as_system(reason: "Verify neither switch nor org flag flipped") do
      expect(@organization.reload.tax_staff_shared_login_enabled?).to be(false)
      expect(OrganizationModuleSwitch.for_organization(@organization)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).open).to be_empty
    end
  ensure
    release << true if defined?(release) && release
  end

  it "serializes cleanly in reverse ordering (switch turn-on holds OrganizationLock first, then concurrent entitlement write runs) and across two concurrent turn-ons" do
    holding, release, writing = Array.new(3) { Queue.new }
    paused_once = false

    allow(OrganizationModuleSwitchService).to receive(:ensure_entitled!).and_wrap_original do |original, org, key|
      result = original.call(org, key)
      if !paused_once && org.id == @organization.id && key == OrganizationModuleSwitch::FIRM_OPS_KEY
        paused_once = true
        holding << pg_pid
        pop(release)
      end
      result
    end

    switcher = system_worker do
      OrganizationModuleSwitchService.turn_on!(
        Organization.find(@organization.id),
        OrganizationModuleSwitch::FIRM_OPS_KEY,
        actor: User.find(@actor.id),
        expected_id: nil
      )
    end

    holder_pid = pop(holding)
    entitlement_writer = system_worker do
      writing << pg_pid
      ApplicationRecord.transaction do
        locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        current = OrganizationEntitlement.current.where(organization_id: locked_org.id).lock.sole
        current.update!(superseded_at: ApplicationRecord.database_now)
        OrganizationEntitlement.create!(
          organization: locked_org,
          effective_on: PayrollBusinessClock.today,
          version: current.version + 1,
          enforcement_mode: "enforced",
          enabled_module_keys: %w[org.firm_ops],
          changed_by_id: @actor.id,
          reason: "Update entitlement after switch commit"
        )
        :entitlement_updated
      end
    end

    wait_until_blocked(pop(writing), holder_pid)
    release << true

    switch_record = outcome(switcher)
    expect(switch_record).to be_open
    expect(outcome(entitlement_writer)).to eq(:entitlement_updated)

    # Fails fast with NestedUpgradeError if invoked inside a weaker FOR SHARE lock.
    TenantScope.as_system(reason: "Verify nested lock upgrade guard") do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR SHARE")
        expect do
          OrganizationModuleSwitchService.turn_off!(
            @organization,
            OrganizationModuleSwitch::FIRM_OPS_KEY,
            actor: @actor,
            expected_id: switch_record.id,
            reason: "Nested upgrade check"
          )
        end.to raise_error(OrganizationLock::NestedUpgradeError, /FOR SHARE to FOR NO KEY UPDATE/)
        raise ActiveRecord::Rollback
      end
    end

    # Two concurrent turn-ons for org.tax_staff_shared_login serialize: exactly one wins, one raises Conflict.
    claims = fresh_second_factor_claims
    barrier = Queue.new
    go = Queue.new
    racers = 2.times.map do
      system_worker do
        barrier << true
        pop(go)
        begin
          sw = OrganizationModuleSwitchService.turn_on!(
            Organization.find(@organization.id),
            OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
            actor: User.find(@actor.id),
            expected_id: nil,
            session_claims: claims
          )
          [ :ok, sw.id ]
        rescue OrganizationModuleSwitchService::Conflict
          [ :conflict, nil ]
        end
      end
    end

    2.times { pop(barrier) }
    # Re-entitle org.tax_practice before racing so both are entitled.
    TenantScope.as_system(reason: "Re-entitle org.tax_practice for race") do
      ApplicationRecord.transaction do
        locked_org = OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        current = OrganizationEntitlement.current.where(organization_id: locked_org.id).lock.sole
        current.update!(superseded_at: ApplicationRecord.database_now)
        OrganizationEntitlement.create!(
          organization: locked_org,
          effective_on: PayrollBusinessClock.today,
          version: current.version + 1,
          enforcement_mode: "enforced",
          enabled_module_keys: %w[org.firm_ops org.tax_practice],
          changed_by_id: @actor.id,
          reason: "Re-entitle for dual turn-on race"
        )
      end
    end
    2.times { go << true }

    results = racers.map { |t| outcome(t) }
    expect(results.map(&:first)).to contain_exactly(:ok, :conflict)
    TenantScope.as_system(reason: "Verify single open switch row") do
      expect(OrganizationModuleSwitch.for_organization(@organization)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).open.count).to eq(1)
      expect(@organization.reload.tax_staff_shared_login_enabled?).to be(true)
    end
  ensure
    release << true if defined?(release) && release
    2.times { go << true } if defined?(go) && go
  end
end
