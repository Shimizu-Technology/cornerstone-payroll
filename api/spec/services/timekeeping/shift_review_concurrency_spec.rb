# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::ShiftReview concurrency", :rls, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:organization) { create(:organization, slug: "review-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Review Concurrency Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "review-conc-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "review-conc-demo" })
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Admin") }
  let!(:reviewer_1) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true, name: "Reviewer One")
  end
  let!(:reviewer_2) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true, name: "Reviewer Two")
  end
  let!(:employee) do
    TenantScope.as_system(reason: "Concurrency fixture") { create(:employee, company: company, department: nil) }
  end

  before do
    CompanyAssignment.create!(user: reviewer_1, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: reviewer_2, company: company, granted_by: org_admin)
  end

  after do
    TenantScope.as_system(reason: "Cleanup review concurrency fixtures") do
      ActiveRecord::Base.connection.execute(<<~SQL)
        SET LOCAL session_replication_role = 'replica';
        DELETE FROM audit_logs WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shift_review_decisions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_review_batches WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shift_corrections WHERE company_id = #{company.id};
        DELETE FROM timekeeping_review_group_reviewers WHERE company_id = #{company.id};
        DELETE FROM timekeeping_work_choice_records WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_categories WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_sites WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignments WHERE company_id = #{company.id};
        DELETE FROM timekeeping_review_groups WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_actions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_punches WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shift_attendances WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shifts WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_subjects WHERE company_id = #{company.id};
        DELETE FROM company_module_switches WHERE company_id = #{company.id};
        DELETE FROM company_assignments WHERE company_id = #{company.id};
        DELETE FROM employees WHERE company_id = #{company.id};
        DELETE FROM users WHERE id IN (#{org_admin.id}, #{reviewer_1.id}, #{reviewer_2.id});
        DELETE FROM companies WHERE id = #{company.id};
        DELETE FROM organizations WHERE id = #{organization.id};
        SET LOCAL session_replication_role = 'origin';
      SQL
    end
  end

  def create_shift_fixture!
    TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: org_admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Ops Group", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer_1, status: "active", assigned_by_user: org_admin, assigned_at: Time.current)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer_2, status: "active", assigned_by_user: org_admin, assigned_at: Time.current)

      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      in_at = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      out_at = Time.zone.parse("2026-12-05 16:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        review_group: group,
        version: 1,
        status: "active",
        assigned_by_user: org_admin,
        assigned_at: in_at - 1.hour
      )
      completed_shift!(subject, activation, in_at, out_at)
    end
  end

  def completed_shift!(subject, activation, in_at, out_at)
    TimekeepingShift.create!(
      company: company,
      clock_subject: subject,
      module_switch: activation,
      status: "completed",
      entry_source: "phone",
      clocked_in_at: in_at,
      clocked_out_at: out_at,
      clock_in_work_date: Date.new(2026, 12, 5),
      clock_out_work_date: Date.new(2026, 12, 5),
      workweek_started_on: Date.new(2026, 11, 29),
      timezone: "Pacific/Guam",
      worked_seconds: 28_800,
      paid_break_seconds: 0,
      unpaid_break_seconds: 0
    )
  end

  def bounded_thread_value(thread, timeout: 15)
    unless thread.join(timeout)
      thread.kill
      raise "Timed out after #{timeout}s waiting for concurrent worker thread"
    end

    thread.value
  end

  def wait_for_ready!(ready:, threads:, barrier:, count:, timeout: 10)
    count.times do
      signal = ready.pop(timeout: timeout)
      next unless signal.nil?

      statuses = threads.map.with_index do |t, idx|
        "thread[#{idx}]: status=#{t.status.inspect}"
      end.join(", ")
      threads.each { |t| t.value if t.status.nil? }
      raise "Timed out waiting for #{count} concurrent workers to reach barrier (#{statuses})"
    end
  ensure
    if $ERROR_INFO
      threads.size.times { barrier << true }
      threads.each { |t| t.join(2) }
    end
  end

  it "uses one archived audit group for concurrent first client decisions on distinct unassigned shifts" do
    saved = ENV[DemoOutbound::ENV_KEY]
    managers = [ reviewer_1, reviewer_2 ]
    ENV[DemoOutbound::ENV_KEY] = managers.map(&:email).join(",")
    managers.each { |user| user.update!(role: :client, client_access_level: "manager") }
    ready = Queue.new
    barrier = Queue.new
    shifts = TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: org_admin, expected_id: nil)
      start = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      [ employee, create(:employee, company: company, department: nil) ].map do |worker|
        subject = TimekeepingClockSubject.create!(company: company, employee: worker)
        completed_shift!(subject, activation, start, start + 8.hours)
      end
    end
    services = managers.map do
      service = Timekeeping::ShiftReview.new(audience: :client)
      allow(service).to receive(:unassigned_audit_group!).and_wrap_original do |original, *args|
        ready << true
        barrier.pop
        original.call(*args)
      end
      service
    end
    threads = shifts.each_with_index.map do |shift, index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          TenantScope.with_company(company.id) do
            actor = managers.fetch(index)
            service = services.fetch(index)
            revision = service.shift_detail_payload(company: company, actor: actor, shift_id: shift.id).dig("shift", "source_revision")
            service.decide_shift!(company: company, actor: actor, shift_id: shift.id, action_key: "client-#{shift.id}",
              review_status: "approved", expected_correction_revision: 0, expected_decision_number: 0,
              expected_revision_token: revision.fetch("revision_token"))
          end
        end
      end
    end
    wait_for_ready!(ready: ready, threads: threads, barrier: barrier, count: 2)
    2.times { barrier << true }
    expect(threads.map { |thread| bounded_thread_value(thread).status_code }).to eq([ 201, 201 ])
    TenantScope.with_company(company.id) do
      group = TimekeepingReviewGroup.where(company: company).sole
      expect(group).to be_archived
      expect(group.code).to eq(TimekeepingReviewGroup::UNASSIGNED_AUDIT_CODE)
      expect(TimekeepingShiftReviewDecision.where(company: company).pluck(:review_group_id)).to eq([ group.id, group.id ])
      audit = AuditLog.where(company: company, action: "timekeeping_review_group#create_unassigned_audit_group").sole
      expect(audit.actor_type).to eq("system_job")
    end
  ensure
    2.times { barrier << true } if barrier
    threads&.each { |thread| thread.join(2) }
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  it "serializes concurrent stale decisions so exactly one commits and the loser fails with stale_review_revision and zero mutation" do
    shift = create_shift_fixture!
    initial_token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(
        company: company,
        actor: reviewer_1,
        shift_id: shift.id
      ).dig("shift", "source_revision", "revision_token")
    end
    barrier = Queue.new
    ready = Queue.new

    threads = [
      [ reviewer_1, "race-dec-1", "approved", "Reviewer 1 approved first" ],
      [ reviewer_2, "race-dec-2", "denied", "Reviewer 2 denied concurrently" ]
    ].map do |actor, key, status, reason|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          barrier.pop
          TenantScope.with_company(company.id) do
            begin
              result = Timekeeping::ShiftReview.new.decide_shift!(
                company: company,
                actor: actor,
                shift_id: shift.id,
                action_key: key,
                review_status: status,
                reason: reason,
                expected_correction_revision: 0,
                expected_decision_number: 0,
                expected_revision_token: initial_token
              )
              [ :ok, result.status_code, result.payload.dig("decision", "decision_number") ]
            rescue Timekeeping::ShiftReview::ConflictError => e
              [ :conflict, e.code, e.details["current_decision_number"] ]
            end
          end
        end
      end
    end

    begin
      wait_for_ready!(ready: ready, threads: threads, barrier: barrier, count: 2)
      2.times { barrier << true }
      outcomes = threads.map { |t| bounded_thread_value(t) }
    ensure
      2.times { barrier << true }
      threads.each { |t| t.join(2) }
    end

    expect(outcomes.count { |o| o[0] == :ok }).to eq(1)
    expect(outcomes.count { |o| o[0] == :conflict && o[1] == "stale_review_revision" && o[2] == 1 }).to eq(1)

    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(1)
    end
  end

  it "serializes a coordinated live source update competing on the subject fence against a manager review decision" do
    shift = create_shift_fixture!
    initial_token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(
        company: company,
        actor: reviewer_1,
        shift_id: shift.id
      ).dig("shift", "source_revision", "revision_token")
    end

    # Thread 1 acquires the TimekeepingClockSubject FOR UPDATE fence (just as PhoneClock / ShiftReview writes do),
    # signals Thread 2 to enter decide_shift! (which blocks on the exact same subject row lock),
    # inserts a second same-day session that pushes the shared workday well past the 5-hour meal line
    # (a neighbor that changes the shift's pay-relevant result), and commits. Thread 2 then unblocks
    # inside its locked transaction, sees the newly committed neighbor, and MUST fail with
    # stale_review_revision. (An ordinary session on another day no longer changes the token.)
    lock_acquired = Queue.new
    decision_started = Queue.new
    release_source = Queue.new
    neighbor_id = nil

    source_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          TimekeepingClockSubject.transaction do
            locked_subject = TimekeepingClockSubject.lock("FOR UPDATE").find(shift.clock_subject_id)
            lock_acquired << true
            release_source.pop(timeout: 10)

            in_at = Time.zone.parse("2026-12-05 17:00:00 +10:00").utc
            out_at = Time.zone.parse("2026-12-05 19:00:00 +10:00").utc
            neighbor = TimekeepingShift.create!(
              company: company,
              clock_subject: locked_subject,
              module_switch: shift.module_switch,
              status: "completed",
              entry_source: "phone",
              clocked_in_at: in_at,
              clocked_out_at: out_at,
              clock_in_work_date: Date.new(2026, 12, 5),
              clock_out_work_date: Date.new(2026, 12, 5),
              workweek_started_on: Date.new(2026, 11, 29),
              timezone: "Pacific/Guam",
              worked_seconds: 7_200,
              paid_break_seconds: 0,
              unpaid_break_seconds: 0
            )
            neighbor_id = neighbor.id
            [ :source_committed, neighbor.id ]
          end
        end
      end
    end

    decision_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        raise "Timed out waiting for source thread to acquire subject fence" if lock_acquired.pop(timeout: 10).nil?

        decision_started << true
        TenantScope.with_company(company.id) do
          begin
            result = Timekeeping::ShiftReview.new.decide_shift!(
              company: company,
              actor: reviewer_1,
              shift_id: shift.id,
              action_key: "coordinated-fence-decision-1",
              review_status: "approved",
              reason: "Competing on subject fence with live source update",
              expected_correction_revision: 0,
              expected_decision_number: 0,
              expected_revision_token: initial_token
            )
            [ :ok, result.status_code ]
          rescue Timekeeping::ShiftReview::ConflictError => e
            [ :conflict, e.code ]
          end
        end
      end
    end

    begin
      raise "Timed out waiting for decision thread to enter decide_shift!" if decision_started.pop(timeout: 10).nil?

      # Give decision_thread a brief moment to block on the subject FOR UPDATE lock
      sleep 0.15
      expect(decision_thread).to be_alive
      release_source << true

      source_outcome = bounded_thread_value(source_thread)
      decision_outcome = bounded_thread_value(decision_thread)
    ensure
      lock_acquired << true
      release_source << true
      [ source_thread, decision_thread ].each { |t| t.join(2) }
    end

    expect(source_outcome[0]).to eq(:source_committed)
    expect(decision_outcome).to eq([ :conflict, "stale_review_revision" ])

    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(0)
      expect(TimekeepingShift.where(company_id: company.id, id: neighbor_id)).to exist
    end
  end

  it "serializes concurrent identical bulk_decide! requests so one saves and one returns replayed" do
    shift = create_shift_fixture!
    initial_token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(company: company, actor: reviewer_1, shift_id: shift.id)
        .dig("shift", "source_revision", "revision_token")
    end

    ready = Queue.new
    barrier = Queue.new
    item = {
      "shift_id" => shift.id.to_s,
      "expected_correction_revision" => 0,
      "expected_decision_number" => 0,
      "expected_revision_token" => initial_token
    }

    threads = Array.new(2) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          raise "Timed out waiting for start barrier" if barrier.pop(timeout: 10).nil?

          TenantScope.with_company(company.id) do
            result = Timekeeping::ShiftReview.new.bulk_decide!(
              company: company,
              actor: reviewer_1,
              action_key: "concurrent-bulk-approve-1",
              review_status: "approved",
              reason: "Concurrent bulk approval test",
              items: [ item ]
            )
            [ result.status_code, result.replayed, result.payload["summary"], result.payload.dig("batch", "id") ]
          end
        end
      end
    end

    begin
      wait_for_ready!(ready: ready, threads: threads, barrier: barrier, count: 2)
      2.times { barrier << true }
      outcomes = threads.map { |t| bounded_thread_value(t) }
    ensure
      2.times { barrier << true }
      threads.each { |t| t.join(2) }
    end

    expect(outcomes.map(&:first)).to eq([ 200, 200 ])
    expect(outcomes.map(&:last).uniq.size).to eq(1)
    expect(outcomes.map { |o| o[1] }.sort_by { |flag| flag ? 1 : 0 }).to eq([ false, true ])

    replayed_outcome = outcomes.find { |o| o[1] }
    expect(replayed_outcome[2]).to eq("requested" => 1, "saved" => 0, "replayed" => 1, "refused" => 0)

    TenantScope.with_company(company.id) do
      expect(TimekeepingReviewBatch.where(company_id: company.id, action_key: "concurrent-bulk-approve-1").count).to eq(1)
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(1)
      expect(AuditLog.where(company_id: company.id, action: "timekeeping_review_batch#create").count).to eq(1)
    end
  end

  it "runs two all-or-nothing batches over the same shifts in opposite orders without deadlock: one saves both, the other saves none" do
    first = create_shift_fixture!
    second = TenantScope.with_company(company.id) do
      TimekeepingShift.create!(
        company: company, clock_subject: first.clock_subject, module_switch: first.module_switch, status: "completed",
        entry_source: "phone", clocked_in_at: Time.zone.parse("2026-12-06 08:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-06 12:00:00 +10:00").utc, clock_in_work_date: Date.new(2026, 12, 6),
        clock_out_work_date: Date.new(2026, 12, 6), workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam",
        worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0
      )
    end
    items = [ first, second ].map do |shift|
      revision = TenantScope.with_company(company.id) do
        Timekeeping::ShiftReview.new.shift_detail_payload(company: company, actor: reviewer_1, shift_id: shift.id).dig("shift", "source_revision")
      end
      { "shift_id" => shift.id.to_s, "expected_correction_revision" => revision["correction_revision"],
        "expected_decision_number" => revision["decision_number"], "expected_revision_token" => revision["revision_token"] }
    end

    ready = Queue.new
    barrier = Queue.new
    threads = [ [ reviewer_1, items ], [ reviewer_2, items.reverse ] ].each_with_index.map do |(actor, ordered), index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          raise "Timed out waiting for start barrier" if barrier.pop(timeout: 10).nil?

          TenantScope.with_company(company.id) do
            result = Timekeeping::ShiftReview.new.bulk_decide!(
              company: company, actor: actor, action_key: "atomic-order-#{index}", review_status: "approved",
              reason: "Opposite-order batch", items: ordered
            )
            [ :saved, result.payload["summary"] ]
          rescue Timekeeping::ShiftReview::ConflictError => e
            [ :refused, e.code, e.details["saved"] ]
          end
        end
      end
    end

    begin
      wait_for_ready!(ready: ready, threads: threads, barrier: barrier, count: 2)
      2.times { barrier << true }
      outcomes = threads.map { |t| bounded_thread_value(t, timeout: 30) }
    ensure
      2.times { barrier << true }
      threads.each { |t| t.join(2) }
    end

    expect(outcomes.map(&:first)).to contain_exactly(:saved, :refused)
    expect(outcomes.find { |o| o.first == :saved }.last).to eq("requested" => 2, "saved" => 2, "replayed" => 0, "refused" => 0)
    expect(outcomes.find { |o| o.first == :refused }.drop(1)).to eq([ "bulk_review_refused", 0 ])
    TenantScope.with_company(company.id) do
      expect(TimekeepingReviewBatch.where(company_id: company.id).count).to eq(1)
      decisions = TimekeepingShiftReviewDecision.where(company_id: company.id)
      expect(decisions.pluck(:shift_id)).to contain_exactly(first.id, second.id)
      expect(decisions.pluck(:actor_user_id).uniq.size).to eq(1)
    end
  end

  it "makes a concurrent retry of the same bulk key wait for the first request and return its finalized batch" do
    shift = create_shift_fixture!
    token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(company: company, actor: reviewer_1, shift_id: shift.id)
        .dig("shift", "source_revision", "revision_token")
    end
    item = { "shift_id" => shift.id.to_s, "expected_correction_revision" => 0, "expected_decision_number" => 0, "expected_revision_token" => token }
    request = lambda do |service|
      TenantScope.with_company(company.id) do
        service.bulk_decide!(company: company, actor: reviewer_1, action_key: "owner-bulk-1", review_status: "approved",
          reason: "One request owns this batch", items: [ item ])
      end
    end

    in_rows = Queue.new
    release = Queue.new
    first = Timekeeping::ShiftReview.new
    allow(first).to receive(:decide_shift!).and_wrap_original do |original, *args, **kwargs|
      in_rows << true
      release.pop(timeout: 10)
      original.call(*args, **kwargs)
    end
    second = Timekeeping::ShiftReview.new
    row_attempts = []
    allow(second).to receive(:decide_shift!).and_wrap_original do |original, *args, **kwargs|
      row_attempts << kwargs[:shift_id]
      original.call(*args, **kwargs)
    end

    thread_a = Thread.new { ActiveRecord::Base.connection_pool.with_connection { request.call(first) } }
    expect(in_rows.pop(timeout: 10)).to be(true)
    # The waiting retry runs under the request-level query cache, as a real request does.
    thread_b = Thread.new { ActiveRecord::Base.connection_pool.with_connection { ActiveRecord::Base.cache { request.call(second) } } }
    sleep 0.5
    # The retry is parked on the batch key while the first request is still inside its row work.
    expect(thread_b.status).to eq("sleep")
    expect(row_attempts).to be_empty

    release << true
    result_a = bounded_thread_value(thread_a)
    result_b = bounded_thread_value(thread_b)

    expect(result_a.replayed).to be(false)
    expect(result_b.replayed).to be(true)
    expect(row_attempts).to be_empty
    expect(result_a.payload["summary"]).to include("saved" => 1, "refused" => 0)
    expect(result_b.payload["summary"]).to include("saved" => 0, "replayed" => 1, "refused" => 0)
    expect(result_b.payload.dig("batch", "id")).to eq(result_a.payload.dig("batch", "id"))
    TenantScope.with_company(company.id) do
      expect(TimekeepingReviewBatch.where(company_id: company.id, action_key: "owner-bulk-1").sole).to have_attributes(saved_count: 1, refused_count: 0)
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(1)
    end
  ensure
    release << true if release
    [ thread_a, thread_b ].compact.each { |thread| thread.join(2) }
  end

  it "answers 409 bulk_review_in_progress when another request keeps the batch key past the wait" do
    shift = create_shift_fixture!
    token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(company: company, actor: reviewer_1, shift_id: shift.id)
        .dig("shift", "source_revision", "revision_token")
    end
    stub_const("Timekeeping::ShiftReview::BULK_LOCK_WAIT_SECONDS", 0.2)
    key = Timekeeping::ShiftReview.bulk_action_lock_key(company.id, "held-bulk-1")
    held = Queue.new
    release = Queue.new
    holder = Thread.new do
      DedicatedAdvisoryLock.with_lock(key, wait_seconds: 5) do
        held << true
        release.pop(timeout: 10)
      end
    end
    expect(held.pop(timeout: 10)).to be(true)

    expect do
      TenantScope.with_company(company.id) do
        Timekeeping::ShiftReview.new.bulk_decide!(
          company: company, actor: reviewer_1, action_key: "held-bulk-1", review_status: "approved", reason: "Held",
          items: [ { "shift_id" => shift.id.to_s, "expected_correction_revision" => 0, "expected_decision_number" => 0, "expected_revision_token" => token } ]
        )
      end
    end.to raise_error(Timekeeping::ShiftReview::ConflictError) { |error| expect(error.code).to eq("bulk_review_in_progress") }
    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(0)
    end
  ensure
    release << true if release
    holder&.join(2)
  end
end
