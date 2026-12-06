# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p1.11 (Review NIT 6): a pay-calculation firm default save takes
# Organization FOR NO KEY UPDATE -> inheriting Companies FOR SHARE ->
# affected PayPeriods FOR SHARE. Payroll commit, corrective paychecks,
# exact-line corrections and demo seeding take Organization FOR SHARE first,
# so on real connections each pair queues instead of deadlocking, nothing
# raises OrganizationLock::NestedUpgradeError or OutOfOrderLockError, and a
# save that waited behind a commit refuses to reach the committed period.
# Fixtures follow organization_lock_concurrency_spec.rb.
RSpec.describe "Firm default saves against concurrent payroll writers", :postgres_concurrency, :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @verification_tables = ensure_verified_test_tax_years(2026)
    @workers = []

    TenantScope.as_system(reason: "Create firm default concurrency fixtures") do
      @token = SecureRandom.hex(4)
      @organization = create(:organization, slug: "p1-11-org-#{@token}", client_limit: 5)
      @demo_company = create(:company,
        organization: @organization,
        name: "P1-11 Demo Co #{@token}",
        payroll_environment: "live",
        demo: true,
        auto_create_fit_check: false,
        subdomain_slug: "p111-demo-#{@token}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "p111-demo-#{@token}" })
      @live_company = create(:company,
        organization: @organization,
        name: "P1-11 Live Co #{@token}",
        payroll_environment: "live",
        demo: false,
        auto_create_fit_check: false)
      @actor = create(:user,
        company: @live_company,
        organization: @organization,
        role: "org_admin",
        email: "p1-11-admin-#{@token}@example.test",
        clerk_id: "p111_admin_#{@token}")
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

      TenantScope.as_system(reason: "Remove firm default concurrency fixtures") do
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
            ClientOperatingProfile.where(company_id: company_ids).delete_all
            OrganizationConfigDefault.where(organization_id: org_ids).delete_all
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
        TenantScope.as_system(reason: "Firm default concurrency worker", &block)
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
    original_item.mark_delivered!(
      user: @actor, delivered_on: database_guam_today, delivery_method: "hand_delivery",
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
  # Both companies inherit every firm default from 2026 on.
  def inherit_firm_defaults!(company)
    TenantScope.with_company(company.id) do
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2025, 1, 1))
      ClientOperatingProfile.create!(base.merge(version: 1, ends_on: Date.new(2025, 12, 31)))
      ClientOperatingProfile.create!(base.merge(version: 2, effective_on: Date.new(2026, 1, 1), legacy_pinned: false))
    end
  end

  def business_today!(date)
    allow(PayrollBusinessClock).to receive(:today).and_return(date)
  end

  def save_firm_default(effective_on, tips)
    OrganizationConfigDefaults::UpdateService.new(
      organization: Organization.find(@organization.id), actor: User.find(@actor.id), effective_on: effective_on.iso8601,
      options: { "tips.default" => tips }, reason: "Concurrency spec firm tip default",
      expected_version: OrganizationConfigDefault.where(organization_id: @organization.id).maximum(:version)
    ).call
  rescue OrganizationConfigDefaults::UpdateService::Blocked => error
    error
  end

  # A firm default save that pauses inside its transaction, holding every lock.
  def held_save(effective_on, tips, holding, release)
    paused = false
    allow_any_instance_of(OrganizationConfigDefaults::UpdateService).to receive(:write!).and_wrap_original do |original, *args|
      unless paused
        paused = true
        holding << pg_pid
        pop(release)
      end
      original.call(*args)
    end
    system_worker { save_firm_default(effective_on, tips) }
  end

  # The payroll writer pauses right after its outermost lock chain
  # (Organization FOR SHARE -> Company -> open switches).
  def pause_first_payroll_lock_chain(holding, release)
    paused = false
    allow(ModuleSwitch).to receive(:with_open_locks).and_wrap_original do |original, *args, **options, &block|
      original.call(*args, **options) do |locks|
        unless paused
          paused = true
          holding << pg_pid
          pop(release)
        end
        block.call(locks)
      end
    end
  end

  def expect_saved(outcome, effective_on)
    expect(outcome).to be_a(OrganizationConfigDefault)
    expect(outcome).to have_attributes(effective_on: effective_on, superseded_at: nil)
  end

  it "queues PayPeriodLifecycleService#commit! and a firm default save in both orders, refusing the save behind a commit" do
    business_today!(Date.new(2026, 7, 8))
    inherit_firm_defaults!(@live_company)
    first = second = nil
    TenantScope.with_company(@live_company.id) do
      first, = build_calculated_period(company: @live_company, department: @department, status: "approved",
        start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 14), pay_date: Date.new(2026, 7, 19))
      second, = build_calculated_period(company: @live_company, department: @department, status: "approved",
        start_date: Date.new(2026, 7, 15), end_date: Date.new(2026, 7, 28), pay_date: Date.new(2026, 8, 2))
      create(:pay_period, company: @live_company, start_date: Date.new(2026, 7, 29), end_date: Date.new(2026, 8, 11),
        pay_date: Date.new(2026, 8, 16))
    end

    # Commit first: the save waits on the Organization, then refuses the committed period.
    holding, release, saving = Array.new(3) { Queue.new }
    pause_first_payroll_lock_chain(holding, release)
    committer = worker { PayPeriodLifecycleService.new(pay_period: PayPeriod.find(first.id), actor: User.find(@actor.id)).commit! }
    commit_pid = pop(holding)
    saver = system_worker do
      saving << pg_pid
      save_firm_default(Date.new(2026, 7, 8), "already_paid_out")
    end
    wait_until_blocked(pop(saving), commit_pid)
    release << true
    expect(outcome(committer)).to be_committed
    refused = outcome(saver)
    expect(refused).to be_a(OrganizationConfigDefaults::UpdateService::Blocked)
    expect(refused.pay_period.id).to eq(second.id)
    expect(refused.earliest_safe_effective_on).to eq(Date.new(2026, 7, 29))

    # Save first: the commit waits for the save, which starts after its period.
    holding2, release2, committing = Array.new(3) { Queue.new }
    allow(ModuleSwitch).to receive(:with_open_locks).and_call_original
    saver2 = held_save(Date.new(2026, 7, 29), "already_paid_out", holding2, release2)
    save_pid = pop(holding2)
    committer2 = worker do
      committing << pg_pid
      PayPeriodLifecycleService.new(pay_period: PayPeriod.find(second.id), actor: User.find(@actor.id)).commit!
    end
    wait_until_blocked(pop(committing), save_pid)
    release2 << true
    expect_saved(outcome(saver2), Date.new(2026, 7, 29))
    expect(outcome(committer2)).to be_committed
  ensure
    [ release, release2 ].compact.each { |queue| queue << true }
  end

  it "queues IssueCorrectivePaycheckService#issue! and a firm default save in both orders" do
    business_today!(Date.new(2026, 8, 10))
    inherit_firm_defaults!(@live_company)
    period = employee = nil
    TenantScope.with_company(@live_company.id) do
      period, employee, = build_calculated_period(company: @live_company, department: @department, status: "approved",
        start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 14), pay_date: Date.new(2026, 8, 19))
      PayPeriodLifecycleService.new(pay_period: period, actor: @actor).commit!
    end
    issue = lambda do |hours, pay_date|
      IssueCorrectivePaycheckService.issue!(original_pay_period: PayPeriod.find(period.id), employee: Employee.find(employee.id),
        corrected_inputs: { hours_worked: hours }, pay_date: pay_date, reason: "Add missed regular hours", actor: User.find(@actor.id))
    end

    holding, release, saving = Array.new(3) { Queue.new }
    pause_first_payroll_lock_chain(holding, release)
    corrector = worker { issue.call(42, Date.new(2026, 8, 25)) }
    corrector_pid = pop(holding)
    saver = system_worker do
      saving << pg_pid
      save_firm_default(Date.new(2026, 8, 10), "already_paid_out")
    end
    wait_until_blocked(pop(saving), corrector_pid)
    release << true
    supplemental, = outcome(corrector)
    expect(supplemental).to be_committed
    refused = outcome(saver)
    expect(refused).to be_a(OrganizationConfigDefaults::UpdateService::Blocked)
    expect(refused.company.id).to eq(@live_company.id)

    holding2, release2, issuing = Array.new(3) { Queue.new }
    allow(ModuleSwitch).to receive(:with_open_locks).and_call_original
    safe_date = refused.earliest_safe_effective_on
    saver2 = held_save(safe_date, "already_paid_out", holding2, release2)
    save_pid = pop(holding2)
    corrector2 = worker do
      issuing << pg_pid
      issue.call(44, Date.new(2026, 8, 26))
    end
    wait_until_blocked(pop(issuing), save_pid)
    release2 << true
    expect_saved(outcome(saver2), safe_date)
    second_supplemental, = outcome(corrector2)
    expect(second_supplemental).to be_committed
  ensure
    [ release, release2 ].compact.each { |queue| queue << true }
  end

  it "queues TimeTracking::ExactLineCorrectionService#confirm! (and its replay) and a firm default save in both orders" do
    inherit_firm_defaults!(@live_company)
    fixture = preview = nil
    TenantScope.with_company(@live_company.id) do
      fixture = build_exact_line_correction_fixture(company: @live_company, department: @department, batch_suffix: @token)
    end
    allow_any_instance_of(TimeTracking::Client).to receive(:payroll_batch) do |_client, batch_id:|
      batch_id == fixture[:next_import].external_batch_id ? fixture[:next_import].raw_payload : fixture[:original_import].raw_payload
    end
    allow_any_instance_of(TimeTrackingCorrectionReceipt).to receive(:dispatch!).and_return(true)
    service = lambda do
      TimeTracking::ExactLineCorrectionService.new(import: TimeTrackingImport.find(fixture[:next_import].id),
        actor: User.find(@actor.id), source_user_id: "42", source_time_entry_id: "101", line_key: "7:2500")
    end
    TenantScope.with_company(@live_company.id) { preview = service.call.preview }
    confirm = lambda do
      service.call.confirm!(preview_token: preview.fetch(:preview_token), reason: "Confirmed exact negative accounting adjustment",
        acknowledge_accounting_only: true)
    end
    # The original payment's delivery proof is dated by the database clock,
    # so this race keeps the real business date (after the fixture's periods).
    today = PayrollBusinessClock.today

    holding, release, saving = Array.new(3) { Queue.new }
    pause_first_payroll_lock_chain(holding, release)
    confirmer = worker { confirm.call }
    confirm_pid = pop(holding)
    saver = system_worker do
      saving << pg_pid
      save_firm_default(today, "already_paid_out")
    end
    wait_until_blocked(pop(saving), confirm_pid)
    release << true
    disposition = outcome(confirmer)
    expect(disposition).to be_persisted
    expect_saved(outcome(saver), today)

    holding2, release2, replaying = Array.new(3) { Queue.new }
    allow(ModuleSwitch).to receive(:with_open_locks).and_call_original
    saver2 = held_save(today + 14, "paid_in_check", holding2, release2)
    save_pid = pop(holding2)
    replayer = worker do
      replaying << pg_pid
      confirm.call
    end
    wait_until_blocked(pop(replaying), save_pid)
    release2 << true
    expect_saved(outcome(saver2), today + 14)
    expect(outcome(replayer).id).to eq(disposition.id)
  ensure
    [ release, release2 ].compact.each { |queue| queue << true }
  end

  it "queues DemoCompany::Seed#run_and_commit! and a firm default save in both orders, letting a draft take the new default" do
    business_today!(Date.new(2026, 6, 3))
    inherit_firm_defaults!(@demo_company)
    employee = first = second = nil
    TenantScope.with_company(@demo_company.id) do
      employee = create(:employee, company: @demo_company, department: @demo_department, pay_rate: 25,
        pay_frequency: "biweekly", filing_status: "single", allowances: 0)
      first = create(:pay_period, company: @demo_company, status: "draft", start_date: Date.new(2026, 6, 1),
        end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
      second = create(:pay_period, company: @demo_company, status: "draft", start_date: Date.new(2026, 6, 15),
        end_date: Date.new(2026, 6, 28), pay_date: Date.new(2026, 7, 3))
    end
    person = { type: "hourly", hours: 40, delivery: "paper_check", overtime: [ 0 ], tips: [ 0 ] }
    seed = lambda do |period, index|
      DemoCompany::Seed.new(organization: Organization.find(@organization.id), actor: User.find(@actor.id))
        .send(:run_and_commit!, PayPeriod.find(period.id), [ [ person, Employee.find(employee.id) ] ], { index: index })
    end

    # Save first, over an open draft: the seed waits, then commits with the new default.
    holding, release, seeding = Array.new(3) { Queue.new }
    saver = held_save(Date.new(2026, 6, 3), "already_paid_out", holding, release)
    save_pid = pop(holding)
    seeder = worker(company_id: @demo_company.id) do
      seeding << pg_pid
      seed.call(first, 0)
    end
    wait_until_blocked(pop(seeding), save_pid)
    release << true
    expect_saved(outcome(saver), Date.new(2026, 6, 3))
    expect(outcome(seeder)).to be(true)
    TenantScope.with_company(@demo_company.id) do
      expect(first.reload).to be_committed
      expect(CompanyFeatures.for(@demo_company, on: first.end_date).tips_default).to eq("already_paid_out")
    end

    # Seed first: the save waits, then refuses the period the seed committed.
    holding2, release2, saving = Array.new(3) { Queue.new }
    allow_any_instance_of(OrganizationConfigDefaults::UpdateService).to receive(:write!).and_call_original
    pause_first_payroll_lock_chain(holding2, release2)
    seeder2 = worker(company_id: @demo_company.id) { seed.call(second, 1) }
    seed_pid = pop(holding2)
    saver2 = system_worker do
      saving << pg_pid
      save_firm_default(Date.new(2026, 6, 15), "paid_in_check")
    end
    wait_until_blocked(pop(saving), seed_pid)
    release2 << true
    expect(outcome(seeder2)).to be(true)
    refused = outcome(saver2)
    expect(refused).to be_a(OrganizationConfigDefaults::UpdateService::Blocked)
    expect(refused).to have_attributes(earliest_safe_effective_on: Date.new(2026, 6, 29))
    expect(refused.company.id).to eq(@demo_company.id)
  ensure
    [ release, release2 ].compact.each { |queue| queue << true }
  end
end
