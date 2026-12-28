# frozen_string_literal: true

require "rails_helper"
require "timeout"

# W-F PR 5 (design 2.5 and 6) on real connections: a conversion batch locks
# its workers' clock subjects before writing, so a manager's correction and a
# later conversion pass never interleave, a subject another writer is
# creating is waited for and reused, and a worksheet preview holding the same
# subjects is waited for instead of deadlocking.
RSpec.describe "Converted history concurrency", :postgres_concurrency, type: :service do
  include ExternalWorkforceConversionHelpers
  include PayrollSourceFreshnessFixture

  self.use_transactional_tests = false

  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }
  let!(:organization) { create(:organization, name: "Converted Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { aire_demo_company(organization: organization) }
  let!(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_wf_pr5_cc_#{SecureRandom.hex(4)}")
  end
  let!(:employee) { native_employee!(company, first_name: "Ana", last_name: "Cruz") }
  let!(:activation) do
    enable_phone_clock_for!(company, admin)
    native_activation!(company, admin)
  end
  let(:worker_row) { aire_worker(11, first_name: "Ana", last_name: "Cruz", uuid: SecureRandom.uuid) }

  after do
    cleanup!
    verification_tables.each(&:destroy!)
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def records(entries, extra: [])
    [ bundle_record("worker", worker_row) ] + entries.map { |row| bundle_record("time_entry", row) } + extra
  end

  def shift_item(snapshot)
    conversion_items(company, snapshot).find { |row| row.record_type == "time_entry" }
  end

  def unedited?(shift)
    in_company { PayrollSourceFreshness::ConvertedHistory.unedited_shift_ids(company.id, [ shift.id ]).include?(shift.id) }
  end

  # A first pass whose review batch can't be written yet, so its batch item
  # waits for a later pass (retry_children). Returns [snapshot, shift].
  def first_pass_waiting_for_review_batch!
    entry = aire_entry(572, user_id: 11, approval_status: "approved", approved_by_id: 3, approved_at: "2026-11-06T01:00:00.000Z")
    extra = [ bundle_record("review_batch", aire_batch(6)), bundle_record("review_batch_item", aire_batch_item(61, review_batch_id: 6, time_entry_id: 572)) ]
    in_company { TimekeepingReviewGroup.create!(company: company, name: "Front desk", status: "active", created_by_user: admin) }
    worker_row["approval_group"] = "Front desk"
    snapshot = import_history!(company, admin, records([ entry ], extra: extra))
    match_worker!(company, admin, 11, employee)
    failing = TimekeepingReviewBatch.new.tap(&:valid?)
    allow(TimekeepingReviewBatch).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(failing))
    convert_snapshot!(company, admin, snapshot)
    allow(TimekeepingReviewBatch).to receive(:create!).and_call_original
    [ snapshot, in_company { TimekeepingShift.where(company_id: company.id).order(:id).last } ]
  end

  # Takes the native writers' fence (Organization, Company FOR SHARE, then the
  # worker's subject FOR UPDATE), as a manager's correction does.
  def lock_subject_as_native_writer!(subject_id)
    Organization.lock("FOR SHARE").find(organization.id)
    Company.lock("FOR SHARE").find(company.id)
    TimekeepingClockSubject.lock("FOR UPDATE").find(subject_id)
  end

  def thread_with_pid(pid_queue, results, label)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        pid_queue&.push(ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()"))
        yield
        results << [ :ok, label ]
      rescue StandardError => e
        results << [ :error, label, e ]
      end
    end
  end

  it "makes a later conversion pass wait for a manager's correction, then leaves the edited shift's fingerprint alone" do
    snapshot, shift = first_pass_waiting_for_review_batch!
    before = shift_item(snapshot).facts[PayrollSourceFreshness::ConvertedHistory::FINGERPRINT_KEY]
    expect(unedited?(shift)).to be(true)

    held = Queue.new
    release = Queue.new
    pid = Queue.new
    results = Queue.new
    manager = thread_with_pid(nil, results, :correction) do
      in_company do
        TimekeepingClockSubject.transaction do
          lock_subject_as_native_writer!(shift.clock_subject_id)
          held << true
          release.pop(timeout: 10)
          apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: 7)
        end
      end
    end
    conversion = nil
    begin
      Timeout.timeout(5) { held.pop }
      conversion = thread_with_pid(pid, results, :conversion) { convert_snapshot!(company, admin, snapshot) }
      wait_for_database_lock!(Timeout.timeout(5) { pid.pop })
      expect(conversion.join(0.2)).to be_nil
    ensure
      release << true
      join_or_kill!(manager, conversion)
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to contain_exactly([ :ok, :correction ], [ :ok, :conversion ])
    expect(in_company { TimekeepingShiftReviewDecision.where(shift_id: shift.id).count }).to be >= 2
    expect(shift_item(snapshot).facts[PayrollSourceFreshness::ConvertedHistory::FINGERPRINT_KEY]).to eq(before)
    expect(unedited?(shift)).to be(false)
  end

  it "makes a manager's correction wait for a conversion pass that holds the subject, and the shift then counts as edited" do
    snapshot, shift = first_pass_waiting_for_review_batch!

    paused = Queue.new
    resume = Queue.new
    pid = Queue.new
    results = Queue.new
    allow(PayrollSourceFreshness::ConvertedHistory).to receive(:unedited_facts?).and_wrap_original do |original, *args|
      paused << true
      resume.pop(timeout: 10)
      original.call(*args)
    end
    conversion = thread_with_pid(nil, results, :conversion) { convert_snapshot!(company, admin, snapshot) }
    manager = nil
    begin
      Timeout.timeout(10) { paused.pop }
      manager = thread_with_pid(pid, results, :correction) do
        in_company do
          TimekeepingClockSubject.transaction do
            lock_subject_as_native_writer!(shift.clock_subject_id)
            apply_shift_correction!(company: company, shift: shift, activation: activation, actor: admin, worked_hours: 7)
          end
        end
      end
      wait_for_database_lock!(Timeout.timeout(5) { pid.pop })
      expect(manager.join(0.2)).to be_nil
    ensure
      resume << true
      join_or_kill!(conversion, manager)
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to contain_exactly([ :ok, :correction ], [ :ok, :conversion ])
    # The pass refreshed the fingerprint while the shift was unedited; the
    # correction that waited for it then makes the shift count as time.
    expect(in_company { TimekeepingShiftCorrection.where(shift_id: shift.id).count }).to eq(1)
    expect(unedited?(shift)).to be(false)
  end

  it "waits for a clock subject another writer is creating, then uses that one" do
    snapshot = import_history!(company, admin, records([ aire_entry(501, user_id: 11) ]))
    match_worker!(company, admin, 11, employee)

    created = Queue.new
    release = Queue.new
    pid = Queue.new
    results = Queue.new
    subject_id = Queue.new
    writer = thread_with_pid(nil, results, :subject) do
      in_company do
        TimekeepingClockSubject.transaction do
          Organization.lock("FOR SHARE").find(organization.id)
          Company.lock("FOR SHARE").find(company.id)
          subject = TimekeepingClockSubject.create!(company: company, subject_kind: "employee", employee: employee)
          subject_id << subject.id
          created << true
          release.pop(timeout: 10)
        end
      end
    end
    conversion = nil
    begin
      Timeout.timeout(5) { created.pop }
      conversion = thread_with_pid(pid, results, :conversion) { convert_snapshot!(company, admin, snapshot) }
      wait_for_database_lock!(Timeout.timeout(5) { pid.pop })
      expect(conversion.join(0.2)).to be_nil
    ensure
      release << true
      join_or_kill!(writer, conversion)
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to contain_exactly([ :ok, :subject ], [ :ok, :conversion ])
    subjects = in_company { TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).pluck(:id) }
    expect(subjects).to eq([ subject_id.pop ])
    shift = in_company { TimekeepingShift.where(company_id: company.id).order(:id).last }
    expect(shift.clock_subject_id).to eq(subjects.first)
    expect(unedited?(shift)).to be(true)
  end

  it "waits for a worksheet preview holding the worker's subject, without a deadlock" do
    subject = clock_subject!(company, employee)
    native_shift!(company: company, subject: subject, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    in_company do
      group = TimekeepingReviewGroup.create!(company: company, name: "Preview group", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin, status: "active",
        assigned_by_user: admin, assigned_at: 1.day.ago)
    end
    snapshot = import_history!(company, admin, records([ aire_entry(501, user_id: 11) ]))
    match_worker!(company, admin, 11, employee)

    paused = Queue.new
    resume = Queue.new
    pid = Queue.new
    results = Queue.new
    allow_any_instance_of(Timekeeping::NativeHoursWorksheetPreview).to receive(:build_employee_preview_row)
      .and_wrap_original do |original, **kwargs|
        paused << true
        resume.pop(timeout: 10)
        original.call(**kwargs)
      end
    preview = thread_with_pid(nil, results, :preview) do
      in_company do
        Timekeeping::NativeHoursWorksheetPreview.new.preview(company: Company.find(company.id), actor: User.find(admin.id),
          pay_period_id: period.id, persist: true, request_method: "POST", action_name: "create")
      end
    end
    conversion = nil
    begin
      Timeout.timeout(10) { paused.pop }
      conversion = thread_with_pid(pid, results, :conversion) { convert_snapshot!(company, admin, snapshot) }
      wait_for_database_lock!(Timeout.timeout(5) { pid.pop })
      expect(conversion.join(0.2)).to be_nil
    ensure
      resume << true
      join_or_kill!(preview, conversion)
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes.map(&:first)).to all(eq(:ok)), outcomes.inspect
    expect(in_company { TimekeepingClockSubject.where(company_id: company.id, employee_id: employee.id).count }).to eq(1)
  end

  # Joins every thread on its own deadline, so one hung thread can't leave
  # another running. Any thread still alive is killed before cleanup! runs,
  # because it could still hold a connection, a lock or a row cleanup deletes.
  def join_or_kill!(*threads)
    stalled = threads.compact.reject do |thread|
      thread.join(20)
    rescue StandardError
      # The example reads each thread's outcome from its results queue.
      !thread.alive?
    end
    stalled.each { |thread| thread.kill.join(5) }
    raise "Concurrency spec thread did not finish within 20 seconds" if stalled.any?
  end

  def wait_for_database_lock!(backend_pid)
    pid = Integer(backend_pid)
    Timeout.timeout(5) do
      loop do
        state = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{pid}")
        break if state == "Lock"

        sleep 0.01
      end
    end
  end

  # Removes only this example's rows. Triggers and foreign keys are off for the
  # cleanup statement so append-only evidence can be cleared from the test DB.
  def cleanup!
    connection = ActiveRecord::Base.connection
    company_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'company_id'
        AND table_name NOT IN ('companies', 'users') AND table_name NOT LIKE 'pg_%'
    SQL
    item_ids = connection.select_values("SELECT id FROM payroll_items WHERE company_id = #{Integer(company.id)}")
    item_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'payroll_item_id'
    SQL
    employee_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'employee_id' AND table_name <> 'employees'
    SQL
    user_ids = User.where(organization_id: organization.id).pluck(:id)
    TenantScope.as_system(reason: "Clean converted history concurrency fixtures") do
      connection.transaction do
        connection.execute("SET LOCAL session_replication_role = 'replica'")
        item_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE payroll_item_id IN (#{item_ids.join(',')})") } if item_ids.any?
        employee_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE employee_id = #{Integer(employee.id)}") }
        company_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE company_id = #{Integer(company.id)}") }
        connection.execute("DELETE FROM user_sessions WHERE user_id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM users WHERE id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM companies WHERE id = #{Integer(company.id)}")
        connection.execute("DELETE FROM organizations WHERE id = #{Integer(organization.id)}")
      end
    end
  end
end
