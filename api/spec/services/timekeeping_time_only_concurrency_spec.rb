# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.01 (#829): an identical retry that races the first submission waits on
# the grant row lock (FOR NO KEY UPDATE) and replays the first entry instead
# of hitting the action-key unique index and answering 409.
RSpec.describe "Time-only entry concurrent identical retries", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:demo_origin) { TenantSubdomainRegistry.tenant_origin("race-entry-demo") }
  let!(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Race Entry Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "race-entry-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "race-entry-demo" })
  end
  let!(:admin) { create(:user, role: :org_admin, organization: organization, company: company, email: "race.admin@race-demo.example") }
  let!(:contributor) do
    create(:user, role: :portal_employee, organization: organization, company: company, email: "race.contributor@race-demo.example")
  end
  let!(:grant) do
    TenantScope.with_company(company.id) do
      TimekeepingTimeOnlyGrant.create!(company: company, user: contributor, status: "active", grant_reason: "Race costing",
        granted_by_user: admin, granted_at: Time.current)
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "race.admin@race-demo.example,race.contributor@race-demo.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { subdomain_enabled: true }
    )
    activate_employee_app!(company, actor: admin)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::TimeOnly::SWITCH_KEY, actor: admin, expected_id: nil)
    end
  end

  # Grants and entries are append-only, so their triggers (and every foreign
  # key) are bypassed for this cleanup only.
  after do
    TenantScope.as_system(reason: "Spec: remove non-transactional time-only fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        connection.execute("SET LOCAL session_replication_role = replica")
        tables_with = lambda do |column|
          connection.select_values(<<~SQL.squish)
            SELECT c.table_name FROM information_schema.columns c
            JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
            WHERE c.table_schema = current_schema() AND c.column_name = '#{column}' AND t.table_type = 'BASE TABLE'
          SQL
        end
        tables_with.call("company_id").each do |table|
          connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id = #{Integer(company.id)}")
        end
        tables_with.call("organization_id").each do |table|
          connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{Integer(organization.id)}")
        end
        connection.execute("DELETE FROM companies WHERE id = #{Integer(company.id)}")
        connection.execute("DELETE FROM organizations WHERE id = #{Integer(organization.id)}")
      end
    end
  end

  def submit_in_thread(outcomes)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        TenantScope.with_company(company.id) do
          fresh_grant = TimekeepingTimeOnlyGrant.includes(company: :organization).find(grant.id)
          service = Timekeeping::TimeOnly.new(grant: fresh_grant, user: User.find(contributor.id), azp: demo_origin, origin: demo_origin)
          result = service.submit!(action_key: "race-1", work_date: PayrollBusinessClock.today.iso8601, minutes: 45,
            description: "Month-end close review")
          outcomes << [ result.status_code, result.payload.dig(:entry, :id) ]
        end
      ensure
        connection.execute("RESET lock_timeout")
      end
    rescue StandardError => error
      outcomes << [ :error, error.class.name, error.message ]
    end
  end

  def wait_for_lock_waiter!
    Timeout.timeout(10) do
      loop do
        waiting = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
          SELECT count(*) FROM pg_stat_activity
          WHERE datname = current_database() AND pid <> pg_backend_pid() AND wait_event_type = 'Lock'
        SQL
        break if waiting.to_i.positive?

        sleep 0.02
      end
    end
  end

  it "creates the entry once and replays it to the racing identical retry" do
    inserted = Queue.new
    release = Queue.new
    allow(Timekeeping::TimeOnly).to receive(:audit!).and_wrap_original do |original, **options|
      original.call(**options)
      # The first request holds its locks, entry inserted, until released.
      inserted << true
      release.pop
    end

    outcomes = Queue.new
    threads = []
    begin
      threads << submit_in_thread(outcomes)
      Timeout.timeout(10) { inserted.pop }
      threads << submit_in_thread(outcomes)
      wait_for_lock_waiter!
      release << true
      threads.each { |thread| thread.join(15) }
    ensure
      release << true
      threads.each { |thread| thread.join(5) || thread.kill }
    end

    results = Array.new(outcomes.size) { outcomes.pop }
    expect(results.map(&:first)).to match_array(%i[created ok]), results.inspect
    expect(results.map(&:last).uniq.size).to eq(1)
    TenantScope.with_company(company.id) do
      expect(TimekeepingTimeOnlyEntry.where(grant_id: grant.id).pluck(:id).map(&:to_s)).to eq([ results.first.last ])
    end
  end
end
