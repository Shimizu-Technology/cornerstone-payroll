# frozen_string_literal: true

require "rails_helper"
require "timeout"

# One clock per company, from both sides, under one lock order: turning Phone
# clock on and connecting or reactivating an external time source both take
# Organization (FOR SHARE) -> Company (FOR KEY SHARE) -> the module switch
# family advisory lock for timekeeping.phone_clock, then check the other side.
# Whichever commits first wins, and the other is refused instead of racing
# into two open clocks.
RSpec.describe "Phone clock single-clock lock ordering", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:key) { ModuleSwitch::PHONE_CLOCK_KEY }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified fixture" } }
  let(:claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:source_attributes) do
    { name: "AIRE", source_type: "aire_services", base_url: "https://aire.example.com", shared_secret: "secret" }
  end

  before do
    @workers = []
    TenantScope.as_system(reason: "Create single-clock concurrency fixtures") do
      token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "single-clock-org-#{token}", client_limit: 5)
      @company = create(:company, organization: @organization, name: "Single Clock Co #{token}", payroll_environment: "live",
        demo: false, auto_create_fit_check: false)
      @actor = create(:user, company: @company, organization: @organization, role: "org_admin",
        email: "single-clock-#{token}@example.test", clerk_id: "single_clock_admin_#{token}")
    end
    # Policy settings are retained rows that can't be cleaned up here; the wording gate has its own specs.
    allow(Timekeeping::PolicySettings).to receive(:kiosk_wording_approved_for_switch_on?).and_return(true)
    # The AIRE history blocker (W-F PR 4) has its own specs; these race the single-clock lock as if PR 5 had shipped.
    allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(true)
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @company
      TenantScope.as_system(reason: "Remove single-clock concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            TimeTrackingSource.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: @organization.id).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: @company.id).delete_all }
            CompanyAssignment.where(company_id: @company.id).delete_all
            User.where(id: @actor.id).delete_all
            Organization.where(id: @organization.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: @organization.id).delete_all
            OrganizationEntitlement.where(organization_id: @organization.id).delete_all
            Company.where(id: @company.id).delete_all
            Organization.where(id: @organization.id).delete_all
          end
        end
      end
    end
  end

  def worker(&block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.with_company(@company.id, &block)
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

  def turn_on_phone_clock
    ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: nil, checks: readiness, session_claims: claims)
  end

  def connect_source
    TimeTracking::SourceConfigurationService.new(company_id: @company.id, actor: @actor).save!(source_attributes)
  end

  it "refuses a source connected while Phone clock is being turned on, and ends with one clock" do
    holding, release, source_pid = Array.new(3) { Queue.new }

    turning_on = worker do
      ModuleSwitch.with_phone_clock_family_lock(@company) do
        turn_on_phone_clock
        holding << pg_pid
        pop(release)
      end
      :turned_on
    end
    holder_pid = pop(holding)

    connecting = worker do
      source_pid << pg_pid
      connect_source
      :connected
    rescue ActiveRecord::RecordInvalid => error
      error.record.errors.full_messages
    end
    wait_until_blocked(pop(source_pid), holder_pid)

    release << true
    expect(outcome(turning_on)).to eq(:turned_on)
    expect(outcome(connecting)).to eq([ ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER ])

    TenantScope.with_company(@company.id) do
      expect(ModuleSwitch.on?(@company, key)).to be(true)
      expect(TimeTrackingSource.where(company_id: @company.id, active: true)).to be_empty
    end
  end

  it "refuses a Phone clock turn-on while a source is being connected, and ends with one clock" do
    holding, release, turn_on_pid = Array.new(3) { Queue.new }

    connecting = worker do
      ModuleSwitch.with_phone_clock_family_lock(@company) do
        connect_source
        holding << pg_pid
        pop(release)
      end
      :connected
    end
    holder_pid = pop(holding)

    turning_on = worker do
      turn_on_pid << pg_pid
      turn_on_phone_clock
      :turned_on
    rescue ModuleSwitch::Invalid => error
      error.message
    end
    wait_until_blocked(pop(turn_on_pid), holder_pid)

    release << true
    expect(outcome(connecting)).to eq(:connected)
    expect(outcome(turning_on)).to eq(ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)

    TenantScope.with_company(@company.id) do
      expect(ModuleSwitch.on?(@company, key)).to be(false)
      expect(TimeTrackingSource.where(company_id: @company.id, active: true).count).to eq(1)
    end
  end

  it "refuses reactivating a source while a Phone clock turn-on holds the lock" do
    TenantScope.with_company(@company.id) do
      @source = TimeTrackingSource.create!(source_attributes.merge(company: @company, active: false))
    end
    holding, release, source_pid = Array.new(3) { Queue.new }

    turning_on = worker do
      ModuleSwitch.with_phone_clock_family_lock(@company) do
        turn_on_phone_clock
        holding << pg_pid
        pop(release)
      end
      :turned_on
    end
    holder_pid = pop(holding)

    reactivating = worker do
      source_pid << pg_pid
      TimeTracking::SourceConfigurationService.new(company_id: @company.id, actor: @actor, source: TimeTrackingSource.find(@source.id))
        .save!(active: true)
      :reactivated
    rescue ActiveRecord::RecordInvalid => error
      error.record.errors.full_messages
    end
    wait_until_blocked(pop(source_pid), holder_pid)

    release << true
    expect(outcome(turning_on)).to eq(:turned_on)
    expect(outcome(reactivating)).to eq([ ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER ])
    TenantScope.with_company(@company.id) { expect(TimeTrackingSource.find(@source.id).active).to be(false) }
  end

  it "does not hold the lock for a source saved inactive" do
    holding, release = Array.new(2) { Queue.new }

    holder = worker do
      ModuleSwitch.with_phone_clock_family_lock(@company) do
        holding << pg_pid
        pop(release)
      end
      :released
    end
    pop(holding)

    saved = worker { TimeTracking::SourceConfigurationService.new(company_id: @company.id, actor: @actor).save!(source_attributes.merge(active: false)).persisted? }
    expect(outcome(saved)).to be(true)

    release << true
    expect(outcome(holder)).to eq(:released)
  end

  # The model itself holds the same lock around an activating save, so a direct create!/update!
  # (no SourceConfigurationService) can't slip past a concurrent turn-on either.
  describe "a source saved straight through the model" do
    def create_source_directly(active: true)
      TimeTrackingSource.create!(source_attributes.merge(company: @company, active: active))
    end

    it "is refused when it waits behind a Phone clock turn-on" do
      holding, release, source_pid = Array.new(3) { Queue.new }
      turning_on = worker do
        ModuleSwitch.with_phone_clock_family_lock(@company) do
          turn_on_phone_clock
          holding << pg_pid
          pop(release)
        end
        :turned_on
      end
      holder_pid = pop(holding)

      creating = worker do
        source_pid << pg_pid
        create_source_directly
        :created
      rescue ActiveRecord::RecordInvalid => error
        error.record.errors.full_messages
      end
      wait_until_blocked(pop(source_pid), holder_pid)

      release << true
      expect(outcome(turning_on)).to eq(:turned_on)
      expect(outcome(creating)).to eq([ ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER ])
      TenantScope.with_company(@company.id) { expect(TimeTrackingSource.where(company_id: @company.id, active: true)).to be_empty }
    end

    it "is refused on reactivation when it waits behind a Phone clock turn-on" do
      TenantScope.with_company(@company.id) { @source = create_source_directly(active: false) }
      holding, release, source_pid = Array.new(3) { Queue.new }
      turning_on = worker do
        ModuleSwitch.with_phone_clock_family_lock(@company) do
          turn_on_phone_clock
          holding << pg_pid
          pop(release)
        end
        :turned_on
      end
      holder_pid = pop(holding)

      reactivating = worker do
        source_pid << pg_pid
        TimeTrackingSource.find(@source.id).update!(active: true)
        :reactivated
      rescue ActiveRecord::RecordInvalid => error
        error.record.errors.full_messages
      end
      wait_until_blocked(pop(source_pid), holder_pid)

      release << true
      expect(outcome(turning_on)).to eq(:turned_on)
      expect(outcome(reactivating)).to eq([ ModuleSwitch::PHONE_CLOCK_SOURCE_BLOCKER ])
      TenantScope.with_company(@company.id) { expect(TimeTrackingSource.find(@source.id).active).to be(false) }
    end

    it "makes a Phone clock turn-on wait for a direct create and then refuse" do
      holding, release, turn_on_pid = Array.new(3) { Queue.new }
      creating = worker do
        TimeTrackingSource.transaction do
          create_source_directly
          holding << pg_pid
          pop(release)
        end
        :created
      end
      holder_pid = pop(holding)

      turning_on = worker do
        turn_on_pid << pg_pid
        turn_on_phone_clock
        :turned_on
      rescue ModuleSwitch::Invalid => error
        error.message
      end
      wait_until_blocked(pop(turn_on_pid), holder_pid)

      release << true
      expect(outcome(creating)).to eq(:created)
      expect(outcome(turning_on)).to eq(ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      TenantScope.with_company(@company.id) do
        expect(ModuleSwitch.on?(@company, key)).to be(false)
        expect(TimeTrackingSource.where(company_id: @company.id, active: true).count).to eq(1)
      end
    end

    it "makes a Phone clock turn-on wait for a direct reactivation and then refuse, without a deadlock" do
      TenantScope.with_company(@company.id) { @source = create_source_directly(active: false) }
      holding, release, turn_on_pid = Array.new(3) { Queue.new }
      reactivating = worker do
        TimeTrackingSource.transaction do
          TimeTrackingSource.find(@source.id).update!(active: true)
          holding << pg_pid
          pop(release)
        end
        :reactivated
      end
      holder_pid = pop(holding)

      turning_on = worker do
        turn_on_pid << pg_pid
        turn_on_phone_clock
        :turned_on
      rescue ModuleSwitch::Invalid => error
        error.message
      end
      wait_until_blocked(pop(turn_on_pid), holder_pid)

      release << true
      expect(outcome(reactivating)).to eq(:reactivated)
      expect(outcome(turning_on)).to eq(ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      TenantScope.with_company(@company.id) { expect(ModuleSwitch.on?(@company, key)).to be(false) }
    end

    it "does not take the lock for an inactive save" do
      holding, release = Array.new(2) { Queue.new }
      holder = worker do
        ModuleSwitch.with_phone_clock_family_lock(@company) do
          holding << pg_pid
          pop(release)
        end
        :released
      end
      pop(holding)

      saved = worker { create_source_directly(active: false).persisted? }
      expect(outcome(saved)).to be(true)

      release << true
      expect(outcome(holder)).to eq(:released)
    end
  end
end
