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
          if @hr_employee
            task_ids = EmployeeHrTask.where(employee: @hr_employee).select(:id)
            connection.execute("ALTER TABLE employee_hr_task_events DISABLE TRIGGER employee_hr_task_events_append_only")
            EmployeeHrTaskEvent.where(employee_hr_task_id: task_ids).delete_all
            connection.execute("ALTER TABLE employee_hr_task_events ENABLE TRIGGER employee_hr_task_events_append_only")
            EmployeeHrTask.where(employee: @hr_employee).delete_all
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
          @hr_employee&.destroy!
          PortalNotificationEvent.where(company: @company).delete_all
          PortalNotificationRecipient.where(company: @company).delete_all
          connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company: @company).delete_all
          connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          AuditLog.where(company: @company).delete_all
          User.where(company: @company).delete_all
          Company.where(id: @company.id).delete_all
          Organization.where(id: @company.organization_id).delete_all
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
      @cv_switch = ModuleSwitch.turn_on!(@company, "hr.checklists.client_view", actor: @actor, expected_id: nil,
        checks: { "staff_script" => "Passed" })
      @cred_switch = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: nil,
        checks: { "credential_type" => "DPHSS Health Certificate" })
      expect(@cv_switch.id).to be < @cred_switch.id

      @hr_employee = create(:employee, company: @company, department: nil, skip_initial_compensation_history: true)
      cred_type = EmployeeCredentials::Manager.create_type!(
        company: @company, actor: @actor, attrs: { name: "DPHSS Health Certificate", reminder_days: [ 7 ] }
      )
      EmployeeCredentials::Manager.record!(
        employee: @hr_employee, actor: @actor,
        attrs: { company_credential_type_id: cred_type.id, issued_on: today - 358, expires_on: today + 7 }
      )
    end

    # Direction 1: ReminderRunner holds parent+child locks first; parent turn_off! waits cleanly without deadlock.
    locked, release, closing = Array.new(3) { Queue.new }
    allow(EmployeeCredentials::Manager).to receive(:reconcile_terminations_for_company!).and_wrap_original do |method, **kwargs|
      locked << pg_pid
      pop(release)
      method.call(**kwargs)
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
      @cred_switch = ModuleSwitch.turn_on!(@company, "hr.credentials", actor: @actor, expected_id: @cred_switch.id,
        checks: { "credential_type" => "DPHSS Health Certificate" })
      expect(@cv_switch.id).to be < @cred_switch.id
    end

    allow(EmployeeCredentials::Manager).to receive(:reconcile_terminations_for_company!).and_call_original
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
end
