# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "PayrollSourceFreshness concurrency", :postgres_concurrency, type: :service do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:verification_tables) { ensure_verified_test_tax_years(2026) }
  let!(:organization) { create(:organization, name: "Freshness Concurrency #{SecureRandom.hex(4)}") }
  let!(:company) { native_company!(organization: organization) }
  let!(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Concurrency Admin") }
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true, name: "Shift Reviewer")
  end
  let!(:employee) { native_employee!(company) }
  let!(:activation) { native_activation!(company, admin) }
  let!(:subject_row) { clock_subject!(company, employee) }

  before { travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9) }

  after do
    travel_back
    cleanup!
    verification_tables.each(&:destroy!)
  end

  it "rejects a commit that waited on a concurrent native edit holding the subject fence" do
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    TenantScope.with_company(company.id) { lifecycle(period, admin).approve! }

    fence_held = Queue.new
    release_writer = Queue.new
    commit_pid = Queue.new
    results = Queue.new

    writer = native_writer_thread(results, fence_held, release_writer, work_date: Date.new(2026, 11, 12))
    commit = nil
    begin
      Timeout.timeout(5) { fence_held.pop }
      commit = lifecycle_thread(results, period, :commit!, backend_pid: commit_pid)
      wait_for_database_lock!(Timeout.timeout(5) { commit_pid.pop })
      expect(commit.join(0.2)).to be_nil
    ensure
      release_writer << true
      [ writer, commit ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, :native_edit ])
    error = outcomes.find { |status, _| status == :error }&.last
    expect(error).to be_a(PayPeriodLifecycleService::CommitConflict)
    expect(error.code).to eq("payroll_source_changed")
    expect(period.reload.status).to eq("approved")
    expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "commit")).to be_empty
    expect(CheckEvent.joins(:payroll_item).where(payroll_items: { pay_period_id: period.id })).to be_empty
  end

  it "holds a native edit until the commit finishes, then catches it before payment release" do
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    TenantScope.with_company(company.id) { lifecycle(period, admin).approve! }

    commit_paused, release_commit = pause_commit_at_liability_posting
    writer_pid = Queue.new
    results = Queue.new

    commit = lifecycle_thread(results, period, :commit!)
    writer = nil
    begin
      Timeout.timeout(5) { commit_paused.pop }
      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          writer_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          TenantScope.with_company(company.id) do
            TimekeepingClockSubject.transaction do
              locked = lock_native_writer_fence!
              native_shift!(company: company, subject: locked, activation: activation, work_date: Date.new(2026, 11, 12))
            end
          end
          results << [ :ok, :native_edit ]
        rescue StandardError => e
          results << [ :error, e ]
        end
      end
      wait_for_database_lock!(Timeout.timeout(5) { writer_pid.pop })
      expect(writer.join(0.2)).to be_nil
    ensure
      release_commit << true
      [ commit, writer ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :commit! ], [ :ok, :native_edit ])
    expect(period.reload).to be_committed
    commit_seal = PayrollSourceSeal.find_by!(pay_period_id: period.id, stage: "commit")
    expect(commit_seal.entries.size).to eq(1)

    item = period.payroll_items.first.reload
    expect { TenantScope.with_company(company.id) { item.mark_printed!(user: admin) } }
      .to raise_error(ArgumentError, /Time changed after this payroll was committed/)
  end

  it "serializes a real shift correction behind a check release that holds the release fence" do
    shift = native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    assign_reviewer!(shift)
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    TenantScope.with_company(company.id) do
      lifecycle(period, admin).approve!
      lifecycle(period.reload, admin).commit!
    end
    item = period.payroll_items.first.reload
    token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(company: company, actor: reviewer, shift_id: shift.id)
        .dig("shift", "source_revision", "revision_token")
    end

    release_paused = Queue.new
    resume_release = Queue.new
    correction_pid = Queue.new
    results = Queue.new
    allow_any_instance_of(PayrollSourceFreshness).to receive(:verify_for_release!).and_wrap_original do |original, **kwargs|
      seal = original.call(**kwargs)
      if kwargs[:lock]
        release_paused << true
        resume_release.pop
      end
      seal
    end

    release = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) { PayrollItem.find(item.id).mark_printed!(user: User.find(admin.id)) }
        results << [ :ok, :printed ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
    correction = nil
    begin
      Timeout.timeout(5) { release_paused.pop }
      correction = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          correction_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
          TenantScope.with_company(company.id) do
            Timekeeping::ShiftReview.new.correct_shift!(
              company: Company.find(company.id), actor: User.find(reviewer.id), shift_id: shift.id,
              action_key: "freshness-race-correction", corrected_clocked_in_at: shift.clocked_in_at.iso8601,
              corrected_clocked_out_at: (shift.clocked_in_at + 6.hours).iso8601, reason: "Left two hours early",
              expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: token
            )
          end
          results << [ :ok, :corrected ]
        rescue StandardError => e
          results << [ :error, e ]
        end
      end
      wait_for_database_lock!(Timeout.timeout(5) { correction_pid.pop })
      expect(correction.join(0.2)).to be_nil
    ensure
      resume_release << true
      [ release, correction ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    expect(2.times.map { results.pop }).to contain_exactly([ :ok, :printed ], [ :ok, :corrected ])
    expect(item.check_events.where(event_type: "printed").count).to eq(1)
    expect(TimekeepingShiftCorrection.where(shift_id: shift.id).count).to eq(1)
    payload = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
    expect(payload).to include("state" => "stale", "release_allowed" => false)
    expect(payload["changes"]).to contain_exactly(include("kind" => "correction", "change" => "added"))
  end

  it "lets one of two simultaneous plans for the same change win and answers the other with payroll_source_changed_again" do
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    TenantScope.with_company(company.id) { lifecycle(period, admin).approve! }
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
    digest = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload.fetch("expected_source_digest") }

    first_paused = Queue.new
    resume_first = Queue.new
    second_pid = Queue.new
    results = Queue.new
    paused_once = false
    allow(PayrollLateCorrectionDisposition).to receive(:create!).and_wrap_original do |original, **attributes|
      row = original.call(**attributes)
      unless paused_once
        paused_once = true
        first_paused << true
        resume_first.pop
      end
      row
    end

    plan = lambda do |label, pid_queue = nil|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          pid_queue << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()") if pid_queue
          TenantScope.with_company(company.id) do
            PayrollSourceFreshness.new(PayPeriod.find(period.id)).record_disposition!(actor: User.find(admin.id),
              expected_source_digest: digest, paying_path: "next_regular_payroll", deliver_by: "2026-12-04",
              reason: "Pay the late shift through payroll #{label}")
          end
          results << [ :ok, label ]
        rescue StandardError => e
          results << [ :error, e ]
        end
      end
    end

    first = plan.call("one")
    second = nil
    begin
      Timeout.timeout(5) { first_paused.pop }
      second = plan.call("two", second_pid)
      wait_for_database_lock!(Timeout.timeout(5) { second_pid.pop })
      expect(second.join(0.2)).to be_nil
    ensure
      resume_first << true
      [ first, second ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
    end

    outcomes = 2.times.map { results.pop }
    expect(outcomes).to include([ :ok, "one" ])
    error = outcomes.find { |status, _| status == :error }&.last
    expect(error).to be_a(PayrollSourceFreshness::StaleError)
    expect(error.code).to eq("payroll_source_changed_again")
    expect(PayrollLateCorrectionDisposition.where(pay_period_id: period.id).count).to eq(1)
  end

  private

  def assign_reviewer!(shift)
    TenantScope.with_company(company.id) do
      CompanyAssignment.create!(user: reviewer, company: company, granted_by: admin)
      group = TimekeepingReviewGroup.create!(company: company, name: "Ops Group", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer, status: "active",
        assigned_by_user: admin, assigned_at: Time.current)
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject_row, employee: employee, review_group: group,
        version: 1, status: "active", assigned_by_user: admin, assigned_at: shift.clocked_in_at - 1.day)
    end
  end

  # Native writers take Organization -> Company FOR SHARE, then lock the
  # clock subject FOR UPDATE before changing time (PhoneClock, ShiftReview,
  # the worksheet projection and the kiosk all use this order).
  def lock_native_writer_fence!
    Organization.lock("FOR SHARE").find(organization.id)
    Company.lock("FOR SHARE").find(company.id)
    TimekeepingClockSubject.lock("FOR UPDATE").find(subject_row.id)
  end

  def native_writer_thread(results, fence_held, release_writer, work_date:)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          TimekeepingClockSubject.transaction do
            locked = lock_native_writer_fence!
            fence_held << true
            release_writer.pop(timeout: 10)
            native_shift!(company: company, subject: locked, activation: activation, work_date: work_date)
          end
        end
        results << [ :ok, :native_edit ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
  end

  def lifecycle_thread(results, period, operation, backend_pid: nil)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        backend_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()") if backend_pid
        TenantScope.with_company(company.id) do
          PayPeriodLifecycleService.new(pay_period: PayPeriod.find(period.id), actor: User.find(admin.id)).public_send(operation)
        end
        results << [ :ok, operation ]
      rescue StandardError => e
        results << [ :error, e ]
      end
    end
  end

  def pause_commit_at_liability_posting
    paused = Queue.new
    release = Queue.new
    allow(PayrollLiabilityPostingService).to receive(:post!).and_wrap_original do |original, **kwargs|
      paused << true
      release.pop
      original.call(**kwargs)
    end
    [ paused, release ]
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
    item_ids = connection.select_values("SELECT id FROM payroll_items WHERE company_id = #{company.id}")
    item_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'payroll_item_id'
    SQL
    employee_tables = connection.select_values(<<~SQL)
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = current_schema() AND column_name = 'employee_id' AND table_name <> 'employees'
    SQL
    user_ids = User.where(organization_id: organization.id).pluck(:id)
    TenantScope.as_system(reason: "Clean freshness concurrency fixtures") do
      connection.transaction do
        connection.execute("SET LOCAL session_replication_role = 'replica'")
        item_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE payroll_item_id IN (#{item_ids.join(',')})") } if item_ids.any?
        employee_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE employee_id = #{employee.id}") }
        company_tables.each { |table| connection.execute("DELETE FROM #{table} WHERE company_id = #{company.id}") }
        connection.execute("DELETE FROM user_sessions WHERE user_id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM users WHERE id IN (#{user_ids.join(',')})") if user_ids.any?
        connection.execute("DELETE FROM companies WHERE id = #{company.id}")
        connection.execute("DELETE FROM organizations WHERE id = #{organization.id}")
      end
    end
  end
end
