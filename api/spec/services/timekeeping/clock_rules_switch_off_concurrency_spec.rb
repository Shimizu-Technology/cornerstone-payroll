# frozen_string_literal: true

require "rails_helper"
require "timeout"

# AP-1: a real company's clock rules write holds its open
# timekeeping.clock_rules activation FOR SHARE (Timekeeping::ClockRules.hold_opt_in!)
# until the write commits. A switch-off on another connection waits for that
# write, and a write that starts after the switch-off committed is refused.
RSpec.describe "Clock rules switch-off against a write in flight", :postgres_concurrency do
  self.use_transactional_tests = false

  let!(:token) { SecureRandom.hex(4) }
  let!(:organization) { create(:organization, slug: "ap1-lock-org-#{token}", client_limit: 5) }
  let!(:company) do
    create(:company, organization: organization, name: "AP1 Lock Co #{token}", payroll_environment: "live",
      subdomain_slug: "ap1-lock-#{token}")
  end
  let!(:admin) do
    create(:user, role: :org_admin, company: company, organization: organization, email: "ap1-lock-admin-#{token}@example.test",
      clerk_id: "ap1_lock_admin_#{token}")
  end
  let(:key) { ModuleSwitch::CLOCK_RULES_KEY }

  before do
    claims = { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
      )
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: admin, expected_id: nil, checks: readiness, session_claims: claims)
      ModuleSwitch.turn_on!(company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: admin, expected_id: nil)
      ModuleSwitch.turn_on!(company, key, actor: admin, expected_id: nil)
    end
  end

  after do
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.transaction do
        conn.execute("SET LOCAL lock_timeout = '5s'")
        conn.execute("SET LOCAL row_security = off")
        tables = conn.select_values(<<~SQL)
          SELECT c.table_name FROM information_schema.columns c
          JOIN information_schema.tables t ON t.table_name = c.table_name AND t.table_schema = c.table_schema
          WHERE c.table_schema = current_schema() AND c.column_name = 'company_id' AND t.table_type = 'BASE TABLE'
        SQL
        (tables + %w[users companies organizations]).uniq.each { |table| conn.execute("ALTER TABLE #{conn.quote_table_name(table)} DISABLE TRIGGER ALL") }
        tables.each { |table| conn.execute("DELETE FROM #{conn.quote_table_name(table)} WHERE company_id = #{company.id}") }
        conn.execute("DELETE FROM audit_logs WHERE organization_id = #{organization.id}")
        conn.execute("DELETE FROM users WHERE id = #{admin.id}")
        conn.execute("DELETE FROM companies WHERE id = #{company.id}")
        conn.execute("DELETE FROM organizations WHERE id = #{organization.id}")
        (tables + %w[users companies organizations]).uniq.each { |table| conn.execute("ALTER TABLE #{conn.quote_table_name(table)} ENABLE TRIGGER ALL") }
      end
    end
  end

  def wait_for_lock_wait(pid)
    200.times do
      waiting = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = ?", pid ])
      )
      return if waiting

      sleep 0.02
    end
    raise "backend #{pid} never waited on the clock rules switch"
  end

  def turn_off_thread(pid_queue)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        pid_queue << conn.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id) do
          ModuleSwitch.turn_off!(company, key, actor: User.find(admin.id), expected_id: ModuleSwitch.open_activation_id(company, key),
            reason: "Switch-off race")
        end
        { finished_at: Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      end
    rescue StandardError => error
      { error: error }
    end
  end

  it "makes the switch-off wait for a write that holds the open clock rules switch, then refuses later writes" do
    held = Queue.new
    release = Queue.new
    committed_at = nil
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          ActiveRecord::Base.transaction do
            locked = Timekeeping::TimeOnly.lock_company!(Company.find(company.id))
            ModuleSwitch.with_open!(locked, Timekeeping::PhoneClock::SWITCH_KEY) do
              Timekeeping::ClockRules.hold_opt_in!(locked)
              held << true
              Timeout.timeout(15) { release.pop }
            end
          end
          committed_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
    Timeout.timeout(10) { held.pop }

    pid_queue = Queue.new
    turn_off = turn_off_thread(pid_queue)
    # The switch-off is blocked on the writer's FOR SHARE hold, not finished.
    wait_for_lock_wait(Timeout.timeout(10) { pid_queue.pop })
    expect(turn_off).to be_alive
    expect(ModuleSwitch.on?(company, key)).to be(true)

    release << true
    Timeout.timeout(15) { writer.join }
    outcome = Timeout.timeout(15) { turn_off.value }
    expect(outcome[:error]).to be_nil
    expect(outcome[:finished_at]).to be >= committed_at

    fresh = Company.find(company.id)
    expect(ModuleSwitch.on?(fresh, key)).to be(false)
    expect(Timekeeping::ClockRules.opted_in?(fresh)).to be(false)
    TenantScope.with_company(company.id) do
      ActiveRecord::Base.transaction do
        locked = Timekeeping::TimeOnly.lock_company!(fresh)
        expect(Timekeeping::ClockRules.hold_opt_in?(locked)).to be(false)
        expect { Timekeeping::ClockRules.hold_opt_in!(locked) }.to raise_error(ModuleSwitch::Off)
      end
    end
  ensure
    release&.push(true)
  end
end
