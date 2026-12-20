# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Module switch concurrency", :postgres_concurrency, :portal_notifications, :rls do
  self.use_transactional_tests = false

  let(:key) { "hr.checklists" }
  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:now) { Time.current.change(usec: 0) }

  before do
    TenantScope.as_system(reason: "Create switch concurrency fixtures") do
      @company = create(:company, name: "Switch concurrency #{SecureRandom.hex(6)}")
      @actor = create(:user, company: @company, email: "#{SecureRandom.hex(6)}@example.test")
      @recipient = create(:user, company: @company, email: "#{SecureRandom.hex(6)}@example.test")
      list_portal_recipient!(@company, user: @recipient)
      @activation = ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: nil)
    end
    @workers = []
  end

  after do
    # Signals in each example's ensure unblock paused workers before cleanup.
    @workers&.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
      # The example observes worker errors through #outcome.
    end
    next unless @company

    TenantScope.as_system(reason: "Remove switch concurrency fixtures") do
      pool.with_connection do |connection|
        connection.transaction do
          EmployeeI9Record.where(company: @company).delete_all
          task_ids = EmployeeHrTask.where(company: @company).select(:id)
          if task_ids.exists?
            connection.execute("ALTER TABLE employee_hr_task_events DISABLE TRIGGER employee_hr_task_events_append_only")
            EmployeeHrTaskEvent.where(employee_hr_task_id: task_ids).delete_all
            connection.execute("ALTER TABLE employee_hr_task_events ENABLE TRIGGER employee_hr_task_events_append_only")
            EmployeeHrTask.where(company: @company).delete_all
          end
          if EmployeeCredential.where(company: @company).exists?
            connection.execute("ALTER TABLE employee_credentials DISABLE TRIGGER employee_credentials_history_integrity")
            EmployeeCredential.where(company: @company).delete_all
            connection.execute("ALTER TABLE employee_credentials ENABLE TRIGGER employee_credentials_history_integrity")
          end
          if CompanyCredentialType.where(company: @company).exists?
            connection.execute("ALTER TABLE company_credential_types DISABLE TRIGGER company_credential_types_retention")
            CompanyCredentialType.where(company: @company).delete_all
            connection.execute("ALTER TABLE company_credential_types ENABLE TRIGGER company_credential_types_retention")
          end
          import_ids = TimeTrackingImport.where(company_id: @company.id).select(:id)
          if import_ids.exists?
            AirePayrollEntryAcknowledgement.where(time_tracking_import_id: import_ids).delete_all
          end
          if TimeTrackingEntryAllocation.where(company_id: @company.id).exists?
            connection.execute("ALTER TABLE time_tracking_entry_allocations DISABLE TRIGGER source_earning_capture_immutable")
            TimeTrackingEntryAllocation.where(company_id: @company.id).delete_all
            connection.execute("ALTER TABLE time_tracking_entry_allocations ENABLE TRIGGER source_earning_capture_immutable")
          end
          TimeTrackingLateHoursRun.where(company_id: @company.id).delete_all
          TimeTrackingImport.where(company_id: @company.id).delete_all
          PayrollItem.where(company_id: @company.id).delete_all
          AirePayrollCalendarPeriod.where(company_id: @company.id).delete_all
          PayPeriod.where(company_id: @company.id).delete_all
          TimeTrackingEmployeeMapping.where(company_id: @company.id).delete_all
          TimeTrackingSource.where(company_id: @company.id).delete_all
          CompanyWorkweek.where(company_id: @company.id).delete_all
          EmployeeStatusEvent.where(company_id: @company.id).delete_all
          emp_ids = Employee.where(company: @company).select(:id)
          if emp_ids.exists?
            EmployeeWageRateVersion.where(employee_id: emp_ids).delete_all
            EmployeeWageRate.where(employee_id: emp_ids).delete_all
            EmployeeCompensationChange.where(employee_id: emp_ids).delete_all
            EmployeeWorkProfile.where(employee_id: emp_ids).delete_all
            EmployeePayrollField.where(employee_id: emp_ids).delete_all
            Employee.where(company: @company).delete_all
          end
          CompanyHrTaskOption.where(company: @company).delete_all
          PortalNotificationEvent.where(company: @company).delete_all
          PortalNotificationRecipient.where(company: @company).delete_all
          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company: @company).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          with_audit_log_owner_escape_hatch { AuditLog.where(company: @company).delete_all }
          User.where(company: @company).delete_all
          Company.where(id: @company.id).delete_all
          Organization.where(id: @company.organization_id).delete_all
          # Tax years this file verified for itself; later files create their own.
          @verification_tables&.each(&:destroy!)
        end
      end
    end
  end

  def worker(&block)
    thread = Thread.new do
      TenantScope.as_system(reason: "Concurrent module switch worker", &block)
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

  def in_company(&block)
    TenantScope.with_company(@company.id, &block)
  end

  def turn_off
    ModuleSwitch.turn_off!(@company, key, actor: @actor, expected_id: @activation.id, reason: "Pause rollout")
  end

  def record_event(label, activation_id: @activation.id, occurred_at: now - 3.minutes)
    PortalNotifications.record!(event_type: "admin_override", company: @company, actor: @actor,
      subject: @company, metadata: { recipient_scope: "account_team" }, dedupe_key: "switch-concurrency:#{@company.id}:#{label}", occurred_at: occurred_at,
      module_switch_id: activation_id)
  end

  def dispatch(at = now)
    PortalNotifications::Dispatcher.run!(now: at, company_id: @company.id)
  end

  it "lets an authorized write commit before closing, then rejects a subsequent write" do
    writing, release, closing = Array.new(3) { Queue.new }
    writer = worker do
      ModuleSwitch.with_open!(@company, key) do |activation|
        writing << pg_pid
        pop(release)
        record_event("locked-write", activation_id: activation.id).id
      end
    end
    holder = pop(writing)
    closer = worker { closing << pg_pid; turn_off }
    wait_until_blocked(pop(closing), holder)
    release << true

    expect(outcome(closer)).not_to be_open
    in_company do
      expect(PortalNotificationEvent.find(outcome(writer)).module_switch_id).to eq(@activation.id)
      expect { ModuleSwitch.with_open!(@company, key) { raise "unexpected write" } }.to raise_error(ModuleSwitch::Off)
    end
  ensure
    release << true
  end

  it "commits a single onboarding task and audit event across concurrent job deliveries" do
    @hr_employee = in_company do
      create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
    end
    ready, release = Array.new(2) { Queue.new }
    attempts = Array.new(2) do
      thread = Thread.new do
        ready << true
        pop(release)
        SeedHrTasksJob.perform_now(@company.id, @activation.id, "employee_created", @hr_employee.id)
      end
      @workers << thread
      thread
    end
    attempts.size.times { pop(ready) }
    attempts.size.times { release << true }
    attempts.each { |thread| outcome(thread) }
    in_company do
      task = EmployeeHrTask.where(employee: @hr_employee).sole
      expect(task.module_switch_id).to eq(@activation.id)
      expect(task.events.pluck(:status)).to eq([ "open" ])
    end
  ensure
    attempts&.size.to_i.times { release << true }
  end

  it "creates one complete set of offboarding tasks when two jobs deliver the same termination" do
    event = in_company do
      @hr_employee = create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
      CompanyHrTaskOption.create!(company: @company, task_key: "property_return", items: [ "Example badge" ])
      EmployeeStatusEvent.create!(employee: @hr_employee, company: @company, actor: @actor,
        event_type: "terminated", previous_status: "active", resulting_status: "terminated",
        effective_date: PayrollBusinessClock.today, source: "operator")
    end
    locked, release, delivering = Array.new(3) { Queue.new }
    allow(HrOffboarding).to receive(:seed!).and_wrap_original do |method, *args|
      locked << pg_pid
      pop(release)
      method.call(*args)
    end

    first = worker { SeedHrTasksJob.perform_now(@company.id, @activation.id, "status_event", event.id) }
    holder = pop(locked)
    second = worker do
      delivering << pg_pid
      SeedHrTasksJob.perform_now(@company.id, @activation.id, "status_event", event.id)
    end
    wait_until_blocked(pop(delivering), holder)
    release << true
    [ first, second ].each { |delivery| outcome(delivery) }

    in_company do
      tasks = EmployeeHrTask.where(employee: @hr_employee, source_type: "status_event", source_id: event.id).index_by(&:task_key)
      expect(tasks.keys).to contain_exactly("employee_app_access", "credential_cleanup", "property_return", "personal_contact_on_file")
      expect(tasks.fetch("property_return")).to have_attributes(instructions: "• Example badge", lock_version: 0)
      expect(tasks.transform_values { |task| task.events.order(:id).pluck(:status) }).to eq(
        "employee_app_access" => %w[open done], "credential_cleanup" => %w[open done],
        "property_return" => [ "open" ], "personal_contact_on_file" => [ "open" ])
    end
  ensure
    2.times { release << true } if release
  end

  it "seeds one I-9 record and one task per kind across concurrent family deliveries" do
    family_ids = in_company do
      i9 = ModuleSwitch.turn_on!(@company, "hr.i9_dates", actor: @actor, expected_id: nil)
      report = ModuleSwitch.turn_on!(@company, "hr.new_hire_report", actor: @actor, expected_id: nil, checks: { "submitter" => "Client" })
      @hr_employee = create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
      { i9.key => i9.id, report.key => report.id }
    end
    ready, release = Array.new(2) { Queue.new }
    attempts = Array.new(2) do
      thread = Thread.new do
        ready << true
        pop(release)
        SeedHrTasksJob.perform_now(@company.id, @activation.id, "employee_created", @hr_employee.id, family_ids)
      end
      @workers << thread
      thread
    end
    attempts.size.times { pop(ready) }
    attempts.size.times { release << true }
    attempts.each { |thread| outcome(thread) }
    in_company do
      expect(EmployeeI9Record.where(employee: @hr_employee).count).to eq(1)
      tasks = EmployeeHrTask.where(employee: @hr_employee)
      expect(tasks.pluck(:task_key)).to match_array(%w[onboarding_paperwork i9_section_1 i9_section_2 csed_new_hire_report])
      expect(tasks.map { |task| task.events.pluck(:status) }).to all(eq([ "open" ]))
    end
  ensure
    attempts&.size.to_i.times { release << true }
  end

  def seed_onboarding_task
    in_company do
      @hr_employee = create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
      HrTaskWriter.seed!(employee: @hr_employee, task_key: "onboarding_paperwork", source_type: "employee_created",
        source_id: @hr_employee.id, module_switch_id: @activation.id)
    end
  end

  it "lets completion finish while switch-off waits and rejects writes after closing" do
    task = seed_onboarding_task
    locked, release, closing = Array.new(3) { Queue.new }
    allow(task).to receive(:lock!).and_wrap_original do |method|
      method.call
      locked << pg_pid
      pop(release)
    end
    writer = worker { HrTaskWriter.complete!(task: task, actor: @actor, note: "Reviewed") }
    holder = pop(locked)
    closer = worker { closing << pg_pid; turn_off }
    wait_until_blocked(pop(closing), holder)
    release << true

    expect(outcome(writer).status).to eq("done")
    expect(outcome(closer)).not_to be_open
    in_company do
      expect { HrTaskWriter.complete!(task: task, actor: @actor, note: "Late") }.to raise_error(ModuleSwitch::Off)
      expect(task.events.order(:id).pluck(:status)).to eq(%w[open done])
    end
  ensure
    release << true
  end

  it "serializes two completions and writes one completion event" do
    task = seed_onboarding_task
    locked, release, completing = Array.new(3) { Queue.new }
    allow(task).to receive(:lock!).and_wrap_original do |method|
      method.call
      locked << pg_pid
      pop(release)
    end
    first = worker { HrTaskWriter.complete!(task: task, actor: @actor, note: "First", lock_version: 0) }
    holder = pop(locked)
    second = worker do
      copy = EmployeeHrTask.find(task.id)
      completing << pg_pid
      HrTaskWriter.complete!(task: copy, actor: @actor, note: "Second", lock_version: 0)
    rescue HrTaskWriter::Conflict
      :conflict
    end
    wait_until_blocked(pop(completing), holder)
    release << true

    expect(outcome(first).status).to eq("done")
    expect(outcome(second)).to eq(:conflict)
    in_company do
      expect(task.reload).to have_attributes(note: "First", lock_version: 1)
      expect(task.events.order(:id).pluck(:status)).to eq(%w[open done])
    end
  ensure
    release << true
  end

  it "reports a conflict for the second of two concurrent staff toggles" do
    ready, release = Queue.new, Queue.new
    attempts = Array.new(2) do
      worker do
        ready << true
        pop(release)
        turn_off
        :closed
      rescue ModuleSwitch::Conflict
        :conflict
      end
    end
    2.times { pop(ready) }
    2.times { release << true }

    expect(attempts.map { |thread| outcome(thread) }).to contain_exactly(:closed, :conflict)
    in_company do
      expect(AuditLog.where(company: @company, action: "module_switch#turned_off").count).to eq(1)
    end
  ensure
    2.times { release << true }
  end

  it "waits for a company-first writer before taking the activation lock" do
    locked, write, closing = Array.new(3) { Queue.new }
    writer = worker do
      Company.transaction do
        company = Company.lock.find(@company.id)
        locked << pg_pid
        pop(write)
        ModuleSwitch.with_open!(company, key) { |activation| record_event("company-first", activation_id: activation.id).id }
      end
    end

    holder = pop(locked)
    closer = worker { closing << pg_pid; turn_off }
    wait_until_blocked(pop(closing), holder)
    write << true

    event_id = outcome(writer)
    expect(outcome(closer)).not_to be_open
    in_company do
      expect(PortalNotificationEvent.find(event_id).module_switch_id).to eq(@activation.id)
    end
  ensure
    write << true
  end

  it "allows only one already-authorized send across a fresh batch and a due retry" do
    preparing, commit, authorized, release, closing = Array.new(5) { Queue.new }
    with_portal_email do
      in_company do
        retry_event = record_event("retry", occurred_at: now - 10.minutes)
        @retry_row = retry_event.deliveries.sole
        allow(PortalNotifications::Transport).to receive(:deliver).and_raise(IOError)
        dispatch(now + 2.minutes)
        @retry_row.reload
        expect(@retry_row.attempted_payload).to be_present
        @fresh = record_event("fresh").deliveries.sole
      end

      allow_any_instance_of(PortalNotifications::Dispatcher).to receive(:reserve_module_send).and_wrap_original do |method, row|
        if row.id == @fresh.id
          reservation = method.call(row)
          preparing << pg_pid
          pop(commit)
          reservation
        else
          preparing << pg_pid
          method.call(row)
        end
      end
      allow(PortalNotifications::Transport).to receive(:deliver) do |payload, idempotency_key:|
        authorized << [ payload.fetch(:to), idempotency_key ]
        pop(release)
        { "id" => "accepted" }
      end

      first = worker { dispatch }
      first_pid = pop(preparing)
      second = worker { dispatch(now + 4.minutes) }
      second_pid = pop(preparing)
      wait_until_blocked(second_pid, first_pid)
      closer = worker { closing << pg_pid; turn_off }
      wait_until_blocked(pop(closing), first_pid)

      # The closer holds the company FK lock while waiting on these workers.
      # A toggle in another family must still be able to commit.
      other_family = worker { ModuleSwitch.turn_on!(@company, "hr.w4_summary", actor: @actor, expected_id: nil) }
      expect(outcome(other_family)).to be_open
      commit << true
      address, fresh_batch = pop(authorized)
      expect(address).to eq(@recipient.email)
      expect(fresh_batch).not_to eq(@retry_row.batch_key)
      in_company do
        expect(@fresh.reload.module_send_authorization_key).to be_present
      end

      expect(outcome(second)).to eq(0)
      expect(outcome(closer)).not_to be_open
      in_company do
        expect(@retry_row.reload).to have_attributes(status: "pending", attempts: 1, claimed_by: nil)
      end
      release << true
      expect(outcome(first)).to eq(1)
      expect(authorized).to be_empty

      in_company do
        dispatch(now + 5.minutes)
        expect(@fresh.reload).to have_attributes(status: "sent", module_send_authorization_key: nil)
        expect(@retry_row.reload).to have_attributes(status: "skipped", skip_reason: "module_switched_off")
      end
    ensure
      commit << true
      release << true
    end
  end

  it "leaves legacy notification events eligible while an activation is off" do
    with_portal_email do
      in_company do
        tagged = record_event("tagged")
        legacy = record_event("legacy", activation_id: nil)
        turn_off

        expect(dispatch).to eq(1)
        expect(tagged.deliveries.sole).to have_attributes(status: "skipped", skip_reason: "module_switched_off")
        expect(legacy.deliveries.sole).to have_attributes(status: "sent")
        expect(captured_portal_emails.size).to eq(1)
      end
    end
  end

  it "waits for the pre-send share lock and skips both the retry and another recipient after off" do
    preparing, commit, transporting, release, closing = Array.new(5) { Queue.new }
    with_portal_email do
      in_company do
        list_portal_recipient!(@company, email: "later@example.test")
        @event = record_event("two-recipients")
        # Put the second recipient after the first as determined by due time.
        @event.deliveries.where.not(user: @recipient).update_all(deliver_after: now + 1.minute)
      end
      allow_any_instance_of(PortalNotifications::Email).to receive(:payload).and_wrap_original do |method, **arguments|
        preparing << pg_pid
        pop(commit)
        method.call(**arguments)
      end
      allow(PortalNotifications::Transport).to receive(:deliver) do
        transporting << true
        pop(release)
        raise IOError
      end

      first = worker { dispatch }
      holder = pop(preparing)
      closer = worker { closing << pg_pid; turn_off }
      wait_until_blocked(pop(closing), holder)
      commit << true
      pop(transporting)
      expect(outcome(closer)).not_to be_open
      release << true
      expect(outcome(first)).to eq(0)

      in_company do
        replacement = ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: @activation.id)
        expect(replacement.id).not_to eq(@activation.id)
        expect(dispatch(now + 3.minutes)).to eq(0)
        expect(@event.deliveries.pluck(:skip_reason)).to eq(%w[module_switched_off module_switched_off])
      end
      expect(PortalNotifications::Transport).to have_received(:deliver).once
    ensure
      commit << true
      release << true
    end
  end

  it "avoids deadlock between ReminderRunner and parent switch-off when client_view has a lower id than credentials" do
    today = Date.new(2026, 12, 10)
    in_company do
      # Inverted child-id order: client_view is created BEFORE credentials (client_view.id < credentials.id).
      cred_type = EmployeeCredentials::Manager.create_type!(
        company: @company, actor: @actor, attrs: { name: "DPHSS Health Certificate", reminder_days: [ 7 ] }
      )
      @cv_switch = ModuleSwitch.turn_on!(@company, "hr.checklists.client_view", actor: @actor, expected_id: nil,
        checks: { "staff_script" => "Passed" })
      @cred_switch = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: nil)
      expect(@cv_switch.id).to be < @cred_switch.id

      @hr_employee = create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
      EmployeeCredentials::Manager.record!(
        employee: @hr_employee, actor: @actor,
        attrs: { company_credential_type_id: cred_type.id, issued_on: today - 358, expires_on: today + 7 }
      )
    end

    # Direction 1: ReminderRunner holds parent+child locks first; parent turn_off! waits cleanly without deadlock.
    locked, release, closing = Array.new(3) { Queue.new }
    paused = false
    allow(EmployeeCredentials::ReminderRunner).to receive(:notified_expired_credential_ids).and_wrap_original do |method, *args, **kwargs|
      unless paused
        paused = true
        locked << pg_pid
        pop(release)
      end
      method.call(*args, **kwargs)
    end

    runner = worker { EmployeeCredentials::ReminderRunner.run_for_company!(@company.id, today: today, now: now) }
    runner_pid = pop(locked)
    closer = worker { closing << pg_pid; turn_off }
    wait_until_blocked(pop(closing), runner_pid)
    release << true

    expect(outcome(runner)).to include(due_count: 1, notified: true)
    expect(outcome(closer)).not_to be_open
    in_company do
      expect(@cv_switch.reload).not_to be_open
      expect(@cred_switch.reload).not_to be_open
    end

    # Direction 2: Re-open in inverted order; parent turn_off! locks parent first, ReminderRunner waits on parent and skips cleanly.
    in_company do
      @activation = ModuleSwitch.turn_on!(@company, key, actor: @actor, expected_id: @activation.id)
      @cv_switch = ModuleSwitch.turn_on!(@company, "hr.checklists.client_view", actor: @actor, expected_id: @cv_switch.id,
        checks: { "staff_script" => "Passed again" })
      @cred_switch = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: @cred_switch.id)
      expect(@cv_switch.id).to be < @cred_switch.id
    end

    allow(EmployeeCredentials::ReminderRunner).to receive(:notified_expired_credential_ids).and_call_original
    closer_locked, release_closer, runner_started = Array.new(3) { Queue.new }
    allow(ModuleSwitch).to receive(:close!).and_wrap_original do |method, activation, *rest|
      if activation.id == @activation.id
        closer_locked << pg_pid
        pop(release_closer)
      end
      method.call(activation, *rest)
    end

    closer2 = worker { turn_off }
    closer2_pid = pop(closer_locked)
    runner2 = worker do
      runner_started << pg_pid
      EmployeeCredentials::ReminderRunner.run_for_company!(@company.id, today: today + 1, now: now)
    end
    wait_until_blocked(pop(runner_started), closer2_pid)
    release_closer << true

    expect(outcome(closer2)).not_to be_open
    expect(outcome(runner2)).to eq(tasks_seeded: 0, due_count: 0, notified: false)
  ensure
    release << true
    release_closer << true if defined?(release_closer) && release_closer
  end

  it "avoids deadlock when credential termination reconciliation and ReminderRunner run concurrently with a late-hours payroll import holding employee B before employee A" do
    today = PayrollBusinessClock.today
    @verification_tables = ensure_verified_test_tax_years(2026)

    setup = in_company do
      @actor.update!(role: "admin")
      source = create(:time_tracking_source, company: @company, source_type: "aire_services")
      workweek = CompanyWorkweek.create!(
        company: @company, starts_on_weekday: 0, starts_at_minutes: 0,
        timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: @actor, confirmed_at: now, effective_on: "2020-01-01", notes: "Concurrency test workweek"
      )
      period = create(:pay_period, company: @company, company_workweek: workweek,
        start_date: "2026-10-01", end_date: "2026-10-15", pay_date: "2026-10-20")
      create(:aire_payroll_calendar_period, company: @company, time_tracking_source: source, pay_period: period)

      emp_a = create(:employee, company: @company, department: nil, pay_rate: 25, employment_type: "hourly",
        hire_date: Date.new(2026, 1, 1))
      emp_b = create(:employee, company: @company, department: nil, pay_rate: 25, employment_type: "hourly",
        hire_date: Date.new(2026, 1, 1))
      expect(emp_a.id).to be < emp_b.id

      create(:employee_wage_rate, employee: emp_a, label: "Flight Hours", rate: 25, is_primary: true)
      create(:employee_wage_rate, employee: emp_b, label: "Flight Hours", rate: 25, is_primary: true)
      uuid_a = SecureRandom.uuid
      uuid_b = SecureRandom.uuid
      TimeTrackingEmployeeMapping.create!(company: @company, time_tracking_source: source,
        employee: emp_a, source_user_id: "101", source_user_uuid: uuid_a)
      TimeTrackingEmployeeMapping.create!(company: @company, time_tracking_source: source,
        employee: emp_b, source_user_id: "102", source_user_uuid: uuid_b)

      cred_type = EmployeeCredentials::Manager.create_type!(
        company: @company, actor: @actor, attrs: { name: "DPHSS Health Certificate", reminder_days: [ 30, 7, 0 ] }
      )
      cred_v1 = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: nil)
      stale_a = EmployeeCredentials::Manager.record!(
        employee: emp_a, actor: @actor,
        attrs: { company_credential_type_id: cred_type.id, issued_on: today - 200, expires_on: today + 7 }
      )
      stale_b = EmployeeCredentials::Manager.record!(
        employee: emp_b, actor: @actor,
        attrs: { company_credential_type_id: cred_type.id, issued_on: today - 200, expires_on: today + 7 }
      )

      # Off-gap termination + rehire for both employees leaves two stale pre-termination credentials.
      ModuleSwitch.turn_off!(@company, "hr.credentials", actor: @actor, expected_id: cred_v1.id, reason: "Off-gap window")
      [ emp_a, emp_b ].each do |emp|
        EmployeeStatusTransitionService.terminate!(
          employee: emp, actor: @actor,
          attributes: { effective_date: today - 3, reason_category: "voluntary" }
        )
        EmployeeStatusTransitionService.reactivate!(
          employee: emp.reload, actor: @actor,
          attributes: { effective_date: today - 2 }
        )
      end
      cred_v2 = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: cred_v1.id)

      {
        source: source, period: period, emp_a: emp_a, emp_b: emp_b,
        uuid_a: uuid_a, uuid_b: uuid_b, cred_v2: cred_v2, cred_type: cred_type,
        stale_a: stale_a, stale_b: stale_b
      }
    end

    # Selected cases sort by case UUID so LateHoursRunService locks emp_b FIRST and emp_a SECOND.
    case_b_id = "00000000-0000-4000-8000-000000000001"
    case_a_id = "ffffffff-ffff-4fff-8fff-ffffffffffff"
    base_line = build_aire_batch_payload.fetch("employees").first.fetch("adjustments").first.merge(
      "source_kind" => "carryover", "source_time_entry_version" => 3, "total_hours" => 4, "regular_hours" => 4
    )
    line_b = base_line.merge("source_time_entry_id" => "5001")
    line_a = base_line.merge("source_time_entry_id" => "5002")

    build_late_hours_client = lambda do |batch_id:|
      client_double = instance_double(TimeTracking::Client)
      review_payload = {
        "period_version" => 5,
        "cases" => [
          {
            "id" => case_b_id, "version" => 2,
            "employee" => { "payroll_integration_id" => setup[:uuid_b], "source_user_id" => "102", "name" => "Worker B" },
            "reason" => "approved_after_cutoff", "adjustments" => [ line_b ],
            "total_hours" => 4, "regular_hours" => 4, "overtime_hours" => 0
          },
          {
            "id" => case_a_id, "version" => 2,
            "employee" => { "payroll_integration_id" => setup[:uuid_a], "source_user_id" => "101", "name" => "Worker A" },
            "reason" => "approved_after_cutoff", "adjustments" => [ line_a ],
            "total_hours" => 4, "regular_hours" => 4, "overtime_hours" => 0
          }
        ]
      }
      allow(client_double).to receive(:payroll_cockpit_late_hours).and_return(review_payload)
      allow(client_double).to receive(:create_payroll_late_hours) do |**request|
        payload = build_aire_batch_payload(batch_id: batch_id)
        payload.merge!("purpose" => "supplemental", "target_external_pay_period_id" => request.fetch(:target_external_pay_period_id), "exclusions" => [])
        template_emp = payload["employees"].first
        payload["employees"] = [
          template_emp.merge("source_user_id" => "102", "source_user_uuid" => setup[:uuid_b], "display_name" => "Worker B",
            "adjustments" => [ line_b ], "total_hours" => 4, "regular_hours" => 4),
          template_emp.merge("source_user_id" => "101", "source_user_uuid" => setup[:uuid_a], "display_name" => "Worker A",
            "adjustments" => [ line_a ], "total_hours" => 4, "regular_hours" => 4)
        ]
        payload["summary"].merge!("employee_count" => 2, "adjustment_count" => 2, "total_hours" => 8, "regular_hours" => 8,
          "exclusion_count" => 0, "current_count" => 0, "carryover_count" => 2)
        payload["issues"]["pending_approval_count"] = 0
        payload["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(payload.except("export"))
        { "payroll_batch" => payload }
      end
      client_double
    end

    allow_any_instance_of(TimeTrackingSource).to receive(:historical_reconciliation_complete?).and_return(true)
    allow(TimeTracking::Client).to receive(:for_payroll_actor).and_return(build_late_hours_client.call(batch_id: "AIRE-LATE-CONC-1"))

    # Pause LateHoursRunService right after it locks employee B (and before it locks employee A).
    b_locked, release_b, reconciler_started = Array.new(3) { Queue.new }
    paused_on_b = false
    allow(Employee).to receive(:lock).and_wrap_original do |method, *args|
      relation = method.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_method, **find_kwargs|
        record = find_method.call(**find_kwargs)
        if !paused_on_b && find_kwargs[:id] == setup[:emp_b].id
          paused_on_b = true
          b_locked << pg_pid
          pop(release_b)
        end
        record
      end
      relation
    end

    late_hours_worker = worker do
      service = TimeTracking::LateHoursRunService.new(
        pay_period: setup[:period], source: setup[:source], actor: @actor
      )
      service.create!(
        command_id: SecureRandom.uuid,
        cases: [ { "id" => case_b_id, "version" => 2 }, { "id" => case_a_id, "version" => 2 } ],
        pay_date: "2026-10-24",
        expected_version: 5
      )
    end

    payroll_pid = pop(b_locked)

    # Re-enable reconciliation processes emp_a in its own short transaction (releasing emp_a),
    # then blocks cleanly on emp_b without holding emp_a's lock.
    reconciler_worker = worker do
      reconciler_started << pg_pid
      EmployeeCredentials::Manager.deactivate_for_termination_event!(
        company_id: @company.id,
        module_switch_id: setup[:cred_v2].id
      )
    end

    wait_until_blocked(pop(reconciler_started), payroll_pid)
    release_b << true

    late_run = outcome(late_hours_worker)
    deactivated_count = outcome(reconciler_worker)

    expect(late_run.state).to eq("applied")
    expect(late_run.applied_at).to be_present
    expect(deactivated_count).to eq(2)
    in_company do
      expect(late_run.adjustment_pay_period.payroll_items.pluck(:employee_id)).to contain_exactly(setup[:emp_a].id, setup[:emp_b].id)
      expect(setup[:stale_a].reload.state).to eq("inactive")
      expect(setup[:stale_b].reload.state).to eq("inactive")
    end

    # Also verify ReminderRunner (reconciliation + per-credential task seeding) never deadlocks with LateHoursRunService.
    in_company do
      @fresh_a = EmployeeCredentials::Manager.record!(
        employee: setup[:emp_a], actor: @actor,
        attrs: { company_credential_type_id: setup[:cred_type].id, issued_on: today - 1, expires_on: today + 7 }
      )
      @fresh_b = EmployeeCredentials::Manager.record!(
        employee: setup[:emp_b], actor: @actor,
        attrs: { company_credential_type_id: setup[:cred_type].id, issued_on: today - 1, expires_on: today + 7 }
      )
    end

    line_b2 = base_line.merge("source_time_entry_id" => "6001")
    line_a2 = base_line.merge("source_time_entry_id" => "6002")
    case_b2_id = "00000000-0000-4000-8000-000000000002"
    case_a2_id = "ffffffff-ffff-4fff-8fff-fffffffffffe"
    client2 = instance_double(TimeTracking::Client)
    allow(client2).to receive(:payroll_cockpit_late_hours).and_return(
      "period_version" => 6,
      "cases" => [
        {
          "id" => case_b2_id, "version" => 2,
          "employee" => { "payroll_integration_id" => setup[:uuid_b], "source_user_id" => "102", "name" => "Worker B" },
          "reason" => "approved_after_cutoff", "adjustments" => [ line_b2 ],
          "total_hours" => 4, "regular_hours" => 4, "overtime_hours" => 0
        },
        {
          "id" => case_a2_id, "version" => 2,
          "employee" => { "payroll_integration_id" => setup[:uuid_a], "source_user_id" => "101", "name" => "Worker A" },
          "reason" => "approved_after_cutoff", "adjustments" => [ line_a2 ],
          "total_hours" => 4, "regular_hours" => 4, "overtime_hours" => 0
        }
      ]
    )
    allow(client2).to receive(:create_payroll_late_hours) do |**request|
      payload = build_aire_batch_payload(batch_id: "AIRE-LATE-CONC-2")
      payload.merge!("purpose" => "supplemental", "target_external_pay_period_id" => request.fetch(:target_external_pay_period_id), "exclusions" => [])
      template_emp = payload["employees"].first
      payload["employees"] = [
        template_emp.merge("source_user_id" => "102", "source_user_uuid" => setup[:uuid_b], "display_name" => "Worker B",
          "adjustments" => [ line_b2 ], "total_hours" => 4, "regular_hours" => 4),
        template_emp.merge("source_user_id" => "101", "source_user_uuid" => setup[:uuid_a], "display_name" => "Worker A",
          "adjustments" => [ line_a2 ], "total_hours" => 4, "regular_hours" => 4)
      ]
      payload["summary"].merge!("employee_count" => 2, "adjustment_count" => 2, "total_hours" => 8, "regular_hours" => 8,
        "exclusion_count" => 0, "current_count" => 0, "carryover_count" => 2)
      payload["issues"]["pending_approval_count"] = 0
      payload["export"]["checksum"] = TimeTracking::CanonicalPayload.checksum(payload.except("export"))
      { "payroll_batch" => payload }
    end
    allow(TimeTracking::Client).to receive(:for_payroll_actor).and_return(client2)

    b_locked2, release_b2, runner_started2 = Array.new(3) { Queue.new }
    paused_on_b2 = false
    allow(Employee).to receive(:lock).and_wrap_original do |method, *args|
      relation = method.call(*args)
      allow(relation).to receive(:find_by).and_wrap_original do |find_method, **find_kwargs|
        record = find_method.call(**find_kwargs)
        if !paused_on_b2 && find_kwargs[:id] == setup[:emp_b].id
          paused_on_b2 = true
          b_locked2 << pg_pid
          pop(release_b2)
        end
        record
      end
      relation
    end

    late_hours_worker2 = worker do
      service = TimeTracking::LateHoursRunService.new(
        pay_period: setup[:period], source: setup[:source], actor: @actor
      )
      service.create!(
        command_id: SecureRandom.uuid,
        cases: [ { "id" => case_b2_id, "version" => 2 }, { "id" => case_a2_id, "version" => 2 } ],
        pay_date: "2026-10-25",
        expected_version: 6
      )
    end

    payroll_pid2 = pop(b_locked2)
    reminder_worker = worker do
      runner_started2 << pg_pid
      EmployeeCredentials::ReminderRunner.run_for_company!(@company.id, today: today, now: now)
    end

    wait_until_blocked(pop(runner_started2), payroll_pid2)
    release_b2 << true

    late_run2 = outcome(late_hours_worker2)
    reminder_result = outcome(reminder_worker)

    expect(late_run2.state).to eq("applied")
    expect(late_run2.applied_at).to be_present
    expect(reminder_result).to include(tasks_seeded: 2, due_count: 2, notified: true)
  ensure
    release_b << true if defined?(release_b) && release_b
    release_b2 << true if defined?(release_b2) && release_b2
  end

  describe "Digital W-9 and recording the shared signing wording" do
    include W9SpecHelpers

    let(:approval) { CeremonyApproval::W9.new(version: "2024-03-final-2026-12-20") }
    let(:operator) { AuditActor.operator("Spec operator") }

    it "lists a company that is turning on when the approval starts" do
      ready, release, waiting = Array.new(3) { Queue.new }
      activation = worker do
        CompanyModuleSwitch.transaction do
          enable_w9_digital!(@company, @actor)
          ready << pg_pid
          release.pop
        end
      end
      holder = pop(ready)
      approving = worker do
        Thread.current.report_on_exception = false # the refusal is expected
        W9CeremonyVersion.transaction do
          waiting << pg_pid
          approval.approve!(actor: operator)
        end
      end
      wait_until_blocked(pop(waiting), holder)
      release << true
      outcome(activation)

      expect { outcome(approving) }.to raise_error(CeremonyApproval::Refused, /already on for real companies \[#{@company.id}\]/)
      expect(W9CeremonyVersion.where(version: approval.entry.version)).to be_empty
    ensure
      release << true
    end

    it "makes turning Digital W-9 on or off wait for an approval in progress" do
      [ -> { enable_w9_digital!(@company, @actor) },
        -> { ModuleSwitch.turn_off!(@company, W9Digital::KEY, actor: @actor, reason: "Spec",
          expected_id: ModuleSwitch.open_activation_id(@company, W9Digital::KEY)) } ].each_with_index do |change, index|
        ready, release, waiting = Array.new(3) { Queue.new }
        # Rolled back: a recorded wording row can't be deleted afterwards.
        approving = worker do
          W9CeremonyVersion.transaction do
            approval.approve!(actor: operator, acknowledged_company_ids: index.zero? ? [] : [ @company.id ])
            ready << pg_pid
            release.pop
            raise ActiveRecord::Rollback
          end
        end
        holder = pop(ready)
        changing = worker do
          CompanyModuleSwitch.transaction do
            waiting << pg_pid
            change.call
          end
        end
        wait_until_blocked(pop(waiting), holder)
        release << true
        outcome(approving)
        outcome(changing)
        TenantScope.as_system(reason: "Check the switch") do
          expect(ModuleSwitch.on?(@company, W9Digital::KEY)).to be(index.zero?)
        end
      ensure
        release << true
      end
    end
  end
end
