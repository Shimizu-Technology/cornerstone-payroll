# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Two real connections (p2.07): a switch date being saved while a Tax refresh
# that already fetched its months tries to save. Both take the organization
# row FOR NO KEY UPDATE, so the refresh waits, then reads the new date under
# the lock and keeps Tax rows out of the person's Payroll interval.
RSpec.describe "Native-time switch dates against an in-flight Tax refresh", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:token) { SecureRandom.hex(4) }

  before do
    @workers = []
    @existing_company_ids = Company.pluck(:id)
    @existing_organization_ids = Organization.pluck(:id)
    TenantScope.as_system(reason: "Create switch date concurrency fixtures") do
      @organization = create(:organization, slug: "p207-conc-org-#{token}")
      @company = demo_company_for(@organization, "p207-conc-#{token}")
      @admin = create(:user, role: :org_admin, organization: @organization, company: @company, email: "p207-conc-#{token}@example.test",
        clerk_id: "p207_conc_#{token}")
      WorkHourStaffLink.create!(organization: @organization, tax_user_id: 12, disposition: "no_payroll")
    end
    refresh_practice_choices!(@company)
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    TenantScope.as_system(reason: "Remove switch date concurrency fixtures") do
      pool.with_connection do |connection|
        company_ids = Company.where.not(id: @existing_company_ids).pluck(:id).presence || [ 0 ]
        organization_ids = Organization.where.not(id: @existing_organization_ids).pluck(:id).presence || [ 0 ]
        connection.transaction do
          # Switch dates and other evidence are retained by triggers; the fixtures' own rows go in one sweep.
          connection.execute("SET LOCAL session_replication_role = replica")
          tables = connection.select_values(<<~SQL)
            SELECT c.table_name FROM information_schema.columns c
            JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name AND t.table_type = 'BASE TABLE'
            WHERE c.table_schema = current_schema() AND c.column_name = 'company_id' AND c.table_name <> 'companies'
          SQL
          tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id IN (#{company_ids.join(',')})") }
          %w[work_hour_rows work_hour_imports work_hour_staff_links audit_logs client_profitability_settings].each do |table|
            connection.execute("DELETE FROM #{table} WHERE organization_id IN (#{organization_ids.join(',')})")
          end
          connection.execute("DELETE FROM users WHERE organization_id IN (#{organization_ids.join(',')}) OR company_id IN (#{company_ids.join(',')})")
          connection.execute("DELETE FROM companies WHERE id IN (#{company_ids.join(',')})")
          connection.execute("DELETE FROM organizations WHERE id IN (#{organization_ids.join(',')})")
        end
      end
    end
  end

  def worker(&block)
    thread = Thread.new do
      Thread.current.report_on_exception = false
      pool.with_connection { TenantScope.as_system(reason: "Switch date concurrency worker", &block) }
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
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

  def row(tax_user_id, work_date, hours)
    { "tax_user_id" => tax_user_id, "work_date" => work_date, "client_id" => 42, "client_name" => "Synthetic", "unassigned" => false,
      "hours" => hours, "approval_state" => "approved" }
  end

  it "makes a refresh that already fetched wait for the switch date, then keep Tax rows out of the Payroll interval" do
    holding = Queue.new
    release = Queue.new
    original = AuditLog.method(:record!)
    allow(AuditLog).to receive(:record!) do |**kwargs|
      result = original.call(**kwargs)
      if kwargs[:action] == "time_authority_boundary.set"
        holding << pg_pid
        pop(release)
      end
      result
    end

    # Queued before the date is set, as a nightly or manual refresh would be.
    import = TenantScope.as_system(reason: "Reserve refresh") do
      WorkHourImport.reserve!(organization: Organization.find(@organization.id), trigger: "manual",
                              range_start: Date.new(2026, 12, 1), range_end: Date.new(2026, 12, 31))
    end
    setter = worker do
      ClientProfitability::SwitchDates.new(organization: @organization, actor: @admin)
                                      .set!(subject_kind: "tax_user", tax_user_id: 12, effective_on: "2026-12-08", reason: "Moved to Payroll clock")
    end
    setter_pid = pop(holding)

    feed = Object.new
    rows = [ row(12, "2026-12-02", 3), row(12, "2026-12-09", 6), row(13, "2026-12-09", 4) ]
    feed.define_singleton_method(:fetch) { |start_date:, end_date:| { "schema_version" => "1.0", "counts" => {}, "rows" => rows } } # rubocop:disable Lint/UnusedBlockArgument
    refresh_pid = Queue.new
    refresh = worker do
      refresh_pid << pg_pid
      TaxWorkHours::Importer.call(WorkHourImport.find(import.id), client: feed)
    end
    wait_until_blocked(pop(refresh_pid), setter_pid)

    release << true
    Timeout.timeout(10) { setter.value }
    finished = Timeout.timeout(10) { refresh.value }

    expect(finished.status).to eq("succeeded")
    stored = TenantScope.as_system(reason: "Read stored rows") do
      WorkHourRow.where(organization_id: @organization.id).order(:tax_user_id, :work_date).pluck(:tax_user_id, :work_date)
    end
    expect(stored).to eq([ [ 12, Date.new(2026, 12, 2) ], [ 13, Date.new(2026, 12, 9) ] ])
    expect(finished.reconciliation["held_after_switch"]).to eq([
      { "tax_user_id" => 12, "rows" => 1, "hours" => "6.0", "from" => "2026-12-09", "through" => "2026-12-09" }
    ])
  end
end
