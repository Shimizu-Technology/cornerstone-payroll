# frozen_string_literal: true

require "rails_helper"
require "timeout"

# A refresh from Tax and a worker clocking in under one of the choices it is
# changing, on separate connections, each holding its locks while the other
# arrives. Both orders must finish with no deadlock, and the revision recorded
# with the work must match the names recorded with it.
RSpec.describe "Practice choices refresh against a clock-in", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:token) { SecureRandom.hex(4) }
  let(:email) { "pc-conc-#{token}@demo-clock.example" }

  before do
    @workers = []
    # Whatever the factories create beyond these, the cleanup removes too.
    @existing_company_ids = Company.pluck(:id)
    @existing_organization_ids = Organization.pluck(:id)
    @saved_outbound = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = email
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)

    TenantScope.as_system(reason: "Create practice choices concurrency fixtures") do
      @organization = create(:organization, slug: "pc-conc-org-#{token}")
      @company = create(:company, organization: @organization, payroll_environment: "live", demo: true, auto_create_fit_check: false,
        subdomain_slug: "pc-conc-#{token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pc-conc-#{token}" })
      @admin = create(:user, role: :org_admin, organization: @organization, company: @company, email: "pc-conc-admin-#{token}@example.test",
        clerk_id: "pc_conc_admin_#{token}")
      @employee = create(:employee, company: @company)
      @worker = create(:user, role: :portal_employee, organization: @organization, company: @company, email: email, clerk_id: "pc_conc_worker_#{token}")
    end
    TenantScope.with_company(@company.id) do
      @link = EmployeeAccountLink.create!(company: @company, employee: @employee, user: @worker, status: "active")
      @company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
                                                 hours_source: "manual", employee_portal_enabled: true)
      activate_employee_app!(@company, actor: @admin)
    end
    refresh_practice_choices!(@company)
    @client_id = practice_choice(@company, "client", 2).id
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end
    ENV[DemoOutbound::ENV_KEY] = @saved_outbound

    if @company
      TenantScope.as_system(reason: "Remove practice choices concurrency fixtures") do
        pool.with_connection do |connection|
          company_ids = Company.where.not(id: @existing_company_ids).pluck(:id).presence || [ 0 ]
          organization_ids = Organization.where.not(id: @existing_organization_ids).pluck(:id).presence || [ 0 ]
          connection.transaction do
            # Evidence tables are append-only and keyed to each other; the fixtures' own rows go in one sweep.
            connection.execute("SET LOCAL session_replication_role = replica")
            tables = connection.select_values(<<~SQL)
              SELECT c.table_name FROM information_schema.columns c
              JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name AND t.table_type = 'BASE TABLE'
              WHERE c.table_schema = current_schema() AND c.column_name = 'company_id' AND c.table_name <> 'companies'
            SQL
            tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id IN (#{company_ids.join(',')})") }
            connection.execute("DELETE FROM audit_logs WHERE organization_id IN (#{organization_ids.join(',')}) OR company_id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM client_profitability_settings WHERE organization_id IN (#{organization_ids.join(',')})")
            connection.execute("DELETE FROM users WHERE organization_id IN (#{organization_ids.join(',')}) OR company_id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM companies WHERE id IN (#{company_ids.join(',')})")
            connection.execute("DELETE FROM organizations WHERE id IN (#{organization_ids.join(',')})")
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
        sleep 0.01 until connection.select_value("SELECT #{Integer(holder)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
      end
    end
  end

  def renamed_feed
    work_choices_feed(revision: "rev-2").tap { |feed| feed["clients"][1]["name"] = "Alpha Renamed" }
  end

  def clock_in(key)
    Timekeeping::PhoneClock.new(context: @link, actor: @worker, link: @link)
      .clock_in!(action_key: key, practice_choice: { "client_id" => @client_id })
  end

  def refresh
    Timekeeping::PracticeChoices::Sync.new(company: @company, client: feed_client(renamed_feed)).call
  end

  def attribution
    TenantScope.with_company(@company.id) { TimekeepingWorkAttribution.sole }
  end

  it "makes a clock-in that arrives mid-refresh wait for it, then records the new revision with the new name" do
    holding_refresh = Queue.new
    release_refresh = Queue.new
    allow_any_instance_of(Timekeeping::PracticeChoices::Sync).to receive(:upsert_all!).and_wrap_original do |original, *args|
      holding_refresh << pg_pid
      pop(release_refresh)
      original.call(*args)
    end

    refresher = worker { refresh }
    refresher_pid = pop(holding_refresh)

    clocking_pid = Queue.new
    clocker = worker do
      clocking_pid << pg_pid
      clock_in("conc-1")
    end
    wait_until_blocked(pop(clocking_pid), refresher_pid)

    release_refresh << true
    expect(outcome(refresher).changed).to be(true)
    expect(outcome(clocker).payload.dig("shift", "practice_choice")).to include("client_name" => "Alpha Renamed", "catalog_revision" => "rev-2")
    expect(attribution).to have_attributes(client_name_snapshot: "Alpha Renamed", catalog_revision: "rev-2")
  end

  it "makes a refresh that arrives mid-clock-in wait for it, so the work keeps the revision and name it was checked against" do
    holding_clock_in = Queue.new
    release_clock_in = Queue.new
    original = Timekeeping::PracticeChoices.method(:validate_selection!)
    allow(Timekeeping::PracticeChoices).to receive(:validate_selection!) do |**kwargs|
      selection = original.call(**kwargs)
      holding_clock_in << pg_pid
      pop(release_clock_in)
      selection
    end

    clocker = worker { clock_in("conc-2") }
    clocker_pid = pop(holding_clock_in)

    refreshing_pid = Queue.new
    refresher = worker do
      refreshing_pid << pg_pid
      refresh
    end
    wait_until_blocked(pop(refreshing_pid), clocker_pid)

    release_clock_in << true
    expect(outcome(clocker).payload.dig("shift", "practice_choice")).to include("client_name" => "Alpha Co", "catalog_revision" => "rev-1")
    expect(outcome(refresher).changed).to be(true)
    expect(attribution).to have_attributes(client_name_snapshot: "Alpha Co", catalog_revision: "rev-1")
    expect(practice_choice(@company, "client", 2)).to have_attributes(name: "Alpha Renamed", last_seen_revision: "rev-2")
  end

  it "finishes a burst of clock-ins and refreshes that change several choices in opposite orders, with no deadlock" do
    feeds = [ "rev-a", "rev-b" ].each_with_index.map do |revision, i|
      work_choices_feed(revision: revision).tap do |feed|
        feed["clients"][1]["name"] = "Alpha #{revision}"
        feed["categories"][0]["name"] = "Bookkeeping #{revision}"
        feed["tasks"][0]["name"] = "Bank reconciliation #{revision}"
        feed["tasks"].reverse! if i.odd?
        feed["categories"].reverse! if i.odd?
      end
    end
    category_id = practice_choice(@company, "category", 10).id
    task_id = practice_choice(@company, "task", 20).id

    clockers = Array.new(3) do |i|
      worker do
        Timekeeping::PhoneClock.new(context: @link, actor: @worker, link: @link)
          .clock_in!(action_key: "burst-#{i}", practice_choice: { "client_id" => @client_id, "category_id" => category_id, "task_id" => task_id })
      rescue Timekeeping::PhoneClock::ConflictError, Timekeeping::PhoneClock::ValidationError
        :refused # one shift at a time; the losers are turned away, not deadlocked
      end
    end
    refreshers = Array.new(4) do |i|
      worker { Timekeeping::PracticeChoices::Sync.new(company: @company, client: feed_client(feeds[i % 2])).call }
    end

    (clockers + refreshers).each { |thread| expect { outcome(thread) }.not_to raise_error }
    recorded = TenantScope.with_company(@company.id) { TimekeepingWorkAttribution.all.to_a }
    expect(recorded.size).to eq(1)
    revision = recorded.first.catalog_revision
    # Whichever refresh the clock-in landed between, its names are that revision's.
    expect(recorded.first.client_name_snapshot).to eq(revision == "rev-1" ? "Alpha Co" : "Alpha #{revision}")
    expect(recorded.first.task_name_snapshot).to eq(revision == "rev-1" ? "Bank reconciliation" : "Bank reconciliation #{revision}")
  end
end
