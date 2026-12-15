# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Work line submissions on separate connections: a retried Log my day racing
# its first attempt, and a required-details change racing a submission. Each
# finishes with no deadlock, and a submission is judged by the rule that was
# committed when it took its locks.
RSpec.describe "Work lines concurrency", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:token) { SecureRandom.hex(4) }
  let(:email) { "wl-conc-#{token}@demo-clock.example" }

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

    TenantScope.as_system(reason: "Create work lines concurrency fixtures") do
      @organization = create(:organization, slug: "wl-conc-org-#{token}")
      @company = create(:company, organization: @organization, payroll_environment: "live", demo: true, auto_create_fit_check: false,
        subdomain_slug: "wl-conc-#{token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "wl-conc-#{token}" })
      @admin = create(:user, role: :org_admin, organization: @organization, company: @company, email: "wl-conc-admin-#{token}@example.test",
        clerk_id: "wl_conc_admin_#{token}")
      @employee = create(:employee, company: @company)
      @worker = create(:user, role: :portal_employee, organization: @organization, company: @company, email: email, clerk_id: "wl_conc_worker_#{token}")
    end
    TenantScope.with_company(@company.id) do
      @link = EmployeeAccountLink.create!(company: @company, employee: @employee, user: @worker, status: "active")
      @company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
                                                 hours_source: "manual", employee_portal_enabled: true)
      activate_employee_app!(@company, actor: @admin)
    end
    refresh_practice_choices!(@company)
    @client_id = practice_choice(@company, "client", 2).id
    assign_review_group!(@company, @employee, @admin)
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end
    ENV[DemoOutbound::ENV_KEY] = @saved_outbound

    if @company
      TenantScope.as_system(reason: "Remove work lines concurrency fixtures") do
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

  def today
    PayrollBusinessClock.today
  end

  def submit(key, lines)
    Timekeeping::WorkLines::Worker.new(link: @link, user: @worker).submit_day_log!(action_key: key, work_date: today.iso8601, lines: lines)
  end

  def no_client_line
    [ { "minutes" => 30, "description" => "Filing" } ]
  end

  # The rule row exists (off) before either side starts, so the change takes
  # its row lock against the submission's share lock. A first-ever rule races
  # a submission without one; whichever commits first decides, and anything
  # saved without details is still listed in Unassigned, which reads the rule
  # as it is now.
  def existing_rule_off!
    TenantScope.with_company(@company.id) do
      TimekeepingWorkDetailSetting.create!(company: @company, required_from: nil, task_required: false, version: 1, updated_by_user: @admin)
    end
  end

  def require_details!
    Timekeeping::WorkLines::Review.new.update_settings!(company: @company, actor: @admin, required_from: today.iso8601, task_required: false,
      expected_version: 1)
  end

  it "saves one day log when a retry races the first attempt with the same action key" do
    holding = Queue.new
    release = Queue.new
    original = Timekeeping::WorkLines.method(:resolve_lines!)
    calls = 0
    allow(Timekeeping::WorkLines).to receive(:resolve_lines!) do |**kwargs|
      resolved = original.call(**kwargs)
      if (calls += 1) == 1
        holding << pg_pid
        pop(release)
      end
      resolved
    end

    first = worker { submit("wl-same", no_client_line) }
    first_pid = pop(holding)
    retry_pid = Queue.new
    second = worker do
      retry_pid << pg_pid
      submit("wl-same", no_client_line)
    end
    wait_until_blocked(pop(retry_pid), first_pid)
    release << true

    results = [ outcome(first), outcome(second) ]
    expect(results.map(&:replayed)).to contain_exactly(false, true)
    expect(results.map { |result| result.payload.dig("work_log", "id") }.uniq.size).to eq(1)
    expect(TenantScope.with_company(@company.id) { TimekeepingWorkLog.count }).to eq(1)
  end

  it "makes a rule change wait for a submission already being checked, which saves under the earlier rule" do
    existing_rule_off!
    holding = Queue.new
    release = Queue.new
    original = Timekeeping::WorkLines.method(:resolve_lines!)
    allow(Timekeeping::WorkLines).to receive(:resolve_lines!) do |**kwargs|
      resolved = original.call(**kwargs)
      holding << pg_pid
      pop(release)
      resolved
    end

    submitter = worker { submit("wl-before-rule", no_client_line) }
    submitter_pid = pop(holding)
    changer_pid = Queue.new
    changer = worker do
      changer_pid << pg_pid
      require_details!
    end
    wait_until_blocked(pop(changer_pid), submitter_pid)
    release << true

    expect(outcome(submitter).status_code).to eq(:created)
    expect(outcome(changer).dig("rules", "required_from")).to eq(today.iso8601)
  end

  it "makes a submission wait for a rule change in progress, then judges it by the new rule" do
    existing_rule_off!
    holding = Queue.new
    release = Queue.new
    allow(AuditLog).to receive(:record!).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      if kwargs[:action] == "timekeeping_work_detail_settings_updated"
        holding << pg_pid
        pop(release)
      end
      result
    end

    changer = worker { require_details! }
    changer_pid = pop(holding)
    submitter_pid = Queue.new
    submitter = worker do
      submitter_pid << pg_pid
      submit("wl-after-rule", no_client_line)
    rescue Timekeeping::WorkLines::ValidationError => error
      error.code
    end
    wait_until_blocked(pop(submitter_pid), changer_pid)
    release << true

    expect(outcome(changer).dig("rules", "required_from")).to eq(today.iso8601)
    expect(outcome(submitter)).to eq("work_details_required")
    expect(TenantScope.with_company(@company.id) { TimekeepingWorkLog.count }).to eq(0)
  end

  # A reviewer's correction racing an export being saved: the export holds its
  # lock until it commits, the correction waits at the exported-time check and
  # then sees the export, so it can't slip through unconfirmed.
  describe "a correction racing an export" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }

    before do
      TenantScope.with_company(@company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: @company.id, employee_id: @employee.id)
        group_id = TimekeepingWorkerAssignment.active.find_by!(company_id: @company.id, clock_subject_id: subject.id).review_group_id
        TimekeepingReviewGroupReviewer.create!(company: @company, review_group_id: group_id, user: @admin, status: "active", assigned_by_user: @admin,
          assigned_at: 3.days.ago)
        activation = CompanyModuleSwitch.open.find_by!(company_id: @company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        in_at = guam.local(today.year, today.month, today.day, 0, 5)
        out_at = in_at + 2.hours
        @shift = TimekeepingShift.create!(
          company: @company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "phone",
          clocked_in_at: in_at.utc, clocked_out_at: out_at.utc, clock_in_work_date: today, clock_out_work_date: today,
          workweek_started_on: today - today.wday, timezone: "Pacific/Guam", worked_seconds: 7200
        )
      end
    end

    def correct(acknowledged)
      Timekeeping::WorkLines::Review.new.correct_shift!(
        company: @company, actor: @admin, shift_id: @shift.id.to_s, reason: "Client confirmed", action_key: "race-#{SecureRandom.hex(3)}", expected_version: 0,
        lines: [ { "minutes" => 120, "client_id" => @client_id.to_s, "category_id" => practice_choice(@company, "category", 10).id.to_s } ],
        export_acknowledged: acknowledged
      )
    rescue Timekeeping::HoursReport::Error => error
      error.code
    end

    it "makes the correction wait for the export, then asks for the confirmation" do
      holding = Queue.new
      release = Queue.new
      allow(AuditLog).to receive(:record!).and_wrap_original do |original, **kwargs|
        result = original.call(**kwargs)
        if kwargs[:action] == "timekeeping_hours_report_exported"
          holding << pg_pid
          pop(release)
        end
        result
      end

      exporter = worker do
        Timekeeping::HoursReport::Workspace.new(company: @company, actor: @admin).create_export!(kind: "detail_csv", from: today.iso8601, to: today.iso8601)
      end
      exporter_pid = pop(holding)
      corrector_pid = Queue.new
      corrector = worker do
        corrector_pid << pg_pid
        correct(false)
      end
      wait_until_blocked(pop(corrector_pid), exporter_pid)
      release << true

      expect(outcome(exporter).dig("export", "reference")).to start_with("HR-")
      expect(outcome(corrector)).to eq("export_acknowledgement_required")
      expect(TenantScope.with_company(@company.id) { TimekeepingWorkLog.where(shift_id: @shift.id).count }).to eq(0)
    end

    it "lets a correction that finished first stand, and an export saved after it is current" do
      result = worker { correct(false) }
      expect(outcome(result)).to be_a(Timekeeping::WorkLines::Review::Result)
      saved = worker { Timekeeping::HoursReport::Workspace.new(company: @company, actor: @admin).create_export!(kind: "detail_csv", from: today.iso8601, to: today.iso8601) }
      expect(outcome(saved).dig("export", "status", "stale")).to be(false)
    end
  end
end
