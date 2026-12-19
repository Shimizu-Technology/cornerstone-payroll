# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Canonical OrganizationLock ordering, nested-upgrade guard, and payroll concurrency", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:phase1_key) { ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY }

  before do
    @verification_tables = ensure_verified_test_tax_years(2026)
    @workers = []

    TenantScope.as_system(reason: "Create OrganizationLock concurrency fixtures") do
      @token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p1-03-org-#{@token}", client_limit: 5)
      @demo_company = create(:company,
        organization: @organization,
        name: "P1-03 Demo Co #{@token}",
        payroll_environment: "live",
        demo: true,
        auto_create_fit_check: false,
        subdomain_slug: "p103-demo-#{@token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p103-demo-#{@token}" })
      @live_company = create(:company,
        organization: @organization,
        name: "P1-03 Live Co #{@token}",
        payroll_environment: "live",
        demo: false,
        auto_create_fit_check: false)
      @actor = create(:user,
        company: @live_company,
        organization: @organization,
        role: "org_admin",
        email: "p1-03-admin-#{@token}@example.test",
        clerk_id: "p103_admin_#{@token}")
      @department = Department.create!(company: @live_company, name: "Operations")
      @demo_department = Department.create!(company: @demo_company, name: "Kitchen")
    end
  end

  after do
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    if @organization
      company_ids = [ @demo_company&.id, @live_company&.id ].compact
      org_ids = [ @organization.id ]
      user_ids = [ @actor&.id ].compact

      TenantScope.as_system(reason: "Remove OrganizationLock concurrency fixtures") do
        pool.with_connection do |connection|
          connection.transaction do
            pay_period_ids = PayPeriod.where(company_id: company_ids).pluck(:id)
            payroll_item_ids = PayrollItem.where(company_id: company_ids).pluck(:id)
            employee_ids = Employee.where(company_id: company_ids).pluck(:id)

            disposition_ids = TimeTrackingCorrectionDisposition.where(company_id: company_ids).pluck(:id)
            connection.execute("ALTER TABLE time_tracking_correction_receipts DISABLE TRIGGER immutable_time_tracking_correction_receipts")
            TimeTrackingCorrectionReceipt.where(time_tracking_correction_disposition_id: disposition_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_correction_receipts ENABLE TRIGGER immutable_time_tracking_correction_receipts")

            connection.execute("ALTER TABLE time_tracking_correction_dispositions DISABLE TRIGGER immutable_time_tracking_correction_dispositions")
            TimeTrackingCorrectionDisposition.where(id: disposition_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_correction_dispositions ENABLE TRIGGER immutable_time_tracking_correction_dispositions")

            connection.execute("ALTER TABLE time_tracking_entry_allocations DISABLE TRIGGER source_earning_capture_immutable")
            TimeTrackingEntryAllocation.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE time_tracking_entry_allocations ENABLE TRIGGER source_earning_capture_immutable")

            TimeTrackingImport.where(pay_period_id: pay_period_ids).delete_all
            TimeTrackingEmployeeMapping.where(company_id: company_ids).delete_all
            TimeTrackingSource.where(company_id: company_ids).delete_all

            PayrollReviewPackage.where(pay_period_id: pay_period_ids).delete_all
            PortalNotificationDelivery.where(company_id: company_ids).delete_all
            PortalNotificationEvent.where(company_id: company_ids).delete_all

            connection.execute("ALTER TABLE check_events DISABLE TRIGGER check_events_append_only")
            CheckEvent.where(payroll_item_id: payroll_item_ids).delete_all
            connection.execute("ALTER TABLE check_events ENABLE TRIGGER check_events_append_only")

            PayrollLiabilityEntry.where(company_id: company_ids).delete_all
            PayrollLiabilityPosting.where(company_id: company_ids).delete_all
            PayrollItemEarning.where(payroll_item_id: payroll_item_ids).delete_all if defined?(PayrollItemEarning)
            PayrollItemDeduction.where(payroll_item_id: payroll_item_ids).delete_all
            PayrollItemFicaBasisProof.where(company_id: company_ids).delete_all if defined?(PayrollItemFicaBasisProof)
            PayrollItem.where(id: payroll_item_ids).update_all(correction_for_payroll_item_id: nil)
            PayrollItem.where(id: payroll_item_ids).delete_all
            EmployeeYtdTotal.where(employee_id: employee_ids).delete_all
            CompanyYtdTotal.where(company_id: company_ids).delete_all
            PayPeriodCorrectionEvent.where(company_id: company_ids).delete_all

            begin
              connection.execute("ALTER TABLE payroll_run_receipts DISABLE TRIGGER payroll_run_receipts_append_only")
              PayrollRunReceipt.where(company_id: company_ids).delete_all
            ensure
              connection.execute("ALTER TABLE payroll_run_receipts ENABLE TRIGGER payroll_run_receipts_append_only")
            end

            PayPeriod.where(id: pay_period_ids).update_all(source_pay_period_id: nil, superseded_by_id: nil, corrects_pay_period_id: nil)
            PayPeriod.where(id: pay_period_ids).delete_all
            EmployeeWageRateVersion.where(employee_id: employee_ids).delete_all if defined?(EmployeeWageRateVersion)
            EmployeeWageRate.where(employee_id: employee_ids).delete_all
            EmployeeCompensationChange.where(employee_id: employee_ids).delete_all
            Employee.where(id: employee_ids).delete_all
            Department.where(company_id: company_ids).delete_all
            CompanyWorkweek.where(company_id: company_ids).delete_all

            connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
            CompanyModuleSwitch.where(company_id: company_ids).delete_all
            connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")

            with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: org_ids).delete_all }
            with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }

            CompanyAssignment.where(user_id: user_ids).delete_all
            CompanyAssignment.where(company_id: company_ids).delete_all
            User.where(id: user_ids).delete_all
            Organization.where(id: org_ids).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: org_ids).delete_all
            Company.where(id: company_ids).delete_all
            Organization.where(id: org_ids).delete_all
          end
        end
      end
    end
  ensure
    Array(@verification_tables).each(&:destroy!)
  end

  def worker(company_id: @live_company.id, &block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.with_company(company_id, &block)
      end
    end
    @workers << thread
    thread
  end

  def system_worker(&block)
    thread = Thread.new do
      pool.with_connection do
        TenantScope.as_system(reason: "OrganizationLock concurrency worker", &block)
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

  def capture_org_lock_sql
    queries = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name] == "SCHEMA"
      next unless sql.include?('"organizations"') && sql.match?(/\bFOR\s+(KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/)

      queries << sql
    end
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    [ result, queries ]
  end

  def build_calculated_period(company:, department:, start_date:, end_date:, pay_date:, status: "calculated")
    employee = create(:employee,
      company: company,
      department: department,
      pay_rate: 25,
      pay_frequency: "biweekly",
      filing_status: "single",
      allowances: 0)
    period = create(:pay_period,
      company: company,
      status: status,
      start_date: start_date,
      end_date: end_date,
      pay_date: pay_date,
      approved_at: status == "approved" ? Time.current : nil,
      approved_by_id: status == "approved" ? @actor.id : nil)
    item = create(:payroll_item,
      company: company,
      employee: employee,
      pay_period: period,
      pay_rate: 25,
      hours_worked: 40,
      overtime_hours: 0,
      holiday_hours: 0,
      pto_hours: 0)
    PayrollCalculator.for(employee, item).calculate
    item.save!
    [ period, employee, item ]
  end

  def build_exact_line_correction_fixture(company:, department:, batch_suffix:)
    employee = create(:employee,
      company: company,
      department: department,
      pay_rate: 25,
      pay_frequency: "biweekly",
      filing_status: "single",
      allowances: 0)
    create(:employee_wage_rate, employee: employee, rate: 25, label: "Regular Hours", is_primary: true)
    workweek = CompanyWorkweek.find_by(company: company) || CompanyWorkweek.create!(
      company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: "2026-01-01", confirmation_status: "confirmed", confirmed_by: @actor,
      notes: "Verified test workweek", confirmed_at: Time.current
    )
    instance_id = SecureRandom.uuid
    user_uuid = SecureRandom.uuid
    source_id = "fixture_time_#{batch_suffix.gsub(/[^a-z0-9_]/i, '_')}"
    source = create(:time_tracking_source,
      company: company, source_type: "custom",
      remote_source_identifier: source_id, expected_source_instance_id: instance_id,
      source_protocol: "shimizu_time_payroll", source_protocol_version: "1.0",
      source_capabilities: %w[finalized_batch_v2 exact_line_receipts_v2], identity_verified_at: Time.current)
    original_period = create(:pay_period, company: company, start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-30")
    next_period = create(:pay_period, company: company, start_date: "2026-10-16", end_date: "2026-10-31", pay_date: "2026-11-15")
    original_item = create(:payroll_item,
      company: company, employee: employee, pay_period: original_period,
      pay_rate: 25, hours_worked: 4, overtime_hours: 0, holiday_hours: 0, pto_hours: 0)
    PayrollCalculator.for(employee, original_item).calculate
    original_item.save!
    original_period.update!(status: "committed", committed_at: Time.current)
    employee.ytd_totals_for(2026).add_payroll_item!(original_item)
    CompanyYtdTotal.find_or_create_by!(company: company, year: 2026).add_payroll_item!(original_item)
    company.assign_check_numbers!([ original_item ])
    original_item.reload
    original_item.update!(check_printed_at: Time.current)
    original_item.mark_delivered!(expected_fingerprint: original_item.issue_fingerprint, expected_check_number: original_item.check_number, expected_net_pay: original_item.net_pay,
      user: @actor, delivered_on: original_item.pay_period.pay_date, delivery_method: "hand_delivery",
      attestation: true, evidence_reference: "Synthetic verified original delivery"
    )

    build_import = lambda do |period, hours, kind, batch_id, status:|
      raw = build_aire_batch_payload(batch_id: batch_id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601)
      raw["source"] = source_id
      raw["integration"] = {
        "protocol" => "shimizu_time_payroll", "protocol_version" => "1.0",
        "source_instance_id" => instance_id, "source_type" => source_id,
        "capabilities" => %w[finalized_batch_v2 exact_line_receipts_v2]
      }
      raw["exclusions"] = []
      row = raw["employees"].first
      row["source_user_uuid"] = user_uuid
      line = row["adjustments"].first
      line["source_user_uuid"] = user_uuid
      line["source_kind"] = kind
      line["source_time_entry_version"] = kind == "current" ? 0 : 1
      %w[total_hours regular_hours].each { |k| row[k] = hours; line[k] = hours; raw["summary"][k] = hours }
      raw["summary"]["exclusion_count"] = 0
      raw["summary"]["current_count"] = kind == "current" ? 1 : 0
      raw["summary"]["correction_count"] = kind == "correction" ? 1 : 0
      raw["issues"]["pending_approval_count"] = 0
      raw["issues"]["negative_adjustment_count"] = hours.negative? ? 1 : 0
      raw["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(raw.except("export"))
      processed = TimeTracking::BatchImportPreviewService.new(pay_period: period, source: source).send(:process, raw, workweek: workweek)
      create(:time_tracking_import,
        pay_period: period, time_tracking_source: source, status: status,
        external_batch_id: batch_id, external_batch_checksum: raw["export"]["checksum"],
        source_payload_hash: raw["export"]["checksum"], contract_version: "2.0",
        source_cutoff_at: Time.iso8601(raw["cutoff_at"]),
        raw_payload: raw, processed_payload: processed)
    end

    original_import = build_import.call(original_period, 4, "current", "ORIG-#{batch_suffix}", status: "applied")
    next_import = build_import.call(next_period, -1, "correction", "NEXT-#{batch_suffix}", status: "previewed")
    TimeTrackingEmployeeMapping.create!(company: company, time_tracking_source: source, employee: employee, source_user_id: "42", source_user_uuid: user_uuid)
    TimeTracking::EntryAllocationRecorder.new(
      time_tracking_import: original_import, payroll_item: original_item,
      source_employee: original_import.raw_payload["employees"].first
    ).call

    { original_import: original_import, next_import: next_import, original_period: original_period, employee: employee }
  end

  it "serializes ModuleSwitch.turn_on! against concurrent Organization FOR NO KEY UPDATE -> Company FOR UPDATE in both race orderings without deadlocking" do
    # Race 1: Organization entitlement writer holds Organization (FOR NO KEY UPDATE) first;
    # ModuleSwitch.turn_on! blocks on Organization (FOR SHARE) instead of taking the advisory lock first.
    holding1, release1, switching1 = Array.new(3) { Queue.new }

    entitlement_writer1 = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        holding1 << pg_pid
        pop(release1)
        Company.lock("FOR UPDATE").find(@live_company.id)
        :entitlement_saved
      end
    end

    holder1 = pop(holding1)
    switcher1 = worker(company_id: @live_company.id) do
      switching1 << pg_pid
      ModuleSwitch.turn_on!(Company.find(@live_company.id), "hr.checklists", actor: User.find(@actor.id), expected_id: nil)
    end

    wait_until_blocked(pop(switching1), holder1)
    release1 << true

    expect(outcome(entitlement_writer1)).to eq(:entitlement_saved)
    activation = outcome(switcher1)
    expect(activation).to be_open

    # Race 2: ModuleSwitch.turn_off! holds Organization (FOR SHARE) -> Company (FOR KEY SHARE) -> advisory lock;
    # concurrent Organization entitlement writer blocks cleanly on Organization (FOR NO KEY UPDATE).
    holding2, release2, writing2 = Array.new(3) { Queue.new }
    paused_once = false

    allow(CompanyModuleSwitch).to receive(:with_connection).and_wrap_original do |original, &block|
      original.call do |conn|
        res = block.call(conn)
        if !paused_once
          paused_once = true
          holding2 << pg_pid
          pop(release2)
        end
        res
      end
    end

    switcher2 = worker(company_id: @live_company.id) do
      ModuleSwitch.turn_off!(Company.find(@live_company.id), "hr.checklists", actor: User.find(@actor.id),
        expected_id: activation.id, reason: "Concurrent race check")
    end

    holder2 = pop(holding2)
    entitlement_writer2 = system_worker do
      writing2 << pg_pid
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        Company.lock("FOR UPDATE").find(@live_company.id)
        :entitlement_saved_second
      end
    end

    wait_until_blocked(pop(writing2), holder2)
    release2 << true

    expect(outcome(switcher2)).not_to be_open
    expect(outcome(entitlement_writer2)).to eq(:entitlement_saved_second)
  ensure
    release1 << true if defined?(release1) && release1
    release2 << true if defined?(release2) && release2
  end

  # The entitlement writer takes only Organization FOR NO KEY UPDATE, so each
  # wait_until_blocked can only pass if the lifecycle service holds (or waits
  # for) Organization FOR SHARE; a Company or PayPeriod conflict can't stand in.
  it "serializes PayPeriodLifecycleService#approve!, #unapprove!, and #commit! against a concurrent Organization FOR NO KEY UPDATE entitlement writer on the Organization row alone" do
    period = nil
    TenantScope.with_company(@live_company.id) do
      period, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 14), pay_date: Date.new(2026, 7, 19)
      )
    end

    # 1. approve! holds Organization FOR SHARE; the entitlement writer (FOR NO KEY UPDATE) blocks on Organization.
    holding, release, saving = Array.new(3) { Queue.new }
    paused = false
    allow_any_instance_of(PayPeriod).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if !paused && result.id == period.id
        paused = true
        holding << pg_pid
        pop(release)
      end
      result
    end

    approver = worker(company_id: @live_company.id) do
      PayPeriodLifecycleService.new(pay_period: PayPeriod.find(period.id), actor: User.find(@actor.id)).approve!
    end
    holder_pid = pop(holding)

    org_default_saver = system_worker do
      saving << pg_pid
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        :org_default_checked
      end
    end

    wait_until_blocked(pop(saving), holder_pid)
    release << true

    expect(outcome(approver).status).to eq("approved")
    expect(outcome(org_default_saver)).to eq(:org_default_checked)

    # 2. unapprove! waits for Organization FOR SHARE behind the entitlement writer's Organization FOR NO KEY UPDATE.
    holding2, release2, saving2 = Array.new(3) { Queue.new }
    org_holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        holding2 << pg_pid
        pop(release2)
        :org_default_saved
      end
    end
    org_pid = pop(holding2)

    unapprover = worker(company_id: @live_company.id) do
      saving2 << pg_pid
      PayPeriodLifecycleService.new(pay_period: PayPeriod.find(period.id), actor: User.find(@actor.id))
        .unapprove!(reason: "Verify FOR SHARE serialization on unapprove")
    end

    wait_until_blocked(pop(saving2), org_pid)
    release2 << true

    expect(outcome(org_holder)).to eq(:org_default_saved)
    expect(outcome(unapprover).status).to eq("calculated")

    # 3. Re-approve, then commit! waits for Organization FOR SHARE behind the entitlement writer.
    TenantScope.with_company(@live_company.id) do
      PayPeriodLifecycleService.new(pay_period: PayPeriod.find(period.id), actor: @actor).approve!
    end

    holding3, release3, saving3 = Array.new(3) { Queue.new }
    org_holder3 = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        holding3 << pg_pid
        pop(release3)
        :org_default_before_commit
      end
    end
    org_pid3 = pop(holding3)

    committer = worker(company_id: @live_company.id) do
      saving3 << pg_pid
      PayPeriodLifecycleService.new(pay_period: PayPeriod.find(period.id), actor: User.find(@actor.id)).commit!
    end

    wait_until_blocked(pop(saving3), org_pid3)
    release3 << true

    expect(outcome(org_holder3)).to eq(:org_default_before_commit)
    expect(outcome(committer).status).to eq("committed")
  ensure
    release << true if defined?(release) && release
    release2 << true if defined?(release2) && release2
    release3 << true if defined?(release3) && release3
  end

  it "takes Organization FOR SHARE before Company and PayPeriod in PayPeriod#with_financial_lock and AdminOverrideService.rollback_payroll!" do
    period = nil
    TenantScope.with_company(@live_company.id) do
      period, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 7, 15), end_date: Date.new(2026, 7, 28), pay_date: Date.new(2026, 8, 2)
      )
    end

    lock_sql = lambda do |&block|
      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || !sql.match?(/\bFOR\s+(KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/)

        table = sql[/FROM\s+"(organizations|companies|pay_periods)"/, 1]
        queries << [ table, sql[/\bFOR\s+(KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/] ] if table
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      queries
    end

    stop = Class.new(StandardError)
    pool.with_connection do
      TenantScope.with_company(@live_company.id) do
        financial = lock_sql.call do
          PayPeriod.find(period.id).with_financial_lock(lock: "FOR NO KEY UPDATE") { raise ActiveRecord::Rollback }
        end
        expect(financial).to eq([
          [ "organizations", "FOR SHARE" ], [ "companies", "FOR NO KEY UPDATE" ], [ "pay_periods", "FOR NO KEY UPDATE" ]
        ])

        allow(AdminOverrideService).to receive(:authorize!).and_raise(stop)
        rollback = lock_sql.call do
          expect do
            AdminOverrideService.rollback_payroll!(pay_period: PayPeriod.find(period.id), actor: User.find(@actor.id),
              verified: true, impersonated: false, reason: "Verify rollback lock order", confirmation: "unused",
              unpaid_acknowledgement: true)
          end.to raise_error(stop)
        end
        expect(rollback.first(2)).to eq([ [ "organizations", "FOR SHARE" ], [ "companies", "FOR UPDATE" ] ])
      end
    end
  end

  it "serializes PayPeriod#with_financial_lock and AdminOverrideService.rollback_payroll! against a concurrent Organization FOR NO KEY UPDATE entitlement writer on the Organization row alone" do
    period = nil
    TenantScope.with_company(@live_company.id) do
      period, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 7, 15), end_date: Date.new(2026, 7, 28), pay_date: Date.new(2026, 8, 2)
      )
    end

    # 1. with_financial_lock holds Organization FOR SHARE; the entitlement writer blocks on Organization.
    holding, release, writing = Array.new(3) { Queue.new }
    financial_writer = worker(company_id: @live_company.id) do
      PayPeriod.find(period.id).with_financial_lock do
        holding << pg_pid
        pop(release)
        :payroll_items_saved
      end
    end
    holder_pid = pop(holding)

    entitlement_writer = system_worker do
      writing << pg_pid
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        :entitlement_saved
      end
    end

    wait_until_blocked(pop(writing), holder_pid)
    release << true
    expect(outcome(financial_writer)).to eq(:payroll_items_saved)
    expect(outcome(entitlement_writer)).to eq(:entitlement_saved)

    # 2. Reverse order: the entitlement writer holds Organization FOR NO KEY UPDATE -> Company FOR UPDATE;
    # with_financial_lock waits on Organization and then completes without deadlocking.
    holding2, release2, locking2 = Array.new(3) { Queue.new }
    org_holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        Company.lock("FOR UPDATE").find(@live_company.id)
        holding2 << pg_pid
        pop(release2)
        :entitlement_saved_first
      end
    end
    org_pid = pop(holding2)

    financial_writer2 = worker(company_id: @live_company.id) do
      locking2 << pg_pid
      PayPeriod.find(period.id).with_financial_lock { :payroll_items_saved_second }
    end

    wait_until_blocked(pop(locking2), org_pid)
    release2 << true
    expect(outcome(org_holder)).to eq(:entitlement_saved_first)
    expect(outcome(financial_writer2)).to eq(:payroll_items_saved_second)

    # 3. rollback_payroll! holds Organization FOR SHARE (paused once it holds its locks, then stopped
    # so nothing is voided); the entitlement writer blocks on Organization.
    holding3, release3, writing3 = Array.new(3) { Queue.new }
    stop = Class.new(StandardError)
    allow(AdminOverrideService).to receive(:authorize!) do
      holding3 << pg_pid
      pop(release3)
      raise stop
    end

    rollback = worker(company_id: @live_company.id) do
      AdminOverrideService.rollback_payroll!(pay_period: PayPeriod.find(period.id), actor: User.find(@actor.id),
        verified: true, impersonated: false, reason: "Verify rollback serialization", confirmation: "unused",
        unpaid_acknowledgement: true)
    rescue stop
      :rollback_stopped
    end
    rollback_pid = pop(holding3)

    entitlement_writer3 = system_worker do
      writing3 << pg_pid
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        :entitlement_saved_third
      end
    end

    wait_until_blocked(pop(writing3), rollback_pid)
    release3 << true
    expect(outcome(rollback)).to eq(:rollback_stopped)
    expect(outcome(entitlement_writer3)).to eq(:entitlement_saved_third)
    TenantScope.with_company(@live_company.id) { expect(PayPeriod.find(period.id)).not_to be_voided }
  ensure
    release << true if defined?(release) && release
    release2 << true if defined?(release2) && release2
    release3 << true if defined?(release3) && release3
  end

  it "serializes IssueCorrectivePaycheckService#issue! against concurrent Organization FOR NO KEY UPDATE without deadlocking" do
    period = nil
    employee = nil
    TenantScope.with_company(@live_company.id) do
      period, employee, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 14), pay_date: Date.new(2026, 8, 19),
        status: "approved"
      )
      PayPeriodLifecycleService.new(pay_period: period, actor: @actor).commit!
    end

    holding, release, issuing = Array.new(3) { Queue.new }
    org_holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        Company.where(id: @live_company.id).order(:id).lock("FOR SHARE").load
        PayPeriod.where(id: period.id).order(:id).lock("FOR SHARE").load
        holding << pg_pid
        pop(release)
        :org_default_saved
      end
    end
    org_pid = pop(holding)

    corrector = worker(company_id: @live_company.id) do
      issuing << pg_pid
      IssueCorrectivePaycheckService.issue!(
        original_pay_period: PayPeriod.find(period.id),
        employee: Employee.find(employee.id),
        corrected_inputs: { hours_worked: 42 },
        pay_date: Date.new(2026, 8, 25),
        reason: "Add two missed regular hours",
        actor: User.find(@actor.id)
      )
    end

    wait_until_blocked(pop(issuing), org_pid)
    release << true

    expect(outcome(org_holder)).to eq(:org_default_saved)
    supplemental, corrective_item = outcome(corrector)
    expect(supplemental).to be_committed
    expect(corrective_item.gross_pay.to_d).to eq(BigDecimal("50"))
  ensure
    release << true if defined?(release) && release
  end

  it "runs TimeTracking::ExactLineCorrectionService#confirm! with nested IssueCorrectivePaycheckService under one Organization FOR SHARE lock and serializes cleanly" do
    fixture = nil
    preview = nil
    TenantScope.with_company(@live_company.id) do
      fixture = build_exact_line_correction_fixture(company: @live_company, department: @department, batch_suffix: @token)
      allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) do |_client, batch_id:|
        batch_id == fixture[:next_import].external_batch_id ? fixture[:next_import].raw_payload : fixture[:original_import].raw_payload
      end
      preview = TimeTracking::ExactLineCorrectionService.new(
        import: fixture[:next_import], actor: @actor,
        source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
      ).preview
    end

    allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) do |_client, batch_id:|
      batch_id == fixture[:next_import].external_batch_id ? fixture[:next_import].raw_payload : fixture[:original_import].raw_payload
    end
    allow_any_instance_of(TimeTrackingCorrectionReceipt).to receive(:dispatch!).and_return(true)

    holding, release, confirming = Array.new(3) { Queue.new }
    org_holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        Company.where(id: @live_company.id).order(:id).lock("FOR SHARE").load
        PayPeriod.where(id: fixture[:next_import].pay_period_id).order(:id).lock("FOR SHARE").load
        holding << pg_pid
        pop(release)
        :org_default_saved
      end
    end
    org_pid = pop(holding)

    confirm_worker = worker(company_id: @live_company.id) do
      confirming << pg_pid
      capture_org_lock_sql do
        TimeTracking::ExactLineCorrectionService.new(
          import: TimeTrackingImport.find(fixture[:next_import].id),
          actor: User.find(@actor.id),
          source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
        ).confirm!(
          preview_token: preview.fetch(:preview_token),
          reason: "Confirmed exact negative accounting adjustment",
          acknowledge_accounting_only: true
        )
      end
    end

    wait_until_blocked(pop(confirming), org_pid)
    release << true

    expect(outcome(org_holder)).to eq(:org_default_saved)
    disposition, org_sql = outcome(confirm_worker)
    expect(disposition).to be_persisted
    expect(org_sql.size).to eq(1)
    expect(org_sql.first).to include("FOR SHARE")
  ensure
    release << true if defined?(release) && release
  end

  it "runs DemoCompany::Seed#run_and_commit! through nested approve! (seed.rb:468) and commit! under one Organization FOR SHARE lock and serializes cleanly" do
    period = nil
    employee = nil
    TenantScope.with_company(@demo_company.id) do
      employee = create(:employee,
        company: @demo_company,
        department: @demo_department,
        pay_rate: 25,
        pay_frequency: "biweekly",
        filing_status: "single",
        allowances: 0)
      period = create(:pay_period,
        company: @demo_company,
        status: "draft",
        start_date: Date.new(2026, 6, 1),
        end_date: Date.new(2026, 6, 14),
        pay_date: Date.new(2026, 6, 19))
    end

    person = { type: "hourly", hours: 40, delivery: "paper_check", overtime: [ 0 ], tips: [ 0 ] }
    period_spec = { index: 0 }

    holding, release, seeding = Array.new(3) { Queue.new }
    org_holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR NO KEY UPDATE")
        Company.where(id: @demo_company.id).order(:id).lock("FOR SHARE").load
        PayPeriod.where(id: period.id).order(:id).lock("FOR SHARE").load
        holding << pg_pid
        pop(release)
        :org_default_saved
      end
    end
    org_pid = pop(holding)

    seed_worker = worker(company_id: @demo_company.id) do
      seeding << pg_pid
      capture_org_lock_sql do
        seed_service = DemoCompany::Seed.new(
          organization: Organization.find(@organization.id),
          actor: User.find(@actor.id)
        )
        seed_service.send(:run_and_commit!, PayPeriod.find(period.id), [ [ person, Employee.find(employee.id) ] ], period_spec)
      end
    end

    wait_until_blocked(pop(seeding), org_pid)
    release << true

    expect(outcome(org_holder)).to eq(:org_default_saved)
    committed, org_sql = outcome(seed_worker)
    expect(committed).to be(true)
    # Single FOR SHARE at run_and_commit! satisfies nested approve! (seed.rb:468) and commit! without redundant lock SQL.
    expect(org_sql.size).to eq(1)
    expect(org_sql.first).to include("FOR SHARE")
    TenantScope.with_company(@demo_company.id) do
      expect(period.reload).to be_committed
    end
  ensure
    release << true if defined?(release) && release
  end

  it "fails fast with NestedUpgradeError across every pay-period, financial-lock, rollback, switch, correction, and demo-seeding entry point when nested under a weaker FOR KEY SHARE lock, and succeeds under a stronger FOR UPDATE lock" do
    TenantScope.with_company(@live_company.id) do
      fixture = build_exact_line_correction_fixture(company: @live_company, department: @department, batch_suffix: "nest_#{@token}")
      allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) do |_client, batch_id:|
        batch_id == fixture[:next_import].external_batch_id ? fixture[:next_import].raw_payload : fixture[:original_import].raw_payload
      end
      preview = TimeTracking::ExactLineCorrectionService.new(
        import: fixture[:next_import], actor: @actor,
        source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
      ).preview

      calc_period, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 19),
        status: "calculated"
      )
      approved_period, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 1),
        status: "approved"
      )
      committed_period, emp_for_corr, = build_calculated_period(
        company: @live_company, department: @department,
        start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 19),
        status: "approved"
      )
      PayPeriodLifecycleService.new(pay_period: committed_period, actor: @actor).commit!

      # Every entry point fails fast when nested inside an outer FOR KEY SHARE lock.
      nested_entries = {
        "ModuleSwitch.turn_on!" => -> { ModuleSwitch.turn_on!(@live_company, "hr.checklists", actor: @actor, expected_id: nil) },
        "PayPeriodLifecycleService#approve!" => -> { PayPeriodLifecycleService.new(pay_period: calc_period, actor: @actor).approve! },
        "PayPeriodLifecycleService#unapprove!" => -> { PayPeriodLifecycleService.new(pay_period: approved_period, actor: @actor).unapprove!(reason: "Nested upgrade guard check") },
        "PayPeriodLifecycleService#commit!" => -> { PayPeriodLifecycleService.new(pay_period: approved_period, actor: @actor).commit! },
        "PayPeriod#with_financial_lock" => -> { calc_period.with_financial_lock { :never } },
        "AdminOverrideService.rollback_payroll!" => -> do
          AdminOverrideService.rollback_payroll!(pay_period: committed_period, actor: @actor, verified: true,
            impersonated: false, reason: "Nested upgrade guard check", confirmation: "unused", unpaid_acknowledgement: true)
        end,
        "IssueCorrectivePaycheckService#issue!" => -> do
          IssueCorrectivePaycheckService.issue!(
            original_pay_period: committed_period, employee: emp_for_corr,
            corrected_inputs: { hours_worked: 42 }, pay_date: Date.new(2026, 12, 25),
            reason: "Nested upgrade guard check", actor: @actor
          )
        end,
        "TimeTracking::ExactLineCorrectionService#confirm!" => -> do
          TimeTracking::ExactLineCorrectionService.new(
            import: fixture[:next_import], actor: @actor,
            source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500"
          ).confirm!(
            preview_token: preview.fetch(:preview_token),
            reason: "Nested upgrade guard check",
            acknowledge_accounting_only: true
          )
        end
      }

      nested_entries.each do |label, action|
        ApplicationRecord.transaction do
          OrganizationLock.acquire!(@organization.id, mode: "FOR KEY SHARE")
          expect { action.call }.to raise_error(OrganizationLock::NestedUpgradeError, /FOR KEY SHARE to FOR SHARE/), label
          raise ActiveRecord::Rollback
        end
      end

      # Stronger outer FOR UPDATE lock satisfies nested FOR SHARE without error or redundant org lock SQL.
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR UPDATE")
        _, nested_sql = capture_org_lock_sql do
          calc_period.with_financial_lock { :satisfied }
          PayPeriodLifecycleService.new(pay_period: calc_period, actor: @actor).approve!
          PayPeriodLifecycleService.new(pay_period: calc_period.reload, actor: @actor).unapprove!(reason: "Satisfied under outer FOR UPDATE")
          PayPeriodLifecycleService.new(pay_period: calc_period.reload, actor: @actor).approve!
          PayPeriodLifecycleService.new(pay_period: calc_period.reload, actor: @actor).commit!
        end
        expect(nested_sql).to be_empty
        expect(calc_period.reload).to be_committed
      end
    end

    # Spec NIT #7: Verify DemoCompany::Seed#run_and_commit! AND its nested calculate_period! -> approve! (seed.rb:468).
    TenantScope.with_company(@demo_company.id) do
      demo_emp = create(:employee,
        company: @demo_company, department: @demo_department,
        pay_rate: 25, pay_frequency: "biweekly", filing_status: "single", allowances: 0)
      demo_draft = create(:pay_period,
        company: @demo_company, status: "draft",
        start_date: Date.new(2026, 5, 1), end_date: Date.new(2026, 5, 14), pay_date: Date.new(2026, 5, 19))
      person = { type: "hourly", hours: 40, delivery: "paper_check", overtime: [ 0 ], tips: [ 0 ] }
      seed_service = DemoCompany::Seed.new(organization: @organization, actor: @actor)

      # run_and_commit! fails fast under outer FOR KEY SHARE.
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR KEY SHARE")
        expect do
          seed_service.send(:run_and_commit!, demo_draft, [ [ person, demo_emp ] ], { index: 0 })
        end.to raise_error(OrganizationLock::NestedUpgradeError, /FOR KEY SHARE to FOR SHARE/)
        raise ActiveRecord::Rollback
      end

      # Direct calculate_period! calling approve! at seed.rb:468 ALSO fails fast under outer FOR KEY SHARE.
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR KEY SHARE")
        expect do
          seed_service.send(:calculate_period!, demo_draft.reload, [ [ person, demo_emp ] ], { index: 0 })
        end.to raise_error(OrganizationLock::NestedUpgradeError, /FOR KEY SHARE to FOR SHARE/)
        raise ActiveRecord::Rollback
      end
    end
  end

  it "returns nil without blocking or recording a lock when OrganizationLock.acquire(skip_locked: true) encounters a locked row" do
    holding, release = Array.new(2) { Queue.new }

    holder = system_worker do
      ApplicationRecord.transaction do
        OrganizationLock.acquire!(@organization.id, mode: "FOR UPDATE")
        holding << true
        pop(release)
        :released
      end
    end

    pop(holding)
    skipped_result = nil
    held_after_skip = nil
    pool.with_connection do
      TenantScope.as_system(reason: "Verify SKIP LOCKED returns nil cleanly") do
        ApplicationRecord.transaction do
          skipped_result = OrganizationLock.acquire(@organization.id, mode: "FOR KEY SHARE", skip_locked: true)
          held_after_skip = OrganizationLock.held_mode(@organization.id)
        end
      end
    end

    release << true
    expect(outcome(holder)).to eq(:released)
    expect(skipped_result).to be_nil
    expect(held_after_skip).to be_nil
  ensure
    release << true if defined?(release) && release
  end
end
